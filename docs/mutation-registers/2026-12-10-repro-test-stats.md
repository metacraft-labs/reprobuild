# Mutation register — `libs/repro_test_stats`

**What is under test.** `libs/repro_test_stats/src/repro_test_stats.nim`: the
framework-neutral reader of `ext_test_execution` (`readGenericTestRows`), the
OS-6 window, `stats flaky` / `duration` / `last-pass` / `new-failures` and
their JSON documents and text renderings, the adaptive-timeout and
duration-sharding schedulers, and the `runTestStatsQuery` /
`readSchedulingHistory` entry points. The promises the mutants are judged
against are the module's own docstrings and `docs/stats.md`.

**Outcome.** 108 mutants. Before: **25 killed / 83 survived**
(23%). After the tests added with this register: **100 killed /
8 survived** (93%), and every survivor is equivalent or
changes only behaviour nothing promises (8 listed below with the
reason). Measured on 2026-12-10: the "before" column at `2075be954a`, the
"after" column at `02af42235a`, a commit since rebased unchanged as
`e9486a6` (the rebase onto `721b015` touched neither the target nor any of the
three test sources below, which are byte-identical in both).

**How to re-measure one leg.** Each row below names the exact text replaced
(`replace`, which occurs exactly once in the target) and its replacement
(`with`), both written as JSON string bodies: `\n` is a newline, `\"` a
double quote and `\\` a backslash (decode with `json.loads('"' + text + '"')`).
From the repository root, in the dev shell:

```
cp <target> /tmp/leg.bak && sha256sum <target>          # record first
# apply the replacement (python3 str.replace, not a regex)
nim c <flags> --out:/tmp/leg-bin <test source> && /tmp/leg-bin   # must FAIL for a killed leg
cp /tmp/leg.bak <target> && sha256sum <target>          # must match the first hash
```

Restoration is by file copy against the hash recorded first, never by
re-editing. A leg is **killed** when the first binary in the order
`SCHED`, `REPORTS`, `READER` fails to compile or exits non-zero; the column
names that binary and, for the after pass, the case(s) that went red.

| short name | test source | nim flags |
|---|---|---|
| `SCHED` | `tests/unit/t_m21_history_fed_scheduling.nim` | (none) |
| `REPORTS` | `tests/unit/t_m21_test_stats_reports_and_rendering.nim` | (none) |
| `READER` | `tests/integration/t_m21_test_stats_reader_over_a_real_daemon.nim` | `--threads:on`; needs a `runquotad` built from `runquota` (`RUNQUOTAD_BIN`, `PATH` or `$RUNQUOTA_SRC/build/bin`) that can load `libsqlite3` |

The target is `libs/repro_test_stats/src/repro_test_stats.nim` for every leg.
The "before" pass ran `SCHED` only, which is the module's whole unit suite at
the base; `t_m20_second_runner_generic_layer` and `t_m21_point_in_time_queries`
drive a prebuilt `build/bin/repro_test_runner` as a subprocess, so a mutation
of this library reaches them only after relinking that binary, and they were
not part of either per-mutant pass.


## reader

| id | mutation | replace | with | before | after |
|---|---|---|---|---|---|
| R01 | NullMarker check dropped for revision values | `if i >= entry.values.len or entry.values[i] == NullMarker:` | `if i >= entry.values.len:` | survived | killed `READER`: revision, start time and duration decode as the reader documents |
| R02 | revisionKnown set from branch instead of commit | `row.revisionKnown = row.gitCommit.len > 0` | `row.revisionKnown = row.gitBranch.len > 0` | survived | killed `READER`: revision, start time and duration decode as the reader documents |
| R03 | duration NULL marker accepted | `if duration.len > 0 and duration != NullMarker:` | `if duration.len > 0:` | survived | survived — equivalent: `parseInt("~")` raises `ValueError`, which the same block catches, so a NULL duration still reads back with `durationKnown = false`. |
| R04 | default attempt 0 instead of 1 | `      status: values.getOrDefault(\"status\"),\n      attempt: 1)` | `      status: values.getOrDefault(\"status\"),\n      attempt: 0)` | survived | survived — equivalent in practice: both sanctioned writers (`ct_test_history` and `repro_test_adapters`) always write `attempt` as a non-NULL integer, so the default is unreachable; and no report reads `attempt`. |
| R05 | rows with NULL test id kept | `if row.testId.len > 0 and row.testId != NullMarker:` | `if row.testId.len > 0:` | survived | survived — equivalent in practice: `test_id` is written as text by both writers and is a required column, so a NULL `test_id` cannot reach the reader. |
| R06 | startedAtKnown never set | `      row.startedAtKnown = true\n    if revisions` | `      row.startedAtKnown = false\n    if revisions` | survived | killed `READER`: revision, start time and duration decode as the reader documents |

## window

| id | mutation | replace | with | before | after |
|---|---|---|---|---|---|
| W01 | host ids not sorted | `  result.hostIds.sort()\n  result.profileIds.sort()` | `  result.profileIds.sort()` | survived | killed `REPORTS`: hosts and profiles are listed once each, sorted, and no host is not a host |
| W02 | profile ids not sorted | `  result.hostIds.sort()\n  result.profileIds.sort()` | `  result.hostIds.sort()` | survived | killed `REPORTS`: hosts and profiles are listed once each, sorted, and no host is not a host |
| W03 | empty host id admitted | `if row.hostId.len > 0 and row.hostId notin result.hostIds:\n      result.hostIds.add(row.hostId)\n    if row.profileId` | `if row.hostId notin result.hostIds:\n      result.hostIds.add(row.hostId)\n    if row.profileId` | survived | killed `REPORTS`: hosts and profiles are listed once each, sorted, and no host is not a host |
| W04 | duplicate host ids admitted | `if row.hostId.len > 0 and row.hostId notin result.hostIds:\n      result.hostIds.add(row.hostId)\n    if row.profileId` | `if row.hostId.len > 0:\n      result.hostIds.add(row.hostId)\n    if row.profileId` | survived | killed `REPORTS`: hosts and profiles are listed once each, sorted, and no host is not a host; every document carries its schema id and command; flaky prints failures over runs and the share to one decimal |
| W05 | state empty vs known swapped | `    elif rows.len == 0: \"empty\"` | `    elif rows.len <= 1: \"empty\"` | survived | killed `REPORTS`: no daemon, an empty store and a known store are three states; new-failures says 'none' for an empty partition and prints the disagreements |
| W06 | unavailable reported as empty | `    if not daemonAnswered: \"unavailable\"` | `    if not daemonAnswered: \"empty\"` | survived | killed `REPORTS`: no daemon, an empty store and a known store are three states; every query answers 'unavailable' and exits 0 |
| W07 | rowCount off by one | `  result.rowCount = rows.len\n` | `  result.rowCount = rows.len - 1\n` | survived | killed `REPORTS`: no daemon, an empty store and a known store are three states; hosts and profiles are listed once each, sorted, and no host is not a host; every document carries its schema id and command |

## flaky

| id | mutation | replace | with | before | after |
|---|---|---|---|---|---|
| F01 | only-failing test counted as flaky | `    if passed > 0 and failed > 0:` | `    if failed > 0:` | survived | killed `REPORTS`: a test that only failed is broken and one that only passed is fine |
| F02 | only-passing test counted as flaky | `    if passed > 0 and failed > 0:` | `    if passed > 0:` | survived | killed `REPORTS`: a test that only failed is broken and one that only passed is fine; xfail is not a failure, xpass is a pass, skip is no verdict |
| F03 | xfail counted as failure | `const FailingStatuses* = [\"fail\", \"timeout\", \"leak\"]` | `const FailingStatuses* = [\"fail\", \"timeout\", \"leak\", \"xfail\"]` | survived | killed `REPORTS`: xfail is not a failure, xpass is a pass, skip is no verdict |
| F04 | xpass not counted as pass | `const PassingStatuses* = [\"pass\", \"xpass\"]` | `const PassingStatuses* = [\"pass\"]` | killed `SCHED` | killed `SCHED`: xfail is not a pass and skip is not a verdict |
| F05 | skip counted in the denominator | `    elif row.status in FailingStatuses:\n      inc failures[row.testId]` | `    else:\n      inc failures[row.testId]` | survived | killed `REPORTS`: xfail is not a failure, xpass is a pass, skip is no verdict |
| F06 | flakePercent uses passes | `flakePercent: 100.0 * float(failed) / float(total)))` | `flakePercent: 100.0 * float(passed) / float(total)))` | survived | killed `REPORTS`: the percentage is the failure share, worst first, ties by test id; flaky prints failures over runs and the share to one decimal |
| F07 | sorted ascending by percent | `    if a.flakePercent > b.flakePercent: -1\n    elif a.flakePercent < b.flakePercent: 1` | `    if a.flakePercent < b.flakePercent: -1\n    elif a.flakePercent > b.flakePercent: 1` | survived | killed `REPORTS`: the percentage is the failure share, worst first, ties by test id |
| F08 | tie-break by test id reversed | `    else: cmp(a.testId, b.testId))\n\nproc percentileMs` | `    else: cmp(b.testId, a.testId))\n\nproc percentileMs` | survived | killed `REPORTS`: timeout and leak are failures; the percentage is the failure share, worst first, ties by test id |
| F09 | runs counts failures only | `        runs: total,` | `        runs: failed,` | survived | killed `REPORTS`: xfail is not a failure, xpass is a pass, skip is no verdict; timeout and leak are failures; the percentage is the failure share, worst first, ties by test id |
| F10 | timeout not a failure | `const FailingStatuses* = [\"fail\", \"timeout\", \"leak\"]` | `const FailingStatuses* = [\"fail\", \"leak\"]` | survived | killed `REPORTS`: timeout and leak are failures; an entry counts its failures, not its executions, and carries the MOST RECENT pass |
| F11 | leak not a failure | `const FailingStatuses* = [\"fail\", \"timeout\", \"leak\"]` | `const FailingStatuses* = [\"fail\", \"timeout\"]` | survived | killed `REPORTS`: timeout and leak are failures |

## duration

| id | mutation | replace | with | before | after |
|---|---|---|---|---|---|
| D01 | percentile uses floor instead of ceil | `int(ceil(fraction * float(sorted.len)))` | `int(floor(fraction * float(sorted.len)))` | survived | killed `REPORTS`: nearest-rank percentiles and the mean, to the millisecond; durationEstimates honours its per-test window; the duration document's figures are the report's figures |
| D02 | percentile rank lower clamp dropped | `let rank = max(1, min(sorted.len,` | `let rank = max(0, min(sorted.len,` | survived | survived — equivalent: for a non-empty sample and fractions 0.5/0.9/0.99, `ceil(fraction * len) >= 1`, so the lower clamp is never active. |
| D03 | percentile off by one (rank instead of rank-1) | `  sorted[rank - 1]` | `  sorted[min(rank, sorted.len - 1)]` | killed `SCHED` | killed `SCHED`: durationEstimates omits a test with no measured duration |
| D04 | samples not sorted before percentile | `    var values = samples[testId]\n    values.sort()` | `    var values = samples[testId]` | survived | killed `REPORTS`: nearest-rank percentiles and the mean, to the millisecond |
| D05 | unknown duration counted as zero | `    if row.durationKnown:\n      samples[row.testId].add(row.durationMs)` | `    samples[row.testId].add(row.durationMs)` | killed `SCHED` | killed `SCHED`: a runner that reported NO duration is not a sample of zero; durationEstimates omits a test with no measured duration |
| D06 | median uses 0.9 | `entry.medianMs = percentileMs(values, 0.5)` | `entry.medianMs = percentileMs(values, 0.9)` | killed `SCHED` | killed `SCHED`: durationEstimates omits a test with no measured duration |
| D07 | p90 uses p99 | `entry.p90Ms = percentileMs(values, 0.9)` | `entry.p90Ms = percentileMs(values, 0.99)` | survived | killed `REPORTS`: nearest-rank percentiles and the mean, to the millisecond; the duration document keeps p90 apart from p99 |
| D08 | p99 uses p90 | `entry.p99Ms = percentileMs(values, 0.99)` | `entry.p99Ms = percentileMs(values, 0.9)` | survived | killed `REPORTS`: nearest-rank percentiles and the mean, to the millisecond; the duration document keeps p90 apart from p99 |
| D09 | mean divides by len+1 | `entry.meanMs = float(total) / float(values.len)` | `entry.meanMs = float(total) / float(values.len + 1)` | survived | killed `REPORTS`: nearest-rank percentiles and the mean, to the millisecond; the duration document's figures are the report's figures; duration prints every statistic |
| D10 | sorted ascending by mean | `    if a.meanMs > b.meanMs: -1\n    elif a.meanMs < b.meanMs: 1` | `    if a.meanMs < b.meanMs: -1\n    elif a.meanMs > b.meanMs: 1` | survived | killed `REPORTS`: a test with no reported duration is listed with no samples, not a zero mean; slowest mean first, ties by test id |
| D11 | tests with no samples omitted | `      entry.p99Ms = percentileMs(values, 0.99)\n    result.add(entry)` | `      entry.p99Ms = percentileMs(values, 0.99)\n      result.add(entry)` | survived | killed `REPORTS`: a test with no reported duration is listed with no samples, not a zero mean |
| D12 | duration tie-break reversed | `    else: cmp(a.testId, b.testId))\n\n# ----` | `    else: cmp(b.testId, a.testId))\n\n# ----` | survived | killed `REPORTS`: slowest mean first, ties by test id |

## last-pass

| id | mutation | replace | with | before | after |
|---|---|---|---|---|---|
| L01 | rows not sorted (first pass in input order) | `    return\n  mine.sort(byStartedAtDesc)\n  for row in mine:\n    if not row.isPass:` | `    return\n  for row in mine:\n    if not row.isPass:` | killed `SCHED` | killed `SCHED`: reports the timestamp, revision and host of the last PASS |
| L02 | tie-break on execution id reversed | `  else: cmp(b.executionId, a.executionId)` | `  else: cmp(a.executionId, b.executionId)` | survived | survived — not a promise: the docstring requires the tie-break to make "the last one" a single well-defined row; the mutant is still a total order, only the direction of an unspecified tie changes. |
| L03 | revision default empty instead of unknown | `  result.everSeen = mine.len > 0\n  result.revision = RevisionUnknown` | `  result.everSeen = mine.len > 0` | killed `SCHED` | killed `SCHED`: a pass with no recorded revision reports UNKNOWN, never an empty revision |
| L04 | profileId not reported | `    result.profileId = row.profileId\n    result.revisionKnown` | `    result.revisionKnown` | survived | killed `REPORTS`: the answer names the host, the profile and whether the time is known |
| L05 | startedAtKnown not reported | `    result.startedAtKnown = row.startedAtKnown\n    result.hostId` | `    result.hostId` | survived | killed `REPORTS`: the answer names the host, the profile and whether the time is known |
| L06 | no early return: oldest pass wins | `    if row.revisionKnown:\n      result.revision = row.gitCommit\n    return\n` | `    if row.revisionKnown:\n      result.revision = row.gitCommit\n` | killed `SCHED` | killed `SCHED`: reports the timestamp, revision and host of the last PASS |
| L07 | executions counts all rows | `  result.executions = mine.len\n` | `  result.executions = rows.len\n` | killed `SCHED` | killed `SCHED`: a test that ran and never passed is NOT the same answer as one that never ran |

## new-failures

| id | mutation | replace | with | before | after |
|---|---|---|---|---|---|
| N01 | failures counted for non-failures too | `    if row.isFail:\n      inc result.failures` | `    if not row.isPass:\n      inc result.failures` | survived | killed `REPORTS`: an entry counts its failures, not its executions, and carries the MOST RECENT pass |
| N02 | partition takes the OLDEST pass | `    if result.lastPassKnown or not row.isPass:\n      continue` | `    if not row.isPass:\n      continue` | survived | killed `REPORTS`: an entry counts its failures, not its executions, and carries the MOST RECENT pass |
| N03 | partition revision default empty | `  result.age = faLongStanding\n  result.revision = RevisionUnknown` | `  result.age = faLongStanding` | killed `SCHED` | killed `SCHED`: the entry carries the revision the test last passed at |
| N04 | skip treated as a pass in currentlyFailing | `    if row.isPass: return false\n  false` | `    if not row.isFail: return false\n  false` | killed `SCHED` | killed `SCHED`: a trailing skip does not read as a pass |
| N05 | pooled entries not sorted | `  result.pooled.sort(proc (a, b: NewFailureEntry): int = cmp(a.testId, b.testId))\n` | `` | survived | killed `REPORTS`: hosts, both partitions and the disagreements are sorted whatever the input order |
| N06 | per-host entries sorted by host only | `    if a.testId != b.testId: cmp(a.testId, b.testId) else: cmp(a.hostId, b.hostId))\n  result.disagreements` | `    cmp(a.hostId, b.hostId))\n  result.disagreements` | survived | killed `REPORTS`: hosts, both partitions and the disagreements are sorted whatever the input order |
| N07 | hostIds not sorted | `      result.hostIds.add(row.hostId)\n  result.hostIds.sort()` | `      result.hostIds.add(row.hostId)` | survived | killed `REPORTS`: hosts, both partitions and the disagreements are sorted whatever the input order |
| N08 | pooled executions counts failures | `        executions: unsorted.len, failures: part.failures))\n\n  for key` | `        executions: part.failures, failures: part.failures))\n\n  for key` | survived | killed `REPORTS`: an entry counts its failures, not its executions, and carries the MOST RECENT pass |
| N09 | per-host lastPassKnown dropped | `        lastPassKnown: part.lastPassKnown,\n        lastPassRevision: part.revision,\n        lastPassRevisionKnown: part.revisionKnown,\n        executions: unsorted.len, failures: part.failures))\n    # THE` | `        lastPassRevision: part.revision,\n        lastPassRevisionKnown: part.revisionKnown,\n        executions: unsorted.len, failures: part.failures))\n    # THE` | survived | killed `REPORTS`: an entry counts its failures, not its executions, and carries the MOST RECENT pass |
| N10 | pooled lastPassUnixMillis dropped | `        testId: testId, hostId: \"\", age: part.age,\n        lastPassUnixMillis: part.lastPassAt,` | `        testId: testId, hostId: \"\", age: part.age,` | survived | killed `REPORTS`: an entry counts its failures, not its executions, and carries the MOST RECENT pass |
| N11 | disagreement hostFailing true always | `        hostFailing: false,` | `        hostFailing: true,` | survived | killed `REPORTS`: a disagreement says which host, whether it is failing there, and both ages |
| N12 | disagreement detail omits host | `\"pooled reports this test as a current failure; on \" &\n          hostId & \" its` | `\"pooled reports this test as a current failure; on \" &\n          \"a host\" & \" its` | survived | killed `REPORTS`: a disagreement says which host, whether it is failing there, and both ages |
| N13 | age-differs never reported | `    elif part.age != pooled:` | `    elif false:` | killed `SCHED` | killed `SCHED`: the disagreement is NAMED, with both of its kinds; a real regression and a permanently red test produce NO disagreement |
| N14 | pooled hostId not empty | `        testId: testId, hostId: \"\", age: part.age,` | `        testId: testId, hostId: \"pooled\", age: part.age,` | survived | killed `REPORTS`: an entry counts its failures, not its executions, and carries the MOST RECENT pass |
| N15 | disagreements not sorted | `  result.disagreements.sort(proc (a, b: Disagreement): int =\n    if a.testId != b.testId: cmp(a.testId, b.testId) else: cmp(a.hostId, b.hostId))` | `  discard` | survived | killed `REPORTS`: hosts, both partitions and the disagreements are sorted whatever the input order |
| N16 | per-host entry for non-failing host | `    let part = partitionFor(unsorted)\n    if failing:\n      result.perHost.add` | `    let part = partitionFor(unsorted)\n    if true:\n      result.perHost.add` | killed `SCHED` | killed `SCHED`: the pooled answer alone would have been wrong about t::split; a test that is green everywhere appears in neither partition; 'current failure' is the LATEST verdict, not 'failed at least once' |
| N17 | partition revision from failing row not the pass | `    result.revisionKnown = row.revisionKnown\n    if row.revisionKnown:\n      result.revision = row.gitCommit\n\nproc currentlyFailing` | `    result.revisionKnown = row.revisionKnown\n\nproc currentlyFailing` | killed `SCHED` | killed `SCHED`: the entry carries the revision the test last passed at |

## timeouts

| id | mutation | replace | with | before | after |
|---|---|---|---|---|---|
| T01 | runs<=0 boundary: runs==0 treated as a window of 0 | `  if runs <= 0:\n    return rows` | `  if runs < 0:\n    return rows` | killed `SCHED` | killed `SCHED`: the per-test window keeps the RECENT executions; durationEstimates omits a test with no measured duration |
| T02 | window keeps oldest executions | `  for _, mine in byTest.mpairs:\n    mine.sort(byStartedAtDesc)` | `  for _, mine in byTest.mpairs:\n    mine.sort(proc (a, b: GenericTestRow): int = -byStartedAtDesc(a, b))` | killed `SCHED` | killed `SCHED`: the per-test window keeps the RECENT executions |
| T03 | window off by one (runs-1) | `    for i in 0 ..< min(runs, mine.len):` | `    for i in 0 ..< min(runs - 1, mine.len):` | killed `SCHED` | killed `SCHED`: the per-test window keeps the RECENT executions |
| T04 | minimum boundary < to <= | `    if scaled < config.minimumMs:` | `    if scaled <= config.minimumMs:` | survived | survived — not a promise: at `scaled == minimum` the timeout is identical and both `minimum` and `history` describe it truthfully; the documented `max(minimum, metric x multiplier)` (docs/stats.md) does not pick a label for the tie. |
| T05 | cap boundary > to >= | `config.globalTimeoutMs > 0 and result.timeoutMs > config.globalTimeoutMs:` | `config.globalTimeoutMs > 0 and result.timeoutMs >= config.globalTimeoutMs:` | killed `SCHED` | killed `SCHED`: no history is the FALLBACK, and a measured zero is not; every test the caller names gets an answer, including unseen ones; a runner that reported NO duration is not a sample of zero |
| T06 | zero global means cap at zero | `config.globalTimeoutMs > 0 and result.timeoutMs > config.globalTimeoutMs:` | `result.timeoutMs > config.globalTimeoutMs:` | killed `SCHED` | killed `SCHED`: the metric selector actually selects |
| T07 | fallback also capped skipped (fallback above global not capped) | `  if config.globalTimeoutMs > 0 and result.timeoutMs` | `  if result.source != tsFallback and config.globalTimeoutMs > 0 and result.timeoutMs` | survived | killed `REPORTS`: the fallback is capped at the global timeout like any other answer |
| T08 | default config multiplier changed | `enabled: false, metric: tmP99, multiplier: 3.0, minimumMs: 5_000,` | `enabled: false, metric: tmP99, multiplier: 2.0, minimumMs: 5_000,` | survived | killed `REPORTS`: the defaults docs/stats.md documents; the answer reports the metric value it was derived from |
| T09 | default config runs changed | `fallbackMs: 60_000, globalTimeoutMs: 60_000, runs: 20)` | `fallbackMs: 60_000, globalTimeoutMs: 60_000, runs: 0)` | survived | killed `REPORTS`: the defaults docs/stats.md documents |
| T10 | default metric p90 | `enabled: false, metric: tmP99,` | `enabled: false, metric: tmP90,` | survived | killed `REPORTS`: the defaults docs/stats.md documents; the answer reports the metric value it was derived from |
| T11 | adaptiveTimeouts ignores the runs window | `  let window = recentRowsPerTest(rows, config.runs)` | `  let window = rows` | survived | killed `REPORTS`: adaptiveTimeouts reads only the last ``runs`` executions of each test |
| T12 | metricMs not reported | `  result.metricMs = entry.metricMs(config.metric)\n  if entry.samples == 0:` | `  if entry.samples == 0:` | killed `SCHED` | killed `SCHED`: §17.4's own worked example, to the millisecond; the metric selector actually selects |
| T13 | mean metric rounds instead of truncating | `  of tmMean: int(entry.meanMs)` | `  of tmMean: int(round(entry.meanMs))` | survived | survived — not a promise: how a fractional mean is rounded to whole milliseconds is not specified anywhere; the difference is under one millisecond times the multiplier. |

## shards

| id | mutation | replace | with | before | after |
|---|---|---|---|---|---|
| S01 | fallback keyed on any unknown | `  if requested == ssDuration and result.withHistory == 0:` | `  if requested == ssDuration and result.withoutHistory > 0:` | killed `SCHED` | killed `SCHED`: a partial history does NOT fall back, and the unknowns are counted |
| S02 | lightest-shard comparison < to <= | `      if result.shardEstimateMs[shard] < result.shardEstimateMs[best]:` | `      if result.shardEstimateMs[shard] <= result.shardEstimateMs[best]:` | killed `SCHED` | killed `SCHED`: duration bin-packs by TIME where count would split by COUNT; a partial history does NOT fall back, and the unknowns are counted |
| S03 | sorted ascending | `    if ea > eb: -1\n    elif ea < eb: 1` | `    if ea < eb: -1\n    elif ea > eb: 1` | killed `SCHED` | killed `SCHED`: duration bin-packs by TIME where count would split by COUNT |
| S04 | tie-break reversed | `    else: cmp(testIds[a], testIds[b]))` | `    else: cmp(testIds[b], testIds[a]))` | survived | survived — not a promise: docs/stats.md's "longest first, into the lightest shard" says nothing about ties between equal estimates; the mutant is still a deterministic total order. |
| S05 | zero shards not clamped to 1 | `  let shardCount = max(shards, 1)` | `  let shardCount = shards` | survived | killed `REPORTS`: a shard count below one is one shard |
| S06 | durationEstimates uses mean | `      result[entry.testId] = entry.medianMs` | `      result[entry.testId] = int(entry.meanMs)` | killed `SCHED` | killed `SCHED`: durationEstimates omits a test with no measured duration |
| S07 | durationEstimates ignores runs | `  for entry in durationReport(recentRowsPerTest(rows, runs)):` | `  for entry in durationReport(rows):` | survived | killed `REPORTS`: durationEstimates honours its per-test window |
| S08 | fellBack not set | `    result.applied = ssCount\n    result.fellBack = true` | `    result.applied = ssCount` | killed `SCHED` | killed `SCHED`: no history falls back to count, and SAYS it fell back |
| S09 | unknown test contributes 1ms | `    result.shardEstimateMs[best] += estimates.getOrDefault(testIds[index], 0)` | `    result.shardEstimateMs[best] += estimates.getOrDefault(testIds[index], 1)` | killed `SCHED` | killed `SCHED`: a partial history does NOT fall back, and the unknowns are counted |

## json

| id | mutation | replace | with | before | after |
|---|---|---|---|---|---|
| J01 | flaky schemaId changed | `\"schemaId\": \"reprobuild.test-stats.flaky.v1\",` | `\"schemaId\": \"reprobuild.test-stats.flaky.v0\",` | survived | killed `REPORTS`: every document carries its schema id and command; --json prints the document itself |
| J02 | window json drops hostIds | `    \"hostIds\": window.hostIds,\n    \"profileIds\"` | `    \"profileIds\"` | survived | killed `REPORTS`: every document carries its schema id and command |
| J03 | duration json p90 shows p99 | `      \"p90Ms\": entry.p90Ms,` | `      \"p90Ms\": entry.p99Ms,` | survived | killed `REPORTS`: the duration document keeps p90 apart from p99 |
| J04 | last-pass json revision shows branch | `    \"revision\": answer.revision,` | `    \"revision\": answer.branch,` | survived | killed `REPORTS`: the last-pass document keeps found, everSeen, revision and branch apart; last-pass says never-ran, never-passed and passed differently |
| J05 | new-failures json omits disagreements | `    \"perHost\": perHost,\n    \"disagreements\": disagreements` | `    \"perHost\": perHost,\n    \"disagreements\": newJArray()` | survived | killed `REPORTS`: the new-failures document carries both partitions, the ages and the disagreements; new-failures says 'none' for an empty partition and prints the disagreements |
| J06 | failure entry json age wrong | `    \"age\": $entry.age,` | `    \"age\": $faNew,` | survived | killed `REPORTS`: the new-failures document carries both partitions, the ages and the disagreements; new-failures says 'none' for an empty partition and prints the disagreements |
| J07 | last-pass json found mirrors everSeen | `    \"found\": answer.found,` | `    \"found\": answer.everSeen,` | survived | killed `REPORTS`: the last-pass document keeps found, everSeen, revision and branch apart; last-pass says never-ran, never-passed and passed differently |

## render

| id | mutation | replace | with | before | after |
|---|---|---|---|---|---|
| X01 | last-pass text ignores window state | `  if window{\"state\"}.getStr() != \"known\":\n    return \"Last pass for \"` | `  if false:\n    return \"Last pass for \"` | survived | killed `REPORTS`: an unavailable or empty window is said in words, for every command; every query answers 'unavailable' and exits 0 |
| X02 | last-pass never-seen branch dropped | `  if not node{\"everSeen\"}.getBool():` | `  if false:` | survived | killed `REPORTS`: last-pass says never-ran, never-passed and passed differently |
| X03 | last-pass never-passed branch dropped | `  if not node{\"found\"}.getBool():` | `  if false:` | survived | killed `REPORTS`: last-pass says never-ran, never-passed and passed differently |
| X04 | new-failures text omits disagreement block | `  if node{\"disagreements\"}.len > 0:` | `  if false:` | survived | killed `REPORTS`: new-failures says 'none' for an empty partition and prints the disagreements |
| X05 | new-failures pooled none line dropped | `  if node{\"pooled\"}.len == 0:\n    result.add(\"    none\\n\")` | `  if false:\n    result.add(\"    none\\n\")` | survived | killed `REPORTS`: new-failures says 'none' for an empty partition and prints the disagreements |
| X06 | flaky percent formatted with 0 decimals | `        ffDecimal, 1) & \"% flaky)\\n\")` | `        ffDecimal, 0) & \"% flaky)\\n\")` | survived | killed `REPORTS`: flaky prints failures over runs and the share to one decimal |
| X07 | duration text omits p99 | `      \"ms p99=\" & $row{\"p99Ms\"}.getInt() & \"ms\\n\")` | `      \"ms\\n\")` | survived | killed `REPORTS`: duration prints every statistic |
| X08 | flaky text ignores unavailable state | `    return \"Flaky tests: \" & window{\"state\"}.getStr() & \"\\n\"` | `    discard` | survived | killed `REPORTS`: an unavailable or empty window is said in words, for every command; every query answers 'unavailable' and exits 0 |
| X09 | duration text ignores unavailable state | `    return \"Duration statistics: \" & window{\"state\"}.getStr() & \"\\n\"` | `    discard` | survived | killed `REPORTS`: an unavailable or empty window is said in words, for every command; every query answers 'unavailable' and exits 0 |
| X10 | new-failures text ignores unavailable state | `    return \"New failures: \" & window{\"state\"}.getStr() & \"\\n\"` | `    discard` | survived | killed `REPORTS`: an unavailable or empty window is said in words, for every command; every query answers 'unavailable' and exits 0 |
| X11 | per-host none line dropped | `  if node{\"perHost\"}.len == 0:` | `  if false:` | survived | killed `REPORTS`: new-failures says 'none' for an empty partition and prints the disagreements |

## query

| id | mutation | replace | with | before | after |
|---|---|---|---|---|---|
| Q01 | last-pass without target is not an error | `    if target.len == 0:\n      result.json = %*{\"error\": \"stats last-pass needs a test id\"}` | `    if false:\n      result.json = %*{\"error\": \"stats last-pass needs a test id\"}` | survived | killed `REPORTS`: last-pass with no test id and an unknown subcommand are usage errors |
| Q02 | unknown subcommand exits 0 | `    result.text = \"unknown stats subcommand: \" & subcommand & \"\\n\"\n    result.exitCode = 2` | `    result.text = \"unknown stats subcommand: \" & subcommand & \"\\n\"\n    result.exitCode = 0` | survived | killed `REPORTS`: last-pass with no test id and an unknown subcommand are usage errors |
| Q03 | asJson ignored | `  if asJson:\n    result.text = pretty(result.json) & \"\\n\"` | `  if false:\n    result.text = pretty(result.json) & \"\\n\"` | survived | killed `REPORTS`: --json prints the document itself |
| Q04 | window computed over the narrowed set | `  let window = windowFor(rows, answered)\n  let windowed = recentRowsPerTest(rows, runs)` | `  let windowed = recentRowsPerTest(rows, runs)\n  let window = windowFor(windowed, answered)` | survived | killed `READER`: the window counts every row read; --runs narrows only the statistic |
| Q05 | flaky ignores --runs window | `    result.json = flakyJson(flakyReport(windowed), window)` | `    result.json = flakyJson(flakyReport(rows), window)` | survived | killed `READER`: the window counts every row read; --runs narrows only the statistic |
| Q06 | daemon failure reported as answered | `  except CatchableError:\n    answered = false\n` | `  except CatchableError:\n    answered = true\n` | survived | killed `REPORTS`: every query answers 'unavailable' and exits 0 |
| Q07 | last-pass missing target exit code 0 | `      result.text = \"stats last-pass needs a test id\\n\"\n      result.exitCode = 2` | `      result.text = \"stats last-pass needs a test id\\n\"\n      result.exitCode = 0` | survived | killed `REPORTS`: last-pass with no test id and an unknown subcommand are usage errors |
| Q08 | readSchedulingHistory unreachable reported as answered | `    result.rows = @[]\n    result.answered = false` | `    result.rows = @[]\n    result.answered = true` | survived | killed `REPORTS`: the schedulers are told the daemon did not answer |

## Bugs found

None. Every survivor of the before pass was either killed by a behaviour test
that passes on the unmutated tree, or is listed above as equivalent or as a
change to unspecified behaviour.
