## "Another checkout of the same repository" (``workspace_siblings``'
## ``isAnotherCheckoutOf`` and the remote-URL identity it compares).
##
## A sibling's ``uses:`` that names the project being solved is a back-edge,
## and sibling discovery, which runs from the sibling's directory, can land
## it on a DIFFERENT checkout of the root's repository at another revision.
## The lock fold and the recipe compile both ask ``isAnotherCheckoutOf``
## whether the directory they reached is such a checkout, and resolve it to
## the root when it is. The end-to-end behaviour is pinned by
## ``tests/integration/t_lock_refresh_folds_uses_sibling_producer_deps.nim``
## (``t_lock_refresh_resolves_a_uses_back_edge_to_the_root_being_solved``);
## this file pins the predicate's edges, because each wrong answer has a
## different cost:
##
## - a false "same" resolves a DIFFERENT repository to the root, so its
##   recipe vanishes from the solve and its pin from the lock. The cases that
##   must say "different" are therefore the ones that look most alike: a
##   namesake repository, a different project of the same repository, and a
##   relative local remote URL, whose text names different repositories when
##   read from different checkouts;
## - a false "different" leaves the old resolution in place (the stale
##   checkout's recipe is read). The cases that must say "same" are the
##   layouts that occur: a linked worktree (with an absolute or a relative
##   ``gitdir``) and a clone whose remote is spelled differently.
##
## No mocks: real repositories and worktrees made by the ``git`` on PATH, in
## a private temporary directory. The relative-``gitdir`` worktree is a real
## ``git worktree add`` whose ``.git`` file is then rewritten to the relative
## form ``git worktree add --relative-paths`` writes, because that flag needs
## git 2.48 and the predicate must not depend on the host's git.

import std/[os, osproc, strutils, tempfiles, unittest]

import repro_core/workspace_siblings

proc git(dir: string; args: openArray[string]) =
  var cmd = "git -C " & quoteShell(dir)
  for arg in args: cmd.add(" " & quoteShell(arg))
  let (output, code) = execCmdEx(cmd)
  doAssert code == 0, cmd & "\n" & output

proc newRepo(dir: string; remote = "") =
  createDir(dir)
  git(dir, ["init", "-q"])
  git(dir, ["config", "user.email", "t@example.invalid"])
  git(dir, ["config", "user.name", "Tester"])
  if remote.len > 0:
    git(dir, ["remote", "add", "origin", remote])
  createDir(dir / "sub")
  writeFile(dir / "repro.nim", "")
  writeFile(dir / "sub" / "repro.nim", "")
  git(dir, ["add", "."])
  git(dir, ["commit", "-q", "-m", "init"])

suite "another checkout of the same repository":
  test "remote URLs that name one repository have one identity":
    let canonical = remoteIdentityOf("https://github.com/acme/widget.git")
    check canonical == "github.com/acme/widget"
    for spelling in ["https://github.com/acme/widget",
                     "https://GitHub.com/acme/widget/",
                     "ssh://git@github.com/acme/widget.git",
                     "git@github.com:acme/widget.git",
                     "github.com:acme/widget",
                     "\"https://token@github.com/acme/widget.git\""]:
      checkpoint(spelling)
      check remoteIdentityOf(spelling) == canonical
    check remoteIdentityOf("file:///srv/git/widget.git") == "/srv/git/widget"
    check remoteIdentityOf("/srv/git/widget/") == "/srv/git/widget"

  test "remote URLs that do not name one repository are told apart":
    let canonical = remoteIdentityOf("https://github.com/acme/widget.git")
    # The path is not case-folded: hosts differ in whether it matters.
    check remoteIdentityOf("https://github.com/Acme/Widget") != canonical
    # A port is a different endpoint as far as this comparison can tell.
    check remoteIdentityOf("ssh://git@github.com:2222/acme/widget") != canonical
    check remoteIdentityOf("https://github.com/acme/widget-fork") != canonical
    # A relative local path means a different repository in each checkout
    # that holds it, so it names none: two empty identities never match
    # (``remoteIdentitiesOf`` drops them).
    for relative in ["../widget.git", "./widget", "widget", "dir/x:y"]:
      checkpoint(relative)
      check remoteIdentityOf(relative) == ""
    check remoteIdentityOf("") == ""
    # A Windows drive path is a local path, not an scp-like ``C:path``.
    check remoteIdentityOf("C:\\repos\\widget.git") == "C:/repos/widget"

  test "a linked worktree and a clone are other checkouts; namesakes are not":
    let base = createTempDir("another-checkout-", "")
    defer: removeDir(base)
    let main = base / "widget"
    newRepo(main, "https://example.invalid/acme/widget.git")

    # A linked worktree shares the main checkout's common git directory.
    let worktree = base / "elsewhere" / "widget-wt"
    createDir(base / "elsewhere")
    git(main, ["worktree", "add", "-q", "-b", "wt", worktree])
    check isAnotherCheckoutOf(main, worktree)
    check isAnotherCheckoutOf(worktree, main)
    # The same project inside each: same path within the repository.
    check isAnotherCheckoutOf(main / "sub", worktree / "sub")
    # A different project of the same repository is not the root.
    check not isAnotherCheckoutOf(main / "sub", worktree)
    check not isAnotherCheckoutOf(main, worktree / "sub")
    # The root itself is not ANOTHER checkout, and neither is a directory
    # inside the root's own checkout.
    check not isAnotherCheckoutOf(main, main)
    check not isAnotherCheckoutOf(main / "sub", main)

    # A worktree whose ``.git`` file names its git directory relatively.
    let relWorktree = base / "rel" / "widget-rel"
    createDir(base / "rel")
    git(main, ["worktree", "add", "-q", "-b", "rel", relWorktree])
    let gitFile = relWorktree / ".git"
    let absGitDir = readFile(gitFile).strip()["gitdir:".len .. ^1].strip()
    writeFile(gitFile, "gitdir: " & relativePath(absGitDir, relWorktree) & "\n")
    check isAnotherCheckoutOf(relWorktree, main)
    check isAnotherCheckoutOf(worktree, relWorktree)

    # A clone has its own git directory; its remote, spelled another way,
    # names the same repository.
    let clone = base / "clones" / "widget"
    createDir(base / "clones")
    newRepo(clone, "git@example.invalid:acme/widget")
    check isAnotherCheckoutOf(clone, main)
    check isAnotherCheckoutOf(worktree, clone)

    # A namesake: another repository that happens to share the name.
    let namesake = base / "other" / "widget"
    createDir(base / "other")
    newRepo(namesake, "https://example.invalid/someone-else/widget.git")
    check not isAnotherCheckoutOf(namesake, main)
    check not isAnotherCheckoutOf(main, namesake)

    # No remote at all: only the shared git directory could tell, and there
    # is none, so a lone repository is never another checkout of anything.
    let lone = base / "lone" / "widget"
    createDir(base / "lone")
    newRepo(lone)
    check not isAnotherCheckoutOf(lone, main)
    check not isAnotherCheckoutOf(main, lone)

    # Two repositories whose only remote is the same RELATIVE path name two
    # different repositories, each beside itself.
    let relA = base / "a" / "widget"
    let relB = base / "b" / "widget"
    createDir(base / "a")
    createDir(base / "b")
    newRepo(relA, "../widget-upstream.git")
    newRepo(relB, "../widget-upstream.git")
    check not isAnotherCheckoutOf(relA, relB)

    # A directory that is not a checkout at all.
    let plain = base / "plain" / "widget"
    createDir(plain)
    check not isAnotherCheckoutOf(plain, main)
    check not isAnotherCheckoutOf(base / "missing", main)
