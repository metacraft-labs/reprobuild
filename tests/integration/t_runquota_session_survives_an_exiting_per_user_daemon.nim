## A build's RunQuota session that connects to the SHARED PER-USER daemon while
## that daemon is exiting waits for it and reaches the next one; and when no
## daemon can be had, the error does not tell the operator to build or install
## a `runquotad` that is there.
##
## THE DEFECT THIS PINS. The shared per-user daemon exits by itself after its
## idle period. A pre-push gate's interface extraction opened its session in the instant the
## daemon was going: the connection was closed before its ``HelloOk`` and the
## gate failed with "runquota daemon unreachable and bypass is disabled.
## Underlying error: daemon closed the RQSP connection", followed by a remedy
## to build, point at or install a ``runquotad`` that was present and working.
## A new daemon started eight seconds later. The launcher's adopt-or-start
## (``adoptOrStartUserRunQuota``) already handles that case for its own probe
## -- a daemon that holds the lifetime lock and does not answer is waited for,
## then this install's is started (its case 3; ``adoptOrStartUserRunQuota``
## states all three) -- but the build engine's session made
## one ``connectDefault`` and gave up. The cases:
##
##   * a session whose first connection is closed before ``HelloOk`` by a
##     daemon that holds the lifetime lock and is exiting goes through the
##     adopt-or-start, which waits for that daemon's exit and starts the real
##     ``runquotad``; the session is then open against it, and the recovery
##     leaves no hold behind on this thread;
##   * the same for a session that names a class (``RUNQUOTA_CLASS``): the
##     class socket is gone with the exiting daemon, the shared socket closes
##     the connection before ``HelloOk``, and the client library reports a
##     class refusal whose cause is that nobody answered. The session goes
##     through the same adopt-or-start, and its second connect reaches the
##     class socket of the ``runquotad`` started there (given a host file
##     declaring the class through a ``RUNQUOTAD_BIN`` script that execs the
##     real daemon). At reprobuild ``1a4d3cfd53`` every class refusal
##     skipped the recovery, and the session failed on a daemon that was
##     only idling out;
##   * a ``repro build`` that needs a lease and cannot get one, with a
##     ``runquotad`` present (``RUNQUOTAD_BIN``) and the auto-start turned off,
##     names that binary and does not say to build or install one.
##
## WHAT THIS RUNS. The first case calls ``repro_runquota.openRunQuotaSession``
## -- the call the build engine's ``tryEnsureInlineRunQuotaSession`` makes --
## in this process, with ``repro_cli_support`` linked, so its module
## initialisation installs the production recovery
## (``installRunQuotaLauncherHooks``) exactly as it does in ``repro``. It is
## not driven through a ``repro`` command because every command runs the
## auto-start BEFORE its engine opens a session, and that auto-start meets
## the exiting daemon first and already handles it: a command cannot put the
## exiting daemon in front of the session alone. The second case runs the real
## ``repro`` CLI (``REPROBUILD_REPRO``, default ``build/bin/repro``) on a tiny
## project under ``--tool-provisioning=tarball``, whose first edge needs a
## lease. Real sockets, real lock files, the real ``runquotad``
## (``RUNQUOTAD_BIN``, else the one ``requireRunQuotaDaemonBin`` resolves).
##
## THE ONE FIXTURE THAT IS A DAEMON STAND-IN, AND WHY IT IS JUSTIFIED. The
## first case runs this test binary as ``--exiting-runquotad <socket> <ms>
## <log>``: it takes the endpoint's lifetime lock and listens there, through
## runquota's own ``acquireLifetimeLock`` and ``bindEndpoint``, reads each
## client's ``Hello`` and closes the connection without answering, and after
## ``<ms>`` closes its listener, removes its socket and exits, which releases
## the lock. That is what a real ``runquotad`` does to a client whose
## connection lands in the instant of its idle-exit decision -- it holds the
## lock, the socket exists, and the accepted connection is closed unserved --
## but in the real daemon that instant lasts microseconds (and runquota now
## declines to decide while a connection is queued), so a test cannot place a
## session in it on demand. The stand-in holds the instant open for a second.
## What the code under test sees is only the lock, the socket and the closed
## connection, and all three are the real kernel objects. It reads the
## ``Hello`` before closing so the client's failure is always the read of a
## closed connection (the message the issue quotes), never a write racing the
## close. Every connection it closes is logged, so the case can show it really
## put the session through the window.
##
## FALSIFIABILITY. Against reprobuild ``6d7f9babc`` (no recovery in the
## session) the first case fails with "daemon closed the RQSP connection" and
## the second finds "build the sibling runquota daemon" and "install runquotad
## system-wide" in an error about a binary it was given.
##
## ISOLATION. Each case names a scratch endpoint directory through
## ``RUNQUOTA_USER_ENDPOINT_DIR`` and stops, in a ``defer``, every daemon it
## caused to be started there and its stand-in. The real per-user endpoint is
## never touched.
##
## LINUX ONLY: the daemon's identity is read from ``/proc/locks``.

import std/[monotimes, os, osproc, strtabs, strutils, tempfiles, times,
  unittest]

import repro_cli_support
import repro_runquota
import repro_test_support
import repro_test_support/per_user_runquota
import repro_test_support/reasoned_skip
import runquota_ipc except connectDefault
import runquota_protocol

const
  ExitingDaemonFlag = "--exiting-runquotad"
  StandInLifeMillis = 1_500
    ## How long the stand-in holds the endpoint after it is ready. Long
    ## enough that the session's first connection certainly reaches it, short
    ## enough that the adopt-or-start's wait for its exit (bounded at 120 s)
    ## is a small part of the case.

when defined(posix):
  import std/posix

  if paramCount() == 4 and paramStr(1) == ExitingDaemonFlag:
    # The exiting daemon: alive (it holds the lifetime lock and listens) and
    # serving nobody. See the header.
    let socket = paramStr(2)
    let lifeMillis = parseInt(paramStr(3))
    let closedLog = paramStr(4)
    ensureUserEndpointDir(socket.parentDir)
    let lifetimeLock = acquireLifetimeLock(socket)
    doAssert lifetimeLock >= 0
    var listener = bindEndpoint(unixEndpoint(socket))
    let readyFd = listener.acceptWaitHandle
    doAssert readyFd >= 0
    let deadline = getMonoTime() + initDuration(milliseconds = lifeMillis)
    var closed = 0
    while getMonoTime() < deadline:
      var descriptor = TPollfd(fd: cint(readyFd), events: POLLIN)
      if poll(addr descriptor, Tnfds(1), 50.cint) <= 0 or
          (descriptor.revents and POLLIN) == 0:
        continue
      var connection = acceptConnection(listener)
      var frame: RqspFrame
      try:
        discard connection.receiveFrame(frame, 2_000)
      except CatchableError:
        discard
      connection.close()
      inc closed
      writeFile(closedLog, $closed & "\n")
    # Frees the endpoint the way an exiting daemon does: the socket goes,
    # then the process, and the kernel releases the lock with it.
    listener.close()
    if fileExists(socket) or symlinkExists(socket):
      discard posix.unlink(socket.cstring)
    discard tryRemoveFile(socket)
    quit(0)

proc repoRoot(): string =
  currentSourcePath().parentDir.parentDir.parentDir

when defined(linux):
  type SavedEnv = seq[tuple[key: string; present: bool; value: string]]

  proc saveEnv(keys: openArray[string]): SavedEnv =
    for key in keys:
      result.add((key, existsEnv(key), getEnv(key)))

  proc restoreEnv(saved: SavedEnv) =
    for entry in saved:
      if entry.present: putEnv(entry.key, entry.value)
      else: delEnv(entry.key)

  proc stopStandIn(process: Process) =
    ## Ends the stand-in THIS CASE started; it normally exits by itself.
    try:
      if process.running:
        process.terminate()
      discard process.waitForExit(10_000)
      if process.running:
        process.kill()
        discard process.waitForExit(10_000)
      process.close()
    except CatchableError:
      discard

  suite "a build session and an exiting per-user runquotad":
    test "a session closed before HelloOk by an exiting daemon reaches the next one":
      let isolated = isolateUserRunQuota()
      var startedPid = 0
      defer: release(isolated, startedPid)
      let saved = saveEnv(["RUNQUOTAD_BIN", "REPROBUILD_AUTO_RUNQUOTA",
        "REPROBUILD_NO_RUNQUOTA", "REPROBUILD_RUNQUOTA_IDLE_EXIT_SECONDS",
        "RUNQUOTA_CLASS"])
      defer: restoreEnv(saved)
      let runquotad = requireRunQuotaDaemonBin(repoRoot())
      putEnv("RUNQUOTAD_BIN", runquotad)
      putEnv("REPROBUILD_AUTO_RUNQUOTA", "1")
      delEnv("REPROBUILD_NO_RUNQUOTA")
      delEnv("RUNQUOTA_CLASS")
      # Long, so the daemon the recovery starts cannot idle out under the
      # case; the teardown retires it.
      putEnv("REPROBUILD_RUNQUOTA_IDLE_EXIT_SECONDS", "600")
      ensureUserEndpointDir(isolated.dir)
      let closedLog = isolated.dir.parentDir / "stand-in-closed"
      var standInEnv = newStringTable(modeCaseSensitive)
      for key, value in envPairs():
        standInEnv[key] = value
      standInEnv["RUNQUOTA_ENDPOINT_SCOPE"] = "private"
      let standIn = startProcess(getAppFilename(),
        args = [ExitingDaemonFlag, isolated.socket, $StandInLifeMillis,
          closedLog], env = standInEnv, options = {poParentStreams})
      defer: stopStandIn(standIn)
      var waited = 0
      while not (lifetimeLockHeld(isolated.socket) and
          socketPresent(isolated.socket)) and waited < 30_000:
        require standIn.running
        sleep(20)
        waited += 20
      require lifetimeLockHeld(isolated.socket)
      require lifetimeLockHolderPid(isolated.socket) == standIn.processID
      # What `repro` publishes once it has adopted the per-user daemon, and
      # what every command it runs inherits.
      putEnv("RUNQUOTA_SOCKET", isolated.socket)
      putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
      require not holdsAdoptedDaemon()

      var session: ReproRunQuotaSession = nil
      var error = ""
      try:
        session = openRunQuotaSession("exiting-daemon recovery", "0.1.0")
      except CatchableError as raised:
        error = raised.msg
      defer:
        if session != nil:
          session.close()
      checkpoint("openRunQuotaSession error: " & error)
      # The stand-in really closed this session's connection unserved:
      # without this the case could pass on a session that never met it.
      let closedByStandIn =
        if fileExists(closedLog): parseInt(readFile(closedLog).strip())
        else: 0
      checkpoint("connections the stand-in closed: " & $closedByStandIn)
      check closedByStandIn >= 1
      check error.len == 0
      check "daemon closed the RQSP connection" notin error
      check session != nil and session.active
      # A real runquotad, started after the stand-in let go of the endpoint.
      startedPid = lifetimeLockHolderPid(isolated.socket)
      check startedPid > 0
      check startedPid != standIn.processID
      check not standIn.running
      # The recovery's hold went with it: the session's own connection keeps
      # the daemon from here on, and nothing on this thread would release a
      # hold left behind.
      check not holdsAdoptedDaemon()

    test "a class session closed before HelloOk by an exiting daemon reaches the next one":
      # The same window, for a build that names a class (`RUNQUOTA_CLASS`).
      # An idling-out daemon has unlinked its class socket, so the client
      # goes on to the shared socket, which closes the connection before
      # `HelloOk`: nobody answered (`crcNoAnswer`). The session goes through
      # the same adopt-or-start, which starts a `runquotad` serving the
      # class, and its second connect is on the class socket. Before, any
      # class refusal skipped the recovery and the build stopped with exit 1
      # on a daemon that was only idling out.
      let isolated = isolateUserRunQuota()
      var startedPid = 0
      defer: release(isolated, startedPid)
      let saved = saveEnv(["RUNQUOTAD_BIN", "REPROBUILD_AUTO_RUNQUOTA",
        "REPROBUILD_NO_RUNQUOTA", "REPROBUILD_RUNQUOTA_IDLE_EXIT_SECONDS",
        "RUNQUOTA_CLASS"])
      defer: restoreEnv(saved)
      let runquotad = requireRunQuotaDaemonBin(repoRoot())
      # The daemon the recovery starts serves class `ci`: the per-user start
      # passes no host file of its own (it reads the host's), so the binary
      # it is given is a script that names one and execs the real daemon.
      let scratch = isolated.dir.parentDir
      let hostFile = scratch / "class-host.toml"
      writeFile(hostFile, "schema = \"runquota.host-config.v1\"\n" &
        "[reservation.ci]\ncpu-milli = 1000\nlend = false\n")
      let withClass = scratch / "runquotad-with-class"
      writeFile(withClass, "#!/bin/sh\nexec " & quoteShell(runquotad) &
        " --host-config " & quoteShell(hostFile) & " \"$@\"\n")
      setFilePermissions(withClass, {fpUserRead, fpUserWrite, fpUserExec})
      putEnv("RUNQUOTAD_BIN", withClass)
      putEnv("REPROBUILD_AUTO_RUNQUOTA", "1")
      delEnv("REPROBUILD_NO_RUNQUOTA")
      putEnv("REPROBUILD_RUNQUOTA_IDLE_EXIT_SECONDS", "600")
      ensureUserEndpointDir(isolated.dir)
      let closedLog = scratch / "stand-in-closed-class"
      var standInEnv = newStringTable(modeCaseSensitive)
      for key, value in envPairs():
        standInEnv[key] = value
      standInEnv["RUNQUOTA_ENDPOINT_SCOPE"] = "private"
      standInEnv.del("RUNQUOTA_CLASS")
      let standIn = startProcess(getAppFilename(),
        args = [ExitingDaemonFlag, isolated.socket, $StandInLifeMillis,
          closedLog], env = standInEnv, options = {poParentStreams})
      defer: stopStandIn(standIn)
      var waited = 0
      while not (lifetimeLockHeld(isolated.socket) and
          socketPresent(isolated.socket)) and waited < 30_000:
        require standIn.running
        sleep(20)
        waited += 20
      require lifetimeLockHeld(isolated.socket)
      let classSocket = isolated.dir / "class-ci.sock"
      require not socketPresent(classSocket)
      putEnv("RUNQUOTA_SOCKET", isolated.socket)
      putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
      putEnv("RUNQUOTA_CLASS", "ci")
      require not holdsAdoptedDaemon()

      var session: ReproRunQuotaSession = nil
      var error = ""
      try:
        session = openRunQuotaSession("exiting-daemon class recovery", "0.1.0")
      except CatchableError as raised:
        error = raised.msg
      defer:
        if session != nil:
          session.close()
      checkpoint("openRunQuotaSession error: " & error)
      let closedByStandIn =
        if fileExists(closedLog): parseInt(readFile(closedLog).strip())
        else: 0
      checkpoint("connections the stand-in closed: " & $closedByStandIn)
      check closedByStandIn >= 1
      check error.len == 0
      check session != nil and session.active
      # The daemon the recovery started serves the class, on its socket.
      startedPid = lifetimeLockHolderPid(isolated.socket)
      check startedPid > 0
      check startedPid != standIn.processID
      check socketPresent(classSocket)
      check not holdsAdoptedDaemon()

    test "a build that cannot get a lease names the runquotad it found":
      let cli = getEnv("REPROBUILD_REPRO", reproBinaryPath())
      requireHostBinary(cli)
      let scratch = createTempDir("repro-rq-honest-", "")
      defer: removeDir(scratch)
      let project = scratch / "project"
      createDir(project)
      # A token unique to this run, so no action cache can answer the first
      # leased edge (interface extraction) and skip the lease.
      writeFile(project / "repro.nim", "import repro_project_dsl\n\n" &
        "const honestRun {.used.} = \"" & $getCurrentProcessId() & "-" &
        $epochTime() & "\"\n\n" &
        "package honestRunquotaError:\n  build:\n" &
        "    let outDir = fs.ensureDir(path = \"out\", actionId = \"out-dir\")\n" &
        "    defaultTarget(outDir)\n")
      let endpointDir = scratchUserEndpointDir()
      ensureUserEndpointDir(endpointDir)
      let socket = userSocketIn(endpointDir)
      let runquotad = requireRunQuotaDaemonBin(repoRoot())
      var env = newStringTable(modeCaseSensitive)
      for name, value in envPairs():
        if not name.startsWith("__REPRO_"):
          env[name] = value
      env["REPROBUILD_ACTION_CACHE_ROOT"] = scratch / "action-cache"
      env["XDG_CACHE_HOME"] = scratch / "user-cache"
      createDir(scratch / "tmp")
      env["TMPDIR"] = scratch / "tmp"
      env["REPRO_ACTION_CACHE_SHM"] = "0"
      env["REPRO_DAEMON"] = "off"
      # A runquotad is THERE, and repro may not start it: the session then
      # finds no daemon at the per-user socket and nothing can recover it.
      env["RUNQUOTAD_BIN"] = runquotad
      env["REPROBUILD_AUTO_RUNQUOTA"] = "0"
      env["REPROBUILD_NO_RUNQUOTA"] = ""
      env["RUNQUOTA_USER_ENDPOINT_DIR"] = endpointDir
      env["RUNQUOTA_SOCKET"] = socket
      env["RUNQUOTA_ENDPOINT_SCOPE"] = "private"
      env.del("RUNQUOTA_CLASS")
      if not env.hasKey("REPRO_NIM_COMPILER") or
          env["REPRO_NIM_COMPILER"].len == 0:
        env["REPRO_NIM_COMPILER"] = findExe("nim", followSymlinks = false)
      if not env.hasKey("REPRO_BOOTSTRAP_CC") or
          env["REPRO_BOOTSTRAP_CC"].len == 0:
        env["REPRO_BOOTSTRAP_CC"] = findExe("cc", followSymlinks = false)
      let outFile = scratch / "build.out"
      let process = startProcess("/bin/sh", workingDir = project,
        args = ["-c", "out=\"$1\"; shift; exec \"$@\" > \"$out\" 2>&1 " &
          "< /dev/null", "sh", outFile, cli, "build", "--daemon=off",
          "--tool-provisioning=tarball"],
        env = env, options = {})
      let code = process.waitForExit(900_000)
      if process.running:
        process.terminate()
        discard process.waitForExit()
      process.close()
      let output = if fileExists(outFile): readFile(outFile) else: ""
      checkpoint("exit=" & $code & "\n" & output)
      check code != 0
      # The engine's own refusal, not some earlier failure.
      check "runquota daemon unreachable and bypass is disabled." in output
      # It names the binary it was given, and does not ask for it again.
      check runquotad in output
      check "build the sibling runquota daemon" notin output
      check "install runquotad system-wide" notin output
      check "set $RUNQUOTAD_BIN" notin output
      # It says what would let repro start it.
      check "REPROBUILD_AUTO_RUNQUOTA" in output
      # Nothing was started: the auto-start was off.
      check not lifetimeLockHeld(socket)
else:
  suite "a build session and an exiting per-user runquotad":
    test "a session closed before HelloOk by an exiting daemon reaches the next one":
      skip("Linux only: the daemon's identity is read from /proc/locks")
