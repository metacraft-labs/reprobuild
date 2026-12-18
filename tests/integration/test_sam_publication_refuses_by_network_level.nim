## Binary-cache publication reads a result's `netDenied` enforcement level:
## an enforced result is published, live and from a later local hit, and a
## local hit whose record states no level fails closed.
##
## Sandbox-And-Monitoring.md, "Run-time `netDenied` on macOS and Windows
## (SRE-M3)", "Where M3-b and M3-w1 apply", reading (b).
##
## THE CASE (Linux, where a monitored process action is enforced):
##
## 1. A `netDenied` process action runs under the monitor, so its level is
##    `enforced`. Neither the live result nor a second build's local hit is
##    refused for its network level (the control). Whether a later gate
##    refuses it is the host's business: on a host whose Nix store holds no
##    NAR hash for a path the shell reads, the store-path gate refuses it,
##    and that gate runs AFTER the network one.
## 2. Its input-access sidecar is rewritten as the version 4 sidecar an
##    engine before the level wrote (the same bytes without the trailing
##    level byte). A third build's local hit is NOT offered, and the refusal
##    names the missing level: the network gate, which comes first, refuses
##    it, whatever the later gates would say.
##
## `enforced-lossy` (macOS) and `observed` (Windows) cannot be produced on
## Linux; `networkPublicationRefusal` refuses them, which
## `t_network_enforcement_level` pins for every level.
##
## Falsifying mutation (applied, the case observed to fail, reverted): the
## binary-cache publisher ignoring the network refusal (case 2 is not refused
## for its missing level).
##
## MOCK POLICY: the binary-cache publisher is a recording closure in the
## engine's hook slot, as in `t_publishers_refuse_level1_records`: what is
## under test is what the ENGINE offers it. Everything else is real: the
## engine, the monitor, `/bin/sh`, the action cache on disk.

import std/[os, strutils, tempfiles, unittest]

import repro_build_engine
import repro_cli_support/portable_cache
import repro_core
import repro_local_store
import repro_test_support
import repro_test_support/reasoned_skip

import ./rqe_cg5_plan_fixture

proc sidecars(cacheRoot: string): seq[string] =
  for path in walkDirRec(cacheRoot):
    if path.endsWith(InputAccessFileExt):
      result.add(path)

suite "binary-cache publication reads the network level (SRE-M3 step 5b)":

  test "test_sam_publication_refuses_by_network_level":
    when not defined(linux):
      skip("only Linux enforces a monitored process action; the other " &
        "levels are t_network_enforcement_level's")
    else:
      let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
      let work = createTempDir("sampub-", "")
      defer: removeDir(work)
      createDir(work / "src")
      createDir(work / "out")
      writeFile(work / "src" / "in.txt", "input\n")
      let tools = prepareMonitorTools(repoRoot, work / "monitor", "sampub")
      putEnv("REPRO_MONITOR_SHIM_LIB", tools.shim)
      var act = action("copy", @["/bin/sh", "-c",
          "cat src/in.txt > out/out.txt"],
        cwd = work, outputs = [work / "out" / "out.txt"],
        commandStatsId = "sam-pub-copy",
        governingLockIdentity = lockIdentityOutsideSolvedGraph())
      act.inputs = @[work / "src" / "in.txt"]
      act.cacheable = true
      var offered: ref seq[string]
      new(offered)
      var config = BuildEngineConfig(cacheRoot: work / "cache",
        runQuotaCliPath: tools.monitorCliPath,
        monitorCliPath: tools.monitorCliPath,
        monitorCliArgs: tools.monitorCliArgs, maxParallelism: 1'u32,
        stdoutLimit: 1024 * 1024, stderrLimit: 1024 * 1024,
        bypassRunQuota: true)
      # The host bindings `repro build`'s configuration carries: `/bin/sh`
      # reads the Nix store, which a key may name only by its store path and
      # NAR hash; without the resolver the record stays on this host and the
      # control would be refused for that reason, not the network level.
      wireHostBindings(config)
      # Intermediate scope: the action qualifies without a recipe-declared
      # identity. `publishCachedResults`: a local hit is offered too.
      config.binaryCacheIntermediateScope = true
      config.publishCachedResults = true
      config.binaryCachePublisher = proc (req: BinaryCachePublishRequest):
          BinaryCachePublishResult {.gcsafe, closure.} =
        {.cast(gcsafe).}:
          offered[].add(req.actionId)
        BinaryCachePublishResult(ok: true)
      proc build(): (ActionResult, string) =
        offered[].setLen(0)
        let run = runBuild(graph(@[act]), config)
        require run.results.len == 1
        var trace = ""
        for t in run.trace:
          trace.add(t.event & ": " & t.detail & "\n")
        checkpoint run.results[0].id & ": " & $run.results[0].status & " " &
          run.results[0].reason
        checkpoint trace
        (run.results[0], trace)

      # 1. Enforced, live and from a hit.
      let (live, liveTrace) = build()
      require live.status == asSucceeded
      check live.networkLevel == "enforced"
      check "network confinement" notin liveTrace
      let (hit, hitTrace) = build()
      require hit.status in {asCacheHit, asUpToDate}
      check "network confinement" notin hitTrace

      # 2. The sidecar rewritten as version 4: no level, so fail closed.
      let found = sidecars(work / "cache")
      require found.len == 1
      var raw = readFile(found[0])
      require raw.len > 6
      require raw[4] == char(5) and raw[5] == char(0)
      check raw[^1] == char(ord(nelEnforced))
      raw.setLen(raw.len - 1)
      raw[4] = char(4)
      writeFile(found[0], raw)
      let (old, oldTrace) = build()
      require old.status in {asCacheHit, asUpToDate}
      check offered[].len == 0
      check "binary-cache-publish-refused" in oldTrace
      check "states no network confinement level" in oldTrace
