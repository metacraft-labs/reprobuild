## Editing a file a Nix `expressionFile` imports, and nothing else, makes
## the next resolution realize the edited expression. It never serves the
## store path of the previous evaluation.
##
## Campaign M19's verification `t_nix_daemon_stale_path_after_imported_file_change`
## (Edge-Derived-Identities.md § 5.5, "the Python Nix daemon can serve a stale
## store path (inferred, not reproduced)"). The item was inferred from the code
## in 2026-10: the helper keyed its in-memory answer on the top-level
## expression file and the two flake files only, so after an edit to an
## IMPORTED file it would answer with the old store path for as long as it
## lived, and the resolver would write that path under the new key.
##
## The shape is the stdlib's: a non-flake `default.nix` that imports a shared
## sibling (`../marker.nix`, standing for the stdlib's `../nixpkgs.nix`) and
## takes nixpkgs from the stdlib's own pinned `nixpkgs.nix`, copied, so the
## evaluation fetches nothing new. Only `marker.nix` changes between the two
## resolutions; the top-level `default.nix` is byte-identical, which is the
## precondition the hazard needs.
##
## What this measures, and against what. The resolver is the real
## `resolveNixTool`, through its provisioning edges and the real engine, with
## its `.rbnm` and action caches live. If a stale answer came from any cache,
## the second resolution would return the first store path, whose executable
## prints the old marker.
##
## The helper is no longer on this path. Until campaign M19 deliverable 5b, a
## tool's realisation was a builtin that asked the helper, so the case
## required the SAME living helper for both resolutions. Since 5b the
## evaluation runs Nix directly on every build, and the realisation is the
## graph helper image's `internal nix-realise` process. The case now asserts
## instead that neither resolution starts the helper: a stale answer cannot
## come from a process that never ran.
##
## MOCK POLICY -- NO MOCKS. Real Nix builds a real `writeShellApplication`
## into the host's store; the outputs and their `.drv`s are private to this
## process (each marker carries the pid and a timestamp) and are deleted with
## one `nix-store --delete` at the end, never by a garbage collection. Linux
## only, as the milestone states it.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[os, osproc, strutils, tempfiles, times, unittest]

import repro_build_engine
import repro_core/host_nix_calls
import repro_interface_artifacts
import repro_test_support
import repro_test_support/owned_processes
import repro_test_support/process_fixtures
import repro_test_support/reasoned_skip
import repro_tool_profiles

const
  RepoMarker = "repro.nim"
  ToolName = "reprobuild-stale-path-fixture"
  StdlibNixpkgs =
    "libs/repro_dsl_stdlib/src/repro_dsl_stdlib/packages/nix/nixpkgs.nix"

proc findRepoRoot(): string =
  var dir = currentSourcePath().parentDir
  while dir.len > 0:
    if fileExists(dir / RepoMarker) and fileExists(dir / "repro_tests.nim"):
      return dir
    let parent = dir.parentDir
    if parent == dir:
      break
    dir = parent
  raise newException(IOError,
    "cannot locate reprobuild repo root from " & currentSourcePath())

proc findNixDaemon(repoRoot: string): string =
  ## The helper's SOURCE, `tools/…`, never the copy `scripts/build_apps.sh`
  ## stages into `build/bin`: what this test guards is the helper's cache
  ## rule, and a falsification that edits `tools/` must be the code that
  ## runs. `REPROBUILD_NIX_DAEMON_BIN` still overrides it.
  for candidate in [
    getEnv("REPROBUILD_NIX_DAEMON_BIN"),
    repoRoot / "tools" / "reprobuild-nix-daemon" / "reprobuild-nix-daemon"
  ]:
    if candidate.len > 0 and fileExists(candidate):
      return candidate
  raise newException(IOError,
    "reprobuild-nix-daemon missing; set REPROBUILD_NIX_DAEMON_BIN")

proc markerText(marker: string): string =
  "\"" & marker & "\"\n"

const DefaultNix = """let
  pkgs = import ../nixpkgs.nix;
  marker = import ../marker.nix;
in pkgs.writeShellApplication {
  name = """" & ToolName & """";
  text = "printf '%s\\n' ${marker}";
}
"""


suite "the Nix helper never serves an evaluation an imported edit made stale":

  test "editing only an imported file realizes the edited expression":
    when not defined(linux):
      skip("[platform N/A] the stale-path measurement is specified for " &
        "Linux only")
    else:
      let tag = $getCurrentProcessId() & "-" & $int64(epochTime() * 1000)
      let root = createTempDir("repro-nix-stale-path-", "")
      releaseDirAtProcessExit(root)
      let ws = root / "ws"
      let expr = ws / "nix" / "tool" / "default.nix"
      createDir(expr.parentDir)
      copyFile(findRepoRoot() / StdlibNixpkgs, ws / "nix" / "nixpkgs.nix")
      writeFile(ws / "nix" / "marker.nix", markerText(tag & "-before"))
      writeFile(expr, DefaultNix)
      let storeRoot = root / "store"
      let daemon = findNixDaemon(findRepoRoot())
      putEnv("REPROBUILD_NIX_DAEMON_BIN", daemon)
      # A private helper (its socket is keyed by user and helper identity), so
      # no other test's helper -- or its response cache -- answers.
      putEnv("USER", "repro-nix-stale-path-" & $getCurrentProcessId())
      putEnv("REPRO_CACHE_DISABLE", "1")
      # The realisation is the graph helper's process beside this engine,
      # run under the monitor that engine names. Saved and restored with the
      # rest below.
      let savedCli = getEnv("REPRO_PUBLIC_CLI_PATH")
      discard useGraphBuiltEngine()
      let socketPath = nixDaemonSocketPath(nixDaemonHelperKey(daemon))
      var realized: seq[string] = @[]
      setCurrentDir(ws)
      let originalDir = getCurrentDir()
      let saved = [("USER", getEnv("USER")),
                   ("REPROBUILD_NIX_DAEMON_BIN",
                    getEnv("REPROBUILD_NIX_DAEMON_BIN")),
                   ("REPRO_CACHE_DISABLE", getEnv("REPRO_CACHE_DISABLE")),
                   ("REPRO_PUBLIC_CLI_PATH", savedCli)]
      defer:
        setCurrentDir(originalDir)
        discard stopUnixSocketServer(socketPath)
        # The helper's lock and log beside its socket: the private USER makes
        # their names unique to this run, so nothing else will remove them.
        for suffix in [".lock", ".log"]:
          if fileExists(socketPath & suffix):
            removeFile(socketPath & suffix)
        removeDir(storeRoot / "nix-gc-roots")
        removeDir(provisioningStateRoot(storeRoot) / "scratch" /
          "nix-gc-roots")
        # The outputs and their derivers (the `.drv` is this process's alone:
        # the marker is in it), in ONE `nix-store --delete`, which is one GC
        # root scan instead of one per path.
        # Not resolved through its link: `nix-store` is a link to the
        # multi-call `nix`, which dispatches on the name it was run by.
        let nixStoreExe = findExe("nix-store", followSymlinks = false)
        var doomed: seq[string] = @[]
        for path in realized:
          if path.len > 0 and dirExists(path) and path notin doomed:
            doomed.add(path)
            let q = runHostNixOrRaise(nixStoreExe, ["--query", "--deriver",
              path], mergeStderr = false,
              overallLimit = DefaultCheapNixCallLimit)
            let (drv, drvCode) = (q.output, q.exitCode)
            if drvCode == 0 and drv.strip().endsWith(".drv") and
                fileExists(drv.strip()):
              doomed.add(drv.strip())
        if doomed.len > 0:
          # Bounded: `--delete` takes Nix's GC lock, and waits for any other
          # collection holding it.
          let r = runHostNixOrRaise(nixStoreExe, @["--delete"] & doomed)
          checkpoint("cleanup: " & r.output.strip())
          check r.exitCode == 0
          for p in doomed:
            check not fileExists(p) and not dirExists(p)
        for (name, value) in saved:
          if value.len > 0: putEnv(name, value) else: delEnv(name)
        removeDir(root)

      let use = InterfaceToolUse(rawConstraint: "staleFixture",
        packageSelector: "staleFixture", executableName: ToolName,
        location: SourceLocation(file: "fixture", line: 1),
        nixProvisioning: @[InterfaceNixProvisioning(
          packageName: "staleFixture", selector: "stale-fixture",
          executablePath: "bin/" & ToolName, expressionFile: expr,
          packageId: "staleFixture.1.0.0",
          lockIdentity: "fixture#stale-" & tag,
          location: SourceLocation(file: "fixture", line: 2))])

      let first = resolveNixTool(use, storeRoot)
      realized.add(first.selectedStorePath)
      checkpoint("first: " & first.selectedStorePath)
      let (out1, code1) = execCmdEx(quoteShell(first.resolvedExecutablePath))
      require code1 == 0
      require out1.strip() == tag & "-before"
      # No helper was started: nothing on the resolution's path asks it.
      check unixSocketServerPid(socketPath) <= 0

      let topLevel = readFile(expr)
      writeFile(ws / "nix" / "marker.nix", markerText(tag & "-after"))
      # The precondition: the top-level file the helper hashes is unchanged.
      require readFile(expr) == topLevel

      let second = resolveNixTool(use, storeRoot)
      realized.add(second.selectedStorePath)
      checkpoint("second: " & second.selectedStorePath)
      check unixSocketServerPid(socketPath) <= 0
      check second.selectedStorePath != first.selectedStorePath
      let (out2, code2) = execCmdEx(quoteShell(second.resolvedExecutablePath))
      check code2 == 0
      check out2.strip() == tag & "-after"
