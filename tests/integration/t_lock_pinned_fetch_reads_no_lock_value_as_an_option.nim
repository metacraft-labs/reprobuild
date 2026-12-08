## A lock-pinned producer is fetched with the url and the revision its lock
## row records (Cross-Repo-Source-Consumption SC-6, ``fetchLockPinnedProducer``;
## the `--locked` build's ``materializeLockedRevision`` falls back to it). A
## committed lock is a teammate's commit, so neither value may reach git as an
## option: `git fetch <repo> --upload-pack=<cmd>` runs `<cmd>`, because git
## parses options after the repository argument.
##
## The same two paths must also work with every git a CI runner may have.
## Older git (2.40.1 measured) reads `--end-of-options` after
## `checkout --detach` as a pathspec and refuses it, which broke every
## producer checkout on runners with git 2.39.5. So the materialization is
## run with the current git and with an older one, each first on ``PATH``
## (both paths find git through ``PATH``).
##
## The older git is a real binary, never a stub: the defect is in how a real
## git parses its arguments, and a stub would only restate this test's own
## assumption. It is taken from ``REPRO_TEST_OLDER_GIT``, which the Linux dev
## shell sets to git 2.39.5, the CI runners' git, built from its release
## tarball (``nix/pkgs/older-git-for-tests.nix``). The case first checks that
## this binary really refuses `checkout --detach --end-of-options <rev>`, so
## it cannot pass vacuously on a git that is not old enough.
##
## Outside a Nix shell (the Windows suite has no Nix) the variable is unset
## and the older-git case is reported as SKIPPED by name; the current-git and
## injection cases always run. Inside a Linux Nix shell an unset or dangling
## variable FAILS the case: that shell is meant to provide the older git, so
## losing it would otherwise drop the coverage without anyone noticing.
##
## Falsifying mutations: dropping `--end-of-options` from the fetch lets the
## `--upload-pack` revision run its command, which creates the marker file;
## putting `--end-of-options` back before the revision in either `checkout`
## makes the older-git case fail.
##
## Each leg realises into a store of its own under the case's scratch root
## (``REPRO_STORE_ROOT``), never the user's. The fetch leg and the `--locked`
## leg get separate stores: they pin the same revision, and a shared store
## would let the `--locked` leg reuse the fetch leg's realisation instead of
## running its own checkout with the git under test.
##
## No mock: real git repositories, real git binaries and the production
## fetch and materialization.

import std/[os, osproc, strutils, tempfiles, unittest]

import repro_lock
import repro_cli_support
import repro_test_support/reasoned_skip

proc git(args: openArray[string]; gitBin = "git"): string =
  var cmd = quoteShell(gitBin)
  for a in args: cmd.add " " & quoteShell(a)
  let r = execCmdEx(cmd)
  doAssert r.exitCode == 0, cmd & ": " & r.output
  r.output.strip()

proc makeOrigin(root: string): tuple[path, head: string] =
  ## A one-commit repository holding one file, so a checkout has a tree.
  let origin = root / "origin"
  discard git(["init", "-q", origin])
  writeFile(origin / "lib.nim", "proc answer*(): int = 42\n")
  discard git(["-C", origin, "add", "lib.nim"])
  discard git(["-C", origin, "-c", "user.name=t",
    "-c", "user.email=t@example.invalid", "commit", "-q", "-m", "x"])
  (origin, git(["-C", origin, "rev-parse", "HEAD"]))

template withStore(store: string; body: untyped) =
  ## Run ``body`` with ``REPRO_STORE_ROOT`` naming ``store``, restored after.
  let savedStore = getEnv("REPRO_STORE_ROOT")
  putEnv("REPRO_STORE_ROOT", store)
  try:
    body
  finally:
    if savedStore.len > 0: putEnv("REPRO_STORE_ROOT", savedStore)
    else: delEnv("REPRO_STORE_ROOT")

proc removeScratch(root: string) =
  ## Store realisations are read-only; restore write permission first.
  discard execCmdEx("chmod -R u+w " & quoteShell(root))
  removeDir(root)

template withGitFirstOnPath(gitBin: string; body: untyped) =
  ## Both production paths resolve ``git`` through ``PATH``; restore it after,
  ## so no other case sees this one's git.
  let savedPath = getEnv("PATH")
  putEnv("PATH", parentDir(gitBin) & PathSep & savedPath)
  try:
    body
  finally:
    putEnv("PATH", savedPath)

proc checkMaterializesWith(gitBin: string) =
  ## The pinned revision is fetched and checked out detached, by both the
  ## fetch path and the `--locked` materialization from a placed checkout.
  let root = createTempDir("lock-pinned-checkout-", "")
  defer: removeScratch(root)
  let (origin, head) = makeOrigin(root)
  let dep = LockedDep(name: "lib", coordinates: Coordinates(kind: ckVcs,
    url: origin, revision: head))
  withGitFirstOnPath(gitBin):
    checkpoint "git: " & findExe("git") & " " & git(["--version"], findExe("git"))
    check findExe("git") == gitBin
    let wsFetch = root / "ws-fetch"
    createDir(wsFetch)
    var fetched = ""
    withStore(root / "store-fetch"):
      try:
        fetched = fetchLockPinnedProducer(dep, wsFetch)
      except CatchableError as e:
        checkpoint "fetchLockPinnedProducer: " & e.msg
    check fetched.len > 0
    check fetched == root / "store-fetch" / "sources" / "lib" / head
    if fetched.len > 0:
      check git(["-C", fetched, "rev-parse", "HEAD"]) == head
      check fileExists(fetched / "lib.nim")

    let wsLocked = root / "ws-locked"
    createDir(wsLocked)
    var materialized = ""
    withStore(root / "store-locked"):
      try:
        materialized = materializeLockedRevision(dep, wsLocked, origin)
      except CatchableError as e:
        checkpoint "materializeLockedRevision: " & e.msg
    check materialized.len > 0
    check materialized == root / "store-locked" / "sources" / "lib" / head
    if materialized.len > 0:
      check git(["-C", materialized, "rev-parse", "HEAD"]) == head
      check fileExists(materialized / "lib.nim")

suite "a lock-pinned producer fetch reads no lock value as an option":
  test "an --upload-pack or --output revision or url runs nothing":
    let root = createTempDir("lock-pinned-fetch-", "")
    defer: removeScratch(root)
    putEnv("REPRO_STORE_ROOT", root / "store")
    defer: delEnv("REPRO_STORE_ROOT")
    let (origin, head) = makeOrigin(root)
    let marker = root / "ran-upload-pack"
    let injected = "--upload-pack=touch " & quoteShell(marker) &
      "; git-upload-pack"
    let written = root / "written-by-output"
    let ws = root / "ws"
    createDir(ws)
    for (url, revision) in [(origin, injected),
        (injected, "0123456789abcdef0123456789abcdef01234567"),
        (origin, "--output=" & written)]:
      let dep = LockedDep(name: "lib", coordinates: Coordinates(kind: ckVcs,
        url: url, revision: revision))
      var refused = ""
      try:
        discard fetchLockPinnedProducer(dep, ws)
      except CatchableError as e:
        refused = e.msg
      checkpoint refused
      check refused.len > 0
      # The `--locked` path refuses a revision that is not an object id
      # before git sees it, then falls back to the fetch above.
      refused = ""
      try:
        discard materializeLockedRevision(dep, ws, origin)
      except CatchableError as e:
        refused = e.msg
      checkpoint refused
      check refused.len > 0
      check not fileExists(marker)
      check not fileExists(written)
    check head.len == 40

  test "the pinned revision is checked out with the current git":
    let current = findExe("git")
    require current.len > 0
    checkMaterializesWith(current)

  test "the pinned revision is checked out with an older git (REPRO_TEST_OLDER_GIT)":
    let older = getEnv("REPRO_TEST_OLDER_GIT")
    if older.len == 0 or not fileExists(older):
      let missing = "REPRO_TEST_OLDER_GIT " &
        (if older.len == 0: "is unset" else: "names no file: " & older)
      if defined(linux) and existsEnv("IN_NIX_SHELL"):
        # The Linux dev shell provides it (flake.nix), so its absence is a
        # broken shell, not an environment without an older git.
        checkpoint missing & ", but this Linux Nix shell must provide it " &
          "(flake.nix devShells.default)"
        fail()
      else:
        let reason = "the pinned revision is checked out with an older git: " &
          missing & "; the Linux dev shell sets it, or set it to a git " &
          "that refuses `checkout --detach --end-of-options <rev>` (git " &
          "2.39.5 and 2.40.1 do)"
        echo "SKIPPED: " & reason
        skip(reason)
    else:
      let olderGit = absolutePath(older)
      checkpoint git(["--version"], olderGit)
      # Positive control: this git must exhibit the behaviour the fix is
      # for, or a pass below would prove nothing.
      let root = createTempDir("older-git-control-", "")
      defer: removeDir(root)
      let (origin, head) = makeOrigin(root)
      let control = execCmdEx(quoteShell(olderGit) & " -C " &
        quoteShell(origin) & " checkout --quiet --detach --end-of-options " &
        head)
      checkpoint control.output
      check control.exitCode != 0
      check "does not take a path argument" in control.output
      checkMaterializesWith(olderGit)
