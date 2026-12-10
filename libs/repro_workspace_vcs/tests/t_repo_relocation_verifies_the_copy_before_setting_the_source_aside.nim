## The checks a checkout relocation leans on before it sets the source aside,
## each tested from its documented contract:
##
## * `treeDifference`: "" only when the copy holds exactly the source's
##   entries -- same kind, same mode, same symlink target, same bytes -- else
##   the FIRST difference, named by its path;
## * `sameState`: "" when two captures describe the same checkout, else the
##   first mismatching capture, named;
## * `relocatedWorktreePath`: a linked worktree inside the moved checkout
##   travelled with it (under either spelling of the source); one outside
##   did not move;
## * `retainedSourcePath`: `<source>.relocated-<UTC stamp>`, with a numeric
##   suffix from 2 when that name is taken;
## * `blobSampleSatisfied` / `isBoilerplatePath`: the rename-candidate quorum
##   (`min(relocationBlobQuorum, sampled)`, never on an empty sample) and the
##   template files that never count towards it.

import std/[os, strutils, tempfiles, times, unittest]

import repo_relocation

proc tree(root: string) =
  createDir(root / "sub")
  writeFile(root / "a.txt", "alpha\n")
  writeFile(root / "sub" / "b.txt", "bravo\n")
  createSymlink("a.txt", root / "link")

suite "relocation checks":
  test "an exact copy has no difference":
    let scratch = createTempDir("relocation-", "")
    defer: removeDir(scratch)
    tree(scratch / "src")
    tree(scratch / "dst")
    check treeDifference(scratch / "src", scratch / "dst") == ""

  test "same size, different bytes: the content difference is named":
    let scratch = createTempDir("relocation-", "")
    defer: removeDir(scratch)
    tree(scratch / "src")
    tree(scratch / "dst")
    writeFile(scratch / "dst" / "sub" / "b.txt", "BRAVO\n")
    check treeDifference(scratch / "src", scratch / "dst") ==
      "'sub/b.txt' differs in content"

  test "a different mode is a difference":
    let scratch = createTempDir("relocation-", "")
    defer: removeDir(scratch)
    tree(scratch / "src")
    tree(scratch / "dst")
    setFilePermissions(scratch / "dst" / "a.txt",
      {fpUserRead, fpUserWrite, fpUserExec})
    setFilePermissions(scratch / "src" / "a.txt", {fpUserRead, fpUserWrite})
    check treeDifference(scratch / "src", scratch / "dst") ==
      "'a.txt' differs in permissions (0600 vs 0700)"

  test "a symlink with another target is a difference":
    let scratch = createTempDir("relocation-", "")
    defer: removeDir(scratch)
    tree(scratch / "src")
    tree(scratch / "dst")
    removeFile(scratch / "dst" / "link")
    createSymlink("sub/b.txt", scratch / "dst" / "link")
    check treeDifference(scratch / "src", scratch / "dst") ==
      "'link' differs in its symlink target ('a.txt' vs 'sub/b.txt')"

  test "a missing entry and an extra entry are named":
    let scratch = createTempDir("relocation-", "")
    defer: removeDir(scratch)
    tree(scratch / "src")
    tree(scratch / "dst")
    removeFile(scratch / "dst" / "sub" / "b.txt")
    check treeDifference(scratch / "src", scratch / "dst") ==
      "'sub/b.txt' is missing from the copy"
    writeFile(scratch / "dst" / "sub" / "b.txt", "bravo\n")
    writeFile(scratch / "dst" / "extra", "")
    check treeDifference(scratch / "src", scratch / "dst") ==
      "'extra' is in the copy but not in the source"

  test "two captures differing only in their stashes are not the same state":
    let a = CheckoutCapture(ok: true, headSha: "a".repeat(40),
      currentBranch: "main", refs: @["x refs/heads/main"],
      stashes: @["stash@{0}: WIP on main: work"])
    var b = a
    check sameState(a, b) == ""
    b.stashes = @[]
    check sameState(a, b) == "stash entries (1 vs 0)"
    b = a
    b.porcelain = @[" M file"]
    check sameState(a, b) == "working-tree status (0 vs 1 changed path(s))"

  test "a worktree inside the source moved with it; a neighbour sharing its prefix did not":
    check relocatedWorktreePath("/w/app/wt", "/w/app", "/w/renamed") ==
      "/w/renamed/wt"
    check relocatedWorktreePath("/w/app", "/w/app", "/w/renamed") ==
      "/w/renamed"
    check relocatedWorktreePath("/w/app-wt", "/w/app", "/w/renamed") ==
      "/w/app-wt"
    check relocatedWorktreePath("/elsewhere/wt", "/w/app", "/w/renamed") ==
      "/elsewhere/wt"
    check relocatedWorktreePath("/real/app/wt", "/w/app", "/w/renamed",
      canonicalSource = "/real/app") == "/w/renamed/wt"
    check relocatedWorktreePath("/elsewhere/wt", "/w/app", "/w/renamed",
      canonicalSource = "") == "/elsewhere/wt"

  test "the retained source is stamped in UTC and numbered from 2 when taken":
    let scratch = createTempDir("relocation-", "")
    defer: removeDir(scratch)
    let source = scratch / "app"
    let stamp = dateTime(2026, mDec, 10, 9, 8, 7, zone = utc())
    let first = retainedSourcePath(source, stamp)
    check first == source & ".relocated-20261210T090807Z"
    createDir(first)
    check retainedSourcePath(source, stamp) == first & "-2"
    writeFile(first & "-2", "")
    check retainedSourcePath(source, stamp) == first & "-3"

  test "the blob quorum is capped at the sample and never met by an empty one":
    check not blobSampleSatisfied(0, 0)
    check blobSampleSatisfied(1, 1)
    check not blobSampleSatisfied(1, 2)
    check blobSampleSatisfied(2, 2)
    check blobSampleSatisfied(relocationBlobQuorum, relocationBlobQuorum + 5)
    check not blobSampleSatisfied(relocationBlobQuorum - 1,
      relocationBlobQuorum + 5)

  test "template files are boilerplate whatever their case; ordinary sources are not":
    for path in ["LICENSE", "sub/License.md", "COPYING.LESSER",
        "docs/code_of_conduct.md", "notice", ".gitignore", "a/.editorconfig"]:
      checkpoint(path)
      check isBoilerplatePath(path)
    for path in ["src/main.nim", "README.md", "src/licensing.nim"]:
      checkpoint(path)
      check not isBoilerplatePath(path)
