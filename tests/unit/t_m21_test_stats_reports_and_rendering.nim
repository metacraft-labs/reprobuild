## M20/M21: the parts of ``repro_test_stats`` that
## ``t_m21_history_fed_scheduling`` leaves unpinned — the OS-6 window,
## ``stats flaky`` and ``stats duration`` arithmetic, the JSON documents
## and their text renderings, and the query entry point's answer when no
## daemon is reachable.
##
## **WHY THIS FILE EXISTS.** A mutation pass over the library (see
## ``docs/mutation-registers/2026-12-10-repro-test-stats.md``) found that
## its unit suite let through every change to these surfaces: a flaky
## report that listed permanently red tests, a duration report whose p99
## was its p90, a window that rendered "no daemon answered" as "the store
## is empty", a JSON document that dropped its disagreements. Each test
## below names the promise it holds — the docstring or ``docs/stats.md``
## sentence — rather than the mutation that motivated it, so it stays
## meaningful when the code is rewritten.
##
## NO MOCKS, the same as its sibling: ``GenericTestRow`` is the decoded
## row type ``readGenericTestRows`` produces, every duration is a literal,
## and every proc called is the one the runner calls. The no-daemon cases
## point ``RUNQUOTA_SOCKET`` at a path nothing listens on, which is the
## real "no daemon" condition rather than a stand-in for it.

import std/[json, os, sequtils, strutils, tables, unittest]

import repro_test_stats

proc row(testId, status, host: string; startedAt: int64;
         durationMs = -1; commit = ""): GenericTestRow =
  ## One execution. ``durationMs < 0`` means the runner reported none.
  result = GenericTestRow(
    executionId: testId & "@" & host & "@" & $startedAt,
    hostId: host,
    profileId: "profile-" & host,
    testId: testId,
    suite: "m21",
    status: status,
    attempt: 1,
    startedAtUnixMillis: startedAt,
    startedAtKnown: true)
  if durationMs >= 0:
    result.durationMs = durationMs
    result.durationKnown = true
  if commit.len > 0:
    result.gitCommit = commit
    result.gitBranch = "main"
    result.revisionKnown = true

proc ids(entries: seq[FlakyEntry]): seq[string] = entries.mapIt(it.testId)
proc ids(entries: seq[DurationEntry]): seq[string] = entries.mapIt(it.testId)

const
  HostA = "host-aaaa"
  HostB = "host-bbbb"

suite "the OS-6 window carried by every answer":

  test "no daemon, an empty store and a known store are three states":
    ## ``windowFor``: "AN EMPTY WINDOW IS NEVER RENDERED AS ZEROS. 'No
    ## daemon answered' and 'a daemon answered and knows nothing' are
    ## different states."
    check windowFor(@[], daemonAnswered = false).state == "unavailable"
    check windowFor(@[], daemonAnswered = true).state == "empty"
    let one = windowFor(@[row("t::a", "pass", HostA, 1_000)], true)
    check one.state == "known"
    check one.rowCount == 1
    let two = windowFor(@[row("t::a", "pass", HostA, 1_000),
      row("t::b", "fail", HostA, 2_000)], true)
    check two.state == "known"
    check two.rowCount == 2

  test "hosts and profiles are listed once each, sorted, and no host is not a host":
    var hostless = row("t::c", "pass", "", 4_000)
    hostless.profileId = ""
    let window = windowFor(@[
      row("t::a", "pass", HostB, 1_000),
      row("t::b", "pass", HostA, 2_000),
      row("t::a", "fail", HostB, 3_000),
      hostless], true)
    check window.rowCount == 4
    check window.hostIds == @[HostA, HostB]
    check window.profileIds == @["profile-" & HostA, "profile-" & HostB]

suite "stats flaky: both passed and failed in the window":

  test "a test that only failed is broken and one that only passed is fine":
    ## docs/stats.md: "A test that only ever failed is broken, not flaky,
    ## and is not listed."
    let report = flakyReport(@[
      row("t::broken", "fail", HostA, 1_000),
      row("t::broken", "fail", HostA, 2_000),
      row("t::healthy", "pass", HostA, 1_000),
      row("t::healthy", "pass", HostA, 2_000),
      row("t::flaky", "pass", HostA, 1_000),
      row("t::flaky", "fail", HostA, 2_000)])
    check report.ids == @["t::flaky"]

  test "xfail is not a failure, xpass is a pass, skip is no verdict":
    ## ``FailingStatuses``: "``xfail`` IS NOT ONE ... ``skip`` is not one
    ## either: a skipped case produced no verdict at all, so it is neither
    ## a pass nor a failure and must not dilute the denominator."
    let report = flakyReport(@[
      row("t::expected", "pass", HostA, 1_000),
      row("t::expected", "xfail", HostA, 2_000),
      row("t::xpass", "xpass", HostA, 1_000),
      row("t::xpass", "fail", HostA, 2_000),
      row("t::skipped", "pass", HostA, 1_000),
      row("t::skipped", "fail", HostA, 2_000),
      row("t::skipped", "skip", HostA, 3_000),
      row("t::skipped", "skip", HostA, 4_000)])
    check report.ids.len == 2
    check "t::expected" notin report.ids
    let xpass = report.filterIt(it.testId == "t::xpass")
    check xpass.len == 1
    check xpass[0].runs == 2
    check xpass[0].failures == 1
    let skipped = report.filterIt(it.testId == "t::skipped")
    check skipped.len == 1
    check skipped[0].runs == 2
    check skipped[0].failures == 1

  test "timeout and leak are failures":
    let report = flakyReport(@[
      row("t::timeout", "pass", HostA, 1_000),
      row("t::timeout", "timeout", HostA, 2_000),
      row("t::leak", "pass", HostA, 1_000),
      row("t::leak", "leak", HostA, 2_000)])
    check report.ids == @["t::leak", "t::timeout"]
    check report.allIt(it.failures == 1 and it.runs == 2)

  test "the percentage is the failure share, worst first, ties by test id":
    let report = flakyReport(@[
      row("t::mostly-green", "pass", HostA, 1_000),
      row("t::mostly-green", "pass", HostA, 2_000),
      row("t::mostly-green", "pass", HostA, 3_000),
      row("t::mostly-green", "fail", HostA, 4_000),
      row("t::even-b", "pass", HostA, 1_000),
      row("t::even-b", "fail", HostA, 2_000),
      row("t::mostly-red", "pass", HostA, 1_000),
      row("t::mostly-red", "fail", HostA, 2_000),
      row("t::mostly-red", "fail", HostA, 3_000),
      row("t::mostly-red", "fail", HostA, 4_000),
      row("t::even-a", "fail", HostA, 1_000),
      row("t::even-a", "pass", HostA, 2_000)])
    check report.ids == @["t::mostly-red", "t::even-a", "t::even-b",
      "t::mostly-green"]
    check report[0].runs == 4
    check report[0].failures == 3
    check report[0].flakePercent == 75.0
    check report[1].flakePercent == 50.0
    check report[3].runs == 4
    check report[3].failures == 1
    check report[3].flakePercent == 25.0

suite "stats duration: over the durations the runners reported":

  test "nearest-rank percentiles and the mean, to the millisecond":
    ## ``percentileMs``: nearest-rank over the measured sample. Ten
    ## samples, fed in shuffled order, plus one execution that reported no
    ## duration and so is not a sample.
    var rows: seq[GenericTestRow] = @[]
    var at = 1_000'i64
    for ms in [700, 100, 1_000, 300, 900, 200, 600, 400, 800, 500]:
      rows.add(row("t::spread", "pass", HostA, at, durationMs = ms))
      at += 1_000
    rows.add(row("t::spread", "pass", HostA, at))
    let report = durationReport(rows)
    check report.len == 1
    let entry = report[0]
    check entry.samples == 10
    check entry.meanMs == 550.0
    check entry.medianMs == 500 # rank ceil(0.5 * 10) = 5
    check entry.p90Ms == 900 # rank ceil(0.9 * 10) = 9
    check entry.p99Ms == 1_000 # rank ceil(0.99 * 10) = 10

  test "a test with no reported duration is listed with no samples, not a zero mean":
    ## ``DurationEntry``: "A test whose runner reports no duration has no
    ## duration statistics, and says so with ``samples == 0``."
    let report = durationReport(@[
      row("t::untimed", "pass", HostA, 1_000),
      row("t::timed", "pass", HostA, 1_000, durationMs = 40)])
    check report.ids == @["t::timed", "t::untimed"]
    check report[1].samples == 0

  test "slowest mean first, ties by test id":
    let report = durationReport(@[
      row("t::fast", "pass", HostA, 1_000, durationMs = 100),
      row("t::tie-b", "pass", HostA, 1_000, durationMs = 200),
      row("t::slow", "pass", HostA, 1_000, durationMs = 300),
      row("t::tie-a", "pass", HostA, 1_000, durationMs = 200)])
    check report.ids == @["t::slow", "t::tie-a", "t::tie-b", "t::fast"]

suite "stats last-pass: the fields of the answer":

  test "the answer names the host, the profile and whether the time is known":
    let answer = lastPass(@[
      row("t::p", "pass", HostA, 1_000, commit = "rev-1"),
      row("t::p", "pass", HostB, 2_000, commit = "rev-2"),
      row("t::p", "fail", HostA, 3_000, commit = "rev-3")], "t::p")
    check answer.found
    check answer.hostId == HostB
    check answer.profileId == "profile-" & HostB
    check answer.startedAtKnown
    check answer.startedAtUnixMillis == 2_000
    check answer.revision == "rev-2"

suite "stats new-failures: the entries and their order":

  test "an entry counts its failures, not its executions, and carries the MOST RECENT pass":
    let rows = @[
      row("t::r", "pass", HostA, 1_000, commit = "rev-1"),
      row("t::r", "pass", HostA, 2_000, commit = "rev-2"),
      row("t::r", "skip", HostA, 2_500, commit = "rev-2"),
      row("t::r", "fail", HostA, 3_000, commit = "rev-3"),
      row("t::r", "timeout", HostA, 4_000, commit = "rev-3")]
    let report = newFailureReport(rows)
    check report.pooled.len == 1
    let pooled = report.pooled[0]
    # NewFailureEntry.hostId: "Empty on a POOLED entry."
    check pooled.hostId == ""
    check pooled.age == faNew
    check pooled.executions == 5
    check pooled.failures == 2
    check pooled.lastPassKnown
    check pooled.lastPassUnixMillis == 2_000
    check pooled.lastPassRevision == "rev-2"
    check pooled.lastPassRevisionKnown
    check report.perHost.len == 1
    let onA = report.perHost[0]
    check onA.hostId == HostA
    check onA.executions == 5
    check onA.failures == 2
    check onA.lastPassKnown
    check onA.lastPassUnixMillis == 2_000
    check onA.lastPassRevision == "rev-2"

  test "hosts, both partitions and the disagreements are sorted whatever the input order":
    ## Two tests of the same shape — pass on A, then a failure on B —
    ## given host B first and the later test id first.
    let rows = @[
      row("t::zeta", "fail", HostB, 2_000, commit = "rev-2"),
      row("t::zeta", "pass", HostA, 1_000, commit = "rev-1"),
      row("t::alpha", "fail", HostB, 2_000, commit = "rev-2"),
      row("t::alpha", "pass", HostA, 1_000, commit = "rev-1")]
    let report = newFailureReport(rows)
    check report.hostIds == @[HostA, HostB]
    check report.pooled.mapIt(it.testId) == @["t::alpha", "t::zeta"]
    check report.perHost.mapIt(it.testId & "@" & it.hostId) ==
      @["t::alpha@" & HostB, "t::zeta@" & HostB]
    check report.disagreements.mapIt(it.testId & "@" & it.hostId) == @[
      "t::alpha@" & HostA, "t::alpha@" & HostB,
      "t::zeta@" & HostA, "t::zeta@" & HostB]

  test "a disagreement says which host, whether it is failing there, and both ages":
    let report = newFailureReport(@[
      row("t::split", "pass", HostA, 1_000, commit = "rev-1"),
      row("t::split", "fail", HostB, 2_000, commit = "rev-2")])
    check report.disagreements.len == 2
    for item in report.disagreements:
      check item.hostId in item.detail
      case item.kind
      of dkNotFailingEverywhere:
        check item.hostId == HostA
        check not item.hostFailing
      of dkAgeDiffers:
        check item.hostId == HostB
        check item.hostFailing
        check $faNew in item.detail
        check $faLongStanding in item.detail

suite "adaptive timeouts: the documented defaults and the cap":

  test "the defaults docs/stats.md documents":
    ## "Defaults are metric ``p99``, multiplier ``3.0``, minimum ``5s``,
    ## window ``20`` executions per test", and "Both are off unless asked
    ## for".
    let config = defaultAdaptiveTimeoutConfig()
    check not config.enabled
    check config.metric == tmP99
    check config.multiplier == 3.0
    check config.minimumMs == 5_000
    check config.runs == 20

  test "the fallback is capped at the global timeout like any other answer":
    ## docs/stats.md: "capped at ``--test-timeout``". A configured
    ## fallback above the ceiling must not give an unseen test more time
    ## than any seen one may have.
    var config = defaultAdaptiveTimeoutConfig()
    config.fallbackMs = 90_000
    config.globalTimeoutMs = 60_000
    let answer = adaptiveTimeoutFor(
      DurationEntry(testId: "t::new", samples: 0), config)
    check answer.timeoutMs == 60_000

  test "the answer reports the metric value it was derived from":
    var config = defaultAdaptiveTimeoutConfig()
    let answer = adaptiveTimeoutFor(DurationEntry(testId: "t::m",
      samples: 3, meanMs: 1_000.0, medianMs: 900, p90Ms: 4_000,
      p99Ms: 4_200), config)
    check answer.metricMs == 4_200
    check answer.timeoutMs == 12_600
    check answer.source == tsHistory

  test "adaptiveTimeouts reads only the last ``runs`` executions of each test":
    var config = defaultAdaptiveTimeoutConfig()
    config.runs = 2
    let rows = @[
      row("t::drift", "pass", HostA, 1_000, durationMs = 30_000),
      row("t::drift", "pass", HostA, 2_000, durationMs = 30_000),
      row("t::drift", "pass", HostA, 3_000, durationMs = 1_000),
      row("t::drift", "pass", HostA, 4_000, durationMs = 1_000)]
    let answers = adaptiveTimeouts(rows, ["t::drift"], config)
    check answers.len == 1
    check answers[0].samples == 2
    check answers[0].metricMs == 1_000
    check answers[0].timeoutMs == 5_000
    check answers[0].source == tsMinimum

suite "duration sharding: the edges of the input":

  test "a shard count below one is one shard":
    var estimates = initTable[string, int]()
    estimates["a"] = 10
    for strategy in [ssCount, ssDuration]:
      let plan = planShards(@["a", "b"], estimates, 0, strategy)
      check plan.assignment == @[0, 0]
      check plan.shardEstimateMs.len == 1

  test "durationEstimates honours its per-test window":
    let rows = @[
      row("t::w", "pass", HostA, 1_000, durationMs = 10_000),
      row("t::w", "pass", HostA, 2_000, durationMs = 10_000),
      row("t::w", "pass", HostA, 3_000, durationMs = 50)]
    check durationEstimates(rows, runs = 1)["t::w"] == 50
    check durationEstimates(rows)["t::w"] == 10_000

suite "the JSON documents":

  setup:
    let rows = @[
      row("t::one", "pass", HostA, 1_000, durationMs = 100, commit = "rev-1"),
      row("t::one", "fail", HostB, 2_000, durationMs = 300, commit = "rev-2"),
      row("t::red", "fail", HostA, 1_500, durationMs = 200, commit = "rev-1")]
    let window = windowFor(rows, true)

  test "every document carries its schema id and command":
    let docs = @[
      (flakyJson(flakyReport(rows), window), "flaky", "stats flaky"),
      (durationJson(durationReport(rows), window), "duration",
       "stats duration"),
      (lastPassJson(lastPass(rows, "t::one"), window), "last-pass",
       "stats last-pass"),
      (newFailuresJson(newFailureReport(rows), window), "new-failures",
       "stats new-failures")]
    for (node, name, command) in docs:
      checkpoint(name)
      check node["schemaId"].getStr() == "reprobuild.test-stats." & name & ".v1"
      check node["command"].getStr() == command
      check node["window"]["state"].getStr() == "known"
      check node["window"]["rowCount"].getInt() == 3
      check node["window"]["hostIds"].to(seq[string]) == @[HostA, HostB]
      check node["window"]["profileIds"].to(seq[string]) ==
        @["profile-" & HostA, "profile-" & HostB]

  test "the duration document's figures are the report's figures":
    let node = durationJson(durationReport(@[
      row("t::d", "pass", HostA, 1_000, durationMs = 100),
      row("t::d", "pass", HostA, 2_000, durationMs = 200),
      row("t::d", "pass", HostA, 3_000, durationMs = 900)]), window)
    let first = node["rows"][0]
    check first["testId"].getStr() == "t::d"
    check first["samples"].getInt() == 3
    check first["medianMs"].getInt() == 200
    check first["p90Ms"].getInt() == 900
    check first["p99Ms"].getInt() == 900
    check first["meanMs"].getFloat() == 400.0

  test "the duration document keeps p90 apart from p99":
    var many: seq[GenericTestRow] = @[]
    for i in 1 .. 10:
      many.add(row("t::d", "pass", HostA, int64(i * 1_000),
        durationMs = i * 100))
    let first = durationJson(durationReport(many), window)["rows"][0]
    check first["p90Ms"].getInt() == 900
    check first["p99Ms"].getInt() == 1_000

  test "the last-pass document keeps found, everSeen, revision and branch apart":
    let passed = lastPassJson(lastPass(rows, "t::one"), window)
    check passed["found"].getBool()
    check passed["everSeen"].getBool()
    check passed["revision"].getStr() == "rev-1"
    check passed["revisionKnown"].getBool()
    check passed["branch"].getStr() == "main"
    check passed["hostId"].getStr() == HostA
    check passed["timestampUnixMs"].getBiggestInt() == 1_000
    let red = lastPassJson(lastPass(rows, "t::red"), window)
    check not red["found"].getBool()
    check red["everSeen"].getBool()
    check red["revision"].getStr() == RevisionUnknown

  test "the new-failures document carries both partitions, the ages and the disagreements":
    let report = newFailureReport(rows)
    let node = newFailuresJson(report, window)
    check node["hostIds"].to(seq[string]) == @[HostA, HostB]
    check node["pooled"].len == report.pooled.len
    check node["perHost"].len == report.perHost.len
    check node["disagreements"].len == report.disagreements.len
    check report.disagreements.len > 0
    var ages = initTable[string, string]()
    for entry in node["pooled"]:
      ages[entry["testId"].getStr()] = entry["age"].getStr()
    check ages["t::one"] == "new"
    check ages["t::red"] == "long-standing"
    for i, item in node["disagreements"].getElems():
      check item["kind"].getStr() == $report.disagreements[i].kind
      check item["hostId"].getStr() == report.disagreements[i].hostId
      check item["detail"].getStr() == report.disagreements[i].detail

suite "the text renderings":

  test "an unavailable or empty window is said in words, for every command":
    for answered in [false, true]:
      let window = windowFor(@[], answered)
      let state = window.state
      checkpoint(state)
      check renderFlakyText(flakyJson(@[], window)) ==
        "Flaky tests: " & state & "\n"
      check renderDurationText(durationJson(@[], window)) ==
        "Duration statistics: " & state & "\n"
      check renderLastPassText(lastPassJson(lastPass(@[], "t::x"), window)) ==
        "Last pass for t::x: " & state & "\n"
      check renderNewFailuresText(newFailuresJson(newFailureReport(@[]),
        window)) == "New failures: " & state & "\n"

  test "last-pass says never-ran, never-passed and passed differently":
    let rows = @[
      row("t::one", "pass", HostB, 3_000, commit = "rev-newpass"),
      row("t::one", "fail", HostB, 4_000, commit = "rev-newest"),
      row("t::red", "fail", HostA, 1_000),
      row("t::red", "timeout", HostA, 2_000)]
    let window = windowFor(rows, true)
    proc text(testId: string): string =
      renderLastPassText(lastPassJson(lastPass(rows, testId), window))
    check text("t::nosuch") == "Last pass for t::nosuch: no execution of " &
      "this test in the window (4 executions of other tests)\n"
    check text("t::red") == "Last pass for t::red: NEVER PASSED in the " &
      "window (2 executions, all non-passing)\n"
    check text("t::one") == "Last pass for t::one: at 3000ms, revision " &
      "rev-newpass, host " & HostB & " (2 executions in window)\n"

  test "new-failures says 'none' for an empty partition and prints the disagreements":
    let green = @[row("t::green", "pass", HostA, 1_000)]
    check renderNewFailuresText(newFailuresJson(newFailureReport(green),
      windowFor(green, true))) ==
      "Current failures (1 executions across 1 host(s)):\n" &
      "  pooled:\n    none\n  per host:\n    none\n"
    let split = @[
      row("t::split", "pass", HostA, 1_000, commit = "rev-1"),
      row("t::split", "fail", HostB, 2_000, commit = "rev-2")]
    let report = newFailureReport(split)
    let text = renderNewFailuresText(newFailuresJson(report,
      windowFor(split, true)))
    check "POOLED ANSWER DISAGREES WITH PER-HOST:\n" in text
    for item in report.disagreements:
      check ("    t::split: " & item.detail & "\n") in text
    check ("    " & HostB & "  t::split   long-standing\n") in text

  test "flaky prints failures over runs and the share to one decimal":
    let rows = @[
      row("t::a", "pass", HostA, 1_000),
      row("t::a", "pass", HostA, 2_000),
      row("t::a", "fail", HostA, 3_000)]
    let node = flakyJson(flakyReport(rows), windowFor(rows, true))
    check renderFlakyText(node) ==
      "Flaky tests (3 executions, hosts 1):\n" &
      "  t::a   1/3 failures (33.3% flaky)\n"

  test "duration prints every statistic":
    let rows = @[
      row("t::d", "pass", HostA, 1_000, durationMs = 100),
      row("t::d", "pass", HostA, 2_000, durationMs = 300)]
    check renderDurationText(durationJson(durationReport(rows),
      windowFor(rows, true))) ==
      "Duration statistics (2 executions):\n" &
      "  t::d   samples=2 mean=200.0ms median=100ms p90=300ms p99=300ms\n"

suite "the query entry point with no daemon":

  ## OS-4: "A MISSING DAEMON IS NOT AN ERROR ... and is not an empty
  ## result either: the window says ``unavailable``, and the exit code
  ## stays 0." ``RUNQUOTA_SOCKET`` names a path in a fresh directory, so
  ## nothing can be listening there.
  setup:
    let noDaemonDir = getTempDir() / ("repro-test-stats-nodaemon-" &
      $getCurrentProcessId())
    createDir(noDaemonDir)
    putEnv("RUNQUOTA_SOCKET", noDaemonDir / "absent.sock")
    delEnv("RUNQUOTA_CLASS")

  teardown:
    removeDir(noDaemonDir)

  test "every query answers 'unavailable' and exits 0":
    for subcommand in ["flaky", "duration", "new-failures"]:
      checkpoint(subcommand)
      let answer = runTestStatsQuery(subcommand, asJson = false)
      check answer.exitCode == 0
      check answer.json["window"]["state"].getStr() == "unavailable"
      check answer.text.endsWith(": unavailable\n")
    let lastPassAnswer = runTestStatsQuery("last-pass", asJson = false,
      target = "t::x")
    check lastPassAnswer.exitCode == 0
    check lastPassAnswer.text == "Last pass for t::x: unavailable\n"

  test "--json prints the document itself":
    let answer = runTestStatsQuery("flaky", asJson = true)
    check answer.exitCode == 0
    check answer.text == pretty(answer.json) & "\n"
    check parseJson(answer.text)["schemaId"].getStr() ==
      "reprobuild.test-stats.flaky.v1"

  test "last-pass with no test id and an unknown subcommand are usage errors":
    let missing = runTestStatsQuery("last-pass", asJson = false)
    check missing.exitCode == 2
    check missing.json.hasKey("error")
    check missing.text == "stats last-pass needs a test id\n"
    let unknown = runTestStatsQuery("slowest", asJson = false)
    check unknown.exitCode == 2
    check unknown.json.hasKey("error")
    check "slowest" in unknown.text

  test "the schedulers are told the daemon did not answer":
    ## ``readSchedulingHistory``: "``answered`` FALSE IS NOT AN EMPTY
    ## HISTORY."
    let history = readSchedulingHistory()
    check not history.answered
    check history.rows.len == 0
