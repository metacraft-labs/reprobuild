## A `netDenied` action that connects out is refused and reported at run time
## on Linux, and fails as a build error naming each destination.
##
## Sandbox-And-Monitoring.md, "Run-time enforcement of `netDenied` on Linux
## (SRE-M1)".
##
## THE CASE. One process action, `netDenied` like every process action, runs
## a probe that tries, in order:
##
## 1. a pathname unix socket this test bound BEFORE the build (a local proxy
##    the host already had): the cover makes it a non-socket in the action's
##    view, so the attempt gets ECONNREFUSED and reaches nothing;
## 2. a TCP listener of this test on 127.0.0.1: refused (ECONNREFUSED) and
##    reported;
## 3. a pathname unix socket this test binds only AFTER the action has
##    started (a proxy the cover cannot know about): refused (ECONNREFUSED)
##    and reported;
## 4. a TCP listener and a pathname unix socket the action binds itself:
##    both allowed (the namespace's loopback and sock_diag say they are the
##    action's), so the probe connects to each.
##
## The action fails (`asFailed`) although the probe exits 0; the result's
## reason names `127.0.0.1:<port>` and `unix:<late path>`; neither listener
## and neither unix socket accepted anything; the trace carries
## `network-violation`.
##
## POSITIVE CONTROL: the same probe run outside the engine, against the same
## three destinations, connects to all three, so a zero count under the
## engine means the attempt was stopped, not that it was never made.
##
## A SECOND CASE, "an action's own unix socket on a high-minor filesystem is
## its own": the action binds and connects to a pathname socket on a tmpfs
## whose device minor is 256 or more (reached inside `unshare -rm` by mounting
## padding tmpfs instances first). The supervisor recognises the action's own
## sockets by the device and inode socket diagnostics report, in the kernel's
## `major << 20 | minor` encoding; comparing it with `stat`'s encoding, which
## agrees only below minor 256, refused this connection and failed the action
## (found in review, 2026-12-11). The case asserts the connection is made and
## the action succeeds.
##
## Falsifying mutations (each applied, the case observed to fail, reverted):
## `decide_unix` in `net_confine_linux.c` allowing every pathname socket
## (the late proxy accepts the connection: check `lateAccepted == 0` fails,
## and the reason no longer names it); the engine not reading the report
## (`netDeniedFailureReason` unused: the action succeeds).
##
## NO MOCKS: the probe is this test's own executable (`fixture-net-probe`);
## real sockets; the real engine and monitor.

import std/[os, osproc, strutils, tempfiles, unittest]

import repro_build_engine
import repro_core
import repro_test_support

import ./rqe_cg5_plan_fixture
import ./sam_net_fixture

proc writeReady(path: string) {.thread.} =
  ## Writes `path` once the late unix socket is bound, releasing the probe.
  var n = 0
  while not unixListenerBound() and n < 3000:
    sleep(10); inc n
  writeFile(path, "")

when isMainModule:
  let params = commandLineParams()
  if params.len > 0 and params[0] == NetProbeVerb:
    netProbeMain(params[1 .. ^1])
    quit 0
  if params.len == 2 and params[0] == "fixture-high-minor-build":
    # Inside the parent's user and mount namespace, `params[1]/high` is a
    # tmpfs whose minor is 256 or more. One action binds and dials its own
    # socket there.
    let work = params[1]
    let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
    let tools = prepareMonitorTools(repoRoot, work / "monitor", "samnet-hi")
    putEnv("REPRO_MONITOR_SHIM_LIB", tools.shim)
    let high = work / "high"
    let outFile = high / "probe.txt"
    let act = action("own-socket",
      @[getAppFilename(), NetProbeVerb, outFile, "selfunix=" & high / "own.sock"],
      cwd = high, outputs = [outFile], commandStatsId = "sam-net-own-socket",
      governingLockIdentity = lockIdentityOutsideSolvedGraph())
    let run = runBuild(graph(@[act]), BuildEngineConfig(
      cacheRoot: work / "cache", runQuotaCliPath: tools.monitorCliPath,
      monitorCliPath: tools.monitorCliPath,
      monitorCliArgs: tools.monitorCliArgs, maxParallelism: 1'u32,
      stdoutLimit: 1024 * 1024, stderrLimit: 1024 * 1024,
      bypassRunQuota: true))
    echo "status=", run.results[0].status
    echo "reason=", run.results[0].reason
    for (what, err) in probeResults(outFile):
      echo "probe ", what, "=", err
    quit 0

suite "netDenied is enforced at run time on Linux":

  when defined(linux):
    test "test_sam_netdenied_compile_edge_connect_is_refused_and_reported":
      let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
      # Short: a unix socket path must fit sun_path (108 bytes).
      let work = createTempDir("samnet-", "")
      defer: removeDir(work)
      let probe = getAppFilename()
      let listener = startListener()
      defer: listener.stop()
      let early = work / "early.sock"
      let earlyFd = bindPassiveUnix(early)
      require int(earlyFd) >= 0
      let late = work / "late.sock"

      # Positive control, outside the engine.
      block control:
        var lateListener: UnixListener
        lateListener.startUnixListener(late)
        let outFile = work / "control.txt"
        let ctl = runClosed([probe, NetProbeVerb, outFile,
          "unix=" & early,
          "tcp=" & listener.address, "unix=" & late], work, [])
        checkpoint ctl.output
        check ctl.code == 0
        check probeResults(outFile) == @[("unix", 0), ("tcp", 0), ("unix", 0)]
        check listener.accepted > 0
        check drainPending(earlyFd) == 1
        check unixAcceptedCount() == 1
        lateListener.stop()
        listener.resetCount()

      let tools = prepareMonitorTools(repoRoot, work / "monitor", "samnet")
      putEnv("REPRO_MONITOR_SHIM_LIB", tools.shim)
      let started = work / "started"
      let ready = work / "ready"
      var lateListener: UnixListener
      # Bound only once the action has started: the cover cannot know it.
      lateListener.startUnixListener(late, bindAfter = started)
      let outFile = work / "probe.txt"
      # The probe touches `started`, then waits for `ready`, which the test
      # writes once the late socket is bound.
      let act = action("probe",
        @[probe, NetProbeVerb, outFile, "unix=" & early, "tcp=" & listener.address,
          "touch=" & started, "wait=" & ready, "unix=" & late, "selftcp",
          "selfunix=" & work / "own.sock"],
        cwd = work, outputs = [outFile], commandStatsId = "sam-net-probe",
        governingLockIdentity = lockIdentityOutsideSolvedGraph())
      # The test thread that writes `ready` once the late socket is bound.
      var readyThread: Thread[string]
      createThread(readyThread, writeReady, ready)
      let config = BuildEngineConfig(cacheRoot: work / "cache",
        runQuotaCliPath: tools.monitorCliPath,
        monitorCliPath: tools.monitorCliPath,
        monitorCliArgs: tools.monitorCliArgs, maxParallelism: 1'u32,
        stdoutLimit: 1024 * 1024, stderrLimit: 1024 * 1024,
        bypassRunQuota: true)
      let run = runBuild(graph(@[act]), config)
      joinThread(readyThread)
      for r in run.results:
        checkpoint r.id & ": " & $r.status & " " & r.reason & "\n" & r.stderr
      for t in run.trace:
        if "network" in t.event:
          checkpoint "trace " & t.event & " " & t.detail
      require run.results.len == 1
      let r = run.results[0]
      # The probe ran to its end: every attempt was answered, none connected.
      # ECONNREFUSED for the three host destinations; the action's own two
      # connected.
      check probeResults(outFile) == @[("unix", 111), ("tcp", 111),
        ("unix", 111), ("selftcp", 0), ("selfunix", 0)]
      check listener.accepted == 0
      check drainPending(earlyFd) == 0
      let lateAccepted = unixAcceptedCount()
      check lateAccepted == 0
      lateListener.stop()
      # A build error naming both reported destinations, not the covered one.
      check r.status == asFailed
      check listener.address in r.reason
      check ("unix:" & late) in r.reason
      check ("unix:" & early) notin r.reason
      var violation = false
      for t in run.trace:
        if t.actionId == "probe" and t.event == "network-violation":
          violation = true
      check violation

    test "test_sam_netdenied_compile_edge_connect_is_refused_and_reported: " &
        "an action's own unix socket on a high-minor filesystem is its own":
      let unshare = findExe("unshare")
      let mountpoint = findExe("mountpoint")
      require unshare.len > 0 and mountpoint.len > 0
      let work = createTempDir("samhi-", "")
      defer: removeDir(work)
      # In a new user and mount namespace (`unshare -rm`), mount padding
      # tmpfs instances until a fresh one gets a minor of 256 or more, then
      # run the build there.
      let script = """
set -e
W="$1"
mkdir -p "$W/pad" "$W/high"
i=0
while :; do
  mount -t tmpfs none "$W/high"
  minor=$(mountpoint -d "$W/high" | cut -d: -f2)
  [ "$minor" -ge 256 ] && break
  umount "$W/high"
  mkdir -p "$W/pad/$i"
  mount -t tmpfs none "$W/pad/$i"
  i=$((i + 1))
  [ "$i" -lt 4000 ] || exit 3
done
echo "minor=$minor"
exec "$0" fixture-high-minor-build "$W"
"""
      let (output, code) = execCmdEx(quoteShellCommand(
        [unshare, "-rm", "/bin/sh", "-c", script, getAppFilename(), work]))
      checkpoint output
      require code == 0
      let minorLine = output.split("minor=")[1].splitLines()[0]
      check parseInt(minorLine) >= 256
      check "probe selfunix=0" in output
      check "status=asSucceeded" in output
