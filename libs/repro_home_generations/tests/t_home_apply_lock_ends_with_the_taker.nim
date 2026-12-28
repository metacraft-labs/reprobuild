## The home apply lock ends with the process that took it.
##
## An `flock` belongs to the open file description, so a child that
## inherited the lock descriptor keeps the lock after the taker is gone.
## `repro home apply` starts services while it holds `apply.lock`; a
## survivor of a killed apply must not leave the next apply answering
## `EApplyBusy`.
##
## The taker is a re-executed copy of this binary. It takes the lock,
## starts a child that execs this same binary and waits, and itself waits
## to be killed. The parent then ends the taker and takes the lock again
## with a zero timeout. The surviving child is killed in a `finally`,
## including when an assertion fails.
##
## POSIX only: the Windows lock is an exclusive `CreateFileW` handle,
## which this inheritance case does not describe.

import std/[os, osproc, strtabs, strutils, tempfiles, unittest]

import repro_home_generations

const
  TakerEnv = "REPRO_HOME_APPLY_LOCK_TAKER"
  SurvivorEnv = "REPRO_HOME_APPLY_LOCK_SURVIVOR"
  StateEnv = "REPRO_HOME_APPLY_LOCK_STATE"
  PidEnv = "REPRO_HOME_APPLY_LOCK_CHILD_PID"
  ReadyEnv = "REPRO_HOME_APPLY_LOCK_READY"

when defined(posix):
  import std/posix

  proc survivorMain() =
    ## Outlive the taker. `exec` of this same binary is the child the
    ## apply would leave behind: a service started while the lock is held.
    while true:
      sleep(1000)

  proc takerMain() =
    var lock = acquireApplyLock(getEnv(StateEnv))
    var env = newStringTable()
    for k, v in envPairs():
      env[k] = v
    env[SurvivorEnv] = "1"
    env.del(TakerEnv)
    let child = startProcess(getAppFilename(), env = env)
    writeFile(getEnv(PidEnv), $child.processId)
    writeFile(getEnv(ReadyEnv), "ready")
    while true:
      sleep(1000)
    releaseApplyLock(lock)

  if getEnv(SurvivorEnv) == "1":
    survivorMain()
    quit(0)
  if getEnv(TakerEnv) == "1":
    takerMain()
    quit(0)

  proc waitForFile(path: string; timeoutMs: int): bool =
    var elapsed = 0
    while elapsed < timeoutMs:
      if fileExists(path):
        return true
      sleep(20)
      elapsed += 20
    fileExists(path)

  proc endPid(pid: int) =
    if pid <= 0:
      return
    discard posix.kill(Pid(pid), SIGKILL)
    for _ in 0 ..< 50:
      if posix.kill(Pid(pid), 0) != 0:
        return
      sleep(20)

suite "home apply lock ends with the taker":

  test "a child that outlives the taker does not keep apply.lock":
    when not defined(posix):
      skip()
    else:
      let scratch = createTempDir("home-apply-lock-ends-", "")
      let stateDir = scratch / "state"
      let pidFile = scratch / "child.pid"
      let readyFile = scratch / "ready"
      var taker: Process = nil
      var survivor = 0
      try:
        var env = newStringTable()
        for k, v in envPairs():
          env[k] = v
        env[TakerEnv] = "1"
        env[StateEnv] = stateDir
        env[PidEnv] = pidFile
        env[ReadyEnv] = readyFile
        taker = startProcess(getAppFilename(), env = env)
        check waitForFile(readyFile, 10_000)
        require fileExists(pidFile)
        survivor = parseInt(readFile(pidFile).strip())
        check survivor > 0
        taker.kill()
        discard taker.waitForExit()
        var again = acquireApplyLock(stateDir, timeoutSeconds = 0)
        check again.held
        releaseApplyLock(again)
      finally:
        if taker != nil:
          if taker.running():
            taker.kill()
            discard taker.waitForExit()
          taker.close()
        endPid(survivor)
        if dirExists(scratch):
          removeDir(scratch)
