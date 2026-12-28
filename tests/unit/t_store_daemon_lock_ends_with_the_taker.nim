## The development store daemon lock ends with the daemon that took it.
##
## An `flock` belongs to the open file description, so a child that
## inherited `.reprostored-dev.lock` keeps the lock after the daemon is
## gone. The next start then reports that a live daemon holds the lock,
## although none is running.
##
## The taker is a re-executed copy of this binary. It takes the lock,
## starts a child that execs this same binary and waits, and itself waits
## to be killed. The parent then ends the taker and takes the lock again.
## Acquisition is already non-blocking, so a leftover holder fails
## immediately. The surviving child is killed in a `finally`, including
## when an assertion fails.
##
## POSIX only: the Windows lock is `LockFileEx` on a handle this
## inheritance case does not describe.

import std/[os, osproc, strtabs, strutils, tempfiles, unittest]

import repro_store_daemon/runtime as daemonRuntime

const
  TakerEnv = "REPRO_STORE_DAEMON_LOCK_TAKER"
  SurvivorEnv = "REPRO_STORE_DAEMON_LOCK_SURVIVOR"
  RootEnv = "REPRO_STORE_DAEMON_LOCK_ROOT"
  PidEnv = "REPRO_STORE_DAEMON_LOCK_CHILD_PID"
  ReadyEnv = "REPRO_STORE_DAEMON_LOCK_READY"

when defined(posix):
  import std/posix

  proc survivorMain() =
    ## Outlive the taker. `exec` of this same binary is a child the
    ## daemon started while it held the lock.
    while true:
      sleep(1000)

  proc takerMain() =
    let config = DevDaemonConfig(
      endpoint: getEnv(RootEnv) / "d.sock",
      storeRoot: getEnv(RootEnv))
    var lock = acquireDevDaemonLock(config)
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
    releaseDevDaemonLock(lock)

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

suite "dev store daemon lock ends with the taker":

  test "a child that outlives the taker does not keep the daemon lock":
    when not defined(posix):
      skip()
    else:
      let storeRoot = createTempDir("store-daemon-lock-ends-", "")
      let pidFile = storeRoot / "child.pid"
      let readyFile = storeRoot / "ready"
      let config = DevDaemonConfig(
        endpoint: storeRoot / "d.sock",
        storeRoot: storeRoot)
      var taker: Process = nil
      var survivor = 0
      try:
        var env = newStringTable()
        for k, v in envPairs():
          env[k] = v
        env[TakerEnv] = "1"
        env[RootEnv] = storeRoot
        env[PidEnv] = pidFile
        env[ReadyEnv] = readyFile
        taker = startProcess(getAppFilename(), env = env)
        check waitForFile(readyFile, 10_000)
        require fileExists(pidFile)
        survivor = parseInt(readFile(pidFile).strip())
        check survivor > 0
        taker.kill()
        discard taker.waitForExit()
        var again = acquireDevDaemonLock(config)
        releaseDevDaemonLock(again)
      finally:
        if taker != nil:
          if taker.running():
            taker.kill()
            discard taker.waitForExit()
          taker.close()
        endPid(survivor)
        if dirExists(storeRoot):
          removeDir(storeRoot)
