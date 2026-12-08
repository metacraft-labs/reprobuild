## Shared pieces of the cases that run `repro build` inside another
## supervised tree: under a `runquota run` or `runquota acquire` lease, or
## inside a `runquota jobserver` bridge.
##
## NOTHING HERE IS A MOCK. The daemon is the real `runquotad` on an endpoint
## the case owns (`startLoggedDaemon`), the outer
## supervisor is the shipped `runquota` CLI, and the build is the real
## `repro` binary building a recipe written by the case.
##
## WHAT IS OBSERVED, AND HOW. Two observers, so that a lease the build held
## for a moment cannot slip between them:
##
## * A POLLER in the test process runs `runquota leases --json` every
##   ~100 ms for as long as the outer command runs and keeps every answer.
##   "No second host lease is ever held" is read from all of them: a lease
##   whose `parent_lease_id` is 0 is one the host ledger holds (or queues).
## * The ACTION itself runs `runquota leases --json` while it holds whatever
##   the engine gave it, and records the RunQuota variables it received. That
##   snapshot is taken at the one moment the action's own lease must exist.
##
## A NESTED CLIENT THAT WAITS FOR EVER IS THE FAILURE UNDER TEST. The outer
## command runs under a bound (`runBounded`); when it runs out, the daemon
## the case started is stopped, which ends every client still waiting on it,
## and the run reads as timed out.
##
## ISOLATION. Every variable through which an enclosing supervisor could
## reach the clients under test is removed from this process first
## (`scrubInheritedSupervisor`). The suite is normally run under
## `runquota run`, so without that the cases would measure their runner.
##
## AND ONE CASE CANNOT REACH THE NEXT. A case that runs out of its bound
## leaves a build half done, and a nested client of that build would hold
## or recharge leases in the next case's daemon. So:
##
## * each daemon gets a socket directory of its own (`startLoggedDaemon`),
##   never one named after the test process alone, which every case of the
##   file shared: a daemon reloads the lease ledger it finds beside its
##   socket (`<socket>.leases`) and recharges the leases whose holders
##   still run;
## * `stop` removes that ledger with the socket;
## * the outer command runs as the leader of a process group of its own
##   (`runBounded`), and the whole group is killed when the case ends, so
##   nothing the command started outlives it. (The engine gives each
##   external action a group of its own; those are the engine's to end.)

import std/[json, monotimes, os, osproc, strutils, times]
when defined(posix):
  import std/posix

import repro_test_support
import rqe_m15_width_fixture

export rqe_m15_width_fixture.peakConcurrency

const LeaseLedgerSuffix* = ".leases"
  ## The daemon's lease ledger lives at `<socket><suffix>`: runquota's
  ## `runquota_ipc.leaseFileSuffix`.

proc logged(args: openArray[string]; logPath: string): seq[string] =
  ## `args` run through `/bin/sh` with stdout and stderr appended to
  ## `logPath`, the shell replaced by the program (`exec`), so the pid is the
  ## program's. A pipe nobody reads fills: the daemon, which logs every
  ## connection the poller makes, and the build would both block on it.
  @["/bin/sh", "-c", "exec \"$0\" \"$@\" >> " & quoteShell(logPath) &
    " 2>&1"] & @args

proc groupLogged(args: openArray[string]; logPath: string): seq[string] =
  ## `args` run by a `/bin/sh` that WAITS for them, with stdout and stderr
  ## appended to `logPath`, and exits with their status. Unlike `logged`,
  ## the shell is not replaced: started as a group leader, it keeps that
  ## role, and the program it runs is an ordinary member of the group, as
  ## it is when a script runs it. (`; exit $?` after the command keeps a
  ## shell from `exec`ing its last command.)
  @["/bin/sh", "-c", "\"$0\" \"$@\" >> " & quoteShell(logPath) &
    " 2>&1; exit $?"] & @args

when defined(posix):
  proc killGroup*(group: int) =
    ## SIGKILL every member of process group `group`, then wait (up to five
    ## seconds) for it to empty. The group is signalled only while
    ## `kill(-group, 0)` says it has members: a group id is not reissued
    ## while any member lives (as `owned_processes.stopRecordedSessions`).
    if group <= 1 or group == int(getpgrp()):
      return
    if posix.kill(Pid(-group), 0) == 0:
      discard posix.kill(Pid(-group), SIGKILL)
    for _ in 0 ..< 100:
      if posix.kill(Pid(-group), 0) != 0:
        break
      sleep(50)

  proc groupHasMembers*(group: int): bool =
    ## Whether any process is still in process group `group`.
    group > 1 and posix.kill(Pid(-group), 0) == 0

type
  LoggedDaemon* = ref object
    ## A private `runquotad` this case started, and whether it is stopped.
    process: Process
    socket*: string
    stopped: bool

proc stop*(daemon: LoggedDaemon) =
  ## Ends the daemon this case started (its own process handle, never a
  ## lookup by name). SIGTERM first; a daemon that still has clients waiting
  ## on it may not leave on that alone, so after five seconds it is killed.
  ## Idempotent.
  if daemon.stopped:
    return
  daemon.stopped = true
  try:
    daemon.process.terminate()
  except OSError:
    discard
  for _ in 0 ..< 100:
    if not daemon.process.running:
      break
    sleep(50)
  if daemon.process.running:
    try:
      daemon.process.kill()
    except OSError:
      discard
  discard daemon.process.waitForExit()
  daemon.process.close()
  delEnv("RUNQUOTA_SOCKET")
  delEnv("RUNQUOTA_ENDPOINT_SCOPE")
  # The socket AND the lease ledger beside it: a later daemon on this path
  # would reload the ledger and recharge every lease whose holder still
  # runs. The directory is this daemon's alone (`startLoggedDaemon`), so it
  # goes too.
  for path in [daemon.socket, daemon.socket & LeaseLedgerSuffix]:
    try:
      removeFile(path)
    except OSError:
      discard
  when defined(posix):
    # (A Windows endpoint is a pipe name, whose "directory" is the pipe
    # namespace itself.)
    try:
      removeDir(daemon.socket.parentDir)
    except OSError:
      discard

var daemonSerial = 0
  ## How many daemons this process has started: part of each one's name.

proc startLoggedDaemon*(repoRoot: string; cpuMilli: int;
                        extraArgs: openArray[string] = []): LoggedDaemon =
  ## `rqe_m15_width_fixture.startPrivateDaemon`'s daemon (same flags, same
  ## endpoint rules), with its
  ## output in a log file under the temporary directory instead of a pipe
  ## this process would never drain. `extraArgs` go to `runquotad` after
  ## those flags (a case's own `--host-config`, for example).
  ##
  ## Each call gets a socket directory of its own, named after this process
  ## AND a serial: the cases of one file run in one process, and a shared
  ## directory let a case's daemon reload the previous case's lease ledger.
  let daemonBin = requireRunQuotaDaemonBin(repoRoot)
  inc daemonSerial
  let name = "repro-m26-rq-" & $getCurrentProcessId() & "-" & $daemonSerial
  let socketPath = runquotaSocketEndpoint(name)
  # Not beside the socket: the daemon creates that directory itself, after
  # the shell has opened the log.
  let logPath = getTempDir() / (name & ".log")
  putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
  let args = logged(@[daemonBin, "--socket", socketPath,
    "--cpu-milli", $cpuMilli, "--memory-bytes", "34359738368",
    "--no-write-stats"] & @extraArgs, logPath)
  let daemon = startProcess(args[0], args = args[1 .. ^1], options = {})
  putEnv("RUNQUOTA_SOCKET", socketPath)
  for _ in 0 ..< 1200:
    try:
      discard getFileInfo(socketPath, followSymlink = false)
      return LoggedDaemon(process: daemon, socket: socketPath)
    except OSError:
      discard
    if not daemon.running:
      break
    sleep(25)
  daemon.terminate()
  discard daemon.waitForExit()
  daemon.close()
  raise newException(OSError, "runquotad socket did not appear: " &
    socketPath & "\n" & (try: readFile(logPath) except IOError: ""))

const InheritedSupervisorKeys* = ["RUNQUOTA_PARENT_LEASE",
  "RUNQUOTA_PARENT_CPU_MILLI", "RUNQUOTA_PARENT_MEMORY_BYTES",
  "RUNQUOTA_CLASS", "RUNQUOTA_BRIDGE_LEASE",
  "RUNQUOTA_JOBSERVER_FIFO", "RUNQUOTA_JOBSERVER_TREE", "RUNQUOTA_RUN_WIDTH",
  "RUNQUOTA_RUN_STATS_KEY", "MAKEFLAGS", "MFLAGS", "CARGO_MAKEFLAGS",
  "REPROBUILD_NO_RUNQUOTA", "REPROBUILD_MAX_PARALLELISM", "RUNQUOTA_STRICT"]

proc scrubInheritedSupervisor*() =
  ## Removes every variable an enclosing supervisor (the suite's own
  ## runner) could have left in this process's environment.
  for key in InheritedSupervisorKeys:
    delEnv(key)

type
  BoundedRun* = object
    code*: int
    output*: string
    timedOut*: bool
    sawExtraHostLease*: bool
      ## Ended early: a snapshot showed more host leases than the case
      ## allows (`runBounded`'s `maxHostLeases`).
    elapsedMillis*: int64
    snapshots*: seq[JsonNode]
      ## Every `runquota leases --json` answer the poller read.
    group*: int
      ## The process group the outer command ran in (its leader's pid), or 0
      ## where there are no process groups. Every member was killed before
      ## `runBounded` returned.

proc leasesNow*(runquotaCli: string): JsonNode =
  ## One `runquota leases --json` answer, or nil when there was none.
  try:
    let (text, code) = execCmdEx(quoteShell(runquotaCli) & " leases --json")
    if code != 0:
      return nil
    let start = text.find('{')
    if start < 0:
      return nil
    parseJson(text[start .. ^1])
  except CatchableError:
    nil

proc hostLeases*(snapshot: JsonNode): seq[JsonNode] =
  ## The leases of one answer that the host ledger holds or queues: those
  ## that are not sub-leases.
  if snapshot.isNil or not snapshot.hasKey("leases"):
    return
  for lease in snapshot["leases"]:
    if lease{"parent_lease_id"}.getBiggestInt() == 0:
      result.add lease

proc maxHostLeases*(run: BoundedRun): int =
  ## The most host leases any snapshot of the run showed at once.
  for snapshot in run.snapshots:
    result = max(result, snapshot.hostLeases.len)

proc hostLeaseLabels*(run: BoundedRun): seq[string] =
  ## Every distinct label a host lease carried in any snapshot of the run.
  for snapshot in run.snapshots:
    for lease in snapshot.hostLeases:
      let label = lease{"label"}.getStr()
      if label notin result:
        result.add label

proc leaseById*(snapshot: JsonNode; id: int64): JsonNode =
  if snapshot.isNil or not snapshot.hasKey("leases"):
    return nil
  for lease in snapshot["leases"]:
    if lease{"id"}.getBiggestInt() == id:
      return lease
  nil

proc runBounded*(daemon: LoggedDaemon; runquotaCli: string;
                 args: openArray[string]; cwd: string;
                 seconds: int; maxHostLeases = -1): BoundedRun =
  ## `args` (argv) with stderr merged into stdout, polling the daemon's
  ## leases while it runs. A run still going after `seconds` is ended by
  ## stopping the daemon this case started, and reads as timed out. With
  ## `maxHostLeases` >= 0, a snapshot showing more host leases than that
  ## ends the run the same way at once (`sawExtraHostLease`): the case has
  ## already failed, and a client queued behind its parent would only wait
  ## out the bound.
  ##
  ## THE COMMAND RUNS IN A PROCESS GROUP OF ITS OWN, and every member of it
  ## is killed before this returns (`killGroup`), so nothing it started --
  ## a bridge's command, the build under it, a nested client holding a
  ## lease -- outlives the case. The group's leader is a `/bin/sh` that
  ## waits for the command (`groupLogged`), not the command itself: a
  ## `runquota jobserver` that leads its own group does job control and
  ## gives its command another group, which is not what a bridge started
  ## from a script does, and what these cases test.
  let started = getMonoTime()
  let outputPath = cwd / ".." / "outer-output.log"
  writeFile(outputPath, "")
  let argv = groupLogged(args, outputPath)
  # `poDaemon`: on POSIX the child is started as the leader of a new process
  # group (`posix_spawnattr_setpgroup(attr, 0)` in `std/osproc`).
  var process = startProcess(argv[0], workingDir = cwd,
    args = argv[1 .. ^1], options = {poDaemon})
  when defined(posix):
    result.group = processID(process)
  let deadline = started + initDuration(seconds = seconds)
  while process.running and getMonoTime() < deadline:
    let snapshot = leasesNow(runquotaCli)
    if not snapshot.isNil:
      result.snapshots.add snapshot
      if maxHostLeases >= 0 and snapshot.hostLeases.len > maxHostLeases:
        result.sawExtraHostLease = true
        break
    sleep(100)
  result.timedOut = process.running and not result.sawExtraHostLease
  if process.running:
    daemon.stop()
  # A client whose daemon is gone ends on its own; one that does not is
  # ended here, so the case reports instead of hanging.
  for _ in 0 ..< 200:
    if not process.running:
      break
    sleep(50)
  # The whole group, whether the leader is still there or not: a command
  # that exited can have left its children running, and they are this
  # case's. The leader is still unreaped here when it is still running.
  when defined(posix):
    killGroup(result.group)
  if process.running:
    try:
      process.kill()
    except OSError:
      discard
  result.code = process.waitForExit()
  process.close()
  result.output = readFile(outputPath)
  result.elapsedMillis = inMilliseconds(getMonoTime() - started)

proc writeOneActionProject*(project, actionScript: string;
                            actionCount = 1; statsIdPrefix = "";
                            cacheable = false) =
  ## A recipe whose build is `actionCount` independent actions, each running
  ## `actionScript` with `sh` and its index as `$1` (`m26.action.<i>`,
  ## output `out/<i>.done`). With `statsIdPrefix`, each action's command
  ## stats id is `<statsIdPrefix><i>`, unlike its id, so a case can tell
  ## which of the two a lease was recorded under. The actions are
  ## uncacheable unless `cacheable`, so that every build launches them; a
  ## cacheable one's script must write only its declared output.
  let sh = findExe("sh")
  doAssert sh.len > 0, "no sh on PATH"
  createDir(project)
  # The action's PATH carries only the tools it declared; the script's own
  # helpers (mkdir, date, sleep) come from the PATH the case runs with.
  var script = actionScript
  let firstLine = script.find('\n')
  script.insert("export PATH=" & quoteShell(getEnv("PATH")) & "\n",
    firstLine + 1)
  writeFile(project / "action.sh", script)
  var actions = ""
  var ids: seq[string]
  for i in 0 ..< actionCount:
    let id = "m26.action." & $i
    ids.add "a" & $i
    actions.add "    let a" & $i & " = buildAction(" & escape(id) & ",\n" &
      "      inlineExecCall(@[" & escape(sh) & ", " &
        escape(project / "action.sh") & ", \"" & $i & "\"]),\n" &
      "      outputs = @[\"out/" & $i & ".done\"],\n" &
      (if statsIdPrefix.len > 0:
        "      commandStatsId = " & escape(statsIdPrefix & $i) & ",\n"
       else: "") &
      "      cacheable = " & $cacheable & ")\n"
  writeFile(project / "repro.nim", "import repro_project_dsl\n\n" &
    "package m26_nested_engine:\n" &
    "  defaultToolProvisioning \"path\"\n\n" &
    "  build:\n" & actions &
    "    discard collect(\"default\", @[" & ids.join(", ") & "])\n")

proc reproBuildArgs*(reproBin, project, scratch: string): seq[string] =
  ## `repro build` of `project`, with its work and caches in `scratch`.
  @[reproBin, "build", project,
    "--daemon=off", "--tool-provisioning=path",
    "--work-root=" & (scratch / "work"),
    "--action-cache-root=" & (scratch / "cache"),
    "--progress=quiet"]
