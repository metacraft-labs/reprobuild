## The declared network escape hatch (SRE-AREQ2): an edge that declares it
## reaches the network, is visible in the plan, is keyed apart from the edge
## that does not, and is reported every time it runs; the edge that does not
## declare it is refused.
##
## Sandbox-And-Monitoring.md, "The declared network escape hatch
## (SRE-AREQ2)".
##
## THE CASES:
##
## 1. declared and reported: a probe that connects to this test's TCP
##    listener, with `networkEscapeHatch` set, succeeds and the listener
##    accepts; the trace carries `network-escape-hatch` with the
##    justification; `BuildRunResult.networkEscapeHatches` names the edge;
##    the build output's line (`networkEscapeHatchLines`) names it. The same
##    edge without the hatch fails and the listener accepts nothing.
## 2. isolated in the cache: a cacheable `cp` edge built with the hatch, then
##    without it, into one cache. The hatched edge's second build is a hit;
##    the unhatched edge is NOT served the hatched record (it runs), and its
##    own second build is a hit. Their weak fingerprints differ
##    (`withNetworkEscapeHatchIdentity`).
## 3. visible in the plan and audited: `repro graph --json`'s action object
##    (`buildActionJson`) carries the justification; the graph audit refuses
##    a blank justification and a hatch on a `netFetch` edge.
##
## Falsifying mutations (each applied, the named case observed to fail,
## reverted): not mixing the hatch into the key (case 2: the unhatched edge is
## a hit on the hatched record); confining a hatched edge anyway (case 1: it
## fails); not recording the use (case 1: no trace event, no line).
##
## NO MOCKS: the probe is this test's own executable (`fixture-net-probe`);
## real sockets; the real engine, monitor and `cp`.

import std/[json, os, strutils, tempfiles, unittest]

import repro_build_engine
import repro_core
import repro_local_store
import repro_cli_support
import repro_test_support

import ./rqe_cg5_plan_fixture
import ./sam_net_fixture

const Why = "the test's fixture server is the edge's subject"

let repoRoot = currentSourcePath().parentDir.parentDir.parentDir

proc configFor(tools: MonitorTools; root: string): BuildEngineConfig =
  BuildEngineConfig(cacheRoot: root / "cache",
    runQuotaCliPath: tools.monitorCliPath,
    monitorCliPath: tools.monitorCliPath,
    monitorCliArgs: tools.monitorCliArgs, maxParallelism: 1'u32,
    stdoutLimit: 1024 * 1024, stderrLimit: 1024 * 1024,
    bypassRunQuota: true)

proc describe(run: BuildRunResult): string =
  for r in run.results:
    result.add r.id & ": " & $r.status & " " & r.reason & "\n" & r.stderr & "\n"
  for t in run.trace:
    if "network" in t.event or "cache" in t.event:
      result.add "trace " & t.event & " " & t.detail & "\n"

proc cpEdge(project: string; hatch: string): BuildAction =
  let cp = findExe("cp", followSymlinks = false)
  doAssert cp.len > 0
  result = action("copy", [cp, "input.txt", "out/copy.txt"], cwd = project,
    inputs = ["input.txt"], outputs = ["out/copy.txt"],
    governingLockIdentity = lockIdentityOutsideSolvedGraph(),
    dependencyPolicy = automaticMonitorGatheringPolicy())
  result.cacheable = true
  result.actionCachePolicy = ffpHybrid
  result.env = @["PATH=" & parentDir(cp)]
  result.isolateHostEnvironment = true
  result.networkEscapeHatch = hatch

when isMainModule:
  let params = commandLineParams()
  if params.len > 0 and params[0] == NetProbeVerb:
    netProbeMain(params[1 .. ^1])
    quit 0

suite "the network escape hatch":

  when defined(linux):
    test "test_sam_network_escape_hatch_is_declared_visible_isolated_and_" &
        "reported: declared, it reaches the network and is reported":
      let root = createTempDir("samhatch-", "")
      defer: removeDir(root)
      let probe = getAppFilename()
      let listener = startListener()
      defer: listener.stop()
      let tools = prepareMonitorTools(repoRoot, root / "monitor", "samhatch")
      putEnv("REPRO_MONITOR_SHIM_LIB", tools.shim)
      proc probeEdge(hatch: string): BuildAction =
        result = action("probe", [probe, NetProbeVerb, root / "probe.txt",
          "tcp=" & listener.address], cwd = root,
          outputs = [root / "probe.txt"], commandStatsId = "sam-hatch-probe",
          governingLockIdentity = lockIdentityOutsideSolvedGraph())
        result.networkEscapeHatch = hatch
      let hatched = runBuild(graph(@[probeEdge(Why)]), configFor(tools, root))
      checkpoint describe(hatched)
      check hatched.results[0].status == asSucceeded
      check probeResults(root / "probe.txt") == @[("tcp", 0)]
      check listener.accepted > 0
      var traced = false
      for t in hatched.trace:
        if t.actionId == "probe" and t.event == "network-escape-hatch" and
            Why in t.detail:
          traced = true
      check traced
      check hatched.networkEscapeHatches.len == 1
      check hatched.networkEscapeHatches[0].actionId == "probe"
      check hatched.networkEscapeHatches[0].justification == Why
      let lines = networkEscapeHatchLines(hatched)
      check lines.len == 1
      check "probe" in lines[0] and Why in lines[0]
      listener.resetCount()
      # The same edge, undeclared: refused.
      let denied = runBuild(graph(@[probeEdge("")]),
        configFor(tools, root / "denied"))
      checkpoint describe(denied)
      check denied.results[0].status == asFailed
      check listener.address in denied.results[0].reason
      check listener.accepted == 0
      check denied.networkEscapeHatches.len == 0
      check networkEscapeHatchLines(denied).len == 0

    test "test_sam_network_escape_hatch_is_declared_visible_isolated_and_" &
        "reported: a hatched result never answers the unhatched edge":
      let root = createTempDir("samhatch-", "")
      defer: removeDir(root)
      let tools = prepareMonitorTools(repoRoot, root / "monitor", "samhatch")
      putEnv("REPRO_MONITOR_SHIM_LIB", tools.shim)
      let project = root / "project"
      createDir(project / "out")
      writeFile(project / "input.txt", "payload\n")
      let config = configFor(tools, root)
      let h1 = runBuild(graph(@[cpEdge(project, Why)]), config)
      let h2 = runBuild(graph(@[cpEdge(project, Why)]), config)
      checkpoint describe(h1)
      checkpoint describe(h2)
      check h1.results[0].status == asSucceeded
      check h2.results[0].status == asCacheHit
      let u1 = runBuild(graph(@[cpEdge(project, "")]), config)
      let u2 = runBuild(graph(@[cpEdge(project, "")]), config)
      checkpoint describe(u1)
      checkpoint describe(u2)
      check u1.results[0].status == asSucceeded
      check u2.results[0].status == asCacheHit
      check withNetworkEscapeHatchIdentity(cpEdge(project, Why)).
        weakFingerprint != withNetworkEscapeHatchIdentity(
          cpEdge(project, "")).weakFingerprint
      # Unhatched, the identity is the action's own.
      check withNetworkEscapeHatchIdentity(cpEdge(project, "")).
        weakFingerprint == cpEdge(project, "").weakFingerprint

  test "test_sam_network_escape_hatch_is_declared_visible_isolated_and_" &
      "reported: visible in the plan, and audited":
    let project = getTempDir()
    let edge = cpEdge(project, Why)
    let node = buildActionJson(edge)
    check node["networkEscapeHatch"].getStr == Why
    check node["networkMode"].getStr == "netDenied"
    check buildActionJson(cpEdge(project, ""))["networkEscapeHatch"].
      getStr == ""
    check auditNetworkPolicy(graph(@[edge])).len == 0
    let blank = auditNetworkPolicy(graph(@[cpEdge(project, "  ")]))
    check blank.len == 1
    check "blank" in blank[0].reason
    var fetch = builtinAction(bakMetadataFetch, "fetch",
      networkMode = netFetch, netDestinations = ["https://index.example/"],
      governingLockIdentity = lockIdentityOutsideSolvedGraph())
    fetch.networkEscapeHatch = Why
    let onFetch = auditNetworkPolicy(graph(@[fetch]))
    check onFetch.len == 1
    check "netFetch" in onFetch[0].reason
