## A detached daemon-hosted watch is answered only once the daemon's worker
## has admitted the request, and a declined session keeps its decline.
##
## THE DEFECT. Some declines of a daemon-hosted watch are taken by the forked
## worker, after the daemon accepted the request: the caller's cgroup refused
## the worker, or the RunQuota endpoint the request names refused the
## daemon's own credentials (the worker runs with the daemon's groups, so the
## caller is to run the work in its own process instead). A detached client
## used to be answered on the daemon's `accepted` event, before the worker
## existed, so it printed `detached session=<id>` and exited 0 for a watch
## that was already declined. A declined detached watch must exit 64 with the
## decline's message instead: it cannot fall back, because a direct watch
## cannot detach.
##
## The decline then reached the session record only to be overwritten: the
## executor emitted the terminal `unsupported` event, and the worker, once
## the executor returned 64, recorded `failed` / "daemon-hosted watch
## failed". The record is how a detached session is inspected afterwards, so
## it must keep the decline's state and message.
##
## THE CONTRACT these cases pin. The daemon writes `accepted` (event 1) when
## it creates the session; a detached client does not return on it. The
## worker then writes either a second, non-terminal `accepted` event whose
## payload says `"admitted":true` (the executor calls `admitted` once its own
## declines have passed), or the terminal event that ended the session first.
##
## WITHOUT THE FIX the executor had no `admitted` callback, so this file does
## not compile against that code; the integration tests
## `t_local_daemons_control_plane_m5` (a declined detached watch) and
## `t_refused_runquota_endpoint_names_the_group_and_remedy` (a declined
## build's session record) are the reproductions, and fail there. Before the
## fix a detached client returned `supported`, exit 0, on the daemon's single
## `accepted` event, and a declined session's record read `failed`.
##
## MOCK POLICY: the daemon is real -- this binary re-executes itself as
## `repro daemon serve --foreground` through repro's generated parser
## (`userDaemonConfigOfArgs`), and requests travel over the real socket
## through the client proc `repro watch` uses. The WATCH EXECUTOR is a fixture:
## the real one (registered by the CLI) runs `repro watch` cycles, and its
## RunQuota decline needs a host endpoint that refuses the daemon. The
## integration test `t_local_daemons_control_plane_m5` drives that real path
## end to end with a refusing socket; this file pins the daemon-side contract
## the executor relies on, quickly and on every host. The fixture executor
## behaves as the real one does at the seam: it declines with a terminal
## `unsupported` event and exit 64, or it admits the request and runs until it
## is stopped.

import std/[os, osproc, strutils, tempfiles, unittest]

import repro_daemon_core
from repro_cli_support/daemon_cli import userDaemonConfigOfArgs
import repro_test_support/reasoned_skip

const
  FixtureFlag = "--daemon-fixture"
  NoExecutorFlag = "--no-executor"
  FixtureDecline = "fixture decline: the RunQuota endpoint refused this daemon"

proc fixtureWatchExecutor(request: UserDaemonWatchRequest;
                          emit: UserDaemonWatchEmit;
                          cancelCheck: UserDaemonWatchCancelCheck;
                          admitted: UserDaemonWatchAdmitted): int =
  ## What the request's first argument asks for: `decline` emits the
  ## terminal decline the real executor emits for a refusing RunQuota
  ## endpoint; `admit` admits the request and runs until it is stopped.
  let action = if request.rawArgs.len > 0: request.rawArgs[0] else: ""
  case action
  of "decline":
    emit(bekUnsupported, FixtureDecline, true, 64, "warning",
      "{\"fallbackAllowed\":true,\"reason\":\"runquota-endpoint\"}", @[], "")
    64
  of "admit":
    admitted()
    while not cancelCheck():
      sleep(20)
    0
  else:
    emit(bekFinished, "fixture: unknown action " & action, true, 2, "error",
      "{}", @[], "")
    2

if paramCount() >= 1 and paramStr(1) == FixtureFlag:
  var args = commandLineParams()[1 .. ^1]
  if args.len > 0 and args[0] == NoExecutorFlag:
    args = args[1 .. ^1]
  else:
    setUserDaemonWatchExecutor(fixtureWatchExecutor)
  quit(runUserDaemonForeground(userDaemonConfigOfArgs(
    @["daemon", "serve", "--foreground"] & args)))

when defined(posix):
  type Daemon = object
    process: Process
    endpoint: string

  proc startDaemon(endpoint, stateDir: string; executor = true): Daemon =
    result.endpoint = endpoint
    var args = @[FixtureFlag]
    if not executor:
      args.add(NoExecutorFlag)
    args.add(@["--endpoint", endpoint, "--state-dir", stateDir])
    result.process = startProcess(getAppFilename(), args = args,
      options = {poParentStreams})
    discard waitForUserDaemonStatus(endpoint, 30_000)

  proc stopDaemon(daemon: var Daemon) =
    if daemon.process != nil:
      try:
        requestUserDaemonShutdown(daemon.endpoint)
      except CatchableError:
        discard
      if daemon.process.running:
        daemon.process.kill()
      discard daemon.process.waitForExit()
      daemon.process.close()
      daemon.process = nil

  var runCounter = 0

  proc detachedWatch(workDir, action: string): UserDaemonWatchRequest =
    ## A detached watch start for `action`, stating the fixture daemon's own
    ## engine (this binary) so it is served, not declined as foreign.
    inc runCounter
    UserDaemonWatchRequest(runId: "detached-watch-" & $getCurrentProcessId() &
      "-" & $runCounter,
      workingDir: workDir, projectRoot: workDir,
      publicCliPath: getAppFilename(),
      engineDigest: imageDigestHex(getAppFilename()),
      rawArgs: @[action],
      attached: false, detached: true, cancelOnDisconnect: false)

  proc sessionOf(endpoint, sessionId: string): UserDaemonSession =
    for session in requestUserDaemonSessions(endpoint):
      if session.sessionId == sessionId:
        return session

  proc describe(events: seq[UserDaemonBuildEvent]): string =
    for e in events:
      result.add($e.eventId & ":" & $e.kind & (if e.terminal: "!" else: "") &
        " " & e.message & " " & e.payloadJson & "\n")

  putEnv("REPRO_DAEMON_LEASE_REAP_INTERVAL_MS", "0")

  suite "a detached watch is answered after the worker admits it":
    var scratch, endpoint: string
    var daemon: Daemon
    setup:
      scratch = createTempDir("repro-detach-", "")
      endpoint = scratch / "d.sock"
    teardown:
      daemon.stopDaemon()
      removeDir(scratch)

    test "a watch the executor declines answers the detached client with the decline":
      daemon = startDaemon(endpoint, scratch / "state")
      let res = requestUserDaemonWatchStart(detachedWatch(scratch, "decline"),
        endpoint)
      checkpoint(describe(res.events))
      check not res.supported
      check res.exitCode == 64
      check res.message == FixtureDecline
      require res.events.len == 2
      check res.events[0].kind == bekAccepted
      check res.events[1].kind == bekUnsupported
      check res.events[1].terminal
      # The record keeps the decline, not the worker's generic failure.
      let session = sessionOf(endpoint, res.sessionId)
      checkpoint($session)
      check session.state == "unsupported"
      check session.exitCode == 64
      check session.message == FixtureDecline

    test "a watch the worker declines itself answers the detached client with the decline":
      # No executor registered: the worker's own decline, taken before any
      # executor runs, as the caller-cgroup decline is.
      daemon = startDaemon(endpoint, scratch / "state", executor = false)
      let res = requestUserDaemonWatchStart(detachedWatch(scratch, "admit"),
        endpoint)
      checkpoint(describe(res.events))
      check not res.supported
      check res.exitCode == 64
      check "executor is not registered" in res.message
      let session = sessionOf(endpoint, res.sessionId)
      checkpoint($session)
      check session.state == "unsupported"
      check session.exitCode == 64
      check "executor is not registered" in session.message

    test "an admitted watch answers the detached client at once and keeps running":
      # The positive control: the detached client still returns while the
      # watch runs, on the worker's admission.
      daemon = startDaemon(endpoint, scratch / "state")
      let res = requestUserDaemonWatchStart(detachedWatch(scratch, "admit"),
        endpoint)
      checkpoint(describe(res.events))
      check res.supported
      check res.exitCode == 0
      require res.events.len == 2
      check res.events[0].kind == bekAccepted
      check res.events[1].kind == bekAccepted
      check not res.events[1].terminal
      check "\"admitted\":true" in res.events[1].payloadJson
      let running = sessionOf(endpoint, res.sessionId)
      checkpoint($running)
      check running.state in ["running", "watching"]
      discard requestUserDaemonWatchStop(res.sessionId, endpoint)
      var stopped = sessionOf(endpoint, res.sessionId)
      for _ in 0 ..< 500:
        if stopped.state == "stopped":
          break
        sleep(20)
        stopped = sessionOf(endpoint, res.sessionId)
      checkpoint($stopped)
      check stopped.state == "stopped"
else:
  suite "a detached watch is answered after the worker admits it":
    test "the fixture daemon is a POSIX process on a Unix socket":
      skip("the fixture daemon re-executes itself over a Unix socket")
