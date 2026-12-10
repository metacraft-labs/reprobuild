## M20/M21: ``readGenericTestRows`` and ``runTestStatsQuery`` decode what
## a REAL ``runquotad`` returns, in-process.
##
## **WHY THIS FILE EXISTS NEXT TO ``t_m21_point_in_time_queries``.** That
## test drives ``build/bin/repro_test_runner`` as a subprocess, so it
## measures whichever reader that binary was linked with. This one calls
## the library itself against a daemon it starts, which makes it the test
## that goes red when the reader's own decoding changes — the three facts
## the reader joins from three places:
##
## * the REVISION from ``ext_test_run_context``, where a NULL ``git_commit``
##   beside a known branch must read back as revision UNKNOWN, never as the
##   store's NULL marker and never as "known" on the strength of the branch
##   (``GenericTestRow.revisionKnown``: "Read back as UNKNOWN, never as
##   ''");
## * the START TIME from the spine (``startedAtUnixMillis``: "WHEN, taken
##   from the SPINE row this extension row is joined to");
## * the DURATION, where NULL is "the runner reported none", not zero.
##
## And the query entry point's ordering of its two windows: "THE WINDOW IS
## COMPUTED OVER EVERY ROW READ, and only then is the per-test ``--runs``
## window applied."
##
## THE ROWS ARE WRITTEN BY THE REAL WRITE PATH (``ct_test_history``'s
## ``HistoryReporter``), not by a fake: a fixture that spelled its own
## wire cells would prove only that the reader agrees with the fixture.

import std/[json, os, osproc, sequtils, streams, strutils, times, unittest]

import ct_test_history
import repro_test_stats
import repro_test_support

proc repoRoot(): string =
  var dir = getAppDir()
  while true:
    if fileExists(dir / "repro.nim") and fileExists(dir / "repro_tests.nim"):
      return dir
    let parent = dir.parentDir
    if parent == dir:
      break
    dir = parent
  raise newException(IOError, "cannot locate reprobuild repo root")

type Fixture = object
  root: string
  socketPath: string
  startup: seq[string]
  daemon: Process
  previousSocket: string

var fixtureCount = 0

proc startFixture(): Fixture =
  ## One daemon over one fresh store. A SHORT root, because a Unix-domain
  ## socket path has a ~104 byte ceiling.
  result.previousSocket = getEnv("RUNQUOTA_SOCKET", "")
  # A FRESH ROOT PER FIXTURE: a second daemon must not meet the first
  # one's socket, lease file or store.
  inc fixtureCount
  result.root = getTempDir() / ("rq-ts-reader-" & $getCurrentProcessId() &
    "-" & $fixtureCount)
  removeDir(result.root)
  createDir(result.root)
  createDir(result.root / "state")
  result.socketPath = runquotaRendezvousDir(result.root) / "d.sock"
  removeFile(result.socketPath)
  result.daemon = startProcess(requireRunQuotaDaemonBin(repoRoot()),
    args = @["--socket", result.socketPath,
             "--host-identity-file", result.root / "state" / "host",
             "--observation-db", result.root / "state" / "observations.db",
             "--measurement", "capture=on",
             "--ambient-sample-interval-millis", "0"],
    options = {poStdErrToStdOut})
  # READY MEANS THE STORE IS OPEN, NOT THAT THE SOCKET IS BOUND. The
  # daemon listens first and opens its observation store after; a session
  # registered in between is served but never captured, so every row this
  # test writes would be silently absent. The store announces itself on
  # the daemon's output — its schema line, then its host line — and the
  # second of those is the readiness signal (``t_m21_point_in_time_queries``
  # waits for the same lines).
  var line = ""
  while result.startup.len < 10 and
      result.daemon.outputStream.readLine(line):
    result.startup.add(line)
    if line.startsWith("runquota observation store") and
        "hardware profile" in line:
      break
  putEnv("RUNQUOTA_SOCKET", result.socketPath)
  delEnv("RUNQUOTA_CLASS")

proc daemonOutput(fixture: Fixture): string =
  "runquotad startup output:\n" & fixture.startup.join("\n")

proc stop(fixture: var Fixture) =
  if fixture.daemon.running:
    fixture.daemon.terminate()
    discard fixture.daemon.waitForExit(5000)
  if fixture.daemon.running:
    fixture.daemon.kill()
    discard fixture.daemon.waitForExit(5000)
  fixture.daemon.close()
  if fixture.previousSocket.len > 0:
    putEnv("RUNQUOTA_SOCKET", fixture.previousSocket)
  else:
    delEnv("RUNQUOTA_SOCKET")
  removeDir(fixture.root)

proc recordRun(gitCommit, gitBranch: string;
               executions: openArray[tuple[testId: string;
                 status: TestHistoryStatus; durationMs: int]]) =
  ## One runner session: one execution per entry, written through the
  ## same reporter ``repro_test_runner`` uses. ``durationMs < 0`` is "no
  ## duration reported".
  var reporter: HistoryReporter
  doAssert open(addr reporter, gitCommit = gitCommit, gitBranch = gitBranch),
    "the fixture daemon did not accept a session"
  defer: close(addr reporter)
  for execution in executions:
    var lease = acquireLease(addr reporter, execution.testId)
    doAssert lease.captured, "the fixture daemon queued " & execution.testId
    let failed = execution.status in {thsFail, thsTimeout, thsLeak}
    # A REAL CHILD, because the lease records a process: the daemon
    # composes the spine row from a started, running and finished one.
    # THE CHILD WAITS ON ITS STDIN UNTIL ``markRunning`` HAS RETURNED, so
    # the daemon is never told about a process that has already exited —
    # an ordering, not a sleep.
    markStarting(addr reporter, lease)
    let child = startProcess("/bin/sh",
      args = ["-c", "read line; exit " & (if failed: "1" else: "0")])
    markRunning(addr reporter, lease, uint64(max(child.processID, 0)), 0'u64)
    child.inputStream.write("go\n")
    child.inputStream.close()
    let exitCode = child.waitForExit()
    child.close()
    finishExecution(addr reporter, lease, TestExecutionOutcome(
      exitCode: exitCode, processCount: 1))
    doAssert lease.captured, "the fixture daemon refused the execution of " &
      execution.testId
    recordRows(addr reporter, lease, GenericTestFacts(
      testId: execution.testId, suite: "reader",
      status: execution.status,
      durationMs: max(execution.durationMs, 0),
      durationKnown: execution.durationMs >= 0,
      attempt: 1), CodetracerTestFacts())
    releaseLease(addr reporter, lease)

proc waitForRows(atLeast: int): seq[GenericTestRow] =
  ## The observation writer drains on a tick; poll for a MINIMUM, which
  ## cannot turn an absent row into a present one.
  let deadline = epochTime() + 90.0
  while epochTime() < deadline:
    let history = readSchedulingHistory()
    if history.answered and history.rows.len >= atLeast:
      return history.rows
    sleep(150)
  readSchedulingHistory().rows

suite "M21 the stats reader over a real daemon":

  test "revision, start time and duration decode as the reader documents":
    var fixture = startFixture()
    defer: stop(fixture)
    recordRun("0123456789abcdef", "main", [
      (testId: "reader::committed", status: thsPass, durationMs: 40)])
    # A run that knows its BRANCH and not its commit: the store holds a
    # NULL ``git_commit`` beside ``git_branch = feature``.
    recordRun("", "feature", [
      (testId: "reader::branch-only", status: thsPass, durationMs: -1)])
    let rows = waitForRows(2)
    checkpoint(daemonOutput(fixture))
    check rows.len == 2

    let committed = rows.filterIt(it.testId == "reader::committed")
    check committed.len == 1
    if committed.len == 1:
      check committed[0].revisionKnown
      check committed[0].gitCommit == "0123456789abcdef"
      check committed[0].gitBranch == "main"
      check committed[0].durationKnown
      check committed[0].durationMs == 40
      check committed[0].startedAtKnown
      check committed[0].startedAtUnixMillis > 0

    let branchOnly = rows.filterIt(it.testId == "reader::branch-only")
    check branchOnly.len == 1
    if branchOnly.len == 1:
      check not branchOnly[0].revisionKnown
      check branchOnly[0].gitCommit == ""
      check branchOnly[0].gitBranch == "feature"
      check not branchOnly[0].durationKnown
      check branchOnly[0].startedAtKnown
      # And what ``stats last-pass`` makes of it: revision UNKNOWN.
      let answer = lastPass(rows, "reader::branch-only")
      check answer.found
      check not answer.revisionKnown
      check answer.revision == RevisionUnknown
      check answer.branch == "feature"
      check answer.startedAtKnown

  test "the window counts every row read; --runs narrows only the statistic":
    var fixture = startFixture()
    defer: stop(fixture)
    # Pass, then fail: flaky over the whole history, and NOT flaky over a
    # one-execution window, whose only execution is the failure.
    recordRun("0123456789abcdef", "main", [
      (testId: "reader::window", status: thsPass, durationMs: 10),
      (testId: "reader::window", status: thsFail, durationMs: 10)])
    let rows = waitForRows(2)
    checkpoint(daemonOutput(fixture))
    check rows.len == 2

    let whole = runTestStatsQuery("flaky", asJson = true)
    check whole.exitCode == 0
    check whole.json["window"]["state"].getStr() == "known"
    check whole.json["window"]["rowCount"].getInt() == 2
    check whole.json["rows"].len == 1

    let narrowed = runTestStatsQuery("flaky", asJson = true, runs = 1)
    check narrowed.exitCode == 0
    check narrowed.json["window"]["rowCount"].getInt() == 2
    check narrowed.json["rows"].len == 0
