## A connect to a pathname unix socket that nothing binds -- a stale endpoint
## -- is answered with the kernel's ECONNREFUSED and is not reported, so a
## `netDenied` action that probes one still succeeds.
##
## Sandbox-And-Monitoring.md, "Run-time enforcement of `netDenied` on Linux
## (SRE-M1)", the decision table's row for a socket file nothing binds.
##
## THE CASE. One process action runs a probe that, in order:
##
## 1. binds and listens at `<work>/own-stale.sock`, closes the listener
##    without unlinking the file, and connects to it: the action's own stale
##    endpoint, as a daemon that exited leaves behind (runquota's daemon
##    probing for a predecessor, a client waiting for a listener that has not
##    bound yet, a probe given a dead endpoint);
## 2. connects to `<work>/host-stale.sock`, a socket file this test bound and
##    closed on the host BEFORE the build: no listener anywhere, and not
##    covered, because the cover hides only sockets the host had bound;
## 3. binds, listens at and connects to `<work>/own.sock`: a live socket of
##    the action, allowed, so the probe connects (the confinement ran and did
##    not answer everything ECONNREFUSED).
##
## Each stale attempt gets ECONNREFUSED, exactly what the kernel answers, and
## the action succeeds with no `unix:` destination in its reason and no
## `network-violation` event. The trace carries no `network-unenforced`
## event for it: the supervisor decided these calls, so the case cannot pass
## because no confinement ran.
##
## Why it failed: `decide_unix` allowed a pathname socket only when the
## action's namespace binds it (sock_diag) or it is exempt. A socket whose
## listener had exited is listed nowhere, so it was classed as a host socket
## created after the action started and refused and reported, failing the
## action. Every client and daemon pair under `repro test` that probes a
## stale endpoint, restarts over one or waits for a listener hit it; eight of
## runquota's tests failed this way.
##
## The other side -- a socket the HOST binds after the action started is still
## refused and reported -- is
## `test_sam_netdenied_compile_edge_connect_is_refused_and_reported`, the
## negative control of this case: answering every socket the action's
## namespace does not bind, unreported, fails it.
##
## Falsifiable: with `decide_unix` before the fix, the action fails and its
## reason names `unix:<work>/own-stale.sock` and `unix:<work>/host-stale.sock`.
##
## NO MOCKS: the probe is this test's own executable; real sockets; the real
## engine and monitor.

import std/[os, posix, strutils, tempfiles, unittest]

import repro_build_engine
import repro_core
import repro_test_support

import ./rqe_cg5_plan_fixture
import ./sam_net_fixture

when isMainModule:
  let params = commandLineParams()
  if params.len > 0 and params[0] == NetProbeVerb:
    netProbeMain(params[1 .. ^1])
    quit 0

suite "a stale unix socket is answered, not reported":

  when defined(linux):
    test "test_sam_netdenied_stale_socket_is_answered_not_reported":
      let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
      # Short: a unix socket path must fit sun_path (108 bytes).
      let work = createTempDir("samst-", "")
      defer: removeDir(work)
      let probe = getAppFilename()
      let ownStale = work / "own-stale.sock"
      let hostStale = work / "host-stale.sock"
      let own = work / "own.sock"
      # The host's stale endpoint: bound, then closed, the file left behind.
      let hostFd = bindPassiveUnix(hostStale)
      require int(hostFd) >= 0
      discard posix.close(hostFd)
      var st: Stat
      require stat(hostStale.cstring, st) == 0 and S_ISSOCK(st.st_mode)

      # Positive control, outside the engine: both stale endpoints answer
      # ECONNREFUSED and the live one connects, so the same answers under the
      # engine are the kernel's, not an artefact of the probe.
      block control:
        let outFile = work / "control.txt"
        let ctl = runClosed([probe, NetProbeVerb, outFile,
          "staleunix=" & ownStale, "unix=" & hostStale, "selfunix=" & own],
          work, [])
        checkpoint ctl.output
        check ctl.code == 0
        check probeResults(outFile) == @[("staleunix", 111), ("unix", 111),
          ("selfunix", 0)]
        discard posix.unlink(ownStale.cstring)

      let tools = prepareMonitorTools(repoRoot, work / "monitor", "samst")
      putEnv("REPRO_MONITOR_SHIM_LIB", tools.shim)
      let outFile = work / "probe.txt"
      let act = action("probe",
        @[probe, NetProbeVerb, outFile, "staleunix=" & ownStale,
          "unix=" & hostStale, "selfunix=" & own],
        cwd = work, outputs = [outFile], commandStatsId = "sam-net-stale",
        governingLockIdentity = lockIdentityOutsideSolvedGraph())
      let run = runBuild(graph(@[act]), BuildEngineConfig(
        cacheRoot: work / "cache", runQuotaCliPath: tools.monitorCliPath,
        monitorCliPath: tools.monitorCliPath,
        monitorCliArgs: tools.monitorCliArgs, maxParallelism: 1'u32,
        stdoutLimit: 1024 * 1024, stderrLimit: 1024 * 1024,
        bypassRunQuota: true))
      for r in run.results:
        checkpoint r.id & ": " & $r.status & " " & r.reason & "\n" & r.stderr
      var violation, unenforced = false
      for t in run.trace:
        if "network" in t.event:
          checkpoint "trace " & t.event & " " & t.detail
        if t.actionId == "probe" and t.event == "network-violation":
          violation = true
        if t.actionId == "probe" and t.event == "network-unenforced":
          unenforced = true
      require run.results.len == 1
      let r = run.results[0]
      # Enforcement ran (anti-vacuity): otherwise nothing was decided.
      check not unenforced
      # The kernel's answers, unchanged by the supervisor ...
      check probeResults(outFile) == @[("staleunix", 111), ("unix", 111),
        ("selfunix", 0)]
      # ... and neither stale endpoint was reported.
      check r.status == asSucceeded
      check ("unix:" & ownStale) notin r.reason
      check ("unix:" & hostStale) notin r.reason
      check not violation
