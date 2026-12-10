## ``repro_lock_store`` — the external-CLI backend reads only what the contract
## calls a hit, and reports every failed write.
##
## Contract (``ExternalCliContractSchemaV1``, documented above
## ``ExternalCliLockStore``): ``PROG put <KEY>`` takes the request JSON on stdin
## and exits 0 on success, non-zero meaning ``spoFailed``; ``PROG get <KEY>``
## answers ``{"found":true,"value":"<BASE64>"}`` with exit 0 for a hit,
## ``{"found":false}`` with exit 0 or 3 for a miss, and any other non-zero exit
## is a read error the store treats as a miss. Keys: ``lock/…``,
## ``latest/<project>/<repo>``, ``latest-any/<project>``,
## ``evidence/<project>/<repo>``.
##
## What these cases pin:
##
## * a put the program refuses fails ``putLock`` (whichever of the three keys
##   it refuses) and ``putEvidence``;
## * an answer is a hit only when it is a JSON object with ``found: true`` AND a
##   ``value``, under exit 0; everything else reads as "no record";
## * ``latestLockAny`` reads the project-wide pointer, for a repo whose name
##   differs from the project's; evidence lives under its own key;
## * a key that is not a name triple is refused before the program runs;
## * the readability probe: an absent program and a program with no exec bit
##   are named, a program executable by its owner only is fine; the location
##   label is the program's absolute path.
##
## Falsifiable: each case goes red under the mutations of
## ``repro_lock_store.nim`` it names (see ``docs/mutation-registers/``).
##
## Skip rule: ``bash`` missing on PATH (the stub programs are shell scripts).

import std/[base64, options, os, strutils, tempfiles, unittest]

import repro_lock_store
import evidence

proc writeProgram(path, body: string; perms = {fpUserExec, fpUserRead,
    fpUserWrite, fpGroupExec, fpGroupRead, fpOthersExec, fpOthersRead}) =
  writeFile(path, "#!/usr/bin/env bash\n" & body)
  setFilePermissions(path, perms)

const kvStore = """
set -euo pipefail
db="$(dirname "$0")/db"
op="$1"; key="$2"
safe=$(printf '%s' "$key" | tr '/' '_')
if [ "$op" = "put" ]; then
  refuse=$(cat "$db/.refuse-prefix" 2>/dev/null || true)
  if [ -n "$refuse" ] && [ "${key#"$refuse"}" != "$key" ]; then
    echo "refusing $key" >&2
    exit 1
  fi
  json=$(cat)
  printf '%s' "$json" | sed -n 's/.*"value":"\([^"]*\)".*/\1/p' > "$db/$safe"
  printf '%s\n' "$key" >> "$db/.puts"
  exit 0
fi
if [ -f "$db/$safe" ]; then
  printf '{"schema":"reprobuild.lockstore.external-cli.v1","found":true,"value":"%s"}' "$(cat "$db/$safe")"
else
  printf '{"schema":"reprobuild.lockstore.external-cli.v1","found":false}'
fi
"""

proc rec(project, repo, sha, body: string): StoreLockRecord =
  StoreLockRecord(
    key: StoreLockKey(project: project, repo: repo, sha: sha), body: body)

proc sampleEvidence(path: string): seq[WorkspaceVcsEvidence] =
  @[WorkspaceVcsEvidence(
      vcsKind: wvkGit, path: path, op: wvqHeadSha,
      status: wvesResolved, headSha: "0011223344556677889900112233445566778899",
      isClean: true, isPublished: false, diagnostic: "",
      vcsToolDigestHex: "01", observedAtUnixMs: 1_700_000_000_003)]

template withKvStore(body: untyped) =
  let scratch {.inject.} = createTempDir("repro-lockstore-ec-", "")
  defer: removeDir(scratch)
  createDir(scratch / "db")
  writeProgram(scratch / "store.sh", kvStore)
  let store {.inject.} = newExternalCliLockStore(scratch / "store.sh")
  body

proc answerOnGet(scratch, answer: string; code = 0): ExternalCliLockStore =
  ## A program whose ``get`` always prints ``answer`` and exits ``code``.
  let path = scratch / ("answer-" & $code & ".sh")
  writeProgram(path, "if [ \"$1\" = get ]; then printf '%s' " &
    quoteShell(answer) & "; exit " & $code & "; fi\ncat >/dev/null\n")
  newExternalCliLockStore(path)

proc framedB64(): string =
  base64.encode(encodeRecord(rec("proj", "app", "abc", "body\n")))

suite "external-CLI lock store — failed writes are reported":

  test "a refused put of any of the three keys fails putLock":
    # ML66 ML67
    if findExe("bash").len == 0: skip()
    else:
      for prefix in ["lock/", "latest/", "latest-any/"]:
        withKvStore:
          writeFile(scratch / "db" / ".refuse-prefix", prefix)
          let put = store.putLock(rec("proj", "app", "abc", "body\n"))
          check put.outcome == spoFailed
          check "exited 1" in put.diagnostic

  test "a refused evidence put fails putEvidence":
    # ML67
    if findExe("bash").len == 0: skip()
    else:
      withKvStore:
        writeFile(scratch / "db" / ".refuse-prefix", "evidence/")
        check store.putEvidence("proj", "app", sampleEvidence("x")).outcome ==
          spoFailed

suite "external-CLI lock store — only a contract hit is a record":

  test "an answer under exit 0 with found:true and a value is a hit":
    if findExe("bash").len == 0: skip()
    else:
      let scratch = createTempDir("repro-lockstore-ec-", "")
      defer: removeDir(scratch)
      let store = answerOnGet(scratch,
        "{\"found\":true,\"value\":\"" & framedB64() & "\"}")
      let got = store.latestLock("proj", "app")
      check got.isSome
      if got.isSome: check got.get().body == "body\n"

  test "found:false is a miss even when a value rides along":
    # ML68
    if findExe("bash").len == 0: skip()
    else:
      let scratch = createTempDir("repro-lockstore-ec-", "")
      defer: removeDir(scratch)
      let store = answerOnGet(scratch,
        "{\"found\":false,\"value\":\"" & framedB64() & "\"}")
      check store.latestLock("proj", "app").isNone

  test "a non-zero exit other than 3 is a read error, read as a miss":
    # ML69
    if findExe("bash").len == 0: skip()
    else:
      let scratch = createTempDir("repro-lockstore-ec-", "")
      defer: removeDir(scratch)
      let store = answerOnGet(scratch,
        "{\"found\":true,\"value\":\"" & framedB64() & "\"}", code = 2)
      check store.latestLock("proj", "app").isNone
      check store.latestLockAny("proj").isNone

  test "found:true without a value is a miss, not an exception":
    # ML70
    if findExe("bash").len == 0: skip()
    else:
      let scratch = createTempDir("repro-lockstore-ec-", "")
      defer: removeDir(scratch)
      let store = answerOnGet(scratch, "{\"found\":true}")
      check store.latestLock("proj", "app").isNone

  test "an object without `found` is a miss, not an exception":
    # ML71
    if findExe("bash").len == 0: skip()
    else:
      let scratch = createTempDir("repro-lockstore-ec-", "")
      defer: removeDir(scratch)
      let store = answerOnGet(scratch,
        "{\"schema\":\"" & ExternalCliContractSchemaV1 & "\"}")
      check store.latestLock("proj", "app").isNone

suite "external-CLI lock store — keys":

  test "latestLockAny reads the project pointer for a repo not named like the project":
    # ML78
    if findExe("bash").len == 0: skip()
    else:
      withKvStore:
        check store.putLock(rec("proj", "app", "a1", "app\n")).outcome == spoOk
        check store.putLock(rec("proj", "lib", "b2", "lib\n")).outcome == spoOk
        let anyGot = store.latestLockAny("proj")
        check anyGot.isSome
        if anyGot.isSome:
          check anyGot.get().key.repo == "lib"
          check anyGot.get().body == "lib\n"

  test "evidence round-trips under its own key and leaves the lock pointer alone":
    # ML75 ML76
    if findExe("bash").len == 0: skip()
    else:
      withKvStore:
        check store.getEvidence("proj", "app").len == 0
        check store.putLock(rec("proj", "app", "a1", "app\n")).outcome == spoOk
        check store.putEvidence("proj", "app", sampleEvidence(
            "p/app")).outcome == spoOk
        let back = store.getEvidence("proj", "app")
        check back.len == 1
        if back.len == 1: check back[0].path == "p/app"
        let got = store.latestLock("proj", "app")
        check got.isSome
        if got.isSome: check got.get().body == "app\n"

  test "a key that is not a name triple is refused before the program runs":
    # ML79
    if findExe("bash").len == 0: skip()
    else:
      withKvStore:
        check store.putLock(rec("proj", "..", "a1", "x\n")).outcome == spoFailed
        check store.putLock(rec("", "app", "a1", "x\n")).outcome == spoFailed
        check store.putLock(rec("proj", "app", "", "x\n")).outcome == spoFailed
        check not fileExists(scratch / "db" / ".puts")

suite "external-CLI lock store — location and readability":

  test "the location label is the program's absolute path":
    # ML80
    let relative = "repro-lockstore-ec-prog-not-created.sh"
    let store: LockStore = newExternalCliLockStore(relative)
    check store.storeLocationLabel() == getCurrentDir() / relative

  test "an absent program and a program without an exec bit are named":
    # ML72 ML73
    let scratch = createTempDir("repro-lockstore-ec-", "")
    defer: removeDir(scratch)
    let path = scratch / "prog.sh"
    let store: LockStore = newExternalCliLockStore(path)
    let absent = store.readabilityDiagnostic()
    check "does not exist" in absent
    check path in absent
    writeProgram(path, "exit 0\n", {fpUserRead, fpUserWrite, fpGroupRead})
    let notExec = store.readabilityDiagnostic()
    check "not executable" in notExec
    check path in notExec

  test "a program executable by its owner only is readable":
    # ML74
    let scratch = createTempDir("repro-lockstore-ec-", "")
    defer: removeDir(scratch)
    let path = scratch / "prog.sh"
    writeProgram(path, "exit 0\n", {fpUserRead, fpUserWrite, fpUserExec})
    check newExternalCliLockStore(path).readabilityDiagnostic() == ""
