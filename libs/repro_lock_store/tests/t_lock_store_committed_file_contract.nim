## ``repro_lock_store`` — the committed-file backend's contract beyond the
## plain round-trip.
##
## The committed-file backend keeps lock records as files under ``baseDir`` with
## a plain-text "latest" pointer per ``(project, repo)`` and per project. What
## these cases pin, each from the backend's doc comments and RA-32:
##
## * a key that is not a ``(project, repo, sha)`` NAME triple is refused before
##   any path is built — an empty project, a traversal repo — and so is an
##   evidence key that is not a ``(project, repo)`` name pair;
## * a sha is one path component: a sha spelled like a path never writes
##   outside its repo's directory;
## * ``latestLockAny`` follows the project pointer to the repo it names, and a
##   pointer that is not ``repo<TAB>sha`` is not trusted; a pointer whose record
##   is missing reads as "no record", not as an exception;
## * evidence round-trips per ``(project, repo)``;
## * the location label is the absolute store root, and the readability probe
##   names an absent root as absent.
##
## Falsifiable: each case goes red under the mutations of
## ``repro_lock_store.nim`` it names (see ``docs/mutation-registers/``).

import std/[options, os, strutils, tempfiles, unittest]

import repro_lock_store
import evidence

when defined(posix):
  from std/posix import geteuid

proc rec(project, repo, sha: string; body = "[[repo]]\n"): StoreLockRecord =
  StoreLockRecord(
    key: StoreLockKey(project: project, repo: repo, sha: sha), body: body)

proc sampleEvidence(path: string): seq[WorkspaceVcsEvidence] =
  @[WorkspaceVcsEvidence(
      vcsKind: wvkGit, path: path, op: wvqIsPublished,
      status: wvesResolved, headSha: "89abcdef0123456789abcdef0123456789abcdef",
      isClean: true, isPublished: true, diagnostic: "",
      vcsToolDigestHex: "cd", observedAtUnixMs: 1_700_000_000_001)]

proc filesUnder(dir: string): seq[string] =
  for path in walkDirRec(dir, relative = true):
    result.add(path.replace('\\', '/'))

suite "committed-file lock store — keys are names, not paths":

  test "an empty project is refused and nothing is written":
    # ML31
    let scratch = createTempDir("repro-lockstore-cf-", "")
    defer: removeDir(scratch)
    let store = newCommittedFileLockStore(scratch / "store")
    let put = store.putLock(rec("", "repo", "abc"))
    check put.outcome == spoFailed
    check not dirExists(scratch / "store" / "locks")

  test "a repo named `..` is refused and nothing is written":
    # ML32
    let scratch = createTempDir("repro-lockstore-cf-", "")
    defer: removeDir(scratch)
    let store = newCommittedFileLockStore(scratch / "store")
    for repo in ["..", "a/../b", "/abs", "trailing/"]:
      let put = store.putLock(rec("proj", repo, "abc"))
      check put.outcome == spoFailed
    check not dirExists(scratch / "store" / "locks")

  test "a sha spelled like a path stays one file inside its repo directory":
    # ML39
    let scratch = createTempDir("repro-lockstore-cf-", "")
    defer: removeDir(scratch)
    let store = newCommittedFileLockStore(scratch / "store")
    let sha = "../../escaped"
    check store.putLock(rec("proj", "repo", sha, "body\n")).outcome == spoOk
    for path in filesUnder(scratch / "store"):
      check path.startsWith("locks/proj/")
      if path.startsWith("locks/proj/repo/"):
        check path.count('/') == 3 # locks/proj/repo/<one component>
    let got = store.latestLock("proj", "repo")
    check got.isSome
    if got.isSome:
      check got.get().key.sha == sha
      check got.get().body == "body\n"

  test "an evidence key that is not a name pair is refused":
    # ML37
    let scratch = createTempDir("repro-lockstore-cf-", "")
    defer: removeDir(scratch)
    let store = newCommittedFileLockStore(scratch / "store")
    check store.putEvidence("", "repo", sampleEvidence("x")).outcome == spoFailed
    check store.putEvidence("proj", "..", sampleEvidence("x")).outcome == spoFailed
    check not dirExists(scratch / "store" / "evidence")

suite "committed-file lock store — latest pointers":

  test "latestLockAny follows the project pointer to the repo it names":
    let scratch = createTempDir("repro-lockstore-cf-", "")
    defer: removeDir(scratch)
    let store = newCommittedFileLockStore(scratch / "store")
    check store.putLock(rec("proj", "first", "111", "first\n")).outcome == spoOk
    check store.putLock(rec("proj", "second", "222", "second\n")).outcome == spoOk
    let anyGot = store.latestLockAny("proj")
    check anyGot.isSome
    if anyGot.isSome:
      check anyGot.get().key.repo == "second"
      check anyGot.get().body == "second\n"
    # The per-repo pointer of the earlier repo is untouched.
    let first = store.latestLock("proj", "first")
    check first.isSome
    if first.isSome: check first.get().key.sha == "111"

  test "a project pointer that is not `repo<TAB>sha` is not trusted":
    # ML36
    let scratch = createTempDir("repro-lockstore-cf-", "")
    defer: removeDir(scratch)
    let store = newCommittedFileLockStore(scratch / "store")
    check store.putLock(rec("proj", "repo", "333")).outcome == spoOk
    writeFile(scratch / "store" / "locks" / "proj" / "HEAD", "repo\n")
    check store.latestLockAny("proj").isNone

  test "a pointer whose record file is gone reads as no record":
    # ML42
    let scratch = createTempDir("repro-lockstore-cf-", "")
    defer: removeDir(scratch)
    let store = newCommittedFileLockStore(scratch / "store")
    check store.putLock(rec("proj", "repo", "444")).outcome == spoOk
    removeFile(scratch / "store" / "locks" / "proj" / "repo" / "444.rec")
    check store.latestLock("proj", "repo").isNone
    check store.latestLockAny("proj").isNone

suite "committed-file lock store — evidence":

  test "evidence round-trips per (project, repo) and is absent elsewhere":
    # ML38
    let scratch = createTempDir("repro-lockstore-cf-", "")
    defer: removeDir(scratch)
    let store = newCommittedFileLockStore(scratch / "store")
    check store.getEvidence("proj", "repo").len == 0
    check store.putEvidence("proj", "repo", sampleEvidence("p/a")).outcome == spoOk
    let back = store.getEvidence("proj", "repo")
    check back.len == 1
    if back.len == 1: check back[0].path == "p/a"
    check store.getEvidence("proj", "other").len == 0

suite "committed-file lock store — location and readability":

  test "the location label is the absolute store root":
    # ML41 ML43
    let relative = "repro-lockstore-cf-relative-root-not-created"
    let store: LockStore = newCommittedFileLockStore(relative)
    check store.storeLocationLabel().isAbsolute
    check store.storeLocationLabel() == getCurrentDir() / relative
    check not dirExists(relative) # naming a root creates nothing

  test "an absent root is named as absent; a present empty one is readable":
    # ML30 ML40
    let scratch = createTempDir("repro-lockstore-cf-", "")
    defer: removeDir(scratch)
    let store: LockStore = newCommittedFileLockStore(scratch / "missing")
    let diag = store.readabilityDiagnostic()
    check "does not exist" in diag
    check (scratch / "missing") in diag
    createDir(scratch / "missing")
    check store.readabilityDiagnostic() == ""

  test "an existing but unreadable root or `locks/` subtree is reported, not read as empty":
    # ML27 ML28 ML29. Permission bits do not bind root, so this case can only
    # be observed by an unprivileged user; under root it is skipped.
    when defined(posix):
      if geteuid() == 0:
        skip()
      else:
        let scratch = createTempDir("repro-lockstore-cf-", "")
        let root = scratch / "store"
        let store: LockStore = newCommittedFileLockStore(root)
        check store.putLock(rec("proj", "repo", "555")).outcome == spoOk
        check store.readabilityDiagnostic() == ""
        const everything = {fpUserRead, fpUserWrite, fpUserExec}
        defer:
          # Parent first: `locks/` cannot be reached under a mode-000 root.
          setFilePermissions(root, everything)
          setFilePermissions(root / "locks", everything)
          removeDir(scratch)

        setFilePermissions(root / "locks", {})
        let locksDiag = store.readabilityDiagnostic()
        check "`locks/` subtree exists but cannot be read" in locksDiag
        check (root / "locks") in locksDiag
        setFilePermissions(root / "locks", everything)

        setFilePermissions(root, {})
        let rootDiag = store.readabilityDiagnostic()
        check "exists but cannot be read" in rootDiag
        check root in rootDiag
    else:
      skip()
