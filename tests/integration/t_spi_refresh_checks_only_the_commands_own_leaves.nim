## A shared-pool refresh runs the leaf detector only in the leaves the
## refreshing command reads or writes, never in another workspace's.
##
## Spec: ``reprobuild-specs/spec/Shared-Clone-Pool-Integrity.md`` §4.2, "The
## leaves a refresh checks", and ``spec/CLI/sync.md`` phase 3. The defect it
## guards against: after every refresh the
## detector ran in every checkout registered in ``<pool>/repro/borrowers``, so
## ``repro branch`` and ``repro ws enable`` wrote the ``.git/config`` of
## workspaces in use by other sessions, took one checkout lock per borrower
## (hours on a host with 124 workspaces), and could read a sibling's large
## partial clone one promisor fetch at a time.
##
## Design. The built ``repro`` against real repositories. One upstream, one
## pool made by ``refreshSharedBare`` and marked partial (a ``*.promisor``
## file beside its packs, which is what ``repoIsPartialClone`` reads; every
## object stays present, so nothing is ever fetched lazily), and leaves cloned
## with ``git clone --reference`` and wired with ``wireAlternates`` — which is
## what registers them in the pool's borrower registry. Each leaf then has its
## §3.4 refetch chain (``remote.repro-pool``) removed, the state of a checkout
## that predates the chain, so the detector would install it and say
## "Installed on touch" wherever it runs.
##
## The leaf of ANOTHER workspace (``other-ws``) must come out of the command
## byte-identical: same ``.git/config``, no ``repro-vcs-lock`` created (the
## fixture deletes the one wiring left), and no output line naming it. A leaf
## the command does read must still be checked, as the positive control that
## keeps the case from passing by checking nothing:
##
##   - ``repro_branch_checks_its_source_workspace_not_a_sibling`` —
##     ``repro branch ../fork`` from ``source-ws``: the source workspace's
##     ``lib`` gets its chain back, and is announced; ``other-ws/lib`` is not.
##     ``repro branch`` checks no source leaf itself, so only the refresh can
##     have done it.
##
## The same rule for ``repro sync`` (the clone-phase refresh and the
## ``refresh-bare`` action of its fetch phase) is cases 7 and 8 of
## ``t_workspace_sync_progress_modes``.
##
## Falsifiability: at the build before the fix the case fails on the foreign
## leaf — its config gains ``remote "repro-pool"``, a ``repro-vcs-lock``
## appears in it, and the output names it ("Installed on touch").
##
## No mocks. Hermetic: one ``createTempDir`` root, a private
## ``GIT_CONFIG_GLOBAL``, ``REPRO_WORKSPACE_CLONES`` in the temp root, and
## ``file://`` URLs. Skip rule: ``git`` missing on PATH; needs the built
## ``repro``.

import std/[os, osproc, strutils, tempfiles, unittest]
import repro_test_support/reasoned_skip

import repro_test_support
import repro_workspace_manifests
import shared_clones

proc q(value: string): string = quoteShell(value)

proc gitIn(cwd: string; args: varargs[string]): tuple[code: int;
                                                      output: string] =
  var cmd = "git -C " & q(cwd)
  for a in args:
    cmd.add(" " & q(a))
  let res = execCmdEx(cmd)
  (code: res.exitCode, output: res.output.strip())

proc must(cwd: string; args: varargs[string]): string =
  let res = gitIn(cwd, args)
  if res.code != 0:
    checkpoint("git " & args.join(" ") & " in " & cwd & " failed: " &
      res.output)
  doAssert res.code == 0, "fixture git command failed: " & args.join(" ")
  res.output

const GlobalConfig = """
[user]
  name = SPI Tester
  email = tester@example.invalid
[init]
  defaultBranch = main
"""

proc useGlobalConfig(root: string) =
  writeFile(root / "gitconfig", GlobalConfig)
  putEnv("GIT_CONFIG_GLOBAL", root / "gitconfig")
  putEnv("GIT_CONFIG_NOSYSTEM", "1")

proc tearDown() =
  delEnv("GIT_CONFIG_GLOBAL")
  delEnv("GIT_CONFIG_NOSYSTEM")

proc repoRoot(): string =
  currentSourcePath().parentDir.parentDir.parentDir

proc builtRepro(): string =
  requireBinary(repoRoot() / "build" / "bin" / addFileExt("repro", ExeExt),
    "reprobuild.apps.repro")

proc seedOrigin(root, name: string): string =
  ## A bare upstream with one commit on ``main``; returns its ``file://`` URL.
  let origin = root / (name & ".git")
  let work = root / ("seed-" & name)
  discard must(root, "init", "-q", "--bare", "-b", "main", origin)
  discard must(root, "init", "-q", "-b", "main", work)
  writeFile(work / "README.md", name & "\n")
  discard must(work, "add", "README.md")
  discard must(work, "commit", "-q", "-m", "seed " & name)
  discard must(work, "remote", "add", "origin", origin)
  discard must(work, "push", "-q", "origin", "main")
  fileUrl(origin)

proc makePool(cache, url: string): string =
  ## The pool sync and branch derive from ``url``, marked partial so a leaf
  ## without the §3.4 chain is one the detector repairs.
  let created = refreshSharedBare(findExe("git"), cache, url)
  doAssert created.ok, created.diagnostic
  writeFile(created.sharedBarePath / "objects" / "pack" / "marker.promisor", "")
  created.sharedBarePath

proc unmigratedLeaf(pool, url, leaf: string) =
  ## A registered leaf of ``pool`` that has lost its refetch chain, with no
  ## checkout lock file left behind by the wiring.
  createDir(leaf.parentDir)
  discard must(leaf.parentDir, "clone", "-q", "--reference", pool, url, leaf)
  let wired = wireAlternates(leaf, pool, findExe("git"))
  doAssert wired.ok, wired.diagnostic
  discard must(leaf, "remote", "remove", LeafPoolRemoteName)
  if fileExists(checkoutLockPath(leaf)):
    removeFile(checkoutLockPath(leaf))
  doAssert leaf in readBorrowers(pool)

proc hasChain(leaf: string): bool =
  gitIn(leaf, "config", "--get", "remote." & LeafPoolRemoteName & ".url").code == 0

proc linesNaming(output, path: string): seq[string] =
  for line in output.splitLines():
    if path in line:
      result.add(line)

proc checkForeignUntouched(output, leaf, configBefore: string) =
  ## The other workspace's leaf was neither configured, locked nor named.
  check readFile(leaf / ".git" / "config") == configBefore
  check not hasChain(leaf)
  check not fileExists(checkoutLockPath(leaf))
  let named = linesNaming(output, leaf)
  if named.len > 0:
    checkpoint("lines naming the other workspace's leaf:\n" & named.join("\n"))
  check named.len == 0

suite "SPI §4.2: a refresh checks only the command's own leaves":

  test "repro_branch_checks_its_source_workspace_not_a_sibling":
    if findExe("git").len == 0:
      skip("needs git on PATH")
    else:
      let reproBin = builtRepro()
      let root = createTempDir("repro-spi-scope-branch-", "")
      defer:
        tearDown()
        removeDir(root)
      useGlobalConfig(root)
      let cache = root / "cache"
      let libUrl = seedOrigin(root, "lib")
      let pool = makePool(cache, libUrl)

      # The workspace root repository the source workspace is a clone of.
      let rootSeed = root / "seed-root"
      discard must(root, "init", "-q", "-b", "main", rootSeed)
      createDir(rootSeed / "projects")
      createDir(rootSeed / "repos")
      writeFile(rootSeed / "projects" / "p.toml",
        "schema = \"reprobuild.workspace.project.v1\"\n\n" &
        "[project]\nname = \"p\"\n\n" &
        "[[remote]]\nname = \"lib-origin\"\nfetch = \"" & libUrl & "\"\n\n" &
        "includes = [\"repos/lib.toml\"]\n")
      writeFile(rootSeed / "repos" / "lib.toml",
        "schema = \"reprobuild.workspace.repo.v2\"\n\n" &
        "[repo]\nname = \"lib\"\npath = \"lib\"\nremote = \"lib-origin\"\n" &
        "revision = \"main\"\nmainline = \"main\"\n")
      discard must(rootSeed, "add", "-A")
      discard must(rootSeed, "commit", "-q", "-m", "manifests")
      let rootBare = root / "root.git"
      discard must(root, "clone", "-q", "--bare", rootSeed, rootBare)

      let source = root / "source-ws"
      discard must(root, "clone", "-q", fileUrl(rootBare), source)
      writeWorkspaceBranch(source, project = "p", branch = "main")
      let sourceLib = source / "lib"
      unmigratedLeaf(pool, libUrl, sourceLib)
      let foreignLib = root / "other-ws" / "lib"
      unmigratedLeaf(pool, libUrl, foreignLib)
      let foreignConfig = readFile(foreignLib / ".git" / "config")

      let fork = root / "fork-ws"
      let res = runShell(shellCommand(@[reproBin, "branch", fork,
        "--branch=feat", "--workspace-root=" & source],
        @[("REPRO_WORKSPACE_CLONES", cache)]), cwd = source)
      checkpoint("repro branch exit=" & $res.code & "\n" & res.output)
      check res.code == 0
      check dirExists(fork / "lib" / ".git")

      checkForeignUntouched(res.output, foreignLib, foreignConfig)
      # Positive control: the source workspace's leaf was checked. The
      # detector names a leaf under the current directory relatively
      # (``repro: lib: ...``), so match either spelling.
      check hasChain(sourceLib)
      var announced = false
      for line in res.output.splitLines():
        if "Installed on touch" in line and
            (line.startsWith("repro: " & sourceLib & ": ") or
             line.startsWith("repro: " & relativePath(sourceLib, source) & ": ")):
          announced = true
      check announced

  test "refresh_shared_bare_checks_only_the_leaves_it_is_given":
    # The library form of the rule: ``refreshSharedBare`` checks the
    # registered leaves of its ``leafScope`` and no other, and with no scope
    # (a gateway's refresh, the §4.5 repair, the catalog fetch) none at all.
    # A scope entry spelled through a symlink still names its leaf.
    if findExe("git").len == 0:
      skip("needs git on PATH")
    else:
      let root = createTempDir("repro-spi-scope-lib-", "")
      defer:
        tearDown()
        removeDir(root)
      useGlobalConfig(root)
      let gitBin = findExe("git")
      let cache = root / "cache"
      let url = seedOrigin(root, "lib")
      let pool = makePool(cache, url)
      let own = root / "ws" / "lib"
      unmigratedLeaf(pool, url, own)
      let foreign = root / "other-ws" / "lib"
      unmigratedLeaf(pool, url, foreign)
      let foreignConfig = readFile(foreign / ".git" / "config")

      # No scope: nothing is checked.
      let unscoped = refreshSharedBare(gitBin, cache, url)
      check unscoped.ok
      check unscoped.leafReports.len == 0
      check not hasChain(own)
      check readFile(foreign / ".git" / "config") == foreignConfig

      # Scoped to ``own``, spelled through a symlink to its workspace, plus a
      # path that is no borrower: exactly ``own`` is checked.
      when not defined(windows):
        createSymlink(root / "ws", root / "ws-link")
        let scope = @[root / "ws-link" / "lib", root / "not-a-borrower"]
      else:
        let scope = @[own, root / "not-a-borrower"]
      var events: seq[string]
      let hook: SharedBareProgressHook =
        proc (event: SharedBareProgress) {.closure, gcsafe.} =
          if event.kind == sbpLeafCheck:
            {.cast(gcsafe).}:
              events.add($event.index & "/" & $event.total & " " & event.leaf)
      let scoped = refreshSharedBare(gitBin, cache, url, hook, scope)
      check scoped.ok
      check scoped.leafReports.len == 1
      if scoped.leafReports.len == 1:
        check scoped.leafReports[0].leaf == own
      check events == @["1/1 " & own]
      check hasChain(own)
      check readFile(foreign / ".git" / "config") == foreignConfig
      check not hasChain(foreign)
      check not fileExists(checkoutLockPath(foreign))

      # The other direction: the registry holds the symlinked spelling (the
      # command that registered the leaf ran through a linked directory) and
      # the scope names the resolved path. The leaf is still the command's
      # own, and is checked.
      when not defined(windows):
        let linkedUrl = seedOrigin(root, "linked")
        let linkedPool = makePool(cache, linkedUrl)
        createDir(root / "ws2")
        createSymlink(root / "ws2", root / "ws2-link")
        let linkedLeaf = root / "ws2-link" / "lib"
        unmigratedLeaf(linkedPool, linkedUrl, linkedLeaf)
        check not hasChain(root / "ws2" / "lib")
        let viaResolved = refreshSharedBare(gitBin, cache, linkedUrl,
          leafScope = [expandFilename(root / "ws2") / "lib"])
        check viaResolved.ok
        check viaResolved.leafReports.len == 1
        check hasChain(root / "ws2" / "lib")
