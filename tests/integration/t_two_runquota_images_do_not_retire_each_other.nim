## Two `runquotad` images used by one user do not retire each other's per-user
## daemon while it is busy.
##
## THE WAR THIS PINS. Two current `repro` builds of one user carried different
## `runquotad` images, so their handover candidates had different digests. An
## invocation of image B found image A's daemon serving A's build and asked it
## to make way. It was marked retiring and exited the moment its last client
## left, whoever that was. The next invocation of A then retired B's, and so
## on: the user's daemon changed image at almost every alternation. The cases:
##
##   * BUSY: A's daemon serves a build (a session connection is open). An
##     invocation of B runs the real auto-start (`startAutoRunQuotaIfNeeded`),
##     which joins A's daemon instead of starting B's. Every client then
##     leaves, and A's daemon is STILL ALIVE: nothing marked it retiring.
##     Before the fix the same invocation marked it, and it exited within
##     moments of the last close.
##   * IDLE: nobody uses A's daemon. The same invocation of B makes it go, and
##     B's daemon is started in its place: an image change still rolls forward
##     once the old daemon is idle.
##
## TWO REAL IMAGES, ONE PROGRAM. Image B is a copy of the real `runquotad`
## with one byte appended: a different content digest (`imageDigestOf`), and
## the same program, since an ELF loader ignores trailing bytes. Nothing
## stands in for a daemon. Both are real `runquotad` processes on real
## sockets with real lifetime locks, and the code under test is the
## production auto-start and `decideRunQuotaHandover`.
##
## FALSIFIABILITY. Against runquota `23e438c` (no `declined`) with reprobuild
## `3e2190670`, the BUSY case fails: A's daemon is gone after the last close.
##
## ISOLATION. A scratch per-user endpoint directory
## (`isolateUserRunQuota`, `RUNQUOTA_USER_ENDPOINT_DIR`). Every daemon a case
## caused to be started there is stopped in a `defer`, by its recorded pid.
##
## LINUX ONLY: which daemon holds the endpoint is read from `/proc/locks`
## (`lifetimeLockHolderPid`).

import std/[os, osproc, tempfiles, unittest]

import repro_cli_support
import repro_test_support/per_user_runquota
import repro_test_support/reasoned_skip
import runquota_client
from runquota_core/image_digest import imageDigestOf

when defined(linux):
  proc secondImage(original, directory: string): string =
    ## A copy of `original` with one byte appended: another digest, the same
    ## program.
    result = directory / "runquotad-b"
    copyFile(original, result)
    let f = open(result, fmAppend)
    f.write("\n")
    f.close()
    setFilePermissions(result, {fpUserRead, fpUserWrite, fpUserExec})

  type Images = object
    a, b: string

  proc startAs(image: string): owned(Process) =
    ## One invocation's auto-start, as `repro` runs it, with `image` as the
    ## candidate (`RUNQUOTAD_BIN`), and the per-invocation memo cleared so
    ## the next invocation of another image does not inherit it. The
    ## auto-start is turned on explicitly (`REPROBUILD_AUTO_RUNQUOTA=1`): the
    ## environment a suite runs in may turn it off.
    ##
    ## THE PER-USER PATH, EVEN ON A PROVISIONED HOST. A host whose host-wide
    ## service answers is adopted before the per-user daemon is considered,
    ## so the case enters the per-user adopt-or-start the way a nested `repro`
    ## does: an inherited `RUNQUOTA_SOCKET` naming the per-user socket (the
    ## scratch one `isolateUserRunQuota` chose). A socket an earlier
    ## invocation of the case already published is left as it is.
    resetInvocationRunQuotaDaemonBin()
    putEnv("REPROBUILD_AUTO_RUNQUOTA", "1")
    putEnv("RUNQUOTAD_BIN", image)
    if getEnv("RUNQUOTA_SOCKET").len == 0:
      putEnv("RUNQUOTA_SOCKET",
        userSocketIn(getEnv("RUNQUOTA_USER_ENDPOINT_DIR")))
    startAutoRunQuotaIfNeeded(false)

  suite "two runquotad images of one user":
    let savedAuto = getEnv("REPROBUILD_AUTO_RUNQUOTA")
    let hadAuto = existsEnv("REPROBUILD_AUTO_RUNQUOTA")
    let realDaemon = findRunQuotaDaemonBin()
    if realDaemon.len == 0:
      test "no runquotad on this host":
        skip("no runquotad found (RUNQUOTAD_BIN, PATH, sibling build); " &
          "the two images are copies of one")
    else:
      let scratch = createTempDir("repro-rqwar-", "")
      let images = Images(a: realDaemon, b: secondImage(realDaemon, scratch))
      doAssert imageDigestOf(images.a) != imageDigestOf(images.b)

      test "a busy daemon of another image is joined, and outlives it":
        let isolated = isolateUserRunQuota()
        let savedBin = getEnv("RUNQUOTAD_BIN")
        let hadBin = existsEnv("RUNQUOTAD_BIN")
        var startedPids: seq[int] = @[]
        defer:
          for pid in startedPids:
            stopUserDaemon(isolated.socket, pid)
          isolated.release()
          resetInvocationRunQuotaDaemonBin()
          if hadBin: putEnv("RUNQUOTAD_BIN", savedBin)
          else: delEnv("RUNQUOTAD_BIN")

        # Image A's invocation starts the per-user daemon, and its build
        # holds a session connection open.
        var first = startAs(images.a)
        require first != nil
        let daemonA = processID(first)
        startedPids.add(daemonA)
        require lifetimeLockHolderPid(isolated.socket) == daemonA
        var buildA = connectDefault()

        # Image B's invocation while A's build runs: it JOINS A's daemon.
        var second = startAs(images.b)
        check second == nil
        check lifetimeLockHolderPid(isolated.socket) == daemonA

        # Every client leaves: B's invocation, A's build, A's invocation.
        releaseAutoRunQuotaProcess(second)
        buildA.close()
        releaseAutoRunQuotaProcess(first)

        # Not retired, so still there. Before the fix it was marked retiring
        # by B's invocation and exited within moments of the last close.
        sleep(2_000)
        check pidAlive(daemonA)
        check lifetimeLockHolderPid(isolated.socket) == daemonA

      test "an idle daemon of another image makes way for this one's":
        let isolated = isolateUserRunQuota()
        let savedBin = getEnv("RUNQUOTAD_BIN")
        let hadBin = existsEnv("RUNQUOTAD_BIN")
        var startedPids: seq[int] = @[]
        defer:
          for pid in startedPids:
            stopUserDaemon(isolated.socket, pid)
          isolated.release()
          resetInvocationRunQuotaDaemonBin()
          if hadBin: putEnv("RUNQUOTAD_BIN", savedBin)
          else: delEnv("RUNQUOTAD_BIN")

        var first = startAs(images.a)
        require first != nil
        let daemonA = processID(first)
        startedPids.add(daemonA)
        releaseAutoRunQuotaProcess(first)   # A is idle now

        var second = startAs(images.b)
        check second != nil
        if second != nil:
          let daemonB = processID(second)
          startedPids.add(daemonB)
          check daemonB != daemonA
          check lifetimeLockHolderPid(isolated.socket) == daemonB
        check not pidAlive(daemonA)
        releaseAutoRunQuotaProcess(second)

      removeDir(scratch)
    if hadAuto: putEnv("REPROBUILD_AUTO_RUNQUOTA", savedAuto)
    else: delEnv("REPROBUILD_AUTO_RUNQUOTA")
