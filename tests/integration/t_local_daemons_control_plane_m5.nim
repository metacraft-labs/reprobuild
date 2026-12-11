## Local daemons/control-plane M5: the per-user daemon hosts `repro watch`
## sessions (detached, re-attached, several at once), and the direct paths
## stay available.
##
## RUNQUOTA ISOLATION. A daemon-hosted watch cycle is a build, so before it
## runs the daemon worker probes the RunQuota endpoint the request names and
## DECLINES the request (exit 64, `runquota-endpoint`) when the endpoint
## refuses the daemon's own credentials
## (`daemonRunQuotaEndpointDecline`: the worker runs with the daemon's
## groups, so the client is to run it in its own process instead).
## That is correct behaviour, and it made these hosting tests depend on the
## host's group state: on a host whose `systemd --user` manager started
## before its user was granted the `runquota` group, the test and the daemon
## it starts carry the manager's groups, the host endpoint refused them,
## every watch was declined, and the tests waited ten minutes for a file the
## declined watch never wrote (issue
## 2026-12-06-daemon-hosted-watch-tests-fail-where-the-user-manager-predates-the-runquota-group-grant).
##
## So every request these tests send carries `hostedRunQuotaEnv`: the
## documented full bypass `REPROBUILD_NO_RUNQUOTA=1`, and an endpoint that
## REFUSES (`refusingRunQuotaSocket`, a real listening socket at mode 0000
## under the host endpoint policy naming this test's uid and gid, the
## arrangement of `t_refused_runquota_endpoint_names_the_group_and_remedy`).
## The refusing endpoint recreates the issue's condition on every host, so a
## request that stops bypassing RunQuota fails here as it failed there,
## instead of only on hosts with a stale user manager. The case "a declined
## daemon-hosted watch fails at once with the decline's reason" is the
## negative control: the same endpoint without the bypass is declined.
##
## FAIL FAST. A wait for a watch's output also watches its session: a session
## that ended (`unsupported`, `failed`, ...) can never write the file, so the
## wait fails at once, instead of running out its timeout, with the session's
## line and its events replayed by `repro watch --attach`. The events carry
## the reason: a decline's message is the session's terminal event.
##
## NO MOCKS: the real CLI, a real daemon and a real refusing socket.

from repro_core/process_streams import drainStream
from std/posix import getegid, geteuid
import std/[exitprocs, net, os, osproc, sequtils, streams, strutils,
  tempfiles, times, unittest]

import repro_test_support

proc repoRoot(): string =
  getCurrentDir()

proc publicReproBin(): string =
  repoRoot() / "build" / "bin" / addFileExt("repro", ExeExt)

proc daemonEndpoint(tempRoot: string): string =
  daemonSocketEndpoint(tempRoot.extractFilename)

proc daemonStateDir(tempRoot: string): string =
  tempRoot / "state"

proc daemonLogPath(tempRoot: string): string =
  daemonStateDir(tempRoot) / "logs" / "repro-daemon.log"

proc daemonArgs(tempRoot: string): seq[string] =
  @[
    "--endpoint", daemonEndpoint(tempRoot),
    "--state-dir", daemonStateDir(tempRoot),
    "--log", daemonLogPath(tempRoot)
  ]

var refusingSocketPath = ""

proc refusingRunQuotaSocket(): string =
  ## A RunQuota endpoint whose `connect(2)` fails with a real `EACCES` while
  ## its listener is alive: a listening Unix socket at mode 0000 in a 0750
  ## directory of this uid and gid. Created once per process; its directory
  ## is removed at exit.
  if refusingSocketPath.len > 0:
    return refusingSocketPath
  # A short base: a Unix socket path must fit `sun_path` (108 bytes).
  let dir = createTempDir("m5rq-", "", "/tmp")
  addExitProc(proc() =
    try: removeDir(dir) except OSError: discard)
  setFilePermissions(dir, {fpUserRead, fpUserWrite, fpUserExec,
    fpGroupRead, fpGroupExec})
  let path = dir / "d.sock"
  # Never closed: the listener must stay alive for the process's lifetime,
  # so the refusal is by mode, not by an absent listener.
  let listener = newSocket(AF_UNIX, SOCK_STREAM, IPPROTO_IP)
  listener.bindUnix(path)
  listener.listen()
  setFilePermissions(path, {})
  refusingSocketPath = path
  path

proc refusingRunQuotaEnv(): seq[(string, string)] =
  ## The host endpoint policy pointed at `refusingRunQuotaSocket`: a process
  ## that connects is refused by credentials, as one without the `runquota`
  ## group is by `/run/runquota/runquotad.sock`.
  @[
    ("RUNQUOTA_SOCKET", refusingRunQuotaSocket()),
    ("RUNQUOTA_ENDPOINT_OWNER_UID", $geteuid()),
    ("RUNQUOTA_ENDPOINT_GROUP", $getegid())
  ]

proc hostedRunQuotaEnv(): seq[(string, string)] =
  ## What every hosting request carries: the refusing endpoint and the
  ## bypass, so whether the daemon may lease is never what a hosting test
  ## measures (see the module comment).
  refusingRunQuotaEnv() & @[("REPROBUILD_NO_RUNQUOTA", "1")]

# The request's environment is this process's, overlaid by each command's:
# leave no inherited RunQuota setting to decide for a case (the build
# engine, for one, exports `REPROBUILD_NO_RUNQUOTA=1` to test edges, which
# would make the negative control vacuous).
for key in ["RUNQUOTA_STRICT", "REPROBUILD_NO_RUNQUOTA", "RUNQUOTA_SOCKET",
            "RUNQUOTA_ENDPOINT_SCOPE", "RUNQUOTA_CLASS"]:
  delEnv(key)

proc daemonEnv(tempRoot: string;
               runQuota: seq[(string, string)] = hostedRunQuotaEnv()):
    seq[(string, string)] =
  @[
    ("REPRO_DAEMON_ENDPOINT", daemonEndpoint(tempRoot)),
    ("REPRO_DAEMON_STATE_DIR", daemonStateDir(tempRoot)),
    ("REPROBUILD_STORE_ROOT", tempRoot / "store")
  ] & runQuota

proc envArgs(env: openArray[(string, string)]): seq[string] =
  ## `env(1)` assignments for `env`.
  env.mapIt(it[0] & "=" & it[1])

proc stopDaemon(tempRoot: string) =
  discard runShell(shellCommand(@[publicReproBin(), "daemon", "stop"] &
    daemonArgs(tempRoot)), repoRoot())
  let endpoint = daemonEndpoint(tempRoot)
  let deadline = epochTime() + 5.0
  # Executable-Consolidation M2 (commit b62edf0): the foreground
  # daemon process command is ``<repro> daemon serve --foreground
  # --endpoint <ep> …`` -- the standalone ``repro-daemon`` binary was
  # retired. Match on the ``daemon serve --foreground --endpoint <ep>``
  # substring so the wait loop still identifies the right process.
  while epochTime() < deadline:
    let res = runShell(shellCommand(@["sh", "-c",
      "ps -axo command | grep " &
      quoteShell("daemon serve --foreground --endpoint " & endpoint) &
      " | grep -v grep"]), repoRoot())
    if res.code != 0:
      break
    sleep(100)
  try: removeFile(daemonEndpoint(tempRoot)) except OSError: discard

proc waitForDaemonRunning(tempRoot: string; timeoutSeconds = 120.0) =
  let deadline = epochTime() + timeoutSeconds
  var lastOutput = ""
  var lastExitCode = -1
  while epochTime() < deadline:
    let res = runShell(shellCommand(@[publicReproBin(), "daemon", "status"] &
      daemonArgs(tempRoot)), repoRoot())
    lastExitCode = res.code
    lastOutput = res.output
    if res.code == 0 and res.output.contains("repro daemon: running"):
      return
    sleep(25)
  checkpoint("daemon status did not become running")
  checkpoint("last daemon status exit code: " & $lastExitCode)
  checkpoint(lastOutput)
  if fileExists(daemonLogPath(tempRoot)):
    checkpoint(readFile(daemonLogPath(tempRoot)))
  raise newException(IOError, "timed out waiting for foreground daemon")

proc startForegroundDaemon(tempRoot: string): owned(Process) =
  createDir(daemonStateDir(tempRoot))
  try: removeFile(daemonEndpoint(tempRoot)) except OSError: discard
  # Executable-Consolidation M2 (commit b62edf0): the daemon process
  # is now ``repro daemon serve …`` -- the standalone ``repro-daemon``
  # binary was retired. Spawn via the public ``repro`` image; the
  # daemon role is selected by the ``daemon serve`` subcommand.
  result = startProcess(publicReproBin(),
    args = @["daemon", "serve", "--foreground"] & daemonArgs(tempRoot),
    workingDir = repoRoot(),
    options = {poUsePath, poStdErrToStdOut})
  try:
    waitForDaemonRunning(tempRoot)
  except CatchableError:
    if result.running():
      result.terminate()
      discard result.waitForExit()
    let output =
      # readall-ok: diagnostic from a daemon that left or was stopped; a descendant may hold the pipe
      if result.outputStream != nil: result.outputStream.readAll()
      else: ""
    checkpoint("foreground daemon output before running:\n" & output)
    result.close()
    raise

proc closeForegroundDaemon(daemon: var owned(Process); tempRoot: string) =
  stopDaemon(tempRoot)
  if not daemon.isNil:
    if daemon.running():
      daemon.terminate()
      discard daemon.waitForExit()
    daemon.close()

proc waitForTimestampBoundary() =
  sleep(1100)

proc nimString(value: string): string =
  value.escape()

proc writeWatchProject(projectRoot, projectName, initial: string) =
  createDir(projectRoot / "src")
  writeFile(projectRoot / "src" / "input.txt", initial)
  writeFile(projectRoot / "reprobuild.nim",
    "import repro_project_dsl\n\n" &
    "package " & projectName & ":\n" &
    "  build:\n" &
    "    let copied = fs.copyFile(\n" &
    "      actionId = " & nimString(projectName & "-copy-source") & ",\n" &
    "      source = " & nimString("src/input.txt") & ",\n" &
    "      output = " & nimString("dist/copied.txt") & ")\n" &
    "    defaultBuildAction(copied)\n")

proc valueAfter(output, prefix: string): string =
  for line in output.splitLines:
    if line.startsWith(prefix):
      return line[prefix.len .. ^1].strip()

proc sessionIdFromDetached(output: string): string =
  let value = valueAfter(output, "repro watch: detached session=")
  check value.len > 0
  value

proc daemonDiagnostics(tempRoot: string): string =
  result = "daemon diagnostics for " & tempRoot & "\n"
  let sessions = runShell(shellCommand(@[publicReproBin(), "daemon",
    "sessions"] & daemonArgs(tempRoot)), repoRoot())
  result.add("sessions exit=" & $sessions.code & "\n" & sessions.output & "\n")
  if fileExists(daemonLogPath(tempRoot)):
    result.add("daemon log:\n" & readFile(daemonLogPath(tempRoot)) & "\n")

const LiveSessionStates = ["accepted", "running", "cancelling", "watching",
                           "idle"]
  ## The states `repro daemon sessions` prints for a session that may still
  ## write; any other (`unsupported`, `failed`, `succeeded`, `stopped`,
  ## `cancelled`) is final.

proc endedSessionLine(tempRoot, sessionId: string): string =
  ## The `repro daemon sessions` line of `sessionId` when that session has
  ## ended, "" while it is live or not listed. The line carries the session's
  ## state and exit code.
  let res = runShell(shellCommand(@[publicReproBin(), "daemon", "sessions"] &
    daemonArgs(tempRoot)), repoRoot())
  if res.code != 0:
    return ""
  for line in res.output.splitLines:
    let fields = line.split('\t')
    if fields.len >= 3 and fields[0] == sessionId and
        fields[2] notin LiveSessionStates:
      return line

proc watchSessionLine(tempRoot, projectRoot: string): string =
  ## The `repro daemon sessions` line of the one watch session whose project
  ## is `projectRoot`, "" when there is none. For a request whose client
  ## never learnt its session id (a declined `--detach` prints none).
  let res = runShell(shellCommand(@[publicReproBin(), "daemon", "sessions"] &
    daemonArgs(tempRoot)), repoRoot())
  checkpoint("sessions exit=" & $res.code & "\n" & res.output)
  for line in res.output.splitLines:
    let fields = line.split('\t')
    if fields.len >= 5 and fields[1] == "watch" and fields[4] == projectRoot:
      return line

proc sessionEvents(tempRoot, sessionId: string): string =
  ## The events of an ended watch session, replayed by attaching to it. They
  ## carry the reason it ended: a decline's message is its terminal event,
  ## as it is the session line's message.
  let res = runShell(shellCommand(@[publicReproBin(), "watch",
    "--daemon=require", "--attach=" & sessionId], daemonEnv(tempRoot)),
    repoRoot(), timeoutMs = 60_000)
  "attach exit=" & $res.code & "\n" & res.output

proc waitForFileContent(path, expected: string; tempRoot = "";
                        sessionId = ""; timeoutSeconds = 120.0) =
  ## Wait for `path` to hold `expected`. With `sessionId`, the watch session
  ## that is to write it is checked too, and a session that has ended fails
  ## the wait at once with its line and its events: it can never write the
  ## file.
  let deadline = epochTime() + timeoutSeconds
  var nextSessionCheck = 0.0
  while epochTime() < deadline:
    if fileExists(path) and readFile(path) == expected:
      return
    if sessionId.len > 0 and epochTime() >= nextSessionCheck:
      nextSessionCheck = epochTime() + 0.5
      let ended = endedSessionLine(tempRoot, sessionId)
      if ended.len > 0:
        # A last look: the session may have written the file and then ended.
        if fileExists(path) and readFile(path) == expected:
          return
        checkpoint(daemonDiagnostics(tempRoot))
        raise newException(IOError, "watch session " & sessionId &
          " ended before " & path & " held " & expected.escape & ": " &
          ended & "\n" & sessionEvents(tempRoot, sessionId))
    sleep(25)
  checkpoint("expected " & path & " to contain " & expected)
  if fileExists(path):
    checkpoint("actual: " & readFile(path))
  if tempRoot.len > 0:
    checkpoint(daemonDiagnostics(tempRoot))
  raise newException(IOError, "timed out waiting for expected file content")

proc waitForSessionsContains(tempRoot, needle: string; timeoutSeconds = 20.0):
    string =
  let deadline = epochTime() + timeoutSeconds
  while epochTime() < deadline:
    let res = runShell(shellCommand(@[publicReproBin(), "daemon", "sessions"] &
      daemonArgs(tempRoot)), repoRoot())
    if res.code == 0 and res.output.contains(needle):
      return res.output
    sleep(25)
  let final = runShell(shellCommand(@[publicReproBin(), "daemon", "sessions"] &
    daemonArgs(tempRoot)), repoRoot()).output
  checkpoint(final)
  check false
  final

proc watchCommand(projectRoot, tempRoot, workName: string;
                  extra: openArray[string] = []): CmdSpec =
  shellCommand(@[
    publicReproBin(), "watch", projectRoot,
    "--daemon=require",
    "--tool-provisioning=path",
    "--work-root=" & tempRoot / workName,
    "--debounce-ms=50"
  ] & @extra, daemonEnv(tempRoot))

proc buildCommand(projectRoot, tempRoot: string; extra: openArray[string] = []):
    CmdSpec =
  shellCommand(@[
    publicReproBin(), "build", projectRoot,
    "--tool-provisioning=path",
    "--work-root=" & tempRoot / "build-work",
    "--action-cache-root=" & tempRoot / "action-cache",
    "--progress=quiet",
    "--log=summary"
  ] & @extra, daemonEnv(tempRoot))

suite "Local daemons/control-plane M5 daemon-hosted watch sessions":
  when isNixSupported:
    test "integration_daemon_hosts_two_watch_sessions":
      let tempRoot = createTempDir("repro-daemon-m5-two-watch", "")
      var daemon: owned(Process)
      defer:
        closeForegroundDaemon(daemon, tempRoot)
        removeDir(tempRoot)
      daemon = startForegroundDaemon(tempRoot)

      let projectA = tempRoot / "project-a"
      let projectB = tempRoot / "project-b"
      writeWatchProject(projectA, "daemonM5WatchA", "a0\n")
      writeWatchProject(projectB, "daemonM5WatchB", "b0\n")

      let outA = requireSuccess(watchCommand(projectA, tempRoot, "work-a",
        ["--detach"]), repoRoot())
      let sessionA = sessionIdFromDetached(outA)
      waitForFileContent(projectA / "dist" / "copied.txt", "a0\n", tempRoot,
        sessionA, timeoutSeconds = 600.0)
      discard waitForSessionsContains(tempRoot, sessionA & "\twatch\twatching")

      let outB = requireSuccess(watchCommand(projectB, tempRoot, "work-b",
        ["--detach"]), repoRoot())
      let sessionB = sessionIdFromDetached(outB)
      check sessionA != sessionB

      waitForFileContent(projectB / "dist" / "copied.txt", "b0\n", tempRoot,
        sessionB, timeoutSeconds = 600.0)
      let active = waitForSessionsContains(tempRoot, "watching")
      check active.contains(sessionA)
      check active.contains(sessionB)
      check active.contains("selectedRoots=")
      check active.contains("tierState=single-tier")

      waitForTimestampBoundary()
      writeFile(projectA / "src" / "input.txt", "a1\n")
      waitForFileContent(projectA / "dist" / "copied.txt", "a1\n", tempRoot,
        sessionA)
      check readFile(projectB / "dist" / "copied.txt") == "b0\n"

      waitForTimestampBoundary()
      writeFile(projectB / "src" / "input.txt", "b1\n")
      waitForFileContent(projectB / "dist" / "copied.txt", "b1\n", tempRoot,
        sessionB)
      discard requireSuccess(shellCommand(@[
        publicReproBin(), "watch",
        "--daemon=require",
        "--stop=" & sessionA
      ], daemonEnv(tempRoot)), repoRoot())
      discard requireSuccess(shellCommand(@[
        publicReproBin(), "watch",
        "--daemon=require",
        "--stop=" & sessionB
      ], daemonEnv(tempRoot)), repoRoot())
      let finishedA = waitForSessionsContains(tempRoot,
        sessionA & "\twatch\tstopped", timeoutSeconds = 30.0)
      let finishedB = waitForSessionsContains(tempRoot,
        sessionB & "\twatch\tstopped", timeoutSeconds = 30.0)
      check finishedA.contains(sessionA)
      check finishedB.contains(sessionB)

    test "integration_daemon_watch_detach_and_reattach":
      let tempRoot = createTempDir("repro-daemon-m5-reattach", "")
      var daemon: owned(Process)
      defer:
        closeForegroundDaemon(daemon, tempRoot)
        removeDir(tempRoot)
      daemon = startForegroundDaemon(tempRoot)

      let projectRoot = tempRoot / "project"
      writeWatchProject(projectRoot, "daemonM5Reattach", "r0\n")
      let detached = requireSuccess(watchCommand(projectRoot, tempRoot, "work",
        ["--detach"]), repoRoot())
      let sessionId = sessionIdFromDetached(detached)
      waitForFileContent(projectRoot / "dist" / "copied.txt", "r0\n", tempRoot,
        sessionId, timeoutSeconds = 600.0)
      discard waitForSessionsContains(tempRoot, sessionId & "\twatch\twatching")

      waitForTimestampBoundary()
      let attached = startProcess("env",
        args = envArgs(daemonEnv(tempRoot)) & @[
          "PATH=" & getEnv("PATH"),
          publicReproBin(), "watch",
          "--daemon=require",
          "--attach=" & sessionId
        ],
        workingDir = repoRoot(),
        options = {poUsePath, poStdErrToStdOut})
      defer:
        if attached.running():
          attached.terminate()
          discard attached.waitForExit()
        attached.close()

      writeFile(projectRoot / "src" / "input.txt", "r1\n")
      waitForFileContent(projectRoot / "dist" / "copied.txt", "r1\n", tempRoot,
        sessionId)
      discard requireSuccess(shellCommand(@[
        publicReproBin(), "watch",
        "--daemon=require",
        "--stop=" & sessionId
      ], daemonEnv(tempRoot)), repoRoot())

      # Read to the end of the pipe BEFORE waiting: the attach client replays
      # every event of the session, which can exceed the pipe buffer, and a
      # client blocked writing to a pipe nobody reads never exits.
      let output = drainStream(attached.outputStream)
      let exitCode = attached.waitForExit()
      checkpoint(output)
      check exitCode == 0
      check output.contains("cycle 1 start initial")
      check output.contains("event seen path=")
      check output.contains("daemon-hosted watch stopped")
      let stopped = waitForSessionsContains(tempRoot, "stopped")
      check stopped.contains(sessionId)

    test "a declined daemon-hosted watch fails at once with the decline's reason":
      # The negative control of the RunQuota isolation (module comment): the
      # refusing endpoint the hosting cases carry, WITHOUT the bypass. The
      # daemon declines the watch, as specified, and the wait for its output
      # fails as soon as the session ends, with the daemon's reason, instead
      # of running out its timeout.
      #
      # A DECLINED DETACHED WATCH EXITS 64. A `repro watch --detach` the
      # daemon declines cannot fall back, since a direct watch cannot detach,
      # so it exits 64 with the decline's message, as every other decline
      # does. This decline is taken in the forked worker, after the daemon
      # accepted the request, and the client used to be answered on
      # `accepted`: it printed `detached session=` and exited 0, and the
      # watch it reported was already over. The session record then read
      # `failed` / "daemon-hosted watch failed", so the reason survived only
      # in the replayed events.
      let tempRoot = createTempDir("repro-daemon-m5-declined", "")
      var daemon: owned(Process)
      defer:
        closeForegroundDaemon(daemon, tempRoot)
        removeDir(tempRoot)
      daemon = startForegroundDaemon(tempRoot)

      let projectRoot = tempRoot / "project"
      writeWatchProject(projectRoot, "daemonM5Declined", "x0\n")
      let declined = runShell(shellCommand(
        watchCommand(projectRoot, tempRoot, "work", ["--detach"]).args,
        daemonEnv(tempRoot, refusingRunQuotaEnv())), repoRoot(),
        timeoutMs = 600_000)
      checkpoint("detached watch exit=" & $declined.code & "\n" &
        declined.output)
      check declined.code == 64
      check declined.output.contains("a detached watch cannot fall back")
      check declined.output.contains("daemon-hosted watch declined")
      check declined.output.contains(refusingRunQuotaSocket())
      check not declined.output.contains("repro watch: detached session=")

      # The session is how a detached watch is inspected afterwards, so its
      # line keeps the decline's state and message, not a generic failure.
      let sessionLine = watchSessionLine(tempRoot, projectRoot)
      checkpoint(sessionLine)
      let fields = sessionLine.split('\t')
      require fields.len >= 4
      let sessionId = fields[0]
      check fields[2] == "unsupported"
      check fields[3] == "64"
      check sessionLine.contains("daemon-hosted watch declined")
      check sessionLine.contains(refusingRunQuotaSocket())
      check not sessionLine.contains("daemon-hosted watch failed")

      const TimeoutSeconds = 600.0
      let started = epochTime()
      var failure = ""
      try:
        waitForFileContent(projectRoot / "dist" / "copied.txt", "x0\n",
          tempRoot, sessionId, timeoutSeconds = TimeoutSeconds)
      except IOError as err:
        failure = err.msg
      let elapsed = epochTime() - started
      checkpoint(failure)
      check failure.contains("watch session " & sessionId & " ended before")
      check failure.contains("\t64\t")
      check failure.contains("daemon-hosted watch declined")
      check failure.contains(refusingRunQuotaSocket())
      # Far inside the timeout: the wait ended on the session, not the clock.
      check elapsed < TimeoutSeconds / 4
      check not fileExists(projectRoot / "dist" / "copied.txt")

    test "integration_daemon_watch_macos_kqueue":
      when defined(macosx):
        let tempRoot = createTempDir("repro-daemon-m5-kqueue", "")
        var daemon: owned(Process)
        defer:
          closeForegroundDaemon(daemon, tempRoot)
          removeDir(tempRoot)
        daemon = startForegroundDaemon(tempRoot)

        let projectRoot = tempRoot / "project"
        writeWatchProject(projectRoot, "daemonM5Kqueue", "k0\n")
        let watcher = startProcess("env",
          args = envArgs(daemonEnv(tempRoot)) & @[
            publicReproBin(), "watch", projectRoot,
            "--daemon=require",
            "--tool-provisioning=path",
            "--work-root=" & tempRoot / "work",
            "--debounce-ms=50",
            "--max-cycles=2"
          ],
          workingDir = repoRoot(),
          options = {poUsePath, poStdErrToStdOut})
        defer:
          if watcher.running():
            watcher.terminate()
            discard watcher.waitForExit()
          watcher.close()

        waitForFileContent(projectRoot / "dist" / "copied.txt", "k0\n",
          tempRoot, timeoutSeconds = 600.0)
        waitForTimestampBoundary()
        writeFile(projectRoot / "src" / "input.txt", "k1\n")
        waitForFileContent(projectRoot / "dist" / "copied.txt", "k1\n",
          tempRoot)
        let exitCode = watcher.waitForExit()
        let output = drainStream(watcher.outputStream)
        check exitCode == 0
        check output.contains("event seen path=")
        check output.contains("detail=write") or output.contains("detail=extend") or
          output.contains("detail=attrib") or output.contains("detail=rename")
      else:
        echo "[platform N/A] macOS kqueue daemon-hosted watch test"

    test "direct one-shot build and direct watch remain available":
      let tempRoot = createTempDir("repro-daemon-m5-direct", "")
      defer:
        stopDaemon(tempRoot)
        removeDir(tempRoot)

      let projectRoot = tempRoot / "project"
      writeWatchProject(projectRoot, "daemonM5Direct", "d0\n")
      let buildOut = requireSuccess(buildCommand(projectRoot, tempRoot,
        ["--daemon=off", "--no-runquota"]), repoRoot())
      check buildOut.contains("project: daemonM5Direct")
      waitForFileContent(projectRoot / "dist" / "copied.txt", "d0\n")

      let watchOut = requireSuccess(shellCommand(@[
        publicReproBin(), "watch", projectRoot,
        "--daemon=off",
        "--tool-provisioning=path",
        "--work-root=" & tempRoot / "direct-watch",
        "--max-cycles=1"
      ], daemonEnv(tempRoot)), repoRoot())
      check watchOut.contains("repro watch: cycle 1 start initial")
      check watchOut.contains("repro watch: max cycles reached")
