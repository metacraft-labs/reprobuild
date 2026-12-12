## An edge with a hermetic `PATH` does not pass on the build-tool selection
## variables it neither declares nor names passthrough
## (Hermetic-Builds-And-Path-Independence.md, "The action's `PATH`").
##
## The failure this guards: a dev shell exports `CC=clang` and an edge whose
## declared tools resolve gcc inherits it. A `nim c` edge then runs nim with
## `CC=clang`, nim's wrapper selects clang, and the edge's `PATH` has no clang:
## `clang: command not found`. The edge chose its tools by declaration, so the
## shell's compiler choice must not reach it.
##
## The instrument is `sh` run as the action, reporting what it can see of the
## selection variables. `sh` is the real program and nothing is mocked: the
## inherited `CC` is a real variable of this process, and the engine launches
## the real child through its real launcher.

import std/[os, strutils, tempfiles, unittest]
import repro_test_support/reasoned_skip

import repro_build_engine
import repro_core
import repro_hash
import repro_test_support

const
  SelectionVar = "CC"
  OtherSelectionVar = "CXX"
  HostValue = "from-the-invoking-shell"
  DeclaredValue = "declared-by-the-edge"

proc findRepoRoot(): string =
  ## The reprobuild checkout this test was compiled from.
  var dir = currentSourcePath().parentDir
  while dir.len > 0:
    if fileExists(dir / "repro.nim") and fileExists(dir / "repro_tests.nim"):
      return dir
    let parent = dir.parentDir
    if parent == dir:
      break
    dir = parent
  raise newException(IOError,
    "cannot locate the reprobuild checkout from " & currentSourcePath())

proc report(sh, workRoot, id: string; env, passthrough: openArray[string];
            hermetic: bool): BuildAction =
  ## Writes what the child sees of each selection variable, one per line. The
  ## `PATH` a hermetic edge declares is the directory of `sh`, so the probe is
  ## runnable and nothing else on the host's `PATH` is consulted.
  var script = ""
  for name in [SelectionVar, OtherSelectionVar]:
    script.add("printf '%s=%s\\n' " & name & " \"${" & name &
      "-<unset>}\" >> out/seen.txt; ")
  var declared = @env
  if hermetic:
    declared.add("PATH=" & parentDir(sh))
  action(id, [sh, "-c", script],
    cwd = workRoot,
    inputs = [],
    outputs = ["out/seen.txt"],
    cacheable = false,
    weakFingerprint = weakFingerprintFromText("hermetic-path." & id),
    env = declared,
    envPassthrough = @passthrough,
    governingLockIdentity = lockIdentityOutsideSolvedGraph())

proc seenBy(id: string; env, passthrough: openArray[string];
            hermetic: bool): string =
  let root = createTempDir("repro-hermetic-path-", "")
  defer: removeDir(root)
  createDir(root / "out")
  var config = defaultBuildEngineConfig(root / "cache")
  config.bypassRunQuota = true
  config.maxParallelism = 1'u32
  let run = runBuild(graph([report(findExe("sh"), root, id, env,
    passthrough, hermetic)]), config)
  require run.results.len == 1
  require run.results[0].status == asSucceeded
  readFile(root / "out" / "seen.txt")

suite "the build-tool selection variables of a hermetic PATH":
  putEnv(SelectionVar, HostValue)
  putEnv(OtherSelectionVar, HostValue)

  test "control: an edge with no declared PATH inherits the invoking shell's":
    if findExe("sh").len == 0:
      skip("no `sh` on PATH; the probe action is a shell script")
    else:
      let seen = seenBy("hermetic-path/inherited", [], [], hermetic = false)
      check (SelectionVar & "=" & HostValue) in seen
      check (OtherSelectionVar & "=" & HostValue) in seen

  test "a hermetic PATH does not pass on a selection variable it does not declare":
    if findExe("sh").len == 0:
      skip("no `sh` on PATH; the probe action is a shell script")
    else:
      let seen = seenBy("hermetic-path/undeclared", [], [], hermetic = true)
      check (SelectionVar & "=<unset>") in seen
      check (OtherSelectionVar & "=<unset>") in seen
      check (SelectionVar & "=" & HostValue) notin seen

  test "a value the edge declares wins over the invoking shell's":
    if findExe("sh").len == 0:
      skip("no `sh` on PATH; the probe action is a shell script")
    else:
      let seen = seenBy("hermetic-path/declared",
        [SelectionVar & "=" & DeclaredValue], [], hermetic = true)
      check (SelectionVar & "=" & DeclaredValue) in seen
      check (OtherSelectionVar & "=<unset>") in seen

  test "a name the edge passes through is inherited on purpose":
    if findExe("sh").len == 0:
      skip("no `sh` on PATH; the probe action is a shell script")
    else:
      let seen = seenBy("hermetic-path/passthrough", [], [SelectionVar],
        hermetic = true)
      check (SelectionVar & "=" & HostValue) in seen
      check (OtherSelectionVar & "=<unset>") in seen

  test "an inherited PATH that names PATH passthrough keeps the selection variables":
    # The inherited shape `actionPathDecision` emits for an edge that resolves a
    # prefix but declares no references: a `PATH` entry AND `PATH` as passthrough.
    # The edge did not state a hermetic path, so it keeps what the shell gave it.
    if findExe("sh").len == 0:
      skip("no `sh` on PATH; the probe action is a shell script")
    else:
      let seen = seenBy("hermetic-path/inherited-with-path",
        ["PATH=" & parentDir(findExe("sh"))], ["PATH"], hermetic = false)
      check (SelectionVar & "=" & HostValue) in seen
      check (OtherSelectionVar & "=" & HostValue) in seen

  test "the key reads a removed selection variable as absent, as the child does":
    # A real `sh` path, so the hermetic action's `PATH` is its directory (a
    # bare name would declare the empty `PATH=`, which is not hermetic).
    let sh = findExe("sh")
    require sh.len > 0
    let hermeticAction = report(sh, "unused", "hermetic-path/key", [], [],
      hermetic = true)
    let inheritedAction = report(sh, "unused", "hermetic-path/key-inherited",
      [], [], hermetic = false)
    let evidence = PathSetEvidence(monitorEnvReads: @[SelectionVar])
    var config = defaultBuildEngineConfig(getTempDir() / "unused")
    var keyedHermetic: seq[string] = @[]
    for variable in hermeticAction.cacheEnvInputs(evidence, addr config):
      keyedHermetic.add(variable.name & "|" & $variable.present & "|" &
        variable.value)
    check keyedHermetic == @[SelectionVar & "|false|"]
    var keyedInherited: seq[string] = @[]
    for variable in inheritedAction.cacheEnvInputs(evidence, addr config):
      keyedInherited.add(variable.name & "|" & $variable.present)
    check keyedInherited == @[SelectionVar & "|true"]
    # The single-name lookup answers the same way as the resolver.
    check hermeticAction.actionEnvLookup(SelectionVar) == (false, "")
    check inheritedAction.actionEnvLookup(SelectionVar) == (true, HostValue)

  test "the monitored launch removes them too, wrapped and hosted":
    # A monitored action is started by io-mon, either in a separate
    # `repro internal io monitor` process (the production default,
    # `mhmNever`) or hosted in the engine (`mhmRequired`). Each route builds
    # the child's environment itself, so each must carry the removal. The
    # probe runs under the real monitor CLI and shim the suite builds.
    when defined(linux):
      let repoRoot = findRepoRoot()
      let tools = prepareMonitorTools(repoRoot,
        repoRoot / "build" / "test-monitor-hermetic-path", "hermetic-path")
      putEnv("REPRO_MONITOR_SHIM_LIB", tools.shim)
      for mode in [mhmNever, mhmRequired]:
        let root = createTempDir("repro-hermetic-path-monitored-", "")
        defer: removeDir(root)
        createDir(root / "out")
        var probe = report(findExe("sh"), root,
          "hermetic-path/monitored-" & $mode, [SelectionVar & "=" &
          DeclaredValue], [], hermetic = true)
        probe.dependencyPolicy = automaticMonitorGatheringPolicy()
        var config = defaultBuildEngineConfig(root / "cache")
        config.bypassRunQuota = true
        config.fallbackToRunQuotaBypass = true
        config.maxParallelism = 1'u32
        config.monitorCliPath = tools.monitorCliPath
        config.monitorCliArgs = tools.monitorCliArgs
        config.monitorHosting = mode
        let run = runBuild(graph([probe]), config)
        require run.results.len == 1
        checkpoint($mode & ": " & $run.results[0].status & " " &
          run.results[0].reason & "\nstderr: " & run.results[0].stderr)
        require run.results[0].status == asSucceeded
        # Positive control: the monitor recorded the probe's reads, so it
        # really ran under the monitor.
        check run.results[0].evidence.monitorReads.len > 0
        let seen = readFile(root / "out" / "seen.txt")
        checkpoint($mode & " saw:\n" & seen)
        check (SelectionVar & "=" & DeclaredValue) in seen
        check (OtherSelectionVar & "=<unset>") in seen
    else:
      skip("Linux only: the hosted and wrapped monitors are exercised " &
        "with the suite's Linux monitor shim")
