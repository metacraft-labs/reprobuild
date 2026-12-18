## A `netDenied` action is confined by its Seatbelt profile on macOS: TCP to
## a host listener (and to its own, loopback included), a host pathname unix
## socket, and name resolution are all refused; its own unix socket is not.
##
## Sandbox-And-Monitoring.md, "Run-time `netDenied` on macOS and Windows
## (SRE-M3)", position M3-a and "Mechanism (macOS)".
##
## THE CASE. One process action runs the probe of `sam_net_fixture`, which
## tries, in order: a TCP listener of this test on 127.0.0.1; a pathname unix
## socket this test bound under /private/tmp, outside the action's own
## directories (a local proxy the host has); a TCP listener the action binds
## itself (loopback, denied on macOS: Seatbelt cannot tell it from a host
## service, the operator's decision of 2026-12-18); a unix socket the action
## binds in its own working directory (allowed); and resolving
## `example.com` (name resolution goes through mDNSResponder, which the
## profile denies; `localhost` is answered without it, measured on macOS
## 26.5.1, so it cannot show the denial).
##
## What this asserts is what is reliably observable (threat model G41): the
## DENIAL always holds, so the probe's results are exact; the action is
## recorded `network-enforced-lossy`; its result is not served from the cache
## to a second build; and every denial report that does arrive fails the
## action as a build error naming the destination. Whether a given report
## arrives is not asserted: the kernel can drop it before the log.
##
## POSITIVE CONTROL: the same probe run outside the engine reaches both host
## listeners, its own TCP listener and its own unix socket, so a refusal
## under the engine is the profile's doing. The name is checked only when
## the control resolves it (a host without a resolver cannot show it).
##
## Falsifying mutations (each applied, the case observed to fail, reverted):
## dropping the unix-socket deny from `seatbeltNetDeniedProfile` (the host
## socket connects and the name resolves through mDNSResponder's socket);
## `netDeniedEnforced` returning false on macOS (nothing is confined: the
## probe connects everywhere, and no `network-enforced-lossy` trace).
##
## NO MOCKS: the probe is this test's own executable (`fixture-net-probe`);
## real sockets; the real engine, monitor and Seatbelt.

import std/[os, posix, strutils, tempfiles, unittest]

import repro_build_engine
import repro_core
import repro_test_support
import repro_test_support/reasoned_skip

import ./rqe_cg5_plan_fixture
import ./sam_net_fixture

when isMainModule:
  let params = commandLineParams()
  if params.len > 0 and params[0] == NetProbeVerb:
    netProbeMain(params[1 .. ^1])
    quit 0

suite "netDenied is enforced at run time on macOS (SRE-M3)":

  test "test_sam_macos_netdenied_seatbelt_refuses_ip_unix_and_dns":
    when not defined(macosx):
      skip("the Seatbelt profile is macOS's; Linux is SRE-M1's tests")
    else:
      let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
      let work = createTempDir("samnetmac-", "")
      defer: removeDir(work)
      let probe = getAppFilename()
      let listener = startListener()
      defer: listener.stop()
      # Outside the action's own directories (its working directory and
      # TMPDIR, which `createTempDir` is under): a socket the host has.
      let hostSock = "/private/tmp/samnetmac-" & $getpid() & ".sock"
      if fileExists(hostSock): removeFile(hostSock)
      var hostListener: UnixListener
      hostListener.startUnixListener(hostSock)
      defer:
        hostListener.stop()
        if fileExists(hostSock): removeFile(hostSock)
      let ownSock = work / "own.sock"
      var controlResolves = false
      let ops = @["tcp=" & listener.address, "unix=" & hostSock, "selftcp",
        "selfunix=" & ownSock, "dns=example.com"]

      block control:
        let outFile = work / "control.txt"
        let ctl = runClosed(@[probe, NetProbeVerb, outFile] & ops, work, [])
        checkpoint ctl.output
        check ctl.code == 0
        let c = probeResults(outFile)
        check c.len == 5
        if c.len == 5:
          check c[0 .. 3] == @[("tcp", 0), ("unix", 0), ("selftcp", 0),
            ("selfunix", 0)]
          controlResolves = c[4] == ("dns", 0)
        check listener.accepted > 0
        check unixAcceptedCount() == 1
        listener.resetCount()
        if fileExists(ownSock): removeFile(ownSock)

      let tools = prepareMonitorTools(repoRoot, work / "monitor", "samnetmac")
      putEnv("REPRO_MONITOR_SHIM_LIB", tools.shim)
      let outFile = work / "probe.txt"
      let act = action("probe", @[probe, NetProbeVerb, outFile] & ops,
        cwd = work, outputs = [outFile], commandStatsId = "sam-net-mac-probe",
        governingLockIdentity = lockIdentityOutsideSolvedGraph())
      let config = BuildEngineConfig(cacheRoot: work / "cache",
        runQuotaCliPath: tools.monitorCliPath,
        monitorCliPath: tools.monitorCliPath,
        monitorCliArgs: tools.monitorCliArgs, maxParallelism: 1'u32,
        stdoutLimit: 1024 * 1024, stderrLimit: 1024 * 1024,
        bypassRunQuota: true)
      proc lossyTrace(run: BuildRunResult): bool =
        for t in run.trace:
          if t.actionId == "probe" and t.event == "network-enforced-lossy":
            return true
      let acceptedBefore = unixAcceptedCount()
      let run = runBuild(graph(@[act]), config)
      for r in run.results:
        checkpoint r.id & ": " & $r.status & " " & r.reason & "\n" & r.stderr
      for t in run.trace:
        if "network" in t.event:
          checkpoint "trace " & t.event & " " & t.detail
      require run.results.len == 1
      let r = run.results[0]
      # The denial: exact. EPERM for every route out, its own TCP listener
      # included; its own unix socket connects; the name does not resolve.
      let res = probeResults(outFile)
      check res.len == 5
      if res.len == 5:
        check res[0] == ("tcp", int(EPERM))
        check res[1] == ("unix", int(EPERM))
        check res[2] == ("selftcp", int(EPERM))
        check res[3] == ("selfunix", 0)
        check res[4][0] == "dns"
        if controlResolves:
          check res[4][1] != 0
        else:
          checkpoint "the control did not resolve example.com; dns not checked"
      check listener.accepted == 0
      check unixAcceptedCount() == acceptedBefore
      check run.lossyTrace
      # A report that arrived fails the action, naming what was denied.
      if r.status == asFailed:
        check "network-outbound" in r.reason or "mach-lookup" in r.reason
      else:
        checkpoint "no denial report reached the stream this run (G41)"
      # Not served from the cache: a second build runs the action again.
      if fileExists(outFile): removeFile(outFile)
      if fileExists(ownSock): removeFile(ownSock)
      let again = runBuild(graph(@[act]), config)
      require again.results.len == 1
      check again.results[0].status notin {asCacheHit, asUpToDate}
      check fileExists(outFile)
