## The per-user `runquotad` pin names every session's candidate, and a per-user
## daemon that refuses this client is left alone while `repro` runs its own
## beside it. Both keep two current builds of one user from retiring each
## other's per-user daemon (see `t_two_runquota_images_do_not_retire_each_other`).
##
##   * PIN: with `runquota daemon pin` naming image A and no `RUNQUOTAD_BIN`,
##     the candidate is A even with image B first on `PATH`. So an invocation
##     whose shell carries B adopts A's daemon as `current` and asks nothing.
##     A pin whose target has gone is an error (`DaemonPinError`), never a
##     quiet fall-through to `PATH`.
##   * BESIDE: the per-user socket is held by a daemon that refuses this
##     client's handshake. Until now the auto-start failed with "refused this
##     client". Now it leaves that daemon alone and starts this install's
##     `runquotad` beside it, at `runquotad-<digest12>.sock` in the same
##     directory, and publishes that socket. A nested invocation that
##     inherits it adopts the same daemon.
##
## TWO REAL IMAGES, ONE PROGRAM: image B is the real `runquotad` with one byte
## appended (another digest, the same program).
##
## THE ONE STAND-IN, AND WHY IT IS JUSTIFIED. No `runquotad` this test can run
## refuses a client of its own build at `Hello`: the case is a daemon of
## another protocol major, which does not exist yet. So this binary, run as
## `--refusing-runquotad <socket>`, holds the endpoint's lifetime lock,
## listens through runquota's own `bindEndpoint`, and answers every `Hello`
## with the error frame a real daemon sends for a refusal (`rqError`,
## response and error flags, a `ProtocolErrorMessage` with
## `diagUnsupportedVersion`). What the code under test sees is the real lock,
## the real socket and a real RQSP error frame. Everything else is real: the
## daemon started beside it is the real `runquotad`, and the auto-start is
## production code.
##
## FALSIFIABILITY. At reprobuild `3e2190670` the PIN cases do not compile (no
## pin), and the BESIDE case fails with "refused this client".
##
## ISOLATION and LINUX ONLY: as `t_two_runquota_images_do_not_retire_each_other`.

import std/[os, osproc, strtabs, tempfiles, unittest]

import repro_cli_support
import repro_runquota
import repro_core/process_env
import repro_test_support/per_user_runquota
import repro_test_support/reasoned_skip
import runquota_core
import runquota_ipc except connectDefault
import runquota_ipc/daemon_pin
import runquota_protocol
from runquota_core/image_digest import imageDigestOf

const RefusingDaemonFlag = "--refusing-runquotad"

when defined(linux):
  import std/posix

  if paramCount() == 2 and paramStr(1) == RefusingDaemonFlag:
    # The refusing daemon: alive (lifetime lock, listening) and refusing
    # every client at `Hello`. See the header. Runs until it is killed.
    let socket = paramStr(2)
    ensureUserEndpointDir(socket.parentDir)
    let lifetimeLock = acquireLifetimeLock(socket)
    doAssert lifetimeLock >= 0
    var listener = bindEndpoint(unixEndpoint(socket))
    while true:
      var connection = acceptConnection(listener)
      var frame: RqspFrame
      try:
        if connection.receiveFrame(frame, 5_000):
          let payload = encodeProtocolError(ProtocolErrorMessage(
            diagnostic: diagnostic(diagUnsupportedVersion,
              "this runquotad speaks another RQSP major")))
          connection.sendFrame(encodeFrame(rqError,
            FrameFlagResponse or FrameFlagError, frame.header.requestId,
            payload))
      except CatchableError:
        discard
      connection.close()

  proc copyAsImage(original, path: string; extraByte: bool) =
    copyFile(original, path)
    if extraByte:
      let f = open(path, fmAppend)
      f.write("\n")
      f.close()
    setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})

  proc startAs(image: string): owned(Process) =
    ## One invocation's auto-start, turned on explicitly
    ## (`REPROBUILD_AUTO_RUNQUOTA=1`), with `image` as the candidate, or the
    ## search's own answer when `image` is empty.
    ## Enters the per-user path as a nested `repro` does, through an
    ## inherited `RUNQUOTA_SOCKET` naming the scratch per-user socket, so a
    ## host-wide service that answers is not adopted first (see
    ## `t_two_runquota_images_do_not_retire_each_other`'s `startAs`). A
    ## socket already published -- the beside one included -- is kept.
    resetInvocationRunQuotaDaemonBin()
    putEnv("REPROBUILD_AUTO_RUNQUOTA", "1")
    if getEnv("RUNQUOTA_SOCKET").len == 0:
      putEnv("RUNQUOTA_SOCKET",
        userSocketIn(getEnv("RUNQUOTA_USER_ENDPOINT_DIR")))
    if image.len > 0: putEnv("RUNQUOTAD_BIN", image)
    else: delEnv("RUNQUOTAD_BIN")
    startAutoRunQuotaIfNeeded(false)

  suite "runquotad pin and daemon beside":
    let savedAuto = getEnv("REPROBUILD_AUTO_RUNQUOTA")
    let hadAuto = existsEnv("REPROBUILD_AUTO_RUNQUOTA")
    let realDaemon = findRunQuotaDaemonBin()
    if realDaemon.len == 0:
      test "no runquotad on this host":
        skip("no runquotad found (RUNQUOTAD_BIN, PATH, sibling build); " &
          "the pinned and beside daemons are copies of one")
    else:
      let scratch = createTempDir("repro-rqpin-", "")
      let imageA = scratch / "a" / "runquotad"
      let imageB = scratch / "b" / "runquotad"
      createDir(imageA.parentDir)
      createDir(imageB.parentDir)
      copyAsImage(realDaemon, imageA, extraByte = false)
      copyAsImage(realDaemon, imageB, extraByte = true)
      doAssert imageDigestOf(imageA) != imageDigestOf(imageB)
      let savedBin = getEnv("RUNQUOTAD_BIN")
      let hadBin = existsEnv("RUNQUOTAD_BIN")
      let savedPath = getEnv("PATH")

      test "the pin names the candidate ahead of PATH, and a broken pin is an error":
        let isolated = isolateUserRunQuota()
        defer:
          isolated.release()
          putEnv("PATH", savedPath)
          if hadBin: putEnv("RUNQUOTAD_BIN", savedBin)
          else: delEnv("RUNQUOTAD_BIN")
        delEnv("RUNQUOTAD_BIN")
        putEnv("PATH", imageB.parentDir & ":" & savedPath)
        check findRunQuotaDaemonBin() == imageB
        check writeDaemonPin(imageA) == imageA
        check findRunQuotaDaemonBin() == imageA
        # An explicit per-session choice still wins over the per-user pin.
        putEnv("RUNQUOTAD_BIN", imageB)
        check findRunQuotaDaemonBin() == imageB
        delEnv("RUNQUOTAD_BIN")
        # The pinned file goes away: an error, not a quiet PATH fall-through.
        let gone = scratch / "gone-runquotad"
        copyAsImage(realDaemon, gone, extraByte = false)
        discard writeDaemonPin(gone)
        removeFile(gone)
        expect DaemonPinError:
          discard findRunQuotaDaemonBin()
        check clearDaemonPin()
        check findRunQuotaDaemonBin() == imageB

      test "with A pinned, an invocation whose PATH carries B adopts A's daemon":
        let isolated = isolateUserRunQuota()
        var startedPids: seq[int] = @[]
        defer:
          for pid in startedPids:
            stopUserDaemon(isolated.socket, pid)
          discard clearDaemonPin()
          isolated.release()
          resetInvocationRunQuotaDaemonBin()
          putEnv("PATH", savedPath)
          if hadBin: putEnv("RUNQUOTAD_BIN", savedBin)
          else: delEnv("RUNQUOTAD_BIN")
        discard writeDaemonPin(imageA)
        putEnv("PATH", imageB.parentDir & ":" & savedPath)
        var first = startAs("")
        require first != nil
        let daemonA = processID(first)
        startedPids.add(daemonA)
        releaseAutoRunQuotaProcess(first)   # idle: a handover would retire it
        var second = startAs("")
        check second == nil                 # adopted as `current`, not replaced
        check lifetimeLockHolderPid(isolated.socket) == daemonA
        releaseAutoRunQuotaProcess(second)

      test "a daemon that refuses this client is left alone, and one runs beside it":
        let isolated = isolateUserRunQuota()
        var standIn: Process = nil
        var startedPids: seq[int] = @[]
        let beside = isolated.dir / besideUserSocketName(imageDigestOf(imageA))
        defer:
          for pid in startedPids:
            stopUserDaemon(beside, pid)
          if standIn != nil:
            standIn.kill()
            discard standIn.waitForExit(5_000)
            standIn.close()
          isolated.release()
          resetInvocationRunQuotaDaemonBin()
          if hadBin: putEnv("RUNQUOTAD_BIN", savedBin)
          else: delEnv("RUNQUOTAD_BIN")
        # The stand-in binds under the PRIVATE policy, as a per-user daemon
        # does; without it a host with a host-wide configuration refuses a
        # rendezvous directory this user owns.
        var standInEnv = inheritedEnvTable()
        standInEnv["RUNQUOTA_ENDPOINT_SCOPE"] = "private"
        standInEnv["RUNQUOTA_SOCKET"] = isolated.socket
        standIn = startProcess(getAppFilename(),
          args = [RefusingDaemonFlag, isolated.socket], env = standInEnv,
          options = {})
        var waited = 0
        while lifetimeLockHolderPid(isolated.socket) != processID(standIn) and
            waited < 10_000 and standIn.running:
          sleep(50)
          waited += 50
        if not standIn.running:
          checkpoint "the refusing stand-in exited " & $standIn.peekExitCode()
        require lifetimeLockHolderPid(isolated.socket) == processID(standIn)

        var started = startAs(imageA)
        check started != nil
        if started != nil:
          let besideDaemon = processID(started)
          startedPids.add(besideDaemon)
          check getEnv("RUNQUOTA_SOCKET") == beside
          check lifetimeLockHolderPid(beside) == besideDaemon
          check fileExists(userDaemonLogPath(beside))
          # The refusing daemon is untouched.
          check standIn.running
          check lifetimeLockHolderPid(isolated.socket) == processID(standIn)
          # A nested invocation inherits the beside socket and adopts it.
          var nested = startAs(imageA)
          check nested == nil
          check lifetimeLockHolderPid(beside) == besideDaemon
          releaseAutoRunQuotaProcess(nested)
          releaseAutoRunQuotaProcess(started)

      removeDir(scratch)
    if hadAuto: putEnv("REPROBUILD_AUTO_RUNQUOTA", savedAuto)
    else: delEnv("REPROBUILD_AUTO_RUNQUOTA")
