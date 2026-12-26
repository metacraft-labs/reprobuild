## A command killed by a signal is reported as 128 + the signal by the
## programs that run it for somebody else, not as 127, "command not found".
##
## THE ENTRY POINTS, each the built binary:
## * `reprobuild internal io monitor -- <command>`, which wraps an action of
##   the build, so a compiler the OOM killer stops ends 137;
## * the same with `--net-denied-report` on macOS, where a supervisor process
##   waits for the confined monitor;
## * `repro-standard-provider --cargo-edge -- <cargo ...>`, which ends with
##   cargo's status;
## * `reprobuild-helper internal cmake-regenerate`, which ends with the status
##   of the CMake it runs;
## * `repro build`, the thin client, which ends with the status the build's
##   daemon reports. The daemon library's own server runs in this test's
##   executable, with a build that only ends: no build of the real engine ends
##   above 127 today, so this pins the client's half.
## The resolving launcher's cases are in
## `t_the_resolving_launcher_execs_the_pinned_image`.
##
## The command is this test's own executable, which sends itself the signal, so
## the program under test sees a real signal death.
##
## CONTROLS: 0, 1 and 127 arrive unchanged, so a program that answers a
## constant fails, and a command that is really missing keeps its 127.
## Mutation: `quit` instead of `exitWithStatus` in `apps/repro/repro.nim`, or
## in `output_discovery.nim`, `reprobuild_helper.nim` or `repro_client.nim`; the
## two signal rows of that case fail.
##
## NO MOCKS of the programs under test, the monitor or the daemon protocol. The
## stand-ins for cargo, CMake and the build only end: how the real ones are
## driven is their own tests' subject.
import std/[os, osproc, strtabs, strutils, tempfiles, times, unittest]

import repro_daemon_core
import repro_test_support
import repro_test_support/reasoned_skip

const
  EndVerb = "fixture-child-end"
  EndEnv = "REPRO_TEST_CHILD_ENDS_WITH"
  ServeVerb = "fixture-serve-builds"
  FellBack = 98
    ## This executable, run as the engine the thin client hands over to: the
    ## client did not take the daemon's answer.

when defined(posix):
  import std/posix

  proc serveBuilds(endpoint, stateDir: string): int =
    ## A daemon whose build ends with the status its last argument names.
    setUserDaemonBuildExecutor(proc(request: UserDaemonBuildRequest;
        emit: UserDaemonBuildEmit;
        cancelCheck: UserDaemonBuildCancelCheck): int =
      parseInt(request.rawArgs[^1]))
    var config = defaultUserDaemonConfig(foreground = true)
    config.endpoint = endpoint
    config.stateDir = stateDir
    config.logPath = stateDir / "daemon.log"
    runUserDaemonForeground(config)

  when isMainModule:
    let params = commandLineParams()
    if params.len == 3 and params[0] == ServeVerb:
      quit(serveBuilds(params[1], params[2]))
    if params.len > 0 and params[0] == "build":
      exitnow(FellBack)
    # CMake is started with its own arguments, `-S ...` first.
    if params.len > 0 and params[0] in [EndVerb, "-S"]:
      case getEnv(EndEnv)
      of "SIGKILL":
        discard kill(getpid(), SIGKILL)
      of "SIGTERM":
        signal(SIGTERM, SIG_DFL)
        discard kill(getpid(), SIGTERM)
      else:
        exitnow(cint(parseInt(getEnv(EndEnv))))
      # Unreachable: the signal has ended the process.
      exitnow(99)

  const Rows = [("SIGKILL", 137), ("SIGTERM", 143), ("0", 0), ("1", 1),
    ("127", 127)]

  proc statusThrough(program: string; args: openArray[string];
                     ending: string): tuple[output: string; exitCode: int] =
    ## `args` is the whole command line of `program`.
    var env = newStringTable(modeCaseSensitive)
    for k, v in envPairs(): env[k] = v
    env[EndEnv] = ending
    execCmdEx(quoteShellCommand(@[program] & @args), env = env)

  proc wrongRows(program: string; args: openArray[string]): seq[string] =
    ## The rows whose status did not arrive as expected; empty is a pass.
    for (ending, expected) in Rows:
      let run = statusThrough(program, args, ending)
      if run.exitCode != expected:
        result.add(ending & " arrived as " & $run.exitCode & ", not " &
          $expected & ": " & run.output)

suite "a killed command's status reaches the caller":
  when defined(posix):
    let engine = requireBinary(getCurrentDir() / "build/bin/reprobuild",
      "reprobuild.apps.reprobuild")
    let work = createTempDir("killed-status-", "")
    let child = @[getAppFilename(), EndVerb]

    test "through the monitor that wraps an action":
      requireBinary(monitorShimPath(getCurrentDir()),
        "reprobuild.test_fixtures.monitor_shim")
      check wrongRows(engine, @["internal", "io", "monitor", "--depfile",
        work / "action.dep", "--"] & child) == newSeq[string]()

    test "through the monitor of a confined action":
      when defined(macosx):
        check wrongRows(engine, @["internal", "io", "monitor",
          "--net-denied-report=" & (work / "net-denied"), "--depfile",
          work / "confined.dep", "--"] & child) == newSeq[string]()
      else:
        skip("[platform N/A] only on macOS does a supervisor pass the " &
          "confined monitor's status on")

    test "through the cargo edge":
      let provider = requireBinary(
        getCurrentDir() / "build/bin/repro-standard-provider",
        "reprobuild.apps.repro-standard-provider")
      check wrongRows(provider, @["--cargo-edge", "--"] & child) ==
        newSeq[string]()

    test "through the graph helper's CMake regeneration":
      let helper = requireBinary(getCurrentDir() / "build/bin/reprobuild-helper",
        "reprobuild.apps.reprobuild-helper")
      let tree = work / "cmake"
      createDir(tree)
      writeFile(tree / "reprobuild.nim", "# what a CMake that ends 0 left\n")
      writeFile(tree / "metadata", "source_dir=" & tree & "\nbinary_dir=" &
        tree & "\ncmake_command=" & getAppFilename() & "\n")
      check wrongRows(helper, ["internal", "cmake-regenerate", "--metadata",
        tree / "metadata", "--depfile", tree / "regenerate.d"]) ==
        newSeq[string]()

    test "through the thin client, from the build's daemon":
      let client = requireBinary(getCurrentDir() / "build/bin/repro",
        "reprobuild.apps.repro")
      let stateDir = work / "daemon"
      createDir(stateDir)
      let endpoint = daemonSocketEndpoint("repro-killed-status-" &
        $getCurrentProcessId())
      let daemon = startProcess(getAppFilename(),
        args = [ServeVerb, endpoint, stateDir], options = {poParentStreams})
      defer:
        try: requestUserDaemonShutdown(endpoint)
        except CatchableError: discard
        let stop = epochTime() + 20.0
        while daemon.running and epochTime() < stop: sleep(50)
        if daemon.running: daemon.kill()
        discard daemon.waitForExit()
        daemon.close()
        try: removeFile(endpoint) except OSError: discard
      let ready = epochTime() + 60.0
      while not queryUserDaemonStatus(endpoint).running and daemon.running and
          epochTime() < ready:
        sleep(50)
      require daemon.running
      for expected in [137, 143, 0, 1, 127]:
        var env = newStringTable(modeCaseSensitive)
        for k, v in envPairs(): env[k] = v
        # Set at all, it makes the client leave the build to the engine.
        env.del("REPRO_DAEMON")
        env["REPRO_FULL_CLI"] = getAppFilename()
        env["REPRO_DAEMON_ENDPOINT"] = endpoint
        env["REPRO_DAEMON_STATE_DIR"] = stateDir
        let run = execCmdEx(quoteShellCommand([client, "build",
          "--progress=quiet", $expected]), env = env)
        checkpoint $expected & " arrived as " & $run.exitCode & ": " &
          run.output
        check run.exitCode == expected

    removeDir(work)
  else:
    test "POSIX only":
      skip("[platform N/A] a signal death is a POSIX status")
