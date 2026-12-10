import std/[os, osproc, streams, strtabs, strutils, tempfiles, unittest]

import repro_test_support

proc envEntries(env: StringTableRef): seq[tuple[name, value: string]] =
  for key, value in env.pairs():
    result.add((key, value))

proc runRepro(reproBin, workingDir: string; args: openArray[string]; env: seq[tuple[key, val: string]] = @[]): tuple[exitCode: int; output: string] =
  var envTab = newStringTable()
  for k, v in envPairs():
    if k.startsWith("__REPRO_"):
      envTab[k] = ""
      continue
    envTab[k] = v
  for item in env:
    envTab[item.key] = item.val
  let res = runShell(shellCommand(@[reproBin] & @args, envTab.envEntries),
    workingDir)
  (exitCode: res.code, output: res.output)

suite "integration_dev_env_allow":
  test "directory allow and deny workflow":
    # W15: this used to be
    #
    #   let repoRoot = getCurrentDir()
    #   let reproBin = repoRoot / "build" / "bin" / "repro"
    #
    # which made the process working directory an unstated fixture input and
    # spelled the binary without ``ExeExt``. Compiled once and run from three
    # directories it gave three different failures, none of them about the
    # allow/deny workflow: from the repo root it executed the LINUX ELF that a
    # ``nix develop`` build leaves in the shared, gitignored ``build/bin``
    # ("%1 is not a valid Win32 application"); from a scratch directory it
    # named a binary that does not exist; from a scratch directory carrying a
    # staged one it drove a binary this test did not build.
    #
    # ``reproBinaryPath`` is source-anchored and extension-correct, and
    # ``requireHostBinary`` proves the bytes are this platform's machine
    # format before anything is executed — presence was never the property.
    let reproBin = requireHostBinary(reproBinaryPath())

    # Create a temporary directory structure mimicking a project
    let tempRoot = createTempDir("repro-test-allow", "")
    defer: removeDir(tempRoot)

    let projectDir = tempRoot / "project"
    createDir(projectDir)
    writeFile(projectDir / "reprobuild.nim",
      "import repro_project_dsl\n" &
      "package test:\n" &
      "  defaultToolProvisioning \"path\"\n" &
      "  uses:\n" &
      "    \"nim >=2.2 <3.0\"\n" &
      "  devEnv:\n" &
      "    activity \"default\"\n" &
      "    setEnv \"FIXTURE_MODE\", \"dev\"\n"
    )

    # Override XDG_CONFIG_HOME so we don't poison the user's real configs
    let customXdgConfig = tempRoot / "xdg-config"
    createDir(customXdgConfig)

    let actionCacheRoot = tempRoot / "action-cache"
    let daemonStateDir = tempRoot / "daemon-state"
    createDir(actionCacheRoot)
    createDir(daemonStateDir)

    let env = @[
      ("XDG_CONFIG_HOME", customXdgConfig),
      ("HOME", tempRoot),
      ("REPROBUILD_ACTION_CACHE_ROOT", actionCacheRoot),
      ("REPRO_ACTION_CACHE_SHM", "0"),
      ("REPRO_DAEMON", "off"),
      ("REPRO_DAEMON_ENDPOINT",
        daemonSocketEndpoint("repro-dev-env-allow-" & $getCurrentProcessId())),
      ("REPRO_DAEMON_STATE_DIR", daemonStateDir)
    ]

    # 1. Initially, export zsh should be blocked because it's untrusted
    let resExportBlocked = runRepro(reproBin, projectDir, @["dev-env", "export", "zsh"], env)
    check resExportBlocked.exitCode == 0
    check "repro: dev-env directory" in resExportBlocked.output
    check "is not allowed/trusted" in resExportBlocked.output
    check "Run 'repro allow'" in resExportBlocked.output

    # 2. Allow the directory (without arguments, defaults to current directory)
    let resAllow = runRepro(reproBin, projectDir, @["allow"], env)
    check resAllow.exitCode == 0
    check "Allowed repro dev-env for:" in resAllow.output

    # 3. Export should now proceed past the trust check (it will still fail because it's a dummy project, but not block on trust)
    let resExportAllowed = runRepro(reproBin, projectDir, @["dev-env", "export", "zsh"], env)
    # It should not print the trust block warning message
    check "is not allowed/trusted" notin resExportAllowed.output

    # 4. Deny the directory (without arguments, defaults to current directory)
    let resDeny = runRepro(reproBin, projectDir, @["deny"], env)
    check resDeny.exitCode == 0
    check "Denied/removed repro dev-env trust for:" in resDeny.output

    # 5. Export should be blocked again
    let resExportBlockedAgain = runRepro(reproBin, projectDir, @["dev-env", "export", "zsh"], env)
    check resExportBlockedAgain.exitCode == 0
    check "is not allowed/trusted" in resExportBlockedAgain.output

    # 6. Test allowing arbitrary non-project directory
    let nonProjectDir = tempRoot / "non-project"
    createDir(nonProjectDir)
    let resAllowNonProj = runRepro(reproBin, nonProjectDir, @["allow"], env)
    check resAllowNonProj.exitCode == 0
    check "Allowed repro dev-env for:" in resAllowNonProj.output
    check nonProjectDir in resAllowNonProj.output

    # 7. Test warning suppression using __REPRO_WARNED
    let blockedDir = tempRoot / "blocked-project"
    createDir(blockedDir)
    writeFile(blockedDir / "reprobuild.nim",
      "import repro_project_dsl\n" &
      "package blocked:\n" &
      "  defaultToolProvisioning \"path\"\n" &
      "  uses:\n" &
      "    \"nim >=2.2 <3.0\"\n" &
      "  devEnv:\n" &
      "    activity \"default\"\n" &
      "    setEnv \"FIXTURE_MODE\", \"dev\"\n"
    )

    # First time, should output warning and export __REPRO_WARNED
    let resWarn1 = runRepro(reproBin, blockedDir, @["dev-env", "export", "zsh"], env)
    check resWarn1.exitCode == 0
    check "is not allowed/trusted" in resWarn1.output
    check "export __REPRO_WARNED=" in resWarn1.output

    # Second time, with __REPRO_WARNED in environment matching project dir, should be silent (no output)
    let envWithWarned = env & @[("__REPRO_WARNED", blockedDir)]
    let resWarn2 = runRepro(reproBin, blockedDir, @["dev-env", "export", "zsh"], envWithWarned)
    check resWarn2.exitCode == 0
    check resWarn2.output.strip() == ""

    # Now allow the directory
    discard runRepro(reproBin, blockedDir, @["allow"], env)

    # Exporting should now clear __REPRO_WARNED (unset __REPRO_WARNED)
    let resWarnClear = runRepro(reproBin, blockedDir, @["dev-env", "export", "zsh"], env)
    check "unset __REPRO_WARNED" in resWarnClear.output

  test "an untrusted directory is warned about once per shell session":
    # Property: an untrusted directory activates nothing and prints ONE
    # warning per directory per shell session. The shell carries the
    # "already warned" state between prompts in ``__REPRO_WARNED``,
    # applying each export's ``export``/``unset`` of it, so this test
    # threads that variable from one ``repro dev-env export bash`` run to
    # the next exactly as the hook's ``eval`` would. Visiting another
    # untrusted directory, or a trusted one, in between must not make the
    # shell warn about the first directory again.
    #
    # Sequences (each starts a fresh shell session, marker empty):
    #   control: A, A      -> A warned once (same-directory suppression)
    #   B:       A, B, A   -> A warned once
    #   T:       A, T, A   -> A warned once (T trusted and activated)
    #
    # Mocks: none; every step runs the shipped ``build/bin/repro`` against
    # real project directories and an isolated trust store.
    let reproBin = requireHostBinary(reproBinaryPath())
    let repoRoot = reproBin.parentDir.parentDir.parentDir
    let tempRoot = expandFilename(createTempDir("repro-test-warn-once", ""))
    defer: removeDir(tempRoot)

    proc writeProject(dir, name: string) =
      createDir(dir)
      writeFile(dir / "reprobuild.nim",
        "import repro_project_dsl\n" &
        "package " & name & ":\n" &
        "  devEnv:\n" &
        "    activity \"default\"\n" &
        "    setEnv \"FIXTURE_MODE\", \"dev\"\n")

    let dirA = tempRoot / "untrusted-a"
    let dirB = tempRoot / "untrusted-b"
    let dirT = tempRoot / "trusted-t"
    writeProject(dirA, "untrusteda")
    writeProject(dirB, "untrustedb")
    writeProject(dirT, "trustedt")

    let xdg = tempRoot / "xdg-config"
    let actionCacheRoot = tempRoot / "action-cache"
    let daemonStateDir = tempRoot / "daemon-state"
    for d in [xdg, actionCacheRoot, daemonStateDir]: createDir(d)
    let env = @[
      ("XDG_CONFIG_HOME", xdg),
      ("HOME", tempRoot),
      ("REPROBUILD_SOURCE_ROOT", repoRoot),
      ("REPROBUILD_ACTION_CACHE_ROOT", actionCacheRoot),
      ("REPRO_ACTION_CACHE_SHM", "0"),
      ("REPRO_DEV_ENV_AUTO_ALLOW", "0"),
      ("REPRO_DAEMON", "off"),
      ("REPRO_DAEMON_ENDPOINT",
        daemonSocketEndpoint("repro-warn-once-" & $getCurrentProcessId())),
      ("REPRO_DAEMON_STATE_DIR", daemonStateDir)
    ]

    let resAllowT = runRepro(reproBin, dirT, @["allow", dirT], env)
    require resAllowT.exitCode == 0
    require "Allowed repro dev-env for:" in resAllowT.output

    proc warningFor(dir: string): string =
      "repro: dev-env directory " & dir & " is not allowed/trusted."

    proc session(dirs: openArray[string]): seq[string] =
      ## One shell session: each export sees the marker the previous
      ## exports left behind. Returns each export's combined output.
      var marker = ""
      for dir in dirs:
        let res = runRepro(reproBin, dir,
          @["dev-env", "export", "bash", "--project-root", dir],
          env & @[("__REPRO_WARNED", marker)])
        require res.exitCode == 0
        result.add(res.output)
        let exportAt = res.output.find("export __REPRO_WARNED=\"")
        if exportAt >= 0:
          let start = exportAt + "export __REPRO_WARNED=\"".len
          marker = res.output[start ..< res.output.find('"', start)]
        elif "unset __REPRO_WARNED" in res.output:
          marker = ""

    proc warningsFor(outputs: openArray[string]; dir: string): int =
      for o in outputs:
        result += o.count(warningFor(dir))

    # Control: the same directory twice in a row warns once.
    let control = session([dirA, dirA])
    check warningsFor(control, dirA) == 1

    # Untrusted A, untrusted B, back to A.
    let viaB = session([dirA, dirB, dirA])
    require warningsFor([viaB[1]], dirB) == 1
    if warningsFor(viaB, dirA) != 1:
      echo "A -> B -> A: third export printed:\n", viaB[2]
    check warningsFor(viaB, dirA) == 1

    # Untrusted A, trusted T (activates), back to A.
    let viaT = session([dirA, dirT, dirA])
    require "is not allowed/trusted" notin viaT[1]
    require "unset __REPRO_WARNED" in viaT[1]
    if warningsFor(viaT, dirA) != 1:
      echo "A -> T -> A: third export printed:\n", viaT[2]
    check warningsFor(viaT, dirA) == 1
