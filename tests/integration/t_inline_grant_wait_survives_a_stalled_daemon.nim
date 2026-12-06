## An action queued for an inline RunQuota grant survives a daemon that stops
## draining its socket, and an action RunQuota stops before it starts is
## reported as not started.
##
## WHY. A ~4 h `repro build` on a host at load ~180 failed `ct-test` with
## "runquota inline grant polling failed: RQSP frame write timed out", status
## asFailed, exit code 1, launched=true -- though it never ran. Two defects,
## one case each:
##
## * the scheduler's bounded grant poll sends a `GrantNext` with a 20 ms
##   bound. When the daemon is not draining its socket for that long, nothing
##   is written and the stream is intact, yet the poll raised and the engine
##   failed the waiting action at once. Silence from the daemon is bounded by
##   the engine's own unresponsive-daemon clock (`REPRO_RUNQUOTA_GRANT_TIMEOUT`,
##   ten minutes); an unwritable request is that silence, not a failure;
## * an action the coordinator fails before its process starts (here: the
##   queue bound) was reported like a command that ran and exited 1. It is
##   reported `launched=false` with `RunQuotaNotStartedReason`, and the
##   console headline says "action not started" without an exit code.
##
## HOW THE STALL IS MADE, WITHOUT A HOOK IN THE ENGINE OR THE DAEMON. Once the
## second action has queued, the progress observer stops the daemon
## (`SIGSTOP`) and fills the engine's own connection to it with
## `LeaseObservation` frames: real one-way protocol frames that the daemon
## reads, counts as refused (they name no lease of the session) and never
## answers. The connection is found by asking each of this process's
## descriptors for its peer (`getpeername`), so no engine internals are
## reached into. Frames are sent until the socket stops reporting itself
## writable, which is what the engine's bounded write waits for. Each frame
## is a few dozen bytes, so the kernel takes it whole or not at all, and the
## stream stays framed. A separate process resumes the daemon three seconds
## later, so nothing the engine blocks on can keep the daemon stopped.
##
## NO MOCKS: every decision is a real `runquotad`'s and every action a real
## child process. Linux only: the connection is found through /proc/self/fd.

import std/[os, osproc, posix, strutils, tables, tempfiles, times, unittest]

import runquota_client
import runquota_core
import runquota_protocol
import repro_build_engine
import repro_core
import repro_depfile
import repro_runquota

import repro_test_support

const GiB = 1024'u64 * 1024'u64 * 1024'u64

proc fixtureMain(args: seq[string]) =
  # <mode> <marker-dir> <tag> <output> <depfile>
  if args.len < 6:
    quit 64
  let dir = args[2]
  let tag = args[3]
  if args[1] == "linger":
    sleep(6000)
  createDir(dir)
  writeFile(dir / (tag & ".done"), $epochTime())
  createDir(args[4].splitPath.head)
  writeFile(args[4], tag & "\n")
  createDir(args[5].splitPath.head)
  writeFile(args[5], "out/" & tag & ".txt:\n")

when isMainModule:
  let params = commandLineParams()
  if params.len > 0 and params[0] == "fixture-action":
    fixtureMain(params)
    quit 0

proc depfilePolicy(depfile: string): DependencyGatheringPolicy =
  DependencyGatheringPolicy(
    kind: dgRecognizedFormat,
    completeness: decComplete,
    recognizedReports: @[RecognizedDependencyReportSpec(
      formatName: DependencyFormatName(MakeDepfileFormatName),
      outputs: @[ExpectedDependencyFile(logicalName: "deps",
        path: depfile, required: true)],
      completeness: decComplete)])

proc sizedAction(app, workRoot, markers, mode, tag: string;
                 cpuMilli: uint32): BuildAction =
  let depfile = "deps/" & tag & ".d"
  action(tag, [app, "fixture-action", mode, markers, tag,
    workRoot / "out" / (tag & ".txt"), workRoot / depfile],
    cwd = workRoot, outputs = ["out/" & tag & ".txt"],
    commandStatsId = tag, cpuMilli = cpuMilli,
    memoryBytes = GiB div 4,
    dependencyPolicy = depfilePolicy(depfile),
    governingLockIdentity = lockIdentityOutsideSolvedGraph())

type DaemonFixture = object
  root: string
  socket: string
  process: Process

proc startDaemon(prefix: string; cpuMilli: int): DaemonFixture =
  ## A private `runquotad` with a one-CPU budget from its host-config file.
  result.root = createTempDir(prefix, "")
  result.socket = runquotaSocketEndpoint(prefix & "-" &
    $getCurrentProcessId() & "-" & result.root.extractFilename)
  let budget = result.root / "runquotad.toml"
  writeFile(budget, "schema = \"runquota.host-config.v1\"\n[machine]\n" &
    "memory_bytes = " & $(4'u64 * GiB) & "\ncpu_milli = " & $cpuMilli & "\n")
  putEnv("RUNQUOTA_SOCKET", result.socket)
  result.process = startProcess(requireRunQuotaDaemonBin(getCurrentDir()),
    args = ["--socket", result.socket, "--host-config", budget,
      "--host-identity-file", result.root / "host-id", "--no-write-stats",
      "--ambient-sample-interval-millis", "0",
      "--memory-pressure-source", "unavailable"],
    options = {poUsePath, poParentStreams})
  for _ in 0 ..< 400:
    if isRunQuotaDaemonReachable(): break
    sleep(25)

proc stop(fixture: var DaemonFixture) =
  ## Never raises: it runs from `defer`. A stopped daemon cannot act on
  ## SIGTERM, so it is resumed first.
  try:
    if fixture.process.running:
      discard posix.kill(Pid(fixture.process.processID), SIGCONT)
      fixture.process.terminate()
      discard fixture.process.waitForExit(10_000)
    if fixture.process.running:
      fixture.process.kill()
      discard fixture.process.waitForExit(10_000)
    fixture.process.close()
  except CatchableError:
    discard
  delEnv("RUNQUOTA_SOCKET")
  try: removeDir(fixture.root)
  except CatchableError: discard

proc engineConfig(root, app: string): BuildEngineConfig =
  BuildEngineConfig(
    cacheRoot: root / ".repro-cache",
    runQuotaCliPath: app,
    maxParallelism: 4'u32,
    stdoutLimit: 256 * 1024,
    stderrLimit: 256 * 1024,
    inlineRunQuota: true)

when defined(linux):
  proc connectionsTo(socketPath: string): seq[cint] =
    ## This process's descriptors whose peer is the daemon's socket.
    for kind, path in walkDir("/proc/self/fd"):
      var fd: int
      try: fd = parseInt(path.extractFilename)
      except ValueError: continue
      var address: Sockaddr_un
      var size = SockLen(sizeof(address))
      if getpeername(SocketHandle(fd), cast[ptr SockAddr](addr address),
          addr size) != 0:
        continue
      if cint(address.sun_family) != cint(posix.AF_UNIX):
        continue
      if $cast[cstring](addr address.sun_path[0]) == socketPath:
        result.add(cint(fd))

  proc fillWithObservations(fd: cint): int =
    ## Sends whole one-way frames until the socket stops reporting itself
    ## writable (`POLLOUT`), which is what the engine's bounded write waits
    ## for. A frame the kernel takes only part of would break the stream; it
    ## never does for one this small, and the test refuses to go on if it did.
    let msgDontWait {.importc: "MSG_DONTWAIT", header: "<sys/socket.h>".}: cint
    for i in 0 ..< 1_000_000:
      var fds = TPollfd(fd: fd, events: POLLOUT)
      if poll(addr fds, Tnfds(1), 0) == 0:
        return
      let frame = encodeFrame(rqLeaseObservation, FrameFlagRequest,
        (1'u64 shl 40) + uint64(i), encodeLeaseObservation(
          LeaseObservationMessage(sessionId: SessionId(0'u64),
            leaseId: LeaseId(0'u64), cpuMilliPct: 0, rssBytes: 0,
            sampledAtUnixMillis: 0)))
      let sent = posix.send(SocketHandle(fd), unsafeAddr frame[0], frame.len,
        msgDontWait or MSG_NOSIGNAL)
      if sent == frame.len:
        inc result
        continue
      if sent < 0 and (errno == EAGAIN or errno == EWOULDBLOCK):
        return
      raise newException(IOError, "a filler frame was sent " & $sent &
        " of " & $frame.len & " bytes (errno " & $errno & ")")
    raise newException(IOError, "the engine's connection never filled")

suite "an inline grant wait and a daemon that stops draining":
  when defined(linux):
    test "a queued action survives an unwritable GrantNext and runs once the daemon answers":
      var daemon = startDaemon("repro-stalledgrant", 1000)
      defer: daemon.stop()
      check isRunQuotaDaemonReachable()
      let app = getAppFilename()
      let workRoot = daemon.root / "work"
      let markers = daemon.root / "markers"
      createDir(workRoot)
      createDir(markers)
      var config = engineConfig(daemon.root, app)
      var stalled = false
      var stallProblem = ""
      var filledConnections = 0
      var filledFrames = 0
      var resumer: Process = nil
      config.progressCallback = proc(event: BuildProgressEvent) =
        if stalled or event.kind != bpkActionStarted or
            event.actionId != "waiter":
          return
        stalled = true
        try:
          let daemonPid = daemon.process.processID
          if posix.kill(Pid(daemonPid), SIGSTOP) != 0:
            raise newException(OSError, "cannot stop the daemon")
          # `kill` returns once the signal is queued; a daemon running on
          # another CPU could still drain the fillers. It is this process's
          # child, so `waitpid` with `WUNTRACED` reports the stop (and only
          # the stop: `osproc` still reaps its exit later).
          var stopReported = false
          for _ in 0 ..< 10_000:
            var waitStatus: cint
            let waited = waitpid(Pid(daemonPid), waitStatus,
              WNOHANG or WUNTRACED)
            if waited < 0:
              raise newException(OSError, "cannot wait for the daemon to stop")
            if waited == Pid(daemonPid):
              if not WIFSTOPPED(waitStatus):
                raise newException(OSError, "the daemon exited instead of stopping")
              stopReported = true
              break
            sleep(1)
          if not stopReported:
            raise newException(OSError, "the daemon did not stop after SIGSTOP")
          for fd in connectionsTo(daemon.socket):
            filledFrames += fillWithObservations(fd)
            inc filledConnections
          resumer = startProcess(findExe("sh"), args = ["-c",
            "sleep 3; kill -CONT " & $daemonPid])
        except CatchableError as err:
          stallProblem = err.msg
      let g = graph([
        sizedAction(app, workRoot, markers, "linger", "hold", 1000),
        sizedAction(app, workRoot, markers, "quick", "waiter", 1000)])
      var buildFailure = ""
      var run: BuildRunResult
      try:
        run = runBuild(g, config)
      except CatchableError as err:
        buildFailure = err.msg
      if resumer != nil:
        discard resumer.waitForExit()
        resumer.close()
      # Positive controls: the stall happened while `waiter` was queued, and
      # the engine's connection was full when it next asked for a grant.
      check stalled
      check stallProblem == ""
      checkpoint "filled " & $filledConnections & " connection(s) with " &
        $filledFrames & " frames"
      check filledConnections >= 1
      var deferred = false
      for event in run.trace:
        if event.event == "runquota-grant-request-deferred":
          deferred = true
      check deferred
      checkpoint "build failure: " & buildFailure
      check buildFailure.len == 0
      var status = initTable[string, ActionStatus]()
      for res in run.results:
        checkpoint res.id & " " & $res.status & ": " & res.stderr
        status[res.id] = res.status
      # THE DEFECT: `waiter` failed with "RQSP frame write timed out".
      check status.getOrDefault("waiter", asFailed) == asSucceeded
      check fileExists(markers / "waiter.done")
      check status.getOrDefault("hold", asFailed) == asSucceeded

  test "an action RunQuota stops before it starts is reported as not started":
    var daemon = startDaemon("repro-notstarted", 1000)
    defer: daemon.stop()
    check isRunQuotaDaemonReachable()
    # Another client holds the daemon's only CPU slot for the whole build,
    # so the build's one action queues and stays queued until the queue
    # bound fails it.
    var holderClient = runquota_client.connectDefault()
    defer: holderClient.close()
    var holderSession = holderClient.registerSession("holder", "1")
    var holder = holderSession.requestLease(resourceRequest("outside-holder",
      milliCpu(1000), bytes(64'u64 * 1024'u64 * 1024'u64)))
    check holder.active
    let app = getAppFilename()
    let workRoot = daemon.root / "work"
    let markers = daemon.root / "markers"
    createDir(workRoot)
    createDir(markers)
    var config = engineConfig(daemon.root, app)
    config.runQuotaQueueTimeoutMs = 1_000
    var run: BuildRunResult
    var buildFailure = ""
    try:
      run = runBuild(graph([
        sizedAction(app, workRoot, markers, "quick", "waiter", 1000)]), config)
    except CatchableError as err:
      buildFailure = err.msg
    holder.release()
    holderSession.closeSession()
    checkpoint "build failure: " & buildFailure
    check run.results.len == 1
    if run.results.len == 1:
      let res = run.results[0]
      checkpoint res.id & " " & $res.status & " launched=" & $res.launched &
        " exitCode=" & $res.exitCode & " reason=" & res.reason & ": " &
        res.stderr
      check res.status == asFailed
      # Positive control: it was the queue bound that stopped it.
      check "waiting for a RunQuota grant" in res.stderr
      # The diagnostic names the daemon it was waiting on.
      check daemon.socket in res.stderr
      check res.runQuotaBackend == "runquota-inline"
      # THE DEFECT: launched=true, exit code 1, empty reason.
      check not res.launched
      check res.reason == RunQuotaNotStartedReason
      check RunQuotaNotStartedReason == "runquota: not started"
      # No process ran, so no process exit status is invented: 0 is the
      # field's default, as for every other failure before a launch.
      check res.exitCode == 0
      check not fileExists(markers / "waiter.done")
      let headline = failedActionHeadline(res)
      check headline == "repro build: action not started: waiter (runquota: not started)"
      check "exit code" notin headline
