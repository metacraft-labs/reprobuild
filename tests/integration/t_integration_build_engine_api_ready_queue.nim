# The RunQuota helper role of the image this test stands in for: its
# command line read by repro's generated parser.
from repro_cli_support/runquota_helper_cli import runRunQuotaHelperArgs,
  selectsRunQuotaHelper
import std/[algorithm, json, os, osproc, strutils, tempfiles, times, unittest]
when defined(posix):
  import std/posix

import repro_build_engine
import repro_core
import repro_depfile
import repro_hash
import repro_local_store
import io_mon
import repro_runquota

import repro_test_support

proc q(value: string): string =
  quoteShell(value)

proc runShell(command: string; cwd = getCurrentDir()): tuple[code: int; output: string] =
  let res = execCmdEx(command, workingDir = cwd)
  (code: res.exitCode, output: res.output)

proc requireSuccess(command: string; cwd = getCurrentDir()): string =
  let res = runShell(command, cwd)
  check res.code == 0
  if res.code != 0:
    checkpoint(res.output)
  res.output

proc pathExists(path: string): bool =
  try:
    discard getFileInfo(path, followSymlink = false)
    true
  except OSError:
    false

proc removeIfExists(path: string) =
  if fileExists(path):
    removeFile(path)

proc ensureRunQuotaDaemon(repoRoot, tempRoot: string; cpuMilli = "32000"):
    tuple[process: owned(Process), socket: string] =
  let daemonBin = requireRunQuotaDaemonBin(repoRoot)
  let socketPath = runquotaSocketEndpoint(
    "repro-m12-rq-" & $getCurrentProcessId())
  if fileExists(socketPath):
    removeFile(socketPath)
  let daemon = startProcess(daemonBin, args = [
    "--socket", socketPath,
    "--cpu-milli", cpuMilli,
    "--memory-bytes", "34359738368",
    "--pool", "link=2"
  ], options = {poUsePath})
  putEnv("RUNQUOTA_SOCKET", socketPath)
  for _ in 0 ..< 200:
    # POSIX exposes a socket inode; Windows maps the same endpoint token to a
    # named pipe. Probe the protocol so this helper verifies both transports.
    if isRunQuotaDaemonReachable():
      return (process: daemon, socket: socketPath)
    if not daemon.running:
      break
    sleep(25)
  daemon.terminate()
  discard daemon.waitForExit()
  daemon.close()
  raise newException(OSError, "runquotad endpoint did not become reachable")

proc resolveRunQuotaClient(repoRoot: string): string =
  result = findExe("runquota")
  if result.len > 0:
    return
  result = repoRoot.parentDir / "runquota" / "build" / "bin" /
    addFileExt("runquota", ExeExt)
  if not fileExists(result):
    raise newException(OSError,
      "runquota binary missing at " & result &
      "; use direnv exec so runquota is on PATH")

proc fixtureWrite(path, content: string) =
  createDir(path.splitPath.head)
  writeFile(path, content)

proc fixtureMain(args: seq[string]) =
  if args.len < 2:
    quit 64
  case args[1]
  of "copy":
    if args.len != 5:
      quit 64
    fixtureWrite(args[4], args[2] & ":" & readFile(args[3]))
  of "wide":
    if args.len != 4:
      quit 64
    sleep(20)
    fixtureWrite(args[3], "wide " & args[2] & "\n")
  of "pool":
    if args.len != 5:
      quit 64
    let logPath = args[3]
    let outputPath = args[4]
    let start = epochTime()
    fixtureWrite(logPath & "." & args[2] & ".start", $start)
    sleep(180)
    let stop = epochTime()
    fixtureWrite(logPath & "." & args[2] & ".end", $stop)
    fixtureWrite(outputPath, "pool " & args[2] & "\n")
  of "fail":
    if args.len != 3:
      quit 64
    fixtureWrite(args[2], "failing action ran\n")
    quit 7
  of "cache-should-not-run":
    if args.len != 4:
      quit 64
    fixtureWrite(args[2], "cache branch command ran\n")
    fixtureWrite(args[3], "bad uncached output\n")
  of "depfile":
    if args.len != 6:
      quit 64
    fixtureWrite(args[4], "depfile output\n")
    fixtureWrite(args[5], args[4] & ": " & args[2] & " " & args[3] & "\n")
  of "monitor":
    # dgDeclaredOnly removal: ``monitor-action`` no longer hand-writes a
    # synthetic iomon for the engine to read back. The default automatic
    # monitor policy now wraps this process under real ``repro internal io monitor``,
    # so the action must perform the file operations it wants reflected in
    # the monitor evidence. Argv layout is now:
    #   "monitor" <input-path> <output-path>
    # - read <input-path>      -> monitorReads
    # - write <output-path>    -> monitorWrites
    # - stat a non-existent    -> monitorProbes (prAbsent)
    #
    # The operations use RAW POSIX open/read/write/stat (not Nim's buffered
    # readFile/writeFile): the LD_PRELOAD monitor shim interposes the public
    # libc open/read/write/stat symbols, but glibc stdio (fopen/fread) makes
    # its internal open/read calls without going through the PLT, so a
    # buffered read/write would be invisible to the monitor.
    if args.len != 4:
      quit 64
    let monitorInput = args[2]
    let monitorOutput = args[3]
    when defined(posix):
      createDir(monitorOutput.splitPath.head)
      let inFd = posix.open(monitorInput.cstring, O_RDONLY)
      if inFd < 0:
        quit 70
      var buf {.noinit.}: array[4096, char]
      discard posix.read(inFd, addr buf[0], buf.len)
      discard posix.close(inFd)
      let outFd = posix.open(monitorOutput.cstring,
        O_WRONLY or O_CREAT or O_TRUNC, Mode(0o644))
      if outFd < 0:
        quit 71
      const monitorPayload = "monitor output\n"
      discard posix.write(outFd, monitorPayload.cstring, monitorPayload.len)
      discard posix.close(outFd)
      # Probe a deliberately absent sibling so the monitor records an absent
      # path-probe (the linux/macos shim hooks stat -> moPathProbe).
      var probeStat: Stat
      discard posix.stat((monitorInput & ".missing").cstring, probeStat)
    else:
      fixtureWrite(monitorOutput, "monitor output\n")
      discard fileExists(monitorInput & ".missing")
  of "emit-dyndep":
    # M25: copy a prepared dyndep fragment from <source-path> to
    # <fragment-output-path>. The source file is staged by the test ahead
    # of time so JSON payloads carrying Windows paths (``\\`` escapes) do
    # not have to round-trip through argv-escape encoding. Argv layout:
    # "emit-dyndep" <fragment-output-path> <source-path>
    if args.len != 4:
      quit 64
    fixtureWrite(args[2], readFile(args[3]))
  else:
    quit 64

proc weak(name: string): ContentDigest =
  weakFingerprintFromText("m12.integration." & name)

proc reportPolicy(kind: DependencyGatheringKind;
                  reportPath: string): DependencyGatheringPolicy =
  ## dgDeclaredOnly removal: actions that used to carry the legacy
  ## ``depfile``/``monitorDepfile`` convenience fields now declare an explicit
  ## dependency-gathering policy. ``dgRecognizedFormat`` parses a Make-format
  ## ``.d`` sidecar (the same shape ``fixtureMain``'s ``depfile`` mode emits)
  ## as the action's recognized dependency report. Mirrors the helper in
  ## ``t_integration_scheduler_dependency_gathering_policies.nim``.
  DependencyGatheringPolicy(
    kind: kind,
    completeness: decComplete,
    recognizedReports: @[
      RecognizedDependencyReportSpec(
        formatName: DependencyFormatName(MakeDepfileFormatName),
        outputs: @[ExpectedDependencyFile(
          logicalName: "deps",
          path: reportPath,
          required: true)],
        completeness: decComplete)
    ])

when defined(macosx) or defined(linux):
  # dgDeclaredOnly removal: the default policy is now ``dgAutomaticMonitor``,
  # so every default-policy process action is wrapped under real
  # ``repro internal io monitor`` (the test must provide a monitor driver,
  # never a stub). Resolve the graph-built monitor and shim once per process
  # and reuse them across the suite's cases.
  var cachedMonitorTools: MonitorTools
  var cachedMonitorToolsReady = false

  proc monitorTools(repoRoot: string): MonitorTools =
    if not cachedMonitorToolsReady:
      cachedMonitorTools = prepareMonitorTools(repoRoot,
        repoRoot / "build" / "test-monitor-bea", "bea-monitor")
      putEnv("REPRO_MONITOR_SHIM_LIB", cachedMonitorTools.shim)
      cachedMonitorToolsReady = true
    cachedMonitorTools

proc prepopulateCache(cacheRoot, workRoot, markerPath, outputPath: string;
                      cacheKey: ContentDigest) =
  ## ``cacheKey`` is the EFFECTIVE weak fingerprint of the action this record
  ## is meant to serve — ``BuildAction.weakFingerprint``, not the text the
  ## caller handed to ``action(weakFingerprint = ...)``. The two stopped being
  ## the same digest when ``keyedOnGoverningLock`` began mixing the governing
  ## lock identity into every constructed action (Named-Lock-Files §7.2:
  ## "A caller cannot opt out by supplying its own fingerprint"). Seeding under
  ## the caller's text writes a record the engine never looks up, which reads
  ## as "the cache refuses to serve" while the cache is in fact working.
  let inputPath = workRoot / "cache" / "input.txt"
  fixtureWrite(inputPath, "cache input\n")
  fixtureWrite(outputPath, "restored cached output\n")
  var cas = openStore(cacheRoot)
  var cache = openActionCache(cacheRoot / "action-cache")
  discard cache.recordActionResult(cas, cacheKey, ffpTimestamp,
    [inputPath], ["cache/out.txt"], workRoot)
  removeFile(outputPath)
  if fileExists(markerPath):
    removeFile(markerPath)

proc maxPoolConcurrency(tempRoot, prefix: string; count: int): int =
  var events: seq[tuple[t: float, delta: int]] = @[]
  for i in 0 ..< count:
    let startPath = tempRoot / (prefix & "." & $i & ".start")
    let endPath = tempRoot / (prefix & "." & $i & ".end")
    if not fileExists(startPath):
      checkpoint("missing pool start log: " & startPath)
      return count + 1
    if not fileExists(endPath):
      checkpoint("missing pool end log: " & endPath)
      return count + 1
    events.add((t: parseFloat(readFile(startPath)), delta: 1))
    events.add((t: parseFloat(readFile(endPath)), delta: -1))
  events.sort(proc(a, b: tuple[t: float, delta: int]): int =
    result = cmp(a.t, b.t)
    if result == 0:
      result = cmp(a.delta, b.delta))
  var current = 0
  for event in events:
    current += event.delta
    result = max(result, current)

proc hasMetric(buildResult: BuildRunResult; name: string): bool =
  for metric in buildResult.stats.metrics:
    if metric.name == name:
      return true
  false

when isMainModule:
  let params = commandLineParams()
  if params.len > 0 and params[0] == "fixture-action":
    fixtureMain(params)
    quit 0
  if selectsRunQuotaHelper(params):
    quit runRunQuotaHelperArgs(params)

suite "integration_build_engine_api_ready_queue":
  test "inline RunQuota impossible leases report a bounded deadlock":
    let repoRoot = getCurrentDir()
    let tempRoot = createTempDir("repro-inline-rq-denied", "")
    defer: removeDir(tempRoot)
    let oldRunQuotaSocket = getEnv("RUNQUOTA_SOCKET", "")
    defer:
      if oldRunQuotaSocket.len > 0:
        putEnv("RUNQUOTA_SOCKET", oldRunQuotaSocket)
      else:
        delEnv("RUNQUOTA_SOCKET")
    let oldDenialTimeout = getEnv("REPRO_RUNQUOTA_DENIAL_TIMEOUT", "")
    putEnv("REPRO_RUNQUOTA_DENIAL_TIMEOUT", "1")
    defer:
      if oldDenialTimeout.len > 0:
        putEnv("REPRO_RUNQUOTA_DENIAL_TIMEOUT", oldDenialTimeout)
      else:
        delEnv("REPRO_RUNQUOTA_DENIAL_TIMEOUT")

    var daemon = ensureRunQuotaDaemon(repoRoot, tempRoot, cpuMilli = "1000")
    defer:
      daemon.process.terminate()
      discard daemon.process.waitForExit()
      daemon.process.close()
      if pathExists(daemon.socket):
        removeFile(daemon.socket)

    let app = getAppFilename()
    let workRoot = tempRoot / "work"
    let cacheRoot = tempRoot / ".repro-cache"
    createDir(workRoot)
    let outputPath = workRoot / "denied" / "out.txt"

    # The deadlock is a build OUTCOME, not an exception: ``runBuild``
    # returns, so the caller can still report the build (CLI/build.md, "A
    # build that ends in a RunQuota static-capacity deadlock"). The action
    # it stopped fails without being started, with the deadlock diagnostic
    # as its stderr and a reason that tells it from a failed command.
    # Its dependent is blocked behind it; an action that does not depend on
    # it and fits the budget still runs.
    let dependentPath = workRoot / "dependent" / "out.txt"
    let independentPath = workRoot / "independent" / "out.txt"
    let run = runBuild(graph([
      action("inline-denied", [app, "fixture-action", "wide", "denied",
        outputPath], cwd = workRoot, outputs = ["denied/out.txt"],
        cpuMilli = 2000'u32, commandStatsId = "inline-denied",
        governingLockIdentity = lockIdentityOutsideSolvedGraph()),
      action("after-denied", [app, "fixture-action", "wide", "dependent",
        dependentPath], cwd = workRoot, outputs = ["dependent/out.txt"],
        deps = ["inline-denied"], cpuMilli = 500'u32,
        commandStatsId = "after-denied",
        governingLockIdentity = lockIdentityOutsideSolvedGraph()),
      action("beside-denied", [app, "fixture-action", "wide", "independent",
        independentPath], cwd = workRoot, outputs = ["independent/out.txt"],
        cpuMilli = 500'u32, commandStatsId = "beside-denied",
        governingLockIdentity = lockIdentityOutsideSolvedGraph())
    ]), BuildEngineConfig(
      cacheRoot: cacheRoot,
      runQuotaCliPath: app,
      maxParallelism: 1'u32,
      stdoutLimit: 256 * 1024,
      stderrLimit: 256 * 1024,
      inlineRunQuota: true))
    check run.results.len == 3
    var denied, dependent, independent: ActionResult
    for item in run.results:
      case item.id
      of "inline-denied": denied = item
      of "after-denied": dependent = item
      of "beside-denied": independent = item
      else: discard
    check dependent.status == asBlocked
    check dependent.blockedBy == "inline-denied"
    check not fileExists(dependentPath)
    check independent.status == asSucceeded
    check fileExists(independentPath)
    check denied.status == asFailed
    check denied.reason == RunQuotaStaticCapacityDeadlockReason
    # Stopped before it started: no process, so no exit status.
    check not denied.launched
    check denied.exitCode == 0
    let deadlock = denied.stderr
    checkpoint(deadlock)
    check deadlock.contains("static-capacity deadlock")
    check deadlock.contains("shared CPU budget") or
      deadlock.contains("machine CPU budget")
    check not fileExists(outputPath)

  when isNixSupported:
    test "normalized API rejects dependency cycles before scheduling":
      let tempRoot = createTempDir("repro-m12-cycle", "")
      defer: removeDir(tempRoot)
      let buildGraph = graph([
        action("cycle-a", ["unused"], deps = ["cycle-b"], outputs = ["a.out"],
        governingLockIdentity = lockIdentityOutsideSolvedGraph()),
        action("cycle-b", ["unused"], deps = ["cycle-a"], outputs = ["b.out"],
        governingLockIdentity = lockIdentityOutsideSolvedGraph())
      ])
      expect BuildEngineError:
        discard runBuild(buildGraph, defaultBuildEngineConfig(tempRoot))

    test "runBuild emits progress callbacks for process action lifecycle":
      let repoRoot = getCurrentDir()
      let tempRoot = createTempDir("repro-progress-api", "")
      defer: removeDir(tempRoot)

      let app = getAppFilename()
      let workRoot = tempRoot / "work"
      let cacheRoot = tempRoot / ".repro-cache"
      createDir(workRoot)
      let inputPath = workRoot / "src" / "input.txt"
      let outputPath = workRoot / "out" / "progress.txt"
      fixtureWrite(inputPath, "progress input\n")

      var events: seq[BuildProgressEvent] = @[]
      var config = BuildEngineConfig(
        cacheRoot: cacheRoot,
        runQuotaCliPath: app,
        monitorCliPath: monitorTools(repoRoot).monitorCliPath,
        monitorCliArgs: monitorTools(repoRoot).monitorCliArgs,
        maxParallelism: 1'u32,
        stdoutLimit: 256 * 1024,
        stderrLimit: 256 * 1024,
        bypassRunQuota: true)
      config.statsEnabled = true
      config.progressCallback = proc(event: BuildProgressEvent) =
        events.add(event)

      let buildResult = runBuild(graph([
        action("copy-progress", [app, "fixture-action", "copy", "progress",
          inputPath, outputPath], cwd = workRoot, inputs = [inputPath],
          outputs = ["out/progress.txt"], commandStatsId = "progress-copy",
          governingLockIdentity = lockIdentityOutsideSolvedGraph())
      ]), config)

      check buildResult.results.len == 1
      check buildResult.results[0].status == asSucceeded
      check readFile(outputPath).contains("progress:progress input")
      var sawSchedulerTotalStat = false
      var sawProcessWaitStat = false
      for metric in buildResult.stats.metrics:
        if metric.name == "repro scheduler total":
          sawSchedulerTotalStat = true
          check metric.count == 1
          check metric.totalUs > 0.0
        if metric.name == "repro process wait":
          sawProcessWaitStat = true
          check metric.count == 1
          check metric.totalUs >= 0.0
      check sawSchedulerTotalStat
      check sawProcessWaitStat

      var sawStarted = false
      var sawCompleted = false
      for event in events:
        if event.kind == bpkActionStarted and event.actionId == "copy-progress":
          sawStarted = true
          check event.status == asRunning
          check event.launched
          check event.total == 1
          check event.checked == 1
          check event.settled == 0
          check event.plannedExecutions == 1
          check event.completedExecutions == 0
          check event.running == 1
        if event.kind == bpkActionCompleted and event.actionId == "copy-progress":
          sawCompleted = true
          check event.status == asSucceeded
          check event.completed == 1
          check event.total == 1
          check event.checked == 1
          check event.settled == 1
          check event.plannedExecutions == 1
          check event.completedExecutions == 1
          check event.executionPlanKnown
          check event.running == 0
      check sawStarted
      check sawCompleted

    test "runBuild fast no-op cache hit skips process launch and RunQuota probe":
      let repoRoot = getCurrentDir()
      let tempRoot = createTempDir("repro-fast-noop-api", "")
      defer: removeDir(tempRoot)

      let app = getAppFilename()
      let workRoot = tempRoot / "work"
      let cacheRoot = tempRoot / ".repro-cache"
      createDir(workRoot)
      let inputPath = workRoot / "src" / "input.txt"
      let outputPath = workRoot / "out" / "fast-noop.txt"
      fixtureWrite(inputPath, "fast noop input\n")

      let oldSocket = getEnv("RUNQUOTA_SOCKET", "")
      putEnv("RUNQUOTA_SOCKET", tempRoot / "missing-runquota.sock")
      defer:
        putEnv("RUNQUOTA_SOCKET", oldSocket)

      var config = BuildEngineConfig(
        cacheRoot: cacheRoot,
        runQuotaCliPath: app,
        monitorCliPath: monitorTools(repoRoot).monitorCliPath,
        monitorCliArgs: monitorTools(repoRoot).monitorCliArgs,
        maxParallelism: 1'u32,
        stdoutLimit: 256 * 1024,
        stderrLimit: 256 * 1024,
        rebuildMissingOutputsOnCacheHit: true,
        fallbackToRunQuotaBypass: true,
        suppressTrace: true,
        skipCacheHitEvidence: true)
      config.statsEnabled = true

      let buildAction = action("copy-fast-noop", [app, "fixture-action", "copy",
        "fast-noop", inputPath, outputPath], cwd = workRoot,
        inputs = [inputPath], outputs = ["out/fast-noop.txt"],
        cacheable = true, weakFingerprint = weak("fast-noop"),
        governingLockIdentity = lockIdentityOutsideSolvedGraph())

      let first = runBuild(graph([buildAction]), config)
      check first.results.len == 1
      check first.results[0].status == asSucceeded
      check first.results[0].launched
      check first.hasMetric("repro runquota probe")
      check readFile(outputPath).contains("fast-noop:fast noop input")

      let second = runBuild(graph([buildAction]), config)
      check second.results.len == 1
      check second.results[0].status in {asCacheHit, asUpToDate}
      check second.results[0].cacheDecision == cdHit
      check not second.results[0].launched
      check second.hasMetric("repro fast noop scan")
      check not second.hasMetric("repro runquota probe")
      check second.trace.len == 0

    test "runBuild materializes relative declared inputs before cache checks":
      let tempRoot = createTempDir("repro-relative-input-cache", "")
      defer: removeDir(tempRoot)

      let workRoot = tempRoot / "work"
      let cacheRoot = tempRoot / ".repro-cache"
      let inputPath = workRoot / "src" / "input.txt"
      let outputPath = workRoot / "out" / "copied.txt"
      fixtureWrite(inputPath, "one\n")

      var config = defaultBuildEngineConfig(cacheRoot)
      config.rebuildMissingOutputsOnCacheHit = true
      config.suppressTrace = true

      let copyAction = builtinAction(bakCopyFile, "relative-copy",
        cwd = workRoot,
        inputs = ["src/input.txt"],
        outputs = ["out/copied.txt"],
        cacheable = true,
        weakFingerprint = weak("relative-copy"),
        governingLockIdentity = lockIdentityOutsideSolvedGraph())

      let first = runBuild(graph([copyAction]), config)
      check first.results.len == 1
      check first.results[0].status == asSucceeded
      check first.results[0].launched
      check readFile(outputPath) == "one\n"

      fixtureWrite(inputPath, "two changed\n")

      let second = runBuild(graph([copyAction]), config)
      check second.results.len == 1
      check second.results[0].status == asSucceeded
      check second.results[0].cacheDecision == cdMiss
      check second.results[0].launched
      check readFile(outputPath) == "two changed\n"

    test "runBuild fast no-op ignores stale unrelated hot cache inputs":
      let tempRoot = createTempDir("repro-fast-noop-scoped", "")
      defer: removeDir(tempRoot)

      let app = getAppFilename()
      let workRoot = tempRoot / "work"
      let cacheRoot = tempRoot / ".repro-cache"
      createDir(workRoot)
      let selectedInput = workRoot / "src" / "selected.txt"
      let selectedOutput = workRoot / "out" / "selected.txt"
      let staleInput = workRoot / "src" / "stale.txt"
      let staleOutput = workRoot / "out" / "stale.txt"
      fixtureWrite(selectedInput, "selected input\n")
      fixtureWrite(selectedOutput, "selected cached output\n")
      fixtureWrite(staleInput, "stale input before\n")
      fixtureWrite(staleOutput, "stale cached output\n")

      let selectedAction = action("selected", [app, "fixture-action", "copy",
        "selected", selectedInput, selectedOutput], cwd = workRoot,
        inputs = [selectedInput], outputs = ["out/selected.txt"],
        cacheable = true, weakFingerprint = weak("fast-noop-selected"),
        governingLockIdentity = lockIdentityOutsideSolvedGraph())
      let staleAction = action("stale", [app, "fixture-action", "copy",
        "stale", staleInput, staleOutput], cwd = workRoot,
        inputs = [staleInput], outputs = ["out/stale.txt"],
        cacheable = true, weakFingerprint = weak("fast-noop-stale"),
        governingLockIdentity = lockIdentityOutsideSolvedGraph())

      var cas = openStore(cacheRoot)
      var cache = openActionCache(cacheRoot / "action-cache")
      discard cache.recordActionResult(cas, selectedAction.weakFingerprint,
        selectedAction.actionCachePolicy, selectedAction.inputs,
        selectedAction.outputs, workRoot)
      discard cache.recordActionResult(cas, staleAction.weakFingerprint,
        staleAction.actionCachePolicy, staleAction.inputs, staleAction.outputs,
        workRoot)
      cache.flushHotIndex()
      var config = BuildEngineConfig(
        cacheRoot: cacheRoot,
        runQuotaCliPath: app,
        maxParallelism: 1'u32,
        stdoutLimit: 256 * 1024,
        stderrLimit: 256 * 1024,
        rebuildMissingOutputsOnCacheHit: true,
        suppressTrace: true,
        skipCacheHitEvidence: true)
      config.statsEnabled = true
      # The first warm build of an action whose outputs predate the Nix
      # reference ledger takes the scheduler path once, which records the
      # action's manifest (`nixLedgerRefusesFastNoop`); only later warm
      # builds take the fast no-op shortcut. Prime that once, before the
      # unrelated input goes stale, so the build under test is the shortcut.
      let primed = runBuild(graph([selectedAction]), config)
      check primed.results.len == 1
      check primed.results[0].status in {asCacheHit, asUpToDate}
      check not primed.results[0].launched
      fixtureWrite(staleInput, "stale input after\n")

      let buildResult = runBuild(graph([selectedAction]), config)
      check buildResult.results.len == 1
      check buildResult.results[0].status in {asCacheHit, asUpToDate}
      check not buildResult.results[0].launched
      check buildResult.hasMetric("repro fast noop scan")
      check not buildResult.hasMetric("repro scheduler initialize")

    test "inline RunQuota queued leases do not block scheduler completion":
      let repoRoot = getCurrentDir()
      let tempRoot = createTempDir("repro-inline-rq-queued", "")
      defer: removeDir(tempRoot)

      var daemon = ensureRunQuotaDaemon(repoRoot, tempRoot, cpuMilli = "1000")
      defer:
        daemon.process.terminate()
        discard daemon.process.waitForExit()
        daemon.process.close()
        if pathExists(daemon.socket):
          removeFile(daemon.socket)

      let app = getAppFilename()
      let workRoot = tempRoot / "work"
      let cacheRoot = tempRoot / ".repro-cache"
      createDir(workRoot)

      let buildResult = runBuild(graph([
        action("inline-a", [app, "fixture-action", "pool", "0",
          tempRoot / "inline-log", workRoot / "inline" / "a.txt"],
          cwd = workRoot, outputs = ["inline/a.txt"], cpuMilli = 1000'u32,
          commandStatsId = "inline-a",
          governingLockIdentity = lockIdentityOutsideSolvedGraph()),
        action("inline-b", [app, "fixture-action", "pool", "1",
          tempRoot / "inline-log", workRoot / "inline" / "b.txt"],
          cwd = workRoot, outputs = ["inline/b.txt"], cpuMilli = 1000'u32,
          commandStatsId = "inline-b",
          governingLockIdentity = lockIdentityOutsideSolvedGraph())
      ]), BuildEngineConfig(
        cacheRoot: cacheRoot,
        runQuotaCliPath: app,
        monitorCliPath: monitorTools(repoRoot).monitorCliPath,
        monitorCliArgs: monitorTools(repoRoot).monitorCliArgs,
        maxParallelism: 2'u32,
        stdoutLimit: 256 * 1024,
        stderrLimit: 256 * 1024,
        inlineRunQuota: true))

      proc byId(id: string): ActionResult =
        for item in buildResult.results:
          if item.id == id:
            return item
        raise newException(ValueError, "missing result " & id)

      check byId("inline-a").status == asSucceeded
      check byId("inline-b").status == asSucceeded
      check maxPoolConcurrency(tempRoot, "inline-log", 2) == 1
      var sawQueued = false
      var sawGrantedLaunch = false
      for event in buildResult.trace:
        if event.event == "queued":
          sawQueued = true
        if event.event == "launched" and event.detail == "runquota-grant":
          sawGrantedLaunch = true
      check sawQueued
      check sawGrantedLaunch

    test "runBuild infers declared output to input dependencies before scheduling":
      let repoRoot = getCurrentDir()
      let tempRoot = createTempDir("repro-m46-api-inferred-deps", "")
      defer: removeDir(tempRoot)

      var daemon = ensureRunQuotaDaemon(repoRoot, tempRoot)
      defer:
        daemon.process.terminate()
        discard daemon.process.waitForExit()
        daemon.process.close()
        if pathExists(daemon.socket):
          removeFile(daemon.socket)

      let app = getAppFilename()
      let workRoot = tempRoot / "work"
      let cacheRoot = tempRoot / ".repro-cache"
      createDir(workRoot)
      let inputPath = workRoot / "src" / "input.txt"
      let generatedPath = workRoot / "gen" / "generated.txt"
      let finalPath = workRoot / "dist" / "final.txt"
      fixtureWrite(inputPath, "api inferred deps\n")

      let buildResult = runBuild(graph([
        action("produce", [app, "fixture-action", "copy", "producer",
          inputPath, generatedPath], cwd = workRoot, inputs = [inputPath],
          outputs = ["gen/generated.txt"], commandStatsId = "m46-api-produce",
          governingLockIdentity = lockIdentityOutsideSolvedGraph()),
        action("consume", [app, "fixture-action", "copy", "consumer",
          generatedPath, finalPath], cwd = workRoot,
          inputs = ["gen/generated.txt"], outputs = ["dist/final.txt"],
          commandStatsId = "m46-api-consume",
          governingLockIdentity = lockIdentityOutsideSolvedGraph())
      ]), BuildEngineConfig(
        cacheRoot: cacheRoot,
        runQuotaCliPath: app,
        monitorCliPath: monitorTools(repoRoot).monitorCliPath,
        monitorCliArgs: monitorTools(repoRoot).monitorCliArgs,
        maxParallelism: 2'u32,
        stdoutLimit: 256 * 1024,
        stderrLimit: 256 * 1024))

      proc byId(id: string): ActionResult =
        for item in buildResult.results:
          if item.id == id:
            return item
        raise newException(ValueError, "missing result " & id)

      proc launchedIndex(id: string): int =
        for i, event in buildResult.trace:
          if event.actionId == id and event.event == "launched":
            return i
        -1

      check byId("produce").status == asSucceeded
      check byId("consume").status == asSucceeded
      check readFile(finalPath).contains("producer:api inferred deps")
      check launchedIndex("produce") >= 0
      check launchedIndex("consume") > launchedIndex("produce")

    test "runBuild applies dynamic graph fragments before launching dependent actions":
      let repoRoot = getCurrentDir()
      let tempRoot = createTempDir("repro-m6-api-dyndep", "")
      defer: removeDir(tempRoot)

      var daemon = ensureRunQuotaDaemon(repoRoot, tempRoot)
      defer:
        daemon.process.terminate()
        discard daemon.process.waitForExit()
        daemon.process.close()
        if pathExists(daemon.socket):
          removeFile(daemon.socket)

      let app = getAppFilename()
      let workRoot = tempRoot / "work"
      let cacheRoot = tempRoot / ".repro-cache"
      createDir(workRoot)
      let fragmentPath = workRoot / "deps" / "graph.rbdyn"
      let providerOutput = workRoot / "provider" / "out.txt"
      let consumerOutput = workRoot / "consumer" / "out.txt"
      fixtureWrite(fragmentPath,
        "repro-dynamic-graph-v1\n" &
        "dep\tconsumer\tprovider\n")

      let buildResult = runBuild(graph([
        action("consumer", [app, "fixture-action", "copy", "consumer",
          providerOutput, consumerOutput], cwd = workRoot,
          outputs = ["consumer/out.txt"], dynamicDepsFile = "deps/graph.rbdyn",
          commandStatsId = "m6-dyndep-consumer",
          governingLockIdentity = lockIdentityOutsideSolvedGraph()),
        action("provider", [app, "fixture-action", "wide", "provider",
          providerOutput], cwd = workRoot, outputs = ["provider/out.txt"],
          commandStatsId = "m6-dyndep-provider",
          governingLockIdentity = lockIdentityOutsideSolvedGraph())
      ]), BuildEngineConfig(
        cacheRoot: cacheRoot,
        runQuotaCliPath: app,
        monitorCliPath: monitorTools(repoRoot).monitorCliPath,
        monitorCliArgs: monitorTools(repoRoot).monitorCliArgs,
        maxParallelism: 2'u32,
        stdoutLimit: 256 * 1024,
        stderrLimit: 256 * 1024))

      proc byId(id: string): ActionResult =
        for item in buildResult.results:
          if item.id == id:
            return item
        raise newException(ValueError, "missing result " & id)

      proc traceIndex(id, event: string): int =
        for i, item in buildResult.trace:
          if item.actionId == id and item.event == event:
            return i
        -1

      check byId("provider").status == asSucceeded
      check byId("consumer").status == asSucceeded
      check readFile(consumerOutput).contains("wide provider")
      check traceIndex("consumer", "dynamic-deps") >= 0
      check traceIndex("provider", "launched") >= 0
      check traceIndex("consumer", "launched") > traceIndex("provider", "asSucceeded")

    test "runBuild fails closed for malformed dynamic graph fragments":
      let tempRoot = createTempDir("repro-m6-api-dyndep-bad", "")
      defer: removeDir(tempRoot)

      let app = getAppFilename()
      let workRoot = tempRoot / "work"
      let cacheRoot = tempRoot / ".repro-cache"
      createDir(workRoot)
      let outputPath = workRoot / "out.txt"
      fixtureWrite(workRoot / "deps" / "bad.rbdyn", "not-a-dynamic-fragment\n")

      expect BuildEngineError:
        discard runBuild(graph([
          action("consumer", [app, "fixture-action", "wide", "bad", outputPath],
            cwd = workRoot, outputs = ["out.txt"],
            dynamicDepsFile = "deps/bad.rbdyn",
            commandStatsId = "m6-dyndep-bad",
            governingLockIdentity = lockIdentityOutsideSolvedGraph())
        ]), BuildEngineConfig(
          cacheRoot: cacheRoot,
          runQuotaCliPath: app,
          maxParallelism: 1'u32,
          stdoutLimit: 256 * 1024,
          stderrLimit: 256 * 1024))
      check not fileExists(outputPath)

    test "M25: engine materialises action-create dyndep records into the running graph":
      # Standalone dyndep ingest scenario. ``producer`` writes a .rbdyn that
      # carries one ``create-action`` record (``synth-copy``) plus a ``dep``
      # edge wiring the consumer onto the new action. The engine must:
      #   1. parse the create-action JSON,
      #   2. materialise ``synth-copy`` into the graph,
      #   3. schedule ``synth-copy`` so its output exists before the
      #      consumer launches,
      #   4. surface ``synth-copy``'s result in ``buildResult.results``.
      let repoRoot = getCurrentDir()
      let tempRoot = createTempDir("repro-m25-action-create", "")
      defer: removeDir(tempRoot)

      let app = getAppFilename()
      let workRoot = tempRoot / "work"
      let cacheRoot = tempRoot / ".repro-cache"
      createDir(workRoot)
      let synthInput = workRoot / "src" / "synth.txt"
      let synthOutput = workRoot / "build" / "synth.copy.txt"
      let consumerOutput = workRoot / "build" / "consumer.txt"
      let fragmentPath = workRoot / "build" / "consumer.rbdyn"
      fixtureWrite(synthInput, "m25 synth payload\n")

      # The dyndep-emitter ``producer`` writes a fragment shaped like:
      #   repro-dynamic-graph-v1
      #   create-action\t{"id":"synth-copy", "argv":[...], "outputs":[...]}
      #   dep\tconsumer\tsynth-copy
      let createJson = $(%*{
        "id": "synth-copy",
        "argv": [app, "fixture-action", "copy", "synth", synthInput,
          synthOutput],
        "cwd": workRoot,
        "inputs": [synthInput],
        "outputs": ["build/synth.copy.txt"],
        "commandStatsId": "m25-synth-copy"
      })
      let fragmentSource = workRoot / "stage" / "consumer.rbdyn.src"
      fixtureWrite(fragmentSource,
        "repro-dynamic-graph-v1\n" &
        "create-action\t" & createJson & "\n" &
        "dep\tconsumer\tsynth-copy\n")

      let buildResult = runBuild(graph([
        action("producer", [app, "fixture-action", "emit-dyndep",
          fragmentPath, fragmentSource],
          cwd = workRoot, outputs = ["build/consumer.rbdyn"],
          commandStatsId = "m25-producer",
          governingLockIdentity = lockIdentityOutsideSolvedGraph()),
        action("consumer", [app, "fixture-action", "copy", "consumer",
          synthOutput, consumerOutput],
          cwd = workRoot, deps = ["producer"],
          outputs = ["build/consumer.txt"],
          dynamicDepsFile = "build/consumer.rbdyn",
          commandStatsId = "m25-consumer",
          governingLockIdentity = lockIdentityOutsideSolvedGraph())
      ]), BuildEngineConfig(
        cacheRoot: cacheRoot,
        runQuotaCliPath: app,
        monitorCliPath: monitorTools(repoRoot).monitorCliPath,
        monitorCliArgs: monitorTools(repoRoot).monitorCliArgs,
        maxParallelism: 2'u32,
        stdoutLimit: 256 * 1024,
        stderrLimit: 256 * 1024,
        bypassRunQuota: true))

      proc byId(id: string): ActionResult =
        for item in buildResult.results:
          if item.id == id:
            return item
        raise newException(ValueError, "missing result " & id)

      proc traceIndex(id, event: string): int =
        for i, item in buildResult.trace:
          if item.actionId == id and item.event == event:
            return i
        -1

      check byId("producer").status == asSucceeded
      check byId("synth-copy").status == asSucceeded
      check byId("consumer").status == asSucceeded
      check fileExists(synthOutput)
      check fileExists(consumerOutput)
      check readFile(synthOutput).contains("synth:m25 synth payload")
      check readFile(consumerOutput).contains("consumer:synth:m25 synth payload")

      # action-create trace event attributes the materialisation back to
      # the producer of the .rbdyn record.
      let createIdx = traceIndex("synth-copy", "action-create")
      check createIdx >= 0
      check buildResult.trace[createIdx].detail == "producer=consumer"

      # Scheduling order: synth-copy must succeed BEFORE consumer launches.
      check traceIndex("synth-copy", "asSucceeded") >= 0
      check traceIndex("consumer", "launched") >
        traceIndex("synth-copy", "asSucceeded")

    test "M25: engine rejects action-create records that reference unknown deps":
      let tempRoot = createTempDir("repro-m25-action-create-bad-dep", "")
      defer: removeDir(tempRoot)

      let app = getAppFilename()
      let workRoot = tempRoot / "work"
      let cacheRoot = tempRoot / ".repro-cache"
      createDir(workRoot)
      let consumerOutput = workRoot / "build" / "consumer.txt"
      let fragmentPath = workRoot / "build" / "consumer.rbdyn"
      # The created action declares a dep on ``ghost`` which is absent from
      # the static graph AND not produced by any earlier ``create-action``
      # record in the same fragment. The engine must reject the entire
      # dyndep ingest as a closed-loop validation failure.
      let createJson = $(%*{
        "id": "orphan",
        "argv": [app, "fixture-action", "wide", "orphan",
          workRoot / "build" / "orphan.txt"],
        "cwd": workRoot,
        "outputs": ["build/orphan.txt"],
        "deps": ["ghost"],
        "commandStatsId": "m25-orphan"
      })
      fixtureWrite(fragmentPath,
        "repro-dynamic-graph-v1\n" &
        "create-action\t" & createJson & "\n")

      expect BuildEngineError:
        discard runBuild(graph([
          action("consumer", [app, "fixture-action", "wide", "consumer",
            consumerOutput], cwd = workRoot, outputs = ["build/consumer.txt"],
            dynamicDepsFile = "build/consumer.rbdyn",
            commandStatsId = "m25-bad-dep-consumer",
            governingLockIdentity = lockIdentityOutsideSolvedGraph())
        ]), BuildEngineConfig(
          cacheRoot: cacheRoot,
          runQuotaCliPath: app,
          maxParallelism: 1'u32,
          stdoutLimit: 256 * 1024,
          stderrLimit: 256 * 1024,
          bypassRunQuota: true))
      check not fileExists(consumerOutput)

    test "M25: engine rejects action-create records that duplicate an existing action id":
      let tempRoot = createTempDir("repro-m25-action-create-dup", "")
      defer: removeDir(tempRoot)

      let app = getAppFilename()
      let workRoot = tempRoot / "work"
      let cacheRoot = tempRoot / ".repro-cache"
      createDir(workRoot)
      let consumerOutput = workRoot / "build" / "consumer.txt"
      let fragmentPath = workRoot / "build" / "consumer.rbdyn"
      # The create-action record uses ``consumer`` as its id — which is
      # already present in the static graph. Duplicate-id ingest must
      # raise BuildEngineError and leave the consumer unscheduled.
      let createJson = $(%*{
        "id": "consumer",
        "argv": [app, "fixture-action", "wide", "dup",
          workRoot / "build" / "dup.txt"],
        "cwd": workRoot,
        "outputs": ["build/dup.txt"],
        "commandStatsId": "m25-dup"
      })
      fixtureWrite(fragmentPath,
        "repro-dynamic-graph-v1\n" &
        "create-action\t" & createJson & "\n")

      expect BuildEngineError:
        discard runBuild(graph([
          action("consumer", [app, "fixture-action", "wide", "consumer",
            consumerOutput], cwd = workRoot, outputs = ["build/consumer.txt"],
            dynamicDepsFile = "build/consumer.rbdyn",
            commandStatsId = "m25-dup-consumer",
            governingLockIdentity = lockIdentityOutsideSolvedGraph())
        ]), BuildEngineConfig(
          cacheRoot: cacheRoot,
          runQuotaCliPath: app,
          maxParallelism: 1'u32,
          stdoutLimit: 256 * 1024,
          stderrLimit: 256 * 1024,
          bypassRunQuota: true))
      check not fileExists(consumerOutput)

    test "M25: malformed action-create JSON payload fails closed":
      let tempRoot = createTempDir("repro-m25-action-create-bad-json", "")
      defer: removeDir(tempRoot)

      let app = getAppFilename()
      let workRoot = tempRoot / "work"
      let cacheRoot = tempRoot / ".repro-cache"
      createDir(workRoot)
      let consumerOutput = workRoot / "build" / "consumer.txt"
      let fragmentPath = workRoot / "build" / "consumer.rbdyn"
      fixtureWrite(fragmentPath,
        "repro-dynamic-graph-v1\n" &
        "create-action\tthis is not json\n")

      expect BuildEngineError:
        discard runBuild(graph([
          action("consumer", [app, "fixture-action", "wide", "consumer",
            consumerOutput], cwd = workRoot, outputs = ["build/consumer.txt"],
            dynamicDepsFile = "build/consumer.rbdyn",
            commandStatsId = "m25-bad-json-consumer",
            governingLockIdentity = lockIdentityOutsideSolvedGraph())
        ]), BuildEngineConfig(
          cacheRoot: cacheRoot,
          runQuotaCliPath: app,
          maxParallelism: 1'u32,
          stdoutLimit: 256 * 1024,
          stderrLimit: 256 * 1024,
          bypassRunQuota: true))
      check not fileExists(consumerOutput)

    test "M25: two action-create records with a dep edge between them schedule in order":
      # Validates the "second action references the first" path: one .rbdyn
      # creates two new actions A and B and declares B depends on A. The
      # scheduler must materialise both, run A before B, then run the
      # consumer (which depends on B via a dep edge in the same fragment).
      let repoRoot = getCurrentDir()
      let tempRoot = createTempDir("repro-m25-two-create", "")
      defer: removeDir(tempRoot)

      let app = getAppFilename()
      let workRoot = tempRoot / "work"
      let cacheRoot = tempRoot / ".repro-cache"
      createDir(workRoot)
      let stageA = workRoot / "build" / "a.txt"
      let stageB = workRoot / "build" / "b.txt"
      let consumerOutput = workRoot / "build" / "consumer.txt"
      let fragmentPath = workRoot / "build" / "consumer.rbdyn"
      let inputPath = workRoot / "src" / "in.txt"
      fixtureWrite(inputPath, "two-create input\n")

      let createA = $(%*{
        "id": "stage-a",
        "argv": [app, "fixture-action", "copy", "a", inputPath, stageA],
        "cwd": workRoot,
        "outputs": ["build/a.txt"],
        "commandStatsId": "m25-stage-a"
      })
      let createB = $(%*{
        "id": "stage-b",
        "argv": [app, "fixture-action", "copy", "b", stageA, stageB],
        "cwd": workRoot,
        "deps": ["stage-a"],
        "outputs": ["build/b.txt"],
        "commandStatsId": "m25-stage-b"
      })
      fixtureWrite(fragmentPath,
        "repro-dynamic-graph-v1\n" &
        "create-action\t" & createA & "\n" &
        "create-action\t" & createB & "\n" &
        "dep\tconsumer\tstage-b\n")

      let buildResult = runBuild(graph([
        action("consumer", [app, "fixture-action", "copy", "consumer",
          stageB, consumerOutput], cwd = workRoot,
          outputs = ["build/consumer.txt"],
          dynamicDepsFile = "build/consumer.rbdyn",
          commandStatsId = "m25-two-create-consumer",
          governingLockIdentity = lockIdentityOutsideSolvedGraph())
      ]), BuildEngineConfig(
        cacheRoot: cacheRoot,
        runQuotaCliPath: app,
        monitorCliPath: monitorTools(repoRoot).monitorCliPath,
        monitorCliArgs: monitorTools(repoRoot).monitorCliArgs,
        maxParallelism: 2'u32,
        stdoutLimit: 256 * 1024,
        stderrLimit: 256 * 1024,
        bypassRunQuota: true))

      proc byId(id: string): ActionResult =
        for item in buildResult.results:
          if item.id == id:
            return item
        raise newException(ValueError, "missing result " & id)

      proc traceIndex(id, event: string): int =
        for i, item in buildResult.trace:
          if item.actionId == id and item.event == event:
            return i
        -1

      check byId("stage-a").status == asSucceeded
      check byId("stage-b").status == asSucceeded
      check byId("consumer").status == asSucceeded
      check readFile(stageA).contains("a:two-create input")
      check readFile(stageB).contains("b:a:two-create input")
      check readFile(consumerOutput).contains("consumer:b:a:two-create input")

      # Ordering: stage-a → stage-b → consumer.
      check traceIndex("stage-b", "launched") >
        traceIndex("stage-a", "asSucceeded")
      check traceIndex("consumer", "launched") >
        traceIndex("stage-b", "asSucceeded")

    test "cache hit skips CAS verification only when outputs are present":
      let repoRoot = getCurrentDir()
      let tempRoot = createTempDir("repro-cache-hit-present-output", "")
      defer: removeDir(tempRoot)

      let app = getAppFilename()
      let workRoot = tempRoot / "work"
      let cacheRoot = tempRoot / ".repro-cache"
      createDir(workRoot)
      let inputPath = workRoot / "src" / "input.txt"
      let presentOutputPath = workRoot / "out" / "present.txt"
      let presentMarkerPath = workRoot / "out" / "present-marker.txt"
      let missingOutputPath = workRoot / "out" / "missing.txt"
      let missingMarkerPath = workRoot / "out" / "missing-marker.txt"
      fixtureWrite(inputPath, "cache input\n")

      let presentCacheAction = action("cache-present-output",
        [app, "fixture-action", "copy", "seed", inputPath, presentOutputPath],
        cwd = workRoot, inputs = [inputPath], outputs = ["out/present.txt"],
        cacheable = true, weakFingerprint = weak("cache-present-output"),
        commandStatsId = "cache-present-output",
        governingLockIdentity = lockIdentityOutsideSolvedGraph())
      var presentRestoreOnlyAction = action("cache-present-output",
        [app, "fixture-action", "cache-should-not-run", presentMarkerPath,
          presentOutputPath],
        cwd = workRoot, inputs = [inputPath], outputs = ["out/present.txt"],
        cacheable = true, weakFingerprint = weak("cache-present-output"),
        commandStatsId = "cache-present-output",
        governingLockIdentity = lockIdentityOutsideSolvedGraph())
      let missingCacheAction = action("cache-missing-output",
        [app, "fixture-action", "copy", "seed", inputPath, missingOutputPath],
        cwd = workRoot, inputs = [inputPath], outputs = ["out/missing.txt"],
        cacheable = true, weakFingerprint = weak("cache-missing-output"),
        commandStatsId = "cache-missing-output",
        governingLockIdentity = lockIdentityOutsideSolvedGraph())
      var missingRestoreOnlyAction = action("cache-missing-output",
        [app, "fixture-action", "cache-should-not-run", missingMarkerPath,
          missingOutputPath],
        cwd = workRoot, inputs = [inputPath], outputs = ["out/missing.txt"],
        cacheable = true, weakFingerprint = weak("cache-missing-output"),
        commandStatsId = "cache-missing-output",
        governingLockIdentity = lockIdentityOutsideSolvedGraph())

      # Each restore-only action stands for a WARM run of its cache action:
      # a command that must not run, because the record the cold run wrote is
      # served instead. Its argv differs (it would write a marker and a wrong
      # output), and `action()` keys the argv and cwd itself (reprobuild-pm
      # Caching-Architecture.md §"BuildXL-Inspired Fingerprinting", rider of
      # 2026-11-16), so the same caller fingerprint no longer gives the two
      # one key: left alone, every warm run below asks under a key nothing
      # was published under, misses, and launches. Sharing the record is this
      # case's premise, not its subject, so the key is set here directly.
      # The premise itself, checked before it is overridden, so a constructor
      # that stops keying argv does not leave the assignments below as dead
      # weight nobody can explain.
      check presentRestoreOnlyAction.weakFingerprint !=
        presentCacheAction.weakFingerprint
      check missingRestoreOnlyAction.weakFingerprint !=
        missingCacheAction.weakFingerprint
      presentRestoreOnlyAction.weakFingerprint =
        presentCacheAction.weakFingerprint
      missingRestoreOnlyAction.weakFingerprint =
        missingCacheAction.weakFingerprint

      proc runOne(buildAction: BuildAction): ActionResult =
        let buildResult = runBuild(graph([buildAction]), BuildEngineConfig(
          cacheRoot: cacheRoot,
          runQuotaCliPath: app,
          monitorCliPath: monitorTools(repoRoot).monitorCliPath,
          monitorCliArgs: monitorTools(repoRoot).monitorCliArgs,
          maxParallelism: 1'u32,
          stdoutLimit: 256 * 1024,
          stderrLimit: 256 * 1024,
          rebuildMissingOutputsOnCacheHit: true,
          bypassRunQuota: true))
        check buildResult.results.len == 1
        buildResult.results[0]

      let cold = runOne(presentCacheAction)
      check cold.status == asSucceeded
      check readFile(presentOutputPath) == "seed:cache input\n"
      var actionCache = openActionCache(cacheRoot / "action-cache")
      var cas = openStore(cacheRoot)
      # Inspect the cache under the fingerprint the engine PUBLISHED under —
      # `BuildAction.weakFingerprint`, which `action()` derives from the text
      # below by mixing in the governing lock identity. Asking under the raw
      # text reports `aclMissNoRecord` for a record that is present and sound.
      let publishedKey = presentCacheAction.weakFingerprint
      # The engine also records the ENVIRONMENT the action was observed to
      # read, and revalidates it through the edge's own resolver. A lookup
      # that omits the resolver reports every recorded variable as changed
      # ("no environment resolver"), so this probe has to ask the same way
      # `runBuild` does or it cannot see the record the engine just wrote.
      let publishedEnv = presentCacheAction.actionEnvResolver()
      let seededLookup = actionCache.lookupActionResult(cas,
        publishedKey, ffpTimestamp, envResolver = publishedEnv,
        outputRoot = workRoot)
      check seededLookup.status == aclHit
      check actionCache.lookupActionResult(cas, publishedKey,
        ffpChecksum, envResolver = publishedEnv,
        outputRoot = workRoot).status == aclMissNoRecord
      let casObject = cas.blobPath(seededLookup.record.outputs[0].blob.digest)

      # ARM 1 — the declared output is present AND still the one the record
      # describes. Deleting the CAS object first is what makes this arm mean
      # something: an in-place hit must not need the payload, so a lookup that
      # reached for the CAS would fail here instead of returning a hit.
      let presentContent = readFile(presentOutputPath)
      let presentMtime = getFileInfo(presentOutputPath).lastWriteTime
      removeIfExists(casObject)

      let warmPresent = runOne(presentRestoreOnlyAction)
      check warmPresent.status in {asCacheHit, asUpToDate}
      check warmPresent.cacheDecision == cdHit
      check not warmPresent.launched
      check not fileExists(presentMarkerPath)
      check readFile(presentOutputPath) == presentContent
      check getFileInfo(presentOutputPath).lastWriteTime == presentMtime

      # ARM 2 — the declared output is present but is NO LONGER the one the
      # record describes. Incremental-Invalidation.md §"Minimum check set"
      # step 3.3: "declared outputs must already exist and match the recorded
      # output metadata", and "'Match the recorded output metadata' is a
      # comparison, not an existence probe". The 2026-08-22 amendment
      # §"Output change time is the tamper-evident field" added that sentence
      # after a review "found that the in-place reuse paths validated outputs
      # by existence only" — a locally rewritten artifact restored to its old
      # mtime is precisely the case it names, and the kernel-maintained inode
      # change time is what still catches it. So this must NOT be served.
      let tamperedContent = "local present output\n"
      writeFile(presentOutputPath, tamperedContent)
      setLastModificationTime(presentOutputPath, presentMtime)

      let warmTampered = runOne(presentRestoreOnlyAction)
      check warmTampered.cacheDecision != cdHit
      check warmTampered.launched
      check fileExists(presentMarkerPath)
      check readFile(presentOutputPath) != tamperedContent
      removeIfExists(presentMarkerPath)

      fixtureWrite(inputPath, "changed cache input\n")
      let warmChangedInput = runOne(presentRestoreOnlyAction)
      check warmChangedInput.status == asSucceeded
      check warmChangedInput.cacheDecision == cdMiss
      check warmChangedInput.launched
      check fileExists(presentMarkerPath)
      check readFile(presentOutputPath) == "bad uncached output\n"

      let coldMissing = runOne(missingCacheAction)
      check coldMissing.status == asSucceeded
      check readFile(missingOutputPath) == "seed:changed cache input\n"
      # ARM 4 -- the declared output is MISSING and the record's payload is
      # in the local CAS. Owner decision 2026-11-03 (Incremental-Invalidation
      # .md, "Minimum check set" step 3.3): a payload-backed record whose
      # inputs match is RESTORED from the CAS, not re-run. So the hit is
      # served, the restore-only command never launches (no marker), and the
      # output comes back with the bytes the record describes -- not the
      # restore-only command's "bad uncached output".
      removeFile(missingOutputPath)
      let warmMissing = runOne(missingRestoreOnlyAction)
      check warmMissing.status == asCacheHit
      check warmMissing.cacheDecision == cdHit
      check not warmMissing.launched
      check not fileExists(missingMarkerPath)
      check readFile(missingOutputPath) == "seed:changed cache input\n"

    test "runBuild honors explicit checksum action-cache policy":
      let tempRoot = createTempDir("repro-cache-explicit-checksum", "")
      defer: removeDir(tempRoot)

      let app = getAppFilename()
      let workRoot = tempRoot / "work"
      let cacheRoot = tempRoot / ".repro-cache"
      createDir(workRoot)
      let inputPath = workRoot / "src" / "input.txt"
      let outputPath = workRoot / "out" / "cached.txt"
      let markerPath = workRoot / "out" / "marker.txt"
      fixtureWrite(inputPath, "checksum input\n")
      fixtureWrite(outputPath, "checksum cached output\n")

      # Seed under the edge's OWN fingerprint, not under the text it was
      # derived from — see `prepopulateCache` for why the two differ.
      let checksumAction = action("explicit-checksum",
        [app, "fixture-action", "cache-should-not-run", markerPath, outputPath],
        cwd = workRoot, inputs = [inputPath], outputs = ["out/cached.txt"],
        cacheable = true, weakFingerprint = weak("explicit-checksum"),
        actionCachePolicy = ffpChecksum,
        commandStatsId = "explicit-checksum",
        governingLockIdentity = lockIdentityOutsideSolvedGraph())

      var cas = openStore(cacheRoot)
      var actionCache = openActionCache(cacheRoot / "action-cache")
      discard actionCache.recordActionResult(cas,
        checksumAction.weakFingerprint,
        ffpChecksum, [inputPath], ["out/cached.txt"], workRoot)
      removeFile(outputPath)

      let buildResult = runBuild(graph([checksumAction]), BuildEngineConfig(
        cacheRoot: cacheRoot,
        runQuotaCliPath: app,
        maxParallelism: 1'u32,
        stdoutLimit: 256 * 1024,
        stderrLimit: 256 * 1024,
        bypassRunQuota: true))

      check buildResult.results.len == 1
      check buildResult.results[0].status in {asCacheHit, asUpToDate}
      check buildResult.results[0].cacheDecision == cdHit
      check not buildResult.results[0].launched
      check not fileExists(markerPath)
      check readFile(outputPath) == "checksum cached output\n"
      check actionCache.lookupActionResult(cas,
        checksumAction.weakFingerprint,
        ffpHybrid).status == aclMissNoRecord

    test "normalized API schedules ready queue with RunQuota, cache, pools, failure, and evidence":
      let repoRoot = getCurrentDir()
      let tempRoot = createTempDir("repro-m12-build-engine", "")
      defer: removeDir(tempRoot)

      var daemon = ensureRunQuotaDaemon(repoRoot, tempRoot)
      defer:
        daemon.process.terminate()
        discard daemon.process.waitForExit()
        daemon.process.close()
        if pathExists(daemon.socket):
          removeFile(daemon.socket)

      let app = getAppFilename()
      let workRoot = tempRoot / "work"
      let cacheRoot = tempRoot / ".repro-cache"
      createDir(workRoot)

      let srcA = workRoot / "src-a.txt"
      let srcB = workRoot / "src-b.txt"
      let depInputA = workRoot / "dep-a.h"
      let depInputB = workRoot / "dep-b.h"
      let monitorInput = workRoot / "monitor-input.txt"
      fixtureWrite(srcA, "alpha\n")
      fixtureWrite(srcB, "bravo\n")
      fixtureWrite(depInputA, "dep a\n")
      fixtureWrite(depInputB, "dep b\n")
      fixtureWrite(monitorInput, "monitor input\n")

      let cacheMarker = workRoot / "cache" / "marker.txt"
      let cacheOutput = workRoot / "cache" / "out.txt"
      # Build the edge FIRST so the seeded record is keyed on the fingerprint
      # the engine will actually look up. See `prepopulateCache`.
      let cacheHitAction = action("cache-hit",
        [app, "fixture-action", "cache-should-not-run",
          cacheMarker, cacheOutput], cwd = workRoot,
        inputs = [workRoot / "cache" / "input.txt"],
        outputs = ["cache/out.txt"], cacheable = true,
        weakFingerprint = weak("cache-hit"),
        commandStatsId = "cache-hit",
        governingLockIdentity = lockIdentityOutsideSolvedGraph())
      prepopulateCache(cacheRoot, workRoot, cacheMarker, cacheOutput,
        cacheHitAction.weakFingerprint)

      var actions: seq[BuildAction] = @[]
      actions.add action("diamond-left", [app, "fixture-action", "copy", "left", srcA,
        workRoot / "diamond" / "left.txt"], cwd = workRoot, inputs = [srcA],
        outputs = ["diamond/left.txt"], commandStatsId = "diamond-left",
        governingLockIdentity = lockIdentityOutsideSolvedGraph())
      actions.add action("diamond-right", [app, "fixture-action", "copy", "right", srcB,
        workRoot / "diamond" / "right.txt"], cwd = workRoot, inputs = [srcB],
        outputs = ["diamond/right.txt"], commandStatsId = "diamond-right",
        governingLockIdentity = lockIdentityOutsideSolvedGraph())
      actions.add action("diamond-join", [app, "fixture-action", "copy", "join",
        workRoot / "diamond" / "left.txt", workRoot / "diamond" / "joined.txt"],
        cwd = workRoot, deps = ["diamond-left", "diamond-right"],
        inputs = [workRoot / "diamond" / "left.txt", workRoot / "diamond" / "right.txt"],
        outputs = ["diamond/joined.txt"], commandStatsId = "diamond-join",
        governingLockIdentity = lockIdentityOutsideSolvedGraph())

      for i in 0 ..< 64:
        actions.add action("wide-" & $i, [app, "fixture-action", "wide", $i,
          workRoot / "wide" / ($i & ".txt")], cwd = workRoot,
          outputs = ["wide/" & $i & ".txt"], commandStatsId = "wide-" & $i,
          governingLockIdentity = lockIdentityOutsideSolvedGraph())

      for i in 0 ..< 8:
        actions.add action("link-" & $i, [app, "fixture-action", "pool", $i,
          tempRoot / "link-log", workRoot / "link" / ($i & ".txt")], cwd = workRoot,
          outputs = ["link/" & $i & ".txt"], pool = "link", poolUnits = 1'u32,
          commandStatsId = "link-" & $i,
          governingLockIdentity = lockIdentityOutsideSolvedGraph())

      actions.add cacheHitAction
      actions.add action("cache-dependent", [app, "fixture-action", "copy", "cache-dep",
        cacheOutput, workRoot / "cache" / "dependent.txt"], cwd = workRoot,
        deps = ["cache-hit"], inputs = [cacheOutput], outputs = ["cache/dependent.txt"],
        commandStatsId = "cache-dependent",
        governingLockIdentity = lockIdentityOutsideSolvedGraph())

      actions.add action("will-fail", [app, "fixture-action", "fail",
        workRoot / "failure" / "ran.txt"], cwd = workRoot,
        outputs = ["failure/failed.txt"], commandStatsId = "will-fail",
        governingLockIdentity = lockIdentityOutsideSolvedGraph())
      actions.add action("blocked-child", [app, "fixture-action", "copy", "blocked",
        workRoot / "failure" / "failed.txt", workRoot / "failure" / "blocked.txt"],
        cwd = workRoot, deps = ["will-fail"], outputs = ["failure/blocked.txt"],
        commandStatsId = "blocked-child",
        governingLockIdentity = lockIdentityOutsideSolvedGraph())

      # dgDeclaredOnly removal: the legacy ``depfile`` convenience field is
      # gone. Declare an explicit ``dgRecognizedFormat`` policy whose Make-format
      # ``.d`` report (the file the fixture's ``depfile`` mode emits) supplies
      # the parsed ``depfileInputs`` evidence asserted below.
      let depfilePath = workRoot / "deps" / "action.d"
      actions.add action("depfile-action", [app, "fixture-action", "depfile",
        depInputA, depInputB, workRoot / "deps" / "out.txt", depfilePath],
        cwd = workRoot, inputs = [depInputA], outputs = ["deps/out.txt"],
        dependencyPolicy = reportPolicy(dgRecognizedFormat, "deps/action.d"),
        commandStatsId = "depfile-action",
        governingLockIdentity = lockIdentityOutsideSolvedGraph())

      # dgDeclaredOnly removal: the legacy ``monitorDepfile`` field (which made
      # the engine read a hand-written iomon) is gone. Under the default
      # automatic-monitor policy the engine wraps this process in real
      # ``repro internal io monitor`` and records the syscalls the fixture
      # actually makes:
      # the read of ``monitorInput`` (monitorReads), the write of ``out.txt``
      # (monitorWrites) and the absent path-probe of ``monitorInput & ".missing"``
      # (monitorProbes) asserted below.
      actions.add action("monitor-action", [app, "fixture-action", "monitor",
        monitorInput, workRoot / "monitor" / "out.txt"],
        cwd = workRoot, inputs = [monitorInput], outputs = ["monitor/out.txt"],
        dependencyPolicy = automaticMonitorGatheringPolicy(),
        commandStatsId = "monitor-action",
        governingLockIdentity = lockIdentityOutsideSolvedGraph())

      let buildGraph = graph(actions, [pool("link", 2'u32)])
      let buildResult = runBuild(buildGraph, BuildEngineConfig(
        cacheRoot: cacheRoot,
        runQuotaCliPath: app,
        monitorCliPath: monitorTools(repoRoot).monitorCliPath,
        monitorCliArgs: monitorTools(repoRoot).monitorCliArgs,
        maxParallelism: 16'u32,
        stdoutLimit: 256 * 1024,
        stderrLimit: 256 * 1024))

      proc byId(id: string): ActionResult =
        for item in buildResult.results:
          if item.id == id:
            return item
        raise newException(ValueError, "missing result " & id)

      proc checkpointAction(id: string) =
        let item = byId(id)
        if item.status notin {asSucceeded, asCacheHit, asUpToDate, asBlocked}:
          checkpoint(id & " status=" & $item.status &
            " exit=" & $item.exitCode &
            " stdout=" & item.stdout &
            " stderr=" & item.stderr)

      for item in buildResult.results:
        if item.status == asFailed and item.id != "will-fail":
          checkpointAction(item.id)

      if byId("diamond-left").status != asSucceeded:
        checkpoint(byId("diamond-left").stdout)
      check byId("diamond-left").status == asSucceeded
      check byId("diamond-right").status == asSucceeded
      check byId("diamond-join").status == asSucceeded
      check fileExists(workRoot / "diamond" / "joined.txt")

      var wideSucceeded = 0
      for i in 0 ..< 64:
        if byId("wide-" & $i).status == asSucceeded:
          inc wideSucceeded
      check wideSucceeded == 64

      for i in 0 ..< 8:
        check byId("link-" & $i).status == asSucceeded
      check maxPoolConcurrency(tempRoot, "link-log", 8) <= 2

      check byId("cache-hit").status in {asCacheHit, asUpToDate}
      check byId("cache-hit").cacheDecision == cdHit
      check not byId("cache-hit").launched
      check readFile(cacheOutput) == "restored cached output\n"
      check not fileExists(cacheMarker)
      check byId("cache-dependent").status == asSucceeded
      check readFile(workRoot / "cache" / "dependent.txt").contains("restored cached output")

      check byId("will-fail").status == asFailed
      check byId("will-fail").launched
      check byId("blocked-child").status == asBlocked
      check byId("blocked-child").blockedBy == "will-fail"
      check not fileExists(workRoot / "failure" / "blocked.txt")

      let depResult = byId("depfile-action")
      check depResult.status == asSucceeded
      check depResult.evidence.depfileInputs.find(depInputA) >= 0
      check depResult.evidence.depfileInputs.find(depInputB) >= 0

      let monitorResult = byId("monitor-action")
      check monitorResult.status == asSucceeded
      check monitorResult.evidence.monitorReads.find(monitorInput) >= 0
      check monitorResult.evidence.monitorWrites.find(workRoot / "monitor" / "out.txt") >= 0
      check monitorResult.evidence.monitorProbes.find(monitorInput & ".missing") >= 0

      check buildResult.trace.len >= actions.len
      check buildResult.trace[0].seq == 1'u64
      let runquotaBin = resolveRunQuotaClient(repoRoot)
      let status = requireSuccess(q(runquotaBin) & " status", repoRoot)
      check status.contains("total_granted:")
      check status.contains("total_finished:")
      for item in buildResult.results:
        if item.launched:
          check item.runQuotaBackend.len > 0
