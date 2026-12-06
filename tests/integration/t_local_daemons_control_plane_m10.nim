# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[os, osproc, sequtils, strutils, tempfiles, times, unittest]
import repro_test_support/reasoned_skip
from repro_test_support import requireBinary, monitorShimPath

import repro_core/cli_images
import repro_daemon_core/runtime

when defined(posix):
  import std/posix

proc q(value: string): string =
  quoteShell(value)

proc shellCommand(args: openArray[string];
                  env: openArray[(string, string)] = []): string =
  var parts: seq[string] = @[]
  for (name, value) in env:
    parts.add(name & "=" & q(value))
  for arg in args:
    parts.add(q(arg))
  parts.join(" ")

proc runShell(command: string; cwd = getCurrentDir()):
    tuple[code: int; output: string] =
  let res = execCmdEx(command, workingDir = cwd)
  (code: res.exitCode, output: res.output)

proc requireSuccess(command: string; cwd = getCurrentDir()): string =
  let res = runShell(command, cwd)
  if res.code != 0:
    checkpoint(res.output)
  check res.code == 0
  res.output

proc repoRoot(): string =
  getCurrentDir()

proc publicReproBin(): string =
  repoRoot() / "build" / "bin" / addFileExt("repro", ExeExt)

proc engineReproBin(): string =
  ## The ENGINE image, `build/bin/reprobuild` — the image a daemon is spawned
  ## from (`repro_core/cli_images`). Since c28e63efe put the thin daemon client
  ## on `build/bin/repro`, that name can no longer be the daemon's source
  ## image: the thin client does not serve, it `execv`s the engine it finds
  ## BESIDE ITSELF, and a copy in a scratch directory has none.
  repoRoot() / "build" / "bin" / reprobuildEngineExeName()

proc daemonEndpoint(tempRoot: string): string =
  "/tmp" / (tempRoot.extractFilename & ".sock")

proc daemonStateDir(tempRoot: string): string =
  tempRoot / "state"

proc daemonLogPath(tempRoot: string): string =
  daemonStateDir(tempRoot) / "logs" / "repro-daemon.log"

proc daemonArgs(tempRoot: string): seq[string] =
  @[
    "--endpoint", daemonEndpoint(tempRoot),
    "--state-dir", daemonStateDir(tempRoot),
    "--log", daemonLogPath(tempRoot)
  ]

proc daemonEnv(tempRoot: string): seq[(string, string)] =
  @[
    ("REPRO_DAEMON_ENDPOINT", daemonEndpoint(tempRoot)),
    ("REPRO_DAEMON_STATE_DIR", daemonStateDir(tempRoot)),
    ("REPROBUILD_STORE_ROOT", tempRoot / "store")
  ]

proc stopDaemon(tempRoot: string) =
  discard runShell(shellCommand(@[publicReproBin(), "daemon", "stop"] &
    daemonArgs(tempRoot)), repoRoot())
  try: removeFile(daemonEndpoint(tempRoot)) except OSError: discard

proc fieldValue(output, field: string): string =
  for line in output.splitLines:
    let prefix = field & ": "
    if line.startsWith(prefix):
      return line[prefix.len .. ^1]
  ""

proc startDevDaemon(tempRoot, sourceExe: string; cwd = repoRoot()): string =
  requireSuccess(shellCommand(@[
    publicReproBin(), "daemon", "start", "--dev", "--daemon-exe", sourceExe
  ] & daemonArgs(tempRoot)), cwd)

proc waitForRestart(tempRoot, firstRunId: string; timeoutSeconds = 20.0):
    string =
  let deadline = epochTime() + timeoutSeconds
  var last = ""
  while epochTime() < deadline:
    let res = runShell(shellCommand(@[publicReproBin(), "daemon", "status"] &
      daemonArgs(tempRoot)), repoRoot())
    last = res.output
    if res.code == 0 and res.output.contains("repro daemon: running") and
        fieldValue(res.output, "restart-run-id") != firstRunId:
      return res.output
    sleep(50)
  checkpoint(last)
  if fileExists(daemonLogPath(tempRoot)):
    checkpoint(readFile(daemonLogPath(tempRoot)))
  raise newException(IOError, "timed out waiting for dev self-restart")

proc appendMarker(path, marker: string) =
  when defined(macosx):
    discard marker
    let res = runShell(shellCommand(@["/usr/bin/codesign", "--force",
      "--sign", "-", path]))
    if res.code != 0:
      checkpoint(res.output)
    check res.code == 0
  else:
    var file = open(path, fmAppend)
    defer: file.close()
    file.write("\nM10-RESTART-MARKER:" & marker & "\n")

proc fixtureReproBin(tempRoot: string): string =
  ## The thin client of the installed fixture (``copyDaemonFixture``).
  tempRoot / "install" / "bin" / addFileExt("repro", ExeExt)

proc copyDaemonFixture(tempRoot: string): string =
  ## An INSTALLED engine for the daemon to stage from, laid out as a package
  ## installs one: ``<tempRoot>/install/bin/`` holds the engine, its graph
  ## helper image and the thin client, ``<tempRoot>/install/lib/`` the
  ## monitor shim, and ``<tempRoot>/install/share/repro/source`` the recipe
  ## SDK -- the Nix package's ``$out/bin`` beside ``$out/lib`` and
  ## ``$out/share``. Returns the engine.
  ##
  ## WHY THIS LAYOUT. ``daemon start --dev`` copies only the engine image
  ## into ``<state>/dev-bin/<generation>/``, and the daemon serves from that
  ## copy. Everything the engine ships
  ## beside its image has to be found beside the image the copy was staged
  ## FROM: the graph helper in the same directory, the shim in ``../lib``.
  ## A daemon that looked beside the copy failed its first routed build
  ## within seconds, before compiling anything -- first on
  ## ``<generation>/reprobuild-helper``, and from an installed package on
  ## "cannot find librepro_monitor_shim.so". So the fixture carries both
  ## companions where a package carries them, and nowhere else the daemon
  ## could find them: not beside the staged copy, and not in a ``build/lib``
  ## under the daemon's working directory (the case starts the daemon and
  ## routes its builds from the scratch root, and clears the environment
  ## arms; see ``withoutShimEnvironment``).
  ##
  ## THE ENGINE KEEPS ITS INSTALLED NAME. ``daemon start --dev
  ## --daemon-exe=<exe>`` runs ``<exe> daemon serve ...``
  ## (``daemonProcessArgs``), so the daemon itself does not care what the
  ## file is called -- but the graph helper does: it names the engine that
  ## scheduled it by finding it beside itself under one of the engine's
  ## installed names (``graphHelperEngineImage``), so an engine copied in as
  ## ``repro-daemon`` left every helper command refusing with "no reprobuild
  ## engine beside ...". Executable-Consolidation M2 (b62edf0) made the
  ## daemon image the full CLI, and since c28e63efe that image is
  ## ``build/bin/reprobuild`` (``engineReproBin``), not the thin client
  ## ``build/bin/repro``. The dev-restart marker is appended to the returned
  ## path, the file the daemon re-stages from.
  let binDir = tempRoot / "install" / "bin"
  let libDir = tempRoot / "install" / "lib"
  createDir(binDir)
  createDir(libDir)
  const ExecPerms = {fpUserRead, fpUserWrite, fpUserExec, fpGroupRead,
    fpGroupExec, fpOthersRead, fpOthersExec}
  result = binDir / reprobuildEngineExeName()
  copyFile(engineReproBin(), result)
  setFilePermissions(result, ExecPerms)
  # The engine's graph helper image goes beside it: the daemon's builds run
  # their provider-compile, interface-extraction and nix-realise edges with
  # the `reprobuild-helper` next to the engine image, and refuse without it.
  let helper = binDir / reprobuildHelperExeName()
  copyFile(parentDir(engineReproBin()) / reprobuildHelperExeName(), helper)
  setFilePermissions(helper, ExecPerms)
  # The package's thin client, which routes a build to the daemon and names
  # the engine beside it as the engine of that build
  # (``REPRO_PUBLIC_CLI_PATH``), as the package's `repro` does.
  copyFile(publicReproBin(), fixtureReproBin(tempRoot))
  setFilePermissions(fixtureReproBin(tempRoot), ExecPerms)
  # The monitor shim in the package's `lib`, the graph-built one.
  let shim = requireBinary(monitorShimPath(repoRoot()),
    "reprobuild.test_fixtures.monitor_shim")
  copyFile(shim, libDir / extractFilename(shim))
  # The recipe SDK, where a package ships it (``share/repro/source/libs`` and
  # its ``config.nims``; ``scripts/release/stage_release_sources.sh``), so the
  # daemon's interface extraction finds reprobuild's libs through the
  # installed layout rather than through the checkout it runs from. Linked,
  # not copied, and only those two entries: the checkout's ``build/`` -- and
  # the shim in its ``build/lib`` -- stays out of the fixture.
  when defined(posix):
    let sdkRoot = tempRoot / "install" / "share" / "repro" / "source"
    createDir(sdkRoot)
    for entry in ["libs", "config.nims"]:
      createSymlink(repoRoot() / entry, sdkRoot / entry)

template withoutShimEnvironment(body: untyped) =
  ## Run ``body`` with none of the environment arms of the monitor-shim
  ## resolvers set: ``REPRO_MONITOR_SHIM_LIB`` (the operator pin),
  ## ``REPROBUILD_SOURCE_ROOT`` (the dev-env resolver's checkout arm,
  ## ``<root>/build/lib``) and ``REPROBUILD_RUNTIME_LIBRARY_PATH`` (the
  ## installed-package arm). The daemon inherits this process's environment,
  ## so any of them could name a shim whatever the daemon's own lookup does,
  ## and the case would pass without testing it. A package user's
  ## ``repro build`` sets none of them. Restored afterwards.
  var savedShimEnv: seq[(string, bool, string)] = @[]
  for name in ["REPRO_MONITOR_SHIM_LIB", "REPROBUILD_SOURCE_ROOT",
               "REPROBUILD_RUNTIME_LIBRARY_PATH"]:
    savedShimEnv.add((name, existsEnv(name), getEnv(name)))
    delEnv(name)
  try:
    body
  finally:
    for (name, wasSet, value) in savedShimEnv:
      if wasSet: putEnv(name, value) else: delEnv(name)

when defined(posix):
  proc processAlive(pidValue: int64): bool =
    if pidValue <= 0:
      return false
    kill(Pid(pidValue), 0) == 0 or errno == EPERM

  proc waitForProcessExit(pidValue: int64; timeoutSeconds = 10.0) =
    let deadline = epochTime() + timeoutSeconds
    while epochTime() < deadline:
      if not processAlive(pidValue):
        return
      sleep(50)
    check false

proc nimString(value: string): string =
  value.escape()

proc writeCopyProject(projectRoot, packageName: string) =
  createDir(projectRoot / "src")
  writeFile(projectRoot / "src" / "input.txt", "m10 input\n")
  writeFile(projectRoot / "reprobuild.nim",
    "import repro_project_dsl\n\npackage " & packageName & ":\n" &
    "  build:\n" &
    "    discard fs.copyFile(actionId = " & nimString(packageName & "-copy") &
      ", source = " & nimString("src/input.txt") & ", output = " &
      nimString("dist/output.txt") & ")\n")

proc buildCommand(projectRoot, tempRoot, workName: string;
                  extra: openArray[string] = [];
                  client = publicReproBin()): string =
  shellCommand(@[
    client, "build", projectRoot,
    "--daemon=require",
    "--tool-provisioning=path",
    "--work-root=" & tempRoot / workName,
    "--action-cache-root=" & tempRoot / "action-cache",
    "--progress=quiet",
    "--log=quiet",
    "--measure=none",
    "--no-runquota"
  ] & @extra, daemonEnv(tempRoot))

proc daemonCaptureLine(tempRoot: string): string =
  ## THE STATE ARTIFACT THIS TEST WATCHES ACROSS A SELF-RESTART (M18).
  ##
  ## It used to watch ``.repro/stats/summary.json``; that path is retired
  ## (``Retired-Names.md``) because raw rows are RunQuota's now. The
  ## property is unchanged -- daemon-hosted work recorded BEFORE a dev
  ## self-restart must still be there AFTER it -- so the witness moves to
  ## the artifact the surviving capture path does produce: the daemon's
  ## own per-session capture line, written into the state dir the restart
  ## is required not to corrupt.
  if not fileExists(daemonLogPath(tempRoot)):
    return ""
  for line in readFile(daemonLogPath(tempRoot)).splitLines:
    if line.contains("stats discarded session=") or
        line.contains("stats flushed session="):
      return line
  ""

proc waitForDaemonCapture(tempRoot: string; timeoutSeconds = 20.0): string =
  let deadline = epochTime() + timeoutSeconds
  while epochTime() < deadline:
    result = daemonCaptureLine(tempRoot)
    if result.len > 0:
      return
    sleep(50)
  if fileExists(daemonLogPath(tempRoot)):
    checkpoint(readFile(daemonLogPath(tempRoot)))
  raise newException(IOError, "timed out waiting for daemon-hosted capture")

suite "Local daemons/control-plane M10 development self-restart":
  test "launchd ownership environment is absent unless runner supplied it":
    const OwnerTokenEnv = "REPRO_TEST_RUNNER_OWNER_TOKEN"
    let hadOwnerToken = existsEnv(OwnerTokenEnv)
    let priorOwnerToken = getEnv(OwnerTokenEnv)
    defer:
      if hadOwnerToken:
        putEnv(OwnerTokenEnv, priorOwnerToken)
      else:
        delEnv(OwnerTokenEnv)
    delEnv(OwnerTokenEnv)

    let config = UserDaemonConfig(
      endpoint: "/tmp/repro-owner-plist.sock",
      stateDir: "/tmp/repro-owner-plist-state",
      logPath: "/tmp/repro-owner-plist-state/daemon.log")
    let plist = renderLaunchdUserAgentPlist("/tmp/repro", config)
    # The dict itself is expected: reprobuild's own runtime configuration
    # (PATH, REPROBUILD_*, *_SRC, *_PREFIX) is propagated so a launchd-started
    # daemon keeps the settings an installed `repro` wrapper injects. What must
    # stay absent without a runner-supplied token is the ownership marker.
    check not plist.contains("<key>" & OwnerTokenEnv & "</key>")

  test "launchd ownership environment is exact and XML escaped":
    const OwnerTokenEnv = "REPRO_TEST_RUNNER_OWNER_TOKEN"
    let hadOwnerToken = existsEnv(OwnerTokenEnv)
    let priorOwnerToken = getEnv(OwnerTokenEnv)
    defer:
      if hadOwnerToken:
        putEnv(OwnerTokenEnv, priorOwnerToken)
      else:
        delEnv(OwnerTokenEnv)
    putEnv(OwnerTokenEnv, "<owner&\"'token>")

    let config = UserDaemonConfig(
      endpoint: "/tmp/repro-owner-plist.sock",
      stateDir: "/tmp/repro-owner-plist-state",
      logPath: "/tmp/repro-owner-plist-state/daemon.log")
    let plist = renderLaunchdUserAgentPlist("/tmp/repro", config)
    check plist.count("<key>EnvironmentVariables</key>") == 1
    check plist.count("<key>" & OwnerTokenEnv & "</key>") == 1
    check plist.contains(
      "<string>&lt;owner&amp;&quot;&apos;token&gt;</string>")
    check not plist.contains("<owner&\"'token>")

  test "launchd plist propagates reprobuild runtime configuration only":
    # Regression: a launchd user agent starts from launchd's default
    # environment, so the daemon lost every `--set-default` variable an
    # installed `repro` wrapper injects. Losing REPROBUILD_SOURCE_ROOT meant the
    # daemon could not find `tools/reprobuild-nix-daemon` (shipped only in the
    # source root), and every `tool-provisioning=nix` build failed with
    # "Failed to connect or spawn reprobuild-nix-daemon".
    const SourceRootEnv = "REPROBUILD_SOURCE_ROOT"
    const PrefixEnv = "CLINGO_PREFIX"
    const UnrelatedEnv = "T_M10_UNRELATED_USER_SECRET"
    let priors = [
      (SourceRootEnv, existsEnv(SourceRootEnv), getEnv(SourceRootEnv)),
      (PrefixEnv, existsEnv(PrefixEnv), getEnv(PrefixEnv)),
      (UnrelatedEnv, existsEnv(UnrelatedEnv), getEnv(UnrelatedEnv))]
    defer:
      for (key, had, value) in priors:
        if had: putEnv(key, value) else: delEnv(key)
    putEnv(SourceRootEnv, "/nix/store/fake-source&root")
    putEnv(PrefixEnv, "/nix/store/fake-clingo")
    putEnv(UnrelatedEnv, "super-secret-token")

    let config = UserDaemonConfig(
      endpoint: "/tmp/repro-env-plist.sock",
      stateDir: "/tmp/repro-env-plist-state",
      logPath: "/tmp/repro-env-plist-state/daemon.log")
    let plist = renderLaunchdUserAgentPlist("/tmp/repro", config)

    check plist.count("<key>EnvironmentVariables</key>") == 1
    # Reprobuild's own configuration crosses over, XML-escaped.
    check plist.contains("<key>" & SourceRootEnv & "</key>")
    check plist.contains("<string>/nix/store/fake-source&amp;root</string>")
    check plist.contains("<key>" & PrefixEnv & "</key>")
    check plist.contains("<key>PATH</key>")
    # Unrelated caller environment must NOT be serialised to disk.
    check not plist.contains(UnrelatedEnv)
    check not plist.contains("super-secret-token")

  test "systemd-run carries the same runtime configuration as the plist":
    # Regression: `systemd-run --user` starts the daemon from the user
    # MANAGER's environment, and the Linux launcher carried none of the
    # curated set the launchd plist above carries. A setting the daemon
    # parent reads from its own environment was silently dropped — the
    # observed case was `REPROBUILD_DAEMON_PARENT_PREWARM=0`, which never
    # turned the MAC-2 prewarm off on Linux.
    const PrewarmEnv = "REPROBUILD_DAEMON_PARENT_PREWARM"
    const PrefixEnv = "CLINGO_PREFIX"
    const UnrelatedEnv = "T_M10_UNRELATED_USER_SECRET"
    const OwnerTokenEnv = "REPRO_TEST_RUNNER_OWNER_TOKEN"
    let priors = [
      (PrewarmEnv, existsEnv(PrewarmEnv), getEnv(PrewarmEnv)),
      (PrefixEnv, existsEnv(PrefixEnv), getEnv(PrefixEnv)),
      (UnrelatedEnv, existsEnv(UnrelatedEnv), getEnv(UnrelatedEnv)),
      (OwnerTokenEnv, existsEnv(OwnerTokenEnv), getEnv(OwnerTokenEnv))]
    defer:
      for (key, had, value) in priors:
        if had: putEnv(key, value) else: delEnv(key)
    putEnv(PrewarmEnv, "0")
    putEnv(PrefixEnv, "/nix/store/fake-clingo")
    putEnv(UnrelatedEnv, "super-secret-token")
    putEnv(OwnerTokenEnv, "owner-token")

    let config = UserDaemonConfig(
      endpoint: "/tmp/repro-env-systemd.sock",
      stateDir: "/tmp/repro-env-systemd-state",
      logPath: "/tmp/repro-env-systemd-state/daemon.log")
    let args = systemdUserRunArgs("/tmp/repro", config)
    let exeAt = args.find("/tmp/repro")
    check exeAt > 0
    let options = args[0 ..< max(exeAt, 0)]
    check ("--setenv=" & PrewarmEnv & "=0") in options
    check ("--setenv=" & PrefixEnv & "=/nix/store/fake-clingo") in options
    check ("--setenv=PATH=" & getEnv("PATH")) in options
    # The ownership marker appears exactly once, from the launch config.
    check options.countIt(it.startsWith("--setenv=" & OwnerTokenEnv & "=")) == 1
    for arg in args:
      check UnrelatedEnv notin arg
      check "super-secret-token" notin arg

  test "integration_daemon_dev_restart_posix":
    when defined(posix):
      let tempRoot = createTempDir("repro-daemon-m10-posix", "")
      let sourceExe = copyDaemonFixture(tempRoot)
      defer:
        stopDaemon(tempRoot)
        removeDir(tempRoot)

      let started = startDevDaemon(tempRoot, sourceExe)
      check started.contains("dev-mode: true")
      check fieldValue(started, "source-image-path") == sourceExe
      check fieldValue(started, "running-image-path") != sourceExe
      check fieldValue(started, "source-hash").len > 0
      check fieldValue(started, "source-hash") ==
        fieldValue(started, "running-hash")
      check dirExists(fieldValue(started, "staged-generation-dir"))
      check not fileExists(fieldValue(started, "staged-generation-dir") /
        addFileExt("repro-full", ExeExt))
      # `$UserDaemonProtocolMajor & "." & $UserDaemonProtocolMinor`. Minor went
      # 1 -> 2 with the §4.2 `udkLeaseReapProviders` frames (additive).
      check fieldValue(started, "protocol-generation") == "1.2"
      check fieldValue(started, "reconnect-limitations").contains(
        "watch sessions can be reattached")

      let firstPid = parseBiggestInt(fieldValue(started, "pid"))
      let firstRunId = fieldValue(started, "restart-run-id")
      let firstGeneration = fieldValue(started, "generation")
      appendMarker(sourceExe, "posix")

      let restarted = waitForRestart(tempRoot, firstRunId)
      check fieldValue(restarted, "restart-run-id") != firstRunId
      check fieldValue(restarted, "generation") != firstGeneration
      check parseBiggestInt(fieldValue(restarted, "pid")) != firstPid
      check fieldValue(restarted, "source-hash") ==
        fieldValue(restarted, "running-hash")
      check fieldValue(restarted, "source-hash") !=
        fieldValue(started, "source-hash")
      discard requireSuccess(shellCommand(@[
        publicReproBin(), "daemon", "sessions"
      ] & daemonArgs(tempRoot)), repoRoot())
      waitForProcessExit(firstPid)
    else:
      echo "[platform N/A] POSIX dev self-restart gate"

  test "integration_daemon_dev_restart_does_not_corrupt_state":
    when defined(posix):
      withoutShimEnvironment:
        let tempRoot = createTempDir("repro-daemon-m10-state", "")
        let sourceExe = copyDaemonFixture(tempRoot)
        defer:
          stopDaemon(tempRoot)
          removeDir(tempRoot)

        # The daemon and the routed builds run from the scratch root, never
        # from this checkout: io-mon's last discovery arm is
        # ``<cwd>/build/lib``, and the checkout's ``build/lib`` holds a shim,
        # so a daemon started there -- or a build routed from there, whose
        # cwd the daemon's worker takes on -- would find one whatever its
        # staged-image lookup does.
        let started = startDevDaemon(tempRoot, sourceExe, cwd = tempRoot)
        let firstRunId = fieldValue(started, "restart-run-id")
        let projectRoot = tempRoot / "project"
        writeCopyProject(projectRoot, "daemonM10State")

        # Routed by the installed client, as a package user's build is.
        discard requireSuccess(buildCommand(projectRoot, tempRoot, "work",
          ["--stats-groups=timing,cache,runquota,deps,sessions"],
          client = fixtureReproBin(tempRoot)), tempRoot)
        let captureBefore = waitForDaemonCapture(tempRoot)
        # NON-VACUITY: capture really produced something before the restart,
        # so the survival assertion below is about a real artifact.
        check captureBefore.contains("session=")
        let sessionsBefore = requireSuccess(shellCommand(@[
          publicReproBin(), "daemon", "sessions"
        ] & daemonArgs(tempRoot)), repoRoot())
        check sessionsBefore.contains("succeeded")

        appendMarker(sourceExe, "state")
        discard waitForRestart(tempRoot, firstRunId)

        let sessionsAfter = requireSuccess(shellCommand(@[
          publicReproBin(), "daemon", "sessions"
        ] & daemonArgs(tempRoot)), repoRoot())
        check sessionsAfter.contains("succeeded")
        # THE PRE-RESTART CAPTURE RECORD SURVIVED THE RESTART, byte for
        # byte. The retired ``summary.json`` used to stand here.
        check daemonCaptureLine(tempRoot) == captureBefore
        check dirExists(tempRoot / "action-cache")

        discard requireSuccess(buildCommand(projectRoot, tempRoot, "work-after",
          client = fixtureReproBin(tempRoot)), tempRoot)
    else:
      echo "[platform N/A] POSIX dev self-restart state gate"

  test "integration_daemon_dev_restart_windows_staged_copy":
    when defined(windows):
      echo "[planned] Windows staged-copy dev restart requires native Windows " &
        "IPC/process-image-locking verification"
    else:
      echo "[platform N/A] Windows staged-copy dev restart gate"
      skip("platform N/A: Windows staged-copy dev restart gate")
      # The case name promises a Windows gate; on a POSIX host there is no
      # such gate to run. The marker said so and the case still reported
      # PASS. The `skip` makes the declaration the reported status.
      # NOTE the `when defined(windows)` arm above is assertionless too, under
      # a one-off `[planned]` marker that no lint counts; that is a separate
      # marker class and is left as it stands.
