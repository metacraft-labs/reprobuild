## A shell edge joins a named pool, so a recipe can serialise its shell test
## runs with its typed ones.
##
## Every executable action carries a resource request that includes its
## POOL MEMBERSHIPS.
## Under RunQuota a named pool is part of the lease's resource vector; on the
## bypass path the engine gates it locally. Nothing exempts an action because
## the recipe wrote it as a shell line.
##
## THE DEFECT. ``sh.shell`` took no ``pool`` / ``poolUnits``, while
## ``buildAction`` and the typed edges built on it did. A recipe could put its
## typed test runs in a capacity-1 pool, but a test it could only write as a
## shell line (a ``node`` suite, a browser run behind ``just``, a nested
## ``repro build``) could not join that pool, and the scheduler started it
## while a pooled suite was running.
##
## WHAT THIS TEST ASSERTS, through the real ``repro build`` of a real recipe:
## a capacity-2 pool holds one ``buildAction`` edge that takes 1 unit and one
## ``shell`` edge that takes 2, so the two together (3 units) never fit, while
## either alone does. The shell edge's 2 units are what keep them apart: had
## it joined the pool with the default single unit, both would fit (2 units)
## and run at once, so the case checks ``poolUnits`` as well as ``pool``.
## Each edge records the wall-clock time it started and finished, around a
## sleep wide enough to overlap whenever the scheduler allows it.
##
##   * bypass path (``--no-runquota``): the two runs never overlap;
##   * RunQuota path (a real ``runquotad`` this test starts, the build
##     declaring the pool on its session): the two runs never overlap;
##   * NEGATIVE CONTROL: the same recipe with the shell edge outside the pool
##     DOES run the two at once on the bypass path. Without it the two cases
##     above could pass because this host or the scheduler happened to run
##     the edges one after the other.
##
## Falsifiable: drop ``pool = pool`` or ``poolUnits = poolUnits`` from
## ``sh.shell``'s call to ``recordToolInvocation`` and both pooled cases
## overlap like the control.
## Remove the parameters altogether (the state the issue records) and the
## pooled recipe does not compile, so its builds fail.
##
## MOCK POLICY -- NO MOCKS. The graph-built ``repro``, a real recipe compiled
## by its real provider, real ``sh`` / ``date`` / ``sleep`` from PATH
## (``--tool-provisioning=path``) and, for the RunQuota case, the real
## ``runquotad``.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[json, os, osproc, strutils, unittest]
import repro_runquota
import repro_test_support
import repro_test_support/process_fixtures
# ``skip(reason)`` on the stock std/unittest Windows builds the suite with.
import repro_test_support/reasoned_skip

proc repoRoot(): string =
  currentSourcePath().parentDir.parentDir.parentDir

let reproBin = getEnv("REPROBUILD_REPRO",
  repoRoot() / "build" / "bin" / addFileExt("repro", ExeExt))

const
  PoolName = "pool-probe-serial"
  # The pool holds 2 units; the typed edge takes 1 and the shell edge 2, so
  # only the shell edge's declared units keep the two from fitting together.
  PoolCapacity = 2
  TypedUnits = 1
  ShellUnits = 2
  # Wide enough that two unserialised runs overlap even when the second one
  # is started a few seconds late on a loaded host.
  SleepSeconds = 6

proc edgeScript(name: string): string =
  ## Record start and end times (nanoseconds since the epoch) around a sleep,
  ## into the edge's one declared output.
  "mkdir -p build && s=$(date +%s%N) && sleep " & $SleepSeconds &
    " && e=$(date +%s%N) && printf '%s %s\\n' \"$s\" \"$e\" > build/" &
    name & ".txt"

proc recipe(shellPooled: bool): string =
  ## One capacity-2 pool; a 1-unit ``buildAction`` edge in it; a 2-unit
  ## ``shell`` edge in it or (the negative control) outside it. Neither is cacheable: each build
  ## must run both.
  let shellPool =
    if shellPooled: ",\n      pool = \"" & PoolName & "\", poolUnits = " & $ShellUnits &
      "'u32"
    else: ""
  "import repro_project_dsl\n" &
  "import repro_dsl_stdlib/packages/sh\n\n" &
  "package poolProbe:\n" &
  "  defaultToolProvisioning \"path\"\n\n" &
  "  uses:\n" &
  "    \"sh\"\n    \"mkdir\"\n    \"date\"\n    \"sleep\"\n\n" &
  "  build:\n" &
  "    discard buildPool(\"" & PoolName & "\", " & $PoolCapacity &
    "'u32)\n" &
  "    let typed = buildAction(\"pool-probe.typed\",\n" &
  "      publicCliCall(\"sh\", \"sh\", \"\", \"sh.sh.call\", @[\n" &
  "        cliArg(\"command\", " & escape(edgeScript("typed")) &
  ", cpkFlag, 0, \"-c\")]),\n" &
  "      outputs = @[\"build/typed.txt\"],\n" &
  "      pool = \"" & PoolName & "\", poolUnits = " & $TypedUnits &
    "'u32,\n" &
  "      cacheable = false)\n" &
  "    let shelled = shell(\n" &
  "      command = " & escape(edgeScript("shell")) & ",\n" &
  "      actionId = \"pool-probe.shell\",\n" &
  "      extraOutputs = @[\"build/shell.txt\"],\n" &
  "      cacheable = false" & shellPool & ")\n" &
  "    discard target(\"typed\", typed)\n" &
  "    discard target(\"shelled\", shelled)\n"

# One scratch root per PROCESS, created on first use from inside a case and
# removed when the process that created it exits (see
# ``repro_test_support/process_fixtures``): the suite runner runs each case,
# and its ``--list-json`` probe, in a process of its own.
var scratchRoot = ""

proc scratch(): string =
  if scratchRoot.len == 0:
    let dir = getTempDir() /
      ("repro-shell-pool-" & $getCurrentProcessId())
    releaseDirAtProcessExit(dir)
    removeDir(dir)
    createDir(dir)
    scratchRoot = dir
  scratchRoot

proc project(name: string; shellPooled: bool): string =
  result = scratch() / name
  createDir(result)
  writeFile(result / "repro.nim", recipe(shellPooled))
  removeDir(result / "build")

type BuildRun = object
  exitCode: int
  output: string

proc runBuild(projectDir: string; extra: openArray[string]): BuildRun =
  ## One build of both targets. The engine's default frontier starts both
  ## at once (the negative control proves it on this host): only the pool
  ## can keep them apart.
  var args = @[reproBin, "build", "typed", "shelled",
    "--tool-provisioning=path", "--daemon=off", "--progress=quiet",
    "--measure=none", "--log=summary",
    "--action-cache-root=" & projectDir / "action-cache",
    "--work-root=" & projectDir / "work"]
  for arg in extra:
    args.add(arg)
  let res = execCmdEx(quoteShellCommand(args), workingDir = projectDir)
  BuildRun(exitCode: res.exitCode, output: res.output)

proc interval(projectDir, name: string): tuple[start, finish: int64] =
  let fields = readFile(projectDir / "build" / (name & ".txt")).strip.split(' ')
  doAssert fields.len == 2, "malformed timing record for " & name
  (start: parseBiggestInt(fields[0]), finish: parseBiggestInt(fields[1]))

proc overlapped(projectDir: string): bool =
  ## Whether the two edges' runs shared any instant.
  let a = interval(projectDir, "typed")
  let b = interval(projectDir, "shell")
  checkpoint("typed " & $a & "  shell " & $b)
  a.start < b.finish and b.start < a.finish

proc ranBoth(projectDir: string; run: BuildRun): bool =
  checkpoint("exit=" & $run.exitCode & "\n--- output ---\n" & run.output)
  run.exitCode == 0 and
    fileExists(projectDir / "build" / "typed.txt") and
    fileExists(projectDir / "build" / "shell.txt")

proc reportedAuthority(reportPath: string): string =
  ## The resource authority the build report says admitted the actions
  ## (``runquota`` under a daemon, ``runquota-bypass`` without one).
  if not fileExists(reportPath):
    checkpoint("no build report at " & reportPath)
    return ""
  let report = parseFile(reportPath)
  for key in ["runQuota", "runquota", "resourceAuthority"]:
    if report.hasKey(key) and report[key].kind == JObject and
        report[key].hasKey("authority"):
      return report[key]["authority"].getStr()
  if report.hasKey("authority"):
    return report["authority"].getStr()
  checkpoint("no authority in build report: " & $report.getOrDefault("runQuota"))
  ""

proc bypassEnv() =
  ## The bypass path, whatever the caller's environment says about RunQuota.
  delEnv("RUNQUOTA_SOCKET")
  putEnv("REPROBUILD_NO_RUNQUOTA", "1")

proc missingPrerequisite(): string =
  if not defined(posix):
    return "the recipe's edges are POSIX shell lines (date +%s%N, sleep)"
  if not fileExists(reproBin):
    return reproBin & " is missing; run `just build` first"
  for tool in ["sh", "mkdir", "date", "sleep"]:
    if findExe(tool).len == 0:
      return "the fixture's edges need `" & tool & "` on PATH"
  ""

suite "a shell edge joins a named pool":

  test "bypass path: a pooled shell edge never runs beside a pooled typed edge":
    let missing = missingPrerequisite()
    if missing.len > 0:
      skip(missing)
    else:
      bypassEnv()
      let dir = project("pooled-bypass", shellPooled = true)
      let run = runBuild(dir, ["--no-runquota"])
      check ranBoth(dir, run)
      if ranBoth(dir, run):
        check not overlapped(dir)

  test "RunQuota path: a pooled shell edge never runs beside a pooled typed edge":
    let missing = missingPrerequisite()
    if missing.len > 0:
      skip(missing)
    else:
      # A private daemon on a private endpoint, configured by an empty host
      # file: the pool's capacity is the one the build declares on its
      # session (``buildPool(..., PoolCapacity)``), nothing on this host.
      let root = scratch() / "runquota"
      createDir(root)
      writeFile(root / "runquotad.toml",
        "schema = \"runquota.host-config.v1\"\n")
      let socketPath = runquotaSocketEndpoint("repro-shell-pool-rq-" &
        $getCurrentProcessId())
      releaseDirAtProcessExit(socketPath.parentDir)
      let saved = @["RUNQUOTA_SOCKET", "RUNQUOTA_ENDPOINT_SCOPE",
        "REPROBUILD_NO_RUNQUOTA", "REPROBUILD_AUTO_RUNQUOTA"]
      var prior: seq[(string, string)] = @[]
      for name in saved:
        if existsEnv(name): prior.add((name, getEnv(name)))
      defer:
        for name in saved: delEnv(name)
        for (name, value) in prior: putEnv(name, value)
      putEnv("RUNQUOTA_SOCKET", socketPath)
      putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
      delEnv("REPROBUILD_NO_RUNQUOTA")
      # Use the daemon started here, never spawn or adopt another.
      putEnv("REPROBUILD_AUTO_RUNQUOTA", "0")
      let daemon = startProcess(requireRunQuotaDaemonBin(repoRoot()), args = [
        "--socket", socketPath, "--host-config", root / "runquotad.toml",
        "--host-identity-file", root / "host-id",
        "--observation-db", root / "observations.sqlite3",
        "--cpu-milli", "32000", "--memory-bytes", "34359738368",
        "--memory-pressure-source", "unavailable"],
        options = {poUsePath, poParentStreams})
      terminateAtProcessExit(processID(daemon))
      defer:
        daemon.terminate()
        discard daemon.waitForExit(5000)
        daemon.close()
      var ready = false
      for _ in 0 ..< 600:
        if isRunQuotaDaemonReachable():
          ready = true
          break
        sleep(50)
      check ready
      let dir = project("pooled-runquota", shellPooled = true)
      let run = runBuild(dir, ["--write-report=" & dir / "report.json"])
      check ranBoth(dir, run)
      # The build ran under the daemon started here, not in bypass.
      check reportedAuthority(dir / "report.json") == "runquota"
      # RunQuota, not the engine's local gate, gated the named pool.
      if fileExists(dir / "report.json"):
        check parseFile(dir / "report.json"){"runQuota"}{
          "concurrentInvocationsSafe"}.getBool(false)
      if ranBoth(dir, run):
        check not overlapped(dir)
      # The RunQuota negative control: the same daemon and the same build
      # with the shell edge outside the pool do run the two at once, so the
      # serialisation above is the pool's, not a lease's CPU or memory fit.
      let control = project("unpooled-runquota", shellPooled = false)
      let controlRun = runBuild(control,
        ["--write-report=" & control / "report.json"])
      check ranBoth(control, controlRun)
      check reportedAuthority(control / "report.json") == "runquota"
      if ranBoth(control, controlRun):
        check overlapped(control)

  test "negative control: an unpooled shell edge does run beside the typed edge":
    let missing = missingPrerequisite()
    if missing.len > 0:
      skip(missing)
    else:
      bypassEnv()
      let dir = project("unpooled-bypass", shellPooled = false)
      let run = runBuild(dir, ["--no-runquota"])
      check ranBoth(dir, run)
      if ranBoth(dir, run):
        check overlapped(dir)
