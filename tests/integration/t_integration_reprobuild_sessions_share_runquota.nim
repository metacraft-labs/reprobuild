from repro_core/process_streams import drainStream
import std/[json, monotimes, os, osproc, streams, strutils, tempfiles, times,
  unittest]

import repro_test_support

proc pathExists(path: string): bool =
  try:
    discard getFileInfo(path, followSymlink = false)
    true
  except OSError:
    false

proc reproBinary(): string =
  ## Test-Fixtures-In-Build-Graph M1: ``repro`` is a build-graph artifact
  ## (``reprobuild.apps.repro`` → ``build/bin/repro``, built by
  ## ``just bootstrap`` / the apps collection before tests run). Assert it
  ## exists and drive it instead of recompiling ``apps/repro/repro.nim`` at
  ## test runtime. The repo root is the test's working directory (the suite
  ## runs from the reprobuild checkout root). The timing-helper binary below
  ## is a per-test fixture, not a graph artifact, so it is still compiled
  ## here.
  requireBinary(getCurrentDir() / "build" / "bin" / addFileExt("repro", ExeExt),
    "reprobuild.apps.repro")

proc nowMillis(): int64 =
  int64(epochTime() * 1000.0)

proc nimString(value: string): string =
  value.escape()

proc valueAfter(output, prefix: string): string =
  for line in output.splitLines:
    if line.startsWith(prefix):
      return line[prefix.len .. ^1].strip()
  ""

proc writeMultiInputProjectSources(projectRoot: string) =
  ## The first session's inputs: two sources of two languages in nested
  ## directories, which its action declares as inputs and checks for before it
  ## parks on the release gate. Synthetic on purpose: this gate is about two
  ## sessions sharing one RunQuota daemon, and nothing it measures depends on
  ## whose source the inputs are. They used to be copied out of a CodeTracer
  ## checkout, which made the case need one beside this repository; the
  ## CodeTracer-facing tests now live in CodeTracer (2026-11-07).
  createDir(projectRoot / "src" / "nim" / "tests")
  createDir(projectRoot / "src" / "c")
  writeFile(projectRoot / "src" / "nim" / "tests" / "session_input_test.nim",
    "import std/unittest\n\n" &
    "suite \"session input\":\n" &
    "  test \"is read by the first session\":\n" &
    "    check 1 + 1 == 2\n")
  writeFile(projectRoot / "src" / "c" / "main.c",
    "#include <stdio.h>\n\n" &
    "int main(void) {\n" &
    "  puts(\"session input\");\n" &
    "  return 0;\n" &
    "}\n")

proc writeTimingHelper(path: string) =
  writeFile(path,
    "import std/[os, strutils, times]\n\n" &
    "proc nowMillis(): int64 = int64(epochTime() * 1000.0)\n\n" &
    "let args = commandLineParams()\n" &
    "if args.len != 5:\n" &
    "  quit 2\n" &
    "let stamp = args[0]\n" &
    "let gate = args[1]\n" &
    "let label = args[2]\n" &
    "let waitMaxMs = parseInt(args[3])\n" &
    "let sleepMs = parseInt(args[4])\n" &
    "createDir(parentDir(stamp))\n" &
    "let started = nowMillis()\n" &
    "writeFile(stamp & \".start\", $started & \"\\n\")\n" &
    "let deadline = started + int64(waitMaxMs)\n" &
    "while not fileExists(gate) and nowMillis() < deadline:\n" &
    "  sleep(25)\n" &
    "let gateSeen = fileExists(gate)\n" &
    "sleep(sleepMs)\n" &
    "let ended = nowMillis()\n" &
    "writeFile(stamp, \"label=\" & label & \"\\n\" &\n" &
    "  \"start_ms=\" & $started & \"\\n\" &\n" &
    "  \"end_ms=\" & $ended & \"\\n\" &\n" &
    "  \"gate_seen=\" & $gateSeen & \"\\n\")\n" &
    "if not gateSeen:\n" &
    "  quit 42\n")

proc writeProject(path, packageName, actionId, helperPath, stampPath, gatePath,
                  label, outputRel: string; inputs: openArray[string];
                  extraShellChecks = "") =
  createDir(path.splitPath.head)
  let script =
    "set -eu\n" &
    "helper=$1\n" &
    "stamp=$2\n" &
    "gate=$3\n" &
    "label=$4\n" &
    "out=$5\n" &
    "test -x \"$helper\"\n" &
    extraShellChecks &
    # The first arg after the label is ``waitMaxMs`` — how long each helper
    # blocks on the release-gate before giving up and quitting 42
    # (gate_seen=false). It MUST comfortably exceed the worst-case time the
    # test takes to OBSERVE serialization and write the gate. On a heavily-
    # shared runner the second session's cold provider compile can hold the
    # only RunQuota slot for a long time before its public action lease
    # becomes visible, so the observation loop (and therefore the gate
    # write) can be slow. A short 90 s window made gate_seen flake under
    # that contention even though the sessions DID serialize. 600 s leaves
    # generous headroom without ever masking a real failure: if the gate
    # genuinely never gets written (serialization never observed), the
    # observation loop's own ``observedQueue`` check still fails first.
    "\"$helper\" \"$stamp\" \"$gate\" \"$label\" 600000 900\n" &
    "mkdir -p \"$(dirname \"$out\")\"\n" &
    "printf '%s\\n' \"$label\" > \"$out\"\n"

  var inputLiteral = ""
  for index, input in inputs:
    if index > 0:
      inputLiteral.add(", ")
    inputLiteral.add(nimString(input))

  writeFile(path,
    "import repro_project_dsl\n\n" &
    "package " & packageName & ":\n" &
    "  uses:\n" &
    "    \"sh >=1\"\n\n" &
    "  executable shTool:\n" &
    "    name \"sh\"\n" &
    "    cli:\n" &
    "      subcmd \"-c\":\n" &
    "        pos args, seq[string], position = 0\n\n" &
    "    build:\n" &
    "      discard buildAction(" & nimString(actionId) & ",\n" &
    "        " & packageName & ".executable(\"sh\").subcmd_2d_c(\n" &
    "          args = @[" & nimString(script) & ", " & nimString("sh") &
      ", " & nimString(helperPath) & ", " & nimString(stampPath) & ", " &
      nimString(gatePath) & ", " & nimString(label) & ", " &
      nimString(outputRel) & "]),\n" &
    "        inputs = @[" & inputLiteral & "],\n" &
    "        outputs = @[" & nimString(outputRel) & "],\n" &
    "        cacheable = false)\n")

const DaemonStartDeadlineMs = 30_000
  ## How long a freshly started runquotad may take to bind its socket.

proc ensureRunQuotaDaemon(repoRoot, configDir: string): tuple[
    process: owned(Process); socket: string; cli: string] =
  ## A `runquotad` with a 1000 mCPU budget on a fresh endpoint. It reads a
  ## private host configuration that sets nothing and a CPU pressure file
  ## that reads as an idle host (both in `configDir`), never the host's own.
  ## The host's `/etc/runquota/runquotad.toml` carries the host's admission
  ## policy: an `admission.oversubscription` there lets the daemon grant more
  ## CPU than its budget, and then the two sessions' 1000 mCPU actions ran
  ## side by side instead of one queueing behind the other. The host's CPU
  ## pressure would likewise steer admission by what other tenants of a
  ## shared host are doing.
  let daemonBin = requireRunQuotaDaemonBin(repoRoot)
  let cliBin = requireRunQuotaCliBin(repoRoot)
  let socketPath = runquotaSocketEndpoint(
    "repro-m22-rq-" & $getCurrentProcessId())
  if pathExists(socketPath):
    removeFile(socketPath)
  let hostConfig = configDir / "runquotad.toml"
  let cpuPressure = configDir / "cpu-pressure"
  writeFile(hostConfig, "schema = \"runquota.host-config.v1\"\n")
  # The kernel's PSI format (https://docs.kernel.org/accounting/psi.html).
  writeFile(cpuPressure,
    "some avg10=0.00 avg60=0.00 avg300=0.00 total=0\n" &
    "full avg10=0.00 avg60=0.00 avg300=0.00 total=0\n")
  let daemon = startProcess(daemonBin, args = [
    "--socket", socketPath,
    "--host-config", hostConfig,
    "--cpu-pressure-file", cpuPressure,
    "--cpu-milli", "1000",
    "--memory-bytes", "17179869184",
    # Test daemon: keep it out of the host-wide observation store, which
    # it would otherwise open (and write) before it binds its socket.
    "--no-write-stats"
  ], options = {poUsePath, poStdErrToStdOut})
  putEnv("RUNQUOTA_SOCKET", socketPath)
  # The deadline is for a daemon that is starting, on a host that may be
  # running a full suite beside this case. Five seconds was not enough there
  # once (full run 37, eight cases in parallel at a load average above 100),
  # and the case then said only that the socket "did not appear". A daemon
  # that has EXITED is a different failure and is reported at once, with its
  # status and output, rather than waited out.
  let deadline = getMonoTime() + initDuration(milliseconds =
    DaemonStartDeadlineMs)
  while getMonoTime() < deadline:
    if pathExists(socketPath):
      return (process: daemon, socket: socketPath, cli: cliBin)
    if not daemon.running:
      let code = daemon.peekExitCode()
      let output =
        # readall-ok: diagnostic from a daemon that left or was stopped; a descendant may hold the pipe
        if daemon.outputStream != nil: daemon.outputStream.readAll() else: ""
      daemon.close()
      raise newException(OSError, "runquotad exited with status " & $code &
        " before its socket appeared (" & daemonBin & "): " & output)
    sleep(25)
  daemon.terminate()
  discard daemon.waitForExit()
  let output =
    # readall-ok: diagnostic from a daemon that left or was stopped; a descendant may hold the pipe
    if daemon.outputStream != nil: daemon.outputStream.readAll() else: ""
  daemon.close()
  raise newException(OSError, "runquotad socket did not appear within " &
    $DaemonStartDeadlineMs & " ms (" & daemonBin & "); daemon output: " &
    output)

proc runQuotaJson(cliPath: string; args: openArray[string]): JsonNode =
  let res = runShell(shellCommand(@[cliPath] & @args))
  if res.code != 0:
    raise newException(OSError, "runquota CLI failed: " & res.output)
  parseJson(res.output)

proc hasQueuedAndRunningBuildLeases(cliPath: string; snapshot: var string): bool =
  let node = runQuotaJson(cliPath, ["leases", "--json"])
  snapshot = $node
  var sawQueued = false
  var sawActive = false
  for lease in node{"leases"}.getElems():
    let state = lease{"state"}.getStr()
    if state == "queued":
      sawQueued = true
    if state in ["granted", "starting", "running"]:
      sawActive = true
  sawQueued and sawActive

proc collect(process: Process): tuple[code: int; output: string] =
  if process.outputStream != nil:
    result.output = drainStream(process.outputStream)
  result.code = process.waitForExit()
  process.close()

type
  Interval = object
    label: string
    startMs: int64
    endMs: int64
    gateSeen: bool

proc readInterval(path: string): Interval =
  for line in readFile(path).splitLines:
    let split = line.find('=')
    if split < 0:
      continue
    let key = line[0 ..< split]
    let value = line[split + 1 .. ^1]
    case key
    of "label":
      result.label = value
    of "start_ms":
      result.startMs = parseBiggestInt(value)
    of "end_ms":
      result.endMs = parseBiggestInt(value)
    of "gate_seen":
      result.gateSeen = value == "true"
    else:
      discard

proc overlaps(a, b: Interval): bool =
  a.startMs < b.endMs and b.startMs < a.endMs

proc reportAction(reportPath, actionId: string): JsonNode =
  for action in parseFile(reportPath){"actions"}.getElems():
    if action{"id"}.getStr() == actionId:
      return action
  raise newException(ValueError, "missing action in report: " & actionId)

proc checkRunQuotaReportDiagnostics(action: JsonNode; socket: string) =
  check action{"runQuotaBackend"}.getStr() == "posix-fork-exec-poll"
  check action{"runQuotaSocket"}.getStr() == socket
  check action{"leaseId"}.getBiggestInt() > 0

suite "integration_reprobuild_sessions_share_runquota":
  when isNixSupported:
    test "two repro build sessions serialize default 1000 milliCPU actions through one daemon":
      let repoRoot = getCurrentDir()
      let tempRoot = createTempDir("repro-m22-shared-runquota", "")
      let previousSocket = getEnv("RUNQUOTA_SOCKET", "")
      defer:
        putEnv("RUNQUOTA_SOCKET", previousSocket)
        removeDir(tempRoot)

      let reproBin = reproBinary()

      let helperSource = tempRoot / "timing_helper.nim"
      let helperBin = tempRoot / "timing-helper"
      writeTimingHelper(helperSource)
      discard requireSuccess(shellCommand([
        "nim", "c", "--verbosity:0", "--hints:off",
        "--nimcache:" & (tempRoot / "nimcache-helper"),
        "--out:" & helperBin,
        helperSource
      ]), repoRoot)

      let stampsDir = tempRoot / "stamps"
      let gatePath = tempRoot / "release-gate"
      let multiInputProject = tempRoot / "multi-input-project"
      let fixtureProject = tempRoot / "fixture-project"
      createDir(multiInputProject)
      createDir(fixtureProject)
      writeMultiInputProjectSources(multiInputProject)
      check fileExists(multiInputProject / "src" / "nim" / "tests" /
        "session_input_test.nim")
      check fileExists(multiInputProject / "src" / "c" / "main.c")
      writeFile(fixtureProject / "input.txt", "fixture\n")

      const MultiInputAction = "m22-multi-input-sleep"
      const FixtureAction = "m22-fixture-sleep"
      writeProject(multiInputProject / "reprobuild.nim", "multiInputM22",
        MultiInputAction, helperBin, stampsDir / "multi-input.stamp", gatePath,
        "multi-input", "build/multi-input.done",
        ["src/nim/tests/session_input_test.nim", "src/c/main.c"],
        "test -f src/nim/tests/session_input_test.nim\n" &
          "test -f src/c/main.c\n")
      writeProject(fixtureProject / "reprobuild.nim", "fixtureM22", FixtureAction,
        helperBin, stampsDir / "fixture.stamp", gatePath, "fixture",
        "build/fixture.done",
        ["input.txt"])

      var daemon = ensureRunQuotaDaemon(repoRoot, tempRoot)
      defer:
        daemon.process.terminate()
        discard daemon.process.waitForExit()
        daemon.process.close()
        if pathExists(daemon.socket):
          removeFile(daemon.socket)

      let launchStart = nowMillis()
      # Pin ``--daemon=off`` so this RunQuota-sharing test exercises the
      # direct-mode build engine without coupling to whichever host
      # ``repro-daemon`` is already running. The default ``--daemon=auto``
      # would reuse a pre-existing user daemon -- whose forwarded env
      # carries stale PATH entries from an unrelated test -- producing
      # hangs / spurious cache misses unrelated to the RunQuota-session
      # sharing this test guards. Mirrors the pins applied in
      # ``t_e2e_m51_dsl_stdlib_file_ops`` (091cba4),
      # ``t_e2e_local_reprobuild_project_build`` (448b887),
      # ``t_e2e_repro_build_named_target`` (30a7ce6) and
      # ``t_e2e_repro_build_multiple_named_targets`` (86be3f1).
      let codeBuild = startProcess(reproBin, workingDir = repoRoot,
        args = ["build", multiInputProject, "--daemon=off",
          "--tool-provisioning=path", "--log=actions", "--write-report"],
        options = {poUsePath, poStdErrToStdOut})
      let codeStartStamp = stampsDir / "multi-input.stamp.start"
      # Wait for the first session's action to actually start (its helper
      # writes the .start stamp). On a shared runner the cold provider
      # compile that precedes the action can be slow, so poll against a
      # generous deadline rather than a fixed iteration count. If the action
      # never starts, ``check pathExists`` below still fails.
      #
      # The wait follows the first session: it ends at once if that build
      # exits, so the cap is only the backstop for one alive and stuck. A
      # 300 s cap was a wall-clock budget on the cold interface extraction and
      # provider compile of the first session's project (each case writes it
      # to a fresh temp dir, so both always run cold). Measured when its
      # inputs were still copied CodeTracer sources: alone at load
      # ~20 the action started at ~190 s (extraction ~140 s, compile ~40 s);
      # at load 55-68 it missed 300 s while every later assertion -- the
      # action ran, the second session queued behind it, the two intervals
      # did not overlap -- still passed.
      let startStampDeadline = nowMillis() + 1_200_000
      while nowMillis() < startStampDeadline:
        if pathExists(codeStartStamp) or codeBuild.peekExitCode() != -1:
          break
        sleep(25)
      if not pathExists(codeStartStamp):
        checkpoint("first session's action never started; build " &
          (if codeBuild.peekExitCode() == -1: "still running at the backstop"
           else: "exited with " & $codeBuild.peekExitCode()))
      check pathExists(codeStartStamp)

      # The two sessions must OVERLAP: the second is launched while the first
      # is still alive (its action is parked on the release gate, holding the
      # only slot). That is what the original ``launchEnd - launchStart <
      # 1000`` check established when both sessions were launched back to
      # back (34b16ebb8). e9a91a7c8 put the wait for the first session's
      # action start between the two launches and widened the bound to
      # 150 s, which turned it into a wall-clock budget on the first
      # session's cold interface extraction, provider compile and lease waits
      # under a one-slot daemon -- none of which is what this gate claims.
      # Assert the overlap itself; the 300 s wait above stays a liveness
      # bound, enforced by ``check pathExists(codeStartStamp)``.
      let firstSessionAlive = codeBuild.peekExitCode() == -1
      let fixtureBuild = startProcess(reproBin, workingDir = repoRoot,
        args = ["build", fixtureProject, "--daemon=off",
          "--tool-provisioning=path", "--log=actions", "--write-report"],
        options = {poUsePath, poStdErrToStdOut})
      let launchEnd = nowMillis()
      checkpoint("first session reached its action after " &
        $(launchEnd - launchStart) & " ms")
      check firstSessionAlive

      var lastLeases = ""
      var observedQueue = false
      # Cold provider compilation can hold the only RunQuota slot before these
      # public action leases become visible during a full-suite run. Under
      # heavy contention on a shared runner that delay can be substantial, so
      # poll against a generous wall-clock deadline (must stay well within the
      # helper's 600 s gate-wait window above) rather than a fixed iteration
      # count. This only changes HOW LONG we are willing to wait to OBSERVE
      # serialization; the serialization proof itself (the non-overlap check
      # on the two stamp intervals below) is unchanged. If the queued+running
      # condition never materialises, ``observedQueue`` stays false and the
      # ``check observedQueue`` below still fails — the wait is not masking it.
      let observeDeadline = nowMillis() + 300000
      while nowMillis() < observeDeadline:
        if hasQueuedAndRunningBuildLeases(daemon.cli, lastLeases):
          observedQueue = true
          break
        if codeBuild.peekExitCode() != -1 and fixtureBuild.peekExitCode() != -1:
          break
        sleep(25)
      writeFile(gatePath, "release\n")
      if not observedQueue:
        checkpoint(lastLeases)
      check observedQueue

      let codeResult = collect(codeBuild)
      let fixtureResult = collect(fixtureBuild)
      if codeResult.code != 0:
        checkpoint(codeResult.output)
      if fixtureResult.code != 0:
        checkpoint(fixtureResult.output)
      check codeResult.code == 0
      check fixtureResult.code == 0

      for output in [codeResult.output, fixtureResult.output]:
        check output.contains("runQuotaSocket: " & daemon.socket)
        check output.contains("socket=" & daemon.socket)
        check output.contains("runquota=posix-fork-exec-poll")
        check output.contains("lease=")

      let codeInterval = readInterval(stampsDir / "multi-input.stamp")
      let fixtureInterval = readInterval(stampsDir / "fixture.stamp")
      check codeInterval.label == "multi-input"
      check fixtureInterval.label == "fixture"
      check codeInterval.gateSeen
      check fixtureInterval.gateSeen
      check codeInterval.startMs < codeInterval.endMs
      check fixtureInterval.startMs < fixtureInterval.endMs
      check not codeInterval.overlaps(fixtureInterval)

      let codeReport = valueAfter(codeResult.output, "buildReport:")
      let fixtureReport = valueAfter(fixtureResult.output, "buildReport:")
      checkRunQuotaReportDiagnostics(reportAction(codeReport, MultiInputAction),
        daemon.socket)
      checkRunQuotaReportDiagnostics(reportAction(fixtureReport, FixtureAction),
        daemon.socket)

      let status = runQuotaJson(daemon.cli, ["status", "--json"])
      check status{"active_sessions"}.getInt() == 0
      check status{"active_leases"}.getInt() == 0
      check status{"queued_leases"}.getInt() == 0
      # Each build session takes THREE leases from the shared daemon: the
      # project-interface extraction edge (leased since 66bdb1887 made it a
      # monitored build edge), the provider compilation, and the public test
      # action. Two sessions therefore grant six. Measured: a single session of
      # this shape against a private runquotad reports `granted 3` and its
      # action carries `lease=3`.
      check status{"total_granted"}.getInt() == 6
      check status{"total_finished"}.getInt() == 6
