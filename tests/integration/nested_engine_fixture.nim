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
## * the outer command runs under a `/bin/sh` that leads a process group of
##   its own (`runBounded`), and the whole group is killed when the case
##   ends, so nothing the command started in that group outlives it.
##   `runBounded` checks the shell really leads its group before anything
##   else: a Nim whose `std/osproc` does not honour `poDaemon` on Linux's
##   fork path leaves the shell in this process's group, and the kill then
##   reached nobody but the shell. The group is killed while its leader is
##   still unreaped, so the group id cannot have been reissued to anybody
##   else (`killGroup`); after the leader is reaped the group is only ever
##   looked at, never signalled (`groupHasMembers`).
##
##   The kill does not reach an action of the build. The engine moves each
##   external action into a process group of its own
##   (`assignProcessGroup`), and an engine killed with `SIGKILL` cannot end
##   them either, so an action still running when the case ends runs to its
##   own end. The cases' actions are short scripts that do.
##
## TWO CONSEQUENCES OF THE WAITING SHELL, which no check may depend on:
##
## * the outer command's status is the shell's, so a command killed by
##   signal `n` reports `128 + n`, not the negative status `std/osproc`
##   gives a process it reaped itself. The cases check only for 0, for 1
##   (`repro build` refusing), for "not 0" and for `timedOut`.
## * once the bound has run out and the daemon is stopped, the outer
##   command gets ten seconds to end on its own before its group is killed
##   (it was sixty). A case that runs out of its bound has failed already
##   (or, as `a_case_out_of_time_leaves_nothing_for_the_next`, wanted to),
##   so nothing waits on what the command does in that time.
##
## `SIGCHLD` IS PUT BACK TO ITS DEFAULT before every child the fixture
## starts (`reapChildrenByDefault`): a runner that ignores it passes that on
## through `exec`, and the kernel would then reap the shell before
## `leaderExited` could look at it.
##
## TWO KERNEL BEHAVIOURS THIS RELIES ON, as measured by a C probe of the
## same calls (2026-12-08, Linux 6.12 and macOS 26.5 / XNU 12377 on arm64):
## `waitid(P_PID, ..., WEXITED | WNOHANG | WNOWAIT)` answers 0 with
## `si_pid` 0 for a running child, and reports an exited one without
## reaping it (a later `waitpid` still collects it) on both; `getpgid` of a
## zombie answers its group on Linux but `-1`/`ESRCH` on macOS, which
## `runBounded` accepts for a shell that has already exited. The fixture
## itself has run on Linux only.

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
  var waitIdByPid {.importc: "P_PID", header: "<sys/wait.h>".}: cint
    ## `waitid(2)`'s `idtype_t` for one process (`std/posix` declares it only
    ## on some platforms).

  proc leaderExited(leader: int): bool =
    ## Whether this process's child `leader` has exited, WITHOUT reaping it
    ## (`waitid` with `WNOWAIT`). `Process.running` reaps a child that has
    ## exited, and a reaped leader's pid -- and so its group id -- may be
    ## issued again, to a process this case never started.
    var info: SigInfo
    zeroMem(addr info, sizeof(info))
    while true:
      if waitid(waitIdByPid, Id(leader), info,
          WEXITED or WNOHANG or WNOWAIT) == 0:
        return info.si_pid == Pid(leader)
      if errno != EINTR:
        # ECHILD: not this process's unreaped child (any more). Nothing
        # here reaps it before `killGroup`, so that is a defect.
        raise newException(AssertionDefect, "process group leader " &
          $leader & " is not an unreaped child of this process: " &
          $strerror(errno))

  proc livingGroupMembers*(group: int): seq[int] =
    ## The processes in process group `group` that have not exited (zombies
    ## are not counted: an exited process waits for its parent to reap it,
    ## and a group's leader stays one until `runBounded` reaps it). It only
    ## LOOKS: it never signals the group, so it is safe whoever holds the
    ## group id now. Linux reads `/proc/<pid>/stat`; elsewhere `ps(1)`.
    if group <= 1:
      return
    when defined(linux):
      for kind, path in walkDir("/proc"):
        let name = path.extractFilename
        if kind != pcDir or name.len == 0 or not name[0].isDigit:
          continue
        var stat = ""
        try:
          stat = readFile(path / "stat")
        except IOError, OSError:
          continue # exited while this looked
        # `pid (comm) state ppid pgrp ...`; `comm` may hold spaces and `)`.
        let close = stat.rfind(')')
        if close < 0:
          continue
        let fields = stat[close + 1 .. ^1].splitWhitespace()
        if fields.len < 3 or fields[0] == "Z":
          continue
        if fields[2] == $group:
          try:
            result.add parseInt(name)
          except ValueError:
            discard
    else:
      let (text, code) = execCmdEx("ps -A -o pid= -o pgid= -o state=")
      doAssert code == 0, "ps -A failed: " & text
      for line in text.splitLines():
        let fields = line.splitWhitespace()
        if fields.len >= 3 and fields[1] == $group and
            not fields[2].startsWith("Z"):
          try:
            result.add parseInt(fields[0])
          except ValueError:
            discard

  proc groupHasMembers*(group: int): bool =
    ## Whether any process in process group `group` is still running
    ## (`livingGroupMembers`). Safe to ask after the leader was reaped: it
    ## does not signal anything.
    livingGroupMembers(group).len > 0

  proc killGroup(leader: Process): seq[int] =
    ## SIGKILL every member of the process group `leader` leads, then wait
    ## (up to five seconds) until none is running. Answers the members still
    ## running after that wait (`livingGroupMembers`), looked at while the
    ## leader is still unreaped, so they are certainly the group's.
    ##
    ## ONLY WHILE THE LEADER IS UNREAPED. A group id is the leader's pid,
    ## and the kernel issues neither again while the leader exists, even as
    ## a zombie. Once this process reaps the leader, the id may already
    ## belong to a group this case never started, and `kill(-id, ...)`
    ## would reach it. So this checks the leader is still this process's
    ## unreaped child (`leaderExited` raises otherwise) before it signals,
    ## and `runBounded` reaps the leader only afterwards.
    let group = processID(leader)
    doAssert group > 1 and group != int(getpgrp()),
      "refusing to kill process group " & $group
    discard leaderExited(group)
    discard posix.kill(Pid(-group), SIGKILL)
    for _ in 0 ..< 100:
      if not groupHasMembers(group):
        return
      sleep(50)
    livingGroupMembers(group)

  proc reapChildrenByDefault() =
    ## Puts `SIGCHLD` back to its default disposition. `SIG_IGN` is
    ## inherited across `exec`, so a runner that ignores it hands that to
    ## this process, and the kernel then reaps every child the moment it
    ## exits: `leaderExited`'s `waitid` answers `ECHILD` for a leader that
    ## simply ended, and `waitForExit` has no status to read. Called before
    ## every child the fixture starts and waits for.
    discard signal(SIGCHLD, SIG_DFL)

type
  LoggedDaemon* = ref object
    ## A private `runquotad` this case started, and whether it is stopped.
    process: Process
    socket*: string
    stopped: bool
    privateFiles: seq[string]
      ## The daemon's private host configuration and CPU pressure file
      ## (`startLoggedDaemon`), removed by `stop`.

proc stop*(daemon: LoggedDaemon) =
  ## Ends the daemon this case started (its own process handle, never a
  ## lookup by name). SIGTERM first; a daemon that still has clients waiting
  ## on it may not leave on that alone, so after five seconds it is killed.
  ## Idempotent.
  if daemon.stopped:
    return
  daemon.stopped = true
  # Only a daemon still running is signalled: one `crash` already reaped has
  # no pid of its own any more.
  if daemon.process.running:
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
  for path in @[daemon.socket, daemon.socket & LeaseLedgerSuffix] &
      daemon.privateFiles:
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

proc crash*(daemon: LoggedDaemon) =
  ## Ends the daemon with `SIGKILL`, as a crash would: it cannot unlink its
  ## sockets, so they stay behind with nobody listening on them until
  ## `stop`, which removes them with the rest.
  if daemon.stopped or not daemon.process.running:
    return
  try:
    daemon.process.kill()
  except OSError:
    discard
  discard daemon.process.waitForExit()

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
  ##
  ## Like that daemon, it reads neither the host's admission policy nor the
  ## host's CPU pressure. The host's `/etc/runquota/runquotad.toml` carries
  ## the host's admission policy, so unless the case passes a
  ## `--host-config` of its own in `extraArgs`, the daemon reads a private
  ## one that sets nothing. Its CPU pressure gate reads a private file that
  ## reads as an idle host: while the host's `/proc/pressure/cpu` is above
  ## the gate's threshold, the daemon grants a width range only its minimum,
  ## and on a busy shared host a `runquota jobserver --width 1:8` bridge was
  ## granted width 1, and a client asking its narrowed bridge to grow got
  ## nothing more, although the case's budget was idle.
  let daemonBin = requireRunQuotaDaemonBin(repoRoot)
  inc daemonSerial
  let name = "repro-m26-rq-" & $getCurrentProcessId() & "-" & $daemonSerial
  let socketPath = runquotaSocketEndpoint(name)
  # Not beside the socket: the daemon creates that directory itself, after
  # the shell has opened the log.
  let logPath = getTempDir() / (name & ".log")
  putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
  # A pressure file that reads as an idle host, in the kernel's PSI format
  # (https://docs.kernel.org/accounting/psi.html), so the gate stays open.
  let cpuPressure = getTempDir() / (name & ".cpu-pressure")
  writeFile(cpuPressure,
    "some avg10=0.00 avg60=0.00 avg300=0.00 total=0\n" &
    "full avg10=0.00 avg60=0.00 avg300=0.00 total=0\n")
  var privateFiles = @[cpuPressure]
  var policyArgs = @["--cpu-pressure-file", cpuPressure]
  if "--host-config" notin extraArgs:
    let hostConfig = getTempDir() / (name & ".runquotad.toml")
    writeFile(hostConfig, "schema = \"runquota.host-config.v1\"\n")
    privateFiles.add hostConfig
    policyArgs.add ["--host-config", hostConfig]
  let args = logged(@[daemonBin, "--socket", socketPath,
    "--cpu-milli", $cpuMilli, "--memory-bytes", "34359738368",
    "--no-write-stats"] & policyArgs & @extraArgs, logPath)
  when defined(posix):
    reapChildrenByDefault()
  let daemon = startProcess(args[0], args = args[1 .. ^1], options = {})
  putEnv("RUNQUOTA_SOCKET", socketPath)
  for _ in 0 ..< 1200:
    try:
      discard getFileInfo(socketPath, followSymlink = false)
      return LoggedDaemon(process: daemon, socket: socketPath,
        privateFiles: privateFiles)
    except OSError:
      discard
    if not daemon.running:
      break
    sleep(25)
  daemon.terminate()
  discard daemon.waitForExit()
  daemon.close()
  for path in privateFiles:
    try:
      removeFile(path)
    except OSError:
      discard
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
    survivors*: seq[int]
      ## The members of `group` still running when the kill's wait ran out
      ## (`killGroup`), read before the leader was reaped, while `group`
      ## could only be the command's. Empty when the kill ended them all,
      ## and where there are no process groups.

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
  ##
  ## THE LEADER IS REAPED LAST. Until the group is killed, whether the
  ## leader has exited is asked without reaping it (`leaderExited`), so its
  ## pid, which is the group id, cannot be issued again in between.
  let started = getMonoTime()
  let outputPath = cwd / ".." / "outer-output.log"
  writeFile(outputPath, "")
  let argv = groupLogged(args, outputPath)
  when defined(posix):
    reapChildrenByDefault()
  # `poDaemon`: on POSIX the child is started as the leader of a new process
  # group (`posix_spawnattr_setpgroup(attr, 0)`, or `setpgid(0, 0)` in the
  # child on the fork path that `std/osproc` takes on Linux).
  var process = startProcess(argv[0], workingDir = cwd,
    args = argv[1 .. ^1], options = {poDaemon})
  when defined(posix):
    result.group = processID(process)
    # A NIM WHOSE `std/osproc` IGNORES `poDaemon` ON ITS FORK PATH (upstream
    # Nim sets the group only on the `posix_spawn` path, which it does not
    # use on Linux) starts the shell in THIS process's group. Nothing then
    # fails: `killGroup` refuses this process's own group, and the bound
    # ended only the shell, leaving the command and everything under it
    # running into the next case. So it is checked here, and loudly. The
    # fork path sets the group in the child before `exec`, and the parent
    # learns of the start only after the child has exec'd (its error pipe
    # closes on `exec`), so it is already in place.
    #
    # A SHELL THAT HAS ALREADY EXITED cannot be asked on every kernel: Linux
    # answers `getpgid` for a zombie, but XNU (macOS) answers `ESRCH` for
    # one (measured: see the header), which read as "not a group leader" would raise for a
    # command that merely finished first. Its pid is still unreaped
    # (`leaderExited` does not reap), so the group id cannot have been
    # reissued, and whatever the shell started is killed with the group
    # below, or found by nobody if there was no group: so it passes.
    let pgid = int(getpgid(Pid(result.group)))
    let askedTooLate = pgid == -1 and errno == ESRCH and
      leaderExited(result.group)
    if pgid != result.group and not askedTooLate:
      let why = "runBounded: the outer command's shell (pid " &
        $result.group & ") is not the leader of a process group of its " &
        "own (its group is " & $pgid & ", this process's is " &
        $int(getpgrp()) & "). This Nim's std/osproc did not honour " &
        "poDaemon, so the case could not end what the command starts."
      try:
        process.kill()
      except OSError:
        discard
      discard process.waitForExit()
      process.close()
      # The case's daemon goes too: the case stops here, before the code
      # that would have stopped it.
      daemon.stop()
      raise newException(AssertionDefect, why)
  template commandExited(): bool =
    when defined(posix): leaderExited(result.group)
    else: not process.running
  let deadline = started + initDuration(seconds = seconds)
  while not commandExited() and getMonoTime() < deadline:
    let snapshot = leasesNow(runquotaCli)
    if not snapshot.isNil:
      result.snapshots.add snapshot
      if maxHostLeases >= 0 and snapshot.hostLeases.len > maxHostLeases:
        result.sawExtraHostLease = true
        break
    sleep(100)
  let stillRunning = not commandExited()
  result.timedOut = stillRunning and not result.sawExtraHostLease
  if stillRunning:
    daemon.stop()
  # A client whose daemon is gone ends on its own; one that does not is
  # ended here, so the case reports instead of hanging.
  for _ in 0 ..< 200:
    if commandExited():
      break
    sleep(50)
  # The whole group, whether the leader has exited or not: a command that
  # exited can have left its children running, and they are this case's.
  # The leader is unreaped here either way, so the group id is still its.
  when defined(posix):
    result.survivors = killGroup(process)
  else:
    if process.running:
      try:
        process.kill()
      except OSError:
        discard
  # Only now is the leader reaped.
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
