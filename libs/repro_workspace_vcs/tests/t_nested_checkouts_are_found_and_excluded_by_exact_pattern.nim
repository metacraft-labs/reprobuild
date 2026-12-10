## `nestedCheckoutsWithin` lists the checkouts a recursive delete of a working
## tree would take with it: every nested directory with a `.git` entry,
## outermost only, relative to the tree with `/` separators -- except the
## tree's own submodules, which the walk enters and judges against the
## submodule's own index. It never follows a symbolic link.
##
## `gitCleanExcludePattern` is the `git clean -e` pattern that matches exactly
## one such directory, with glob metacharacters and spaces escaped. The last
## case hands the pattern to git itself.

import std/[algorithm, os, osproc, strutils, tempfiles, unittest]

import nested_checkouts

proc git(cwd: string; args: varargs[string]): string =
  var cmd = "git -C " & quoteShell(cwd) &
    " -c user.name=t -c user.email=t@t.invalid -c commit.gpgsign=false" &
    " -c protocol.file.allow=always"
  for a in args: cmd.add(" " & quoteShell(a))
  let (output, code) = execCmdEx(cmd)
  doAssert code == 0, cmd & "\n" & output
  output.strip()

proc newRepo(dir: string) =
  createDir(dir)
  discard git(dir, "init", "-q", "-b", "main")
  writeFile(dir / "README", dir.lastPathPart & "\n")
  discard git(dir, "add", "README")
  discard git(dir, "commit", "-q", "-m", "init")

let gitBin = findExe("git")

suite "nested checkouts":
  test "a hand-made clone is reported; the tree's own submodule is not, but a clone inside it is":
    let scratch = createTempDir("nested-checkouts-", "")
    defer: removeDir(scratch)
    let upstream = scratch / "upstream-sub"
    newRepo(upstream)
    let tree = scratch / "app"
    newRepo(tree)
    discard git(tree, "submodule", "add", "-q", upstream, "libs/sub")
    discard git(tree, "commit", "-q", "-m", "add submodule")
    # a repository somebody cloned by hand inside the tree
    newRepo(tree / "tools" / "helper")
    # and one inside the submodule's own working tree
    newRepo(tree / "libs" / "sub" / "inner")
    let found = nestedCheckoutsWithin(gitBin, tree).sorted()
    check found == @["libs/sub/inner", "tools/helper"]

  test "outermost only: a checkout inside a nested checkout belongs to it":
    let scratch = createTempDir("nested-checkouts-", "")
    defer: removeDir(scratch)
    let tree = scratch / "app"
    newRepo(tree)
    newRepo(tree / "b")
    newRepo(tree / "b" / "c")
    check nestedCheckoutsWithin(gitBin, tree) == @["b"]

  test "without a git binary every nested checkout counts, submodules included":
    let scratch = createTempDir("nested-checkouts-", "")
    defer: removeDir(scratch)
    let upstream = scratch / "upstream-sub"
    newRepo(upstream)
    let tree = scratch / "app"
    newRepo(tree)
    discard git(tree, "submodule", "add", "-q", upstream, "sub")
    check nestedCheckoutsWithin("", tree) == @["sub"]
    check nestedCheckoutsWithin(gitBin, tree).len == 0

  test "a symbolic link to a checkout is not followed, and a missing tree has none":
    let scratch = createTempDir("nested-checkouts-", "")
    defer: removeDir(scratch)
    let elsewhere = scratch / "elsewhere"
    newRepo(elsewhere)
    let tree = scratch / "app"
    newRepo(tree)
    createSymlink(elsewhere, tree / "linked")
    check nestedCheckoutsWithin(gitBin, tree).len == 0
    check nestedCheckoutsWithin(gitBin, scratch / "does-not-exist").len == 0

  test "the exclude pattern is anchored, escapes glob characters and spaces, and ends in a slash":
    check gitCleanExcludePattern("tools/helper") == "/tools/helper/"
    check gitCleanExcludePattern("a b") == "/a\\ b/"
    check gitCleanExcludePattern("x*y?z[1]") == "/x\\*y\\?z\\[1\\]/"
    check gitCleanExcludePattern("back\\slash") == "/back\\\\slash/"
    check gitCleanExcludePattern("#hash") == "/#hash/"

  test "git clean -e with the pattern keeps exactly that directory and nothing it merely resembles":
    let scratch = createTempDir("nested-checkouts-", "")
    defer: removeDir(scratch)
    let tree = scratch / "app"
    newRepo(tree)
    for dir in ["keep*", "keepme", "keep"]:
      createDir(tree / dir)
      writeFile(tree / dir / "f", "x")
    discard git(tree, "clean", "-ffdx", "-e", gitCleanExcludePattern("keep*"))
    check fileExists(tree / "keep*" / "f")
    check not dirExists(tree / "keepme")
    check not dirExists(tree / "keep")
