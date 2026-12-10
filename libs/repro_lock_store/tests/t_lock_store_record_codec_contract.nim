## ``repro_lock_store`` — the medium-independent codecs every backend shares.
##
## Every backend persists the same logical unit, a ``StoreLockRecord`` framed by
## ``encodeRecord`` / ``decodeRecord``, and the gate/check read of a lock body is
## ``shasFromBody``. These cases pin what the module header and the doc comments
## promise about them:
##
## * the frame round-trips the FULL identity tuple, whatever bytes a name carries
##   (quotes, backslashes, control characters, the empty string) and the body
##   verbatim, including a body that looks like a header;
## * ``decodeRecord`` refuses a blob that is not a framed store record — no body
##   marker, no schema line, an unknown schema — with ``StoreError``;
## * ``shasFromBody`` reads each ``[[repo]]`` entry's ``path`` / ``revision``,
##   keeps every entry, and never attributes a ``revision`` from another table
##   (or a later entry) to a repo that had none;
## * the evidence blob is base64 of the SSZ envelope, and a blank blob is "no
##   evidence" rather than a decode error;
## * the abstract interface's defaults: ``latestLockShas`` reports the key of
##   the record it read, and a medium that publishes on ``putLock`` reports
##   ``spoNothing`` from ``publishPending``.
##
## Falsifiable: each case was run against single-statement mutations of
## ``repro_lock_store.nim`` (see the mutation register under
## ``docs/mutation-registers/``) and goes red under the ones it names.

import std/[options, os, strutils, tables, tempfiles, unittest]

import repro_lock_store
import evidence

proc framed(project, repo, sha, body: string): StoreLockRecord =
  StoreLockRecord(
    key: StoreLockKey(project: project, repo: repo, sha: sha), body: body)

proc sampleEvidence(): seq[WorkspaceVcsEvidence] =
  @[WorkspaceVcsEvidence(
      vcsKind: wvkGit, path: "private/app", op: wvqHeadSha,
      status: wvesResolved, headSha: "0123456789abcdef0123456789abcdef01234567",
      isClean: true, isPublished: true, diagnostic: "",
      vcsToolDigestHex: "ab", observedAtUnixMs: 1_700_000_000_000)]

suite "repro_lock_store — the framed record round-trips its identity and body":

  test "names carrying quotes, backslashes, tabs, CR and LF round-trip exactly":
    # ML01 ML02 ML03 ML04 ML05 ML07 ML09: each of these escapes is what keeps
    # a name inside ONE header line and inside its quotes.
    let rec = framed(
      "team \"core\"\\eng",
      "org/repo\twith\ttabs",
      "line1\nline2\r\\n-literal",
      "[[repo]]\npath = \"a\"\nrevision = \"b\"\n")
    let back = decodeRecord(encodeRecord(rec))
    check back.key.project == rec.key.project
    check back.key.repo == rec.key.repo
    check back.key.sha == rec.key.sha
    check back.body == rec.body

  test "an empty name round-trips as the empty string, not as a pair of quotes":
    # ML06: ``""`` is a quoted scalar of length 2.
    let back = decodeRecord(encodeRecord(framed("", "", "", "body\n")))
    check back.key.project == ""
    check back.key.repo == ""
    check back.key.sha == ""
    check back.body == "body\n"

  test "the body is every byte after the marker line, even one that looks like a header":
    # ML10: the body starts right AFTER the marker's newline.
    for body in ["", "\n", "\nleading newline\n",
                 "schema = \"something.else\"\nproject = \"other\"\n",
                 "no trailing newline"]:
      let back = decodeRecord(encodeRecord(framed("p", "r", "s", body)))
      check back.body == body
      check back.key.project == "p"
      check back.key.repo == "r"
      check back.key.sha == "s"

suite "repro_lock_store — decodeRecord refuses what is not a framed record":

  test "a blob without the body marker raises StoreError":
    # ML13
    let blob = "schema = \"" & StoreRecordSchemaV1 & "\"\nproject = \"p\"\n"
    expect StoreError:
      discard decodeRecord(blob)

  test "a blob whose schema is not the v1 record schema raises StoreError":
    # ML11
    let blob = encodeRecord(framed("p", "r", "s", "body")).replace(
      StoreRecordSchemaV1, "reprobuild.lockstore.record.v0")
    expect StoreError:
      discard decodeRecord(blob)

  test "a blob with the marker but no schema line raises StoreError":
    # ML12
    var lines = encodeRecord(framed("p", "r", "s", "body")).splitLines()
    check lines[0].startsWith("schema")
    lines.delete(0)
    expect StoreError:
      discard decodeRecord(lines.join("\n"))

suite "repro_lock_store — shasFromBody reads the [[repo]] array":

  test "every [[repo]] entry is kept, the last one included":
    # ML21 ML22 ML23
    let shas = shasFromBody(
      "schema = \"reprobuild.workspace.lock.v1\"\n\n" &
      "[[repo]]\npath = \"alpha\"\nrevision = \"r-alpha\"\n\n" &
      "[[repo]]\npath = \"beta\"\nrevision = \"r-beta\"\n")
    check shas.len == 2
    check shas.getOrDefault("alpha") == "r-alpha"
    check shas.getOrDefault("beta") == "r-beta"

  test "an entry without a revision is dropped, not recorded half-filled":
    # ML19
    let shas = shasFromBody(
      "[[repo]]\npath = \"no-revision\"\n\n" &
      "[[repo]]\npath = \"full\"\nrevision = \"r-full\"\n")
    check "no-revision" notin shas
    check shas.len == 1
    check shas.getOrDefault("full") == "r-full"

  test "a revision under another table is not attributed to the preceding repo":
    # ML20
    let shas = shasFromBody(
      "[[repo]]\npath = \"half\"\n\n" &
      "[provenance]\nrevision = \"belongs-to-provenance\"\n")
    check "half" notin shas
    check shas.len == 0

  test "a body that is not a workspace lock yields an empty table":
    check shasFromBody("").len == 0
    check shasFromBody("just some text\n= odd line\n").len == 0

suite "repro_lock_store — evidence blob codec":

  test "a blank blob decodes to no evidence":
    # ML17
    check decodeEvidenceBlob("").len == 0
    check decodeEvidenceBlob("  \n\t").len == 0

  test "an evidence blob round-trips, surrounding whitespace and all":
    let ev = sampleEvidence()
    let blob = encodeEvidenceBlob(ev)
    for wrapped in [blob, blob & "\n", "\n" & blob & "  \n"]:
      let back = decodeEvidenceBlob(wrapped)
      check back.len == 1
      if back.len == 1:
        check back[0].path == ev[0].path
        check back[0].headSha == ev[0].headSha
        check back[0].isPublished == ev[0].isPublished

suite "repro_lock_store — abstract interface defaults":

  test "latestLockShas reports the key of the record it decoded":
    # ML24
    let scratch = createTempDir("repro-lockstore-codec-", "")
    defer: removeDir(scratch)
    let store: LockStore = newCommittedFileLockStore(scratch / "store")
    let rec = framed("proj", "trigger", "c0ffee",
      "[[repo]]\npath = \"lib\"\nrevision = \"r-lib\"\n")
    check store.putLock(rec).outcome == spoOk
    let got = store.latestLockShas("proj")
    check got.lockKey.project == "proj"
    check got.lockKey.repo == "trigger"
    check got.lockKey.sha == "c0ffee"
    check got.shas.getOrDefault("lib") == "r-lib"

  test "latestLockShas of a project with no record is empty with an empty key":
    let scratch = createTempDir("repro-lockstore-codec-", "")
    defer: removeDir(scratch)
    let store: LockStore = newCommittedFileLockStore(scratch / "store")
    let got = store.latestLockShas("absent")
    check got.shas.len == 0
    check got.lockKey == StoreLockKey()

  test "a medium that writes on putLock has nothing pending to publish":
    # ML25
    let scratch = createTempDir("repro-lockstore-codec-", "")
    defer: removeDir(scratch)
    let store: LockStore = newCommittedFileLockStore(scratch / "store")
    check store.publishPending().outcome == spoNothing
    check store.putLock(framed("p", "r", "s", "b")).outcome == spoOk
    check store.publishPending().outcome == spoNothing
