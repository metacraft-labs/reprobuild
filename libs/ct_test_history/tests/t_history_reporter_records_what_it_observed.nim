## ``HistoryReporter`` against a REAL ``runquotad``: what each entry point
## promises, read back through the daemon's own query interface.
##
## The integration suites (``t_ext_test_execution_rows``,
## ``t_m20_second_runner_generic_layer``, ``t_m21_point_in_time_queries``)
## drive the reporter through ``repro_test_runner``, so they see only the
## facts that runner happens to produce: one attempt, no retry, no trace, a
## merged output stream, a revision with both halves. Every fact the runner
## never varies is a fact a broken reporter could drop or swap without any
## of them noticing. This file calls the reporter directly, with values
## chosen to be distinguishable from each other and from their defaults, and
## asserts each one comes back as given.
##
## NO MOCKS. Every arm that talks to a daemon starts the real ``runquotad``
## on a Unix-domain socket this test owns, with capture on, and reads rows
## back over RQSP. Nothing here opens the store's database file: the daemon
## is the only sanctioned reader.
##
## NOTHING HERE WAITS FOR A DEADLINE TO DECIDE A VERDICT. The only waits are
## polls for rows the observation writer drains on a tick, and those poll
## for a MINIMUM: a poll cannot turn an absent row into a present one. The
## one duration assertion is a lower bound on time the test itself slept.

import std/[json, os, osproc, posix, sequtils, strutils, tables, tempfiles,
    times, unittest]

import repro_test_support

import runquota_client
import runquota_protocol

import ct_test_history

const
  NullMarker = "~"
    ## How the store renders SQL NULL on the wire, so a deliberately absent
    ## column stays distinguishable from the empty string.
  MiB = 1024'u64 * 1024'u64

proc repoRoot(): string =
  var dir = currentSourcePath().parentDir
  while dir.len > 0:
    if fileExists(dir / "repro.nim") and fileExists(dir / "repro_tests.nim"):
      return dir
    let parent = dir.parentDir
    if parent == dir:
      break
    dir = parent
  raise newException(IOError, "cannot locate reprobuild repo root")

# ---------------------------------------------------------------------------
# A daemon this test owns
# ---------------------------------------------------------------------------

type Daemon = object
  process: Process
  root: string
  socketPath: string
  logPath: string
  previousSocket: string
  hadSocket: bool

proc socketIsBound(path: string): bool =
  var info: Stat
  lstat(path.cstring, info) == 0 and S_ISSOCK(info.st_mode)

const
  IdlePsi = "some avg10=0.00 avg60=0.00 avg300=0.00 total=0\n" &
    "full avg10=0.00 avg60=0.00 avg300=0.00 total=0\n"
    ## A pressure reading of an idle host, in the kernel's PSI format
    ## (https://docs.kernel.org/accounting/psi.html).

proc startDaemon(tag: string; extraArgs: openArray[string] = []): Daemon =
  ## A SHORT ROOT, because a Unix-domain socket path has a ~104 byte
  ## ceiling. The daemon's output goes to a file rather than a pipe nobody
  ## drains, which would otherwise wedge it on a write.
  ##
  ## NOTHING OF THE HOST DECIDES ADMISSION. The cases below that weigh
  ## admission assert exactly which lease the budget they pass admits, so
  ## the daemon must judge by that budget alone:
  ##
  ## * its host config is a private one that sets nothing. The host's
  ##   ``/etc/runquota/runquotad.toml`` is otherwise read, and a host whose
  ##   file sets ``[admission] oversubscription = "1"`` grants up to twice
  ##   the CPU budget, so "one CPU, and every lease asks for all of it"
  ##   admitted the second lease too;
  ## * its CPU and I/O pressure signals read as an idle host, so the CPU
  ##   gate cannot hold the second half-CPU lease of a one-CPU budget
  ##   because other tenants keep the shared host busy;
  ## * it reads no host memory pressure.
  result.root = getTempDir() / ("rq-cth-" & tag & "-" & $getCurrentProcessId())
  removeDir(result.root)
  createDir(result.root)
  result.socketPath = runquotaRendezvousDir(result.root) / "d.sock"
  result.logPath = result.root / "daemon.log"
  let stateDir = result.root / "state"
  createDir(stateDir)
  let hostConfig = result.root / "runquotad.toml"
  writeFile(hostConfig, "schema = \"runquota.host-config.v1\"\n")
  let idlePressure = result.root / "idle-pressure"
  writeFile(idlePressure, IdlePsi)
  var args = @["-c", "exec \"$0\" \"$@\" >" & quoteShell(result.logPath) &
    " 2>&1", requireRunQuotaDaemonBin(repoRoot()),
    "--socket", result.socketPath,
    "--host-identity-file", stateDir / "host-id",
    "--host-config", hostConfig,
    "--cpu-pressure-file", idlePressure,
    "--io-pressure-file", idlePressure,
    "--memory-pressure-source", "unavailable",
    # Capture is off by default; this test reads the rows it writes.
    "--measurement", "capture=on",
    "--ambient-sample-interval-millis", "0"]
  for arg in extraArgs:
    args.add(arg)
  result.process = startProcess("/bin/sh", args = args)
  for _ in 0 ..< 400:
    if socketIsBound(result.socketPath): break
    sleep(25)
  doAssert socketIsBound(result.socketPath),
    "runquotad did not bind " & result.socketPath & ": " &
    (if fileExists(result.logPath): readFile(result.logPath) else: "")
  result.hadSocket = existsEnv("RUNQUOTA_SOCKET")
  result.previousSocket = getEnv("RUNQUOTA_SOCKET")
  putEnv("RUNQUOTA_SOCKET", result.socketPath)
  # BOUND IS NOT READY. The daemon listens before its observation store is
  # open, and an execution that finishes in between is not recorded --
  # correctly, since a missing store must never fail a run, and fatally for
  # a test that then waits for its row. So wait for the daemon to SAY
  # capture is on.
  var captureOn = false
  for _ in 0 ..< 600:
    var client = connectDefault()
    try:
      captureOn = client.queryStats(statsSubjectExecutions).captureEnabled
    finally:
      client.close()
    if captureOn: break
    sleep(50)
  doAssert captureOn, "runquotad never enabled capture: " &
    readFile(result.logPath)

proc kill(daemon: var Daemon) =
  if daemon.process.running:
    daemon.process.kill()
  discard daemon.process.waitForExit(5000)

proc stop(daemon: var Daemon) =
  if daemon.process.running:
    daemon.process.terminate()
    discard daemon.process.waitForExit(5000)
  if daemon.process.running:
    daemon.kill()
  daemon.process.close()
  if daemon.hadSocket: putEnv("RUNQUOTA_SOCKET", daemon.previousSocket)
  else: delEnv("RUNQUOTA_SOCKET")
  removeDir(daemon.root)

# ---------------------------------------------------------------------------
# Reading back over RQSP
# ---------------------------------------------------------------------------

type ExtRow = object
  executionId: string
  statsKey: string
  values: Table[string, string]

proc readExtRows(socketPath, extensionId: string;
                 columns: openArray[string]): seq[ExtRow] =
  putEnv("RUNQUOTA_SOCKET", socketPath)
  var client = connectDefault()
  defer: client.close()
  let answer = client.queryStats(statsSubjectExtensionRows,
    extensionId = extensionId, extensionColumns = columns)
  for entry in answer.extensionRows:
    var row = ExtRow(executionId: entry.executionId,
      statsKey: entry.statsKey, values: initTable[string, string]())
    for i, name in entry.columns:
      row.values[name] = entry.values[i]
    result.add(row)

proc readSpine(socketPath: string): seq[ExecutionSummaryWire] =
  putEnv("RUNQUOTA_SOCKET", socketPath)
  var client = connectDefault()
  defer: client.close()
  client.queryStats(statsSubjectExecutions).executions

proc waitForExtRows(socketPath, extensionId: string;
                    columns: openArray[string]; atLeast: int): seq[ExtRow] =
  ## The observation writer drains on a tick. Polling for a MINIMUM can
  ## never make an absent row present.
  let deadline = epochTime() + 30.0
  while true:
    result = readExtRows(socketPath, extensionId, columns)
    if result.len >= atLeast or epochTime() > deadline:
      return
    sleep(100)

proc waitForSpine(socketPath: string; atLeast: int): seq[ExecutionSummaryWire] =
  let deadline = epochTime() + 30.0
  while true:
    result = readSpine(socketPath)
    if result.len >= atLeast or epochTime() > deadline:
      return
    sleep(100)

proc waitForExport(socketPath: string; atLeast: int): seq[JsonNode] =
  ## Every recorded column of each execution, as the daemon exports it.
  let deadline = epochTime() + 30.0
  while true:
    putEnv("RUNQUOTA_SOCKET", socketPath)
    var client = connectDefault()
    let answer = client.queryStats(statsSubjectExport)
    client.close()
    result = answer.extensionRows.mapIt(parseJson(it.values[0]))
    if result.len >= atLeast or epochTime() > deadline:
      return
    sleep(100)

proc inspectedLease(socketPath, label: string): JsonNode =
  ## The daemon's own view of the live lease whose label is ``label``, from
  ## its ``leases`` inspection; ``nil`` when it holds no such lease.
  putEnv("RUNQUOTA_SOCKET", socketPath)
  var client = connectDefault()
  defer: client.close()
  let doc = parseJson(client.inspectionJson("leases"))
  var stack = @[doc]
  while stack.len > 0:
    let node = stack.pop()
    case node.kind
    of JObject:
      if node{"label"}.getStr() == label and node.hasKey("state"):
        return node
      for _, child in node: stack.add(child)
    of JArray:
      for child in node: stack.add(child)
    else: discard
  nil

proc rowsFor(rows: seq[ExtRow]; testId: string): seq[ExtRow] =
  rows.filterIt(it.values.getOrDefault("test_id") == testId)

proc joinedTo(rows, generic: seq[ExtRow]; testId: string): seq[ExtRow] =
  ## The rows of another extension that share an execution with the ONE
  ## generic row for ``testId``. Empty when there is not exactly one.
  let ids = generic.rowsFor(testId).mapIt(it.executionId)
  if ids.len != 1:
    return @[]
  rows.filterIt(it.executionId == ids[0])

proc spineFor(rows: seq[ExecutionSummaryWire];
              statsKey: string): seq[ExecutionSummaryWire] =
  rows.filterIt(it.statsKey == statsKey)

# ---------------------------------------------------------------------------
# Driving the reporter the way a runner does
# ---------------------------------------------------------------------------

type Child = object
  process: Process

proc sleepExecutable(): string =
  ## ``sleep`` as the environment provides it, not ``/bin/sleep``: NixOS
  ## has no ``/bin/sleep`` (its ``/bin`` holds only ``sh``), so a fixed path
  ## failed every case that starts a child before it reached the reporter.
  ##
  ## THE SYMLINK IS KEPT. A Nix ``coreutils`` installs ``sleep`` as a link
  ## to one multi-call ``coreutils`` binary, which picks the program by the
  ## name it was started as. Resolving the link (``findExe``'s default)
  ## starts ``coreutils`` itself, which exits at once instead of sleeping.
  result = findExe("sleep", followSymlinks = false)
  doAssert result.len > 0, "no `sleep` on PATH"
  # Checked here rather than on the started child: ``coreutils`` started
  # by its own name is still running for a moment after the spawn, so a
  # ``running`` check straight after it never sees the wrong program.
  doAssert result.extractFilename == "sleep",
    "`sleep` resolved to " & result & ", which is not `sleep`"

proc startChild(): Child =
  ## A REAL CHILD for ``markRunning`` to name. Handing the daemon this
  ## test's own pid would register the test itself for cleanup.
  Child(process: startProcess(sleepExecutable(), args = ["300"]))

proc stop(child: var Child) =
  if child.process.running:
    child.process.kill()
  discard child.process.waitForExit(5000)
  child.process.close()

proc newReporter(): ptr HistoryReporter =
  cast[ptr HistoryReporter](allocShared0(sizeof(HistoryReporter)))

proc runExecution(reporter: ptr HistoryReporter; child: Child;
                  testId: string; outcome = TestExecutionOutcome();
                  generic = GenericTestFacts(status: thsPass);
                  specific = CodetracerTestFacts()): bool =
  ## acquire -> starting -> running -> finish -> rows -> release: the order
  ## ``repro_test_runner`` uses. False when the lease was not captured.
  var lease = reporter.acquireLease(testId)
  if not lease.captured:
    return false
  reporter.markStarting(lease)
  reporter.markRunning(lease, uint64(child.process.processID), 0'u64)
  reporter.finishExecution(lease, outcome)
  var facts = generic
  if facts.testId.len == 0:
    facts.testId = testId
  reporter.recordRows(lease, facts, specific)
  reporter.releaseLease(lease)
  true

let genericColumns = testExecutionColumns()
let codetracerColumns = codetracerTestColumns()
let runContextColumns = testRunContextColumns()

# ---------------------------------------------------------------------------

suite "statsKeyForTest: the key every statistic groups by":

  test "a name that fits the protocol's 64-byte bound is used verbatim":
    let fits = "k".repeat(64)
    check statsKeyForTest(fits) == fits
    check statsKeyForTest("short::case") == "short::case"

  test "a longer name gets a key that fits, keeps a readable prefix, and is its own":
    let base = "historyKeys::a_case_whose_qualified_name_runs_well_past_the_protocol_bound"
    let key = statsKeyForTest(base)
    # The protocol TRUNCATES past 64 bytes; a key over it would be cut.
    check key.len <= 64
    check key != base
    check base.startsWith(key.split('~')[0])
    check key.split('~')[0].len >= 32
    # One byte over the bound is already over it.
    let oneOver = "k".repeat(65)
    check statsKeyForTest(oneOver).len <= 64
    check statsKeyForTest(oneOver) != oneOver[0 ..< 64]
    # Names that share every byte the key could keep, and differ only in
    # the part that does not fit, must not pool onto one key.
    var seen: seq[string] = @[]
    for tail in ["a", "b", "ab", "ba", "aa", "bb"]:
      seen.add(statsKeyForTest("p".repeat(80) & tail))
    seen.add(statsKeyForTest(oneOver))
    seen.add(statsKeyForTest("k".repeat(66)))
    check seen.deduplicate().len == seen.len

  test "the key of a long name is stable, because history is stored under it":
    # A key derivation that changed between two runner versions would split
    # one test's history in two without any error anywhere: the old rows
    # stay under the old key and every statistic restarts from zero. These
    # are the keys this derivation (FNV-1a over the whole name) has given.
    let name = "historyKeys::a_case_whose_qualified_name_runs_well_past_the_protocol_bound"
    check statsKeyForTest(name) ==
      "historyKeys::a_case_whose_qualified_name_runs_w~fa2ca1e885ce6434"
    check statsKeyForTest(name[0 ..< ^1] & "D") ==
      "historyKeys::a_case_whose_qualified_name_runs_w~fa2c81e885ce2dd4"
    check statsKeyForTest(name) == statsKeyForTest(name)

suite "sampleProcessTreeRss":

  test "a live process tree has a resident size, and a missing one reads 0":
    var child = startChild()
    defer: child.stop()
    check sampleProcessTreeRss(uint64(getCurrentProcessId())) > 1'u64 * MiB
    # A POLL FOR A MINIMUM. Right after the spawn the child has only just
    # exec'd and faulted almost nothing in, and the kernel can still report
    # its resident size as 0 (most samples taken straight after
    # ``startProcess`` on Linux 6.18; none of 600 taken 20 ms later). Waiting
    # until the child has paged its program in cannot make a sampler that
    # reads 0 for a live tree pass.
    let childPid = uint64(child.process.processID)
    var childRss = sampleProcessTreeRss(childPid)
    let deadline = epochTime() + 10.0
    while childRss == 0'u64 and epochTime() < deadline:
      sleep(20)
      childRss = sampleProcessTreeRss(childPid)
    check childRss > 0'u64
    # A pid that does not exist is "cannot be read", which is 0.
    check sampleProcessTreeRss(uint64(high(int32))) == 0'u64

suite "HistoryReporter with no daemon":

  test "every entry point is a quiet no-op, and nothing is counted as lost":
    let root = createTempDir("cth-nodaemon-", "")
    defer: removeDir(root)
    let hadSocket = existsEnv("RUNQUOTA_SOCKET")
    let previous = getEnv("RUNQUOTA_SOCKET")
    defer:
      if hadSocket: putEnv("RUNQUOTA_SOCKET", previous)
      else: delEnv("RUNQUOTA_SOCKET")
    putEnv("RUNQUOTA_SOCKET", root / "absent.sock")
    let reporter = newReporter()
    defer: deallocShared(reporter)
    check not reporter.open(gitCommit = "abc123", gitBranch = "main")
    check not reporter.capturing()
    var lease = reporter.acquireLease("nodaemon::case")
    check not lease.captured
    reporter.markStarting(lease)
    reporter.markRunning(lease, 1'u64, 1'u64)
    reporter.finishExecution(lease, TestExecutionOutcome(exitCode: 1))
    reporter.recordRows(lease, GenericTestFacts(testId: "nodaemon::case"),
      CodetracerTestFacts())
    reporter.releaseLease(lease)
    # Capture was never on, so no execution was LOST from a history: there
    # was no history to lose it from.
    check reporter.uncaptured() == 0
    reporter.close()
    check not reporter.capturing()

  test "a nil reporter is not capturing and has lost nothing":
    let reporter: ptr HistoryReporter = nil
    check not reporter.capturing()
    check reporter.uncaptured() == 0
    check not reporter.acquireLease("nil::case").captured

suite "HistoryReporter against a real runquotad":

  test "both extension rows carry every fact as given, and absence as NULL":
    var daemon = startDaemon("rows")
    defer: daemon.stop()
    var child = startChild()
    defer: child.stop()
    let reporter = newReporter()
    defer: deallocShared(reporter)
    check reporter.open()
    check reporter.capturing()

    # EVERY VALUE DISTINCT from every other and from its type's default,
    # so a dropped, defaulted or swapped column cannot read back right.
    check reporter.runExecution(child, "rows::rich",
      generic = GenericTestFacts(testId: "rows::rich", suite: "richSuite",
        status: thsXfail, durationMs: 4321, durationKnown: true,
        attempt: 3, retryOf: "exec-prior", errorMessage: "boom at line 7",
        skipReason: "not on this host", stdoutLen: 1234, stdoutKnown: true,
        stderrLen: 56, stderrKnown: true),
      specific = CodetracerTestFacts(recordingPath: "/rec/rich.ct",
        traceId: "trace-77", traceFormatVersion: "fmt-3",
        recorder: "db-backend", replayOk: false, replayKnown: true,
        protocolAware: true, runName: "rich run", bodyHash: "h-abcdef",
        checkpointCount: 9, statusDisagreement: "binary said pass",
        harnessError: "harness hiccup"))
    # The other polarity of every flag, and every optional left empty.
    check reporter.runExecution(child, "rows::sparse",
      generic = GenericTestFacts(testId: "rows::sparse", status: thsSkip,
        durationMs: 99, durationKnown: false, attempt: 1,
        stdoutLen: 0, stdoutKnown: true, stderrLen: 77, stderrKnown: false),
      specific = CodetracerTestFacts(replayOk: true, replayKnown: false,
        protocolAware: false, checkpointCount: 0))
    # The two output streams with their flags the other way round.
    check reporter.runExecution(child, "rows::replayed",
      generic = GenericTestFacts(status: thsPass, stdoutLen: 512,
        stdoutKnown: false, stderrLen: 64, stderrKnown: true),
      specific = CodetracerTestFacts(replayOk: true, replayKnown: true))
    reporter.close()

    let generic = waitForExtRows(daemon.socketPath, TestExecutionExtensionId,
      genericColumns, 3)
    let codetracer = waitForExtRows(daemon.socketPath,
      CodetracerTestExtensionId, codetracerColumns, 3)
    require generic.len == 3
    require codetracer.len == 3
    check reporter.uncaptured() == 0

    let rich = generic.rowsFor("rows::rich")
    require rich.len == 1
    let g = rich[0].values
    check g["suite"] == "richSuite"
    check g["status"] == "xfail"
    check g["duration_ms"] == "4321"
    check g["attempt"] == "3"
    check g["retry_of"] == "exec-prior"
    check g["error_message"] == "boom at line 7"
    check g["skip_reason"] == "not on this host"
    check g["stdout_len"] == "1234"
    check g["stderr_len"] == "56"

    let sparse = generic.rowsFor("rows::sparse")
    require sparse.len == 1
    let s = sparse[0].values
    check s["status"] == "skip"
    # "Nobody said" is NULL, never 0 and never the empty string.
    check s["suite"] == NullMarker
    check s["duration_ms"] == NullMarker
    check s["attempt"] == "1"
    check s["retry_of"] == NullMarker
    check s["error_message"] == NullMarker
    check s["skip_reason"] == NullMarker
    # A KNOWN zero is a zero; an unknown length is NULL even with a value.
    check s["stdout_len"] == "0"
    check s["stderr_len"] == NullMarker
    let replayedRows = generic.rowsFor("rows::replayed")
    require replayedRows.len == 1
    check replayedRows[0].values["stdout_len"] == NullMarker
    check replayedRows[0].values["stderr_len"] == "64"

    # Each framework row is joined to its generic row by the execution.
    let richCt = codetracer.joinedTo(generic, "rows::rich")
    let sparseCt = codetracer.joinedTo(generic, "rows::sparse")
    let replayedCt = codetracer.joinedTo(generic, "rows::replayed")
    require richCt.len == 1
    require sparseCt.len == 1
    require replayedCt.len == 1

    let c = richCt[0].values
    check c["recording_path"] == "/rec/rich.ct"
    check c["trace_id"] == "trace-77"
    check c["trace_format_version"] == "fmt-3"
    check c["recorder"] == "db-backend"
    check c["replay_ok"] == "0"
    check c["protocol_aware"] == "1"
    check c["run_name"] == "rich run"
    check c["body_hash"] == "h-abcdef"
    check c["checkpoint_count"] == "9"
    check c["status_disagreement"] == "binary said pass"
    check c["harness_error"] == "harness hiccup"

    let n = sparseCt[0].values
    for column in ["recording_path", "trace_id", "trace_format_version",
                   "recorder", "run_name", "body_hash",
                   "status_disagreement", "harness_error"]:
      checkpoint(column)
      check n[column] == NullMarker
    # Replay that nobody attempted is NULL, not "failed".
    check n["replay_ok"] == NullMarker
    check n["protocol_aware"] == "0"
    check n["checkpoint_count"] == "0"
    check replayedCt[0].values["replay_ok"] == "1"

  test "the revision is recorded per execution, and only what the caller knew":
    var daemon = startDaemon("rev")
    defer: daemon.stop()
    var child = startChild()
    defer: child.stop()
    for (testId, commit, branch) in [("rev::both", "c0ffee1", "topic"),
                                     ("rev::commit-only", "deadbee", ""),
                                     ("rev::branch-only", "", "release"),
                                     ("rev::unknown", "", "")]:
      let reporter = newReporter()
      check reporter.open(gitCommit = commit, gitBranch = branch)
      check reporter.runExecution(child, testId)
      reporter.close()
      deallocShared(reporter)

    let generic = waitForExtRows(daemon.socketPath, TestExecutionExtensionId,
      genericColumns, 4)
    require generic.len == 4
    let context = waitForExtRows(daemon.socketPath, TestRunContextExtensionId,
      runContextColumns, 3)
    for testId in ["rev::both", "rev::commit-only", "rev::branch-only",
                   "rev::unknown"]:
      checkpoint(testId)
      check generic.rowsFor(testId).len == 1

    let both = context.joinedTo(generic, "rev::both")
    require both.len == 1
    check both[0].values["git_commit"] == "c0ffee1"
    check both[0].values["git_branch"] == "topic"
    let commitOnly = context.joinedTo(generic, "rev::commit-only")
    require commitOnly.len == 1
    check commitOnly[0].values["git_commit"] == "deadbee"
    check commitOnly[0].values["git_branch"] == NullMarker
    let branchOnly = context.joinedTo(generic, "rev::branch-only")
    require branchOnly.len == 1
    check branchOnly[0].values["git_commit"] == NullMarker
    check branchOnly[0].values["git_branch"] == "release"
    # A run with no revision writes no context row at all: "no row" keeps
    # one meaning, UNKNOWN, rather than also meaning "a row of NULLs".
    check context.joinedTo(generic, "rev::unknown").len == 0
    check context.len == 3

  test "termination and exit status say what the runner observed":
    var daemon = startDaemon("term")
    defer: daemon.stop()
    var child = startChild()
    defer: child.stop()
    let reporter = newReporter()
    defer: deallocShared(reporter)
    check reporter.open()
    type Case = tuple[id: string; outcome: TestExecutionOutcome;
                      termination: string; exitStatus: uint64]
    let cases: seq[Case] = @[
      ("term::pass", TestExecutionOutcome(), "exited", 0'u64),
      ("term::fail", TestExecutionOutcome(exitCode: 3), "exited", 3'u64),
      ("term::crash", TestExecutionOutcome(signalled: true, signal: 11),
        "signalled", 139'u64),
      # THE CEILING KILL, evidenced by the signal the runner sent ...
      ("term::oom-signal", TestExecutionOutcome(memoryLimitExceeded: true,
        signalled: true, signal: 9, exitCode: 137), "oom_killed", 137'u64),
      # ... or only by the status the kill left behind.
      ("term::oom-status", TestExecutionOutcome(memoryLimitExceeded: true,
        exitCode: 137), "oom_killed", 137'u64),
      ("term::timeout", TestExecutionOutcome(timedOut: true, signalled: true,
        signal: 9), "timeout", 137'u64),
      ("term::timeout-status", TestExecutionOutcome(timedOut: true,
        exitCode: 124), "timeout", 124'u64),
      # NO CLAIM WITHOUT EVIDENCE: a kill with neither a status nor a
      # signal is recorded as what is left that is true.
      ("term::timeout-bare", TestExecutionOutcome(timedOut: true),
        "refused", 0'u64),
      ("term::oom-bare", TestExecutionOutcome(memoryLimitExceeded: true),
        "refused", 0'u64),
      ("term::signalled-bare", TestExecutionOutcome(signalled: true),
        "refused", 0'u64),
      ("term::negative-signal", TestExecutionOutcome(signalled: true,
        signal: -6), "refused", 0'u64),
      ("term::launch-failed", TestExecutionOutcome(launchFailed: true,
        exitCode: -1), "refused", 0'u64),
      # A negative exit code is no status: it is clamped to 0, never
      # wrapped into a status of four billion.
      ("term::negative-status", TestExecutionOutcome(exitCode: -1),
        "exited", 0'u64),
      # Both a launch fault and over the ceiling: the OOM is the word.
      ("term::oom-over-launch", TestExecutionOutcome(launchFailed: true,
        memoryLimitExceeded: true, signalled: true, signal: 9),
        "oom_killed", 137'u64)]
    for c in cases:
      checkpoint(c.id)
      check reporter.runExecution(child, c.id, outcome = c.outcome)
    reporter.close()
    check reporter.uncaptured() == 0

    let spine = waitForSpine(daemon.socketPath, cases.len)
    check spine.len == cases.len
    for c in cases:
      checkpoint(c.id)
      let rows = spine.spineFor(c.id)
      require rows.len == 1
      check rows[0].termination == c.termination
      check rows[0].exitStatus == c.exitStatus

  test "the spine carries the peak the runner measured":
    var daemon = startDaemon("peak")
    defer: daemon.stop()
    var child = startChild()
    defer: child.stop()
    let reporter = newReporter()
    defer: deallocShared(reporter)
    check reporter.open()
    let peak = 6'u64 * 1024'u64 * MiB
    check reporter.runExecution(child, "peak::big",
      outcome = TestExecutionOutcome(peakRssBytes: peak, processCount: 4))
    reporter.close()
    let rows = waitForSpine(daemon.socketPath, 1).spineFor("peak::big")
    require rows.len == 1
    check rows[0].peakRssBytes >= peak

  test "the run is the runner's and carries the process count":
    var daemon = startDaemon("run")
    defer: daemon.stop()
    var child = startChild()
    defer: child.stop()
    let reporter = newReporter()
    defer: deallocShared(reporter)
    check reporter.open()
    check reporter.runExecution(child, "run::counted",
      outcome = TestExecutionOutcome(processCount: 5))
    reporter.close()
    let rows = waitForExport(daemon.socketPath, 1)
    require rows.len == 1
    let row = rows[0]
    checkpoint($row)
    # The ``runs.tool`` every cross-run statistics query selects this
    # runner's history by.
    check row{"run_tool"}.getStr() == HistoryToolName
    check row{"run_tool_version"}.getStr() == HistoryToolVersion
    check row{"max_processes"}.getInt() == 5

  test "the daemon holds the lease the runner described, at each step":
    var daemon = startDaemon("steps")
    defer: daemon.stop()
    var child = startChild()
    defer: child.stop()
    let reporter = newReporter()
    defer: deallocShared(reporter)
    check reporter.open()
    let testId = "steps::" & "s".repeat(70)
    var lease = reporter.acquireLease(testId)
    require lease.captured
    var seen = inspectedLease(daemon.socketPath, testId)
    require not seen.isNil
    checkpoint($seen)
    check seen{"state"}.getStr() == "granted"
    check seen{"command_stats_id"}.getStr() == statsKeyForTest(testId)
    reporter.markStarting(lease)
    check inspectedLease(daemon.socketPath, testId){"state"}.getStr() ==
      "starting"
    # The daemon is told WHICH process the test is, so a lease whose
    # runner is lost can still be judged by the child it was running.
    let pid = child.process.processID
    reporter.markRunning(lease, uint64(pid), 0'u64)
    seen = inspectedLease(daemon.socketPath, testId)
    checkpoint($seen)
    check seen{"state"}.getStr() == "running"
    check seen{"child_process_id"}.getInt() == pid
    reporter.finishExecution(lease, TestExecutionOutcome())
    reporter.releaseLease(lease)
    check inspectedLease(daemon.socketPath, testId).isNil
    reporter.close()

  test "the spine's duration starts at markStarting, not at finish":
    var daemon = startDaemon("dur")
    defer: daemon.stop()
    var child = startChild()
    defer: child.stop()
    let reporter = newReporter()
    defer: deallocShared(reporter)
    check reporter.open()
    var lease = reporter.acquireLease("dur::slept")
    require lease.captured
    reporter.markStarting(lease)
    reporter.markRunning(lease, uint64(child.process.processID), 0'u64)
    # A LOWER BOUND on time this test itself spent between the two calls;
    # a sleep is never shorter than asked, so this cannot flake.
    sleep(400)
    reporter.finishExecution(lease, TestExecutionOutcome())
    reporter.releaseLease(lease)
    reporter.close()
    let rows = waitForSpine(daemon.socketPath, 1).spineFor("dur::slept")
    require rows.len == 1
    check rows[0].durationMillis >= 400'u64

  test "a long test id is recorded under its bounded key, so two stay two":
    var daemon = startDaemon("keys")
    defer: daemon.stop()
    var child = startChild()
    defer: child.stop()
    let reporter = newReporter()
    defer: deallocShared(reporter)
    check reporter.open()
    let first = "keys::" & "x".repeat(70) & "::first"
    let second = "keys::" & "x".repeat(70) & "::second"
    check reporter.runExecution(child, first)
    check reporter.runExecution(child, second)
    reporter.close()
    let spine = waitForSpine(daemon.socketPath, 2)
    check spine.spineFor(statsKeyForTest(first)).len == 1
    check spine.spineFor(statsKeyForTest(second)).len == 1

  test "a queued candidate is handed straight back and counted as uncaptured":
    # ONE CPU OF CAPACITY, and every lease below asks for all of it.
    var daemon = startDaemon("queue", ["--cpu-milli", "1000"])
    defer: daemon.stop()
    let reporter = newReporter()
    defer: deallocShared(reporter)
    check reporter.open()
    var first = reporter.acquireLease("queue::first", cpuMilli = 1000'u32)
    require first.captured
    check reporter.uncaptured() == 0
    # The capacity is held, so this one is not admitted. Recording must
    # never delay the work it records: the reporter does not wait for it;
    # it gives capture up and says so.
    var second = reporter.acquireLease("queue::second", cpuMilli = 1000'u32)
    check not second.captured
    check reporter.uncaptured() == 1
    reporter.markStarting(first)
    reporter.finishExecution(first, TestExecutionOutcome())
    reporter.releaseLease(first)
    # The second candidate was handed back rather than left in the queue,
    # so the capacity the first one freed is free for the NEXT test.
    var third = reporter.acquireLease("queue::third", cpuMilli = 1000'u32)
    check third.captured
    check reporter.uncaptured() == 1
    reporter.releaseLease(third)
    reporter.close()

  test "the cpu and memory a test asks for are what admission weighs":
    var daemon = startDaemon("weigh", ["--cpu-milli", "1000",
      "--memory-bytes", $(1024'u64 * MiB)])
    defer: daemon.stop()
    let reporter = newReporter()
    defer: deallocShared(reporter)
    check reporter.open()
    # Two half-CPU tests fit side by side ...
    var a = reporter.acquireLease("weigh::a", cpuMilli = 500'u32,
      memoryBytes = 64'u64 * MiB)
    var b = reporter.acquireLease("weigh::b", cpuMilli = 500'u32,
      memoryBytes = 64'u64 * MiB)
    check a.captured
    check b.captured
    reporter.releaseLease(a)
    reporter.releaseLease(b)
    # ... and two that each ask for most of the memory do not.
    var c = reporter.acquireLease("weigh::c", cpuMilli = 100'u32,
      memoryBytes = 600'u64 * MiB)
    var d = reporter.acquireLease("weigh::d", cpuMilli = 100'u32,
      memoryBytes = 600'u64 * MiB)
    check c.captured
    check not d.captured
    check reporter.uncaptured() == 1
    reporter.releaseLease(c)
    reporter.releaseLease(d)
    reporter.close()

  test "a refused framework declaration does not cost the generic row":
    # The generic layer is the one every runner shares. Another owner already
    # holds ``codetracer_test`` in this store, so the reporter's own
    # declaration of it is refused -- and the generic row must still land.
    var daemon = startDaemon("refusal")
    defer: daemon.stop()
    var other = connectDefault()
    var otherSession = other.registerSession("someone-else", "1")
    check otherSession.declareExtension(CodetracerTestExtensionId,
      "someone-else", CodetracerTestSchemaVersion,
      codetracerTestMigrations()).len == 0
    otherSession.closeSession()
    other.close()

    var child = startChild()
    defer: child.stop()
    let reporter = newReporter()
    defer: deallocShared(reporter)
    check reporter.open()
    check reporter.runExecution(child, "refusal::generic-survives",
      specific = CodetracerTestFacts(traceId: "never-written"))
    reporter.close()
    let generic = waitForExtRows(daemon.socketPath, TestExecutionExtensionId,
      genericColumns, 1)
    check generic.rowsFor("refusal::generic-survives").len == 1
    # And the refused layer was not written under someone else's schema.
    let codetracer = readExtRows(daemon.socketPath, CodetracerTestExtensionId,
      codetracerColumns)
    check codetracer.filterIt(
      it.values.getOrDefault("trace_id") == "never-written").len == 0

  test "a released lease writes nothing more":
    var daemon = startDaemon("released")
    defer: daemon.stop()
    var child = startChild()
    defer: child.stop()
    let reporter = newReporter()
    defer: deallocShared(reporter)
    check reporter.open()
    var lease = reporter.acquireLease("released::once")
    require lease.captured
    reporter.markStarting(lease)
    reporter.markRunning(lease, uint64(child.process.processID), 0'u64)
    reporter.finishExecution(lease, TestExecutionOutcome())
    reporter.recordRows(lease, GenericTestFacts(testId: "released::once"),
      CodetracerTestFacts())
    reporter.releaseLease(lease)
    check not lease.captured
    # A caller that reports the same execution twice must not make it two.
    reporter.recordRows(lease, GenericTestFacts(testId: "released::once"),
      CodetracerTestFacts())
    # A sentinel execution AFTER the repeat, so the poll below has waited
    # past anything the repeat could have written.
    check reporter.runExecution(child, "released::sentinel")
    reporter.close()
    let generic = waitForExtRows(daemon.socketPath, TestExecutionExtensionId,
      genericColumns, 2)
    check generic.rowsFor("released::sentinel").len == 1
    check generic.rowsFor("released::once").len == 1

  test "a closed reporter is no longer capturing":
    var daemon = startDaemon("closed")
    defer: daemon.stop()
    let reporter = newReporter()
    defer: deallocShared(reporter)
    check reporter.open()
    check reporter.capturing()
    reporter.close()
    check not reporter.capturing()
    check not reporter.acquireLease("closed::after").captured
