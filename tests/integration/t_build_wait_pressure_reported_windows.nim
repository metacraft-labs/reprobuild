## A real build reports its build-wait pressure to a real `runquotad` ON
## WINDOWS: the engine's inline launch path, a private `runquotad` on a scratch
## named pipe, and the figures read back over `QueryPressure`.
##
## THE WINDOWS ARM of `tests/integration/t_build_wait_pressure_reported.nim`.
## That file is gated `when defined(macosx) or defined(linux):` and starts its
## daemon under the POSIX `private` endpoint scope (a Unix-domain socket in a
## test-owned directory). Windows has no such scope -- the daemon refuses it --
## and the transport is a named pipe under the default `host` scope, isolated
## by a pipe name no concurrent run collides with (`runquotaSocketEndpoint`).
## The client-side computation (`repro_runquota/build_pressure`) and the
## protocol are the same code on every platform; this file proves the engine's
## inline launch path reports over the Windows transport.
##
## Three independent actions of 1.5 s each, one CPU each, on a daemon with a
## one-CPU budget, with `RUNQUOTA_MEASUREMENT=pressure-reports=on`: the engine
## offers all three, one is granted and two queue, so they run one after
## another. While the first two run, at least one other waits, so the build is
## held up (*some*) from the offer until the last grant, about 1.5 + 1.5 = 3 s
## on a quiet host (the two waits overlap: *some* is their union, not their
## sum), and *full* stays near zero because the running action is not held up
## (the daemon has no expected duration for it: capture is off, so the reports
## are queue-only).
##
## On a loaded host each action takes longer than its 1.5 s sleep, so *some*
## grows with it. The bounds are therefore not fixed: each fixture stamps when
## it ran, and `repro_test_support/queued_sleep_schedule` derives from those
## stamps the window *some* must fall in and the most *full* can be.
##
## WHAT IS GUARDED, with the mutation that breaks it:
##
## * The engine reports, and the daemon's figures for the build's session group
##   match the schedule that ran: *some* from the first action's start to the
##   second's end at least and up to the third's start at most, *full* no more
##   than the time no action ran, two queue waits, every report queue-only.
##   Mutation: drop the `noteReady` calls at the offer, and nothing is tracked
##   or reported; count a running action as held up, and *full* exceeds its
##   bound.
## * With the switch off (the default) the same build reports nothing.
##   Mutation: ignore the switch.
##
## The exact arithmetic is checked over a scripted schedule in
## `tests/unit/t_build_wait_pressure_schedule`.
##
## NO MOCKS, ONE FIXTURE: each action is this file's own executable in
## `fixture-sleep` mode. The daemon is the real `runquotad`
## (`requireRunQuotaDaemonBin`), on a named pipe this test owns.

when defined(windows):
  # The RunQuota helper role of the image this test stands in for: its
  # command line read by repro's generated parser.
  from repro_cli_support/runquota_helper_cli import runRunQuotaHelperArgs,
    selectsRunQuotaHelper
  import std/[json, os, osproc, streams, strutils, tempfiles, unittest]

  import repro_build_engine
  import repro_runquota
  import runquota_client
  import runquota_protocol

  import repro_test_support
  import repro_test_support/queued_sleep_schedule

  proc startDaemon(repoRoot, configDir: string; cpuMilli: int; tag: string):
      tuple[process: owned(Process), socket: string] =
    ## A private `runquotad` on a scratch named pipe under the default `host`
    ## scope (Windows refuses the `private` scope the POSIX fixture uses).
    let daemonBin = requireRunQuotaDaemonBin(repoRoot)
    let socketPath = runquotaSocketEndpoint(
      "repro-pressure-win-" & tag & "-" & $getCurrentProcessId())
    # The daemon's host config is this test's own, empty file. Without
    # `--host-config` the daemon reads the host's own file, and an
    # `[admission] oversubscription` there lets a
    # 1000m budget grant two 1000m actions at once: the three actions then
    # no longer run one after another, which every check below assumes.
    let hostConfig = configDir / "runquotad.toml"
    writeFile(hostConfig, "schema = \"runquota.host-config.v1\"\n")
    let daemon = startProcess(daemonBin, args = [
      "--socket", socketPath,
      "--host-config", hostConfig,
      "--cpu-milli", $cpuMilli,
      "--memory-bytes", "34359738368"
    ], options = {poUsePath, poStdErrToStdOut})
    putEnv("RUNQUOTA_SOCKET", socketPath)
    for _ in 0 ..< 400:
      # On Windows the pipe has no filesystem entry; readiness is "the name is
      # a pipe and the process is still alive" (`runquotaEndpointReachable`).
      if runquotaEndpointReachable(socketPath) and daemon.running:
        # Give the daemon a moment to bind the pipe before the first connect.
        sleep(100)
        return (process: daemon, socket: socketPath)
      if not daemon.running:
        break
      sleep(25)
    # Out of tries with the daemon still up: stop it, so the read below
    # ends instead of waiting on a live writer.
    if daemon.running:
      daemon.terminate()
      discard daemon.waitForExit()
    # readall-ok: diagnostic from a daemon that left or was stopped; a descendant may hold the pipe
    let output = daemon.outputStream.readAll()
    daemon.close()
    raise newException(OSError, "runquotad did not come up: " & output)

  proc buildThreeQueued(repoRoot, tempRoot, group, measurement: string):
      JsonNode =
    ## Run the three-action build against a one-CPU daemon and return the
    ## daemon's pressure answer for `group`, with the bounds the schedule
    ## that ran puts on it under `"schedule_bounds"`.
    var daemon = startDaemon(repoRoot, tempRoot, 1000, group)
    defer:
      daemon.process.terminate()
      discard daemon.process.waitForExit()
      daemon.process.close()
    putEnv("RUNQUOTA_SESSION", group)
    if measurement.len > 0:
      putEnv("RUNQUOTA_MEASUREMENT", measurement)
    else:
      delEnv("RUNQUOTA_MEASUREMENT")
    defer:
      delEnv("RUNQUOTA_SESSION")
      delEnv("RUNQUOTA_MEASUREMENT")
    let app = getAppFilename()
    let workRoot = tempRoot / "work"
    createDir(workRoot)
    var actions: seq[BuildAction]
    for id in ["one", "two", "three"]:
      actions.add(action(id, @[app, "fixture-sleep", "1500",
        workRoot / (id & ".txt")], cwd = workRoot, outputs = [id & ".txt"],
        cpuMilli = 1000'u32, commandStatsId = "pressure-" & id,
        governingLockIdentity = lockIdentityOutsideSolvedGraph()))
    let beforeBuild = monotonicMicros()
    let buildResult = runBuild(graph(actions, []), BuildEngineConfig(
      cacheRoot: tempRoot / ".repro-cache",
      runQuotaCliPath: app,
      # No io-monitor on this host; the actions declare their own outputs and
      # need no monitor evidence (the pressure mechanism is unaffected).
      monitorCliPath: "",
      maxParallelism: 8'u32,
      stdoutLimit: 256 * 1024,
      stderrLimit: 256 * 1024,
      inlineRunQuota: true))
    for item in buildResult.results:
      checkpoint item.id & ": " & $item.status & " " & item.stderr
      check item.status == asSucceeded
    check not buildResult.runQuotaBypassed
    var spans: seq[SleepSpan]
    for id in ["one", "two", "three"]:
      spans.add(readSleepSpan(workRoot / (id & ".txt")))
    let bounds = queuedSleepBounds(beforeBuild, spans)
    var client = connectDefault()
    defer: client.close()
    result = parseJson(client.queryPressure())
    result["schedule_bounds"] = %*{"some_low": bounds.someLow,
      "some_high": bounds.someHigh, "full_high": bounds.fullHigh,
      "sequential": bounds.sequential}
    # `repro pressure --json` reads the same figures, when a `reprobuild`
    # binary is present (it is not built on the Windows gate); optional.
    let reproBin = repoRoot / "build" / "bin" / "reprobuild.exe"
    if fileExists(reproBin):
      let (output, code) = execCmdEx(quoteShell(reproBin) & " pressure --json")
      checkpoint output
      if code == 0:
        result["repro_pressure"] = parseJson(output)

  proc groupNamed(answer: JsonNode; name: string): JsonNode =
    for group in answer{"groups"}:
      if group{"name"}.getStr == name:
        return group
    newJNull()

  when isMainModule:
    let params = commandLineParams()
    if params.len > 0 and params[0] == "fixture-sleep":
      # `fixture-sleep <millis> <output>`: the output records when it ran.
      runSleepFixture(parseInt(params[1]), params[2])
      quit 0
    if selectsRunQuotaHelper(params):
      quit runRunQuotaHelperArgs(params)

  suite "build-wait pressure reaches the daemon (windows)":

    test "a build whose actions queue reports some, full and its waits":
      let repoRoot = getCurrentDir()
      let tempRoot = createTempDir("repro-pressure-win", "")
      defer: removeDir(tempRoot)
      let answer = buildThreeQueued(repoRoot, tempRoot, "pressure-on",
        "pressure-reports=on")
      checkpoint $answer
      let group = answer.groupNamed("pressure-on")
      check group.kind == JObject
      let bounds = answer["schedule_bounds"]
      # One CPU for three one-CPU actions: they ran one after another.
      check bounds["sequential"].getBool
      if group.kind == JObject:
        let some = group["some"]["total_micros"].getBiggestInt
        let full = group["full"]["total_micros"].getBiggestInt
        # The two sleeps alone are 3 s of the window, whatever the load.
        check bounds["some_low"].getBiggestInt >= 2_950_000
        check some >= bounds["some_low"].getBiggestInt
        check some <= bounds["some_high"].getBiggestInt
        check full <= bounds["full_high"].getBiggestInt
        check group["waits"]["queue"]["count"].getInt == 2
        check group["reports"].getInt >= 1
        check group["queue_only_reports"].getInt >= 1

    test "with the switch off (the default) the build reports nothing":
      let repoRoot = getCurrentDir()
      let tempRoot = createTempDir("repro-pressure-win-off", "")
      defer: removeDir(tempRoot)
      let answer = buildThreeQueued(repoRoot, tempRoot, "pressure-off", "")
      checkpoint $answer
      check answer.groupNamed("pressure-off").kind == JNull
      check answer["host"]["reports"].getInt == 0
else:
  echo "t_build_wait_pressure_reported_windows: Windows only"
