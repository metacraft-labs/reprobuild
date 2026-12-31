## `CLI/workspace.md` § "`repro workspace disable`", "A deleted tree never
## takes a nested checkout with it": the search for nested checkouts says
## what it could not read, so that a caller can tell "nothing nested" from
## "could not look".
##
## The layout is made with real Git: checkout A at `app/`, which ignores
## `area/`, and checkout B at `app/area/tools/` with a commit no remote has.
##
## A directory that fails to open for the search and opens again for git a
## moment later cannot be arranged from outside a process, because both read
## the same directory with the same rights. Those cases pass
## `nestedCheckoutsWithin` a lister that fails for one directory and is the
## real one for every other; it is the only stand-in here. The cases about
## permissions use the real lister on real modes.

import std/[os, osproc, strutils, tempfiles, unittest]
when defined(posix):
  import std/posix

import repro_test_support/reasoned_skip
import nested_checkouts

const RightsReason = "needs POSIX file modes and an account that is not root"

proc modesBind(): bool =
  ## Whether a file mode keeps this process out of a directory.
  when defined(posix): geteuid() != 0
  else: false

proc git(gitBin: string; args: varargs[string]): string =
  let cmd = quoteShellCommand(@[gitBin, "-c", "user.name=t",
    "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false",
    "-c", "core.hooksPath=" & (getTempDir() / "no-hooks-here")] & @args)
  let (output, code) = execCmdEx(cmd)
  doAssert code == 0, cmd & "\n" & output
  output.strip()

type Layout = object
  gitBin, scratch, app, area, tools, unpushed: string

proc newLayout(gitBin: string): Layout =
  result.gitBin = gitBin
  result.scratch = createTempDir("repro-nested-", "")
  result.app = result.scratch / "app"
  result.area = result.app / "area"
  result.tools = result.area / "tools"
  createDir(result.app)
  discard git(gitBin, "init", "-q", result.app)
  writeFile(result.app / ".gitignore", "area/\n")
  discard git(gitBin, "-C", result.app, "add", ".gitignore")
  discard git(gitBin, "-C", result.app, "commit", "-q", "-m", "seed")
  createDir(result.tools)
  discard git(gitBin, "init", "-q", result.tools)
  writeFile(result.tools / "work.txt", "a commit no remote has\n")
  discard git(gitBin, "-C", result.tools, "add", "work.txt")
  discard git(gitBin, "-C", result.tools, "commit", "-q", "-m", "work")
  result.unpushed = git(gitBin, "-C", result.tools, "rev-parse", "HEAD")

proc toolsIntact(l: Layout): bool =
  dirExists(l.tools / ".git") and fileExists(l.tools / "work.txt") and
    git(l.gitBin, "-C", l.tools, "rev-parse", "HEAD") == l.unpushed

proc failingFor(bad, reason: string): DirectoryLister =
  ## The real lister, except that `bad` cannot be read.
  result = proc (dir: string): seq[ListedEntry] =
    if dir == bad:
      raise newException(OSError, reason)
    listDirectory(dir)

proc undescribed(area: string): DirectoryLister =
  ## The real lister, except that `area` holds one entry, `tools`, which the
  ## system does not describe.
  result = proc (dir: string): seq[ListedEntry] =
    if dir == area:
      return @[ListedEntry(name: "tools", kind: leUnknown,
        reason: "Input/output error")]
    listDirectory(dir)

proc goneOnce(dir: string; times: int): DirectoryLister =
  ## The real lister, except that `dir` is not there the first `times` times.
  var left = new(int)
  left[] = times
  result = proc (asked: string): seq[ListedEntry] =
    if asked == dir and left[] > 0:
      dec left[]
      raiseOSError(OSErrorCode(2), asked)    # ENOENT on every POSIX system
    listDirectory(asked)

proc cleanAsCallersDo(l: Layout; inside: NestedCheckouts): bool =
  ## The rule every caller follows: nothing is deleted while something is
  ## unread, and what was found is excluded. True when the clean ran.
  if inside.unread.len > 0:
    return false
  var args = @["-C", l.app, "clean", "-ffdx"]
  for rel in inside.found:
    args.add("-e")
    args.add(gitCleanExcludePattern(rel))
  discard git(l.gitBin, args)
  true

template withLayout(body: untyped) =
  let gitBin = findExe("git")
  if gitBin.len == 0:
    skip("git is not on PATH; this case uses real Git repositories")
  else:
    let l {.inject.} = newLayout(gitBin)
    defer: removeDir(l.scratch)
    body

suite "the search for nested checkouts names what it could not read":

  test "an unlistable directory is unread and the checkout in it survives":
    withLayout:
      let inside = nestedCheckoutsWithin(l.gitBin, l.app,
        failingFor(l.area, "Too many open files"))
      # Git itself can read the directory, so the clean would reach it.
      let ran = l.cleanAsCallersDo(inside)
      check l.toolsIntact()
      check not ran
      check inside.found.len == 0
      check inside.unread.len == 1
      if inside.unread.len == 1:
        check inside.unread[0].path == l.area
        check inside.unread[0].reason == "Too many open files"

  test "control: the same directory, listed, leaves nothing unread":
    withLayout:
      writeFile(l.app / "area" / "stray.txt", "left over\n")
      let inside = nestedCheckoutsWithin(l.gitBin, l.app)
      check inside.unread.len == 0
      check inside.found == @["area/tools"]
      check l.cleanAsCallersDo(inside)
      check l.toolsIntact()
      check not fileExists(l.area / "stray.txt")

  test "one unread directory does not hide what is found elsewhere":
    withLayout:
      let other = l.app / "area" / "closed"
      createDir(other)
      let inside = nestedCheckoutsWithin(l.gitBin, l.app,
        failingFor(other, "Input/output error"))
      check inside.found == @["area/tools"]
      check inside.unread.len == 1

  test "an entry the system does not describe is unread":
    withLayout:
      let inside = nestedCheckoutsWithin(l.gitBin, l.app, undescribed(l.area))
      check inside.found.len == 0
      check inside.unread.len == 1
      if inside.unread.len == 1:
        check inside.unread[0].path == l.tools

  test "a directory of mode 000 is unread":
    if not modesBind():
      skip(RightsReason)
    else:
      withLayout:
        setFilePermissions(l.area, {})
        defer: setFilePermissions(l.area, {fpUserRead, fpUserWrite, fpUserExec})
        let inside = nestedCheckoutsWithin(l.gitBin, l.app)
        check inside.found.len == 0
        check inside.unread.len == 1
        if inside.unread.len == 1:
          check inside.unread[0].path == l.area
          check inside.unread[0].reason == "Permission denied"
          check inside.unread[0].closed == l.area

  test "the closed directory is the one above when that one is closed":
    if not modesBind():
      skip(RightsReason)
    else:
      withLayout:
        let below = l.area / "below"
        createDir(below)
        setFilePermissions(l.area, {fpUserRead})
        defer: setFilePermissions(l.area, {fpUserRead, fpUserWrite, fpUserExec})
        let inside = nestedCheckoutsWithin(l.gitBin, l.app)
        check inside.unread.len == 2
        for path in inside.unread:
          check path.closed == l.area

  test "a directory that goes while the tree is read starts the search again":
    when defined(posix):
      withLayout:
        let once = nestedCheckoutsWithin(l.gitBin, l.app, goneOnce(l.area, 1))
        check once.unread.len == 0
        check once.found == @["area/tools"]
        let always = nestedCheckoutsWithin(l.gitBin, l.app,
          goneOnce(l.area, 100))
        check always.unread.len == 1
        if always.unread.len == 1:
          check always.unread[0].vanished
    else:
      skip("the reason is told apart on POSIX only")

  test "a checkout whose directory can be listed and not searched is found":
    if not modesBind():
      skip(RightsReason)
    else:
      withLayout:
        setFilePermissions(l.tools, {fpUserRead})
        defer: setFilePermissions(l.tools,
          {fpUserRead, fpUserWrite, fpUserExec})
        let inside = nestedCheckoutsWithin(l.gitBin, l.app)
        check inside.found == @["area/tools"]

  test "a link to a directory is neither followed nor unread":
    when defined(posix):
      withLayout:
        let outside = l.scratch / "outside"
        createDir(outside)
        createSymlink(outside, l.app / "linked")
        createSymlink(l.scratch / "nowhere", l.app / "dangling")
        let inside = nestedCheckoutsWithin(l.gitBin, l.app)
        check inside.unread.len == 0
        check inside.found == @["area/tools"]
    else:
      skip("needs symbolic links")

  test "a tree that is not there holds nothing and nothing unread":
    let missing = getTempDir() / "repro-nested-not-there"
    check not dirExists(missing)
    let inside = nestedCheckoutsWithin("", missing)
    check inside.found.len == 0
    check inside.unread.len == 0

  test "the refusal names the directory, the reason and what to do":
    let text = unreadPathsRefusal([
      UnreadPath(path: "/w/app/my area", reason: "Permission denied",
        closed: "/w/app")], "run it again")
    check "'/w/app/my area' (Permission denied)" in text
    check "`chmod u+rwx /w/app`" in text
    check text.endsWith(", then run it again")
    # No rights to change: the remedy does not name `chmod`.
    let busy = unreadPathsRefusal([
      UnreadPath(path: "/w/a", reason: "Too many open files")], "x")
    check "chmod" notin busy
    check "remove the cause named above, then x" in busy
    let moving = unreadPathsRefusal([
      UnreadPath(path: "/w/a", reason: "No such file or directory",
        vanished: true)], "x")
    check "stop what is writing to the tree, then x" in moving
    var many: seq[UnreadPath]
    for i in 1 .. 7:
      many.add(UnreadPath(path: "/w/d" & $i, reason: "Permission denied"))
    let long = unreadPathsRefusal(many, "x")
    check "/w/d5 " in long
    check "/w/d6" notin long
    check "and 2 more" in long
