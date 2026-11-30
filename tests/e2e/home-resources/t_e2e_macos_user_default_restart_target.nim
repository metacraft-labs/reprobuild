## M68 gate 3: `e2e_macos_user_default_restart_target`.
##
## macOS-only. Per the milestone spec:
##   - Apply writes a typed value to a TEST domain under
##     `~/Library/Preferences/` (NOT `com.apple.dock`) with
##     `restartTarget` set to a benign placeholder daemon.
##   - The daemon is killed ONLY when the value actually changed.
##   - A cache-hit re-apply does NOT invoke `killall`.
##
## On the Windows dev host this gate is platform-skipped (the
## `when not defined(macosx)` guard returns early) — the milestone
## verification block records `status: skipped`, `skip_reason:
## platform-e2e: macOS-only`. The test below is written honestly:
## when run on a macOS host it really exercises `defaults` +
## `killall` against an isolated test domain.
##
## ## How the "killall fired?" assertion is made without a real
## ##  daemon
##
## A benign placeholder process is started by the test itself — a copy
## of `/bin/sleep` under a process NAME unique to this run (`rrt<hex>`),
## running for a long interval. `restartTarget = "<that name>"` means
## the driver runs `killall <that name>` after a value-changing write.
## The name must be unique: `killall` matches every process of the user
## with that name, so the earlier `restartTarget = "sleep"` also ended
## every other session's `sleep` on the host (reprobuild-pm issue
## 2026-11-13). The test then checks whether the placeholder process is
## still alive:
##   - value changed  -> the placeholder was killed (killall fired)
##   - cache-hit       -> the placeholder is still alive (no killall)
## This keeps the gate self-contained and never touches a real
## system daemon.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[os, osproc, streams, strtabs, strutils, tempfiles, times,
  unittest]
import repro_test_support/reasoned_skip

import repro_home_generations
import repro_home_resources

const ProjectRoot = currentSourcePath().parentDir().parentDir().parentDir().parentDir()
const FixtureSrc = currentSourcePath().parentDir().parentDir().parentDir() /
  "fixtures" / "home-resources" / "m68-base"

proc reproBinary(): string =
  let exeName = when defined(windows): "repro.exe" else: "repro"
  let candidate = ProjectRoot / "build" / "bin" / exeName
  doAssert fileExists(candidate),
    "repro binary not found at " & candidate
  candidate

proc writeFixtureExe(path: string) =
  when defined(windows):
    writeFile(path,
      "@echo off\r\n" &
      "if /I \"%1\"==\"--version\" (\r\n" &
      "  echo m68-base-fixture 0.0.0\r\n" &
      "  exit /b 0\r\n" &
      ")\r\n" &
      "exit /b 1\r\n")
  else:
    writeFile(path,
      "#!/bin/sh\n" &
      "if [ \"$1\" = \"--version\" ]; then\n" &
      "  echo 'm68-base-fixture 0.0.0'\n" &
      "  exit 0\n" &
      "fi\n" &
      "exit 1\n")

proc runRepro(envOverrides: openArray[tuple[k, v: string]];
              args: openArray[string]):
    tuple[exitCode: int; output: string] =
  var processEnv = newStringTable(modeCaseSensitive)
  for k, v in envPairs():
    processEnv[k] = v
  for kv in envOverrides:
    processEnv[kv.k] = kv.v
  let p = startProcess(reproBinary(), args = @args, env = processEnv,
    options = {poUsePath, poStdErrToStdOut})
  let stream = p.outputStream()
  var combined = ""
  while not stream.atEnd():
    let chunk = stream.readAll()
    if chunk.len == 0: break
    combined.add chunk
  let code = p.waitForExit()
  p.close()
  result = (exitCode: code, output: combined)

when defined(macosx):
  proc waitForExitWithin(p: Process; timeoutMs: int): bool =
    let deadline = epochTime() + (timeoutMs.float / 1000.0)
    while epochTime() < deadline:
      if p.peekExitCode() != -1:
        return true
      sleep(50)
    p.peekExitCode() != -1

  proc terminateIfRunning(p: Process) =
    try:
      if p.peekExitCode() == -1:
        discard execCmd("kill " & $p.processID & " 2>/dev/null")
    except CatchableError:
      discard
    try: p.close()
    except CatchableError: discard

  proc domainPlist(domain: string): string =
    ## Where cfprefsd keeps `domain`. `defaults` goes through cfprefsd to
    ## the ACCOUNT's real preferences, whatever `$HOME` the test hands the
    ## `repro` it spawns, so this is the invoking user's real home.
    getHomeDir() / "Library" / "Preferences" / (domain & ".plist")

  proc removeTestDomain(domain: string): bool =
    ## `defaults delete <domain>` empties the domain but leaves a 42-byte
    ## `{}` plist behind (reprobuild-pm issue
    ## 2026-10-23-macos-user-default-gate-leaves-a-plist-in-the-real-users-
    ## preferences-every-run). Remove the file too. cfprefsd writes it
    ## asynchronously, so keep removing until it has stayed gone for a
    ## settle interval. Idempotent. Returns whether nothing is left.
    discard execCmd("defaults delete " & quoteShell(domain) & " 2>/dev/null")
    let plist = domainPlist(domain)
    let deadline = epochTime() + 5.0
    var goneSince = -1.0
    while epochTime() < deadline:
      if fileExists(plist):
        try: removeFile(plist) except OSError: discard
        goneSince = -1.0
      elif goneSince < 0:
        goneSince = epochTime()
      elif epochTime() - goneSince >= 0.5:
        return true
      sleep(50)
    not fileExists(plist)

  proc runGate3() =
    # The test domain lives under ~/Library/Preferences/ — NOT
    # com.apple.dock — so the gate never disturbs a real system
    # preference. `defaults` resolves a bare reverse-DNS domain to
    # ~/Library/Preferences/<domain>.plist. The `com.reprobuild.test.`
    # prefix is the scratch namespace the test home fence lets a fenced
    # process write (`isTestUserDefaultsDomain`).
    let testDomain = "com.reprobuild.test.m68-gate3-" &
      $getCurrentProcessId() & "-" & $int(epochTime())
    # Safety net for a failed `check`/exception; the asserted cleanup is
    # the explicit call at the end of the proc.
    defer: discard removeTestDomain(testDomain)

    let tempRoot = createTempDir("repro-m68-gate3-", "")
    defer:
      try: removeDir(tempRoot) except OSError: discard
    let stateDir = tempRoot / "state"
    let storeRoot = tempRoot / "store"
    let profileDir = tempRoot / "profile"
    let homeDir = tempRoot / "home"
    let fixtureDir = tempRoot / "fixtures"
    createDir(stateDir); createDir(storeRoot); createDir(homeDir)
    createDir(profileDir); createDir(fixtureDir)
    copyFile(FixtureSrc / "home.nim", profileDir / "home.nim")
    let exe = fixtureDir / "m68-base-fixture.sh"
    writeFixtureExe(exe)
    discard execCmd("chmod +x " & exe)

    proc envFor(resources: string): seq[tuple[k, v: string]] =
      @[(k: "REPRO_HOME_PROFILE_DIR", v: profileDir),
        (k: "REPRO_HOME_STATE_DIR", v: stateDir),
        (k: "REPRO_STORE_ROOT", v: storeRoot),
        (k: "HOME", v: homeDir),
        (k: "REPRO_HOST", v: "gate3-host"),
        (k: "REPRO_TEST_PACKAGE_SOURCE", v: "m68-base-fixture=" & exe),
        (k: "REPRO_HOME_PACKAGE_CATALOG", v: "m68-base-fixture"),
        (k: "REPRO_TEST_RESOURCES", v: resources)]

    # --- Apply 1: writes the value; placeholder should be killed ---
    # Start a benign placeholder `sleep` and use its process name as
    # the restartTarget. A long sleep keeps it alive long enough to
    # observe whether the driver's `killall` reached it.
    # The placeholder's name is unique to this run (well under the 16
    # bytes of a macOS process name), so the driver's `killall` can
    # reach nothing but it.
    let placeholderName = "rrt" &
      toHex(getCurrentProcessId() and 0xFFFFFF, 6) &
      toHex(int(epochTime() * 1000) and 0xFFFF, 4)
    let placeholder = fixtureDir / placeholderName
    copyFile("/bin/sleep", placeholder)
    setFilePermissions(placeholder, {fpUserRead, fpUserWrite, fpUserExec})
    # A copied platform binary loses its signature's path binding and the
    # kernel kills it at exec (SIGKILL, exit 137) on current macOS; an
    # ad-hoc signature makes the copy runnable.
    check execCmd("codesign -s - --force " & quoteShell(placeholder) &
      " 2>/dev/null") == 0
    let ph1 = startProcess(placeholder, args = @["600"], options = {})
    defer: terminateIfRunning(ph1)
    let resources1 = "userdefault:macos.theme:" & testDomain &
      ";AppleInterfaceStyle;'Dark';" & placeholderName
    let r1 = runRepro(envFor(resources1), ["home", "apply"])
    check r1.exitCode == 0
    # The value was created (a real change) -> the killall fired
    # -> the placeholder process is gone.
    check waitForExitWithin(ph1, 5000)
    # The value really landed in the test domain.
    let (readOut, readCode) = execCmdEx(
      "defaults read " & testDomain & " AppleInterfaceStyle")
    check readCode == 0
    check readOut.strip() == "Dark"

    # --- Apply 2: identical value -> cache-hit -> NO killall ---
    let ph2 = startProcess(placeholder, args = @["600"], options = {})
    defer: terminateIfRunning(ph2)
    let r2 = runRepro(envFor(resources1), ["home", "apply"])
    check r2.exitCode == 0
    # The lifecycle algorithm sees observed.digest == desired.digest
    # -> rakNoOp -> the driver's apply (and therefore killall) is
    # never reached. The placeholder must STILL be alive.
    sleep(500)
    check ph2.peekExitCode() == -1

    # --- Cleanup leaves nothing in the real user's preferences ---
    check removeTestDomain(testDomain)
    check not fileExists(domainPlist(testDomain))

suite "M68 gate 3: e2e_macos_user_default_restart_target":
  # pattern-kill-ok: the case's title names the product behaviour under test
  test "restartTarget killall fires on change, not on a cache-hit":
    when defined(macosx):
      runGate3()
    else:
      checkpoint "platform-skip: macos.userDefault is the gate; " &
        "macOS-only"
      skip("macOS only — macos.userDefault is the resource under test")
