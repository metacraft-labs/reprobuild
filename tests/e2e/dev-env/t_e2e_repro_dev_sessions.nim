## End-to-end gates over `repro up` / `repro dev` / `repro down`.
##
## MOCKS: NONE. Most cases drive the real `build/bin/repro` as a child
## process against a real project directory on the real filesystem, with real
## supervised services (`sh` scripts that really sleep and really touch their
## readiness files) and the real HTTP control API over a real loopback socket.
## The defect these gates were added for -- a parent that abandoned a healthy
## session after a hardcoded ten seconds -- is a disagreement between two
## PROCESSES about a wall-clock duration, so a fake clock or a stubbed
## supervisor would have removed the thing under test. One case therefore
## genuinely spends twelve seconds; see
## `e2e_repro_up_waits_for_a_service_slower_than_ten_seconds`.
##
## SOME CASES DO NOT SPAWN `repro`, and none substitutes a fake for
## anything:
##
## * `e2e_dev_session_wait_names_a_control_api_that_never_answered` calls
##   `waitForDevSessionReady` in this process against a real session
##   directory holding a real `http-ready.json` that names a real -- and
##   really closed -- loopback port. The condition under test is a control
##   API that publishes its bind and then does not answer, and there is no
##   way to stage it through the CLI without a race: the supervisor removes
##   the stale ready file before its child publishes a fresh one, so the
##   only CLI-level route is to kill the child in the few milliseconds
##   between its publish and the parent's first poll. The proc under test,
##   the directory, the socket and the failure are all real; what is
##   narrowed is the entry point.
## * `e2e_dev_session_wait_reports_a_supervisor_that_published_no_bind`
##   calls `waitForDevSessionReady` in this process against a real session
##   directory in which `http-ready.json` is genuinely absent. The
##   condition is a supervisor that publishes no control-API bind inside
##   the parent's budget, and it cannot be staged through the CLI without
##   racing the control-API child, which binds within milliseconds. The
##   directory, the absent file, the clock and the proc are all real.
## * `e2e_dev_session_wait_reports_a_peer_that_publishes_no_status` stands
##   a REAL loopback HTTP server, in its own process, in front of a real
##   session directory, and calls `waitForDevSessionReady` against it. The
##   arm under test handles a peer that answers 2xx with JSON carrying no
##   `status`, which this module's own `/status` cannot produce (it serves
##   `session.json`, which always carries one, or 404) -- so the peer is
##   the thing being staged, and staging it means running a different
##   server rather than faking anything. See `startStatuslessPeer`.
## * `e2e_reap_session_only_kills_pids_that_name_the_session` exercises this
##   file's own `reapSession` against two real `sh` processes. See its
##   comment.
## * `e2e_session_start_failure_is_scoped_to_the_current_launch` stages
##   terminal metadata with current and stale launch IDs, then calls the
##   real readiness waiter. Its bound is the persisted failure's identity,
##   independent of whether a listener has already exited.
##
## Readiness cancellation also drives a real Python service that accepts HTTP
## connections but never answers. Its on-disk probe marker proves the socket
## was reached before cancellation; no readiness or process operation is mocked.
## A second real peer keeps its socket open after a separate service child dies,
## so the child-exit cancel check is tested independently of socket EOF. That
## peer is registered for process-exit cleanup as soon as it is spawned.
##
## The HTTP ownership cases spawn real helpers and a real Python parent,
## use real file locks and sockets, and kill actual processes. The duplicate
## case also calls the supervisor with a serialized empty artifact and a nil
## activation resolver: ownership must refuse before activation can occur.
## Its legacy records are served by a real helper, and its dead owner is
## the PID of a real process that exited and was reaped.
##
## TWO CASES STAGE A SESSION DIRECTORY BY HAND and then drive the real
## `repro` against it --
## `e2e_repro_up_does_not_report_a_stale_sessions_identity`
## and `e2e_repro_down_diagnostic_says_what_it_observed`. The files they
## write are exactly what a previous session would have left, and the ports
## they name are real loopback ports that are really closed; what is
## replaced is the history, not any part of the code under test.

from repro_core/process_streams import drainStream
import std/[json, net, os, osproc, sequtils, strtabs, streams, strutils,
    tempfiles, times, unittest]

import repro_test_support
import repro_cli_support/dev_session
import repro_cli_support/session_process_owner
import repro_dev_env_artifacts
import repro_dev_env_engine
when defined(posix):
  from repro_test_support/process_fixtures import terminateAtProcessExit

proc q(value: string): string =
  "'" & value.replace("'", "'\\''") & "'"

# prepareMonitorTools is exported from libs/repro_test_support.

# Test-Fixtures-In-Build-Graph M1: ``repro`` is a build-graph artifact
# (``reprobuild.apps.repro`` → ``build/bin/repro``, built by ``just bootstrap``
# / the apps collection before tests run). Assert it exists and use it instead
# of recompiling ``apps/repro/repro.nim`` at test runtime.
proc reproBinary(): string =
  requireBinary(getCurrentDir() / "build" / "bin" / addFileExt("repro", ExeExt),
    "reprobuild.apps.repro")

proc writeExecutable(path, content: string) =
  createDir(parentDir(path))
  writeFile(path, content)
  setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec,
    fpGroupRead, fpGroupExec, fpOthersRead, fpOthersExec})

proc serviceJson(command: seq[string]; readinessPath: string;
                 dependsOn: seq[string] = @[];
                 readinessTimeoutMs = 5000): string =
  var root = %*{
    "schemaId": "reprobuild.dev-session.service.v1",
    "command": command,
    "cwd": ".",
    "readiness": {
      "kind": "fileExists",
      "path": readinessPath,
      "timeoutMs": readinessTimeoutMs
    },
    "resources": [
      {"kind": "directory", "path": "state"}
    ]
  }
  if dependsOn.len > 0:
    root["dependsOn"] = %dependsOn
  $root

proc providerText(services: openArray[tuple[name, metadata: string]];
                  taskCommand = ""; readSource = false): string =
  result = "import std/strutils\n" &
    "import repro_project_dsl\n\n" &
    "package fixture:\n" &
    "  devEnv:\n" &
    "    activity \"default\"\n" &
    "    setEnv \"M8_STATE_DIR\", \"state\"\n"
  if readSource:
    result.add("    setEnv \"M8_SOURCE\", readDevEnvFile(\"watch-source.txt\").strip()\n")
  if taskCommand.len > 0:
    result.add("    task \"watch-task\", command = \"" &
      taskCommand.replace("\\", "\\\\").replace("\"", "\\\"") & "\"\n")
  for service in services:
    result.add("    servicePlaceholder \"" & service.name &
      "\", metadata = \"\"\"" & service.metadata & "\"\"\"\n")

proc writeUpDownFixture(dir: string) =
  createDir(dir)
  createDir(dir / "scripts")
  writeExecutable(dir / "scripts" / "db.sh",
    "#!/bin/sh\n" &
      "mkdir -p state\n" &
      "printf 'db-start\\n' >> state/order.log\n" &
      "touch state/db.ready\n" &
      "trap 'printf \"db-stop\\n\" >> state/order.log; exit 0' TERM INT\n" &
      "while :; do sleep 1; done\n")
  writeExecutable(dir / "scripts" / "api.sh",
    "#!/bin/sh\n" &
      "mkdir -p state\n" &
      "test -f state/db.ready || exit 12\n" &
      "printf 'api-start\\n' >> state/order.log\n" &
      "touch state/api.ready\n" &
      "trap 'printf \"api-stop\\n\" >> state/order.log; exit 0' TERM INT\n" &
      "while :; do sleep 1; done\n")
  writeFile(dir / "reprobuild.nim", providerText([
    (name: "db", metadata: serviceJson(@["sh", "scripts/db.sh"],
      "state/db.ready")),
    (name: "api", metadata: serviceJson(@["sh", "scripts/api.sh"],
      "state/api.ready", dependsOn = @["db"]))
  ]))

proc writeReadinessFixture(dir: string; sleepSeconds: int;
                           readinessTimeoutMs: int;
                           everReady = true) =
  ## One service that becomes ready ``sleepSeconds`` after it starts (or
  ## never, when ``everReady`` is false) and DECLARES
  ## ``readinessTimeoutMs``. The two numbers are independent on purpose:
  ## they are exactly the pair the defect confused -- what the service says
  ## it needs, and what it actually takes.
  createDir(dir)
  createDir(dir / "scripts")
  writeExecutable(dir / "scripts" / "slow.sh",
    "#!/bin/sh\n" &
      "mkdir -p state\n" &
      "printf 'slow-start\\n' >> state/order.log\n" &
      "sleep " & $sleepSeconds & "\n" &
      (if everReady: "touch state/slow.ready\n" else: "") &
      "trap 'printf \"slow-stop\\n\" >> state/order.log; exit 0' TERM INT\n" &
      "while :; do sleep 1; done\n")
  writeFile(dir / "reprobuild.nim", providerText([
    (name: "slow", metadata: serviceJson(@["sh", "scripts/slow.sh"],
      "state/slow.ready", readinessTimeoutMs = readinessTimeoutMs))
  ]))

proc writeStubbornStopFixture(dir: string; services: int) =
  ## ``services`` services that each trap SIGTERM away and therefore burn the
  ## supervisor's whole per-service stop grace before it reaches ``kill()``.
  ##
  ## Nothing here is a stub: these are real `sh` processes with a real
  ## `trap "" TERM`, which is a thing a real service does (a wrapper that
  ## forwards signals to a child it is still draining, a process in an
  ## uninterruptible write). The point is to make the supervisor's stop cost
  ## what ``stopServices`` ALLOWS it to cost, so a waiter's budget is
  ## observable from the outside: with the grace at 3000 ms, four services
  ## put the supervisor's own stop past the ten seconds ``repro down`` used
  ## to allow.
  createDir(dir)
  createDir(dir / "scripts")
  var specs: seq[tuple[name, metadata: string]] = @[]
  for i in 0 ..< services:
    let name = "svc" & $i
    writeExecutable(dir / "scripts" / (name & ".sh"),
      "#!/bin/sh\n" &
        "mkdir -p state\n" &
        "trap '' TERM INT\n" &
        "touch state/" & name & ".ready\n" &
        "while :; do sleep 1; done\n")
    specs.add((name: name, metadata: serviceJson(
      @["sh", "scripts/" & name & ".sh"], "state/" & name & ".ready")))
  writeFile(dir / "reprobuild.nim", providerText(specs))

proc writeDevFixture(dir: string) =
  createDir(dir)
  createDir(dir / "scripts")
  writeFile(dir / "watch-source.txt", "one\n")
  writeExecutable(dir / "scripts" / "worker.sh",
    "#!/bin/sh\n" &
      "mkdir -p state\n" &
      "printf 'worker-start\\n' >> state/dev.log\n" &
      "touch state/worker.ready\n" &
      "trap 'printf \"worker-stop\\n\" >> state/dev.log; exit 0' TERM INT\n" &
      "while :; do sleep 1; done\n")
  writeExecutable(dir / "scripts" / "watch-task.sh",
    "#!/bin/sh\n" &
      "mkdir -p state\n" &
      "printf 'task:%s\\n' \"$M8_SOURCE\" >> state/watch.log\n" &
      # Still running when the test edits the source after seeing ``task:one``:
      # the edit lands DURING the cycle, which is the case a watcher opened
      # only between cycles used to drop (and did, under load, at random).
      "sleep 2\n" &
      "printf 'watch-task:%s\\n' \"$M8_SOURCE\"\n")
  writeFile(dir / "reprobuild.nim", providerText([
    (name: "worker", metadata: serviceJson(@["sh", "scripts/worker.sh"],
      "state/worker.ready"))
  ], taskCommand = "sh scripts/watch-task.sh", readSource = true))

proc writeGenerationFixture(dir, service: string) =
  ## One service named ``service`` that records its start in
  ## ``state/starts.log`` and becomes ready at once. Rewriting the recipe
  ## with another name is a CHANGE TO THE DEV-ENV: the next activation
  ## writes a different ``DevEnvArtifact`` to the same ``<outDir>``, which
  ## is the condition the generation check exists for.
  createDir(dir)
  createDir(dir / "scripts")
  writeExecutable(dir / "scripts" / (service & ".sh"),
    "#!/bin/sh\n" &
      "mkdir -p state\n" &
      "printf '" & service & "-start\\n' >> state/starts.log\n" &
      "touch state/" & service & ".ready\n" &
      "trap 'exit 0' TERM INT\n" &
      "while :; do sleep 1; done\n")
  writeFile(dir / "reprobuild.nim", providerText([
    (name: service, metadata: serviceJson(
      @["sh", "scripts/" & service & ".sh"], "state/" & service & ".ready"))
  ]))

proc processArgv(pid: int): seq[string] =
  ## The argument vector a live process was started with, exactly: NUL
  ## separated in ``/proc/<pid>/cmdline``, so an empty argument survives
  ## (which a whitespace split of ``ps`` output would lose).
  let raw = readFile("/proc/" & $pid & "/cmdline")
  result = raw.split('\0')
  if result.len > 0 and result[^1].len == 0:
    result.setLen(result.len - 1)

type
  M8Case = object
    tempRoot: string
    projectRoot: string
    repoRoot: string
    reproBin: string
    monitorCliPath: string
    shim: string

proc prepareCase(prefix: string; dev = false;
                 writeFixture: proc (dir: string) = nil): M8Case =
  result.repoRoot = getCurrentDir()
  result.tempRoot = createTempDir(prefix, "")
  result.projectRoot = result.tempRoot / "project"
  if writeFixture != nil:
    writeFixture(result.projectRoot)
  elif dev:
    writeDevFixture(result.projectRoot)
  else:
    writeUpDownFixture(result.projectRoot)
  result.reproBin = reproBinary()
  when isIoMonitorSupported:
    let monitor = prepareMonitorTools(result.repoRoot, result.tempRoot, "m8-dev-sessions")
    result.monitorCliPath = monitor.monitorCliPath
    result.shim = monitor.shim

proc envFor(c: M8Case): StringTableRef =
  result = newStringTable(modeCaseSensitive)
  for key, value in envPairs():
    result[key] = value
  result["REPROBUILD_SOURCE_ROOT"] = c.repoRoot
  result["REPRO_MONITOR_SHIM_LIB"] = c.shim

proc runProgram(program: string; args: openArray[string]; cwd: string;
                env: StringTableRef = nil): tuple[exitCode: int; output: string] =
  var process = startProcess(program,
    args = @args,
    workingDir = cwd,
    env = env,
    options = {poUsePath, poStdErrToStdOut})
  let output =
    if process.outputStream != nil: drainStream(process.outputStream)
    else: ""
  let exitCode = process.waitForExit()
  process.close()
  (exitCode: exitCode, output: output)

proc runRepro(c: M8Case; args: openArray[string]):
    tuple[exitCode: int; output: string] =
  runProgram(c.reproBin, args, c.repoRoot, c.envFor())

proc requireRepro(c: M8Case; args: openArray[string]): string =
  let res = runRepro(c, args)
  if res.exitCode != 0:
    raise newException(OSError,
      "repro command failed with exit " & $res.exitCode & ": " &
        args.join(" ") & "\n" & res.output)
  res.output

proc sessionMetadataPath(projectRoot: string): string =
  projectRoot / ".repro" / "dev-env" / "default" / "session" / "session.json"

proc waitForStatus(path, status: string; timeoutMs = 10000): JsonNode =
  var waited = 0
  var lastBody = ""
  var lastStatus = ""
  var lastError = ""
  while waited <= timeoutMs:
    if fileExists(path):
      try:
        lastBody = readFile(path)
        let node = parseJson(lastBody)
        lastStatus = node{"status"}.getStr()
        if lastStatus == status:
          return node
      except CatchableError as err:
        lastError = err.msg
    sleep(50)
    waited.inc(50)
  checkpoint("session metadata path: " & path)
  if lastStatus.len > 0:
    checkpoint("last session status: " & lastStatus)
  if lastError.len > 0:
    checkpoint("last session metadata parse error: " & lastError)
  if lastBody.len > 0:
    checkpoint("last session metadata body:\n" & lastBody)
  else:
    checkpoint("session metadata file was not present")
  raise newException(IOError, "timed out waiting for session status " & status)

proc httpRequest(httpBindValue, tokenPath, path: string;
                 httpMethod = "GET"): string =
  ## One authenticated request to a session's control API at
  ## `httpBindValue`, with the token at `tokenPath` (the session's published
  ## `httpTokenPath`); raises unless the answer is 2xx. The control API
  ## refuses every request without the token (reprobuild-pm
  ## `spec/Development-Environments-And-Control-API.md`
  ## §"Control API Access Control"), so these cases use the production
  ## client, which sends it.
  let client = controlClientFor(%*{"httpBind": httpBindValue,
    "httpTokenPath": tokenPath})
  let response = controlRequest(client, path, httpMethod)
  if response.status < 200 or response.status >= 300:
    raise newException(IOError, httpMethod & " " & path & " at " &
      httpBindValue & " answered " & $response.status & ": " & response.body)
  response.body

proc statusJson(httpBindValue, tokenPath: string): JsonNode =
  parseJson(httpRequest(httpBindValue, tokenPath, "/status"))

proc sseEvents(httpBindValue, tokenPath: string; waitMs = 500): seq[JsonNode] =
  let text = httpRequest(httpBindValue, tokenPath, "/events?wait-ms=" & $waitMs)
  for line in text.splitLines:
    if line.startsWith("data: "):
      result.add(parseJson(line["data: ".len .. ^1]))

proc eventKinds(events: openArray[JsonNode]): seq[string] =
  events.mapIt(it{"kind"}.getStr())

proc kindCount(kinds: openArray[string]; kind: string): int =
  for item in kinds:
    if item == kind:
      inc result

proc kindIndex(kinds: openArray[string]; kind: string): int =
  for i, item in kinds:
    if item == kind:
      return i
  -1

proc terminalEventKinds(text: string): seq[string] =
  for line in text.splitLines:
    let marker = "repro dev-session event="
    let pos = line.find(marker)
    if pos >= 0:
      var rest = line[pos + marker.len .. ^1]
      let space = rest.find(' ')
      if space >= 0:
        rest = rest[0 ..< space]
      result.add(rest)

proc pidAlive(pid: int): bool =
  when defined(windows):
    false
  else:
    when defined(linux):
      try:
        let stat = readFile("/proc/" & $pid & "/stat")
        if stat[stat.rfind(')') + 2] == 'Z': return false
      except IOError:
        return false
    runShell(shellCommand(@["kill", "-0", $pid])).code == 0

proc reportedWaitMs(output: string): int =
  ## The wait the parent PUBLISHED in its diagnostic, in ms.
  ##
  ## Asserted on instead of the wall clock around `repro up`, because that
  ## clock includes the dev-env edge computation -- tens of seconds on a
  ## loaded host -- and the readiness wait is the only part of it these
  ## gates are about. The number is the parent's own measurement of its own
  ## wait, which is exactly the quantity under test.
  result = -1
  const marker = "the parent waited "
  let pos = output.find(marker)
  if pos < 0:
    return
  let rest = output[pos + marker.len .. ^1]
  let stop = rest.find(" ms")
  if stop > 0:
    result = parseInt(rest[0 ..< stop])

proc eventTimes(projectRoot, kind: string): seq[DateTime] =
  ## Every `events.jsonl` timestamp for one event kind, parsed.
  let path = projectRoot / ".repro" / "dev-env" / "default" / "session" /
    "events.jsonl"
  for line in readFile(path).splitLines():
    if line.len == 0:
      continue
    let node = parseJson(line)
    if node{"kind"}.getStr() == kind:
      result.add(parse(node{"time"}.getStr(),
        "yyyy-MM-dd'T'HH:mm:ss'.'fff'Z'", utc()))

proc belongsToSession(pid: int; projectRoot: string): bool =
  ## Does this pid still look like something THIS session started?
  ##
  ## Asked before every signal, because a pid read out of `session.json` is
  ## a HISTORICAL RECORD, not a handle. Between the supervisor writing it
  ## and this file reading it the process may have exited and the number
  ## been reissued -- to a nim compiler, to a parallel test's fixture, to a
  ## login shell. Killing by number alone turns a reap of a dead session
  ## into an attack on a live stranger, and SIGKILL gives the stranger no
  ## say.
  ##
  ## TWO WITNESSES, because the session's processes do not all name the
  ## session the same way. The supervisor and the control-API child carry
  ## the session's own directories in their argv (`--project-root`,
  ## `--out-dir`, `--session-dir`); a supervised service is whatever the
  ## fixture declared (`sh scripts/slow.sh`) and names nothing at all -- its
  ## only link to the session is its WORKING DIRECTORY, which the supervisor
  ## sets to the project root. Requiring argv alone would leave every
  ## service process behind, which is the leak `reapSession` exists to
  ## close; requiring cwd alone would miss a supervisor whose cwd moved.
  ##
  ## `projectRoot` is this case's own `createTempDir` path, so either
  ## witness is a strong one here.
  ##
  ## LINUX ONLY, and the `else` branch is a decision rather than a gap. Both
  ## witnesses come from `/proc`, which no other platform has. On a platform
  ## without it, argv alone would place the supervisor and the control-API
  ## child and NOTHING ELSE -- a supervised service's argv is the fixture's
  ## own command -- so a guard built on argv alone would stop reaping every
  ## service and leak them instead. That trades a recycled-pid risk for a
  ## certain leak, on a platform this change cannot measure. So the answer
  ## there stays what it was before this guard existed, and the case that
  ## proves the guard is Linux-only too, deliberately and visibly.
  when defined(windows):
    false
  elif defined(linux):
    let cmdline =
      try:
        readFile("/proc/" & $pid & "/cmdline")
      except CatchableError:
        ""
    if cmdline.len > 0 and cmdline.contains(projectRoot):
      return true
    try:
      let cwd = expandSymlink("/proc/" & $pid & "/cwd")
      cwd == projectRoot or cwd.startsWith(projectRoot & "/")
    except CatchableError:
      false
  else:
    true

proc reapSession(projectRoot: string) =
  ## BEST-EFFORT reap of whatever the session left behind, by pid, after
  ## confirming each pid still belongs to this session.
  ##
  ## Negative controls run against the old supervisor that leaked children
  ## on failed startup, and ownership cases deliberately kill the supervisor.
  ## Both need fallback cleanup. Startup-failure regressions assert the owned
  ## children are gone BEFORE invoking this fallback.
  ##
  ## WHAT THIS IS NOT: a guarantee that nothing leaks. It kills the pids the
  ## session PUBLISHED, so a process the session started but never recorded
  ## -- a grandchild a service forked, a service whose pid was not written
  ## before the supervisor died -- survives it. The structural fix belongs
  ## in the supervisor (stop what you started, on the way out), not here,
  ## and until that exists a case that relies on this for cleanliness should
  ## say so rather than assume it.
  when not defined(windows):
    let sessionDir = projectRoot / ".repro" / "dev-env" / "default" / "session"
    var pids: seq[int] = @[]
    for file in ["session.json", "http-ready.json"]:
      let path = sessionDir / file
      if not fileExists(path):
        continue
      try:
        let node = parseJson(readFile(path))
        if node.hasKey("pid"):
          pids.add(node["pid"].getInt())
        if node.hasKey("supervisorPid"):
          pids.add(node["supervisorPid"].getInt())
        if node.hasKey("services"):
          for service in node["services"]:
            pids.add(service{"pid"}.getInt())
      except CatchableError:
        discard
    for pid in pids:
      if pid > 0 and belongsToSession(pid, projectRoot):
        discard runShell(shellCommand(@["kill", "-TERM", $pid]))
    sleep(300)
    # Re-checked rather than reused: a pid that exited under the SIGTERM
    # above needs no SIGKILL, and if its number has already been reissued
    # the second signal is exactly the one that must not be sent.
    for pid in pids:
      if pid > 0 and belongsToSession(pid, projectRoot):
        discard runShell(shellCommand(@["kill", "-KILL", $pid]))

proc stopAndReap(projectRoot: string) =
  ## Teardown for a case that may leave a live supervisor behind in EITHER
  ## direction of the fix under test. Writing the stop-request file is what
  ## the supervisor polls, so it shuts down services it did start; the reap
  ## then covers a supervisor that never got that far.
  when not defined(windows):
    let sessionDir = projectRoot / ".repro" / "dev-env" / "default" / "session"
    if dirExists(sessionDir):
      try:
        writeFile(sessionDir / "stop-request.json",
          "{\"source\":\"test-teardown\"}\n")
      except CatchableError:
        discard
      sleep(500)
    reapSession(projectRoot)

proc closedLoopbackPort(): int =
  ## A loopback port that is NOT listening: bound to learn its number, then
  ## closed. A real port, really closed -- so the "nothing answered there"
  ## cases below exercise a real connect failure rather than a stub.
  var probe = newSocket()
  probe.setSockOpt(OptReuseAddr, true)
  probe.bindAddr(Port(0), "127.0.0.1")
  result = int(probe.getLocalAddr()[1])
  probe.close()

proc writeHttpReadinessFixture(dir: string; replyDelaySeconds: int) =
  ## A real server with a deliberately slow (or absent) status line. The
  ## probe marker is written only after accepting its actual connection.
  createDir(dir / "scripts")
  let port = closedLoopbackPort()
  writeFile(dir / "scripts" / "http.py",
    "import socket, pathlib, time\n" &
    "s=socket.socket(); s.bind(('127.0.0.1', " & $port & ")); s.listen(8)\n" &
    "while True:\n" &
    " c,_=s.accept()\n" &
    " c.recv(65536)\n" &
    " pathlib.Path('state/probed').touch()\n" &
    " time.sleep(" & $(if replyDelaySeconds >= 0: replyDelaySeconds else: 60) & ")\n" &
    (if replyDelaySeconds >= 0:
      " c.sendall(b'HTTP/1.1 200 OK\\r\\nContent-Length: 0\\r\\nConnection: close\\r\\n\\r\\n')\n"
     else: "") &
    " c.close()\n")
  var metadata = parseJson(serviceJson(@["python3", "scripts/http.py"], "",
    readinessTimeoutMs = 15000))
  metadata["readiness"] = %*{"kind": "httpGet",
    "url": "http://127.0.0.1:" & $port, "timeoutMs": 15000}
  writeFile(dir / "reprobuild.nim", providerText([
    (name: "http", metadata: $metadata)]))

type
  UpAnnouncement = object
    sessionId: string
    status: string
    httpBind: string

proc upAnnouncement(output: string): UpAnnouncement =
  ## The `repro up: session <id> <status> <bind>` line, parsed.
  const marker = "repro up: session "
  for line in output.splitLines():
    let pos = line.find(marker)
    if pos < 0:
      continue
    let fields = line[pos + marker.len .. ^1].strip().splitWhitespace()
    if fields.len >= 3:
      return UpAnnouncement(sessionId: fields[0], status: fields[1],
        httpBind: fields[2])
  UpAnnouncement()

proc liveStatusAt(httpBindValue, tokenPath: string): JsonNode =
  ## `/status` from whatever is listening at `httpBindValue`, or nil when
  ## NOTHING is. The point of the connect is that a string comparison
  ## between the printed address and the recorded one cannot tell a live
  ## bind from a closed one -- both are the same text.
  try:
    parseJson(httpRequest(httpBindValue, tokenPath, "/status"))
  except CatchableError:
    nil

type
  StatuslessPeer = object
    ## A real loopback HTTP server, in its own process, that answers every
    ## request with one fixed 200 + JSON body.
    process: Process
    httpBind: string

proc startStatuslessPeer(body: string): StatuslessPeer =
  ## Stand a real server on a real loopback port that answers 200 with
  ## ``body``.
  ##
  ## WHY A SEPARATE PROCESS AND NOT A FAKE: the thing under test is
  ## `waitForDevSessionReady`'s middle expiry arm, which is reached only
  ## when a *peer* at the published bind answers 2xx with JSON carrying no
  ## usable `status`. This module's own control API cannot produce that
  ## answer -- `/status` serves `session.json`, which `stateJson` always
  ## stamps a non-empty `status` into, or 404 -- so the arm is a guard
  ## against a peer that is NOT this control API: a port reused by
  ## something else, or a second implementation of `/status`. Staging that
  ## peer means standing up a different server; there is no version of this
  ## case that drives it through `repro up`. Everything else stays real --
  ## real socket, real connect, real HTTP, real `waitForDevSessionReady`,
  ## real session directory -- and nothing the production code does is
  ## replaced.
  let script =
    "import json, socket, sys\n" &
    "body = sys.argv[1].encode()\n" &
    "srv = socket.socket()\n" &
    "srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)\n" &
    "srv.bind(('127.0.0.1', 0))\n" &
    "srv.listen(8)\n" &
    "print(srv.getsockname()[1], flush=True)\n" &
    "while True:\n" &
    "    conn, _ = srv.accept()\n" &
    "    try:\n" &
    "        conn.recv(65536)\n" &
    "        conn.sendall(b'HTTP/1.1 200 OK\\r\\nContent-Type: " &
      "application/json\\r\\nContent-Length: ' +\n" &
    "            str(len(body)).encode() + b'\\r\\nConnection: close" &
      "\\r\\n\\r\\n' + body)\n" &
    "    finally:\n" &
    "        conn.close()\n"
  result.process = startProcess("python3",
    args = @["-c", script, body],
    options = {poUsePath})
  let portLine = result.process.outputStream.readLine()
  result.httpBind = "http://127.0.0.1:" & portLine.strip()

proc startStalledPeer(marker: string): StatuslessPeer =
  ## A separate real peer keeps the response socket open after the service
  ## child exits. A socket owned only by that child would close on exit and
  ## release recv even if the supervisor forgot its child-exit cancel check.
  let script =
    "import socket, sys, pathlib, time\n" &
    "s=socket.socket(); s.bind(('127.0.0.1', 0)); s.listen(8)\n" &
    "print(s.getsockname()[1], flush=True)\n" &
    "c,_=s.accept(); c.recv(65536)\n" &
    "pathlib.Path(sys.argv[1]).touch()\n" &
    "time.sleep(60)\n"
  result.process = startProcess("python3", args = @["-c", script, marker],
    options = {poUsePath})
  when defined(posix):
    terminateAtProcessExit(result.process.processID())
  result.httpBind = "http://127.0.0.1:" &
    result.process.outputStream.readLine().strip()

proc stop(peer: StatuslessPeer) =
  try:
    if peer.process.running():
      peer.process.kill()
    discard peer.process.waitForExit()
  except CatchableError:
    discard
  peer.process.close()

proc requirePidGone(pid: int) =
  for _ in 0 ..< 100:
    if not pidAlive(pid):
      return
    sleep(50)
  raise newException(OSError, "supervised service pid still alive: " & $pid)

proc waitForHttpReady(path: string; helper: Process) =
  for _ in 0 ..< 1500:
    if fileExists(path) or not helper.running(): return
    sleep(20)
  raise newException(IOError, "HTTP helper did not publish readiness: " & path)

proc requireControlApiGone(httpBind: string) =
  let port = Port(parseInt(httpBind[httpBind.rfind(':') + 1 .. ^1]))
  let probe = newSocket()
  defer: probe.close()
  var refused = false
  try:
    probe.connect("127.0.0.1", port)
  except OSError:
    refused = true
  require refused

suite "e2e_repro_dev_sessions":
  test "e2e_session_start_failure_is_scoped_to_the_current_launch":
    let dir = createTempDir("repro-session-terminal-", "")
    defer: removeDir(dir)
    let session = dir / "session"
    createDir(session)
    let config = DevSessionSupervisorConfig(outDir: dir,
      sessionId: "current-launch")
    let budget = DevSessionReadyBudget(timeoutMs: 100, explicit: true,
      derivedMs: 100)
    for withBind in [false, true]:
      writeFile(session / "session.json", $(%*{
        "sessionId": "current-launch", "status": "failed",
        "failure": "controlled startup failure"}))
      if withBind:
        writeFile(session / "http-ready.json", $(%*{
          "sessionId": "current-launch", "httpBind": "http://127.0.0.1:1"}))
      var diagnostic = ""
      try: discard waitForDevSessionReady(config, budget, DevSessionLaunch())
      except IOError as err: diagnostic = err.msg
      check diagnostic.contains("dev session cannot start")
      check diagnostic.contains("controlled startup failure")
    removeFile(session / "http-ready.json")
    writeFile(session / "session.json", $(%*{
      "sessionId": "previous-launch", "status": "failed",
      "failure": "stale startup failure"}))
    expect DevSessionStillStartingError:
      discard waitForDevSessionReady(config, budget, DevSessionLaunch())

  test "e2e_session_http_exits_without_another_connection":
    let dir = createTempDir("repro-http-owner-", "")
    defer: removeDir(dir)
    let args = @[
      "__repro-dev-session-http", "--session-dir", dir,
      "--host", "127.0.0.1", "--port", "0",
      "--parent-pid", $getCurrentProcessId()]
    var helper = startProcess(reproBinary(), args = args,
      options = {poParentStreams})
    defer:
      if helper.running(): helper.kill()
      discard helper.waitForExit()
      helper.close()
    let readyPath = dir / "http-ready.json"
    waitForHttpReady(readyPath, helper)
    require fileExists(readyPath)
    let ready = parseJson(readFile(readyPath))
    check ready["pid"].getInt() == helper.processID()
    writeFile(dir / "stop.request.json", "{}")
    # No connection follows the stop request: accept used to block forever.
    for _ in 0 ..< 100:
      if not helper.running(): break
      sleep(50)
    check not helper.running()
    check not fileExists(readyPath)
    if helper.running(): helper.kill()
    discard helper.waitForExit()
    helper.close()
    removeFile(dir / "stop.request.json")
    helper = startProcess(reproBinary(), args = args,
      options = {poParentStreams})
    waitForHttpReady(readyPath, helper)
    require fileExists(readyPath)
    let response = controlRequest(
      controlClientFor(parseJson(readFile(readyPath))), "/session/stop",
      httpMethod = "POST")
    check response.status == 202
    for _ in 0 ..< 100:
      if not helper.running(): break
      sleep(50)
    check not helper.running()
    check not fileExists(readyPath)

  test "e2e_session_http_refuses_a_second_listener":
    let root = createTempDir("repro-http-exclusive-", "")
    defer: removeDir(root)
    let dir = root / "session"
    createDir(dir)
    let args = @["__repro-dev-session-http", "--session-dir", dir,
      "--host", "127.0.0.1", "--port", "0",
      "--parent-pid", $getCurrentProcessId()]
    let first = startProcess(reproBinary(), args = args,
      options = {poParentStreams})
    defer:
      if first.running(): first.kill()
      discard first.waitForExit()
      first.close()
    let readyPath = dir / "http-ready.json"
    waitForHttpReady(readyPath, first)
    require fileExists(readyPath)
    let original = readFile(readyPath)
    let second = startProcess(reproBinary(), args = args)
    defer:
      if second.running(): second.kill()
      discard second.waitForExit()
      second.close()
    for _ in 0 ..< 100:
      if not second.running(): break
      sleep(50)
    check not second.running()
    if not second.running():
      check second.peekExitCode() != 0
      check drainStream(second.outputStream).contains("session already has an owner")
    check readFile(readyPath) == original
    check first.running()
    # A real serialized empty artifact lets the supervisor reach ownership
    # admission. No activation can occur here; the resolver is unused.
    let artifact = root / "artifact.ssz"
    writeDevEnvArtifact(artifact, DevEnvArtifact(projectRoot: root))
    let artifactBytes = readFile(artifact)
    writeFile(dir / "session.json", "existing session record")
    var refusal = ""
    try:
      discard runDevSessionSupervisor(DevSessionSupervisorConfig(
        outDir: root, artifactPath: artifact, projectRoot: root,
        artifactDigest: devEnvArtifactDigest(
          artifactBytes.toOpenArrayByte(0, artifactBytes.high)),
        publicCliPath: reproBinary()), nil)
    except IOError as err:
      refusal = err.msg
    check refusal.contains("session already has an owner")
    check refusal.contains("supervisor.lock")
    check readFile(dir / "session.json") == "existing session record"
    check readFile(readyPath) == original
    first.kill()
    discard first.waitForExit()
    removeFile(readyPath)
    let replacement = startProcess(reproBinary(), args = args,
      options = {poParentStreams})
    defer:
      if replacement.running(): replacement.kill()
      discard replacement.waitForExit()
      replacement.close()
    waitForHttpReady(readyPath, replacement)
    require fileExists(readyPath)
    check parseJson(readFile(readyPath))["pid"].getInt() == replacement.processID()
    replacement.kill()
    discard replacement.waitForExit()
    removeFile(readyPath)
    # A pre-upgrade owner can have a genuine live API without the new
    # supervisor lock. A real supervised helper stages precisely that
    # absence; the test process remains its live, recorded owner.
    let legacy = startProcess(reproBinary(), args = args & @[
      "--supervised", "--session-id", "legacy-without-owner-lock"],
      options = {poParentStreams})
    defer:
      if legacy.running(): legacy.kill()
      discard legacy.waitForExit()
      legacy.close()
    waitForHttpReady(readyPath, legacy)
    require fileExists(readyPath)
    let legacyBind = parseJson(readFile(readyPath))["httpBind"].getStr()
    writeFile(dir / "session.json", $(%*{
      "sessionId": "legacy-without-owner-lock", "status": "up",
      "mode": "up", "projectRoot": root,
      "supervisorPid": getCurrentProcessId(), "httpPid": legacy.processID(),
      "httpBind": legacyBind,
      # The helper's own token: the live API answers only with it.
      "httpTokenPath": parseJson(readFile(readyPath))["httpTokenPath"]}))
    var legacyRefusal = ""
    try:
      discard reusableDevSession(DevSessionSupervisorConfig(
        mode: dsmUp, outDir: root, projectRoot: root))
    except IOError as err:
      legacyRefusal = err.msg
    check legacyRefusal.contains("ownership lock")
    check legacyRefusal.contains("repro down")
    check legacy.running()
    check parseJson(readFile(readyPath))["httpBind"].getStr() == legacyBind
    let formerOwner =
      when defined(windows):
        startProcess(getEnv("COMSPEC", "cmd.exe"), args = @["/c", "exit", "0"],
          options = {poUsePath})
      else:
        startProcess("/bin/sh", args = @["-c", "exit 0"])
    let formerPid = formerOwner.processID()
    discard formerOwner.waitForExit()
    formerOwner.close()
    var legacyMetadata = parseJson(readFile(dir / "session.json"))
    legacyMetadata["supervisorPid"] = %formerPid
    for oldStatus in ["up", "down", "failed"]:
      legacyMetadata["status"] = %oldStatus
      writeFile(dir / "session.json", $legacyMetadata)
      var orphanRefusal = ""
      try:
        discard reusableDevSession(DevSessionSupervisorConfig(
          mode: dsmUp, outDir: root, projectRoot: root))
      except IOError as err:
        orphanRefusal = err.msg
      check orphanRefusal.contains("outlived its supervisor")
      check legacy.running()
      check parseJson(readFile(readyPath))["httpBind"].getStr() == legacyBind

  test "e2e_session_http_dies_with_owner_despite_idle_client":
    let dir = createTempDir("repro-http-parent-", "")
    defer: removeDir(dir)
    # A real parent process creates the real helper. Killing it exercises
    # reparenting, rather than asking the helper to simulate an owner loss.
    let owner = startProcess("python3", args = @["-c",
      "import os, subprocess, sys, time\n" &
      "p = subprocess.Popen([sys.argv[1], '__repro-dev-session-http', " &
      "'--session-dir', sys.argv[2], '--host', '127.0.0.1', '--port', '0', " &
      "'--parent-pid', str(os.getpid())])\n" &
      "print(p.pid, flush=True)\n" &
      "time.sleep(3600)\n", reproBinary(), dir], options = {poUsePath})
    let helperPid = parseInt(owner.outputStream.readLine())
    defer:
      if owner.running(): owner.kill()
      discard owner.waitForExit()
      owner.close()
      when defined(posix):
        discard execCmd("kill -KILL " & $helperPid & " 2>/dev/null")
      elif defined(windows):
        discard execCmd("taskkill /F /PID " & $helperPid & " >NUL 2>&1")
    let readyPath = dir / "http-ready.json"
    waitForHttpReady(readyPath, owner)
    require fileExists(readyPath)
    let httpBind = parseJson(readFile(readyPath))["httpBind"].getStr()
    let port = parseInt(httpBind[httpBind.rfind(':') + 1 .. ^1])
    let idle = newSocket()
    defer: idle.close()
    idle.connect("127.0.0.1", Port(port))
    idle.send("GET /status HTTP/1.1\r\n") # deliberately incomplete headers
    sleep(100)
    owner.kill()
    discard owner.waitForExit()
    requirePidGone(helperPid)
    requireControlApiGone(httpBind)
    check not fileExists(readyPath)

  test "e2e_supervisor_refuses_a_launch_without_its_activations_digest":
    # Development-Environments-And-Control-API §"Concurrent Activations Of
    # One Project", item 1: a supervisor reading the dev-env edge's SHARED
    # artifact must be handed the digest of the generation its activation
    # decoded. A launch that names an output directory and carries no digest
    # cannot be checked, so it is refused rather than read unchecked -- the
    # zero-filled field of a construction site that forgot it would
    # otherwise reopen the very window the digest closes.
    #
    # In-process, like the duplicate-owner case above, because the condition
    # is a launch configuration no CLI path produces any more: `repro up`
    # always passes the digest. The artifact, the directory and the
    # supervisor are real; nothing is started, so no resolver is needed.
    let root = createTempDir("repro-session-no-digest-", "")
    defer: removeDir(root)
    # The project lives apart from the output directory and the artifact,
    # so the check that the refusal names the project cannot be satisfied
    # by a message that names only the artifact's path.
    let project = root / "project"
    createDir(project)
    let artifact = root / "dev-env.rbde"
    writeDevEnvArtifact(artifact, DevEnvArtifact(projectRoot: project))
    let sessionDir = root / "session"
    var refusal = ""
    try:
      discard runDevSessionSupervisor(DevSessionSupervisorConfig(
        outDir: root, artifactPath: artifact, projectRoot: project,
        publicCliPath: reproBinary()), nil)
    except ValueError as err:
      refusal = err.msg
    checkpoint("refusal: " & refusal)
    check refusal.contains("without the digest")
    check refusal.contains("dev session for " & project & " ")
    # Refused before any session state exists.
    check not dirExists(sessionDir)
    # Control: the same launch WITH the digest of the file passes the check
    # and reaches ownership admission, where an existing owner record makes
    # it stop. Without this, a check that refused every launch would pass.
    createDir(sessionDir)
    writeFile(sessionDir / "session.json", "existing session record")
    let held = acquireSessionProcessLock(sessionDir / "supervisor.lock")
    defer: held.release()
    let bytes = readFile(artifact)
    var admitted = ""
    try:
      discard runDevSessionSupervisor(DevSessionSupervisorConfig(
        outDir: root, artifactPath: artifact, projectRoot: project,
        artifactDigest: devEnvArtifactDigest(
          bytes.toOpenArrayByte(0, bytes.high)),
        publicCliPath: reproBinary()), nil)
    except IOError as err:
      admitted = err.msg
    checkpoint("with digest: " & admitted)
    check admitted.contains("session already has an owner")
    check readFile(sessionDir / "session.json") == "existing session record"

  when isIoMonitorSupported:
    test "e2e_repro_up_down_supervises_real_services":
      let c = prepareCase("repro-m8-up-down")
      defer: removeDir(c.tempRoot)

      let upOutput = requireRepro(c, @["up", c.projectRoot, "--http=127.0.0.1:0"])
      check upOutput.contains("repro up: session")
      # The derived wait is the SUM of the declared service readiness
      # timeouts plus the margin, not their maximum: this fixture declares
      # 5000 ms for `db` and 5000 ms for `api`, which the supervisor waits
      # for one after the other. 15000 here would mean `max`, 20000 means
      # `sum`, and 10000 would mean the hardcoded constant came back.
      check upOutput.contains("waiting up to 20000 ms (derived: 10000 ms of " &
        "declared service readiness timeouts + 10000 ms margin")
      let metadata = waitForStatus(sessionMetadataPath(c.projectRoot), "up")
      let httpBindValue = metadata["httpBind"].getStr()
      let ready = parseJson(readFile(parentDir(sessionMetadataPath(c.projectRoot)) /
        "http-ready.json"))
      let httpPid = ready["pid"].getInt()
      check metadata{"httpPid"}.getInt() == httpPid
      check metadata["supervisorPid"].getInt() > 0
      let repeated = runRepro(c, @["up", c.projectRoot, "--http=127.0.0.1:0"])
      checkpoint("repeated up while the first session is live:\n" & repeated.output)
      check repeated.exitCode == 0
      let reused = upAnnouncement(repeated.output)
      check reused.sessionId == metadata["sessionId"].getStr()
      check reused.httpBind == httpBindValue
      let reusedState = parseJson(readFile(sessionMetadataPath(c.projectRoot)))
      check reusedState["supervisorPid"] == metadata["supervisorPid"]
      check reusedState["httpPid"].getInt() == httpPid
      check parseJson(readFile(parentDir(sessionMetadataPath(c.projectRoot)) /
        "http-ready.json"))["pid"].getInt() == httpPid
      let tokenPath = metadata["httpTokenPath"].getStr()
      let status = statusJson(httpBindValue, tokenPath)
      check status["status"].getStr() == "up"
      check status["services"].len == 2
      check status["services"][0]["name"].getStr() == "db"
      check status["services"][0]["ready"].getBool()
      check status["services"][1]["name"].getStr() == "api"
      check status["services"][1]["ready"].getBool()
      check status["resources"].anyIt(it["path"].getStr().endsWith("state") and
        it["status"].getStr() == "ready")
      let pids = status["services"].mapIt(it["pid"].getInt())
      check pids.allIt(it > 0)
      check pids.allIt(pidAlive(it))

      let upEvents = sseEvents(httpBindValue, tokenPath, waitMs = 250)
      let upKinds = eventKinds(upEvents)
      check upKinds.kindIndex("resources.reconciled") >= 0
      check upKinds.kindIndex("session.up") >= 0
      check upKinds.kindIndex("resources.reconciled") <
        upKinds.kindIndex("session.up")

      let downOutput = requireRepro(c, @["down", c.projectRoot])
      check downOutput.contains("repro down: session")
      let down = waitForStatus(sessionMetadataPath(c.projectRoot), "down")
      check down["stopOrder"].mapIt(it.getStr()) == @["api", "db"]
      check down["services"].mapIt(it["pid"].getInt()) == pids
      check down["services"].allIt(it["status"].getStr() == "stopped")
      for pid in pids:
        requirePidGone(pid)
      requirePidGone(httpPid)
      requireControlApiGone(httpBindValue)
      check not fileExists(parentDir(sessionMetadataPath(c.projectRoot)) /
        "http-ready.json")
      let order = readFile(c.projectRoot / "state" / "order.log")
      check order.find("db-start") < order.find("api-start")
      check order.find("api-stop") < order.find("db-stop")

    test "e2e_repro_dev_watch_and_service_events":
      let c = prepareCase("repro-m8-dev-watch", dev = true)
      defer: removeDir(c.tempRoot)

      # THE SUPERVISOR'S OUTPUT GOES TO A FILE, NOT A PIPE THIS TEST READS TO
      # EOF. ``repro dev`` spawns ``runquotad`` while it prepares the
      # environment, and a child started by ``osproc.startProcess`` keeps the
      # original pipe descriptor open beside its dup'd stdout. When the test
      # terminated a ``repro dev`` that had not come up, that ``runquotad``
      # was orphaned still holding the write end, so ``readAll`` never saw
      # EOF and the case sat idle until the runner killed it at 1800s. A file
      # is read to its current end and cannot wedge the case.
      let devLog = c.tempRoot / "repro-dev.log"
      let devArgs = @[
        "dev", c.projectRoot, "--foreground", "--http=127.0.0.1:0",
        "--debounce-ms=100"
      ]
      var devProcess =
        when defined(windows):
          startProcess("cmd.exe",
            args = @["/c", quoteShellCommand(@[c.reproBin] & devArgs) &
              " > " & quoteShell(devLog) & " 2>&1"],
            workingDir = c.repoRoot,
            env = c.envFor(),
            options = {poUsePath, poParentStreams})
        else:
          startProcess("/bin/sh",
            args = @["-c", "exec \"$0\" \"$@\" > " & q(devLog) & " 2>&1",
              c.reproBin] & devArgs,
            workingDir = c.repoRoot,
            env = c.envFor(),
            options = {poParentStreams})
      proc devOutput(): string =
        if fileExists(devLog): readFile(devLog) else: ""
      defer:
        try:
          if devProcess.running():
            devProcess.terminate()
            discard devProcess.waitForExit()
        except CatchableError:
          discard
        devProcess.close()

      # Up is reached after a COLD provider compile of the fixture (a fresh
      # temp project every run): measured at 173.7s on a loaded host, past the
      # 120s this wait used to allow, while the supervisor was compiling and
      # making progress. So the wait follows the supervisor: it ends when the
      # session is up, fails at once if the supervisor exits, and keeps a cap
      # only as the backstop for a supervisor that is alive and stuck.
      let metadataPath = sessionMetadataPath(c.projectRoot)
      var up: JsonNode = nil
      var waitedMs = 0
      const UpCapMs = 900_000
      while up.isNil:
        if not devProcess.running():
          checkpoint("dev process exited before the session came up:\n" &
            devOutput())
          raise newException(IOError,
            "repro dev exited before session status up")
        if fileExists(metadataPath):
          try:
            let node = parseJson(readFile(metadataPath))
            if node{"status"}.getStr() == "up":
              up = node
              break
          except CatchableError:
            discard # mid-rewrite; read it again on the next poll
        if waitedMs >= UpCapMs:
          checkpoint("dev process output before session became up:\n" &
            devOutput())
          # The original diagnostics, from one last bounded wait.
          up = waitForStatus(metadataPath, "up", timeoutMs = 100)
        sleep(100)
        waitedMs.inc(100)
      let httpBindValue = up["httpBind"].getStr()
      let tokenPath = up["httpTokenPath"].getStr()
      check statusJson(httpBindValue, tokenPath)["services"][0]["ready"].getBool()

      while not fileExists(c.projectRoot / "state" / "watch.log"):
        sleep(50)
      check readFile(c.projectRoot / "state" / "watch.log").contains("task:one")

      writeFile(c.projectRoot / "watch-source.txt", "two\n")
      # The second cycle starts after the first task's 2 s and re-evaluates the
      # recipe, so the wait follows the supervisor like the "up" wait above;
      # the cap is only the backstop for one alive and stuck.
      var sawTwo = false
      var waitedTwoMs = 0
      while devProcess.running() and waitedTwoMs < 300_000:
        if fileExists(c.projectRoot / "state" / "watch.log") and
            readFile(c.projectRoot / "state" / "watch.log").contains("task:two"):
          sawTwo = true
          break
        sleep(50)
        waitedTwoMs.inc(50)
      check sawTwo

      # ``task:two`` is written at the START of the second task, which then
      # sleeps; its ``watch.task.finished`` / ``watch.cycle.finished`` come
      # after. Read the stream once the second cycle has finished (or the
      # supervisor is gone, or the backstop passes), not at a fixed moment.
      var events = sseEvents(httpBindValue, tokenPath, waitMs = 750)
      var waitedFinishMs = 0
      while eventKinds(events).kindCount("watch.cycle.finished") < 2 and
          devProcess.running() and waitedFinishMs < 300_000:
        sleep(250)
        waitedFinishMs.inc(1000)
        events = sseEvents(httpBindValue, tokenPath, waitMs = 750)
      let sseKinds = eventKinds(events)
      check "service.ready" in sseKinds
      check "watch.filesystem.changed" in sseKinds
      check "watch.cycle.started" in sseKinds
      check "watch.task.finished" in sseKinds
      check "watch.cycle.finished" in sseKinds
      check sseKinds.kindCount("watch.cycle.started") >= 2
      check sseKinds.kindCount("watch.task.finished") >= 2
      check statusJson(httpBindValue, tokenPath)["watch"]["cycles"].getInt() >= 2

      discard requireRepro(c, @["down", c.projectRoot])
      let exitCode = devProcess.waitForExit()
      let output = devOutput()
      check exitCode == 0
      check output.contains("watch-task:one")
      check output.contains("watch-task:two")
      let terminalKinds = terminalEventKinds(output)
      for kind in ["service.ready", "watch.filesystem.changed",
          "watch.cycle.started", "watch.task.finished", "watch.cycle.finished"]:
        check kind in terminalKinds
        check kind in sseKinds
        check terminalKinds.kindCount(kind) == sseKinds.kindCount(kind)

    test "e2e_repro_up_waits_for_a_service_slower_than_ten_seconds":
      # THE HEADLINE GATE for
      # reprobuild-specs/issues/2026-10-04-repro-up-abandons-any-service-slower-than-ten-seconds.md.
      #
      # A service that declares 60000 ms and takes twelve seconds is a
      # healthy service by its own declaration, and the supervisor honours
      # that declaration. The parent used to wait a hardcoded 10000 ms and
      # then report `dev session metadata did not become queryable at
      # <port>` -- about a control API that was answering on that very
      # port -- with a non-zero exit, for a session that came up correctly.
      #
      # This is the ONE case here that spends real wall clock crossing the
      # old boundary, and it has to: the boundary was a wall-clock constant.
      let c = prepareCase("repro-m8-slow-ready", writeFixture =
        proc (dir: string) = writeReadinessFixture(dir, sleepSeconds = 12,
          readinessTimeoutMs = 60000))
      defer:
        reapSession(c.projectRoot)
        removeDir(c.tempRoot)

      let res = runRepro(c, @["up", c.projectRoot, "--http=127.0.0.1:0"])
      checkpoint("repro up output:\n" & res.output)
      check res.exitCode == 0
      check res.output.contains("repro up: session")
      check res.output.contains(" up http://")
      # The service really did take longer than the old ten-second
      # ceiling -- measured from the session's own event log, not from the
      # test's clock -- and `repro up` returned 0 anyway.
      let starting = eventTimes(c.projectRoot, "service.starting")
      let ready = eventTimes(c.projectRoot, "service.ready")
      check starting.len == 1
      check ready.len == 1
      let readinessMs = (ready[0] - starting[0]).inMilliseconds.int
      checkpoint("service took " & $readinessMs & " ms to become ready")
      check readinessMs > 11_000
      # ...and the budget it held itself to was derived from what the
      # service declared: 60000 ms declared + 10000 ms margin.
      check res.output.contains("waiting up to 70000 ms (derived: 60000 ms " &
        "of declared service readiness timeouts + 10000 ms margin")
      # Neither of the two messages the parent's wait can end in today. The
      # pre-fix "did not become queryable" text no longer exists anywhere in
      # the tree, so asserting its absence could not fail; these can.
      check not res.output.contains("is still starting")
      check not res.output.contains("dev session cannot start")

      let metadata = waitForStatus(sessionMetadataPath(c.projectRoot), "up")
      check metadata["services"][0]["ready"].getBool()
      check metadata{"failure"}.getStr() == ""
      # Teardown, deliberately NOT asserted: `repro down` has its own
      # hardcoded ten-second wait -- the same defect class, out of this
      # change's scope -- and these cases are about `up`. The
      # `reapSession` in the defer is what guarantees no leak.
      discard runRepro(c, @["down", c.projectRoot])

    test "e2e_repro_up_ready_timeout_overrides_the_derived_wait":
      # `--ready-timeout` LARGER than the derived value. The flag has to
      # reach `waitForDevSessionReady` and replace the budget, not merely
      # parse: the announcement names the number the parent is holding
      # itself to and where it came from, so a flag that parsed and was
      # dropped would still print the derived 12000 ms here.
      let c = prepareCase("repro-m8-ready-timeout-high", writeFixture =
        proc (dir: string) = writeReadinessFixture(dir, sleepSeconds = 0,
          readinessTimeoutMs = 2000))
      defer:
        reapSession(c.projectRoot)
        removeDir(c.tempRoot)

      let res = runRepro(c, @["up", c.projectRoot, "--http=127.0.0.1:0",
        "--ready-timeout=90000"])
      checkpoint("repro up output:\n" & res.output)
      check res.exitCode == 0
      check res.output.contains("waiting up to 90000 ms (--ready-timeout; " &
        "the declared service readiness timeouts would derive 12000 ms)")
      check res.output.contains("repro up: session")
      # Teardown, deliberately NOT asserted: `repro down` has its own
      # hardcoded ten-second wait -- the same defect class, out of this
      # change's scope -- and these cases are about `up`. The
      # `reapSession` in the defer is what guarantees no leak.
      discard runRepro(c, @["down", c.projectRoot])

    test "e2e_repro_up_ready_timeout_below_the_declared_wait_is_the_users":
      # `--ready-timeout` SMALLER than what the service declares. It is
      # honoured -- the caller is describing their own patience, not making
      # a claim about the service -- and the diagnostic says so: the wait
      # that expired was theirs, and the declared timeouts would have
      # allowed 70000 ms. The exit code is the "still starting" code, not
      # the failure code, because the session is alive and comes up a
      # moment later -- which `repro down` then proves by stopping it.
      let c = prepareCase("repro-m8-ready-timeout-low", writeFixture =
        proc (dir: string) = writeReadinessFixture(dir, sleepSeconds = 3,
          readinessTimeoutMs = 60000))
      defer:
        reapSession(c.projectRoot)
        removeDir(c.tempRoot)

      let res = runRepro(c, @["up", c.projectRoot, "--http=127.0.0.1:0",
        "--ready-timeout=800"])
      checkpoint("repro up output:\n" & res.output)
      check res.exitCode == 75
      check res.output.contains("is still starting")
      check res.output.contains("that wait was 800 ms (--ready-timeout; " &
        "the declared service readiness timeouts would derive 70000 ms)")
      check res.output.contains("events.jsonl")
      check res.output.contains("the session was left running")
      # It gave up when the USER said, not when the service said: the
      # wait it reports is the 800 ms it was given, not the 70000 ms the
      # service's declaration would have allowed.
      checkpoint("reported wait: " & $reportedWaitMs(res.output) & " ms")
      check reportedWaitMs(res.output) >= 800
      check reportedWaitMs(res.output) < 5_000

      # The session was left running, as the message claims, and comes up
      # on its own.
      let metadata = waitForStatus(sessionMetadataPath(c.projectRoot), "up",
        timeoutMs = 120000)
      check metadata["services"][0]["ready"].getBool()
      # Teardown, deliberately NOT asserted: `repro down` has its own
      # hardcoded ten-second wait -- the same defect class, out of this
      # change's scope -- and these cases are about `up`. The
      # `reapSession` in the defer is what guarantees no leak.
      discard runRepro(c, @["down", c.projectRoot])

    test "e2e_repro_up_fails_fast_when_a_service_cannot_become_ready":
      # The opposite direction, and the regression this fix must not cause:
      # a service that genuinely never becomes ready still FAILS, still
      # exits non-zero, and fails on the supervisor's terminal event rather
      # than on the parent's clock -- so the bound is the service's own
      # declared 2000 ms, not the 12000 ms the parent was willing to wait.
      let c = prepareCase("repro-m8-never-ready", writeFixture =
        proc (dir: string) = writeReadinessFixture(dir, sleepSeconds = 0,
          readinessTimeoutMs = 2000, everReady = false))
      defer:
        reapSession(c.projectRoot)
        removeDir(c.tempRoot)

      let res = runRepro(c, @["up", c.projectRoot, "--http=127.0.0.1:0"])
      checkpoint("repro up output:\n" & res.output)
      check res.exitCode == 1
      check res.output.contains("dev session cannot start")
      check res.output.contains("service slow")
      check res.output.contains("events.jsonl")
      check not res.output.contains("is still starting")
      # Bounded by the DECLARED timeout plus startup overhead, and well
      # inside the 12000 ms budget the parent was willing to wait: the
      # failure arrived on the supervisor's terminal event, not on the
      # clock.
      check res.output.contains("of the 12000 ms allowed")
      checkpoint("reported wait: " & $reportedWaitMs(res.output) & " ms")
      check reportedWaitMs(res.output) >= 0
      check reportedWaitMs(res.output) < 11_000

      let failed = waitForStatus(sessionMetadataPath(c.projectRoot), "failed")
      check failed{"failure"}.getStr().contains("service slow")
      let kinds = readFile(sessionMetadataPath(c.projectRoot).parentDir /
        "events.jsonl").splitLines().filterIt(it.len > 0).mapIt(
        parseJson(it){"kind"}.getStr())
      check "service.failed" in kinds
      check "session.up" notin kinds

    test "e2e_repro_up_reports_a_supervisor_that_died_on_launch":
      # reprobuild-pm issue
      # 2026-11-11-repro-up-cannot-see-a-supervisor-launch-that-died. The
      # supervisor is detached through a shell whose last token is `&`, so
      # the shell's exit code is 0 whether the supervisor lives or dies. A
      # supervisor that died in its first millisecond used to be waited on
      # for the whole control-API phase and then reported as STILL
      # STARTING, exit 75 -- the code that tells a caller to keep waiting
      # -- while the reason sat in `supervisor.log`, named only as a place
      # to look. A launch that produced no running supervisor is a failure
      # to start: exit 1, promptly, quoting what the supervisor wrote.
      #
      # THE DEATH IS REAL, staged with no fake: a real control-API helper
      # (`__repro-dev-session-http`, the same binary the supervisor would
      # spawn), started without `--supervised`, holds the session's
      # `supervisor.lock` and `http.lock` -- an unsupervised helper takes
      # both. The supervisor that `repro up` launches refuses at its
      # ownership lock ("session already has an owner") and exits 1 before
      # it writes any session record. The helper publishes an
      # `http-ready.json` with no session id, which the parent rightly
      # does not accept as its launch's, so without a liveness witness the
      # parent has nothing to go on but the clock.
      #
      # The fixture declares 2000 ms, so the derived budget is 12000 ms --
      # under the 30000 ms control-API phase. Before the fix this case
      # waited all 12000 ms and exited 75 with "is still starting".
      let c = prepareCase("repro-m8-dead-launch", writeFixture =
        proc (dir: string) = writeReadinessFixture(dir, sleepSeconds = 0,
          readinessTimeoutMs = 2000))
      let sessionDir = c.projectRoot / ".repro" / "dev-env" / "default" /
        "session"
      createDir(sessionDir)
      # A previous launch's output. The log is opened for APPEND, so the
      # diagnostic must quote only what THIS launch wrote.
      const previousLaunchLine = "previous launch: an unrelated old line"
      writeFile(sessionDir / "supervisor.log", previousLaunchLine & "\n")
      let holder = startProcess(reproBinary(), args = @[
        "__repro-dev-session-http", "--session-dir", sessionDir,
        "--host", "127.0.0.1", "--port", "0",
        "--parent-pid", $getCurrentProcessId()],
        options = {poParentStreams})
      defer:
        if holder.running(): holder.kill()
        discard holder.waitForExit()
        holder.close()
        reapSession(c.projectRoot)
        removeDir(c.tempRoot)
      waitForHttpReady(sessionDir / "http-ready.json", holder)
      # POSITIVE CONTROL: the holder is alive and published a bind that is
      # not any launch's, so the supervisor's refusal below is caused by the
      # held lock and the parent cannot have been satisfied by the file.
      require holder.running()
      require fileExists(sessionDir / "http-ready.json")
      check parseJson(readFile(sessionDir / "http-ready.json")){
        "sessionId"}.getStr() == ""

      let res = runRepro(c, @["up", c.projectRoot, "--http=127.0.0.1:0"])
      checkpoint("repro up output:\n" & res.output)
      check res.exitCode == 1
      check res.output.contains("dev session cannot start")
      check res.output.contains("its supervisor (pid ")
      check res.output.contains("exited before its control API published")
      check not res.output.contains("is still starting")
      # The supervisor's own words, quoted from its log -- and only this
      # launch's.
      check res.output.contains("session already has an owner")
      check res.output.contains("supervisor.lock")
      check res.output.contains(sessionDir / "supervisor.log")
      check not res.output.contains(previousLaunchLine)
      # Within a few polls of the death, not at the end of the budget.
      check res.output.contains("of the 12000 ms allowed")
      checkpoint("reported wait: " & $reportedWaitMs(res.output) & " ms")
      check reportedWaitMs(res.output) >= 0
      check reportedWaitMs(res.output) < 6_000
      # The dead launch wrote no session record, and the holder it collided
      # with is untouched.
      check not fileExists(sessionMetadataPath(c.projectRoot))
      check holder.running()

    when defined(linux):
      test "e2e_repro_up_reports_a_supervisor_that_died_after_its_control_api":
        # The second phase of the same defect. Once the control API has
        # published its bind, a supervisor killed before `session.up` takes
        # its control-API child with it (that child exits with its owner),
        # so every status poll fails -- and the parent used to report that
        # as "still starting", exit 75, at the end of the budget. The
        # supervisor is gone, nothing will publish `up` for this launch,
        # and the answer is exit 1 when the death is seen.
        #
        # Staged with a real SIGKILL on the real supervisor, read from the
        # real `session.json` while its one service is still sleeping
        # through a 30 s startup. `--ready-timeout=20000` bounds the
        # unfixed direction, which waited all of it. Linux only because the
        # pid is checked against `/proc` before it is signalled
        # (`belongsToSession`).
        let c = prepareCase("repro-m8-dead-after-api", writeFixture =
          proc (dir: string) = writeReadinessFixture(dir, sleepSeconds = 30,
            readinessTimeoutMs = 60000))
        defer:
          reapSession(c.projectRoot)
          # When the body fails while `up` is still preparing the dev env,
          # the terminated `up`'s monitored provider compile can still be
          # finalizing its fs-snoop fragments under `provider-work/home/tmp`
          # (run 56: a capture written ~0.2 s after teardown began), and a
          # bare `removeDir` then raises ENOTEMPTY over the body's own
          # failure.
          removeDirEventually(c.tempRoot)
        let up = startProcess(c.reproBin,
          args = @["up", c.projectRoot, "--http=127.0.0.1:0",
            "--ready-timeout=20000"],
          workingDir = c.repoRoot, env = c.envFor(),
          options = {poStdErrToStdOut})
        # Read `up`'s output from the start: dev-env progress can fill the
        # pipe before `session.json` exists, and a blocked `repro up` never
        # writes the status the wait below is for.
        let drain = startOutputDrain(up)
        defer:
          if up.running():
            up.terminate()
            discard up.waitForExit()
          discard drain.collect()
          up.close()
        # `session.json` is written by the supervisor, which `up` launches
        # only after preparing the dev env: a project-interface compile and a
        # monitored provider compile. That preparation is not what this case
        # measures -- the asserted wait is the `reportedWaitMs` `up` reports
        # for its own readiness phase -- and on a loaded host it outlasts any
        # fixed budget (run 56, load ~200: 58 s for the interface, the
        # provider compile still running at the 120 s this case used to
        # allow). So wait for as long as `up` is still working, and report an
        # `up` that exits before any session exists with its own output.
        let metadataPath = sessionMetadataPath(c.projectRoot)
        var preparedWaitMs = 0
        while not fileExists(metadataPath) and up.running() and
            preparedWaitMs < 900_000:
          sleep(100)
          preparedWaitMs += 100
        checkpoint("waited " & $preparedWaitMs & " ms for session.json")
        if not fileExists(metadataPath) and not up.running():
          let earlyExit = up.waitForExit()
          checkpoint("repro up exited " & $earlyExit &
            " before writing session.json:\n" & drain.collect())
        require fileExists(metadataPath)
        discard waitForStatus(metadataPath, "starting")
        let sessionDir = metadataPath.parentDir
        # Wait for the control API AND the service, so the kill lands in
        # phase two, while the session is genuinely still coming up.
        let orderLog = c.projectRoot / "state" / "order.log"
        for _ in 0 ..< 1200:
          if fileExists(sessionDir / "http-ready.json") and
              fileExists(orderLog): break
          sleep(50)
        require fileExists(sessionDir / "http-ready.json")
        require fileExists(orderLog)
        let starting = parseJson(readFile(sessionMetadataPath(c.projectRoot)))
        check starting{"status"}.getStr() == "starting"
        let supervisorPid = starting{"supervisorPid"}.getInt()
        require supervisorPid > 0
        require belongsToSession(supervisorPid, c.projectRoot)
        discard runShell(shellCommand(@["kill", "-KILL", $supervisorPid]))
        let exitCode = up.waitForExit()
        let output = drain.collect()
        checkpoint("repro up output:\n" & output)
        check exitCode == 1
        check output.contains("dev session cannot start")
        check output.contains("its supervisor (pid " & $supervisorPid & ")")
        check output.contains("exited before the session reported " &
          "`session.up`")
        check not output.contains("is still starting")
        check reportedWaitMs(output) >= 0
        check reportedWaitMs(output) < 18_000
        # The killed supervisor could not stop its service; the deferred
        # `reapSession` kills it by the pid `session.json` recorded.

    test "e2e_readiness_child_exit_reports_exit_status_and_reaps_started_services":
      for exitCode in [0, 69]:
        # Real HTTP readiness against a closed port, and real early exits. A
        # ready sibling makes startup-failure cleanup observable too.
        let c = prepareCase("repro-readiness-exit", writeFixture =
          proc (dir: string) =
            writeUpDownFixture(dir)
            writeExecutable(dir / "scripts" / "die.sh",
              "#!/bin/sh\nsleep 1\nexit " & $exitCode & "\n")
            var dying = parseJson(serviceJson(@["sh", "scripts/die.sh"], "",
              dependsOn = @["db"], readinessTimeoutMs = 15000))
            dying["readiness"] = %*{"kind": "httpGet",
              "url": "http://127.0.0.1:" & $closedLoopbackPort(),
              "timeoutMs": 15000}
            writeFile(dir / "reprobuild.nim", providerText([
              (name: "db", metadata: serviceJson(@["sh", "scripts/db.sh"],
                "state/db.ready")),
              (name: "dying", metadata: $dying)])))
        defer:
          reapSession(c.projectRoot)
          removeDir(c.tempRoot)
        let res = runRepro(c, @["up", c.projectRoot, "--http=127.0.0.1:0"])
        checkpoint(res.output)
        check res.exitCode == 1
        check res.output.contains("exitCode=" & $exitCode)
        check reportedWaitMs(res.output) >= 0
        check reportedWaitMs(res.output) < 10000
        let failed = waitForStatus(sessionMetadataPath(c.projectRoot), "failed")
        check failed{"failure"}.getStr().contains("exitCode=" & $exitCode)
        let events = readFile(sessionMetadataPath(c.projectRoot).parentDir /
          "events.jsonl").splitLines().filterIt(it.len > 0).mapIt(parseJson(it))
        check events.anyIt(it{"kind"}.getStr() == "service.exited" and
          it{"service"}.getStr() == "dying" and
          it{"detail"}.getStr().contains("exitCode=" & $exitCode))
        check events.anyIt(it{"kind"}.getStr() == "service.failed")
        check not events.anyIt(it{"kind"}.getStr() == "session.up")
        # Failure remains terminal while cleanup releases every owned child.
        var cleanupWait = 0
        while failed["services"].anyIt(pidAlive(it{"pid"}.getInt())) and
            cleanupWait < 10000:
          sleep(50)
          cleanupWait += 50
        let cleaned = parseJson(readFile(sessionMetadataPath(c.projectRoot)))
        check cleaned{"status"}.getStr() == "failed"
        check cleaned["services"].allIt(not pidAlive(it{"pid"}.getInt()))

    test "e2e_a_previous_runs_marker_does_not_make_a_restarted_service_ready":
      # A `fileExists` marker is evidence about the start that wrote it. The
      # service here leaves its marker behind when it stops, as any service
      # killed before its cleanup does, and on its second start it writes
      # the marker only once the test releases it.
      let c = prepareCase("repro-stale-marker", writeFixture =
        proc (dir: string) =
          createDir(dir)
          writeExecutable(dir / "scripts" / "gated.sh",
            "#!/bin/sh\n" &
              "mkdir -p state\n" &
              "trap 'exit 0' TERM INT\n" &
              "while [ ! -f state/release ]; do sleep 0.05; done\n" &
              "echo ready > state/gated.ready\n" &
              "while :; do sleep 1; done\n")
          writeFile(dir / "reprobuild.nim", providerText([
            (name: "gated", metadata: serviceJson(@["sh", "scripts/gated.sh"],
              "state/gated.ready", readinessTimeoutMs = 600_000))])))
      defer:
        reapSession(c.projectRoot)
        removeDir(c.tempRoot)
      let marker = c.projectRoot / "state" / "gated.ready"
      let release = c.projectRoot / "state" / "release"
      let eventsPath = sessionMetadataPath(c.projectRoot).parentDir /
        "events.jsonl"
      createDir(release.parentDir)
      writeFile(release, "")
      discard requireRepro(c, @["up", c.projectRoot, "--http=127.0.0.1:0"])
      discard requireRepro(c, @["down", c.projectRoot])
      discard waitForStatus(sessionMetadataPath(c.projectRoot), "down")
      # The precondition the case is about: the stopped run left its marker.
      require fileExists(marker)
      removeFile(release)
      if fileExists(eventsPath): removeFile(eventsPath)

      # The parent's own short budget returns while the service still waits.
      let second = runRepro(c, @["up", c.projectRoot, "--http=127.0.0.1:0",
        "--ready-timeout=2000"])
      checkpoint(second.output)
      check second.exitCode == 75
      let starting = parseJson(readFile(sessionMetadataPath(c.projectRoot)))
      check starting{"status"}.getStr() == "starting"
      check not starting["services"][0]["ready"].getBool()
      check not readFile(eventsPath).contains("service.ready")

      # Rewriting the marker in place is evidence from this start.
      writeFile(release, "")
      let up = waitForStatus(sessionMetadataPath(c.projectRoot), "up",
        timeoutMs = 60_000)
      check up["services"][0]["ready"].getBool()
      check readFile(eventsPath).contains("service.ready")

    test "e2e_a_readiness_timeout_names_a_marker_left_by_an_earlier_run":
      # A marker nothing rewrites never completes readiness, and the failure
      # says so: "timed out" beside a file that visibly exists would send
      # the reader looking in the wrong place.
      let c = prepareCase("repro-stale-marker-timeout", writeFixture =
        proc (dir: string) =
          writeReadinessFixture(dir, sleepSeconds = 0,
            readinessTimeoutMs = 1000, everReady = false)
          createDir(dir / "state")
          writeFile(dir / "state" / "slow.ready", "left by an earlier run\n"))
      defer:
        reapSession(c.projectRoot)
        removeDir(c.tempRoot)
      let res = runRepro(c, @["up", c.projectRoot, "--http=127.0.0.1:0"])
      checkpoint(res.output)
      check res.exitCode == 1
      let failed = waitForStatus(sessionMetadataPath(c.projectRoot), "failed")
      check failed{"failure"}.getStr().contains("service readiness timed out")
      check failed{"failure"}.getStr().contains("slow.ready")
      check failed{"failure"}.getStr().contains("before this start")
      # Ignored, never deleted: the declared path may be the user's data.
      check readFile(c.projectRoot / "state" / "slow.ready") ==
        "left by an earlier run\n"

    test "e2e_down_cancels_file_readiness_without_publishing_up_or_failure":
      for mode in ["up", "dev"]:
        let c = prepareCase("repro-readiness-cancel", writeFixture =
          proc (dir: string) =
            writeReadinessFixture(dir, sleepSeconds = 0,
              readinessTimeoutMs = 15000, everReady = false)
            writeExecutable(dir / "scripts" / "task.sh",
              "#!/bin/sh\ntouch state/task.ran\n")
            writeExecutable(dir / "scripts" / "later.sh",
              "#!/bin/sh\ntouch state/later.started state/later.ready\n" &
              "while :; do sleep 1; done\n")
            writeFile(dir / "reprobuild.nim", providerText([
              (name: "slow", metadata: serviceJson(@["sh", "scripts/slow.sh"],
                "state/slow.ready", readinessTimeoutMs = 15000)),
              (name: "later", metadata: serviceJson(@["sh", "scripts/later.sh"],
                "state/later.ready", dependsOn = @["slow"]))],
              taskCommand = "sh scripts/task.sh")))
        defer:
          reapSession(c.projectRoot)
          removeDir(c.tempRoot)
        # The explicit parent budget returns while its supervisor is starting.
        let up = runRepro(c, @[mode, c.projectRoot, "--http=127.0.0.1:0",
          "--ready-timeout=500"])
        check up.exitCode == 75
        let starting = waitForStatus(sessionMetadataPath(c.projectRoot), "starting")
        check starting["services"].len == 1
        let down = runRepro(c, @["down", c.projectRoot, "--force",
          "--stop-timeout=5000"])
        checkpoint(down.output)
        check down.exitCode == 0
        let stopped = waitForStatus(sessionMetadataPath(c.projectRoot), "down")
        check stopped["services"].allIt(not pidAlive(it{"pid"}.getInt()))
        let events = readFile(sessionMetadataPath(c.projectRoot).parentDir /
          "events.jsonl")
        check not events.contains("session.up")
        check not events.contains("service.failed")

        check not fileExists(c.projectRoot / "state" / "task.ran")
        check not fileExists(c.projectRoot / "state" / "later.started")

    test "e2e_down_cancels_http_readiness_when_the_peer_never_answers":
      # The actual service accepts the probe but never responds. This is a
      # real stalled HTTP peer, not a substituted readiness implementation.
      let c = prepareCase("repro-readiness-stalled-http", writeFixture =
        proc (dir: string) = writeHttpReadinessFixture(dir,
          replyDelaySeconds = -1))
      defer:
        reapSession(c.projectRoot)
        removeDir(c.tempRoot)
      let up = runRepro(c, @["up", c.projectRoot, "--http=127.0.0.1:0",
        "--ready-timeout=500"])
      check up.exitCode == 75
      var waited = 0
      while not fileExists(c.projectRoot / "state" / "probed") and waited < 5000:
        sleep(50)
        waited += 50
      require fileExists(c.projectRoot / "state" / "probed")
      let down = runRepro(c, @["down", c.projectRoot, "--force",
        "--stop-timeout=5000"])
      checkpoint(down.output)
      check down.exitCode == 0
      let stopped = waitForStatus(sessionMetadataPath(c.projectRoot), "down")
      check stopped["services"].allIt(not pidAlive(it{"pid"}.getInt()))
      let events = readFile(sessionMetadataPath(c.projectRoot).parentDir /
        "events.jsonl")
      check not events.contains("session.up")
      check not events.contains("service.failed")

    test "e2e_http_readiness_keeps_a_slow_valid_response_in_flight":
      let c = prepareCase("repro-readiness-slow-http", writeFixture =
        proc (dir: string) = writeHttpReadinessFixture(dir,
          replyDelaySeconds = 2))
      defer:
        reapSession(c.projectRoot)
        removeDir(c.tempRoot)
      let up = runRepro(c, @["up", c.projectRoot, "--http=127.0.0.1:0"])
      checkpoint(up.output)
      check up.exitCode == 0
      let ready = waitForStatus(sessionMetadataPath(c.projectRoot), "up")
      check ready["services"][0]["ready"].getBool()
      let started = eventTimes(c.projectRoot, "service.starting")
      let finished = eventTimes(c.projectRoot, "service.ready")
      require started.len == 1
      require finished.len == 1
      check (finished[0] - started[0]).inMilliseconds >= 2000
      let down = runRepro(c, @["down", c.projectRoot])
      checkpoint(down.output)
      check down.exitCode == 0

    test "e2e_child_exit_interrupts_an_http_response_held_open_by_a_peer":
      var peer: StatuslessPeer
      let c = prepareCase("repro-readiness-exit-in-http", writeFixture =
        proc (dir: string) =
          createDir(dir / "scripts")
          peer = startStalledPeer(dir / "state" / "probed")
          writeExecutable(dir / "scripts" / "die.sh",
            "#!/bin/sh\nwhile [ ! -f state/probed ]; do sleep 0.05; done\n" &
            "sleep 1\nexit 69\n")
          var metadata = parseJson(serviceJson(@["sh", "scripts/die.sh"], "",
            readinessTimeoutMs = 15000))
          metadata["readiness"] = %*{"kind": "httpGet",
            "url": peer.httpBind, "timeoutMs": 15000}
          writeFile(dir / "reprobuild.nim", providerText([
            (name: "dying", metadata: $metadata)])))
      defer:
        peer.stop()
        reapSession(c.projectRoot)
        removeDir(c.tempRoot)
      let up = runRepro(c, @["up", c.projectRoot, "--http=127.0.0.1:0"])
      checkpoint(up.output)
      check up.exitCode == 1
      check up.output.contains("exitCode=69")
      check reportedWaitMs(up.output) >= 0
      check reportedWaitMs(up.output) < 10000
      check fileExists(c.projectRoot / "state" / "probed")
      check peer.process.running()
      let failed = waitForStatus(sessionMetadataPath(c.projectRoot), "failed")
      check failed{"failure"}.getStr().contains("exitCode=69")
      check failed["services"].allIt(not pidAlive(it{"pid"}.getInt()))

    test "e2e_zero_readiness_budget_still_checks_an_immediate_probe":
      # A zero budget still probes once. `none` is satisfied by that probe.
      # The `fileExists` marker was written before the start and the service
      # never writes it again, so the same single probe must refuse it.
      for readinessKind in ["none", "fileExists"]:
        let c = prepareCase("repro-readiness-zero", writeFixture =
          proc (dir: string) =
            writeReadinessFixture(dir, sleepSeconds = 0,
              readinessTimeoutMs = 0, everReady = false)
            createDir(dir / "state")
            writeFile(dir / "state" / "slow.ready", "already ready\n")
            var metadata = parseJson(serviceJson(@["sh", "scripts/slow.sh"],
              "state/slow.ready", readinessTimeoutMs = 0))
            metadata["readiness"]["kind"] = %readinessKind
            writeFile(dir / "reprobuild.nim", providerText([
              (name: "slow", metadata: $metadata)])))
        defer:
          reapSession(c.projectRoot)
          removeDir(c.tempRoot)
        let up = runRepro(c, @["up", c.projectRoot, "--http=127.0.0.1:0"])
        checkpoint(up.output)
        if readinessKind == "none":
          check up.exitCode == 0
          let ready = waitForStatus(sessionMetadataPath(c.projectRoot), "up")
          check ready["services"][0]["ready"].getBool()
          check runRepro(c, @["down", c.projectRoot]).exitCode == 0
        else:
          check up.exitCode == 1
          let failed = waitForStatus(sessionMetadataPath(c.projectRoot),
            "failed")
          check failed{"failure"}.getStr().contains("before this start")

    test "e2e_repro_dev_session_flags_are_refused_when_they_cannot_act":
      # The unknown-flag refusal is not weakened by the new flag, and the
      # new flag is refused everywhere it could not take effect. Each of
      # these parses argv and raises before any dev-env work, so the case
      # costs nothing beyond process starts.
      let c = prepareCase("repro-m8-flag-refusals")
      defer: removeDir(c.tempRoot)

      # A flag the command line does not declare is a usage error (exit
      # 2), reported by the parser generated from repro's description.
      let unknown = runRepro(c, @["up", c.projectRoot, "--nope"])
      check unknown.exitCode == 2
      check unknown.output.contains("unknown flag '--nope' for 'repro up'")

      let unknownDev = runRepro(c, @["dev", c.projectRoot, "--nope=1"])
      check unknownDev.exitCode == 2
      check unknownDev.output.contains("unknown flag '--nope' for 'repro dev'")

      # `down` does not wait for readiness, so accepting `--ready-timeout`
      # there would be a flag that parses and does nothing: `down` does not
      # declare it.
      let onDown = runRepro(c, @["down", c.projectRoot,
        "--ready-timeout=5000"])
      check onDown.exitCode == 2
      check onDown.output.contains(
        "unknown flag '--ready-timeout' for 'repro down'")

      # Same rule for `--foreground`: a foreground session IS the
      # supervisor, so there is no parent wait to bound.
      let withForeground = runRepro(c, @["up", c.projectRoot, "--foreground",
        "--ready-timeout=5000"])
      check withForeground.exitCode == 1
      check withForeground.output.contains(
        "--ready-timeout has no effect with --foreground")

      let nonPositive = runRepro(c, @["up", c.projectRoot,
        "--ready-timeout=0"])
      check nonPositive.exitCode == 1
      check nonPositive.output.contains(
        "--ready-timeout must be a positive number of milliseconds")

    test "e2e_repro_up_after_down_reports_the_live_control_api":
      # B1. `up`, `down`, `up` in ONE directory. The second `up` used to
      # exit 0 while printing the FIRST session's control-API address, which
      # had closed when that session stopped: `http-ready.json` is never
      # invalidated, so the parent's phase-1 read and the new supervisor's
      # own `waitForReadyFile` both took the dead bind on their first check,
      # and the `session.json` fallback then supplied an `up` status to go
      # with it. Exit 0 is the contract's "a script may now use these
      # services" (`DevSessionStillStartingExitCode`), so this was the
      # loudest possible failure reported as the quietest success.
      #
      # The assertion that matters is the CONNECT. Comparing the printed
      # address against the recorded one cannot fail here -- they are the
      # same string, both wrong -- so this case opens a socket to the
      # address `repro up` printed and asks the thing that answers which
      # session it is serving.
      let c = prepareCase("repro-m8-up-down-up", writeFixture =
        proc (dir: string) = writeReadinessFixture(dir, sleepSeconds = 0,
          readinessTimeoutMs = 5000))
      defer:
        stopAndReap(c.projectRoot)
        removeDir(c.tempRoot)

      let first = runRepro(c, @["up", c.projectRoot, "--http=127.0.0.1:0"])
      checkpoint("first up:\n" & first.output)
      check first.exitCode == 0
      let firstUp = upAnnouncement(first.output)
      check firstUp.sessionId.len > 0
      let readyPath = parentDir(sessionMetadataPath(c.projectRoot)) / "http-ready.json"
      let firstPid = parseJson(readFile(readyPath))["pid"].getInt()
      let firstDown = runRepro(c, @["down", c.projectRoot])
      checkpoint("down:\n" & firstDown.output)
      check firstDown.exitCode == 0
      requirePidGone(firstPid)
      requireControlApiGone(firstUp.httpBind)
      check not fileExists(readyPath)

      let second = runRepro(c, @["up", c.projectRoot, "--http=127.0.0.1:0"])
      checkpoint("second up:\n" & second.output)
      check second.exitCode == 0
      let secondUp = upAnnouncement(second.output)
      let secondPid = parseJson(readFile(readyPath))["pid"].getInt()
      check secondUp.sessionId.len > 0
      check secondUp.status == "up"
      check secondUp.sessionId != firstUp.sessionId
      # The address printed beside `up` has to be the session's own live
      # control API.
      let live = liveStatusAt(secondUp.httpBind,
        parseJson(readFile(readyPath))["httpTokenPath"].getStr())
      checkpoint("printed bind: " & secondUp.httpBind)
      check not live.isNil
      if not live.isNil:
        check live{"status"}.getStr() == "up"
        check live{"sessionId"}.getStr() == secondUp.sessionId
      let secondDown = runRepro(c, @["down", c.projectRoot])
      check secondDown.exitCode == 0
      requirePidGone(secondPid)
      requireControlApiGone(secondUp.httpBind)
      check not fileExists(readyPath)

    test "e2e_repro_up_does_not_report_a_stale_sessions_identity":
      # B1, second scenario: a session directory left claiming `up` by a
      # session that is gone -- a supervisor killed, a host rebooted, a
      # `repro down` that never completed. `repro up` used to read that file
      # through its fallback, find `"status": "up"`, and exit 0 announcing
      # the DEAD session's id and port while the session it had actually
      # just launched came up elsewhere under a different id. The caller
      # then had a success, an id and an address, and all three described
      # something that no longer existed.
      #
      # Staged by writing the two leftover files by hand, which is what
      # makes this deterministic rather than a kill-at-the-right-moment
      # race: both files are exactly what the previous session would have
      # left, and the port named in them is a real loopback port that is
      # really closed.
      let c = prepareCase("repro-m8-stale-session-dir", writeFixture =
        proc (dir: string) = writeReadinessFixture(dir, sleepSeconds = 0,
          readinessTimeoutMs = 5000))
      defer:
        stopAndReap(c.projectRoot)
        removeDir(c.tempRoot)

      let sessionDir = c.projectRoot / ".repro" / "dev-env" / "default" /
        "session"
      createDir(sessionDir)
      const staleId = "dev-session-stale-000000-0"
      let staleBind = "http://127.0.0.1:" & $closedLoopbackPort()
      writeFile(sessionDir / "http-ready.json", $(%*{
        "schemaId": "reprobuild.dev-session.http.v1",
        "httpBind": staleBind,
        "pid": 0
      }))
      writeFile(sessionDir / "session.json", $(%*{
        "schemaId": "reprobuild.dev-session.v1",
        "sessionId": staleId,
        "failure": "",
        "mode": "up",
        "projectRoot": c.projectRoot,
        "httpBind": staleBind,
        "status": "up",
        "services": [],
        "resources": [],
        "startOrder": []
      }))

      let res = runRepro(c, @["up", c.projectRoot, "--http=127.0.0.1:0"])
      checkpoint("repro up output:\n" & res.output)
      check res.exitCode == 0
      let announced = upAnnouncement(res.output)
      checkpoint("announced: " & announced.sessionId & " at " &
        announced.httpBind)
      check announced.sessionId.len > 0
      check announced.sessionId != staleId
      check announced.httpBind != staleBind
      let live = liveStatusAt(announced.httpBind,
        parseJson(readFile(sessionDir / "http-ready.json"))[
          "httpTokenPath"].getStr())
      check not live.isNil
      if not live.isNil:
        check live{"sessionId"}.getStr() == announced.sessionId
        check live{"sessionId"}.getStr() != staleId
      discard runRepro(c, @["down", c.projectRoot])

    test "e2e_dev_session_wait_names_a_control_api_that_never_answered":
      # B2. When the wait expires having never read a status, the
      # diagnostic must say THAT, and must not assert the two things the
      # shipped message asserted without checking: that the session
      # "reported `starting`" -- which was only the value the variable was
      # initialised to -- and that "its control API is answering at <addr>",
      # printed on a run where every poll to that address failed and nothing
      # was listening on it. Both clauses sent the reader to a port instead
      # of to the supervisor log, which is the same misdirection this whole
      # change exists to remove.
      #
      # Entry point narrowed, nothing faked: see the header note.
      let tempRoot = createTempDir("repro-m8-no-status", "")
      defer: removeDir(tempRoot)
      let outDir = tempRoot / ".repro" / "dev-env" / "default"
      let sessionDir = outDir / "session"
      createDir(sessionDir)
      let deadBind = "http://127.0.0.1:" & $closedLoopbackPort()
      writeFile(sessionDir / "http-ready.json", $(%*{
        "schemaId": "reprobuild.dev-session.http.v1",
        "httpBind": deadBind,
        "pid": 0
      }))
      let config = DevSessionSupervisorConfig(
        mode: dsmUp,
        projectRoot: tempRoot,
        outDir: outDir,
        artifactPath: tempRoot / "no-such-dev-env-artifact.json",
        httpBind: "127.0.0.1:0")
      let budget = DevSessionReadyBudget(timeoutMs: 600, explicit: true,
        derivedMs: 12000)

      var message = ""
      var raised = false
      try:
        discard waitForDevSessionReady(config, budget, DevSessionLaunch())
      except DevSessionStillStartingError as err:
        raised = true
        message = err.msg
      checkpoint("diagnostic:\n" & message)
      check raised
      check message.contains("is still starting")
      check message.contains("no status was ever read from the control API " &
        "at " & deadBind)
      check message.contains("every poll failed")
      # The two false clauses, in both their forms.
      check not message.contains("is answering at")
      check not message.contains("it reported `")
      # And it points at the one artifact that can say what happened.
      check message.contains("supervisor.log")

    test "e2e_dev_session_wait_reports_a_supervisor_that_published_no_bind":
      # B2, PHASE ONE -- the arm the readiness work added a new instance of
      # the same defect to. When the parent's budget expires with
      # `http-ready.json` still absent, the only thing observed is that
      # absence: no bind has been published, so no status has been read and
      # none could be. The message the readiness work shipped nevertheless
      # closed with "the session was left running", which is a claim about
      # a process nothing in that arm has a witness for, and it pointed at
      # `events.jsonl` -- a file the supervisor writes once it is
      # running -- instead of at `supervisor.log`, the one artifact that
      # can say why it is not.
      #
      # `startBackgroundSupervisor` does not make the claim safe either: on
      # POSIX it checks `execShellCmd` on a command whose last token is
      # `&`, so a shell that backgrounds a non-existent binary still exits
      # 0. The check proves a launch was attempted, not that anything is
      # alive.
      #
      # Entry point narrowed exactly as in the case below it, and for the
      # same reason: a supervisor that never publishes a bind inside a
      # bounded budget cannot be staged through the CLI without racing the
      # control-API child, which binds in milliseconds. The directory, the
      # absent file, the clock and the proc are all real.
      let tempRoot = createTempDir("repro-m8-no-bind", "")
      defer: removeDir(tempRoot)
      let outDir = tempRoot / ".repro" / "dev-env" / "default"
      let sessionDir = outDir / "session"
      createDir(sessionDir)
      # Deliberately NOT written: `http-ready.json`. That is the whole
      # staging.
      check not fileExists(sessionDir / "http-ready.json")
      let config = DevSessionSupervisorConfig(
        mode: dsmUp,
        projectRoot: tempRoot,
        outDir: outDir,
        artifactPath: tempRoot / "no-such-dev-env-artifact.json",
        httpBind: "127.0.0.1:0")
      # Explicit and well under `DevSessionControlApiTimeoutMs`, so the
      # budget is what expires: a budget longer than that constant would
      # raise the "cannot start" IOError from the other side of this `if`
      # instead, which is a different outcome with a different exit code.
      let budget = DevSessionReadyBudget(timeoutMs: 600, explicit: true,
        derivedMs: 12000)

      var message = ""
      var raised = false
      try:
        discard waitForDevSessionReady(config, budget, DevSessionLaunch())
      except DevSessionStillStartingError as err:
        raised = true
        message = err.msg
      checkpoint("diagnostic:\n" & message)
      check raised
      check message.contains("is still starting")
      # What it DID observe, said as an observation.
      check message.contains("its control API had not published")
      check message.contains("http-ready.json")
      check message.contains("no session status")
      check message.contains("there was no address to read one from")
      # The claim it must NOT make: that something is running.
      check not message.contains("the session was left running")
      check message.contains("this command stopped nothing")
      # And the artifact it must point at, for a supervisor that has not
      # reached the point of writing an event log.
      check message.contains("supervisor.log")
      # The budget's provenance still travels with it.
      check message.contains("that wait was 600 ms (--ready-timeout")

    test "e2e_dev_session_wait_reports_a_peer_that_publishes_no_status":
      # COVERAGE for the middle expiry arm, which this change did not alter
      # and which no case reached before. It is kept as a DEFENSIVE GUARD
      # rather than made reachable through the CLI, because this module's
      # `/status` cannot produce the answer it handles: the handler serves
      # `session.json` verbatim or 404, and every `session.json` comes from
      # `stateJson`, which stamps a non-empty `status` unconditionally.
      #
      # So this case does not change colour across the change -- it passes
      # in both directions, and that is stated rather than hidden. What it
      # buys is that the guard stops being indistinguishable from dead
      # code: delete the arm and this reddens, because the third arm's text
      # ("every poll failed") is false on a run where a poll succeeded.
      let tempRoot = createTempDir("repro-m8-no-status-key", "")
      defer: removeDir(tempRoot)
      let peer = startStatuslessPeer(
        "{\"sessionId\":\"dev-session-peer-000\",\"note\":\"no status key\"}")
      defer: peer.stop()
      let outDir = tempRoot / ".repro" / "dev-env" / "default"
      let sessionDir = outDir / "session"
      createDir(sessionDir)
      # A token for the client to send: the peer ignores it, but the
      # parent reads no status at all from a record without one.
      let peerToken = tempRoot / "peer-token"
      writeFile(peerToken, "peer-token-not-checked")
      writeFile(sessionDir / "http-ready.json", $(%*{
        "schemaId": "reprobuild.dev-session.http.v1",
        "httpBind": peer.httpBind,
        "httpTokenPath": peerToken,
        "pid": 0
      }))
      # The peer really answers, and really answers without a `status`:
      # asserted here as the POSITIVE CONTROL, so a case that reached the
      # third arm because the server was dead could not pass by accident.
      let probe = statusJson(peer.httpBind, peerToken)
      check probe{"sessionId"}.getStr() == "dev-session-peer-000"
      check probe{"status"}.getStr() == ""

      let config = DevSessionSupervisorConfig(
        mode: dsmUp,
        projectRoot: tempRoot,
        outDir: outDir,
        artifactPath: tempRoot / "no-such-dev-env-artifact.json",
        httpBind: "127.0.0.1:0")
      let budget = DevSessionReadyBudget(timeoutMs: 600, explicit: true,
        derivedMs: 12000)

      var message = ""
      var raised = false
      try:
        discard waitForDevSessionReady(config, budget, DevSessionLaunch())
      except DevSessionStillStartingError as err:
        raised = true
        message = err.msg
      checkpoint("diagnostic:\n" & message)
      check raised
      check message.contains("is still starting")
      check message.contains(
        "its control API answered but never published a `status`")
      check message.contains("it has published no `status` for the session")
      check message.contains(peer.httpBind)
      # The two statements that would be FALSE here, which is what makes
      # this arm's existence load-bearing rather than decorative.
      check not message.contains("every poll failed")
      check not message.contains("it reported `")

    test "e2e_repro_down_waits_for_the_stop_grace_its_services_imply":
      # THE HEADLINE GATE for `runDownCommand`'s own hardcoded ten seconds --
      # the start side's defect, one command over. `stopServices` stops
      # services ONE AT A TIME, in reverse, and allows each one
      # `DevSessionServiceStopGraceMs` (3000) between `terminate()` and
      # `kill()`. Four services that trap SIGTERM away therefore cost the
      # supervisor about twelve seconds of work it is entitled to, and
      # `repro down` used to abandon that at 10000 ms and report a timeout
      # for a session that stops correctly.
      #
      # Four, not two, because the number has to cross the old boundary:
      # the boundary was a wall-clock constant, so this case spends real
      # wall clock crossing it, exactly as
      # `e2e_repro_up_waits_for_a_service_slower_than_ten_seconds` does on
      # the start side.
      let c = prepareCase("repro-m8-stubborn-stop", writeFixture =
        proc (dir: string) = writeStubbornStopFixture(dir, services = 4))
      defer:
        reapSession(c.projectRoot)
        removeDir(c.tempRoot)

      let up = runRepro(c, @["up", c.projectRoot, "--http=127.0.0.1:0"])
      checkpoint("repro up output:\n" & up.output)
      check up.exitCode == 0
      let metadata = waitForStatus(sessionMetadataPath(c.projectRoot), "up")
      check metadata["services"].len == 4
      let pids = metadata["services"].mapIt(it["pid"].getInt())
      check pids.allIt(it > 0)

      let down = runRepro(c, @["down", c.projectRoot])
      checkpoint("repro down output:\n" & down.output)
      check down.exitCode == 0
      check down.output.contains("repro down: session")
      # The wait it held itself to is DERIVED from the services the session
      # says it is running, and the announcement names the derivation. 13000
      # here would mean one service; 10000 would mean the hardcoded constant
      # came back.
      check down.output.contains("waiting up to 22000 ms (derived: 4 live " &
        "service(s) x 3000 ms stop grace + 10000 ms margin")
      check not down.output.contains("did not stop")

      let stopped = waitForStatus(sessionMetadataPath(c.projectRoot), "down")
      check stopped["stopOrder"].mapIt(it.getStr()) ==
        @["svc3", "svc2", "svc1", "svc0"]
      check stopped["services"].allIt(it["status"].getStr() == "stopped")
      for pid in pids:
        requirePidGone(pid)
      # The supervisor really did spend longer than the old ten-second
      # ceiling stopping -- measured from the session's own event log, not
      # from this test's clock -- and `repro down` returned 0 anyway.
      let stopping = eventTimes(c.projectRoot, "session.stopping")
      let downEvents = eventTimes(c.projectRoot, "session.down")
      check stopping.len == 1
      check downEvents.len == 1
      let stopMs = (downEvents[0] - stopping[0]).inMilliseconds.int
      checkpoint("supervisor spent " & $stopMs & " ms stopping")
      check stopMs > 11_000

    test "e2e_repro_down_diagnostic_says_what_it_observed":
      # The other half of the same defect: when the wait DOES expire, the
      # message has to say what was observed. The text this replaces was
      # "timed out waiting for dev session to stop: <path>" -- it named the
      # file and nothing else, so a reader could not tell a session still
      # working through its services from one that never heard the stop
      # request, could not see how long the wait had been, where that
      # length came from, or which artifact to open.
      #
      # Staged by hand, which is what makes it deterministic rather than a
      # kill-at-the-right-moment race: a session directory left claiming
      # `up` with a bind on a real, really closed loopback port. `--force`
      # is the documented path for a control API that does not answer, so
      # the stop request goes to the file, and no supervisor exists to act
      # on it -- which is precisely a stop that is never completed.
      let c = prepareCase("repro-m8-down-expired", writeFixture =
        proc (dir: string) = writeReadinessFixture(dir, sleepSeconds = 0,
          readinessTimeoutMs = 5000))
      defer: removeDir(c.tempRoot)

      let sessionDir = c.projectRoot / ".repro" / "dev-env" / "default" /
        "session"
      createDir(sessionDir)
      let deadBind = "http://127.0.0.1:" & $closedLoopbackPort()
      writeFile(sessionDir / "session.json", $(%*{
        "schemaId": "reprobuild.dev-session.v1",
        "sessionId": "dev-session-never-stops-0",
        "failure": "",
        "mode": "up",
        "projectRoot": c.projectRoot,
        "httpBind": deadBind,
        "status": "up",
        "services": [
          {"name": "a", "pid": 0, "status": "ready"},
          {"name": "b", "pid": 0, "status": "ready"}
        ],
        "resources": [],
        "startOrder": ["a", "b"]
      }))

      let res = runRepro(c, @["down", c.projectRoot, "--force",
        "--stop-timeout=700"])
      checkpoint("repro down output:\n" & res.output)
      check res.exitCode == 1
      # Named, and named as a session that did not stop rather than as a
      # bare timeout against a path.
      check res.output.contains("dev session dev-session-never-stops-0 " &
        "did not stop")
      # What it OBSERVED: the status the file was actually reporting.
      check res.output.contains("it still reports `up`, not `down`")
      # How long, and whose wait it was -- the explicit flag is attributed,
      # and what the services would have derived is named beside it so a
      # short wait is not mistaken for a slow stack.
      check res.output.contains("that wait was 700 ms (--stop-timeout; the " &
        "session's live services would derive 16000 ms)")
      # The distinction the old message could not draw.
      check res.output.contains("the supervisor had not begun stopping")
      check res.output.contains("never published `stopping`")
      # And both artifacts, by path.
      check res.output.contains("events.jsonl")
      check res.output.contains("supervisor.log")
      # The text this replaces, asserted ABSENT separately. The assertions
      # above all mention `--stop-timeout`, so on a tree without the flag
      # they redden because the flag is refused rather than because the
      # message is wrong; this one reddens on the message alone, which is
      # what makes "restore the old text" a mutation this case catches.
      check not res.output.contains(
        "timed out waiting for dev session to stop")
      # The stop request really was written -- the `--force` arm is the one
      # under test here, so a run where nothing was requested would be
      # testing nothing.
      check fileExists(sessionDir / "stop.request.json")

      # SECOND SCENARIO, same surface: metadata with NO `services` key at
      # all. It is in this case rather than its own because it asserts the
      # same diagnostic; what it adds is the nil path through the
      # derivation. `{}` hands back a nil `JsonNode` for a missing key and
      # `kind` is a plain field on a ref, so the obvious spelling of that
      # derivation SEGVs here -- which is a crash, not a diagnostic, and
      # `repro down` would have no way to report anything at all. The
      # assertion that matters is therefore the EXIT CODE: 1, the refusal,
      # not 139.
      removeFile(sessionDir / "stop.request.json")
      writeFile(sessionDir / "session.json", $(%*{
        "schemaId": "reprobuild.dev-session.v1",
        "sessionId": "dev-session-no-services-0",
        "mode": "up",
        "projectRoot": c.projectRoot,
        "httpBind": deadBind,
        "status": "up"
      }))
      let bare = runRepro(c, @["down", c.projectRoot, "--force"])
      checkpoint("repro down (no services key) output:\n" & bare.output)
      check bare.exitCode == 1
      check bare.output.contains("dev session dev-session-no-services-0 " &
        "did not stop")
      # With no services to stop, the derivation is the bare margin -- the
      # ten seconds this wait had before it derived anything.
      check bare.output.contains("waiting up to 10000 ms (derived: 0 live " &
        "service(s) x 3000 ms stop grace + 10000 ms margin")
      check not bare.output.contains(
        "timed out waiting for dev session to stop")

    test "e2e_repro_down_refuses_a_stop_timeout_it_cannot_honour":
      # `--stop-timeout` is accepted exactly where there is a stop to
      # bound, and refused everywhere else, which is the rule
      # `--ready-timeout` already follows in the other direction. A flag
      # that parses and does nothing is the failure mode this campaign
      # keeps finding.
      let c = prepareCase("repro-m8-stop-timeout-refusals")
      defer: removeDir(c.tempRoot)

      # Neither `up` nor `dev` declares it, so the parser refuses it (exit 2).
      let onUp = runRepro(c, @["up", c.projectRoot, "--stop-timeout=5000"])
      check onUp.exitCode == 2
      check onUp.output.contains("unknown flag '--stop-timeout' for 'repro up'")

      let onDev = runRepro(c, @["dev", c.projectRoot, "--stop-timeout=5000"])
      check onDev.exitCode == 2
      check onDev.output.contains(
        "unknown flag '--stop-timeout' for 'repro dev'")

      let nonPositive = runRepro(c, @["down", c.projectRoot,
        "--stop-timeout=0"])
      check nonPositive.exitCode == 1
      check nonPositive.output.contains(
        "--stop-timeout must be a positive number of milliseconds")

    test "e2e_reap_session_only_kills_pids_that_name_the_session":
      # The third item: `reapSession` SIGKILLs pids read out of
      # `session.json`, and a pid in a file is a historical record, not a
      # handle -- the process may have exited and the number been reissued
      # to something else on this host. Two REAL `sh` processes stand in for
      # the two cases, one started inside the session's project root and one
      # outside it; nothing here is a fake, including the kill.
      #
      # The insider is the POSITIVE CONTROL: without it, a `reapSession`
      # that killed nothing at all would pass this case, and the guard would
      # be indistinguishable from a reap that does not work.
      when not defined(windows):
        let tempRoot = createTempDir("repro-m8-reap-identity", "")
        let projectRoot = tempRoot / "project"
        createDir(projectRoot)
        let sessionDir = projectRoot / ".repro" / "dev-env" / "default" /
          "session"
        createDir(sessionDir)

        const spin = "while :; do sleep 1; done"
        let outsider = startProcess("sh", args = @["-c", spin],
          workingDir = tempRoot, options = {poUsePath})
        let insider = startProcess("sh", args = @["-c", spin],
          workingDir = projectRoot, options = {poUsePath})
        defer:
          for process in [outsider, insider]:
            try:
              if process.running():
                process.kill()
              discard process.waitForExit()
            except CatchableError:
              discard
            process.close()
          removeDir(tempRoot)

        writeFile(sessionDir / "session.json", $(%*{
          "schemaId": "reprobuild.dev-session.v1",
          "sessionId": "dev-session-reap-identity",
          "status": "up",
          "supervisorPid": outsider.processID,
          "services": [{"name": "spin", "pid": insider.processID}]
        }))
        check outsider.running()
        check insider.running()

        reapSession(projectRoot)

        proc waitGone(process: Process): bool =
          for _ in 0 ..< 100:
            if not process.running():
              return true
            sleep(50)
          false

        # The positive control runs on EVERY platform: a `reapSession` that
        # killed nothing at all would satisfy the negative control below
        # for entirely the wrong reason.
        check waitGone(insider)
        when defined(linux):
          # The guard itself. `belongsToSession` can only read argv and cwd
          # where /proc is, so this is the platform where the guard exists
          # and the only one where its effect can be asserted; see that
          # proc for why the others keep the unguarded reap.
          check outsider.running()

  when isIoMonitorSupported and defined(linux):
    # LINUX ONLY because of how the launch is CAPTURED, not because of what
    # is tested: the case replays the exact argument vector `repro up` handed
    # its detached supervisor, read NUL-separated from `/proc/<pid>/cmdline`.
    # Nothing else in the product records that vector, and a `ps` split on
    # whitespace drops the empty arguments it contains. The generation check
    # itself is platform-independent code (`readActivatedDevEnvArtifact`).
    test "e2e_detached_supervisor_starts_only_the_generation_it_was_activated_with":
      # Development-Environments-And-Control-API §"Concurrent Activations Of
      # One Project", item 1. Activation A decodes `<outDir>`'s artifact and
      # launches a detached supervisor; activation B of the same project
      # rewrites `<outDir>` before that supervisor reads it. The supervisor
      # used to read the file whole and start B's services under A's
      # session. It must instead refuse, start nothing, and say the
      # environment changed since activation.
      let c = prepareCase("repro-generation",
        writeFixture = proc (dir: string) = writeGenerationFixture(dir, "first"))
      defer:
        reapSession(c.projectRoot)
        removeDir(c.tempRoot)
      let state = c.projectRoot / "state"
      let metadataPath = sessionMetadataPath(c.projectRoot)

      # Activation A, through the real `repro up`, and the launch it made.
      discard requireRepro(c, @["up", c.projectRoot, "--http=127.0.0.1:0"])
      let launched = waitForStatus(metadataPath, "up")
      let launchArgv = processArgv(launched["supervisorPid"].getInt())
      checkpoint("captured supervisor argv: " & launchArgv.join(" | "))
      require launchArgv.len > 1
      require launchArgv.find("dev-session-supervisor") >= 0
      let artifactPath = launched["artifactPath"].getStr()
      let generationA = readFile(artifactPath)
      discard requireRepro(c, @["down", c.projectRoot])
      discard waitForStatus(metadataPath, "down")
      removeDir(state)

      proc replay(): Process =
        startProcess(c.reproBin, args = launchArgv[1 .. ^1],
          workingDir = c.projectRoot, env = c.envFor(),
          options = {poStdErrToStdOut})

      proc waitExited(process: Process; timeoutMs: int): bool =
        var waited = 0
        while waited < timeoutMs:
          if not process.running():
            return true
          sleep(50)
          waited.inc(50)
        not process.running()

      # CONTROL: with no other activation in between, the same launch
      # starts the first generation's service. Without this, a supervisor
      # that refused every replayed launch would pass the case below.
      block:
        let supervisor = replay()
        defer:
          if supervisor.running(): supervisor.kill()
          discard supervisor.waitForExit()
          supervisor.close()
        discard waitForStatus(metadataPath, "up", timeoutMs = 60000)
        check fileExists(state / "first.ready")
        check not fileExists(state / "second.ready")
        check readFile(state / "starts.log") == "first-start\n"
        discard requireRepro(c, @["down", c.projectRoot])
        discard waitForStatus(metadataPath, "down")
        check supervisor.waitExited(30000)
        check supervisor.peekExitCode() == 0
      removeDir(state)

      # Activation B of the same project, after a change to its dev-env.
      writeGenerationFixture(c.projectRoot, "second")
      discard requireRepro(c, @["exec", c.projectRoot, "--", "true"])
      # Anti-vacuity: B really replaced the file A's launch names. If it
      # had activated into another `<outDir>`, there would be no race to
      # lose and the refusal below would prove nothing.
      require readFile(artifactPath) != generationA
      let recordBefore = readFile(metadataPath)

      # A's launch, replayed now, must refuse and start nothing.
      let supervisor = replay()
      defer:
        if supervisor.running(): supervisor.kill()
        discard supervisor.waitForExit()
        supervisor.close()
      let exited = supervisor.waitExited(60000)
      check exited
      if not exited:
        # The defect: it went on to start B's service. Stop that session so
        # the assertions below report it rather than a leaked process.
        discard runRepro(c, @["down", c.projectRoot])
        discard supervisor.waitExited(30000)
      let output =
        if supervisor.running(): ""
        else: drainStream(supervisor.outputStream)
      checkpoint("replayed supervisor output:\n" & output)
      check not supervisor.running() and supervisor.peekExitCode() != 0
      check output.contains("changed since activation")
      check output.contains(c.projectRoot)
      check not fileExists(state / "second.ready")
      check not fileExists(state / "first.ready")
      check not fileExists(state / "starts.log")
      # Refused before the session record was touched: it still describes
      # the session that was stopped.
      if exited:
        check readFile(metadataPath) == recordBefore
