## ``repro_lock_store`` — the git-notes and separate-branch backends' contract
## beyond the plain round-trip.
##
## git-notes attaches each record as a note (``lockStoreNotesRef``) to the
## trigger commit and names the latest one per ``(project, repo)`` and per
## project with refs; evidence rides as a second notes namespace on the
## latest-locked commit. separate-branch commits records onto an orphan branch
## (``separateBranchRef``) with plumbing and a scratch index, so the developer's
## working tree and index are never disturbed. What these cases pin:
##
## * a re-lock at the same key is idempotent (it succeeds again);
## * ``latestLockAny`` resolves the project-wide pointer, for a repo whose name
##   differs from the project's;
## * a refused key leaves the medium untouched (no note, no commit);
## * evidence round-trips through each backend;
## * separate-branch: one record does not displace another repo's, each write
##   is a child of the previous tip (the branch only fast-forwards), the working
##   tree and the real index stay clean, and a failed ref update is reported;
## * both backends name their repository as their location and report an
##   absent repository as absent.
##
## Falsifiable: each case goes red under the mutations of
## ``repro_lock_store.nim`` it names (see ``docs/mutation-registers/``).
##
## Skip rule: ``git`` missing on PATH.

import std/[options, os, osproc, strutils, tempfiles, unittest]

import repro_lock_store
import evidence

proc q(value: string): string = quoteShell(value)

proc git(gitBin, repo, args: string): tuple[code: int; output: string] =
  let res = execCmdEx(q(gitBin) & " -C " & q(repo) & " " & args)
  (code: res.exitCode, output: res.output)

proc mustGit(gitBin, repo, args: string): string =
  let res = git(gitBin, repo, args)
  if res.code != 0:
    checkpoint("git " & args & " failed (" & $res.code & "): " & res.output)
    raise newException(OSError, "git " & args & " failed")
  res.output.strip()

proc initRepo(gitBin, path: string): string =
  ## A repository with one commit; returns that commit's sha.
  createDir(path)
  discard mustGit(gitBin, path, "init -q -b main")
  discard mustGit(gitBin, path, "config user.email tester@example.invalid")
  discard mustGit(gitBin, path, "config user.name Tester")
  writeFile(path / "seed.txt", "seed\n")
  discard mustGit(gitBin, path, "add seed.txt")
  discard mustGit(gitBin, path, "commit -q -m seed")
  mustGit(gitBin, path, "rev-parse HEAD")

proc commitAnother(gitBin, path, name: string): string =
  writeFile(path / name, name & "\n")
  discard mustGit(gitBin, path, "add " & q(name))
  discard mustGit(gitBin, path, "commit -q -m " & q(name))
  mustGit(gitBin, path, "rev-parse HEAD")

proc rec(project, repo, sha, body: string): StoreLockRecord =
  StoreLockRecord(
    key: StoreLockKey(project: project, repo: repo, sha: sha), body: body)

proc sampleEvidence(path: string): seq[WorkspaceVcsEvidence] =
  @[WorkspaceVcsEvidence(
      vcsKind: wvkGit, path: path, op: wvqIsClean,
      status: wvesResolved, headSha: "fedcba9876543210fedcba9876543210fedcba98",
      isClean: false, isPublished: false, diagnostic: "dirty",
      vcsToolDigestHex: "ef", observedAtUnixMs: 1_700_000_000_002)]

template gitBin(): string = findExe("git")

suite "git-notes lock store":

  test "a re-lock at the same key succeeds again and keeps the latest body":
    # ML44
    if gitBin.len == 0: skip()
    else:
      let scratch = createTempDir("repro-lockstore-gn-", "")
      defer: removeDir(scratch)
      let sha = initRepo(gitBin, scratch / "repo")
      let store = newGitNotesLockStore(gitBin, scratch / "repo")
      check store.putLock(rec("proj", "app", sha, "first\n")).outcome == spoOk
      check store.putLock(rec("proj", "app", sha, "first\n")).outcome == spoOk
      check store.putLock(rec("proj", "app", sha, "second\n")).outcome == spoOk
      let got = store.latestLock("proj", "app")
      check got.isSome
      if got.isSome: check got.get().body == "second\n"

  test "latestLockAny resolves the project pointer for a repo not named like the project":
    # ML53
    if gitBin.len == 0: skip()
    else:
      let scratch = createTempDir("repro-lockstore-gn-", "")
      defer: removeDir(scratch)
      let first = initRepo(gitBin, scratch / "repo")
      let second = commitAnother(gitBin, scratch / "repo", "two.txt")
      let store: LockStore = newGitNotesLockStore(gitBin, scratch / "repo")
      check store.putLock(rec("proj", "app", first, "app\n")).outcome == spoOk
      check store.putLock(rec("proj", "lib", second, "lib\n")).outcome == spoOk
      let anyGot = store.latestLockAny("proj")
      check anyGot.isSome
      if anyGot.isSome:
        check anyGot.get().key.repo == "lib"
        check anyGot.get().key.sha == second
        check anyGot.get().body == "lib\n"
      check store.latestLockAny("other").isNone

  test "a refused key attaches no note":
    # ML46
    if gitBin.len == 0: skip()
    else:
      let scratch = createTempDir("repro-lockstore-gn-", "")
      defer: removeDir(scratch)
      let sha = initRepo(gitBin, scratch / "repo")
      let store = newGitNotesLockStore(gitBin, scratch / "repo")
      check store.putLock(rec("", "app", sha, "x\n")).outcome == spoFailed
      check store.putLock(rec("proj", "..", sha, "x\n")).outcome == spoFailed
      let notes = git(gitBin, scratch / "repo",
        "notes --ref " & q(lockStoreNotesRef) & " list")
      check notes.output.strip() == ""

  test "a pointer ref that cannot be updated fails the put":
    # ML47
    if gitBin.len == 0: skip()
    else:
      let scratch = createTempDir("repro-lockstore-gn-", "")
      defer: removeDir(scratch)
      let sha = initRepo(gitBin, scratch / "repo")
      let store = newGitNotesLockStore(gitBin, scratch / "repo")
      # Another writer holds the per-repo pointer's ref lock.
      let lockDir = scratch / "repo" / ".git" / "refs" / "reprobuild" /
        "lockstore" / "proj" / "app"
      createDir(lockDir)
      writeFile(lockDir / "latest.lock", "")
      let put = store.putLock(rec("proj", "app", sha, "x\n"))
      check put.outcome == spoFailed
      check "update-ref" in put.diagnostic

  test "a note that cannot be written fails the put and moves no pointer":
    # ML48
    if gitBin.len == 0: skip()
    else:
      let scratch = createTempDir("repro-lockstore-gn-", "")
      defer: removeDir(scratch)
      let sha = initRepo(gitBin, scratch / "repo")
      let store = newGitNotesLockStore(gitBin, scratch / "repo")
      # Another writer holds the notes ref's lock.
      let notesDir = scratch / "repo" / ".git" / "refs" / "notes" / "reprobuild"
      createDir(notesDir)
      writeFile(notesDir / "locks.lock", "")
      let put = store.putLock(rec("proj", "app", sha, "x\n"))
      check put.outcome == spoFailed
      check "notes add" in put.diagnostic
      check git(gitBin, scratch / "repo",
        "rev-parse --verify --quiet refs/reprobuild/lockstore/proj/app/latest").code != 0

  test "evidence for a repo with no locked commit is refused, naming the key":
    # ML49
    if gitBin.len == 0: skip()
    else:
      let scratch = createTempDir("repro-lockstore-gn-", "")
      defer: removeDir(scratch)
      discard initRepo(gitBin, scratch / "repo")
      let store = newGitNotesLockStore(gitBin, scratch / "repo")
      let put = store.putEvidence("proj", "app", sampleEvidence("p/app"))
      check put.outcome == spoFailed
      check "proj/app" in put.diagnostic
      check store.getEvidence("proj", "app").len == 0

  test "evidence round-trips on the latest-locked commit":
    # ML50
    if gitBin.len == 0: skip()
    else:
      let scratch = createTempDir("repro-lockstore-gn-", "")
      defer: removeDir(scratch)
      let sha = initRepo(gitBin, scratch / "repo")
      let store = newGitNotesLockStore(gitBin, scratch / "repo")
      check store.getEvidence("proj", "app").len == 0
      check store.putLock(rec("proj", "app", sha, "x\n")).outcome == spoOk
      check store.putEvidence("proj", "app", sampleEvidence("p/app")).outcome == spoOk
      let back = store.getEvidence("proj", "app")
      check back.len == 1
      if back.len == 1:
        check back[0].path == "p/app"
        check back[0].diagnostic == "dirty"

  test "location label and readability":
    # ML52
    if gitBin.len == 0: skip()
    else:
      let scratch = createTempDir("repro-lockstore-gn-", "")
      defer: removeDir(scratch)
      let store: LockStore = newGitNotesLockStore(gitBin, scratch / "repo")
      check store.storeLocationLabel() == scratch / "repo"
      let diag = store.readabilityDiagnostic()
      check "does not exist" in diag
      check (scratch / "repo") in diag
      discard initRepo(gitBin, scratch / "repo")
      check store.readabilityDiagnostic() == ""

suite "separate-branch lock store":

  test "a record for one repo does not displace another repo's":
    # ML56
    if gitBin.len == 0: skip()
    else:
      let scratch = createTempDir("repro-lockstore-sb-", "")
      defer: removeDir(scratch)
      discard initRepo(gitBin, scratch / "repo")
      let store = newSeparateBranchLockStore(gitBin, scratch / "repo")
      check store.putLock(rec("proj", "app", "aaa", "app\n")).outcome == spoOk
      check store.putLock(rec("proj", "lib", "bbb", "lib\n")).outcome == spoOk
      let app = store.latestLock("proj", "app")
      check app.isSome
      if app.isSome: check app.get().body == "app\n"
      let lib = store.latestLock("proj", "lib")
      check lib.isSome
      if lib.isSome: check lib.get().body == "lib\n"

  test "each write is a child of the previous tip":
    # ML55
    if gitBin.len == 0: skip()
    else:
      let scratch = createTempDir("repro-lockstore-sb-", "")
      defer: removeDir(scratch)
      discard initRepo(gitBin, scratch / "repo")
      let store = newSeparateBranchLockStore(gitBin, scratch / "repo")
      check store.putLock(rec("proj", "app", "aaa", "one\n")).outcome == spoOk
      let tip1 = mustGit(gitBin, scratch / "repo", "rev-parse " & separateBranchRef)
      check store.putLock(rec("proj", "app", "bbb", "two\n")).outcome == spoOk
      check store.putEvidence("proj", "app", sampleEvidence("e")).outcome == spoOk
      let tip3 = mustGit(gitBin, scratch / "repo", "rev-parse " & separateBranchRef)
      check git(gitBin, scratch / "repo",
        "merge-base --is-ancestor " & tip1 & " " & tip3).code == 0
      check mustGit(gitBin, scratch / "repo",
        "rev-list --count " & separateBranchRef) == "3"

  test "the working tree and the real index stay untouched":
    # ML57 ML58
    if gitBin.len == 0: skip()
    else:
      let scratch = createTempDir("repro-lockstore-sb-", "")
      defer: removeDir(scratch)
      discard initRepo(gitBin, scratch / "repo")
      let store = newSeparateBranchLockStore(gitBin, scratch / "repo")
      check store.putLock(rec("proj", "app", "aaa", "one\n")).outcome == spoOk
      check store.putEvidence("proj", "app", sampleEvidence("e")).outcome == spoOk
      check mustGit(gitBin, scratch / "repo",
        "status --porcelain --untracked-files=all") == ""
      check mustGit(gitBin, scratch / "repo", "rev-parse --abbrev-ref HEAD") == "main"
      check mustGit(gitBin, scratch / "repo", "ls-files") == "seed.txt"

  test "a branch ref that cannot be updated fails the put":
    # ML64
    if gitBin.len == 0: skip()
    else:
      let scratch = createTempDir("repro-lockstore-sb-", "")
      defer: removeDir(scratch)
      discard initRepo(gitBin, scratch / "repo")
      let store = newSeparateBranchLockStore(gitBin, scratch / "repo")
      writeFile(scratch / "repo" / ".git" / "refs" / "heads" /
        "reprobuild-lockstore.lock", "")
      let put = store.putLock(rec("proj", "app", "aaa", "one\n"))
      check put.outcome == spoFailed
      check store.latestLock("proj", "app").isNone

  test "a project pointer on the branch that is not `repo<TAB>sha` is not trusted":
    # ML60
    if gitBin.len == 0: skip()
    else:
      let scratch = createTempDir("repro-lockstore-sb-", "")
      defer: removeDir(scratch)
      let repo = scratch / "repo"
      discard initRepo(gitBin, repo)
      let store = newSeparateBranchLockStore(gitBin, repo)
      check store.putLock(rec("proj", "app", "aaa", "one\n")).outcome == spoOk
      check store.latestLockAny("proj").isSome
      # Rewrite `locks/proj/HEAD` on the branch to a bare repo name, with
      # plumbing and a scratch index, as a foreign writer could.
      let index = "GIT_INDEX_FILE=" & q(scratch / "scratch-index") & " "
      writeFile(scratch / "head", "app\n")
      let tip = mustGit(gitBin, repo, "rev-parse " & separateBranchRef)
      let blob = mustGit(gitBin, repo, "hash-object -w " & q(scratch / "head"))
      for args in ["read-tree " & tip,
                   "update-index --cacheinfo 100644," & blob &
                   ",locks/proj/HEAD"]:
        let res = execCmdEx(index & q(gitBin) & " -C " & q(repo) & " " & args)
        check res.exitCode == 0
      let tree = execCmdEx(index & q(gitBin) & " -C " & q(repo) & " write-tree")
      check tree.exitCode == 0
      let commit = mustGit(gitBin, repo, "commit-tree " & tree.output.strip() &
        " -p " & tip & " -m corrupt")
      discard mustGit(gitBin, repo, "update-ref " & separateBranchRef & " " & commit)
      check store.latestLockAny("proj").isNone
      # The per-repo pointer is still intact.
      check store.latestLock("proj", "app").isSome

  test "evidence round-trips, and a non-name evidence key is refused":
    # ML61 ML62
    if gitBin.len == 0: skip()
    else:
      let scratch = createTempDir("repro-lockstore-sb-", "")
      defer: removeDir(scratch)
      discard initRepo(gitBin, scratch / "repo")
      let store = newSeparateBranchLockStore(gitBin, scratch / "repo")
      check store.getEvidence("proj", "app").len == 0
      check store.putEvidence("proj", "app", sampleEvidence("p/app")).outcome == spoOk
      let back = store.getEvidence("proj", "app")
      check back.len == 1
      if back.len == 1: check back[0].path == "p/app"
      check store.putEvidence("proj", "..", sampleEvidence("x")).outcome == spoFailed
      check store.putEvidence("", "app", sampleEvidence("x")).outcome == spoFailed
      check mustGit(gitBin, scratch / "repo",
        "rev-list --count " & separateBranchRef) == "1"

  test "location label and readability":
    # ML63 ML82
    if gitBin.len == 0: skip()
    else:
      let scratch = createTempDir("repro-lockstore-sb-", "")
      defer: removeDir(scratch)
      let store: LockStore = newSeparateBranchLockStore(gitBin, scratch / "repo")
      check store.storeLocationLabel() == scratch / "repo"
      let diag = store.readabilityDiagnostic()
      check "does not exist" in diag
      check (scratch / "repo") in diag
      discard initRepo(gitBin, scratch / "repo")
      check store.readabilityDiagnostic() == ""
