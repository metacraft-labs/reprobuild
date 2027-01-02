## A RunQuota helper that writes more than its output pipe holds does not
## hang the build.
##
## The engine starts the helper (`repro internal runquota-helper`) with its
## stdout and stderr merged on one pipe. It used to read that pipe only after
## the helper had exited, and to wait for the exit by polling. A helper that
## writes more than the pipe holds blocks in `write`, so it never exits, and
## the build waits forever. How much a pipe holds depends on the host: 64 KiB
## by default on Linux, 8 KiB once the user is past
## `fs.pipe-user-pages-soft`. The case therefore writes 200 KiB, more than
## any default pipe holds, so it fails without the fix on every host.
##
## The build runs in a child process (this binary in the build role) under a
## deadline, so a hang is a failed case and not a hung suite. The case also
## checks that the helper's output still reaches the action's stderr, as the
## start and the end of it with the middle omitted, so the memory the engine
## keeps for it is bounded.
##
## MOCK POLICY -- ONE STAND-IN. The helper is this binary in a helper role,
## named through `BuildEngineConfig.runQuotaCliPath`: it writes 200 KiB to
## stdout, then the result file the engine reads, and exits 0, without asking
## a RunQuota daemon for a lease or running the action. The real helper
## cannot be used: it needs a reachable daemon, and how much it writes is not
## something a test can set; what is under test is the engine's handling of
## the pipe, which is real here, as are `runBuild`, its scheduler loop and the
## child processes. POSIX only: the case needs the helper route without a
## daemon; on Windows the same code is reached through `waitAnyProcessExitWindows`
## and is checked by reading.

import std/[os, osproc, strutils, times, unittest]
import repro_core/ambient_execution

when defined(posix):
  import repro_build_engine

  const
    BuildRoleFlag = "--pipe-wait-build-root="
    HeadMarker = "HELPER-OUTPUT-HEAD"
    TailMarker = "HELPER-OUTPUT-TAIL"
    HelperBytes = 200 * 1024
    DeadlineSec = 120.0
      ## The build runs one action that does nothing. Without the fix it
      ## never ends; with it, it ends in well under a second. Wide, so a
      ## loaded shared host does not turn slowness into a failure.

  proc helperRole(): bool =
    paramCount() >= 2 and paramStr(1) == "internal" and
      paramStr(2) == "runquota-helper"

  proc runHelperRole() =
    ## Write more than any default pipe holds, then the result file.
    var resultPath = ""
    for i in 3 .. paramCount():
      let arg = paramStr(i)
      if arg == "--": break
      if arg.startsWith("--result") and '=' in arg:
        resultPath = arg.split('=', 1)[1]
    stdout.write(HeadMarker & "\n")
    let line = repeat('x', 99) & "\n"
    var written = 0
    while written < HelperBytes:
      stdout.write(line)
      written += line.len
    stdout.write(TailMarker & "\n")
    stdout.flushFile()
    if resultPath.len == 0:
      quit(3)
    writeFile(resultPath, """{"lease_id": 0, "exit_code": 0, """ &
      """"stdout": "", "stderr": ""}""")
    quit(0)

  proc runBuildRole(root: string) =
    ## The helper route without a daemon: no bypass, no fallback to it, no
    ## inline session, and no parent lease to ask a daemon about.
    delEnv("REPROBUILD_NO_RUNQUOTA")
    delEnv("RUNQUOTA_PARENT_LEASE")
    # A make or cargo jobserver in the caller's environment would make the
    # build join a jobserver bridge, which takes the bypass route.
    delEnv("MAKEFLAGS")
    delEnv("CARGO_MAKEFLAGS")
    var config = defaultBuildEngineConfig(root / "cache")
    config.runQuotaCliPath = getAppFilename()
    config.maxParallelism = 1'u32
    let run = runBuild(graph([action("pipe-wait", @["true"], cwd = root,
      cacheable = false,
      governingLockIdentity = lockIdentityOutsideSolvedGraph())]), config)
    var report = ""
    if run.results.len == 1:
      let res = run.results[0]
      report = "status=" & $res.status & "\nbackend=" & res.runQuotaBackend &
        "\nstderrLen=" & $res.stderr.len & "\n" & res.stderr
    else:
      report = "results=" & $run.results.len
    writeFile(root / "report.txt", report)
    quit(0)

  if helperRole():
    runHelperRole()
  for i in 1 .. paramCount():
    if paramStr(i).startsWith(BuildRoleFlag):
      runBuildRole(paramStr(i)[BuildRoleFlag.len .. ^1])

  suite "the RunQuota helper's output pipe":
    test "a helper that writes 200 KiB before it exits does not hang the build":
      ## MUTATION TARGET: in `finishRunQuotaProcess`, wait with
      ## `process.waitForExit()` before reading, and drop the
      ## `pumpAvailable` call in the scheduler's wait pass: the build child
      ## blocks, the deadline passes, and the first check fails.
      let root = absolutePath("build" / "test-tmp" /
        "t_runquota_helper_output_is_read_while_it_runs")
      if dirExists(root):
        removeDir(root)
      createDir(root)
      # Uncontrolled on purpose: the child is this test program itself in
      # its build role, not a tool that a typed execution profile describes.
      let child = uncontrolledStartProcess(getAppFilename(),
        args = [BuildRoleFlag & root], options = {poParentStreams})
      let deadline = epochTime() + DeadlineSec
      var code = -1
      while true:
        code = child.peekExitCode()
        if code != -1 or epochTime() >= deadline:
          break
        sleep(50)
      let finished = code != -1
      if not finished:
        # The recorded child only; its helper dies on the broken pipe.
        child.kill()
        discard child.waitForExit()
      child.close()
      check finished
      check code == 0
      let reportPath = root / "report.txt"
      check fileExists(reportPath)
      if finished and fileExists(reportPath):
        let report = readFile(reportPath)
        # Vacuity guard: the helper route was taken, not the bypass.
        check "backend=runquota-helper" in report
        check "status=asSucceeded" in report
        check HeadMarker in report
        check TailMarker in report
        check "bytes of output omitted" in report
        # Bounded: the head and the tail, 64 KiB each, far less than the
        # 200 KiB the helper wrote.
        check report.len < 140 * 1024
        if "status=asSucceeded" notin report:
          echo report[0 ..< min(report.len, 2000)]
else:
  import std/unittest
  import repro_test_support/reasoned_skip
  suite "the RunQuota helper's output pipe":
    test "POSIX only":
      skip("POSIX only: the helper's output pipe is a POSIX pipe")
