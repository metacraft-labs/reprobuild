## `systemd.userUnit`: an apply that changes the unit file of a running
## user unit restarts it, so the process runs the new definition.
##
## `systemctl --user start` does nothing to a unit that is already active.
## An apply that rewrote the unit file, reloaded the manager and then only
## issued `start` reported success while the old process kept running the
## old `ExecStart`. These cases drive the production driver entry points
## (`applyUserUnit`, `destroyUserUnit`) against a real systemd user
## manager and observe the running process through a marker file its
## `ExecStart` writes.
##
## No mocks. The manager is a real `systemd --user`, started by this file
## as a private instance on a temporary home (`HOME`, `XDG_CONFIG_HOME`,
## `XDG_RUNTIME_DIR`), so the units it loads are exactly the files the
## driver writes under that home and the invoking user's own manager and
## home are never touched. The driver's `systemctl --user` reaches it
## through `$XDG_RUNTIME_DIR/systemd/private`.
##
## Gating. Linux only. A host where no private user manager comes up (no
## systemd installed, or a container not booted with systemd, where
## `systemd --user` refuses to run) records each case as a skip with the
## reason. In such a container the cases can still be run by giving the
## process a private mount namespace in which `/run/systemd/system`
## exists, e.g. `unshare -m` plus a tmpfs on `/run/systemd`.

import std/[os, strutils, tempfiles, unittest]
when defined(linux):
  import std/[osproc, streams, strtabs, times]
  import repro_core/ambient_execution
import repro_test_support/reasoned_skip

import repro_home_resources

when defined(linux):
  type PrivateUserManager = object
    root, home, runtimeDir: string
    process: Process
    savedRuntimeDir, savedBus: string
    hadRuntimeDir, hadBus: bool

  proc systemdBinary(): string =
    ## The `systemd` manager binary: next to `systemctl` in a Nix-style
    ## layout (`<prefix>/bin/systemctl`, `<prefix>/lib/systemd/systemd`),
    ## else the FHS locations.
    var candidates: seq[string] = @[]
    let ctl = uncontrolledFindExe("systemctl")
    if ctl.len > 0:
      var resolved = ctl
      try: resolved = expandFilename(ctl)
      except OSError: discard
      candidates.add(resolved.parentDir.parentDir / "lib" / "systemd" / "systemd")
    candidates.add("/usr/lib/systemd/systemd")
    candidates.add("/lib/systemd/systemd")
    for c in candidates:
      if fileExists(c):
        return c
    ""

  proc systemctlUser(args: string): tuple[output: string, exitCode: int] =
    uncontrolledExecCmdEx("systemctl --user " & args)

  proc startPrivateUserManager(m: var PrivateUserManager): string =
    ## Start a private user manager. Returns "" on success, else why not.
    let bin = systemdBinary()
    if bin.len == 0:
      return "no systemd binary on this host"
    m.root = createTempDir("repro-sdu-", "")
    m.home = m.root / "home"
    m.runtimeDir = m.root / "run"
    # `$XDG_RUNTIME_DIR/systemd/private` is a unix socket: keep its path
    # inside sun_path (108 bytes, NUL included).
    if (m.runtimeDir / "systemd" / "private").len > 100:
      m.runtimeDir = createTempDir("repro-sdu-run-", "", "/tmp")
    createDir(m.home / ".config" / "systemd" / "user")
    createDir(m.runtimeDir)
    setFilePermissions(m.runtimeDir, {fpUserRead, fpUserWrite, fpUserExec})
    var env = newStringTable(modeCaseSensitive)
    env["PATH"] = getEnv("PATH")
    env["HOME"] = m.home
    env["XDG_CONFIG_HOME"] = m.home / ".config"
    env["XDG_RUNTIME_DIR"] = m.runtimeDir
    env["USER"] = getEnv("USER", "repro-test")
    m.hadRuntimeDir = existsEnv("XDG_RUNTIME_DIR")
    m.savedRuntimeDir = getEnv("XDG_RUNTIME_DIR")
    m.hadBus = existsEnv("DBUS_SESSION_BUS_ADDRESS")
    m.savedBus = getEnv("DBUS_SESSION_BUS_ADDRESS")
    m.process = uncontrolledStartProcess(bin, workingDir = m.root,
      args = ["--user", "--log-target=console", "--log-level=warning"],
      env = env, options = {poStdErrToStdOut})
    putEnv("XDG_RUNTIME_DIR", m.runtimeDir)
    delEnv("DBUS_SESSION_BUS_ADDRESS")
    # Ready once the manager answers on its private socket.
    let deadline = epochTime() + 15.0
    while epochTime() < deadline:
      if not m.process.running:
        let code = m.process.peekExitCode
        let output = m.process.outputStream.readAll().strip()
        m.process.close()
        m.process = nil
        return "`" & bin & " --user` exited " & $code & ": " & output
      let (state, _) = systemctlUser("is-system-running")
      if state.strip() in ["running", "degraded"]:
        return ""
      sleep(100)
    "the private user manager did not become ready within 15s"

  proc stopPrivateUserManager(m: var PrivateUserManager) =
    if m.process != nil:
      discard systemctlUser("exit")
      let deadline = epochTime() + 10.0
      while m.process.running and epochTime() < deadline:
        sleep(100)
      if m.process.running:
        m.process.kill()
      discard m.process.waitForExit()
      m.process.close()
      m.process = nil
    if m.hadRuntimeDir: putEnv("XDG_RUNTIME_DIR", m.savedRuntimeDir)
    else: delEnv("XDG_RUNTIME_DIR")
    if m.hadBus: putEnv("DBUS_SESSION_BUS_ADDRESS", m.savedBus)
    if m.runtimeDir.len > 0 and not m.runtimeDir.startsWith(m.root):
      try: removeDir(m.runtimeDir) except OSError: discard
    if m.root.len > 0:
      try: removeDir(m.root) except OSError: discard

  proc markerUnit(markerPath, version: string): string =
    ## A unit whose process writes `version` to `markerPath` when it
    ## starts, then stays running.
    let sh = uncontrolledFindExe("sh")
    let sleepExe = uncontrolledFindExe("sleep")
    "[Unit]\nDescription=repro restart probe\n\n" &
      "[Service]\nExecStart=" & sh & " -c 'echo " & version & " > " &
      markerPath & "; exec " & sleepExe & " 3600'\n\n" &
      "[Install]\nWantedBy=default.target\n"

  proc readMarker(path: string): string =
    try: readFile(path).strip()
    except IOError: ""

  proc waitForMarker(path, expected: string; seconds = 10.0): string =
    ## The marker's content once it reads `expected`, or what it reads
    ## when `seconds` run out.
    let deadline = epochTime() + seconds
    result = readMarker(path)
    while result != expected and epochTime() < deadline:
      sleep(100)
      result = readMarker(path)

  proc mainPid(name: string): string =
    systemctlUser("show -p MainPID --value " & quoteShell(name)).output.strip()

  proc activeState(name: string): string =
    systemctlUser("is-active " & quoteShell(name)).output.strip()

const NotLinuxReason =
  "host is not Linux -- systemd.userUnit needs a systemd user manager"

suite "systemd.userUnit: a changed unit file of a running unit is restarted":

  test "apply of a changed unit file restarts the running unit":
    when defined(linux):
      var m: PrivateUserManager
      let why = startPrivateUserManager(m)
      if why.len > 0:
        stopPrivateUserManager(m)
        skip("no systemd user manager could be started: " & why)
      else:
        defer: stopPrivateUserManager(m)
        const name = "repro-restart-probe.service"
        let marker = m.root / "marker"
        defer: destroyUserUnit(m.home, name)
        discard applyUserUnit(m.home, name, markerUnit(marker, "v1"),
          enabled = false, state = susRunning)
        check waitForMarker(marker, "v1") == "v1"
        let pidV1 = mainPid(name)
        check pidV1.len > 0 and pidV1 != "0"

        discard applyUserUnit(m.home, name, markerUnit(marker, "v2"),
          enabled = false, state = susRunning)
        let seen = waitForMarker(marker, "v2")
        checkpoint("after the v2 apply the marker reads '" & seen &
          "', MainPID " & pidV1 & " -> " & mainPid(name) &
          " (unchanged means the old process kept running)")
        check seen == "v2"
        check mainPid(name) != pidV1
        check activeState(name) == "active"
    else:
      skip(NotLinuxReason)

  test "apply of an unchanged unit file leaves the running process alone":
    when defined(linux):
      var m: PrivateUserManager
      let why = startPrivateUserManager(m)
      if why.len > 0:
        stopPrivateUserManager(m)
        skip("no systemd user manager could be started: " & why)
      else:
        defer: stopPrivateUserManager(m)
        const name = "repro-restart-control.service"
        let marker = m.root / "marker"
        defer: destroyUserUnit(m.home, name)
        let content = markerUnit(marker, "v1")
        discard applyUserUnit(m.home, name, content, enabled = false,
          state = susRunning)
        check waitForMarker(marker, "v1") == "v1"
        let pidBefore = mainPid(name)
        check pidBefore.len > 0 and pidBefore != "0"
        discard applyUserUnit(m.home, name, content, enabled = false,
          state = susRunning)
        check mainPid(name) == pidBefore
        check activeState(name) == "active"
    else:
      skip(NotLinuxReason)

  test "apply of a changed unit file declared Stopped does not start it":
    when defined(linux):
      var m: PrivateUserManager
      let why = startPrivateUserManager(m)
      if why.len > 0:
        stopPrivateUserManager(m)
        skip("no systemd user manager could be started: " & why)
      else:
        defer: stopPrivateUserManager(m)
        const name = "repro-restart-stopped.service"
        let marker = m.root / "marker"
        defer: destroyUserUnit(m.home, name)
        discard applyUserUnit(m.home, name, markerUnit(marker, "v1"),
          enabled = false, state = susStopped)
        discard applyUserUnit(m.home, name, markerUnit(marker, "v2"),
          enabled = false, state = susStopped)
        check activeState(name) != "active"
        check not fileExists(marker)
    else:
      skip(NotLinuxReason)
