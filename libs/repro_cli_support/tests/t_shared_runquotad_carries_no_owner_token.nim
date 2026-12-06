## The shared per-user `runquotad` must not carry the test runner's ownership
## token of whichever invocation happened to start it.
##
## `repro_test_runner` ends every process whose environment carries a finished
## case's `REPRO_TEST_RUNNER_OWNER_TOKEN`. The per-user daemon is shared by
## every invocation of the user, so a daemon that inherited the token was
## killed when the case that started it ended, under every other case's live
## lease; their next frame failed with `Broken pipe` (full runs 52 and 56).
## The fix (7fba1502880) was lost in the merge d9621fdbafd, which took the
## other side of a conflict in `user_runquota_daemon.nim`; this test is what
## would have noticed.
##
## No mocks: the real `spawnDetachedUserDaemon` starts a real process, and its
## environment is read back from `/proc/<pid>/environ`.

import std/[os, posix, strutils, unittest]
import repro_test_support/reasoned_skip

when defined(linux):
  import repro_cli_support/user_runquota_daemon

  const OwnerTokenEnv = "REPRO_TEST_RUNNER_OWNER_TOKEN"

  proc environOf(pid: int): seq[string] =
    try: readFile("/proc/" & $pid & "/environ").split('\0')
    except IOError, OSError: @[]

  suite "the shared runquotad carries no owner token":
    test "a daemon started under a case's token does not inherit it":
      let scratch = getTempDir() / "rqtoken-" & $getpid()
      createDir(scratch)
      defer: removeDir(scratch)
      let previous = getEnv(OwnerTokenEnv)
      let hadToken = existsEnv(OwnerTokenEnv)
      putEnv(OwnerTokenEnv, "case-token-under-test")
      # A marker the daemon DOES inherit, so an empty read cannot pass.
      putEnv("REPRO_TEST_SHARED_RUNQUOTAD_MARKER", "inherited")
      defer:
        if hadToken: putEnv(OwnerTokenEnv, previous)
        else: delEnv(OwnerTokenEnv)
        delEnv("REPRO_TEST_SHARED_RUNQUOTAD_MARKER")
      let logPath = scratch / "daemon.log"
      let logFd = openUserDaemonLog(logPath)
      var launch: UserDaemonLaunch
      try:
        launch = spawnDetachedUserDaemon("/bin/sh", @["-c", "sleep 30"],
          logFd)
      finally:
        closeUserDaemonLog(logFd)
      var environ: seq[string]
      let pid = waitForUserDaemon(launch, "/bin/sh", scratch / "none.sock",
        logPath, proc (): bool =
          # Read only once the daemon has exec'd: before that its environ
          # is still this test's original block.
          let exe =
            try: expandSymlink("/proc/" & $launch.daemon & "/exe")
            except OSError: ""
          if exe.len == 0 or exe == getAppFilename():
            return false
          environ = environOf(launch.daemon)
          environ.len > 1)
      defer: discard posix.kill(Pid(pid), SIGKILL)
      check "REPRO_TEST_SHARED_RUNQUOTAD_MARKER=inherited" in environ
      for entry in environ:
        check not entry.startsWith(OwnerTokenEnv & "=")
else:
  suite "the shared runquotad carries no owner token":
    test "a daemon started under a case's token does not inherit it":
      skip("platform N/A: reads the daemon's environment from /proc, which is Linux-only")
