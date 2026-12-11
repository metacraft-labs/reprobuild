## A monitored built-in Nix edge's process is told where the monitor shim is,
## also when this engine runs as a staged copy with no `lib/` beside it.
##
## The user daemon runs a COPY of its image staged under
## `<daemon state>/dev-bin/<generation>/` and declares the original
## (`declareRunningImageSource`). The shim lives beside the original
## (`<prefix>/lib`), not beside the copy. An ordinary action's process gets
## `REPRO_MONITOR_SHIM_LIB` from `launchChildEnv`. The built-in Nix edges ran
## their process with the caller's environment alone, which the daemon does not
## carry the variable in, so the monitor driver at the head of the edge's argv
## found no shim. From 2026-12-09 every daemon-hosted build that provisioned a
## Nix tool on nixos-ci-bare-003 failed in under a second with "could not
## provision the C compiler".
##
## Asserted on `provisionProcessEnv`, the environment that process runs with:
##   1. with the original declared and the shim beside it, the variable names
##      that shim, though the caller's environment does not carry it;
##   2. an edge whose policy sets `suppressMonitorShimSeed` gets no seed;
##   3. an explicit entry in the edge's own `env` wins over the seed.
##
## Falsifiability: with the seed removed from `provisionProcessEnv` (the
## environment as `runProvisionProcess` composed it before), case 1 finds no
## `REPRO_MONITOR_SHIM_LIB`.

import std/[os, strtabs, tempfiles, unittest]

import repro_build_engine
import repro_lock/identity
import repro_core/source_root
import repro_tool_profiles

suite "a provision process finds the monitor shim beside the declared image":
  var prefix = ""
  var savedOverride = ""
  var hadOverride = false

  setup:
    hadOverride = existsEnv("REPRO_MONITOR_SHIM_LIB")
    savedOverride = getEnv("REPRO_MONITOR_SHIM_LIB")
    # The daemon does not carry the variable; neither does this process.
    delEnv("REPRO_MONITOR_SHIM_LIB")
    prefix = createTempDir("repro-provision-shim-", "")
    createDir(prefix / "bin")
    createDir(prefix / "lib")
    writeFile(prefix / "bin" / "repro", "")
    writeFile(prefix / "lib" / (MonitorShimLibStem & "." &
      HostDynamicLibraryExt), "")
    # This engine runs as a staged copy of `<prefix>/bin/repro`.
    declareRunningImageSource(prefix / "bin" / "repro")

  teardown:
    declareRunningImageSource("")
    if hadOverride: putEnv("REPRO_MONITOR_SHIM_LIB", savedOverride)
    if prefix.len > 0: removeDir(prefix)

  test "the seed names the shim beside the declared original":
    let shim = prefix / "lib" / (MonitorShimLibStem & "." &
      HostDynamicLibraryExt)
    let env = provisionProcessEnv(action("nix-eval:fixture", [],
      governingLockIdentity = lockIdentityOutsideSolvedGraph()))
    checkpoint("REPRO_MONITOR_SHIM_LIB=" &
      env.getOrDefault("REPRO_MONITOR_SHIM_LIB"))
    check env.hasKey("REPRO_MONITOR_SHIM_LIB")
    check env.getOrDefault("REPRO_MONITOR_SHIM_LIB") == shim

  test "an edge that suppresses the seed gets none":
    var edge = action("nix-eval:suppressed", [],
      governingLockIdentity = lockIdentityOutsideSolvedGraph())
    edge.dependencyPolicy.suppressMonitorShimSeed = true
    let env = provisionProcessEnv(edge)
    check not env.hasKey("REPRO_MONITOR_SHIM_LIB")

  test "the edge's own env wins over the seed":
    let edge = action("nix-eval:override", [],
      env = ["REPRO_MONITOR_SHIM_LIB=/explicit/shim.so"],
      governingLockIdentity = lockIdentityOutsideSolvedGraph())
    let env = provisionProcessEnv(edge)
    check env.getOrDefault("REPRO_MONITOR_SHIM_LIB") == "/explicit/shim.so"
