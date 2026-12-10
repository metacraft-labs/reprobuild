## `atomicFastForward` is the failure-atomic fast-forward shared by ordinary
## and role-targeted sync. Its contract, from the module's own header:
##
## * only a proven-clean checkout enters the rollback boundary, so a dirty
##   tree, flagged index entries, a status that cannot be read, a local
##   ignored path colliding with an upstream addition and a pre-existing
##   untracked path are all refused BEFORE anything is mutated;
## * a merge that fails is rolled back: the additions it left are cleaned,
##   HEAD is reset to where it was, and the diagnostic says whether that
##   restoration succeeded (and, when it did not, the exact commands that
##   restore the pre-sync state).
##
## The runner is the caller's: these cases drive a real git repository
## through it, and stand in for git only where the case is a git failure
## (a merge that fails after moving HEAD, a reset that fails).

import std/[os, osproc, streams, strutils, tempfiles, unittest]

import git_fast_forward

proc sh(cwd: string; args: varargs[string]): string =
  var cmd = "git -C " & quoteShell(cwd) &
    " -c user.name=t -c user.email=t@t.invalid -c commit.gpgsign=false"
  for a in args: cmd.add(" " & quoteShell(a))
  let (output, code) = execCmdEx(cmd)
  doAssert code == 0, cmd & "\n" & output
  output.strip()

proc realGit(args: seq[string]; query: bool): FastForwardGitResult =
  ## stdout separately from diagnostics, as the runner contract requires.
  let p = startProcess("git", args = args, options = {poUsePath})
  let output = p.outputStream.readAll()
  let diagnostic = p.errorStream.readAll()
  let code = p.waitForExit()
  p.close()
  (code, output, diagnostic)

type Fixture = object
  scratch, repo, oldHead, target: string

proc fixture(extra: proc(repo: string) = nil): Fixture =
  ## `main` at commit A (tracked `base`); branch `next` one commit ahead,
  ## adding `added` (plus whatever `extra` commits on `next`).
  result.scratch = createTempDir("atomic-ff-", "")
  result.repo = result.scratch / "repo"
  createDir(result.repo)
  discard sh(result.repo, "init", "-q", "-b", "main")
  writeFile(result.repo / "base", "base\n")
  discard sh(result.repo, "add", "base")
  discard sh(result.repo, "commit", "-q", "-m", "A")
  result.oldHead = sh(result.repo, "rev-parse", "HEAD")
  discard sh(result.repo, "checkout", "-q", "-b", "next")
  writeFile(result.repo / "added", "added\n")
  discard sh(result.repo, "add", "added")
  if extra != nil: extra(result.repo)
  discard sh(result.repo, "commit", "-q", "-m", "B")
  result.target = sh(result.repo, "rev-parse", "HEAD")
  discard sh(result.repo, "checkout", "-q", "main")

proc head(f: Fixture): string = sh(f.repo, "rev-parse", "HEAD")

const RefusedBefore = "fast-forward refused before mutation: "

suite "atomicFastForward":
  test "a clean checkout is fast-forwarded and reported ok":
    let f = fixture()
    defer: removeDir(f.scratch)
    let res = atomicFastForward(f.repo, "next", realGit)
    check res.ok
    check not res.refused
    check f.head == f.target
    check fileExists(f.repo / "added")

  test "a dirty working tree is refused and nothing moves":
    let f = fixture()
    defer: removeDir(f.scratch)
    writeFile(f.repo / "base", "edited\n")
    let res = atomicFastForward(f.repo, "next", realGit)
    check not res.ok
    check res.refused
    check res.diagnostic == RefusedBefore & "index or working tree is dirty"
    check f.head == f.oldHead
    check readFile(f.repo / "base") == "edited\n"

  test "a skip-worktree entry is refused: it would prevent a safe restoration":
    let f = fixture()
    defer: removeDir(f.scratch)
    discard sh(f.repo, "update-index", "--skip-worktree", "base")
    let res = atomicFastForward(f.repo, "next", realGit)
    check res.refused
    check res.diagnostic.startsWith(RefusedBefore & "index entries with " &
      "skip-worktree or assume-unchanged flags")
    check f.head == f.oldHead

  test "a status that cannot be read is refused, never taken as clean":
    let f = fixture()
    defer: removeDir(f.scratch)
    let failingStatus = proc(args: seq[string]; query: bool):
        FastForwardGitResult {.closure, gcsafe.} =
      if "status" in args: (128, "", "fatal: simulated status failure\n")
      else: realGit(args, query)
    let res = atomicFastForward(f.repo, "next", failingStatus)
    check res.refused
    check res.diagnostic.startsWith(RefusedBefore & "cannot verify original")
    check "simulated status failure" in res.diagnostic
    check f.head == f.oldHead

  test "a local ignored file at an upstream-added path is refused by name":
    let f = fixture(proc(repo: string) =
      writeFile(repo / "gen", "tracked upstream\n")
      discard sh(repo, "add", "-f", "gen"))
    defer: removeDir(f.scratch)
    writeFile(f.repo / ".git" / "info" / "exclude", "gen\n")
    writeFile(f.repo / "gen", "local, ignored\n")
    let res = atomicFastForward(f.repo, "next", realGit)
    check res.refused
    check res.diagnostic == RefusedBefore & "ignored path 'gen' collides " &
      "with upstream path 'gen'; move it aside before retrying"
    check readFile(f.repo / "gen") == "local, ignored\n"
    check f.head == f.oldHead

  test "a local ignored file BENEATH an upstream-added file path is refused as a collision":
    let f = fixture(proc(repo: string) =
      writeFile(repo / "out", "a file upstream\n")
      discard sh(repo, "add", "out"))
    defer: removeDir(f.scratch)
    writeFile(f.repo / ".git" / "info" / "exclude", "out/\n")
    createDir(f.repo / "out")
    writeFile(f.repo / "out" / "local.o", "ignored build output\n")
    let res = atomicFastForward(f.repo, "next", realGit)
    check res.refused
    check res.diagnostic == RefusedBefore & "ignored path 'out/local.o' " &
      "collides with upstream path 'out'; move it aside before retrying"
    check fileExists(f.repo / "out" / "local.o")

  test "a pre-existing untracked path that git status cannot see is refused":
    # git does not show an empty directory, so the checkout reads as clean.
    let f = fixture()
    defer: removeDir(f.scratch)
    createDir(f.repo / "added")
    let res = atomicFastForward(f.repo, "next", realGit)
    check res.refused
    check res.diagnostic == RefusedBefore & "pre-existing path 'added' " &
      "prevents safe restoration; move it aside before retrying"
    check dirExists(f.repo / "added")
    check f.head == f.oldHead

  test "a merge that fails after moving HEAD is rolled back, additions and all":
    let f = fixture()
    defer: removeDir(f.scratch)
    let failAfterMerge = proc(args: seq[string]; query: bool):
        FastForwardGitResult {.closure, gcsafe.} =
      if "merge" in args:
        discard realGit(args, query)
        (1, "", "error: simulated failure after the checkout\n")
      else: realGit(args, query)
    let res = atomicFastForward(f.repo, "next", failAfterMerge)
    check not res.ok
    check not res.refused
    check res.diagnostic.startsWith("git merge --ff-only exited 1: ")
    check res.diagnostic.endsWith("; original HEAD, index and worktree restored")
    check f.head == f.oldHead
    check not fileExists(f.repo / "added")
    check sh(f.repo, "status", "--porcelain=v1", "--untracked-files=all") == ""

  test "an addition a failed merge left untracked is cleaned, though HEAD never moved":
    let f = fixture()
    defer: removeDir(f.scratch)
    let repo = f.repo
    let leaveAddition = proc(args: seq[string]; query: bool):
        FastForwardGitResult {.closure, gcsafe.} =
      if "merge" in args:
        writeFile(repo / "added", "half-written\n")
        (1, "", "error: simulated interrupted checkout\n")
      else: realGit(args, query)
    let res = atomicFastForward(f.repo, "next", leaveAddition)
    check not res.ok
    check res.diagnostic.endsWith("; original HEAD, index and worktree restored")
    check not fileExists(f.repo / "added")
    check f.head == f.oldHead

  test "a restoration that fails says so, and names the commands that finish it":
    let f = fixture()
    defer: removeDir(f.scratch)
    let resetFails = proc(args: seq[string]; query: bool):
        FastForwardGitResult {.closure, gcsafe.} =
      if "merge" in args:
        discard realGit(args, query)
        (1, "", "error: simulated failure after the checkout\n")
      elif "reset" in args:
        (128, "", "fatal: simulated reset failure\n")
      else: realGit(args, query)
    let res = atomicFastForward(f.repo, "next", resetFails)
    check not res.ok
    check "restoration FAILED; worktree may be half-applied" in res.diagnostic
    check "simulated reset failure" in res.diagnostic
    check res.diagnostic.endsWith(quoteShellCommand(
      ["git", "-C", f.repo, "reset", "--hard", f.oldHead]) & "'")
    check not res.diagnostic.endsWith("restored")
