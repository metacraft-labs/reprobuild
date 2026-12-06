## A granted RunQuota launch that is rolled back after its process started
## says that it started; a failed batch says which of its requests did.
##
## WHY. Starting a granted command is three steps: tell the daemon the lease
## is starting, launch the process, tell the daemon it is running. When the
## last step fails the child already exists; the launcher cancels and reaps
## it and raises ``ReproRunQuotaRolledBackLaunchError``. Every other failure
## to start a granted command happens before a process exists and raises a
## plain ``ReproRunQuotaError``. The build engine reports the first kind as a
## command that started (``launched=true``) and the second as an action that
## never started (``launched=false``, ``runquota: not started``), so the kind
## must survive every path that carries it: the queued-grant start the
## engine's scheduler calls, the single offer, and the batched offer, which
## records the indices of the requests whose command had been launched in
## ``launchedInputs`` and reports a rolled-back start among them.
##
## HOW THE REFUSAL IS MADE. The daemon refuses ``LeaseRunning`` for a lease
## that is no longer granted or starting. The client sends ``LeaseStarting``,
## launches the process and sends ``LeaseRunning`` back to back in one call,
## so nothing outside the call can act between the two messages by timing
## alone. Two routes, both through a real ``runquotad`` and the session's
## real connection:
##
## * the queued-grant start: the daemon is stopped (``SIGSTOP``) before the
##   call. A helper thread waits until the session's ``LeaseStarting`` frame
##   sits unread in the socket (``SIOCOUTQ``), writes a ``ReleaseLease`` for
##   the same lease behind it on the same connection, and resumes the daemon.
##   The daemon then acknowledges the start, releases the lease, and refuses
##   the ``LeaseRunning`` that follows with "unknown lease id": a genuine
##   refusal of the real lease. The rollback's own finish and release are
##   refused too (the lease is gone), which is the rolled-back branch whose
##   cleanup also failed;
## * the single and batched offers, where the lease id is not known before
##   the call: a ``LeaseRunning`` naming a lease that does not exist is sent
##   on the session's connection BEFORE the call, carrying the request id the
##   client will give its own ``LeaseRunning``. The daemon answers it with
##   its "unknown lease id" refusal at once; the client keeps that answer
##   until it asks for that request id, so its ``LeaseRunning`` -- sent after
##   the process was launched -- reads the daemon's refusal. The daemon still
##   processes the real ``LeaseRunning``, so the rollback's finish and
##   release succeed: the rolled-back branch whose cleanup succeeded. The
##   request id is read from the session's client
##   (``std/importutils.privateAccess``); nothing in the client or the daemon
##   is replaced, and the refusal frame is the daemon's own.
##
## WHAT PROVES THE CHILD STARTED AND WAS REAPED. A ``SIGCHLD`` handler
## (``SA_SIGINFO``) installed around the call records each child that ended,
## with its pid and how it ended. A rolled-back child is cancelled with
## ``SIGTERM`` long before it would finish on its own, so it is recorded as
## killed by ``SIGTERM``; afterwards its pid no longer exists (``kill(pid,
## 0)`` fails with ``ESRCH``), so it was reaped, not left a zombie. The
## daemon's lease inventory, read over a connection of the test's own, shows
## nothing left behind.
##
## NO MOCKS: every decision and refusal is the daemon's, and every child is a
## real process (this binary re-executed in a fixture mode). Linux only: the
## session's connection is found through /proc/self/fd and its unread bytes
## through ``SIOCOUTQ``.

import std/[importutils, json, os, osproc, strutils, tempfiles, times, unittest]
import std/posix

import runquota_client
import runquota_core
import runquota_ipc except connectDefault
import runquota_protocol
import repro_runquota

import repro_test_support

proc fixtureMain(args: seq[string]) =
  # "linger" <marker-dir> <tag>: record the pid, then outlive any rollback.
  if args.len < 4:
    quit 64
  let dir = args[2]
  let tag = args[3]
  createDir(dir)
  writeFile(dir / (tag & ".started"), $getCurrentProcessId())
  sleep(5000)
  writeFile(dir / (tag & ".survived"), $epochTime())

when isMainModule:
  let params = commandLineParams()
  if params.len > 0 and params[0] == "fixture-action":
    fixtureMain(params)
    quit 0

# ---------------------------------------------------------------------------
# Daemon and inspection
# ---------------------------------------------------------------------------

type DaemonFixture = object
  root: string
  socket: string
  process: Process

proc startDaemon(prefix: string; cpuMilli: int): DaemonFixture =
  ## A private ``runquotad`` whose CPU budget is ``cpuMilli``, so its
  ## decisions are known in advance.
  result.root = createTempDir(prefix, "")
  result.socket = runquotaSocketEndpoint(prefix & "-" &
    $getCurrentProcessId() & "-" & result.root.extractFilename)
  writeFile(result.root / "runquotad.toml",
    "schema = \"runquota.host-config.v1\"\n")
  putEnv("RUNQUOTA_SOCKET", result.socket)
  result.process = startProcess(requireRunQuotaDaemonBin(getCurrentDir()),
    args = ["--socket", result.socket,
      "--host-config", result.root / "runquotad.toml",
      "--cpu-milli", $cpuMilli, "--memory-bytes", $(8'u64 shl 30),
      "--host-identity-file", result.root / "host-id", "--no-write-stats",
      "--ambient-sample-interval-millis", "0",
      "--memory-pressure-source", "unavailable"],
    options = {poUsePath, poParentStreams})
  for _ in 0 ..< 400:
    if isRunQuotaDaemonReachable():
      return
    sleep(25)
  raise newException(OSError, "runquotad did not become reachable")

proc stop(fixture: var DaemonFixture) =
  ## Never raises: it runs from ``defer``. A stopped daemon cannot act on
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

proc daemonLeases(): seq[JsonNode] =
  ## Every lease the daemon holds, in any state, read over a connection of
  ## the test's own. Raises rather than returning empty, so an emptiness
  ## check cannot pass because the inventory could not be read.
  var client = runquota_client.connectDefault()
  try:
    let doc = parseJson(client.inspectionJson("leases"))
    for lease in doc["leases"]:
      result.add(lease)
  finally:
    client.close()

proc describe(leases: seq[JsonNode]): string =
  for lease in leases:
    result.add("\n  lease " & $lease{"id"}.getBiggestInt() & " " &
      lease{"label"}.getStr() & " state=" & lease{"state"}.getStr())

proc closeOutcome(session: ReproRunQuotaSession): string =
  ## "" when the daemon accepted the close, its refusal otherwise.
  try:
    session.close()
  except CatchableError as err:
    result = err.msg
    if result.len == 0: result = "close raised " & $err.name

# ---------------------------------------------------------------------------
# Requests and commands
# ---------------------------------------------------------------------------

proc request(label: string; cpuMilli: uint32): ReproResourceRequest =
  ReproResourceRequest(label: label, commandStatsId: label,
    cpuMilli: cpuMilli, memoryBytes: 64'u64 shl 20)

proc lingerCommand(dir, tag: string): ReproCommandSpec =
  ReproCommandSpec(argv: @[getAppFilename(), "fixture-action", "linger", dir,
    tag], cwd: dir, stdoutLimit: 64 * 1024, stderrLimit: 64 * 1024)

proc emptyArgvCommand(dir: string): ReproCommandSpec =
  ## A command the parent cannot launch: the process backend refuses it with
  ## ``empty argv`` after the lease was marked starting, before any process.
  ReproCommandSpec(argv: @[], cwd: dir)

# ---------------------------------------------------------------------------
# Which children ended during a call
# ---------------------------------------------------------------------------

var cldExited {.importc: "CLD_EXITED", header: "<signal.h>".}: cint
var cldKilled {.importc: "CLD_KILLED", header: "<signal.h>".}: cint
var cldDumped {.importc: "CLD_DUMPED", header: "<signal.h>".}: cint

type EndedChild = object
  pid: int
  code: cint
  status: cint

var endedChildren: array[32, EndedChild]
var endedCount: int
  ## Written only by ``onChildEnded``, which runs on this thread between
  ## instructions of the call being observed; read once the call returned.

proc onChildEnded(sig: cint; info: ptr SigInfo; ctx: pointer) {.noconv.} =
  if info.si_code != cldExited and info.si_code != cldKilled and
      info.si_code != cldDumped:
    return
  if endedCount < endedChildren.len:
    endedChildren[endedCount] = EndedChild(pid: int(info.si_pid),
      code: info.si_code, status: info.si_status)
    inc endedCount

template recordingEndedChildren(body: untyped) =
  ## Runs ``body`` with every child that ends during it recorded.
  ## ``SA_RESTART`` keeps the handler from interrupting the client's own
  ## system calls where the kernel can restart them; the client's reads and
  ## waits handle ``EINTR`` where it cannot.
  endedCount = 0
  var recorder: Sigaction
  recorder.sa_sigaction = onChildEnded
  recorder.sa_flags = SA_SIGINFO or SA_RESTART or SA_NOCLDSTOP
  discard sigemptyset(recorder.sa_mask)
  var previous: Sigaction
  if sigaction(SIGCHLD, recorder, previous) != 0:
    raise newException(OSError, "cannot install the SIGCHLD recorder")
  try:
    body
  finally:
    discard sigaction(SIGCHLD, previous, nil)

proc endedOtherThan(exclude: int): seq[EndedChild] =
  for i in 0 ..< min(endedCount, endedChildren.len):
    if endedChildren[i].pid != exclude:
      result.add(endedChildren[i])

proc cancelledAndReaped(child: EndedChild): bool =
  ## Killed by the rollback's SIGTERM (a fixture child left alone sleeps five
  ## seconds and exits 0), and gone: its pid names no process, not even a
  ## zombie, so it was reaped.
  checkpoint("child " & $child.pid & " ended with code " & $child.code &
    " status " & $child.status)
  if child.code != cldKilled or child.status != SIGTERM:
    return false
  posix.kill(Pid(child.pid), 0) != 0 and errno == ESRCH

# ---------------------------------------------------------------------------
# The session's connection
# ---------------------------------------------------------------------------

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

privateAccess(ReproRunQuotaSession)
privateAccess(ReproRunQuotaGrant)

proc sessionId(session: ReproRunQuotaSession): SessionId =
  session.session.id

proc refuseRequestAhead(session: ReproRunQuotaSession; ahead: uint64) =
  ## Sends a ``LeaseRunning`` naming a lease that does not exist, carrying
  ## the request id the client will give its ``ahead``-th next request. The
  ## daemon answers it with its "unknown lease id" refusal, which the client
  ## keeps until that request reads its answer.
  let requestId = session.client.nextRequestId + ahead
  session.client.connection.sendFrame(encodeFrame(rqLeaseRunning,
    FrameFlagRequest, requestId, encodeLeaseRunning(LeaseRunningMessage(
      sessionId: session.sessionId, leaseId: LeaseId(1'u64 shl 40)))))

# The helper thread of the queued-grant case: once the session's
# ``LeaseStarting`` is waiting unread in the socket, put a ``ReleaseLease``
# for the same lease behind it, then resume the daemon.
type ReleaseBehindStart = object
  fd: cint
  frame: string
  daemonPid: Pid
  outcome: int
    ## 0 written behind the start; 1 the start never appeared; 2 the write
    ## failed.

var siocOutq {.importc: "SIOCOUTQ", header: "<linux/sockios.h>".}: cint

proc releaseBehindStart(job: ptr ReleaseBehindStart) {.thread.} =
  let deadline = epochTime() + 30.0
  var unread: cint = 0
  job.outcome = 1
  while epochTime() < deadline:
    if ioctl(FileHandle(job.fd), uint(siocOutq), addr unread) == 0 and
        unread > 0:
      # The client writes a frame in one call and the daemon is stopped, so
      # what is unread is the whole ``LeaseStarting`` frame.
      let sent = posix.send(SocketHandle(job.fd), unsafeAddr job.frame[0],
        job.frame.len, MSG_NOSIGNAL)
      job.outcome = if sent == job.frame.len: 0 else: 2
      break
    sleep(1)
  discard posix.kill(job.daemonPid, SIGCONT)

proc stopAndWait(daemon: DaemonFixture) =
  ## Stops the daemon and waits until the kernel reports it stopped: ``kill``
  ## returns once the signal is queued. ``osproc`` still reaps its exit later.
  let pid = Pid(daemon.process.processID)
  if posix.kill(pid, SIGSTOP) != 0:
    raise newException(OSError, "cannot stop the daemon")
  for _ in 0 ..< 10_000:
    var waitStatus: cint
    let waited = waitpid(pid, waitStatus, WNOHANG or WUNTRACED)
    if waited < 0:
      raise newException(OSError, "cannot wait for the daemon to stop")
    if waited == pid:
      if not WIFSTOPPED(waitStatus):
        raise newException(OSError, "the daemon exited instead of stopping")
      return
    sleep(1)
  raise newException(OSError, "the daemon did not stop after SIGSTOP")

# ---------------------------------------------------------------------------
# Cases
# ---------------------------------------------------------------------------

suite "a rolled-back granted launch reports that its command started":
  when defined(linux):
    test "a queued grant whose lease the daemon released before LeaseRunning":
      var daemon = startDaemon("repro-rolledback-q", 1000)
      defer: daemon.stop()
      let markers = daemon.root / "markers"
      createDir(markers)
      # Another client holds the daemon's only CPU, so the offer queues.
      var holderClient = runquota_client.connectDefault()
      var holderSession = holderClient.registerSession("holder", "1")
      var holder = holderSession.requestLease(resourceRequest(
        "outside-holder", milliCpu(1000), bytes(64'u64 shl 20)))
      check holder.active
      let session = openRunQuotaSession("rolled back queued")
      var offer = session.offerWithRunQuota(request("queued", 1000),
        lingerCommand(markers, "queued"))
      check offer.kind == rqokQueued
      holder.release()
      holderSession.closeSession()
      holderClient.close()
      var grant: ReproRunQuotaGrant
      var granted = false
      for _ in 0 ..< 100:
        for candidate in session.pollRunQuotaGrants():
          if candidate.candidateId == offer.queued.candidateId:
            grant = candidate
            granted = true
        if granted: break
      check granted
      check grant.active and not grant.queued
      # The only connection left to the daemon is the session's own.
      let connections = connectionsTo(daemon.socket)
      check connections.len == 1
      var job = ReleaseBehindStart(daemonPid: Pid(daemon.process.processID),
        frame: encodeFrame(rqReleaseLease, FrameFlagRequest, 1'u64 shl 40,
          encodeReleaseLease(ReleaseLeaseMessage(sessionId: session.sessionId,
            leaseId: grant.lease.id))))
      if connections.len == 1:
        job.fd = connections[0]
      daemon.stopAndWait()
      var helper: Thread[ptr ReleaseBehindStart]
      createThread(helper, releaseBehindStart, addr job)
      var raisedKind = ""
      var raisedMessage = ""
      var rolledBack = false
      recordingEndedChildren:
        try:
          var started = session.startGrantedWithRunQuota(offer.queued, grant)
          discard started.finishCompleted()
        except CatchableError as err:
          raisedKind = $err.name
          raisedMessage = err.msg
          rolledBack = err of ReproRunQuotaRolledBackLaunchError
      joinThread(helper)
      checkpoint("raised " & raisedKind & ": " & raisedMessage)
      # Positive controls: the release went in behind the start, and the
      # daemon refused the real lease's LeaseRunning because of it.
      check job.outcome == 0
      check "unknown lease id" in raisedMessage
      # THE BEHAVIOUR: the command started, so the kind says so -- also on
      # the branch whose cleanup failed (the lease was already gone).
      check rolledBack
      check "cleanup after the failed launch also failed" in raisedMessage
      let ended = endedOtherThan(daemon.process.processID)
      check ended.len == 1
      for child in ended:
        check child.cancelledAndReaped()
      check not fileExists(markers / "queued.survived")
      let leftover = daemonLeases()
      checkpoint("leases after the rollback:" & describe(leftover))
      check leftover.len == 0
      check session.closeOutcome().len == 0

    test "a granted offer whose LeaseRunning is refused":
      var daemon = startDaemon("repro-rolledback-o", 1000)
      defer: daemon.stop()
      let markers = daemon.root / "markers"
      createDir(markers)
      let session = openRunQuotaSession("rolled back offer")
      # OfferCandidates, LeaseStarting, LeaseRunning: the third request.
      session.refuseRequestAhead(3)
      var raisedKind = ""
      var raisedMessage = ""
      var rolledBack = false
      recordingEndedChildren:
        try:
          var offer = session.offerWithRunQuota(request("offered", 1000),
            lingerCommand(markers, "offered"))
          if offer.kind == rqokStarted:
            discard offer.running.finishCompleted()
        except CatchableError as err:
          raisedKind = $err.name
          raisedMessage = err.msg
          rolledBack = err of ReproRunQuotaRolledBackLaunchError
      checkpoint("raised " & raisedKind & ": " & raisedMessage)
      check "unknown lease id" in raisedMessage
      check rolledBack
      # The real lease was finished and released by the rollback itself.
      check "cleanup after the failed launch also failed" notin raisedMessage
      let ended = endedOtherThan(daemon.process.processID)
      check ended.len == 1
      for child in ended:
        check child.cancelledAndReaped()
      check not fileExists(markers / "offered.survived")
      let leftover = daemonLeases()
      checkpoint("leases after the rollback:" & describe(leftover))
      check leftover.len == 0
      check session.closeOutcome().len == 0

suite "a failed batched launch says which of its requests started":
  when defined(linux):
    test "a start rolled back after its launch is among the launched":
      var daemon = startDaemon("repro-rolledback-b", 3000)
      defer: daemon.stop()
      let markers = daemon.root / "markers"
      createDir(markers)
      let session = openRunQuotaSession("rolled back batch")
      # All three fit (3 x 1000m of 3000m), so all are granted. Requests:
      # OfferCandidates, then LeaseStarting and LeaseRunning for "first",
      # then for "second": the fifth is the second's LeaseRunning.
      session.refuseRequestAhead(5)
      var raised = false
      var raisedMessage = ""
      var launched: seq[int]
      recordingEndedChildren:
        try:
          discard session.offerWithRunQuotaBatch(
            [request("first", 1000), request("second", 1000),
             request("later", 1000)],
            [lingerCommand(markers, "first"), lingerCommand(markers, "second"),
             lingerCommand(markers, "later")])
        except ReproRunQuotaError as err:
          raised = true
          raisedMessage = err.msg
          launched = err.launchedInputs
      checkpoint("raised: " & raisedMessage)
      checkpoint("launchedInputs: " & $launched)
      check raised
      check "unknown lease id" in raisedMessage
      # "first" was running and "second" was launched before its refusal;
      # "later" was granted and never reached.
      check launched == @[0, 1]
      let ended = endedOtherThan(daemon.process.processID)
      check ended.len == 2
      for child in ended:
        check child.cancelledAndReaped()
      check not fileExists(markers / "later.started")
      let leftover = daemonLeases()
      checkpoint("leases after the rollback:" & describe(leftover))
      check leftover.len == 0
      check session.closeOutcome().len == 0

    test "a request that failed before its process existed is not among the launched":
      var daemon = startDaemon("repro-rolledback-n", 3000)
      defer: daemon.stop()
      let markers = daemon.root / "markers"
      createDir(markers)
      let session = openRunQuotaSession("unlaunched batch")
      var raised = false
      var rolledBack = false
      var raisedMessage = ""
      var launched: seq[int]
      recordingEndedChildren:
        try:
          discard session.offerWithRunQuotaBatch(
            [request("first", 1000), request("broken", 1000),
             request("later", 1000)],
            [lingerCommand(markers, "first"), emptyArgvCommand(markers),
             lingerCommand(markers, "later")])
        except ReproRunQuotaError as err:
          raised = true
          rolledBack = err of ReproRunQuotaRolledBackLaunchError
          raisedMessage = err.msg
          launched = err.launchedInputs
      checkpoint("raised: " & raisedMessage)
      checkpoint("launchedInputs: " & $launched)
      check raised
      check not rolledBack
      check "empty argv" in raisedMessage
      check launched == @[0]
      let ended = endedOtherThan(daemon.process.processID)
      check ended.len == 1
      for child in ended:
        check child.cancelledAndReaped()
      check not fileExists(markers / "later.started")
      check daemonLeases().len == 0
      check session.closeOutcome().len == 0
