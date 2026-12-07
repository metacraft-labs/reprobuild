## `t_wrapped_monitor_leaves_the_action_environment_alone`: the process that
## wraps a monitored action (``repro internal io monitor ... -- <command>``)
## hands the command exactly the environment the engine composed for it.
##
## WHY THIS TEST EXISTS
## --------------------
## The engine keeps its OWN source roots out of the actions it builds: a
## project's ``config.nims`` reads a set ``IO_MON_SRC`` or ``SHM_GSET_SRC`` as
## a tree its caller pinned, ahead of its own sibling checkout. So the launch
## environment leaves out every root the engine seeded
## (``withheldSourceRootNames``), and an isolated action receives nothing
## else from the host beyond the pinned essentials.
##
## But a wrapped action is not started by the engine. It is started by the
## monitor, and the monitor is the engine IMAGE again, entering through the
## same ``runThinApp`` as any other ``repro`` command. That entry seeded the
## source roots (empty counts as unset there, because an inner ``repro`` run by
## an action must seed its own), set ``REPRO_SHARED_POOL_CLI`` and overwrote
## ``REPRO_INVOKING_CLI``. The monitor then started the command with that
## environment. So every wrapped action saw the engine's trees again: a
## project whose sibling was newer than the engine's copy compiled against the
## engine's copy (measured with repro 0.2.38 on codetracer's ``ct-io-mon``
## edge: io-mon's shim compiled against the engine's older nim-shm-gset and
## failed with a type mismatch). Nothing keyed the action
## on those values either: the key reads the composed environment, in which
## they are empty or absent.
##
## WHAT IS CHECKED
## ---------------
##   1. END TO END. The real ``runBuild`` scheduler wraps an ISOLATED,
##      monitored action in the graph-built ``repro internal io monitor``
##      (``BuildEngineConfig.monitorHosting`` left at its default, so the
##      monitor is a separate process, not hosted in the engine). The action
##      is a shell that writes its whole environment (``env -0``), as a
##      program that walks ``environ`` would see it, and the command line of
##      its parent. The
##      dump must hold no seeded source root at all (not even empty), no
##      ``REPRO_BOOTSTRAP_SOURCE_ENV``, no ``REPRO_INVOKING_CLI`` and no
##      ``REPRO_SHARED_POOL_CLI``, and it must hold the pinned ``HOME`` and
##      ``USER`` rather than the host's (Edge-Derived-Identities.md §3.4).
##      A root the action DECLARES still reaches it with the declared value.
##   2. THE ENTRY ALONE. The engine image is run directly as the monitor
##      around ``env``, from an environment built from nothing in which the
##      roots are absent, as the engine launches it, except one a packaged
##      wrapper would have filled back in, which the engine names with
##      ``--payload-unset-env`` and the command must not receive. Same assertions, and an
##      engine payload assignment (``--payload-env``) still reaches the
##      command: the payload path is not part of what the entry withholds.
##   3. NOTHING TAKEN AWAY EITHER. The entry also scopes
##      ``REPRO_PUBLIC_CLI_PATH`` to the running install, removing a value
##      that names another install. Under the monitor that value is the
##      action's own (the engine scoped its own at its entry), e.g. a test
##      that runs a different install's ``repro``, so it must arrive as
##      declared. Run against the engine image, which is what the build
##      engine starts as the monitor.
##
## POSITIVE CONTROLS, so that an absent variable proves something:
##   * the test process itself holds every project-visible root with a value
##     and lists it as seeded (``seededSourceRootNames``) before it builds:
##     the roots the launch withholds are real;
##   * the dump carries a marker the action declared, so it came from the
##     monitored command and not from somewhere else;
##   * in case 1 the action's parent is ``... internal io monitor ...``, so the
##     command really ran under the wrapping monitor process.
##
## MOCK POLICY: NO MOCKS. The real ``runBuild`` scheduler, the graph-built
## ``repro`` CLI and engine as the io-monitor (``prepareMonitorTools``), the
## graph-built monitor shim, and real ``sh``/``env``/``cat`` over real files.
## The engine roots the test seeds are real directories under its scratch
## root, named through the packaged wrapper's private spelling
## (``engineSourceRootName``), which is how a packaged ``repro`` receives them.

import std/[os, osproc, sets, strtabs, strutils, unittest]
import repro_test_support/reasoned_skip

import repro_build_engine
import repro_core
import repro_core/process_streams
import repro_core/cli_images
import repro_core/source_root
import repro_interface_artifacts
import repro_test_support

const RepoRootMarker = "repro.nim"

proc findRepoRoot(): string =
  var dir = currentSourcePath().parentDir
  while dir.len > 0:
    if fileExists(dir / RepoRootMarker) and fileExists(dir / "repro_tests.nim"):
      return dir
    let parent = dir.parentDir
    if parent == dir:
      break
    dir = parent
  raise newException(IOError,
    "cannot locate reprobuild repo root from " & currentSourcePath())

let TmpDir = absolutePath(
  "build/test-tmp/t_wrapped_monitor_leaves_the_action_environment_alone-" &
  testCaseScratchSlug())

const
  ProbeId = "wrapped-monitor-env.probe"
  MarkerName = "REPRO_TEST_WRAPPED_MONITOR_MARKER"
  MarkerValue = "came-from-the-monitored-command"
  DeclaredRoot = "SHM_GSET_SRC"
    ## A project-visible root the action declares itself: its value must
    ## arrive, neither blanked nor replaced by the engine's.
  CliNames = ["REPRO_INVOKING_CLI", "REPRO_SHARED_POOL_CLI"]
    ## What the engine's entry names itself under, for processes IT starts.

type EnvDump = seq[(string, string)]

proc parseEnvDump(text: string): EnvDump =
  ## ``env -0`` output: ``NAME=VALUE`` entries separated by NUL, so a value
  ## that spans lines (``REPRO_BOOTSTRAP_SOURCE_ENV`` holds one ``NAME=HEX``
  ## per line) stays one entry.
  for entry in text.split('\0'):
    let eq = entry.find('=')
    if eq > 0:
      result.add((entry[0 ..< eq], entry[eq + 1 .. ^1]))

proc valueOf(dump: EnvDump; name: string): string =
  for (n, v) in dump:
    if n == name: return v
  "<unset>"

proc isSourceRootName(name: string; seeded: HashSet[string]): bool =
  ## A source root the engine could seed: one the test process seeded, a
  ## project-visible one, or any ``*_SRC`` (every build-time root the engine
  ## bakes in is spelt so). The action declares no ``*_SRC`` of its own
  ## except ``DeclaredRoot``.
  name in seeded or name in ProjectVisibleSourceRootNames or
    name.endsWith("_SRC")

template checkNoEngineEnvironment(dump: EnvDump; seeded: HashSet[string];
                                  declared: openArray[string]) =
  ## The shared oracle of both cases. A template, not a proc: ``check``
  ## writes to the ``test`` template's local status.
  checkpoint("environment the command received:\n" & $dump)
  for (name, value) in dump:
    if name in declared:
      continue
    if isSourceRootName(name, seeded):
      # Not even empty: `getEnv(name, default)` reads an empty one as set.
      checkpoint(name & "=" & value & " reached the command")
      check false
  check dump.valueOf(SeededSourceEnvironmentVar) == "<unset>"
  for name in CliNames:
    check dump.valueOf(name) == "<unset>"

template withEnv(values: openArray[(string, string)]; body: untyped) =
  ## Run ``body`` with the named variables set (an empty value unsets one),
  ## restoring them after.
  var saved: seq[(string, bool, string)] = @[]
  for (name, value) in values:
    saved.add((name, existsEnv(name), getEnv(name)))
    if value.len == 0: delEnv(name) else: putEnv(name, value)
  try:
    body
  finally:
    for (name, had, value) in saved:
      if had: putEnv(name, value) else: delEnv(name)

proc engineRootEnv(): seq[(string, string)] =
  ## The test process's environment as a packaged engine's starts: every
  ## project-visible root under the wrapper's private name, pointing at a real
  ## directory, and the public names, the seeding record and the two CLI
  ## names unset, so only this process's own seeding can fill them.
  for name in ProjectVisibleSourceRootNames:
    let dir = TmpDir / "engine-roots" / name
    createDir(dir)
    result.add((engineSourceRootName(name), dir))
    result.add((name, ""))
  result.add((SeededSourceEnvironmentVar, ""))
  for name in CliNames:
    result.add((name, ""))

proc seedLikeTheEngine(): HashSet[string] =
  ## What ``runThinApp`` does at the engine's entry, and so what the
  ## launch must withhold: seed the roots, then return the names seeded.
  ensureBuiltSourcePackageEnvironment()
  for name in seededSourceRootNames():
    result.incl(name)

proc probeEdge(project: string): BuildAction =
  ## A shell that writes its environment and its parent's command line.
  ## Monitored, so the engine wraps it; isolated, so the monitor starts from
  ## the composed environment only. Not cached: it only reports.
  let sh = findExe("sh", followSymlinks = false)
  let env = findExe("env", followSymlinks = false)
  let cat = findExe("cat", followSymlinks = false)
  var path: seq[string] = @[]
  for tool in [sh, env, cat]:
    if parentDir(tool) notin path:
      path.add(parentDir(tool))
  result = action(ProbeId, [sh, "-c",
      "env -0 > out/env.txt; cat /proc/$PPID/cmdline > out/parent.txt"],
    cwd = project, outputs = ["out/env.txt", "out/parent.txt"],
    governingLockIdentity = lockIdentityOutsideSolvedGraph(),
    dependencyPolicy = automaticMonitorGatheringPolicy())
  result.cacheable = false
  result.env = @["PATH=" & path.join($PathSep),
    MarkerName & "=" & MarkerValue,
    DeclaredRoot & "=" & project / "declared-root"]
  result.isolateHostEnvironment = true

suite "t_wrapped_monitor_leaves_the_action_environment_alone":

  setup:
    if dirExists(TmpDir):
      removeDir(extendedPath(TmpDir))
    createDir(TmpDir)

  test "1. a wrapped isolated action receives no engine root or CLI name":
    when defined(linux):
      let repoRoot = findRepoRoot()
      let tools = prepareMonitorTools(repoRoot,
        repoRoot / "build" / "test-monitor-wrapped-env", "wrapped-env")
      let project = TmpDir / "proj"
      createDir(project / "out")
      createDir(project / "declared-root")
      var host = engineRootEnv()
      host.add(("REPRO_MONITOR_SHIM_LIB", tools.shim))
      # A host account the pinned values must replace.
      host.add(("HOME", TmpDir / "host-home"))
      host.add(("USER", "host-user"))
      withEnv(host):
        let seeded = seedLikeTheEngine()
        try:
          # Positive control: the roots the launch must withhold are real.
          for name in ProjectVisibleSourceRootNames:
            check name in seeded
            check getEnv(name) == TmpDir / "engine-roots" / name
          var config = defaultBuildEngineConfig(TmpDir / "cache")
          config.bypassRunQuota = true
          config.fallbackToRunQuotaBypass = true
          config.maxParallelism = 1'u32
          config.monitorCliPath = tools.monitorCliPath
          config.monitorCliArgs = tools.monitorCliArgs
          # The production default: the monitor is its own process.
          require config.monitorHosting == mhmNever
          let run = runBuild(graph([probeEdge(project)]), config)
          for r in run.results:
            checkpoint(r.id & ": " & $r.status & " launched=" & $r.launched &
              " " & r.reason &
              (if r.stderr.len > 0: "\nstderr: " & r.stderr else: ""))
            require r.status == asSucceeded
          # Positive control: the command ran under the wrapping monitor.
          let parent = readFile(project / "out" / "parent.txt").
            replace('\0', ' ')
          checkpoint("parent: " & parent)
          check (" " & tools.monitorCliArgs.join(" ") & " ") in parent
          let dump = parseEnvDump(readFile(project / "out" / "env.txt"))
          check dump.valueOf(MarkerName) == MarkerValue
          checkNoEngineEnvironment(dump, seeded, [DeclaredRoot])
          # A root the action declares is its own, and arrives as declared.
          check dump.valueOf(DeclaredRoot) == project / "declared-root"
          # The pinned account, not the host's.
          check dump.valueOf("HOME") == PinnedHome
          check dump.valueOf("USER") == "reprobuild"
          check dump.valueOf("LOGNAME") == "reprobuild"
        finally:
          clearSeededSourcePackageEnvironment()
    else:
      skip("Linux only: the parent check reads /proc, the dump uses GNU " &
        "`env -0`, and the pinned account checked here is the POSIX table")

  test "2. the monitor entry removes a withheld root the wrapper filled in":
    when defined(linux):
      let repoRoot = findRepoRoot()
      let tools = prepareMonitorTools(repoRoot,
        repoRoot / "build" / "test-monitor-wrapped-env", "wrapped-env")
      let envExe = findExe("env", followSymlinks = false)
      withEnv(engineRootEnv()):
        let seeded = seedLikeTheEngine()
        try:
          for name in ProjectVisibleSourceRootNames:
            check name in seeded
          # The monitor's environment as the engine composes it for an
          # isolated action: built from nothing, no seeded root in it.
          let childEnv = newStringTable(modeCaseSensitive)
          childEnv["PATH"] = parentDir(envExe)
          childEnv["HOME"] = PinnedHome
          childEnv["REPRO_CACHE_DISABLE"] = "1"
          childEnv["REPRO_MONITOR_SHIM_LIB"] = tools.shim
          childEnv[MarkerName] = MarkerValue
          for name in ProjectVisibleSourceRootNames:
            check name in withheldSourceRootNames()
            check not childEnv.hasKey(name)
          # A packaged `repro` is entered through a wrapper that fills an
          # unset root back in with the engine's tree before the monitor
          # runs; the engine names the root for removal.
          let refilled = "STACKABLE_HOOKS_SRC"
          childEnv[refilled] = TmpDir / "wrapper-filled-in"
          let payloadRoot = "CLI_SPEC_SRC"
          let payloadValue = TmpDir / "payload-root"
          let args = tools.monitorCliArgs & @[
            "--depfile", TmpDir / "probe.iomon",
            MonitorPayloadEnvFlag & payloadRoot & "=" & payloadValue,
            MonitorPayloadUnsetEnvFlag & refilled,
            "--", envExe, "-0"]
          let p = startProcess(tools.monitorCliPath, workingDir = TmpDir,
            args = args, env = childEnv, options = {})
          # Both pipes at once, to their end (``drainStdoutAndStderr``).
          let (output, errors) = drainStdoutAndStderr(p)
          let code = p.waitForExit()
          p.close()
          checkpoint("stderr: " & errors)
          require code == 0
          let dump = parseEnvDump(output)
          check dump.valueOf(MarkerName) == MarkerValue
          check dump.valueOf(refilled) == "<unset>"
          checkNoEngineEnvironment(dump, seeded, [payloadRoot])
          check dump.valueOf(payloadRoot) == payloadValue
        finally:
          clearSeededSourcePackageEnvironment()
    else:
      skip("Linux only: reads the environment with GNU `env -0`, which " &
        "keeps a multi-line value one entry")

  test "3. the monitor entry keeps a declared REPRO_PUBLIC_CLI_PATH":
    when defined(linux):
      let repoRoot = findRepoRoot()
      let tools = prepareMonitorTools(repoRoot,
        repoRoot / "build" / "test-monitor-wrapped-env", "wrapped-env")
      let envExe = findExe("env", followSymlinks = false)
      # The ENGINE image, which is what the build engine starts as the
      # monitor (it names itself, ``selfSpawnIoMonitorPath``). Not the thin
      # client: that one drops a foreign ``REPRO_PUBLIC_CLI_PATH`` itself
      # before it execs the engine, which is a different entry.
      let engine = requireBinary(reproBinaryPath(repoRoot, stem = "reprobuild"),
        "reprobuild.apps.reprobuild")
      # An engine image of ANOTHER install: a real executable file outside
      # every image directory of the monitor's install, so the entry's
      # install scoping (``scopePublicCliPathToInstallOf``) would remove it.
      let foreign = TmpDir / "other-install" / "bin" / "reprobuild"
      createDir(parentDir(foreign))
      writeFile(foreign, "#!/bin/sh\nexit 0\n")
      setFilePermissions(foreign, {fpUserRead, fpUserWrite, fpUserExec})
      # Positive control: the scoping really removes this value when it
      # runs, anchored on the monitor's own image.
      withEnv([(PublicCliPathEnvVar, foreign)]):
        check scopePublicCliPathToInstallOf([engine]) == foreign
        check not existsEnv(PublicCliPathEnvVar)
      let childEnv = newStringTable(modeCaseSensitive)
      childEnv["PATH"] = parentDir(envExe)
      childEnv["HOME"] = PinnedHome
      childEnv["REPRO_CACHE_DISABLE"] = "1"
      childEnv["REPRO_MONITOR_SHIM_LIB"] = tools.shim
      childEnv[MarkerName] = MarkerValue
      childEnv[PublicCliPathEnvVar] = foreign
      let args = tools.monitorCliArgs & @[
        "--depfile", TmpDir / "probe-public.iomon", "--", envExe, "-0"]
      let p = startProcess(engine, workingDir = TmpDir,
        args = args, env = childEnv, options = {})
      let (output, errors) = drainStdoutAndStderr(p)
      let code = p.waitForExit()
      p.close()
      checkpoint("stderr: " & errors)
      require code == 0
      let dump = parseEnvDump(output)
      checkpoint("environment the command received:\n" & $dump)
      check dump.valueOf(MarkerName) == MarkerValue
      check dump.valueOf(PublicCliPathEnvVar) == foreign
    else:
      skip("Linux only: reads the environment with GNU `env -0`")
