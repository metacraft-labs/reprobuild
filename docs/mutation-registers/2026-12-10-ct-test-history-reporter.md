# Mutation register — `libs/ct_test_history` (the `HistoryReporter`)

**What is under test.** `libs/ct_test_history/src/ct_test_history.nim`, the
parallel test runner's write path into RunQuota's observation store: the
bounded statistics key (`statsKeyForTest`), the memory-ceiling sampler
(`sampleProcessTreeRss`), and the reporter's lifecycle — `open`,
`acquireLease`, `markStarting`, `markRunning`, `finishExecution`,
`recordRows`, `releaseLease`, `uncaptured`, `close`. The promises measured are
the ones the module's own documentation makes: degradation to a quiet no-op
without a daemon, no waiting on admission and a counted loss instead,
a termination that says only what the runner can evidence, NULL for every fact
nobody stated, a revision row only for what the caller knew,
and the generic layer surviving a refused framework declaration.

**Why this file exists.** Before this pass the module had no tests of its own.
It was exercised only through `repro_test_runner` by three integration suites,
and a runner only ever produces the facts it happens to produce: one attempt,
no retry, no trace, a merged output stream, short test names, a revision with
both halves. This register records which mutations those suites could see,
which the new library-local suite sees, and why the rest cannot be seen.

## How to re-measure one leg

From the repository root, inside the dev shell, with a `runquotad` built from
the RunQuota revision `flake.lock` pins and `libsqlite3` loadable by it (the
daemon disables capture without it, and every row-reading case then fails
loudly rather than passing):

```
cp libs/ct_test_history/src/ct_test_history.nim /tmp/leg.bak
sha256sum libs/ct_test_history/src/ct_test_history.nim          # record first
# apply the replacement below (python3 str.replace, exactly once)
nim c --threads:on --out:/tmp/leg-bin <test source>             # CTH
# or, for the integration suites, rebuild the runner first:
#   nim c -d:release --threads:on --out:build/bin/repro_test_runner \
#     tools/test-runner/repro_test_runner.nim
/tmp/leg-bin                                                    # must FAIL
cp /tmp/leg.bak libs/ct_test_history/src/ct_test_history.nim
sha256sum libs/ct_test_history/src/ct_test_history.nim          # must match
```

Restoration is by file copy against a hash recorded first, never by
re-editing. Every leg below was restored that way by the driver, which
asserted the hash after each one.

| short name | test source | needs |
|---|---|---|
| `M19` | `tests/integration/t_ext_test_execution_rows.nim` | `build/bin/repro_test_runner` rebuilt from the mutated tree |
| `M20` | `tests/integration/t_m20_second_runner_generic_layer.nim` | the same, plus `build/bin/repro_tap_test_runner` |
| `M21` | `tests/integration/t_m21_point_in_time_queries.nim` | `build/bin/repro_test_runner` rebuilt from the mutated tree |
| `CTH` | `libs/ct_test_history/tests/t_history_reporter_records_what_it_observed.nim` | compiled against the mutated tree; starts its own `runquotad` |

The "before" column ran `M19`, `M20` and `M21` in that order and stopped at the
first red one. The "after" column ran `CTH` alone: the existing suites did not
change, so a mutant they killed before is killed after.
The final version of `CTH` added two rows (`rows::replayed`'s output
lengths and `term::negative-status`) after the after pass. Those rows only add
checks, so every mutant the earlier version killed stays killed. The eight
mutants that version left alive were re-run against the final file: F01 and
R07 died, and the other six are below.

## Result

| | killed | survived | kill rate |
|---|---|---|---|
| before (M19, M20, M21) | 21 | 56 | 21/77 = 27% |
| after (with `CTH`) | 71 | 6 | 71/77 = 92% |

All 77 mutants compiled. Five of the six survivors are equivalent. One is
unreachable code, and that is a finding, below. Leaving out the five
equivalents, the after rate is 71/72.

**Finding (R16), not fixed here.** `uncaptured` documents that it counts an
execution whose "row send faulted". The `except CatchableError` in `recordRows`
that would count it can never run, because
`runquota_client.recordExtensionRow` catches its own send faults and does not
re-raise. A row lost on a broken connection is therefore never counted.
`uncaptured` under-reports exactly the loss it promises to report.

**Open question (F01).** An outcome with a negative exit code and no other
flag is recorded as `exited` with status 0, the same row as a pass. The test
pins that the code is clamped rather than wrapped. Whether "no status" should
read as a clean exit is not this register's call.

## Legs

| id | mutation | replace | with | before (existing suites) | after (with `CTH`) | disposition |
|---|---|---|---|---|---|---|
| K01 | stats key: boundary <= -> < | `if testId.len <= MaxStatsKeyBytes:` | `if testId.len < MaxStatsKeyBytes:` | survived | killed: “a name that fits the protocol's 64-byte bound is used verbatim” |  |
| K02 | stats key: bound 64 -> 63 | `MaxStatsKeyBytes = 64` | `MaxStatsKeyBytes = 63` | survived | killed: “a name that fits the protocol's 64-byte bound is used verbatim”; “the key of a long name is stable, because history is stored under it” |  |
| K03 | stats key: bound 64 -> 65 | `MaxStatsKeyBytes = 64` | `MaxStatsKeyBytes = 65` | survived | killed: “a longer name gets a key that fits, keeps a readable prefix, and is its own”; “the key of a long name is stable, because history is stored under it”; “the daemon holds the lease the runner described, at each step”; “a long test id is recorded under its bounded key, so two stay two” |  |
| K04 | stats key: FNV xor step dropped | `h = h xor uint64(ord(ch))` | `h = h` | survived | killed: “a longer name gets a key that fits, keeps a readable prefix, and is its own”; “the key of a long name is stable, because history is stored under it” |  |
| K05 | stats key: FNV multiply dropped | `h = h * 0x100000001b3'u64` | `h = h` | survived | killed: “a longer name gets a key that fits, keeps a readable prefix, and is its own”; “the key of a long name is stable, because history is stored under it” |  |
| K06 | stats key: hash only the kept prefix | `for ch in testId:` | `for ch in testId[0 ..< 47]:` | survived | killed: “a longer name gets a key that fits, keeps a readable prefix, and is its own”; “the key of a long name is stable, because history is stored under it”; “a live process tree has a resident size, and a missing one reads 0”; “a long test id is recorded under its bounded key, so two stay two” |  |
| K07 | stats key: separator ~ dropped | `& "~" & digest` | `& digest` | survived | killed: “a longer name gets a key that fits, keeps a readable prefix, and is its own”; “the key of a long name is stable, because history is stored under it” |  |
| K08 | stats key: prefix one byte too long (65-byte key) | `testId[0 ..< (MaxStatsKeyBytes - 1 - digest.len)]` | `testId[0 ..< (MaxStatsKeyBytes - digest.len)]` | survived | killed: “a longer name gets a key that fits, keeps a readable prefix, and is its own”; “the key of a long name is stable, because history is stored under it”; “the daemon holds the lease the runner described, at each step”; “a long test id is recorded under its bounded key, so two stay two” |  |
| K09 | stats key: plain truncation, no digest | `testId[0 ..< (MaxStatsKeyBytes - 1 - digest.len)] & "~" & digest` | `testId[0 ..< MaxStatsKeyBytes]` | survived | killed: “a longer name gets a key that fits, keeps a readable prefix, and is its own”; “the key of a long name is stable, because history is stored under it”; “a long test id is recorded under its bounded key, so two stay two” |  |
| K10 | stats key: digest not lower-cased | `toHex(h, 16).toLowerAscii()` | `toHex(h, 16)` | survived | killed: “the key of a long name is stable, because history is stored under it” |  |
| S01 | rss sampler: diagnostic check negated | `if sample.diagnostic.code == diagOk: sample.residentMemoryBytes` | `if sample.diagnostic.code != diagOk: sample.residentMemoryBytes` | killed by M19 | killed: “a live process tree has a resident size, and a missing one reads 0” |  |
| S02 | rss sampler: always 0 | `if sample.diagnostic.code == diagOk: sample.residentMemoryBytes` | `if false: sample.residentMemoryBytes` | killed by M19 | killed: “a live process tree has a resident size, and a missing one reads 0” |  |
| O01 | open: candidate ids start at 0 | `reporter.nextCandidateId = 1'u64` | `reporter.nextCandidateId = 0'u64` | survived | survived | equivalent — Every request carries exactly one candidate and the reply is matched against the id just sent; neither the daemon nor the reporter observes the id's starting value. |
| O02 | open: git commit not stored | `reporter.gitCommit = gitCommit` | `discard gitCommit` | killed by M21 | killed: “the revision is recorded per execution, and only what the caller knew” |  |
| O03 | open: git branch not stored | `reporter.gitBranch = gitBranch` | `discard gitBranch` | killed by M21 | killed: “the revision is recorded per execution, and only what the caller knew” |  |
| O04 | open: session never marked active | `    reporter.active = true ⏎ ` | `    discard ⏎ ` | killed by M19 | killed (rc=1) |  |
| O05 | open: generic extension ok-ness inverted | `TestExecutionSchemaVersion, testExecutionMigrations()).len == 0` | `TestExecutionSchemaVersion, testExecutionMigrations()).len != 0` | killed by M19 | killed (rc=1) |  |
| O06 | open: codetracer extension ok-ness inverted | `CodetracerTestSchemaVersion, codetracerTestMigrations()).len == 0` | `CodetracerTestSchemaVersion, codetracerTestMigrations()).len != 0` | killed by M19 | killed (rc=1) |  |
| O07 | open: run-context declared only with commit AND branch | `if gitCommit.len > 0 or gitBranch.len > 0:` | `if gitCommit.len > 0 and gitBranch.len > 0:` | survived | killed (rc=1) |  |
| O08 | open: run-context declared unconditionally | `if gitCommit.len > 0 or gitBranch.len > 0:` | `if true:` | survived | killed: “the revision is recorded per execution, and only what the caller knew” |  |
| O09 | open: run-context ok-ness inverted | `TestRunContextSchemaVersion, testRunContextMigrations()).len == 0` | `TestRunContextSchemaVersion, testRunContextMigrations()).len != 0` | killed by M21 | killed (rc=1) |  |
| O10 | open: reports false on success | `      reporter.runContextOk = false ⏎   true` | `      reporter.runContextOk = false ⏎   false` | killed by M19 | killed: “both extension rows carry every fact as given, and absence as NULL”; “the revision is recorded per execution, and only what the caller knew”; “termination and exit status say what the runner observed”; “the spine carries the peak the runner measured”; “the run is the runner's and carries the process count”; “the daemon holds the lease the runner des” |  |
| O11 | open: connect failure reported as success | `    reporter.client = connectDefault() ⏎   except CatchableError: ⏎     return false` | `    reporter.client = connectDefault() ⏎   except CatchableError: ⏎     return true` | survived | killed: “every entry point is a quiet no-op, and nothing is counted as lost” |  |
| C01 | capturing: ignores active | `not reporter.isNil and reporter.active` | `not reporter.isNil` | survived | killed (rc=-11) |  |
| A01 | acquire: candidate id never advances | `    inc reporter.nextCandidateId ⏎ ` | `    discard ⏎ ` | survived | survived | equivalent — As O01: with one candidate per request, a repeated id is never ambiguous, and nothing records or compares ids across requests. |
| A02 | acquire: candidate id match inverted | `if decision.clientCandidateId != candidateId:` | `if decision.clientCandidateId == candidateId:` | killed by M19 | killed (rc=1) |  |
| A03 | acquire: queued treated as granted | `if decision.lease.active and not decision.queued:` | `if decision.lease.active:` | survived | killed: “a queued candidate is handed straight back and counted as uncaptured”; “the cpu and memory a test asks for are what admission weighs” |  |
| A04 | acquire: queued lease not released | `          queuedLease.release()` | `          discard queuedLease` | survived | killed: “a queued candidate is handed straight back and counted as uncaptured” |  |
| A05 | acquire: loss not counted | `      inc reporter.uncapturedExecutions ⏎     release(reporter.lock)` | `      discard ⏎     release(reporter.lock)` | survived | killed: “a queued candidate is handed straight back and counted as uncaptured”; “the cpu and memory a test asks for are what admission weighs” |  |
| A06 | acquire: cpu request ignored | `milliCpu(cpuMilli)` | `milliCpu(1000'u32)` | survived | killed: “the cpu and memory a test asks for are what admission weighs” |  |
| A07 | acquire: memory request ignored | `bytes(memoryBytes))` | `bytes(128'u64 * 1024'u64 * 1024'u64))` | survived | killed: “the cpu and memory a test asks for are what admission weighs” |  |
| A08 | acquire: raw test id as stats key | `commandStatsId: statsKeyForTest(testId)` | `commandStatsId: testId` | survived | killed: “the daemon holds the lease the runner described, at each step”; “a long test id is recorded under its bounded key, so two stay two” |  |
| A09 | acquire: empty stats key | `commandStatsId: statsKeyForTest(testId)` | `commandStatsId: ""` | survived | killed (rc=1) |  |
| A10 | acquire: lease id not handed out | `TestLease(captured: true, leaseId: lease.id.value, lease: lease)` | `TestLease(captured: true, leaseId: 0'u64, lease: lease)` | killed by M19 | killed (rc=1) |  |
| A11 | acquire: early return when not capturing dropped | `  if not reporter.capturing(): ⏎     return TestLease(captured: false) ⏎ ` | *(deleted)* | killed by M21 | killed (rc=-11) |  |
| M01 | markStarting: daemon call dropped | `    testLease.lease.markStarting() ⏎ ` | `    discard ⏎ ` | survived | killed: “the daemon holds the lease the runner described, at each step”; “the spine's duration starts at markStarting, not at finish”; “a queued candidate is handed straight back and counted as uncaptured” |  |
| M02 | markRunning: daemon call dropped | `    testLease.lease.markRunning(childProcessId = childProcessId, ⏎       processGroupId = processGroupId, cleanupRegistered = true) ⏎ ` | `    discard ⏎ ` | survived | killed: “the daemon holds the lease the runner described, at each step” |  |
| M03 | markRunning: cleanup not registered | `cleanupRegistered = true` | `cleanupRegistered = false` | survived | survived | equivalent — `runquotad` stores `cleanup_registered` and never reads it back: no inspection field, no row, no behaviour depends on it. |
| M04 | markRunning: pid/pgid swapped | `markRunning(childProcessId = childProcessId, ⏎       processGroupId = processGroupId` | `markRunning(childProcessId = processGroupId, ⏎       processGroupId = childProcessId` | survived | killed: “the daemon holds the lease the runner described, at each step” |  |
| F01 | finish: negative exit code not clamped | `let status = uint32(max(outcome.exitCode, 0))` | `let status = uint32(outcome.exitCode)` | survived | killed: “termination and exit status say what the runner observed” | killed — A negative exit code with no other flag (`term::negative-status`) must record exit status 0, not a wrapped 32-bit value. |
| F02 | finish: launch-failure arm ahead of the OOM arm | `        if outcome.memoryLimitExceeded and evidenced: oomKilled(kill) ⏎         elif outcome.launchFailed: launchFailed() ⏎ ` | `        if outcome.launchFailed: launchFailed() ⏎         elif outcome.memoryLimitExceeded and evidenced: oomKilled(kill) ⏎ ` | survived | killed: “termination and exit status say what the runner observed” |  |
| F03 | finish: OOM claimed without evidence | `if outcome.memoryLimitExceeded and evidenced: oomKilled(kill)` | `if outcome.memoryLimitExceeded: oomKilled(kill)` | survived | killed (rc=1) |  |
| F04 | finish: OOM reported as failed | `if outcome.memoryLimitExceeded and evidenced: oomKilled(kill)` | `if outcome.memoryLimitExceeded and evidenced: failed(max(status, 1'u32))` | killed by M19 | killed: “termination and exit status say what the runner observed” |  |
| F05 | finish: launch failure reported as cancelled | `elif outcome.launchFailed: launchFailed()` | `elif outcome.launchFailed: cancelled()` | survived | survived | equivalent — `launchFailed()` and `cancelled()` both map to `termination = refused`, exit status 0; no row, export column or inspection field carries the finish kind. |
| F06 | finish: timeout reported as crash | `elif outcome.timedOut and evidenced: timedOut(kill)` | `elif outcome.timedOut and evidenced: (if signal != 0'u32: crashed(signal) else: failed(status))` | survived | killed: “a live process tree has a resident size, and a missing one reads 0”; “termination and exit status say what the runner observed” |  |
| F07 | finish: timeout claimed without evidence | `elif outcome.timedOut and evidenced: timedOut(kill)` | `elif outcome.timedOut: timedOut(kill)` | survived | killed (rc=1) |  |
| F08 | finish: unevidenced kill arm requires both flags | `elif outcome.memoryLimitExceeded or outcome.timedOut: cancelled()` | `elif outcome.memoryLimitExceeded and outcome.timedOut: cancelled()` | survived | killed: “termination and exit status say what the runner observed” |  |
| F09 | finish: crash claimed with signal 0 | `elif outcome.signalled and signal != 0'u32: crashed(signal)` | `elif outcome.signalled: crashed(signal)` | survived | killed (rc=1) |  |
| F10 | finish: failed-status test inverted | `elif status != 0'u32: failed(status)` | `elif status == 0'u32: failed(status)` | killed by M19 | killed (rc=1) |  |
| F11 | finish: signalled-with-no-signal arm dropped | `        elif outcome.signalled: cancelled() ⏎ ` | *(deleted)* | survived | killed: “termination and exit status say what the runner observed” |  |
| F12 | finish: peak RSS not reported | `peakMemoryBytes = outcome.peakRssBytes` | `peakMemoryBytes = 0'u64` | killed by M19 | killed: “a live process tree has a resident size, and a missing one reads 0”; “the spine carries the peak the runner measured” |  |
| F13 | finish: process count not reported | `processCount = outcome.processCount)` | `processCount = 0'u32)` | survived | killed: “the run is the runner's and carries the process count” |  |
| F14 | finish: signal not clamped | `let signal = uint32(max(outcome.signal, 0))` | `let signal = uint32(outcome.signal)` | survived | killed: “a live process tree has a resident size, and a missing one reads 0”; “termination and exit status say what the runner observed” |  |
| F15 | finish: crash reported as failed | `elif outcome.signalled and signal != 0'u32: crashed(signal)` | `elif outcome.signalled and signal != 0'u32: failed(128'u32 + signal)` | survived | killed: “termination and exit status say what the runner observed” |  |
| R01 | cellText: empty written as '' not NULL | `if value.len == 0: wireNull() else: wireText(value)` | `wireText(value)` | killed by M19 | killed: “both extension rows carry every fact as given, and absence as NULL”; “the revision is recorded per execution, and only what the caller knew” |  |
| R02 | recordRows: duration known/unknown inverted | `(if generic.durationKnown: wireInt(int64(generic.durationMs))` | `(if not generic.durationKnown: wireInt(int64(generic.durationMs))` | killed by M19 | killed: “both extension rows carry every fact as given, and absence as NULL” |  |
| R03 | recordRows: attempt written as 1 | `wireInt(int64(generic.attempt)),` | `wireInt(1'i64),` | survived | killed: “both extension rows carry every fact as given, and absence as NULL” |  |
| R04 | recordRows: retry_of dropped to NULL | `cellText(generic.retryOf),` | `wireNull(),` | survived | killed: “a live process tree has a resident size, and a missing one reads 0”; “both extension rows carry every fact as given, and absence as NULL” |  |
| R05 | recordRows: skip_reason dropped to NULL | `cellText(generic.skipReason),` | `wireNull(),` | survived | killed: “both extension rows carry every fact as given, and absence as NULL” |  |
| R06 | recordRows: stderr known-ness taken from stdout | `(if generic.stderrKnown: wireInt(int64(generic.stderrLen))` | `(if generic.stdoutKnown: wireInt(int64(generic.stderrLen))` | killed by M19 | killed: “both extension rows carry every fact as given, and absence as NULL” |  |
| R07 | recordRows: stdout always known | `(if generic.stdoutKnown: wireInt(int64(generic.stdoutLen))` | `(if true: wireInt(int64(generic.stdoutLen))` | survived | killed: “both extension rows carry every fact as given, and absence as NULL” | killed — An unknown stdout length with a non-zero value (`rows::replayed`) must read back as NULL. |
| R08 | recordRows: replay_ok inverted | `(if specific.replayKnown: wireInt(if specific.replayOk: 1'i64 else: 0'i64)` | `(if specific.replayKnown: wireInt(if specific.replayOk: 0'i64 else: 1'i64)` | survived | killed: “both extension rows carry every fact as given, and absence as NULL” |  |
| R09 | recordRows: replay_ok always known | `(if specific.replayKnown: wireInt(if specific.replayOk: 1'i64 else: 0'i64)` | `(if true: wireInt(if specific.replayOk: 1'i64 else: 0'i64)` | survived | killed: “both extension rows carry every fact as given, and absence as NULL” |  |
| R10 | recordRows: protocol_aware inverted | `wireInt(if specific.protocolAware: 1'i64 else: 0'i64),` | `wireInt(if specific.protocolAware: 0'i64 else: 1'i64),` | killed by M19 | killed: “both extension rows carry every fact as given, and absence as NULL” |  |
| R11 | recordRows: checkpoint_count written as 0 | `wireInt(int64(specific.checkpointCount)),` | `wireInt(0'i64),` | survived | killed: “both extension rows carry every fact as given, and absence as NULL” |  |
| R12 | recordRows: recording/trace columns swapped | `          cellText(specific.recordingPath), ⏎           cellText(specific.traceId),` | `          cellText(specific.traceId), ⏎           cellText(specific.recordingPath),` | survived | killed: “both extension rows carry every fact as given, and absence as NULL” |  |
| R13 | recordRows: commit/branch swapped | `@[cellText(reporter.gitCommit), cellText(reporter.gitBranch)]` | `@[cellText(reporter.gitBranch), cellText(reporter.gitCommit)]` | killed by M21 | killed: “the revision is recorded per execution, and only what the caller knew” |  |
| R14 | recordRows: generic row gated on codetracerOk | `    if reporter.genericOk: ⏎ ` | `    if reporter.codetracerOk: ⏎ ` | survived | killed: “a refused framework declaration does not cost the generic row” |  |
| R15 | recordRows: run-context row never written | `    if reporter.runContextOk: ⏎ ` | `    if false: ⏎ ` | killed by M21 | killed (rc=1) |  |
| R16 | recordRows: send fault not counted | `  except CatchableError: ⏎     inc reporter.uncapturedExecutions ⏎   release(reporter.lock)` | `  except CatchableError: ⏎     discard ⏎   release(reporter.lock)` | survived | survived | unreachable (finding) — `runquota_client.recordExtensionRow` swallows every send fault itself, so the reporter's `except` that counts a lost row can never run; the documented "a row send faulted" count is never taken. Reported, not fixed here. |
| R17 | recordRows: harness_error dropped | `          cellText(specific.harnessError) ⏎ ` | `          wireNull() ⏎ ` | survived | killed: “both extension rows carry every fact as given, and absence as NULL” |  |
| R18 | recordRows: status_disagreement dropped | `cellText(specific.statusDisagreement),` | `wireNull(),` | survived | killed: “both extension rows carry every fact as given, and absence as NULL” |  |
| L01 | releaseLease: daemon call dropped | `    testLease.lease.release() ⏎   except CatchableError: ⏎     discard ⏎   testLease.captured = false` | `    discard ⏎   except CatchableError: ⏎     discard ⏎   testLease.captured = false` | survived | killed: “the daemon holds the lease the runner described, at each step”; “the cpu and memory a test asks for are what admission weighs” |  |
| L02 | releaseLease: lease stays captured | `    discard ⏎   testLease.captured = false ⏎   release(reporter.lock)` | `    discard ⏎   release(reporter.lock)` | survived | killed: “a released lease writes nothing more” |  |
| U01 | uncaptured: always 0 | `if reporter.isNil: 0 else: reporter.uncapturedExecutions` | `0` | survived | killed: “a queued candidate is handed straight back and counted as uncaptured”; “the cpu and memory a test asks for are what admission weighs” |  |
| X01 | close: session not closed | `      reporter.session.closeSession()` | `      discard` | survived | survived | equivalent — `close` closes the connection next, and the daemon reclaims every session of a closed connection; no row, export column or inspection field differs afterwards. |
| X02 | close: reporter stays active | `  reporter.active = false ⏎   release(reporter.lock) ⏎   deinitLock` | `  release(reporter.lock) ⏎   deinitLock` | survived | killed: “a closed reporter is no longer capturing” |  |
