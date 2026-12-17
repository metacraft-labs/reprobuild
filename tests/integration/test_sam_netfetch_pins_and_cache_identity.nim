## A process `netFetch` edge's pins are verified by the engine, and the
## network is part of an action's identity.
##
## Sandbox-And-Monitoring.md, "Run-time `netFetch` destinations as evidence
## (SRE-M2)", the SEC-865 amendments of 2026-12-16:
## * "A process `netFetch` edge is a pinned fetch": each pin names a
##   declared output and its sha256; when the action has run the engine
##   hashes the output, and a missing file or another digest fails the
##   action;
## * "Identity and the cache": the weak fingerprint mixes the `netFetch`
##   mode, the sorted destinations and the sorted pins, so a result made
##   with the network never answers an identical `netDenied` edge and a
##   changed destination or pin re-keys it; and a process `netFetch` action
##   that ran without its confinement (here: no monitor driver) is never
##   written to the cache.
##
## Falsifying mutations (each applied, the case observed to fail, reverted):
## `fetchPinFailures` returning nothing (the wrong-digest action succeeds);
## the `network-fetch-v1` mixing removed (the fingerprints are equal); the
## no-driver branch without `refuseCache` (the second unconfined run is a
## cache hit).
##
## NO MOCKS: the real engine, monitor and confinement; the action writes a
## real file (it reaches no network: its destination is never requested).

import std/[os, strutils, tempfiles, unittest]

import repro_build_engine
import repro_core
import repro_test_support

const
  Body = "pinned\n"
  BodyDigest = "dbdbfc4eea60c31dfdb68830dcf4393aa7e1fb5b64af6377e444c6c42e909203"
  WriteVerb = "fixture-write"

when isMainModule:
  let params = commandLineParams()
  if params.len in [3, 4] and params[0] == WriteVerb:
    writeFile(params[1], params[2])
    if params.len == 4:
      # A make-format depfile: what the run read (nothing).
      writeFile(params[3], params[1] & ":\n")
    quit 0

let work = createTempDir("sampins-", "")
let repoRoot = currentSourcePath().parentDir.parentDir.parentDir

proc pinnedAction(name, content, digest: string; depfile = ""): BuildAction =
  ## With ``depfile``, the action reports its reads in that file (a
  ## recognized format) instead of being monitored: an engine with no
  ## monitor driver runs it only so.
  let outFile = work / (name & ".out")
  let argv = @[getAppFilename(), WriteVerb, outFile, content] &
    (if depfile.len > 0: @[depfile] else: @[])
  result = action(name, argv, depfile = depfile,
    cwd = work, outputs = [outFile], cacheable = true,
    commandStatsId = "sam-netfetch-pins",
    governingLockIdentity = lockIdentityOutsideSolvedGraph())
  result.networkMode = netFetch
  result.netDestinations = @["https://pins.test/never-requested"]
  result.fetchPins = @[outFile & "=sha256:" & digest]

proc config(name: string; tools: MonitorTools; driver = true):
    BuildEngineConfig =
  BuildEngineConfig(cacheRoot: work / ("cache-" & name),
    runQuotaCliPath: tools.monitorCliPath,
    monitorCliPath: (if driver: tools.monitorCliPath else: ""),
    monitorCliArgs: (if driver: tools.monitorCliArgs else: @[]),
    maxParallelism: 1'u32, stdoutLimit: 1024 * 1024,
    stderrLimit: 1024 * 1024, bypassRunQuota: true)

suite "a process netFetch edge is pinned and keyed":
  test "the network is part of an action's identity":
    var denied = action("id", @["/bin/true"], outputs = ["o"],
      governingLockIdentity = lockIdentityOutsideSolvedGraph())
    var fetch = denied
    fetch.networkMode = netFetch
    fetch.netDestinations = @["https://a.test/", "https://b.test/"]
    fetch.fetchPins = @["o=sha256:" & BodyDigest]
    let fDenied = withNetworkEscapeHatchIdentity(denied).weakFingerprint
    let fFetch = withNetworkEscapeHatchIdentity(fetch).weakFingerprint
    check fDenied != fFetch
    var reordered = fetch
    reordered.netDestinations = @["https://b.test/", "https://a.test/"]
    check withNetworkEscapeHatchIdentity(reordered).weakFingerprint == fFetch
    var otherDest = fetch
    otherDest.netDestinations = @["https://a.test/", "https://c.test/"]
    check withNetworkEscapeHatchIdentity(otherDest).weakFingerprint != fFetch
    var otherPin = fetch
    otherPin.fetchPins = @["o=sha256:" & repeat("cd", 32)]
    check withNetworkEscapeHatchIdentity(otherPin).weakFingerprint != fFetch

  when defined(linux):
    let tools = prepareMonitorTools(repoRoot, work / "monitor", "sampins")
    putEnv("REPRO_MONITOR_SHIM_LIB", tools.shim)

    test "the engine verifies a pinned output":
      let good = runBuild(graph(@[pinnedAction("good", Body, BodyDigest)]),
        config("good", tools))
      checkpoint good.results[0].reason
      check good.results[0].status == asSucceeded
      let bad = runBuild(graph(@[pinnedAction("bad", "not what was pinned\n",
        BodyDigest)]), config("bad", tools))
      checkpoint bad.results[0].reason
      check bad.results[0].status == asFailed
      check "fetch pins not met" in bad.results[0].reason
      check BodyDigest in bad.results[0].reason
      var traced = false
      for t in bad.trace:
        if t.event == "network-fetch-pin-mismatch": traced = true
      check traced

    test "an unconfined process netFetch result is never cached":
      let act = pinnedAction("unconfined", Body, BodyDigest,
        depfile = work / "unconfined.d")
      let first = runBuild(graph(@[act]), config("unconfined", tools,
        driver = false))
      checkpoint first.results[0].reason & "\n" & first.results[0].stderr
      check first.results[0].status == asSucceeded
      let second = runBuild(graph(@[act]), config("unconfined", tools,
        driver = false))
      check second.results[0].status != asCacheHit
      check second.results[0].launched
