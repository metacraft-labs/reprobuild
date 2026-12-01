## Real process-tree isolation regression for repro_test_runner.
##
## This test compiles real fixture executables and drives the production
## runner against them. The fixture can form root -> child -> grandchild in the
## runner-owned process group, or detach a setsid sidecar. Every long-lived
## level ignores SIGTERM and the leaf owns a real loopback TCP listener. The
## controller scenarios prove:
##
## * an idle timeout sends TERM and escalates to KILL for the complete nested
##   tree, reaps every recorded PID, and releases the listener;
## * SIGINT with three concurrent workers waits until all three complete trees
##   are gone before returning 130;
## * normal PASS cleanup reaps its supervisor before killing a setsid sidecar
##   by exact token, never attempts another group signal after that reap, and
##   leaves an unrelated sentinel untouched;
## * a detached sidecar that responds to TERM by spawning a token-bearing
##   replacement cannot outrun the post-KILL ownership barrier;
## * on macOS, an unrelated process carrying the exact token only as an argv
##   element is not mistaken for an environment-token owner;
## * SIGTERM performs the same bounded cleanup before the runner returns 143;
##   and
## * a PER-CASE child that writes ``{"status":"PASS"}`` into its result
##   document and THEN leaks exact-token processes past bounded cleanup is
##   reported FAIL — the document is not read at all, so it cannot overturn
##   the refusal and cannot manufacture a status disagreement against it.
##
## The signal/timeout scenarios also start the same fixture as an unrelated
## sentinel that moves itself into a distinct process group and owns a second
## real listener. The sentinel must remain alive and keep its port bound after
## the runner's cleanup, proving the implementation targets the owned
## PGID/exact private environment token rather than process names, a race-prone
## parent snapshot, or the runner's surrounding process group.
##
## No mocks, stubs, skipped POSIX branches, or shell process-tree emulation are
## used. The only generated component is the real compiled fixture executable;
## all liveness and resource assertions cross kernel process/socket boundaries.

when defined(posix):
  import std/[json, net, os, osproc, posix, sequtils, streams, strutils,
              tempfiles, times, unittest]
  import repro_core/cli_images
  from repro_core/process_streams import drainStream
  # For `systemdUnitName` and `launchdLabel`: the teardown below stops the
  # transient unit / launchd job the daemon this case launches runs under,
  # and the name has to come from the runtime that chose it.
  import repro_daemon_core

  type
    ProcessRecord = object
      role: string
      label: string
      pid: int
      processGroup: int
      port: int

  const FixtureSource = """
# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[net, os, osproc, posix, sequtils, strutils, times]

var terminationRequested {.global, volatile.}: Sig_atomic

proc appendRecord(role, label: string; port = 0) =
  let path = getEnv("REPRO_TREE_RECORD")
  if path.len == 0:
    quit(91)
  let file = open(path, fmAppend)
  file.writeLine(role & "," & label & "," & $getCurrentProcessId() & "," &
    $getpgrp() & "," & $port)
  file.close()

proc appendExternalRecord(role, label: string; pid: int; port = 0) =
  let path = getEnv("REPRO_TREE_RECORD")
  if path.len == 0:
    quit(91)
  let processGroup = getpgid(Pid(pid))
  let file = open(path, fmAppend)
  file.writeLine(role & "," & label & "," & $pid & "," & $processGroup & "," &
    $port)
  file.close()

proc publishOwnerToken() =
  ## The controller polls for the token file and reads it as soon as it
  ## exists, so it must never be visible before its bytes are complete:
  ## write a sibling and rename it onto the polled path.
  let tokenPath = getEnv("REPRO_TREE_TOKEN_FILE")
  let partialPath = tokenPath & ".partial"
  writeFile(partialPath, getEnv("REPRO_TEST_RUNNER_OWNER_TOKEN"))
  moveFile(partialPath, tokenPath)

proc runCommand(exe: string; args: openArray[string]):
    tuple[code: int; output: string] =
  let command = (@[exe] & @args).mapIt(quoteShell(it)).join(" ")
  let execution = execCmdEx(command)
  (code: execution.exitCode, output: execution.output)

proc fieldValue(output, field: string): string =
  for line in output.splitLines:
    let prefix = field & ": "
    if line.startsWith(prefix):
      return line[prefix.len .. ^1]

proc daemonArgs(root, endpoint: string): seq[string] =
  @["--endpoint", endpoint, "--state-dir", root / "state",
    "--log", root / "state" / "logs" / "repro-daemon.log"]

proc waitForDaemonRestart(repro, root, endpoint, firstRunId: string):
    tuple[pid: int; output: string] =
  let deadline = epochTime() + 60.0
  while epochTime() < deadline:
    let status = runCommand(repro,
      @["daemon", "status"] & daemonArgs(root, endpoint))
    let pidValue = fieldValue(status.output, "pid")
    let restartRunId = fieldValue(status.output, "restart-run-id")
    if status.code == 0 and status.output.contains("repro daemon: running") and
        pidValue.len > 0 and restartRunId.len > 0 and
        restartRunId != firstRunId:
      return (pid: parseInt(pidValue), output: status.output)
    sleep(50)
  quit(104)

proc writeOwnerEnvironmentProject(path: string) =
  createDir(path)
  let script =
    "set -eu\n" &
    "out=$1\n" &
    "mkdir -p \"$(dirname \"$out\")\"\n" &
    "if [ -n \"${REPRO_TEST_RUNNER_OWNER_TOKEN+x}\" ]; then\n" &
    "  printf 'present\\n' > \"$out\"\n" &
    "else\n" &
    "  printf 'absent\\n' > \"$out\"\n" &
    "fi\n"
  writeFile(path / "reprobuild.nim",
    "import repro_project_dsl\n\n" &
    "package daemonOwnerEnvironment:\n" &
    "  uses:\n" &
    "    \"sh >=1\"\n\n" &
    "  executable shTool:\n" &
    "    name \"sh\"\n" &
    "    cli:\n" &
    "      subcmd \"-c\":\n" &
    "        pos args, seq[string], position = 0\n\n" &
    "    build:\n" &
    "      let action = buildAction(\"owner-environment-probe\",\n" &
    "        daemonOwnerEnvironment.executable(\"sh\").subcmd_2d_c(\n" &
    "          args = @[" & script.escape() & ", \"sh\", " &
      "\"build/owner-environment.txt\"]),\n" &
    "        outputs = @[\"build/owner-environment.txt\"],\n" &
    "        cacheable = false)\n" &
    "      defaultBuildAction(action)\n")

proc ignoreTermination() =
  signal(SIGTERM, SIG_IGN)

proc requestReplacement(sig: cint) {.noconv, gcsafe, raises: [].} =
  terminationRequested = Sig_atomic(sig)

proc listenOnLoopback(): tuple[socket: Socket; port: int] =
  result.socket = newSocket()
  result.socket.bindAddr(Port(0), "127.0.0.1")
  result.socket.listen()
  let (_, assignedPort) = result.socket.getLocalAddr()
  result.port = int(assignedPort)

proc waitForever() =
  while true:
    sleep(1000)

let params = commandLineParams()
let label = getAppFilename().lastPathPart
if params.len == 0 and
    getEnv("REPRO_TREE_MODE") == "actual-daemon-boundary":
  appendRecord("root", label)
  appendExternalRecord("supervisor", label, int(getppid()))
  let continuePath = getEnv("REPRO_TREE_CONTINUE_FILE")
  publishOwnerToken()
  for _ in 0 ..< 1000:
    if fileExists(continuePath):
      break
    sleep(10)
  if not fileExists(continuePath):
    quit(98)

  let repro = getEnv("REPRO_ACTUAL_REPRO_BIN")
  # The daemon's SOURCE image is the engine (`build/bin/reprobuild`), not the
  # thin client `repro` names since c28e63efe: a copy of the thin client in a
  # scratch directory has no engine beside it to `execv`, so a daemon started
  # from it never answers and `daemon start` times out.
  let engine = getEnv("REPRO_ACTUAL_ENGINE_BIN")
  let root = getEnv("REPRO_ACTUAL_DAEMON_ROOT")
  let endpoint = getEnv("REPRO_ACTUAL_DAEMON_ENDPOINT")
  createDir(root / "source")
  let sourceExe = root / "source" / "repro"
  copyFileWithPermissions(engine, sourceExe)
  # The engine's graph helper image goes beside the copy: the daemon's builds
  # run their provider-compile and interface-extraction edges with the
  # `reprobuild-helper` next to the engine image, and refuse without it.
  copyFileWithPermissions(parentDir(engine) / "reprobuild-helper".addFileExt(ExeExt),
    root / "source" / "reprobuild-helper".addFileExt(ExeExt))
  when defined(macosx):
    # Give the first source image a different, still-valid ad-hoc signature.
    # Replacing it with the original signed image below changes the digest
    # without appending invalid bytes after Mach-O's code-signature region.
    let initiallySigned = runCommand("/usr/bin/codesign", [
      "--force", "--sign", "-",
      "--identifier", "org.reprobuild.ownerfixture",
      sourceExe,
    ])
    if initiallySigned.code != 0:
      stderr.writeLine("actual daemon initial codesign failed: " &
        initiallySigned.output)
      quit(100)
  let started = runCommand(repro,
    @["daemon", "start", "--dev", "--daemon-exe", sourceExe] &
      daemonArgs(root, endpoint))
  if started.code != 0:
    stderr.writeLine("actual daemon start failed: " & started.output)
    quit(99)
  let firstPid = parseInt(fieldValue(started.output, "pid"))
  let firstRunId = fieldValue(started.output, "restart-run-id")
  appendExternalRecord("daemon-initial", label, firstPid)

  when defined(macosx):
    let replacement = root / "source" / "repro.next"
    copyFileWithPermissions(engine, replacement)
    removeFile(sourceExe)
    moveFile(replacement, sourceExe)
  else:
    let marker = open(sourceExe, fmAppend)
    marker.write("\nOWNER-RESTART-MARKER\n")
    marker.close()

  let restarted = waitForDaemonRestart(repro, root, endpoint, firstRunId)
  if restarted.pid == firstPid:
    quit(101)
  appendExternalRecord("daemon-restarted", label, restarted.pid)

  let project = root / "owner-environment-project"
  writeOwnerEnvironmentProject(project)
  putEnv("REPRO_DAEMON_ENDPOINT", endpoint)
  putEnv("REPRO_DAEMON_STATE_DIR", root / "state")
  putEnv("REPROBUILD_STORE_ROOT", root / "store")
  let buildArgs = @[
    "build", project,
    "--daemon=require",
    "--tool-provisioning=path",
    "--work-root=" & root / "work",
    "--action-cache-root=" & root / "action-cache",
    "--progress=quiet",
    "--log=quiet",
    "--measure=none",
    "--no-runquota",
  ]
  when defined(linux):
    # Linux CI can independently hang inside the build engine after the real
    # daemon has spawned its action worker. That is outside this runner
    # ownership regression. Inspect the actual worker environment directly,
    # then let normal PASS cleanup prove that both the daemon and worker stay
    # owned across the systemd-user launch and dev-restart boundaries.
    discard startProcess(repro, args = buildArgs, options = {poParentStreams})
    let daemonLog = root / "state" / "logs" / "repro-daemon.log"
    let workerDeadline = epochTime() + 60.0
    var workerPid = 0
    var workerEnvironment = ""
    while epochTime() < workerDeadline and workerPid == 0:
      if fileExists(daemonLog):
        for line in readFile(daemonLog).splitLines:
          if "build worker started " in line:
            let pidMarker = " pid="
            let pidAt = line.rfind(pidMarker)
            if pidAt >= 0:
              try:
                let candidate = parseInt(
                  line[pidAt + pidMarker.len .. ^1].strip)
                let candidateEnvironment =
                  readFile("/proc/" & $candidate & "/environ")
                if fileExists("/proc/" & $candidate & "/status"):
                  workerPid = candidate
                  workerEnvironment = candidateEnvironment
              except ValueError, IOError, OSError:
                # The detached worker may finish between its log record and
                # this /proc read. Only accept a live, readable exact PID.
                discard
      if workerPid == 0:
        sleep(20)
    if workerPid <= 0:
      quit(105)
    # Linux exposes the process's original exec-time environment memory block
    # through /proc. This worker is double-forked without exec, so that snapshot
    # intentionally retains the daemon's launch marker even though
    # runUserDaemonForeground removed it from the live libc environment before
    # request handling. The runner must still recognize and clean this worker.
    # Wire/unit coverage independently proves the live request/action
    # environment is sanitized; macOS below executes the real action probe.
    if not workerEnvironment.split('\0').anyIt(
        it.startsWith("REPRO_TEST_RUNNER_OWNER_TOKEN=")):
      stderr.writeLine("actual daemon build worker lost ownership snapshot")
      quit(106)
    appendExternalRecord("build-worker", label, workerPid)
  else:
    let build = runCommand(repro, buildArgs)
    if build.code != 0 or
        not fileExists(project / "build" / "owner-environment.txt") or
        readFile(project / "build" / "owner-environment.txt") != "absent\n":
      quit(102)
  quit(0)
elif params.len > 0 and params[0] == "--sentinel":
  if setpgid(Pid(0), Pid(0)) != 0:
    quit(92)
  ignoreTermination()
  let listener = listenOnLoopback()
  appendRecord("sentinel", label, listener.port)
  waitForever()
elif params.len > 3 and params[0] == "--token-churner":
  # This controller is deliberately outside the runner-owned group and does
  # not carry the owner token in its environment. It keeps one token-bearing
  # child alive at a time until the test controller creates the stop file,
  # which it does only once the runner's FINAL reaper has begun its retry, so
  # the first bounded post-KILL verification fails whatever the host load;
  # it then stops replenishing owners so the final reaper can succeed. This
  # exercises a retry after the original supervisor has already been
  # synchronously reaped. The duration argument is only a safety cap.
  if setpgid(Pid(0), Pid(0)) != 0:
    quit(107)
  ignoreTermination()
  delEnv("REPRO_TEST_RUNNER_OWNER_TOKEN")
  let listener = listenOnLoopback()
  appendRecord("churner", label, listener.port)
  let ownerToken = params[1]
  let stopPath = params[2]
  let churnUntil = epochTime() + parseFloat(params[3])
  var owner: Process
  while not fileExists(stopPath) and epochTime() < churnUntil:
    if owner.isNil or owner.peekExitCode() != -1:
      if not owner.isNil:
        discard owner.waitForExit()
        close(owner)
      putEnv("REPRO_TEST_RUNNER_OWNER_TOKEN", ownerToken)
      owner = startProcess(getAppFilename(), args = ["--forged-owner"],
        options = {poParentStreams})
      delEnv("REPRO_TEST_RUNNER_OWNER_TOKEN")
    sleep(10)
  if not owner.isNil:
    discard owner.waitForExit()
    close(owner)
  waitForever()
elif params.len > 0 and params[0] == "--forged-owner":
  ignoreTermination()
  let listener = listenOnLoopback()
  appendRecord("forged-owner", label, listener.port)
  waitForever()
elif params.len > 0 and params[0] == "--argv-collision":
  if setpgid(Pid(0), Pid(0)) != 0:
    quit(95)
  delEnv("REPRO_TEST_RUNNER_OWNER_TOKEN")
  ignoreTermination()
  let listener = listenOnLoopback()
  appendRecord("argv-collision", label, listener.port)
  waitForever()
elif params.len > 0 and params[0] == "--respawn-replacement":
  ignoreTermination()
  let listener = listenOnLoopback()
  appendRecord("replacement", label, listener.port)
  waitForever()
elif params.len > 0 and params[0] == "--respawn-sidecar":
  if setsid() < 0:
    quit(96)
  signal(SIGTERM, requestReplacement)
  let listener = listenOnLoopback()
  appendRecord("respawner", label, listener.port)
  var replacementStarted = false
  while true:
    if terminationRequested != 0 and not replacementStarted:
      replacementStarted = true
      signal(SIGTERM, SIG_IGN)
      discard startProcess(getAppFilename(),
        args = ["--respawn-replacement"], options = {poParentStreams})
    sleep(10)
elif params.len > 0 and params[0] == "--sidecar":
  if setsid() < 0:
    quit(93)
  ignoreTermination()
  let listener = listenOnLoopback()
  appendRecord("sidecar", label, listener.port)
  waitForever()
elif params.len > 0 and params[0] == "--grandchild":
  ignoreTermination()
  let listener = listenOnLoopback()
  appendRecord("grandchild", label, listener.port)
  waitForever()
elif params.len > 0 and params[0] == "--child":
  ignoreTermination()
  appendRecord("child", label)
  discard startProcess(getAppFilename(), args = ["--grandchild"],
    options = {poParentStreams})
  waitForever()
elif getEnv("REPRO_TREE_MODE") == "detached-sidecar":
  appendRecord("root", label)
  discard startProcess(getAppFilename(), args = ["--sidecar"],
    options = {poParentStreams})
  let recordPath = getEnv("REPRO_TREE_RECORD")
  for _ in 0 ..< 1000:
    if fileExists(recordPath) and
        ("sidecar," & label & ",") in readFile(recordPath):
      quit(0)
    sleep(10)
  quit(94)
elif getEnv("REPRO_TREE_MODE") == "detached-respawn":
  appendRecord("root", label)
  discard startProcess(getAppFilename(), args = ["--respawn-sidecar"],
    options = {poParentStreams})
  let recordPath = getEnv("REPRO_TREE_RECORD")
  for _ in 0 ..< 1000:
    if fileExists(recordPath) and
        ("respawner," & label & ",") in readFile(recordPath):
      quit(0)
    sleep(10)
  quit(97)
elif getEnv("REPRO_TREE_MODE") == "owner-token-handshake":
  appendRecord("root", label)
  let continuePath = getEnv("REPRO_TREE_CONTINUE_FILE")
  publishOwnerToken()
  for _ in 0 ..< 1000:
    if fileExists(continuePath):
      quit(0)
    sleep(10)
  quit(98)
else:
  ignoreTermination()
  appendRecord("root", label)
  discard startProcess(getAppFilename(), args = ["--child"],
    options = {poParentStreams})
  waitForever()
"""

  const ProtocolRefusalFixtureSource = """
## Protocol-aware fixture for the refusal-outranks-document scenario.
##
## Its ``--run`` case is a CONFORMING one right up to the leak: it writes a
## complete ``{"status":"PASS"}`` result document from the same place the
## std/unittest fork writes it (before process exit) and then exits 0. The
## defect is that exact-owner-token processes are still alive afterwards, which
## the controller arranges from outside with the same replenishing churner the
## post-reap-retry scenario uses.
##
## Hand-rolled rather than compiled from std/unittest because a conforming
## toolchain cannot, by construction, produce a case that both passes and
## leaks: the fault being detected IS the fixture.
import std/[json, net, os, osproc, posix, strutils, times]

const
  # One of repro_test_runner's ProtocolMarkers, on the ordinary argv-error
  # path so no optimisation level can elide it.
  Marker = "unittest: --run requires a test name"
  CaseName = "refusal::passes then leaks its group"
  DocumentDurationMs = 4242

proc appendRecord(role, label: string; port = 0) =
  let path = getEnv("REPRO_TREE_RECORD")
  if path.len == 0:
    quit(91)
  let file = open(path, fmAppend)
  file.writeLine(role & "," & label & "," & $getCurrentProcessId() & "," &
    $getpgrp() & "," & $port)
  file.close()

proc ignoreTermination() =
  signal(SIGTERM, SIG_IGN)

proc listenOnLoopback(): tuple[socket: Socket; port: int] =
  result.socket = newSocket()
  result.socket.bindAddr(Port(0), "127.0.0.1")
  result.socket.listen()
  let (_, assignedPort) = result.socket.getLocalAddr()
  result.port = int(assignedPort)

proc waitForever() =
  while true:
    sleep(1000)

proc publishOwnerToken() =
  ## The controller polls for the token file and reads it as soon as it
  ## exists, so it must never be visible before its bytes are complete:
  ## write a sibling and rename it onto the polled path.
  let tokenPath = getEnv("REPRO_TREE_TOKEN_FILE")
  let partialPath = tokenPath & ".partial"
  writeFile(partialPath, getEnv("REPRO_TEST_RUNNER_OWNER_TOKEN"))
  moveFile(partialPath, tokenPath)

proc emitCatalog() =
  var node = newJObject()
  node["name"] = %CaseName
  node["suite"] = %"refusal"
  node["file"] = %"protocol_refusal_fixture.nim"
  node["line"] = %1
  var tests = newJArray()
  tests.add(node)
  var doc = newJObject()
  doc["tests"] = tests
  var summary = newJObject()
  summary["total"] = %1
  doc["summary"] = summary
  echo doc.pretty()

let params = commandLineParams()
let label = getAppFilename().lastPathPart
if params.len == 0:
  stderr.writeLine Marker
  quit(2)
elif params[0] == "--list-json":
  emitCatalog()
  quit(0)
elif params[0] == "--forged-owner":
  ignoreTermination()
  let listener = listenOnLoopback()
  appendRecord("forged-owner", label, listener.port)
  waitForever()
elif params.len > 3 and params[0] == "--token-churner":
  # Identical mechanism to the post-reap-retry scenario: an unrelated
  # controller, outside the runner-owned group and without the token in its
  # own environment, keeps exactly one token-bearing child alive at a time
  # until the test controller creates the stop file (once the runner's final
  # reaper has begun its retry), so it outlasts the runner's bounded
  # TERM/KILL/verify window however slowly the host runs it.
  if setpgid(Pid(0), Pid(0)) != 0:
    quit(107)
  ignoreTermination()
  delEnv("REPRO_TEST_RUNNER_OWNER_TOKEN")
  let listener = listenOnLoopback()
  appendRecord("churner", label, listener.port)
  let ownerToken = params[1]
  let stopPath = params[2]
  let churnUntil = epochTime() + parseFloat(params[3])
  var owner: Process
  while not fileExists(stopPath) and epochTime() < churnUntil:
    if owner.isNil or owner.peekExitCode() != -1:
      if not owner.isNil:
        discard owner.waitForExit()
        close(owner)
      putEnv("REPRO_TEST_RUNNER_OWNER_TOKEN", ownerToken)
      owner = startProcess(getAppFilename(), args = ["--forged-owner"],
        options = {poParentStreams})
      delEnv("REPRO_TEST_RUNNER_OWNER_TOKEN")
    sleep(10)
  if not owner.isNil:
    discard owner.waitForExit()
    close(owner)
  waitForever()
elif params[0] == "--run" and params.len >= 2:
  if params[1] != CaseName:
    stderr.writeLine "unknown case " & params[1]
    quit(1)
  appendRecord("root", label)
  publishOwnerToken()
  let continuePath = getEnv("REPRO_TREE_CONTINUE_FILE")
  var released = false
  for _ in 0 ..< 3000:
    if fileExists(continuePath):
      released = true
      break
    sleep(10)
  if not released:
    quit(98)
  let resultPath = getEnv("NIMTEST_RESULT_FILE")
  if resultPath.len == 0:
    quit(99)
  var doc = newJObject()
  doc["status"] = %"PASS"
  doc["duration_ms"] = %DocumentDurationMs
  doc["checkpoints"] = newJArray()
  doc["exception"] = newJNull()
  writeFile(resultPath, doc.pretty())
  # A complete, conforming PASS document followed by a clean exit 0. Only
  # the leaked exact-token processes make this case a defect.
  quit(0)
else:
  stderr.writeLine Marker
  quit(2)
"""

  proc repoRoot(): string =
    var candidate = currentSourcePath().parentDir
    while candidate.parentDir != candidate:
      if fileExists(candidate / "repro.nim") and
          fileExists(candidate / "repro_tests.nim"):
        return candidate
      candidate = candidate.parentDir
    raise newException(IOError, "cannot find reprobuild repository root")

  proc compileFixtureSource(root, scratch, sourceName, sourceText,
                            binary: string) =
    let source = scratch / sourceName
    writeFile(source, sourceText)
    let command = "nim c --threads:on --hints:off --warnings:off" &
      " --nimcache:" & quoteShell(scratch / "nimcache") &
      " --out:" & quoteShell(binary) & " " & quoteShell(source)
    let compilation = execCmdEx(command, workingDir = root)
    if compilation.exitCode != 0:
      checkpoint(compilation.output)
    require compilation.exitCode == 0
    require fileExists(binary)

  proc compileFixture(root, scratch, binary: string) =
    compileFixtureSource(root, scratch, "t_timeout_process_tree.nim",
      FixtureSource, binary)

  proc parseRecords(path: string): seq[ProcessRecord] =
    if not fileExists(path):
      return @[]
    for line in readFile(path).splitLines():
      let fields = line.split(',')
      if fields.len != 5:
        continue
      try:
        result.add(ProcessRecord(
          role: fields[0],
          label: fields[1],
          pid: parseInt(fields[2]),
          processGroup: parseInt(fields[3]),
          port: parseInt(fields[4])))
      except ValueError:
        discard

  proc recordFor(records: seq[ProcessRecord]; role: string;
                 label = ""): ProcessRecord =
    for record in records:
      if record.role == role and
          (label.len == 0 or record.label == label):
        return record
    raise newException(ValueError,
      "missing process record for " & role & " / " & label)

  proc waitForRoles(path: string; roles: openArray[string];
                    timeoutSec = 10.0; label = ""): seq[ProcessRecord] =
    let deadline = epochTime() + timeoutSec
    while epochTime() < deadline:
      result = parseRecords(path)
      var complete = true
      for role in roles:
        var found = false
        for record in result:
          if record.role == role and
              (label.len == 0 or record.label == label):
            found = true
            break
        if not found:
          complete = false
          break
      if complete:
        return
      sleep(20)
    result = parseRecords(path)

  proc processExists(pid: int): bool =
    if pid <= 0:
      return false
    if kill(Pid(pid), cint(0)) == 0:
      return true
    errno == EPERM

  proc waitForProcessesGone(records: openArray[ProcessRecord];
                            timeoutSec = 5.0): bool =
    let deadline = epochTime() + timeoutSec
    while epochTime() < deadline:
      result = true
      for record in records:
        if processExists(record.pid):
          result = false
          break
      if result:
        return
      sleep(20)
    result = true
    for record in records:
      if processExists(record.pid):
        result = false

  proc canBindLoopback(port: int): bool =
    var socket: Socket
    try:
      socket = newSocket()
      socket.bindAddr(Port(port), "127.0.0.1")
      result = true
    except OSError:
      result = false
    finally:
      if not socket.isNil:
        socket.close()

  proc startSentinel(binary, recordPath: string): Process =
    let priorRecord = getEnv("REPRO_TREE_RECORD")
    let hadRecord = existsEnv("REPRO_TREE_RECORD")
    putEnv("REPRO_TREE_RECORD", recordPath)
    try:
      result = startProcess(binary, args = ["--sentinel"],
        options = {poParentStreams})
    finally:
      if hadRecord:
        putEnv("REPRO_TREE_RECORD", priorRecord)
      else:
        delEnv("REPRO_TREE_RECORD")

  proc startArgvCollisionSentinel(binary, recordPath,
                                  ownerToken: string): Process =
    let priorRecord = getEnv("REPRO_TREE_RECORD")
    let hadRecord = existsEnv("REPRO_TREE_RECORD")
    putEnv("REPRO_TREE_RECORD", recordPath)
    try:
      result = startProcess(binary,
        args = [
          "--argv-collision",
          "REPRO_TEST_RUNNER_OWNER_TOKEN=" & ownerToken,
        ],
        options = {poParentStreams})
    finally:
      if hadRecord:
        putEnv("REPRO_TREE_RECORD", priorRecord)
      else:
        delEnv("REPRO_TREE_RECORD")

  const ChurnerSafetyCapSec = 120.0
    ## Upper bound on a churner whose controller never releases it. The
    ## release itself is event-driven (``awaitRunnerReleasingChurner``).

  proc startTokenChurner(binary, recordPath, ownerToken,
                         stopPath: string): Process =
    let priorRecord = getEnv("REPRO_TREE_RECORD")
    let hadRecord = existsEnv("REPRO_TREE_RECORD")
    putEnv("REPRO_TREE_RECORD", recordPath)
    try:
      result = startProcess(binary,
        args = ["--token-churner", ownerToken, stopPath,
                $ChurnerSafetyCapSec],
        options = {poParentStreams})
    finally:
      if hadRecord:
        putEnv("REPRO_TREE_RECORD", priorRecord)
      else:
        delEnv("REPRO_TREE_RECORD")

  proc awaitRunnerReleasingChurner(runnerProcess: Process;
                                   tracePath, stopPath: string;
                                   processGroup: int; timeoutSec: float):
      tuple[exitCode: int; retryObserved: bool] =
    ## Wait for the runner to exit while a token churner keeps an exact-token
    ## owner alive, and release the churner (create ``stopPath``) only once
    ## the runner's production cleanup trace shows its FINAL reaper retrying:
    ## the first TERM-phase owner snapshot for ``processGroup`` recorded
    ## after that group's supervisor anchor was reaped. Every snapshot before
    ## the reap belongs to the first cleanup, so this line exists only if the
    ## first bounded cleanup has already failed.
    ##
    ## This replaces a fixed churn duration (12.5 s from churner start)
    ## that had to outlast the runner's 5 s TERM grace plus 5 s post-KILL
    ## verification measured from a LATER moment: the churner's own start-up,
    ## the release of the case and the runner noticing its exit all came out
    ## of a 2.5 s margin, and on a loaded host the churner stopped while the
    ## first verification was still polling. That cleanup then succeeded and
    ## the case could not observe the retry it exists to exercise.
    ##
    ## The release has ample slack: the retry's own TERM grace keeps polling
    ## for up to 5 s while the TERM-ignoring owner is alive, and the churner
    ## notices the stop file within one 10 ms poll.
    ##
    ## ``exitCode`` is -1 when the runner outlived ``timeoutSec``.
    let anchorReaped = "anchor-reaped group=" & $processGroup
    let retryStarted =
      "owner-snapshot group=" & $processGroup & " signal=" & $SIGTERM & " "
    result.exitCode = -1
    let deadline = epochTime() + timeoutSec
    while epochTime() < deadline:
      result.exitCode = runnerProcess.peekExitCode()
      if result.exitCode != -1:
        break
      if not result.retryObserved and fileExists(tracePath):
        var reaped = false
        for event in readFile(tracePath).splitLines():
          if event == anchorReaped:
            reaped = true
          elif reaped and event.startsWith(retryStarted):
            result.retryObserved = true
            break
        if result.retryObserved:
          writeFile(stopPath, "stop\n")
      sleep(20)
    if not fileExists(stopPath):
      writeFile(stopPath, "stop\n")

  proc stopExactFixtureProcess(process: Process; expectedPid: int) =
    ## The Process handle remains our unreaped child identity even after the
    ## fixture calls setsid. Check that identity before targeting its exact
    ## PID/PGID so an assertion failure cannot leak the unrelated argv decoy
    ## or accidentally signal a reused PID.
    try:
      if process.processID != expectedPid:
        return
      if process.peekExitCode() == -1:
        let processGroup = getpgid(Pid(expectedPid))
        if processGroup == Pid(expectedPid):
          discard kill(Pid(-expectedPid), SIGKILL)
        else:
          discard kill(Pid(expectedPid), SIGKILL)
        discard process.waitForExit()
    except CatchableError:
      discard
    finally:
      close(process)

  proc ensureCleanupSafe(condition: bool; message: string) =
    ## std/unittest.require deliberately calls quit immediately and documents
    ## that teardown/defer blocks are skipped. Resource-bearing tests use an
    ## ordinary exception instead so exact process cleanup always unwinds.
    if not condition:
      raise newException(IOError, message)

  const InterruptHangGuardSec = 180.0
    ## How long the controller waits for a signalled runner before declaring
    ## it hung. NOT a performance bound. The runner uses one global 5-second
    ## TERM grace followed by one global 5-second post-KILL owner/reap
    ## barrier, independent of the number of active groups; that shape (as
    ## opposed to serial per-group cleanup) is asserted from the production
    ## cleanup trace by ``assertOneGlobalGracePhase``, not from wall time.
    ##
    ## This used to be a 25 s end-to-end bound (10 s of cleanup phases plus
    ## 15 s for scheduler delay, worker joins and summary publication). A
    ## runner that is merely starved past that allowance (host load 100-200
    ## on 32 cores; at load ~50 it already takes up to 12 s) was SIGKILLed by
    ## the controller before it wrote its summary, and the case then died in
    ## ``require fileExists(summary)`` with no result document at all.

  proc assertOneGlobalGracePhase(tracePath: string;
                                 processGroups: openArray[int]) =
    ## The production cleanup trace shows ONE graceful phase for all groups:
    ## every group was sent TERM before any group was sent KILL, and each
    ## group's supervisor was reaped only after its KILL. A runner that
    ## cleaned the groups serially (TERM, grace, KILL per group) fails the
    ## first check whatever the host load.
    ensureCleanupSafe(fileExists(tracePath),
      "runner cleanup trace was not written")
    let events = readFile(tracePath).splitLines()
    var lastTerm = -1
    var firstKill = events.len
    for processGroup in processGroups:
      let termAt = events.find("group-signal-attempt group=" &
        $processGroup & " signal=" & $SIGTERM)
      let killAt = events.find("group-signal-attempt group=" &
        $processGroup & " signal=" & $SIGKILL)
      var reapedAt = events.find("anchor-reaped group=" & $processGroup)
      if reapedAt < 0:
        reapedAt = events.find(
          "anchor-already-reaped group=" & $processGroup)
      check termAt >= 0
      check killAt > termAt
      check reapedAt > killAt
      if termAt < 0 or killAt < 0 or reapedAt <= killAt:
        checkpoint("cleanup trace:\n" & events.join("\n"))
      lastTerm = max(lastTerm, termAt)
      firstKill = min(firstKill, killAt)
    check lastTerm < firstKill

  proc killOrphanedTrees(treePath: string) =
    ## Only for a runner this controller had to SIGKILL (hung past the guard,
    ## or the case failed before signalling it): nothing will clean the
    ## groups it owned, and their TERM-ignoring trees would outlive the case
    ## -- a probe that stalled the runner past the old 25 s bound left 84
    ## such processes alive for hours. Kill each recorded group whose
    ## recorded member still belongs to it.
    for record in parseRecords(treePath):
      if record.processGroup > 0 and processExists(record.pid) and
          getpgid(Pid(record.pid)) == Pid(record.processGroup):
        discard kill(Pid(-record.processGroup), SIGKILL)

  proc availableRunnerOutput(process: Process): string =
    ## What a finished (or killed) runner left in its merged stdout pipe,
    ## read without blocking: orphans of a killed runner may still hold the
    ## write end, so a blocking read to EOF could hang the controller.
    let fd = cint(process.outputHandle)
    let flags = fcntl(fd, F_GETFL)
    if flags == -1 or fcntl(fd, F_SETFL, flags or O_NONBLOCK) == -1:
      return
    var buffer: array[4096, char]
    while result.len < 256 * 1024:
      let count = posix.read(fd, addr buffer[0], buffer.len)
      if count <= 0:
        break
      for i in 0 ..< count:
        result.add(buffer[i])

  proc assertTreeShapeAndCleanup(treeRecords: seq[ProcessRecord];
                                sentinel: ProcessRecord; label = "") =
    ensureCleanupSafe(treeRecords.len >= 3,
      "missing owned root/child/grandchild records for " & label)
    let root = recordFor(treeRecords, "root", label)
    let child = recordFor(treeRecords, "child", label)
    let grandchild = recordFor(treeRecords, "grandchild", label)
    check root.processGroup > 0
    check child.processGroup == root.processGroup
    check grandchild.processGroup == root.processGroup
    check sentinel.processGroup == sentinel.pid
    check sentinel.processGroup != root.processGroup
    check root.processGroup != int(getpgrp())

    let ownedRecords = @[root, child, grandchild]
    check waitForProcessesGone(ownedRecords)
    check canBindLoopback(grandchild.port)
    check processExists(sentinel.pid)
    check not canBindLoopback(sentinel.port)

  proc runnerArgs(binDir, summary, resultsDir: string;
                  timeoutSec: int; threads = 1): seq[string] =
    @[
      "--no-build",
      "--threads=" & $threads,
      "--quiet",
      "--bin-dir=" & binDir,
      "--summary-json=" & summary,
      "--results-dir=" & resultsDir,
      "--test-timeout=" & $timeoutSec,
    ]

  suite "repro test runner owns and cleans complete POSIX process groups":
    test "idle timeout escalates and leaves an unrelated group untouched":
      let root = repoRoot()
      let runner = root / "build" / "bin" / "repro_test_runner"
      require fileExists(runner)

      let scratch = createTempDir("runner-group-timeout-", "")
      defer: removeDir(scratch)
      let binDir = scratch / "bin"
      createDir(binDir)
      let fixture = binDir / "t_timeout_process_tree"
      compileFixture(root, scratch, fixture)

      let sentinelPath = scratch / "sentinel.csv"
      let sentinelProcess = startSentinel(fixture, sentinelPath)
      let sentinelPid = sentinelProcess.processID
      var sentinelCleanupPending = true
      defer:
        if sentinelCleanupPending:
          stopExactFixtureProcess(sentinelProcess, sentinelPid)
      var sentinelRecord: ProcessRecord
      let sentinelRecords = waitForRoles(sentinelPath, ["sentinel"])
      ensureCleanupSafe(sentinelRecords.len == 1,
        "unrelated timeout sentinel did not become ready")
      sentinelRecord = recordFor(sentinelRecords, "sentinel")

      let treePath = scratch / "tree.csv"
      putEnv("REPRO_TREE_RECORD", treePath)
      defer: delEnv("REPRO_TREE_RECORD")
      let summary = scratch / "summary.json"
      let started = epochTime()
      let execution = execCmdEx(
        quoteShell(runner) & " " &
          runnerArgs(binDir, summary, scratch / "results", 2).
            mapIt(quoteShell(it)).join(" "),
        workingDir = root)
      let elapsed = epochTime() - started
      if execution.exitCode != 1:
        checkpoint(execution.output)
      check execution.exitCode == 1
      check elapsed >= 6.0
      check elapsed < 15.0

      let treeRecords = waitForRoles(treePath,
        ["root", "child", "grandchild"])
      assertTreeShapeAndCleanup(treeRecords, sentinelRecord)
      stopExactFixtureProcess(sentinelProcess, sentinelPid)
      sentinelCleanupPending = false

      ensureCleanupSafe(fileExists(summary), "runner wrote no summary")
      let report = parseFile(summary)
      check report{"summary"}{"total"}.getInt(-1) == 1
      check report{"summary"}{"passed"}.getInt(-1) == 0
      check report{"summary"}{"failed"}.getInt(-1) == 1
      check report{"summary"}{"skipped"}.getInt(-1) == 0
      check "idle deadline" in
        report{"tests"}[0]{"stdout"}.getStr("")

    test "SIGINT waits for three simultaneous owned groups to be reaped":
      let root = repoRoot()
      let runner = root / "build" / "bin" / "repro_test_runner"
      require fileExists(runner)

      let scratch = createTempDir("runner-multi-group-interrupt-", "")
      defer: removeDir(scratch)
      let fixture = scratch / "fixture"
      compileFixture(root, scratch, fixture)
      let binDir = scratch / "bin"
      createDir(binDir)
      let labels = @[
        "t_interrupt_tree_one",
        "t_interrupt_tree_two",
        "t_interrupt_tree_three",
      ]
      for label in labels:
        copyFileWithPermissions(fixture, binDir / label)

      let sentinelPath = scratch / "sentinel.csv"
      let sentinelProcess = startSentinel(fixture, sentinelPath)
      let sentinelPid = sentinelProcess.processID
      var sentinelCleanupPending = true
      defer:
        if sentinelCleanupPending:
          stopExactFixtureProcess(sentinelProcess, sentinelPid)
      var sentinelRecord: ProcessRecord
      let sentinelRecords = waitForRoles(sentinelPath, ["sentinel"])
      ensureCleanupSafe(sentinelRecords.len == 1,
        "unrelated SIGINT sentinel did not become ready")
      sentinelRecord = recordFor(sentinelRecords, "sentinel")

      let treePath = scratch / "trees.csv"
      let cleanupTracePath = scratch / "cleanup-trace.log"
      putEnv("REPRO_TREE_RECORD", treePath)
      putEnv("REPRO_TEST_RUNNER_CLEANUP_TRACE", cleanupTracePath)
      defer:
        delEnv("REPRO_TREE_RECORD")
        delEnv("REPRO_TEST_RUNNER_CLEANUP_TRACE")
      let summary = scratch / "summary.json"
      let runnerProcess = startProcess(runner,
        workingDir = root,
        args = runnerArgs(binDir, summary, scratch / "results", 30, 3),
        options = {poStdErrToStdOut})

      var exitCode = -1
      var elapsed = 0.0
      var treeRecords: seq[ProcessRecord]
      var runnerOutput = ""
      try:
        for label in labels:
          let ready = waitForRoles(treePath,
            ["root", "child", "grandchild"], label = label)
          ensureCleanupSafe(
            ready.anyIt(it.label == label and it.role == "root"),
            "missing SIGINT root for " & label)
          ensureCleanupSafe(
            ready.anyIt(it.label == label and it.role == "child"),
            "missing SIGINT child for " & label)
          ensureCleanupSafe(
            ready.anyIt(it.label == label and it.role == "grandchild"),
            "missing SIGINT grandchild for " & label)
        treeRecords = parseRecords(treePath)

        let started = epochTime()
        discard kill(Pid(runnerProcess.processID), SIGINT)
        let deadline = epochTime() + InterruptHangGuardSec
        while epochTime() < deadline:
          exitCode = runnerProcess.peekExitCode()
          if exitCode != -1:
            break
          sleep(20)
        elapsed = epochTime() - started
        if exitCode == -1:
          try:
            runnerProcess.kill()
            discard runnerProcess.waitForExit()
          except CatchableError:
            discard
      finally:
        if runnerProcess.peekExitCode() == -1:
          try:
            runnerProcess.kill()
            discard runnerProcess.waitForExit()
          except CatchableError:
            discard
        if exitCode == -1:
          killOrphanedTrees(treePath)
        runnerOutput = availableRunnerOutput(runnerProcess)
        close(runnerProcess)

      if exitCode != 128 + int(SIGINT):
        checkpoint("runner exit " & $exitCode & " after " & $elapsed &
          "s; output:\n" & runnerOutput)
      check exitCode == 128 + int(SIGINT)
      check elapsed >= 4.0
      for label in labels:
        assertTreeShapeAndCleanup(treeRecords, sentinelRecord, label)
      assertOneGlobalGracePhase(cleanupTracePath,
        labels.mapIt(recordFor(treeRecords, "root", it).processGroup))
      stopExactFixtureProcess(sentinelProcess, sentinelPid)
      sentinelCleanupPending = false

      ensureCleanupSafe(fileExists(summary),
        "SIGINT runner wrote no summary (exit " & $exitCode & ")")
      let report = parseFile(summary)
      check report{"summary"}{"total"}.getInt(-1) == 3
      check report{"summary"}{"passed"}.getInt(-1) == 0
      # The three cases were killed by the runner's OWN shutdown, so nothing
      # was observed about them: since af96ebd45 (#296, "A run that was cut
      # short must not report its survivors as failures") they are ERROR
      # with `cancelled: true`, never `failed`. This case predates that
      # contract and still asserted the old FAIL count.
      check report{"summary"}{"failed"}.getInt(-1) == 0
      check report{"summary"}{"harness_errors"}.getInt(-1) == 3
      check report{"summary"}{"cancelled"}.getInt(-1) == 3
      check report{"summary"}{"cut_short"}.getBool(false)
      check report{"summary"}{"skipped"}.getInt(-1) == 0

    test "post-reap cleanup uses only exact token ownership":
      let root = repoRoot()
      let runner = root / "build" / "bin" / "repro_test_runner"
      require fileExists(runner)

      let scratch = createTempDir("runner-detached-sidecar-", "")
      defer: removeDir(scratch)
      let binDir = scratch / "bin"
      createDir(binDir)
      let fixture = binDir / "t_detached_process_sidecar"
      compileFixture(root, scratch, fixture)

      let sentinelPath = scratch / "sentinel.csv"
      let sentinelProcess = startSentinel(fixture, sentinelPath)
      let sentinelPid = sentinelProcess.processID
      var sentinelCleanupPending = true
      defer:
        if sentinelCleanupPending:
          stopExactFixtureProcess(sentinelProcess, sentinelPid)
      var sentinelRecord: ProcessRecord
      let sentinelRecords = waitForRoles(sentinelPath, ["sentinel"])
      ensureCleanupSafe(sentinelRecords.len == 1,
        "unrelated normal-completion sentinel did not become ready")
      sentinelRecord = recordFor(sentinelRecords, "sentinel")

      let treePath = scratch / "sidecar.csv"
      let cleanupTracePath = scratch / "cleanup-trace.log"
      let priorMode = getEnv("REPRO_TREE_MODE")
      let hadMode = existsEnv("REPRO_TREE_MODE")
      putEnv("REPRO_TREE_MODE", "detached-sidecar")
      putEnv("REPRO_TREE_RECORD", treePath)
      putEnv("REPRO_TEST_RUNNER_CLEANUP_TRACE", cleanupTracePath)
      defer:
        delEnv("REPRO_TREE_RECORD")
        delEnv("REPRO_TEST_RUNNER_CLEANUP_TRACE")
        if hadMode:
          putEnv("REPRO_TREE_MODE", priorMode)
        else:
          delEnv("REPRO_TREE_MODE")

      let summary = scratch / "summary.json"
      let started = epochTime()
      let execution = execCmdEx(
        quoteShell(runner) & " " &
          runnerArgs(binDir, summary, scratch / "results", 30).
            mapIt(quoteShell(it)).join(" "),
        workingDir = root)
      let elapsed = epochTime() - started
      if execution.exitCode != 0:
        checkpoint(execution.output)
      check execution.exitCode == 0
      check elapsed >= 4.0
      check elapsed < 15.0

      let records = waitForRoles(treePath, ["root", "sidecar"])
      ensureCleanupSafe(records.len >= 2,
        "detached sidecar records were incomplete")
      let rootRecord = recordFor(records, "root")
      let sidecar = recordFor(records, "sidecar")
      check sidecar.processGroup == sidecar.pid
      check waitForProcessesGone([sidecar])
      check canBindLoopback(sidecar.port)
      check processExists(sentinelRecord.pid)
      check not canBindLoopback(sentinelRecord.port)

      # The production cleanup trace proves the detached exact-token sidecar
      # remained after the supervisor was synchronously reaped, then was
      # signalled through token ownership in a later verification phase. A
      # group attempt after the reap would reintroduce the PID/PGID reuse race
      # this scenario guards.
      ensureCleanupSafe(fileExists(cleanupTracePath),
        "production cleanup trace was not written")
      let cleanupEvents = readFile(cleanupTracePath).splitLines()
      let groupKillMarker =
        "group-signal-attempt group=" & $rootRecord.processGroup &
        " signal=" & $SIGKILL
      let anchorReapedMarker =
        "anchor-reaped group=" & $rootRecord.processGroup
      let ownerKillPrefix =
        "owner-signal-attempt group=" & $rootRecord.processGroup & " "
      var groupKillAt = -1
      var anchorReapedAt = -1
      var ownerKillAt = -1
      for index, event in cleanupEvents:
        if event == groupKillMarker and groupKillAt < 0:
          groupKillAt = index
        if event == anchorReapedMarker and anchorReapedAt < 0:
          anchorReapedAt = index
        if event.startsWith(ownerKillPrefix) and
            event.endsWith("signal=" & $SIGKILL) and ownerKillAt < 0:
          ownerKillAt = index
      check groupKillAt >= 0
      check anchorReapedAt > groupKillAt
      check ownerKillAt > anchorReapedAt
      if anchorReapedAt >= 0:
        for index in (anchorReapedAt + 1) ..< cleanupEvents.len:
          check cleanupEvents[index] != groupKillMarker

      stopExactFixtureProcess(sentinelProcess, sentinelPid)
      sentinelCleanupPending = false

      ensureCleanupSafe(fileExists(summary), "runner wrote no summary")
      let report = parseFile(summary)
      check report{"summary"}{"total"}.getInt(-1) == 1
      check report{"summary"}{"passed"}.getInt(-1) == 1
      check report{"summary"}{"failed"}.getInt(-1) == 0
      check report{"summary"}{"skipped"}.getInt(-1) == 0

    test "final retry never signals a synchronously reaped process group":
      let root = repoRoot()
      let runner = root / "build" / "bin" / "repro_test_runner"
      require fileExists(runner)

      let scratch = createTempDir("runner-post-reap-retry-", "")
      defer: removeDir(scratch)
      let binDir = scratch / "bin"
      createDir(binDir)
      let fixture = binDir / "t_post_reap_retry"
      compileFixture(root, scratch, fixture)

      let treePath = scratch / "tree.csv"
      let tokenPath = scratch / "owner-token"
      let continuePath = scratch / "continue"
      let cleanupTracePath = scratch / "cleanup-trace.log"
      putEnv("REPRO_TREE_MODE", "owner-token-handshake")
      putEnv("REPRO_TREE_RECORD", treePath)
      putEnv("REPRO_TREE_TOKEN_FILE", tokenPath)
      putEnv("REPRO_TREE_CONTINUE_FILE", continuePath)
      putEnv("REPRO_TEST_RUNNER_CLEANUP_TRACE", cleanupTracePath)
      defer:
        delEnv("REPRO_TREE_MODE")
        delEnv("REPRO_TREE_RECORD")
        delEnv("REPRO_TREE_TOKEN_FILE")
        delEnv("REPRO_TREE_CONTINUE_FILE")
        delEnv("REPRO_TEST_RUNNER_CLEANUP_TRACE")

      let summary = scratch / "summary.json"
      let runnerProcess = startProcess(runner,
        workingDir = root,
        args = runnerArgs(binDir, summary, scratch / "results", 60),
        options = {poStdErrToStdOut})
      # The runner snapshots its trace path before spawning any test. Remove
      # it from this controller environment so the unrelated churner cannot
      # inherit or forge cleanup events.
      delEnv("REPRO_TEST_RUNNER_CLEANUP_TRACE")
      defer:
        if runnerProcess.peekExitCode() == -1:
          try:
            runnerProcess.kill()
            discard runnerProcess.waitForExit()
          except CatchableError:
            discard
        close(runnerProcess)

      let tokenDeadline = epochTime() + 10.0
      while epochTime() < tokenDeadline and not fileExists(tokenPath):
        sleep(20)
      ensureCleanupSafe(fileExists(tokenPath),
        "post-reap retry fixture did not publish its owner token")
      let ownerToken = readFile(tokenPath)
      ensureCleanupSafe(ownerToken.len > 20,
        "post-reap retry fixture published an invalid owner token")
      let tokenSuffix = "-" & $runnerProcess.processID & "-1"
      ensureCleanupSafe(ownerToken.endsWith(tokenSuffix),
        "post-reap retry owner token did not identify its runner namespace")
      let stateDirName =
        ownerToken[0 ..< ownerToken.len - tokenSuffix.len]
      let stateDir = getTempDir() / stateDirName
      ensureCleanupSafe(dirExists(stateDir),
        "runner process-group state namespace was not present")
      check getFilePermissions(stateDir) ==
        {fpUserRead, fpUserWrite, fpUserExec}

      # Replenish a real exact-token owner until the runner's final reaper
      # has begun its retry. The first cleanup therefore fails after reaping
      # its supervisor; the runner's final fail-closed reaper then retries
      # after replenishment stops.
      let stopPath = scratch / "churner-stop"
      let churner = startTokenChurner(
        fixture, treePath, ownerToken, stopPath)
      let churnerPid = churner.processID
      var churnerCleanupPending = true
      defer:
        if churnerCleanupPending:
          stopExactFixtureProcess(churner, churnerPid)
      let ready = waitForRoles(treePath, ["root", "churner"])
      ensureCleanupSafe(ready.anyIt(it.role == "root"),
        "post-reap retry root did not become ready")
      ensureCleanupSafe(ready.anyIt(it.role == "churner"),
        "post-reap retry churner did not become ready")
      let rootRecord = recordFor(ready, "root")
      let churnerRecord = recordFor(ready, "churner")
      check churnerRecord.processGroup == churnerRecord.pid
      check churnerRecord.processGroup != rootRecord.processGroup

      writeFile(continuePath, "continue\n")
      let (exitCode, retryObserved) = awaitRunnerReleasingChurner(
        runnerProcess, cleanupTracePath, stopPath, rootRecord.processGroup,
        60.0)
      if exitCode == -1:
        checkpoint("post-reap retry runner exceeded its controller deadline")
      if exitCode != 1 or not retryObserved:
        checkpoint("cleanup trace:\n" &
          (if fileExists(cleanupTracePath): readFile(cleanupTracePath)
           else: "<absent>"))
      check exitCode == 1
      # The first cleanup failed and the final reaper retried: the trace
      # carries a TERM-phase owner snapshot after the anchor reap.
      check retryObserved

      let allRecords = parseRecords(treePath)
      let forgedOwners = allRecords.filterIt(it.role == "forged-owner")
      check forgedOwners.len > 0
      check waitForProcessesGone(forgedOwners)
      for owner in forgedOwners:
        check canBindLoopback(owner.port)
      check processExists(churnerRecord.pid)
      check not canBindLoopback(churnerRecord.port)

      ensureCleanupSafe(fileExists(cleanupTracePath),
        "post-reap retry cleanup trace was not written")
      let cleanupEvents = readFile(cleanupTracePath).splitLines()
      let groupKillMarker =
        "group-signal-attempt group=" & $rootRecord.processGroup &
        " signal=" & $SIGKILL
      let anchorReapedMarker =
        "anchor-reaped group=" & $rootRecord.processGroup
      var groupKillAt = -1
      var anchorReapedAt = -1
      for index, event in cleanupEvents:
        if event == groupKillMarker and groupKillAt < 0:
          groupKillAt = index
        if event == anchorReapedMarker and anchorReapedAt < 0:
          anchorReapedAt = index
      check groupKillAt >= 0
      check anchorReapedAt > groupKillAt
      if anchorReapedAt >= 0:
        for index in (anchorReapedAt + 1) ..< cleanupEvents.len:
          check not cleanupEvents[index].startsWith(
            "group-signal-attempt group=" & $rootRecord.processGroup & " ")

      stopExactFixtureProcess(churner, churnerPid)
      churnerCleanupPending = false

      ensureCleanupSafe(fileExists(summary), "runner wrote no summary")
      let report = parseFile(summary)
      check report{"summary"}{"total"}.getInt(-1) == 1
      check report{"summary"}{"passed"}.getInt(-1) == 0
      check report{"summary"}{"failed"}.getInt(-1) == 1
      check report{"summary"}{"skipped"}.getInt(-1) == 0
      check ownerToken notin $report
      check ownerToken notin readFile(cleanupTracePath)

    test "a refused per-case PASS document never overturns the refusal":
      # The guard this pins lives in ``runOneProtocol``: a refused case is
      # excluded from the result-document read entirely.
      #
      # Why it cannot be left to the exit code. This fixture is a
      # CONFORMING case up to the leak — it writes a complete
      # ``{"status":"PASS"}`` document (which is what the std/unittest fork
      # does, from ``testEnded``, i.e. before the process exits) and then
      # exits 0. If that document were read, it would win, and the case
      # would be reported PASS: precisely the fail-open the refusal exists
      # to prevent, since a run whose test leaked live processes past a
      # bounded kill would go green.
      #
      # The second half is just as load-bearing. On a refusal the runner
      # never collected an exit code, so ``exitCode`` still holds its
      # initial 1 while the refusal branch has already set the verdict to
      # FAIL. Reading the document there does not merely overturn the
      # verdict — it also fabricates a ``status_disagreement`` between a
      # PASS document and an exit code that was never observed, i.e. a
      # protocol-violation report against a binary that violated nothing.
      # So this test asserts BOTH: the refusal stands, and it invents no
      # disagreement.
      #
      # The whole-binary path (``runWholeBinary``) cannot cover any of
      # this: it has no result-document read at all, which is why the
      # other scenarios in this file leave the guard untested.
      let root = repoRoot()
      let runner = root / "build" / "bin" / "repro_test_runner"
      require fileExists(runner)

      let scratch = createTempDir("runner-refusal-document-", "")
      defer: removeDir(scratch)
      let binDir = scratch / "bin"
      createDir(binDir)
      let fixture = binDir / "t_refusal_result_document"
      compileFixtureSource(root, scratch, "t_refusal_result_document.nim",
        ProtocolRefusalFixtureSource, fixture)

      let treePath = scratch / "tree.csv"
      let tokenPath = scratch / "owner-token"
      let continuePath = scratch / "continue"
      let cleanupTracePath = scratch / "cleanup-trace.log"
      putEnv("REPRO_TREE_RECORD", treePath)
      putEnv("REPRO_TREE_TOKEN_FILE", tokenPath)
      putEnv("REPRO_TREE_CONTINUE_FILE", continuePath)
      putEnv("REPRO_TEST_RUNNER_CLEANUP_TRACE", cleanupTracePath)
      defer:
        delEnv("REPRO_TREE_RECORD")
        delEnv("REPRO_TREE_TOKEN_FILE")
        delEnv("REPRO_TREE_CONTINUE_FILE")
        delEnv("REPRO_TEST_RUNNER_CLEANUP_TRACE")

      let summary = scratch / "summary.json"
      let runnerProcess = startProcess(runner,
        workingDir = root,
        args = runnerArgs(binDir, summary, scratch / "results", 60),
        options = {poStdErrToStdOut})
      # As in the post-reap-retry case: the runner snapshots its trace path
      # at start-up, and the churner must not inherit it.
      delEnv("REPRO_TEST_RUNNER_CLEANUP_TRACE")
      defer:
        if runnerProcess.peekExitCode() == -1:
          try:
            runnerProcess.kill()
            discard runnerProcess.waitForExit()
          except CatchableError:
            discard
        close(runnerProcess)

      let tokenDeadline = epochTime() + 60.0
      while epochTime() < tokenDeadline and not fileExists(tokenPath):
        sleep(20)
      ensureCleanupSafe(fileExists(tokenPath),
        "refusal fixture did not publish its owner token")
      let ownerToken = readFile(tokenPath)
      ensureCleanupSafe(ownerToken.len > 20,
        "refusal fixture published an invalid owner token")

      # Same replenishing churner as the post-reap-retry scenario: real
      # exact-token owners, outside the runner-owned group, alive past the
      # runner's bounded TERM grace and post-KILL verification window and
      # released only once the final reaper has begun its retry.
      let stopPath = scratch / "churner-stop"
      let churner = startTokenChurner(fixture, treePath, ownerToken,
        stopPath)
      let churnerPid = churner.processID
      var churnerCleanupPending = true
      defer:
        if churnerCleanupPending:
          stopExactFixtureProcess(churner, churnerPid)
      let ready = waitForRoles(treePath, ["root", "churner"])
      ensureCleanupSafe(ready.anyIt(it.role == "root"),
        "refusal fixture case did not become ready")
      ensureCleanupSafe(ready.anyIt(it.role == "churner"),
        "refusal churner did not become ready")
      let rootRecord = recordFor(ready, "root")
      let churnerRecord = recordFor(ready, "churner")
      check churnerRecord.processGroup == churnerRecord.pid
      check churnerRecord.processGroup != rootRecord.processGroup

      # Release the case: it writes its PASS document and exits 0 while the
      # churner is still replenishing owners.
      writeFile(continuePath, "continue\n")
      let (exitCode, retryObserved) = awaitRunnerReleasingChurner(
        runnerProcess, cleanupTracePath, stopPath, rootRecord.processGroup,
        60.0)
      if exitCode != 1 or not retryObserved:
        checkpoint("cleanup trace:\n" &
          (if fileExists(cleanupTracePath): readFile(cleanupTracePath)
           else: "<absent>"))
      check exitCode == 1
      check retryObserved

      let allRecords = parseRecords(treePath)
      let forgedOwners = allRecords.filterIt(it.role == "forged-owner")
      check forgedOwners.len > 0
      check waitForProcessesGone(forgedOwners)
      check processExists(churnerRecord.pid)
      stopExactFixtureProcess(churner, churnerPid)
      churnerCleanupPending = false

      ensureCleanupSafe(fileExists(summary), "runner wrote no summary")
      let report = parseFile(summary)
      let entry = report{"tests"}[0]
      # The verdict: FAIL, and counted where a gate looks for defects.
      check entry{"status"}.getStr("") == "FAIL"
      check report{"summary"}{"total"}.getInt(-1) == 1
      check report{"summary"}{"passed"}.getInt(-1) == 0
      check report{"summary"}{"failed"}.getInt(-1) == 1
      check report{"summary"}{"skipped"}.getInt(-1) == 0
      check report{"summary"}{"harness_errors"}.getInt(-1) == 0
      # A refusal is not a protocol violation by the binary. Nothing may be
      # reported as a disagreement — per case or in the aggregate.
      check not entry.hasKey("status_disagreement")
      check report{"summary"}{"status_disagreements"}.getInt(-1) == 0
      # The reason, on the record.
      check "exact owner-token processes survived bounded cleanup" in
        entry{"stdout"}.getStr("")

      # The document really was written, really says PASS, and really was
      # NOT consumed. Without these three the test could pass for the
      # trivial reason that the fixture never produced a document at all.
      let documentPath = entry{"result_file"}.getStr("")
      check documentPath.len > 0
      require fileExists(documentPath)
      let document = parseFile(documentPath)
      check document{"status"}.getStr("") == "PASS"
      check document{"duration_ms"}.getInt(-1) == 4242
      # The runner's own clock, never the document's field: reading the
      # document would have adopted 4242 here.
      check entry{"duration_ms"}.getInt(-1) != 4242
      # Nor did any other field of that document reach the report.
      check not entry.hasKey("checkpoints")
      check not entry.hasKey("skip_reason")

    test "TERM-spawned detached replacement is gone before reporting PASS":
      let root = repoRoot()
      let runner = root / "build" / "bin" / "repro_test_runner"
      require fileExists(runner)

      let scratch = createTempDir("runner-respawn-sidecar-", "")
      defer: removeDir(scratch)
      let binDir = scratch / "bin"
      createDir(binDir)
      let fixture = binDir / "t_respawn_process_sidecar"
      compileFixture(root, scratch, fixture)

      let treePath = scratch / "respawn.csv"
      let priorMode = getEnv("REPRO_TREE_MODE")
      let hadMode = existsEnv("REPRO_TREE_MODE")
      putEnv("REPRO_TREE_MODE", "detached-respawn")
      putEnv("REPRO_TREE_RECORD", treePath)
      defer:
        delEnv("REPRO_TREE_RECORD")
        if hadMode:
          putEnv("REPRO_TREE_MODE", priorMode)
        else:
          delEnv("REPRO_TREE_MODE")

      let summary = scratch / "summary.json"
      let execution = execCmdEx(
        quoteShell(runner) & " " &
          runnerArgs(binDir, summary, scratch / "results", 30).
            mapIt(quoteShell(it)).join(" "),
        workingDir = root)
      if execution.exitCode != 0:
        checkpoint(execution.output)
      check execution.exitCode == 0

      let records = waitForRoles(treePath,
        ["root", "respawner", "replacement"])
      require records.len >= 3
      let respawner = recordFor(records, "respawner")
      let replacement = recordFor(records, "replacement")
      check respawner.processGroup == respawner.pid
      check replacement.processGroup == respawner.processGroup
      # No retry here: summary publication itself is the cleanup barrier.
      check not processExists(respawner.pid)
      check not processExists(replacement.pid)
      check canBindLoopback(respawner.port)
      check canBindLoopback(replacement.port)

      ensureCleanupSafe(fileExists(summary), "runner wrote no summary")
      let report = parseFile(summary)
      check report{"summary"}{"total"}.getInt(-1) == 1
      check report{"summary"}{"passed"}.getInt(-1) == 1
      check report{"summary"}{"failed"}.getInt(-1) == 0
      check report{"summary"}{"skipped"}.getInt(-1) == 0

    test "argv token collision is not treated as environment ownership":
      let root = repoRoot()
      let runner = root / "build" / "bin" / "repro_test_runner"
      require fileExists(runner)

      let scratch = createTempDir("runner-owner-argv-collision-", "")
      defer: removeDir(scratch)
      let binDir = scratch / "bin"
      createDir(binDir)
      let fixture = binDir / "t_owner_token_handshake"
      compileFixture(root, scratch, fixture)

      let treePath = scratch / "tree.csv"
      let tokenPath = scratch / "owner-token"
      let continuePath = scratch / "continue"
      putEnv("REPRO_TREE_MODE", "owner-token-handshake")
      putEnv("REPRO_TREE_RECORD", treePath)
      putEnv("REPRO_TREE_TOKEN_FILE", tokenPath)
      putEnv("REPRO_TREE_CONTINUE_FILE", continuePath)
      defer:
        delEnv("REPRO_TREE_MODE")
        delEnv("REPRO_TREE_RECORD")
        delEnv("REPRO_TREE_TOKEN_FILE")
        delEnv("REPRO_TREE_CONTINUE_FILE")

      let summary = scratch / "summary.json"
      let runnerProcess = startProcess(runner,
        workingDir = root,
        args = runnerArgs(binDir, summary, scratch / "results", 30),
        options = {poStdErrToStdOut})
      defer:
        if runnerProcess.peekExitCode() == -1:
          try:
            runnerProcess.kill()
            discard runnerProcess.waitForExit()
          except CatchableError:
            discard
        close(runnerProcess)

      let tokenDeadline = epochTime() + 10.0
      while epochTime() < tokenDeadline and not fileExists(tokenPath):
        sleep(20)
      ensureCleanupSafe(fileExists(tokenPath),
        "owner-token handshake did not publish its token")
      let ownerToken = readFile(tokenPath)
      ensureCleanupSafe(ownerToken.len > 20,
        "owner-token handshake published an invalid token")

      let collisionPath = scratch / "collision.csv"
      let collisionProcess =
        startArgvCollisionSentinel(fixture, collisionPath, ownerToken)
      let collisionPid = collisionProcess.processID
      var collisionCleanupPending = true
      defer:
        if collisionCleanupPending:
          stopExactFixtureProcess(collisionProcess, collisionPid)
      var collisionRecord: ProcessRecord
      let collisionRecords =
        waitForRoles(collisionPath, ["argv-collision"])
      ensureCleanupSafe(collisionRecords.len == 1,
        "argv-collision sentinel did not become ready")
      collisionRecord = recordFor(collisionRecords, "argv-collision")

      writeFile(continuePath, "continue\n")
      var exitCode = -1
      let deadline = epochTime() + 15.0
      while epochTime() < deadline:
        exitCode = runnerProcess.peekExitCode()
        if exitCode != -1:
          break
        sleep(20)

      check exitCode == 0
      check processExists(collisionRecord.pid)
      check not canBindLoopback(collisionRecord.port)
      stopExactFixtureProcess(collisionProcess, collisionPid)
      collisionCleanupPending = false

      ensureCleanupSafe(fileExists(summary), "runner wrote no summary")
      let report = parseFile(summary)
      check report{"summary"}{"total"}.getInt(-1) == 1
      check report{"summary"}{"passed"}.getInt(-1) == 1
      check report{"summary"}{"failed"}.getInt(-1) == 0
      check report{"summary"}{"skipped"}.getInt(-1) == 0

    test "actual daemon launch and restart remain owned without leaking to actions":
      let root = repoRoot()
      let runner = root / "build" / "bin" / "repro_test_runner"
      let repro = root / "build" / "bin" / addFileExt("repro", ExeExt)
      let engine = root / "build" / "bin" / reprobuildEngineExeName()
      require fileExists(runner)
      require fileExists(repro)
      require fileExists(engine)

      let scratch = createTempDir("runner-actual-daemon-", "")
      let endpoint = "/tmp/repro-owner-daemon-" &
        $getCurrentProcessId() & ".sock"
      defer:
        # Asks the runtime for the name rather than restating the
        # derivation: this teardown stopped the wrong unit the moment the
        # derivation stopped being the endpoint's basename, and a teardown
        # that silently stops nothing is how the leak this suite is about
        # gets re-created.
        var unitConfig = defaultUserDaemonConfig(devMode = false)
        unitConfig.endpoint = endpoint
        when defined(macosx):
          discard execCmdEx("launchctl bootout " &
            quoteShell("gui/" & $getuid() & "/" & launchdLabel(unitConfig)))
        elif defined(linux):
          discard execCmdEx("systemctl --user stop " &
            quoteShell(systemdUnitName(unitConfig)))
        try:
          removeFile(endpoint)
        except OSError:
          discard
        removeDir(scratch)

      let binDir = scratch / "bin"
      createDir(binDir)
      let fixture = binDir / "t_actual_daemon_boundary"
      compileFixture(root, scratch, fixture)

      let recordsPath = scratch / "actual-daemon.csv"
      let tokenPath = scratch / "owner-token"
      let continuePath = scratch / "continue"
      putEnv("REPRO_TREE_MODE", "actual-daemon-boundary")
      putEnv("REPRO_TREE_RECORD", recordsPath)
      putEnv("REPRO_TREE_TOKEN_FILE", tokenPath)
      putEnv("REPRO_TREE_CONTINUE_FILE", continuePath)
      putEnv("REPRO_ACTUAL_REPRO_BIN", repro)
      putEnv("REPRO_ACTUAL_ENGINE_BIN", engine)
      putEnv("REPRO_ACTUAL_DAEMON_ROOT", scratch / "daemon")
      putEnv("REPRO_ACTUAL_DAEMON_ENDPOINT", endpoint)
      defer:
        delEnv("REPRO_TREE_MODE")
        delEnv("REPRO_TREE_RECORD")
        delEnv("REPRO_TREE_TOKEN_FILE")
        delEnv("REPRO_TREE_CONTINUE_FILE")
        delEnv("REPRO_ACTUAL_REPRO_BIN")
        delEnv("REPRO_ACTUAL_ENGINE_BIN")
        delEnv("REPRO_ACTUAL_DAEMON_ROOT")
        delEnv("REPRO_ACTUAL_DAEMON_ENDPOINT")

      let summary = scratch / "summary.json"
      let runnerProcess = startProcess(runner,
        workingDir = root,
        args = runnerArgs(binDir, summary, scratch / "results", 120),
        options = {poStdErrToStdOut})
      defer:
        if runnerProcess.peekExitCode() == -1:
          try:
            runnerProcess.kill()
            discard runnerProcess.waitForExit()
          except CatchableError:
            discard
        close(runnerProcess)

      let tokenDeadline = epochTime() + 10.0
      while epochTime() < tokenDeadline and not fileExists(tokenPath):
        sleep(20)
      ensureCleanupSafe(fileExists(tokenPath),
        "actual daemon fixture did not publish its owner token")
      let ownerToken = readFile(tokenPath)
      ensureCleanupSafe(ownerToken.len > 20,
        "actual daemon fixture published an invalid owner token")

      let collisionPath = scratch / "collision.csv"
      let collisionProcess =
        startArgvCollisionSentinel(fixture, collisionPath, ownerToken)
      let collisionPid = collisionProcess.processID
      var collisionCleanupPending = true
      defer:
        if collisionCleanupPending:
          stopExactFixtureProcess(collisionProcess, collisionPid)
      var collisionRecord: ProcessRecord
      let collisionRecords =
        waitForRoles(collisionPath, ["argv-collision"])
      ensureCleanupSafe(collisionRecords.len == 1,
        "actual daemon argv-collision sentinel did not become ready")
      collisionRecord = recordFor(collisionRecords, "argv-collision")

      writeFile(continuePath, "continue\n")
      var exitCode = -1
      let deadline = epochTime() + 180.0
      while epochTime() < deadline:
        exitCode = runnerProcess.peekExitCode()
        if exitCode != -1:
          break
        sleep(50)
      if exitCode != 0 and runnerProcess.outputStream != nil:
        checkpoint(drainStream(runnerProcess.outputStream))
      if exitCode != 0 and fileExists(summary):
        let failedReport = parseFile(summary)
        checkpoint("actual daemon fixture exit=" &
          $failedReport{"tests"}[0]{"exitCode"}.getInt(-1))
        checkpoint(failedReport{"tests"}[0]{"stdout"}.getStr(""))
      check exitCode == 0
      # This exact argv-only collision must outlive runner cleanup. The
      # unconditional exact-identity defer above removes it afterward even if
      # any subsequent assertion aborts this test.
      check processExists(collisionRecord.pid)
      check not canBindLoopback(collisionRecord.port)
      stopExactFixtureProcess(collisionProcess, collisionPid)
      collisionCleanupPending = false

      var expectedRoles =
        @["root", "supervisor", "daemon-initial", "daemon-restarted"]
      when defined(linux):
        expectedRoles.add("build-worker")
      let records = waitForRoles(recordsPath, expectedRoles)
      require records.len >= expectedRoles.len
      let supervisor = recordFor(records, "supervisor")
      let initial = recordFor(records, "daemon-initial")
      let restarted = recordFor(records, "daemon-restarted")
      check initial.pid != restarted.pid
      check not processExists(supervisor.pid)
      check not processExists(initial.pid)
      # Summary publication itself is the exact-owner cleanup barrier.
      check not processExists(restarted.pid)
      when defined(linux):
        let buildWorker = recordFor(records, "build-worker")
        check not processExists(buildWorker.pid)

      ensureCleanupSafe(fileExists(summary), "runner wrote no summary")
      let report = parseFile(summary)
      check report{"summary"}{"total"}.getInt(-1) == 1
      check report{"summary"}{"passed"}.getInt(-1) == 1
      check report{"summary"}{"failed"}.getInt(-1) == 0
      check report{"summary"}{"skipped"}.getInt(-1) == 0
      check ownerToken notin $report

      let daemonRoot = scratch / "daemon"
      let daemonLog = daemonRoot / "state" / "logs" / "repro-daemon.log"
      require fileExists(daemonLog)
      check ownerToken notin readFile(daemonLog)
      when not defined(linux):
        require fileExists(
          daemonRoot / "owner-environment-project" / "build" /
            "owner-environment.txt")
        check readFile(
          daemonRoot / "owner-environment-project" / "build" /
            "owner-environment.txt") == "absent\n"

      let launchdDir = daemonRoot / "state" / "launchd"
      if dirExists(launchdDir):
        for path in walkDirRec(launchdDir):
          check not path.endsWith(".plist")
      let actionCache = daemonRoot / "action-cache"
      if dirExists(actionCache):
        for path in walkDirRec(actionCache):
          if fileExists(path):
            check ownerToken notin readFile(path)

    test "SIGTERM to runner cleans every owned group before signal exit":
      let root = repoRoot()
      let runner = root / "build" / "bin" / "repro_test_runner"
      require fileExists(runner)

      let scratch = createTempDir("runner-group-interrupt-", "")
      defer: removeDir(scratch)
      let binDir = scratch / "bin"
      createDir(binDir)
      let fixture = binDir / "t_timeout_process_tree"
      compileFixture(root, scratch, fixture)

      let sentinelPath = scratch / "sentinel.csv"
      let sentinelProcess = startSentinel(fixture, sentinelPath)
      let sentinelPid = sentinelProcess.processID
      var sentinelCleanupPending = true
      defer:
        if sentinelCleanupPending:
          stopExactFixtureProcess(sentinelProcess, sentinelPid)
      var sentinelRecord: ProcessRecord
      let sentinelRecords = waitForRoles(sentinelPath, ["sentinel"])
      ensureCleanupSafe(sentinelRecords.len == 1,
        "unrelated SIGTERM sentinel did not become ready")
      sentinelRecord = recordFor(sentinelRecords, "sentinel")

      let treePath = scratch / "tree.csv"
      let cleanupTracePath = scratch / "cleanup-trace.log"
      putEnv("REPRO_TREE_RECORD", treePath)
      putEnv("REPRO_TEST_RUNNER_CLEANUP_TRACE", cleanupTracePath)
      defer:
        delEnv("REPRO_TREE_RECORD")
        delEnv("REPRO_TEST_RUNNER_CLEANUP_TRACE")
      let summary = scratch / "summary.json"
      let runnerProcess = startProcess(runner,
        workingDir = root,
        args = runnerArgs(binDir, summary, scratch / "results", 30),
        options = {poStdErrToStdOut})

      var exitCode = -1
      var elapsed = 0.0
      var treeRecords: seq[ProcessRecord]
      var runnerOutput = ""
      try:
        treeRecords = waitForRoles(treePath,
          ["root", "child", "grandchild"])
        ensureCleanupSafe(treeRecords.len >= 3,
          "SIGTERM owned tree did not become ready")
        let started = epochTime()
        discard kill(Pid(runnerProcess.processID), SIGTERM)
        let deadline = epochTime() + InterruptHangGuardSec
        while epochTime() < deadline:
          exitCode = runnerProcess.peekExitCode()
          if exitCode != -1:
            break
          sleep(20)
        elapsed = epochTime() - started
        if exitCode == -1:
          try:
            runnerProcess.kill()
            discard runnerProcess.waitForExit()
          except CatchableError:
            discard
      finally:
        if runnerProcess.peekExitCode() == -1:
          try:
            runnerProcess.kill()
            discard runnerProcess.waitForExit()
          except CatchableError:
            discard
        if exitCode == -1:
          killOrphanedTrees(treePath)
        runnerOutput = availableRunnerOutput(runnerProcess)
        close(runnerProcess)

      if exitCode != 128 + int(SIGTERM):
        checkpoint("runner exit " & $exitCode & " after " & $elapsed &
          "s; output:\n" & runnerOutput)
      check exitCode == 128 + int(SIGTERM)
      check elapsed >= 4.0
      assertTreeShapeAndCleanup(treeRecords, sentinelRecord)
      assertOneGlobalGracePhase(cleanupTracePath,
        [recordFor(treeRecords, "root").processGroup])
      stopExactFixtureProcess(sentinelProcess, sentinelPid)
      sentinelCleanupPending = false

      ensureCleanupSafe(fileExists(summary),
        "SIGTERM runner wrote no summary (exit " & $exitCode & ")")
      let report = parseFile(summary)
      check report{"summary"}{"total"}.getInt(-1) == 1
      check report{"summary"}{"passed"}.getInt(-1) == 0
      # Cancelled by the runner's shutdown, so ERROR, not FAIL — the #296
      # contract (af96ebd45); see the SIGINT case above.
      check report{"summary"}{"failed"}.getInt(-1) == 0
      check report{"summary"}{"harness_errors"}.getInt(-1) == 1
      check report{"summary"}{"cancelled"}.getInt(-1) == 1
      check report{"summary"}{"cut_short"}.getBool(false)
      check report{"summary"}{"skipped"}.getInt(-1) == 0
