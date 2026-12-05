## A `repro` that finds another launcher holding the per-user RunQuota start
## lock says so, names the holder, and gives up with a diagnosis instead of
## waiting forever.
##
## ## The defect this locks out
##
## `adoptOrStartUserRunQuota` serialises launchers on `<socket>.start`, and
## took it with one blocking `flock(LOCK_EX)`: no message, no bound. A
## launcher behind a holder that never let go waited for as long as the
## holder lived, and every later `repro` of the user queued behind it the
## same way, all of them printing nothing. Found while investigating
## codetracer CI's silent `build-once` runs (2026-11-28, repro 0.2.36); those
## runs turned out to be slow preparation rather than this wait, but the
## wait is the one place on the adoption path with no bound at all.
##
## After the fix the wait is announced after two seconds, naming the socket,
## the lock and the holder's pid, and after `REPRO_RUNQUOTA_START_LOCK_TIMEOUT`
## seconds the launch fails with the same facts and the remedies.
##
## ## What is graded, and how
##
## * the production wiring: the real `startAutoRunQuotaIfNeeded`, against a
##   scratch per-user endpoint (`isolateUserRunQuota`), while THIS process
##   holds the start lock. The call runs in a child (this binary re-executed
##   with a flag), because before the fix it never returns: the parent bounds
##   it at 60 s and a child still running then is the failure. The child must
##   exit non-zero within the bound, having announced the wait with this
##   process's pid and failed naming the start lock;
## * `waitForStartLock` itself: it takes a free lock at once and says
##   nothing, and against a holder it announces and raises at its bound.
##
## Mocking: none. The real lock file on a real filesystem, held by a real
## second open file description; `/proc/locks` names the holder.

import std/[os, osproc, posix, streams, strutils, times, unittest]

import repro_core/process_streams
import repro_cli_support
import repro_cli_support/user_runquota_daemon
import repro_core/file_lock
import repro_test_support/per_user_runquota
import repro_test_support/reasoned_skip
import runquota_ipc

const childFlag = "--repro-test-start-lock-child"

var lockExFlag {.importc: "LOCK_EX", header: "<sys/file.h>".}: cint
proc testFlock(fd: cint; operation: cint): cint {.
  importc: "flock", header: "<sys/file.h>".}

proc holdLock(path: string): cint =
  ## A second open file description on ``path``, holding it exclusively.
  result = posix.open(path.cstring, O_RDWR or O_CREAT or O_CLOEXEC,
    Mode(0o600))
  doAssert result >= 0, "cannot open " & path
  doAssert testFlock(result, lockExFlag) == 0, "cannot lock " & path

block:
  let params = commandLineParams()
  if params.len == 1 and params[0] == childFlag:
    try:
      var daemon = startAutoRunQuotaIfNeeded(false)
      releaseAutoRunQuotaProcess(daemon)
      stderr.writeLine("CHILD-RETURNED")
      quit(0)
    except CatchableError as err:
      stderr.writeLine("CHILD-RAISED: " & err.msg)
      quit(3)

suite "the RunQuota start-lock wait is loud and bounded":
  test "waitForStartLock takes a free lock at once and says nothing":
    let dir = scratchUserEndpointDir()
    createDir(dir)
    let path = dir / "free.start"
    let fd = openEndpointLockFile(path, create = true)
    defer: releaseEndpointLock(fd)
    var lines: seq[string] = @[]
    let started = epochTime()
    waitForStartLock(fd, path, dir / "runquotad.sock", 3_000,
      flockHolderPids, proc (line: string) = lines.add(line))
    check epochTime() - started < 1.0
    check lines.len == 0

  test "waitForStartLock announces the holder and raises at its bound":
    let dir = scratchUserEndpointDir()
    createDir(dir)
    let path = dir / "held.start"
    let holder = holdLock(path)
    defer: discard posix.close(holder)
    let fd = openEndpointLockFile(path, create = true)
    defer: releaseEndpointLock(fd)
    var lines: seq[string] = @[]
    var raised = ""
    let started = epochTime()
    try:
      waitForStartLock(fd, path, dir / "runquotad.sock", 3_500,
        flockHolderPids, proc (line: string) = lines.add(line))
    except OSError as err:
      raised = err.msg
    let waited = epochTime() - started
    check waited >= 3.0
    check waited < 10.0
    check lines.len >= 1
    if lines.len >= 1:
      check "waiting for another launcher" in lines[0]
      check path in lines[0]
      # The holder is this very process, which `flockHolderPids` leaves out
      # by design; the production case below names a holder in another
      # process.
    check "start lock " & path in raised
    check startLockTimeoutEnvVar in raised

  test "the production auto-start fails, naming the holder, instead of waiting forever":
    let realDaemon = findRunQuotaDaemonBin()
    if realDaemon.len == 0:
      skip("no runquotad on this host; the adopt-or-start path is not reached without one")
    else:
      let isolated = isolateUserRunQuota()
      # Inherited by the child: the per-user path even where the host's
      # service answers, which the child would otherwise adopt at once.
      isolated.enterPerUserPath()
      let savedAuto = getEnv("REPROBUILD_AUTO_RUNQUOTA")
      let hadAuto = existsEnv("REPROBUILD_AUTO_RUNQUOTA")
      let savedTimeout = getEnv(startLockTimeoutEnvVar)
      let hadTimeout = existsEnv(startLockTimeoutEnvVar)
      let savedBin = getEnv("RUNQUOTAD_BIN")
      let hadBin = existsEnv("RUNQUOTAD_BIN")
      defer:
        if hadBin: putEnv("RUNQUOTAD_BIN", savedBin)
        else: delEnv("RUNQUOTAD_BIN")
        if hadAuto: putEnv("REPROBUILD_AUTO_RUNQUOTA", savedAuto)
        else: delEnv("REPROBUILD_AUTO_RUNQUOTA")
        if hadTimeout: putEnv(startLockTimeoutEnvVar, savedTimeout)
        else: delEnv(startLockTimeoutEnvVar)
        isolated.release()
      putEnv("REPROBUILD_AUTO_RUNQUOTA", "1")
      putEnv("RUNQUOTAD_BIN", realDaemon)
      putEnv(startLockTimeoutEnvVar, "4")
      ensureUserEndpointDir(isolated.dir)
      let holder = holdLock(startLockPath(isolated.socket))
      defer: discard posix.close(holder)

      let child = startProcess(getAppFilename(), args = [childFlag],
        options = {poStdErrToStdOut})
      let started = epochTime()
      var exitCode = -1
      while epochTime() - started < 60.0:
        exitCode = child.peekExitCode()
        if exitCode != -1:
          break
        sleep(100)
      if exitCode == -1:
        child.kill()
        discard child.waitForExit()
      let output = drainStream(child.outputStream)
      child.close()
      checkpoint("child output:\n" & output)
      # Before the fix the child never returned: it is still blocked in
      # flock(LOCK_EX) when the 60 s bound kills it.
      check exitCode == 3
      check "waiting for another launcher" in output
      when defined(linux):
        check ("pid " & $getCurrentProcessId()) in output
      check "CHILD-RAISED:" in output
      check ("start lock " & startLockPath(isolated.socket)) in output
      # Nothing was started behind the held lock.
      check not lifetimeLockHeld(isolated.socket)
