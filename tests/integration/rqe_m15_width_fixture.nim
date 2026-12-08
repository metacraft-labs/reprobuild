## Shared pieces of the sized-action cases: a private `runquotad`
## of a chosen width, a wrapper that logs when each child process starts and
## ends, and the arithmetic that turns the log into a peak concurrency.
##
## NOTHING HERE IS A MOCK. The daemon is the real `runquotad`, started on an
## endpoint the case owns. The logging wrapper stands in front of the real
## `rustc` or C compiler, runs it unchanged and only records when it ran:
## it observes the build tool the way a process monitor would, and asks
## nothing of the tool (it is installed through the tool's own, documented
## wrapper hook).

import std/[algorithm, json, os, osproc, strutils, tempfiles]

import runquota_client

import repro_test_support

type
  PrivateDaemon* = object
    process*: owned(Process)
    socket*: string
    configDir*: string
      ## The daemon's private host configuration (see `startPrivateDaemon`).

  Event = tuple[at: int64, delta: int]

proc pathPresent(path: string): bool =
  try:
    discard getFileInfo(path, followSymlink = false)
    true
  except OSError:
    false

proc stop*(daemon: var PrivateDaemon)

type GrantPolicy = tuple[cpuLimitMilli: int, cpuPressureSource: string]

proc grantPolicy(): GrantPolicy =
  ## What, besides its budget, decides the width the daemon on
  ## `RUNQUOTA_SOCKET` grants, from its `status` inspection: the most CPU it
  ## will grant (`cpu_grant_limit_milli`: the budget raised by any admission
  ## oversubscription in force) and the CPU pressure (PSI) file its pressure
  ## gate reads (`admission_prediction.cpu_pressure.source`).
  var client = connectDefault()
  defer: client.close()
  let status = parseJson(client.inspectionJson("status"))
  let source = status{"admission_prediction", "cpu_pressure", "source"}
  if not status.hasKey("cpu_grant_limit_milli") or source.isNil or
      source.kind != JString:
    raise newException(ValueError, "runquotad status names no " &
      "cpu_grant_limit_milli or CPU pressure source: " & $status)
  (cpuLimitMilli: status["cpu_grant_limit_milli"].getInt(),
   cpuPressureSource: source.getStr())

proc startPrivateDaemon*(repoRoot: string; cpuMilli: int;
                         observationDb = ""): PrivateDaemon =
  ## A `runquotad` with a `cpuMilli` budget on a fresh private endpoint,
  ## published to this process (and so to every `repro` it starts) through
  ## `RUNQUOTA_SOCKET`.
  ##
  ## `observationDb` names a private observation store and turns the daemon's
  ## `capture` measurement on, so that finished leases are recorded and the
  ## aggregate table is published (the daemon is otherwise run with
  ## `--no-write-stats`, off the host-wide store).
  ##
  ## The daemon reads a private host configuration that sets nothing, never
  ## the host's own (`/etc/runquota/runquotad.toml` on Linux). That file
  ## carries the host's admission policy, and an `admission.oversubscription`
  ## in it lets the daemon grant more CPU than `cpuMilli`: with the
  ## oversubscription of "1" a fleet host sets, a 2000 mCPU budget granted a
  ## sized cargo edge `-j 4`.
  ##
  ## Its CPU pressure gate does not read the host's pressure either. While the
  ## host's `/proc/pressure/cpu` average is above the gate's threshold, the
  ## daemon grants a width range only its minimum, and on a busy host a sized
  ## nextest edge was granted one slot of two and ran one test at a time.
  ## The gate reads a private pressure file instead (`cpuPressure`).
  ##
  ## The case's budget must be the whole of what can be granted, so the
  ## daemon is checked for both before it is returned.
  let daemonBin = requireRunQuotaDaemonBin(repoRoot)
  let socketPath = runquotaSocketEndpoint(
    "repro-m15-rq-" & $getCurrentProcessId())
  # The endpoint belongs to the user running the case, whatever account a
  # host's own RunQuota service runs as.
  putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
  let configDir = createTempDir("repro-m15-rq-config-", "")
  let hostConfig = configDir / "runquotad.toml"
  let cpuPressure = configDir / "cpu-pressure"
  var daemonArgs = @[
    "--socket", socketPath,
    "--host-config", hostConfig,
    "--cpu-pressure-file", cpuPressure,
    "--cpu-milli", $cpuMilli,
    "--memory-bytes", "34359738368"]
  if observationDb.len > 0:
    # The host identity file is private too: the daemon will not capture
    # without one, and the host-wide location is not the test's to write.
    daemonArgs.add ["--observation-db", observationDb,
      "--host-identity-file", observationDb & ".host-id",
      "--measurement", "capture=on"]
  else:
    # A test daemon stays out of the host-wide observation store.
    daemonArgs.add "--no-write-stats"
  # Until a daemon exists to stop, a failure removes the private
  # configuration here; afterwards `stop` does.
  var daemon: owned(Process)
  try:
    writeFile(hostConfig, "schema = \"runquota.host-config.v1\"\n")
    # A pressure file that reads as an idle host, in the kernel's PSI format
    # (https://docs.kernel.org/accounting/psi.html), so the gate stays open.
    writeFile(cpuPressure,
      "some avg10=0.00 avg60=0.00 avg300=0.00 total=0\n" &
      "full avg10=0.00 avg60=0.00 avg300=0.00 total=0\n")
    daemon = startProcess(daemonBin, args = daemonArgs,
      options = {poUsePath, poStdErrToStdOut})
  except CatchableError:
    removeDir(configDir)
    raise
  putEnv("RUNQUOTA_SOCKET", socketPath)
  # The socket file appears when the daemon binds it, a moment before it
  # listens, so a status request that fails is retried until the daemon
  # answers, exits, or the wait runs out; the last failure is reported.
  var lastFailure = "the socket did not appear"
  for _ in 0 ..< 1200:
    if pathPresent(socketPath):
      var policy: GrantPolicy = (cpuLimitMilli: -1, cpuPressureSource: "")
      try:
        policy = grantPolicy()
      except CatchableError as error:
        lastFailure = "status request failed: " & error.msg
      if policy.cpuLimitMilli >= 0:
        result = PrivateDaemon(process: daemon, socket: socketPath,
          configDir: configDir)
        # The cases measure a peak against this budget, so the budget must
        # be the only thing that decides the grant. A ceiling above it (the
        # host's admission oversubscription, say) lets a correctly sized
        # edge run wider than the budget; a pressure gate that reads the
        # host's CPU pressure grants a busy host's edge only its minimum.
        # Either fails the case for a reason that is not the edge's.
        if policy.cpuLimitMilli != cpuMilli:
          result.stop()
          raise newException(OSError, "runquotad on " & socketPath &
            " grants up to " & $policy.cpuLimitMilli & " mCPU, not the " &
            $cpuMilli & " mCPU budget it was started with")
        if policy.cpuPressureSource != cpuPressure:
          result.stop()
          raise newException(OSError, "runquotad on " & socketPath &
            " reads CPU pressure from " & policy.cpuPressureSource &
            ", not the private " & cpuPressure & ", so a busy host " &
            "narrows its grants below the " & $cpuMilli & " mCPU budget")
        return
    if not daemon.running:
      break
    sleep(25)
  var failed = PrivateDaemon(process: daemon, socket: socketPath,
    configDir: configDir)
  failed.stop()
  raise newException(OSError, "runquotad on " & socketPath &
    " did not answer: " & lastFailure)

proc stop*(daemon: var PrivateDaemon) =
  ## Ends the daemon this case started (its own process handle, never a
  ## lookup by name).
  daemon.process.terminate()
  discard daemon.process.waitForExit()
  daemon.process.close()
  delEnv("RUNQUOTA_SOCKET")
  delEnv("RUNQUOTA_ENDPOINT_SCOPE")
  if pathPresent(daemon.socket):
    removeFile(daemon.socket)
  if daemon.configDir.len > 0:
    removeDir(daemon.configDir)

proc writeLoggingWrapper*(path, logPath, selector: string;
                          realTool: string; holdSeconds = "0.4") =
  ## A POSIX shell wrapper for a compiler. It runs `realTool "$@"` for a
  ## call whose argument line (a space on each side, arguments joined by one
  ## space) contains `selector` (the call that does the work: a crate's
  ## compile for rustc, an object compile for a C compiler) and
  ## records `S <pid> <ns>` before and `E <pid> <ns>` after it. The call is
  ## held for `holdSeconds` first, so that processes the tool starts
  ## together overlap in time and a width above the grant can be seen. Any
  ## other call (a version probe, the link) is handed straight to the tool.
  ##
  ## `realTool` is given as `"$1"` shifted off for a wrapper cargo invokes as
  ## `wrapper rustc args...`, or an absolute path for a compiler named
  ## directly.
  # The action's PATH may carry only the tools it declared, so the wrapper
  # names the two helpers it uses by absolute path.
  let dateBin = quoteShell(findExe("date", followSymlinks = false))
  let sleepBin = quoteShell(findExe("sleep", followSymlinks = false))
  let script = "#!/bin/sh\n" &
    (if realTool == "$1": "real=\"$1\"; shift\n"
     else: "real=" & quoteShell(realTool) & "\n") &
    "case \" $* \" in\n" &
    "  *\"" & selector & "\"*) ;;\n" &
    "  *) exec \"$real\" \"$@\" ;;\n" &
    "esac\n" &
    "echo \"S $$ $(" & dateBin & " +%s%N)\" >> " & quoteShell(logPath) & "\n" &
    sleepBin & " " & holdSeconds & "\n" &
    "\"$real\" \"$@\"\n" &
    "status=$?\n" &
    "echo \"E $$ $(" & dateBin & " +%s%N)\" >> " & quoteShell(logPath) & "\n" &
    "exit $status\n"
  writeFile(path, script)
  setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})

proc peakConcurrency*(logPath: string): tuple[peak, started, ended: int] =
  ## The most children that were running at once, from the wrapper's log.
  ## An end sorts before a start at the same instant, so back-to-back
  ## processes are not counted as overlapping.
  var events: seq[Event]
  if fileExists(logPath):
    for line in readFile(logPath).splitLines:
      let parts = line.splitWhitespace
      if parts.len == 0:
        continue
      # A line that is not `S|E <pid> <ns>` means the wrapper could not run
      # one of its helpers; counting around it would hide that.
      if parts.len != 3 or parts[0] notin ["S", "E"]:
        raise newException(ValueError, "malformed wrapper log line: " & line)
      let at = parseBiggestInt(parts[2])
      if parts[0] == "S":
        events.add((at: int64(at), delta: 1))
        inc result.started
      elif parts[0] == "E":
        events.add((at: int64(at), delta: -1))
        inc result.ended
  events.sort(proc (a, b: Event): int =
    if a.at != b.at: cmp(a.at, b.at) else: cmp(a.delta, b.delta))
  var running = 0
  for event in events:
    running += event.delta
    result.peak = max(result.peak, running)
