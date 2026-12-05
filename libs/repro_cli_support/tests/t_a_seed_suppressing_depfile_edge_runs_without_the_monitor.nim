## An edge whose depfile policy sets `suppressMonitorShimSeed` runs with
## neither the monitor wrap nor its seed, even when its input-check policy is
## content checked.
##
## THE DEFECT THIS PINS. Caching-Architecture.md D8 lowers a content-checked
## (`checksum` / `hybrid`) edge whose only evidence is a make depfile to the
## automatic monitor (`monitorEvidenceForContentCheckedDepfileEdge`). It
## carried `suppressMonitorShimSeed` across, so the engine withheld the
## `REPRO_MONITOR_SHIM_LIB` seed, but the lowered kind was now a monitor kind
## and `monitoredAction` wrapped the edge anyway. runquota's
## `t_isolated_environment` declares exactly such an edge (its tools declare
## `hybrid`), and the child it launches with an isolated environment came up
## carrying `LD_PRELOAD=<monitor shim>` and the `REPRO_MONITOR_*` variables
## the monitor's preload runtime re-injects into every child it starts.
##
## THE ORACLES. Both arms run the SAME lowered edge through the production
## lowering and the production engine with a real monitor driver and shim,
## and differ only in the flag:
##
## * `ActionResult.monitorDepfilePath` is set exactly when the engine put the
##   launch under the monitor. The control arm must have one, the suppressed
##   arm must not. This holds whatever environment the test binary itself
##   runs in.
## * The child records its own `LD_PRELOAD`. The control arm's must name the
##   shim this fixture configured (so the monitor is really wired and the
##   suppressed arm's absence is not vacuous), and the suppressed arm's must
##   not, unless this process already carried that same library itself (an
##   outer monitor of the same build), in which case only the first oracle
##   can tell the arms apart.
##
## NO MOCKS. The production lowering (`lowerProviderSnapshot`), the production
## engine (`runBuild`), the graph-built `repro` monitor driver and shim. The
## RunQuota lease is bypassed (`bypassRunQuota`): leasing is not what is under
## test, and the fixture must not assume a host-wide daemon.
##
## PLATFORM. Every host runs the case: the lowering checks and the first
## oracle are platform neutral. The second oracle reads `LD_PRELOAD`, the
## variable the issue observed, and runs on Linux only; macOS and Windows
## inject the shim through other channels.

import repro_test_support/binary_cache_route
import std/[os, strutils, tempfiles, unittest]

import repro_build_engine
import repro_cli_support
import repro_core
import repro_project_dsl
import repro_provider_runtime
import repro_tool_profiles
from repro_test_support import prepareMonitorTools

const ChildFlag = "--seed-suppress-child"

if paramCount() == 4 and paramStr(1) == ChildFlag:
  # The action's own process: write the depfile its policy reads, the output,
  # and the preload list it was started with.
  let (envOut, depfile, output) = (paramStr(2), paramStr(3), paramStr(4))
  writeFile(output, "built\n")
  writeFile(depfile, output & ": " & getAppFilename() & "\n")
  writeFile(envOut, getEnv("LD_PRELOAD"))
  quit(0)

proc actionNode(declared: BuildActionDef): GraphNode =
  GraphNode(id: "fixture:action:" & declared.id, kind: gnkAction,
    stableName: declared.id, payload: actionPayload(declared))

proc lowered(declared: BuildActionDef; root: string): BuildAction =
  let actions = lowerProviderSnapshot(ProviderGraphSnapshot(fragments: @[
    StoredGraphFragment(namespace: "fixture", nodes: @[actionNode(declared)])]),
    PathOnlyBuildIdentity(), root, [""]).actions
  for action in actions:
    if action.id == declared.id:
      return action
  raise newException(KeyError, "no lowered action " & declared.id)

proc edge(id, root: string; suppress: bool): BuildActionDef =
  ## A `hybrid` depfile edge, the shape D8 converts: the same shape as
  ## runquota's `t_isolated_environment` execution edge.
  let dep = root / (id & ".d")
  let output = root / (id & ".out")
  buildAction(id, inlineExecCall(@[getAppFilename(), ChildFlag,
      root / (id & ".env"), dep, output], root),
    outputs = @[output], depfile = dep,
    dependencyPolicy = makeDepfilePolicy(dep,
      suppressMonitorShimSeed = suppress),
    cacheable = false, actionCachePolicy = acfpHybrid)

proc monitoredConfig(root: string): tuple[config: BuildEngineConfig,
                                          shim: string] =
  let tools = prepareMonitorTools(getCurrentDir(), root, "seed-suppress")
  putEnv("REPRO_MONITOR_SHIM_LIB", tools.shim)
  result.shim = tools.shim
  result.config = BuildEngineConfig(
    cacheRoot: root / "cache",
    runQuotaCliPath: tools.monitorCliPath,
    monitorCliPath: tools.monitorCliPath,
    monitorCliArgs: tools.monitorCliArgs,
    maxParallelism: 1,
    stdoutLimit: 256 * 1024,
    stderrLimit: 256 * 1024,
    bypassRunQuota: true)

suite "an edge that suppresses the monitor shim seed is not monitored":
  test "a hybrid depfile edge with the seed suppressed runs unmonitored":
    let root = createTempDir("repro-seed-suppress-", "")
    let savedShim = getEnv("REPRO_MONITOR_SHIM_LIB")
    let hadShim = existsEnv("REPRO_MONITOR_SHIM_LIB")
    defer:
      if hadShim: putEnv("REPRO_MONITOR_SHIM_LIB", savedShim)
      else: delEnv("REPRO_MONITOR_SHIM_LIB")
      removeDir(root)
    resetBuildActionRegistry()
    let (config, shim) = monitoredConfig(root)
    when defined(linux):
      let inheritedPreload = getEnv("LD_PRELOAD")

    # Control: the same edge without the flag is converted by D8 and runs
    # under the monitor. Without this arm a host with no monitor wired at
    # all would pass the suppressed arm vacuously.
    let control = lowered(edge("seed-kept", root, false), root)
    check control.dependencyPolicy.kind == dgAutomaticMonitor
    let controlBuild = runBuild(graph([control]), config)
    check controlBuild.results.len == 1
    let controlRes = controlBuild.results[0]
    checkpoint(controlRes.stderr)
    check controlRes.status == asSucceeded
    check controlRes.monitorDepfilePath.len > 0
    when defined(linux):
      check shim in readFile(root / "seed-kept.env")

    # The edge the issue is about: it asked not to be monitored, so D8
    # leaves its depfile evidence in place and the engine neither wraps
    # nor seeds it.
    let suppressed = lowered(edge("seed-suppressed", root, true), root)
    check suppressed.dependencyPolicy.kind == dgRecognizedFormat
    check suppressed.dependencyPolicy.suppressMonitorShimSeed
    check suppressed.depfile.len > 0
    let suppressedBuild = runBuild(graph([suppressed]), config)
    check suppressedBuild.results.len == 1
    let suppressedRes = suppressedBuild.results[0]
    checkpoint(suppressedRes.stderr)
    check suppressedRes.status == asSucceeded
    check suppressedRes.monitorDepfilePath.len == 0
    when defined(linux):
      let childPreload = readFile(root / "seed-suppressed.env")
      checkpoint("child LD_PRELOAD: " & childPreload)
      if shim notin inheritedPreload:
        check shim notin childPreload
