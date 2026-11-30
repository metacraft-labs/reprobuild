## ``repro lock refresh`` refuses, BEFORE it solves, a ``uses:`` sibling whose
## discovered directory cannot be pinned, and names that directory and why.
##
## Issue: issues/2026-11-29-lock-refresh-solve-refuses-nim-acp-with-an-empty-
## fetch-url-though-every-input-records-its-url.md in the project's issue
## tracker.
##
## THE DEFECT. A refresh in a linked worktree kept outside the workspace
## (``git worktree add <scratch>/vm``) discovers each ``uses:`` sibling by
## walking up from the worktree first, and from the main worktree only when
## that walk finds nothing (``discoverProducerSourceRoot``; the order is
## specified behaviour and is not changed here). A stray copy of a sibling
## beside the worktree -- an unpacked archive, or a scratch clone with no
## remote -- is therefore the directory the lock writer observes. It has no
## commit and/or no remote, so the dependency entry was built with an empty
## url (and revision), and nothing noticed until the serializer inside the
## lock-generation solve edge:
##
##   lock generation edge 'lockgen/<digest>/solve' failed: refusing to write
##   VCS dependency 'nim-acp' with an empty fetch url
##
## That names only the dependency. Every place a reader looks -- the workspace
## checkout's ``origin``, the manifest, every lock -- records the url, so the
## message pointed nowhere.
##
## Fixture (built ``./build/bin/repro``, black-box), real git repositories in
## a fresh tempdir, no workspace manifest, no package catalog (the recipes
## declare no tool use, so the refresh needs neither network nor a catalog):
##
##   <scratch>/
##     origins/{consumer,sib}.git   bare remotes (``file://`` origins)
##     ws/consumer/                 package consumer, uses: "sib"; main worktree
##     ws/sib/                      package sib; the real sibling checkout
##     elsewhere/vm/                linked worktree of ws/consumer
##     elsewhere/sib/               the stray copy (cases a and b only)
##
## Asserts:
##   0. In the main checkout the refresh exits 0 and records ``sib`` with the
##      url of its origin; that lock is committed, so the worktree carries it.
##   a. ``elsewhere/sib`` is a NON-GIT copy of sib's tree: the worktree refresh
##      exits 1, leaves its ``repro.lock`` byte-identical, and names ``sib``,
##      the stray directory, that it is not a git checkout, and the workspace
##      checkout it shadows (``ws/sib``). The bare serializer message is not
##      the explanation.
##   b. ``elsewhere/sib`` is a git checkout with a commit and NO remote: exit 1,
##      lock byte-identical, names ``sib``, the directory, "no remote", and the
##      remedy ``git -C <dir> remote add origin``.
##   c. Positive control: the stray directory removed, the same worktree
##      refresh exits 0 and records ``sib`` with the url of the workspace
##      checkout (found through the main worktree). Without it, a check that
##      refused every worktree refresh would pass (a) and (b).
##
## Falsifiability: on the unfixed engine (a) and (b) exit 1 with only
## "refusing to write VCS dependency 'sib' with an empty fetch url", so the
## assertions naming the directory, the reason and the remedy fail.
##
## Test-double policy: NO mocks, doubles, or fakes -- real git repositories,
## the real built ``repro`` binary, real provider compiles and real solves.
##
## Hermetic: every repository lives in a fresh tempdir; nothing touches $HOME.
## Skip rule: ``git`` missing on PATH, or repro unbuilt.

import std/[os, osproc, strutils, unittest]
import repro_lock
import repro_test_support
import repro_test_support/reasoned_skip

const ReprobuildRepoRoot = currentSourcePath().parentDir().parentDir().parentDir()
  ## The reprobuild checkout root, from THIS SOURCE FILE's path rather than
  ## the working directory (see t_lock_refresh_folds_uses_sibling_producer_deps
  ## for why the working directory must not be a fixture input).
const reproBinary = ReprobuildRepoRoot / "build/bin/repro".addFileExt(ExeExt)

const consumerRecipe = """
import repro_project_dsl

package consumer:
  defaultToolProvisioning "path"
  uses:
    "sib"
  build:
    discard aggregate("consumer-aggregate", actions = @[])
"""

const sibRecipe = """
import repro_project_dsl

package sib:
  library sib
  build:
    discard aggregate("sib-aggregate", actions = @[])
"""

proc q(value: string): string = quoteShell(value)

proc run(command: string; cwd = ""): tuple[code: int; output: string] =
  let res = execCmdEx(command, workingDir = cwd)
  (code: res.exitCode, output: res.output)

proc git(gitBin, repo, rest: string): tuple[code: int; output: string] =
  run(q(gitBin) & " -C " & q(repo) & " " & rest)

proc initRepoWith(gitBin, dir, recipe: string; origin = "") =
  ## A git repo at ``dir`` whose single commit carries ``recipe`` as its
  ## ``repro.nim``. With ``origin``, a bare repository is created there,
  ## registered as ``origin`` and the commit is pushed to it.
  createDir(dir)
  check git(gitBin, "", "init -q -b main " & q(dir)).code == 0
  if origin.len > 0:
    check git(gitBin, "", "init -q --bare -b main " & q(origin)).code == 0
    check git(gitBin, dir, "remote add origin " & q(fileUrl(origin))).code == 0
  check git(gitBin, dir, "config user.email t@example.invalid").code == 0
  check git(gitBin, dir, "config user.name Tester").code == 0
  check git(gitBin, dir, "config commit.gpgsign false").code == 0
  writeFile(dir / "repro.nim", recipe)
  check git(gitBin, dir, "add repro.nim").code == 0
  check git(gitBin, dir, "commit -q -m init").code == 0
  if origin.len > 0:
    check git(gitBin, dir, "push -q -u origin main").code == 0

proc sibUrl(lockBody: string): string =
  ## The fetch url ``lockBody`` records for ``sib``; "" when it has no entry.
  for d in parseLockedDependencies(lockBody).deps:
    if d.name == "sib": return d.coordinates.url
  ""

suite "lock refresh names a sibling directory it cannot pin":

  test "t_lock_refresh_names_a_sibling_it_cannot_pin":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git not on PATH; this case needs real sibling repositories")
    elif not fileExists(reproBinary):
      skip("build/bin/repro is not built; this case drives the real CLI")
    else:
      let scratch = getTempDir() / ("lock-refresh-unpinnable-sibling-" &
        $getCurrentProcessId())
      removeDir(scratch)
      createDir(scratch)
      defer: removeDir(scratch)
      let origins = scratch / "origins"
      createDir(origins)
      let ws = scratch / "ws"
      let consumer = ws / "consumer"
      let sib = ws / "sib"
      let elsewhere = scratch / "elsewhere"
      let worktree = elsewhere / "vm"
      let stray = elsewhere / "sib"
      initRepoWith(gitBin, consumer, consumerRecipe,
        origin = origins / "consumer.git")
      initRepoWith(gitBin, sib, sibRecipe, origin = origins / "sib.git")

      # ---- (0) the main checkout: sib is recorded with its origin's url. ----
      let main = run(q(reproBinary) & " lock refresh " & q(consumer))
      checkpoint("main checkout refresh exit=" & $main.code)
      checkpoint(main.output)
      require main.code == 0
      let mainLock = readFile(consumer / "repro.lock")
      let recordedUrl = sibUrl(mainLock)
      check recordedUrl.endsWith("origins/sib.git")
      check git(gitBin, consumer, "add repro.lock").code == 0
      check git(gitBin, consumer, "commit -q -m lock").code == 0

      createDir(elsewhere)
      let added = git(gitBin, consumer, "worktree add -q -b wt " & q(worktree))
      checkpoint(added.output)
      require added.code == 0
      let lockPath = worktree / "repro.lock"
      let committedLock = readFile(lockPath)
      check committedLock == mainLock

      # ---- (a) a non-git copy of sib beside the worktree. --------------------
      createDir(stray)
      writeFile(stray / "repro.nim", sibRecipe)
      let copy = run(q(reproBinary) & " lock refresh " & q(worktree))
      checkpoint("non-git stray copy: exit=" & $copy.code)
      checkpoint(copy.output)
      check copy.code == 1
      check readFile(lockPath) == committedLock
      check "'sib'" in copy.output
      check stray in copy.output
      check "not a git checkout" in copy.output
      # The workspace checkout the stray copy shadowed is named too.
      check sib in copy.output
      check "with an empty fetch url" notin copy.output

      # ---- (b) a git checkout of sib with a commit and no remote. ------------
      removeDir(stray)
      initRepoWith(gitBin, stray, sibRecipe)
      let noRemote = run(q(reproBinary) & " lock refresh " & q(worktree))
      checkpoint("remote-less stray checkout: exit=" & $noRemote.code)
      checkpoint(noRemote.output)
      check noRemote.code == 1
      check readFile(lockPath) == committedLock
      check "'sib'" in noRemote.output
      check stray in noRemote.output
      check "no remote" in noRemote.output
      check ("git -C " & stray & " remote add origin") in noRemote.output
      check sib in noRemote.output
      check "with an empty fetch url" notin noRemote.output

      # ---- (c) control: no stray directory, the main worktree's frame finds
      # the workspace checkout and the refresh records its url. --------------
      removeDir(stray)
      let clean = run(q(reproBinary) & " lock refresh " & q(worktree))
      checkpoint("no stray directory: exit=" & $clean.code)
      checkpoint(clean.output)
      check clean.code == 0
      check sibUrl(readFile(lockPath)) == recordedUrl
