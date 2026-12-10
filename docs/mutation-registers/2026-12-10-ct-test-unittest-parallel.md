# Mutation register — `ct_test_unittest_parallel` (the Tier-1 protocol shim)

**What is under test.** The protocol surface the module header of
`libs/ct_test_unittest_parallel/src/ct_test_unittest_parallel.nim` documents
for a binary that links the shim: `--list`, `--list-json`, `--run <name>` with
`$NIMTEST_RESULT_FILE` and the 0/1/2 exit code, the default mode, the tests
entry (`--entrypoint=tests` with `--list`, `--list-test-cases`,
`--run-exact=<name>`, and the refused `--run`), and the entry list
(`--entrypoint=list`). Both source files were mutated:
`ct_test_unittest_parallel.nim` (legs `M01`–`M72`) and
`ct_test_unittest_parallel/protocol_output.nim` (legs `P01`–`P12`).

**Why a register.** A kill rate is a claim about what the suite can detect.
Every leg below can be measured again from this file alone: the target, the
exact text replaced, the exact replacement, and the cases that go red.

## Result

| pass | tree | mutants | killed | survived | of the survivors |
|---|---|---|---|---|---|
| before | `agents` at `2075be954` | 84 | 29 (34.5%) | 55 | — |
| after | the same, plus the tests of this change | 84 | 65 (77.4%) | 19 | 12 equivalent (5 of them only under the protocol-carrying fork), 3 not promised by the docs, 3 out of reach without nim-entrypoints, 1 timing-only |

No survivor exposed a defect in the promised behaviour. One finding is
recorded below (F1); it is a documentation/code mismatch, not a red test.

## The tests this change adds

* `t_tests_entry_lists_and_selects_exactly` (13 cases, new) — the tests entry
  and the entry list, over two new graph fixtures:
  `fixture_protocol_entry_cases` (a test outside every suite, a skip with a
  reason, a bare skip, a failed check, an exception out of a body, and a suite
  body that prints) and `fixture_protocol_unlistable_name` (a test name with a
  line break). Before this change no test drove `--entrypoint` at all. It
  kills 33 legs: M11–M15, M17–M21, M31–M41, M54–M56, M62, M64, M69, P01–P04,
  P06, P11.
* `t_test_binary_run_one_writes_result_file` (+4 cases) — `skipReason` present
  and exact for `skip(reason)`, absent for a bare `skip()`; `--run=<name>`
  selects like `--run <name>`; an exception out of the body writes `FAIL`, an
  `exception` string, and the exception's message among the checkpoints. It
  kills M01, M08 and M24; the exception case pins behaviour no leg broke.

## How to re-measure one leg

From the repository root, inside the dev shell. The shim's fixtures are graph
artifacts (`repro.nim`, `reprobuild.test_fixtures.ct_shim_fixture_*`); to
measure by hand, build each one with `nim c` at the path the edge writes
(`build/test-fixtures/ct-test-unittest-parallel/<stem>`;
`fixture_m4_parity_suite` with `--threads:on`):

```
cp <target> /tmp/leg.bak && sha256sum <target>          # record first
# apply the replacement below (an exact string replace, which must match once)
# rebuild every fixture that imports the shim, and t_smoke_ct_test_unittest_parallel
# run every test binary of the module: a KILLED leg turns the named cases red
cp /tmp/leg.bak <target> && sha256sum <target>          # must match the first hash
```

Restore by file copy against the hash recorded first, never by re-editing.

The two `t_ct_test_runner_*` tests soft-skip unless `build/bin/repro_test_runner`
and a `ct-test-runner` are built; they were skipped in both passes, so no leg
below counts them.

Both passes were measured on **2026-12-10** with the dev shell's Nim
(`nim-fork-2.3.1-codetracer`, whose `std/unittest` does not yet know the
`--entrypoint` selector) and every leg restored to its recorded hash.

## FINDING F1 — the shim's wider `--run` matching never selects under the fork

The `test` template selects a case for `--run <want>` when `<want>` is the full
name, the bare test name, `<suite>::`, or empty. Under the protocol-carrying
`std/unittest` only the first of those runs anything: the fork reads the same
`--run` as its own and runs only the case whose full name is exactly `<want>`.
`fixture_m4_parity_suite --run beta::` and
`fixture_protocol_three_tests --run addition` both write `FAIL` /
`test not found` and exit 1. The header documents only `--run "<suite>::<test>"`
for the protocol, and names this very interaction when it explains why the
tests entry refuses `--run`; so it is not a broken promise. But the other three
match arms are dead under the toolchain this repository builds with, which is
why `M65`–`M67` survive as equivalent. Either the header says so, or those arms
go.

## Legs

One row per leg. **file**: `M` is `ct_test_unittest_parallel.nim`, `P` is
`ct_test_unittest_parallel/protocol_output.nim`. **replace ⇒ with**: the exact
text, `⏎` marking a line break and each line's indentation as in the source,
where the replaced text occurs exactly once. **red at head**: the test binary
and the cases that fail with the tests of this change (`ENTRY` is
`t_tests_entry_lists_and_selects_exactly`, `RUN`
`t_test_binary_run_one_writes_result_file`, `LIST`
`t_every_test_binary_speaks_list_json_protocol`, `SMOKE`
`t_smoke_ct_test_unittest_parallel`; more than two cases are counted).

| leg | file | replace ⇒ with | before | after | red at head, or disposition |
|---|---|---|---|---|---|
| M01 | M | `gSkipReason = reason` ⇒ `gSkipReason = ""` | SURVIVED | KILLED | RUN: `skip_with_reason_writes_the_reason` |
| M02 | M | ``` # ``skip()`` can never inherit an earlier case's reason. ⏎ gSkipReason = "" ``` ⇒ ``` # ``skip()`` can never inherit an earlier case's reason. ⏎ discard ``` | SURVIVED | SURVIVED | EQUIVALENT — the shim's `skip` override sets `gSkipReason` on every skip, a bare `skip()` included, so clearing it in `testStarted` is never what a later case reads. |
| M03 | M | `started: epochTime(), ⏎ matched: true,` ⇒ `started: epochTime(), ⏎ matched: false,` | KILLED | KILLED | RUN: 9 cases |
| M04 | M | `formatter.current.failureSeen = true` ⇒ `formatter.current.failureSeen = false` | KILLED | KILLED | RUN: `require_failure_writes_fail_document_with_checkpoints` |
| M05 | M | `formatter.current.checkpoints.add(cp)` ⇒ `discard cp` | KILLED | KILLED | RUN: 3 cases |
| M06 | M | `if stackTrace.len > 0 and formatter.current.exception.len == 0:` ⇒ `if stackTrace.len > 0:` | SURVIVED | SURVIVED | EQUIVALENT — only the `test` template's exception handler passes a stack trace, and the body has ended by then: a case reports at most one, so there is no later one to overwrite the first. |
| M07 | M | `if line.strip().len > 0: ⏎   formatter.current.exception = line.strip()` ⇒ `if line.strip().len >= 0: ⏎   formatter.current.exception = line.strip()` | SURVIVED | SURVIVED | EQUIVALENT — a Nim stack trace never starts with a blank line (measured: the first line is `<file>(<line>) <module>`), so `>= 0` picks the same line. |
| M08 | M | `if testResult.status == stdUnittest.TestStatus.SKIPPED: ⏎   formatter.current.skipReason = gSkipReason` ⇒ `if testResult.status != stdUnittest.TestStatus.SKIPPED: ⏎   formatter.current.skipReason = gSkipReason` | SURVIVED | KILLED | RUN: `skip_with_reason_writes_the_reason` |
| M09 | M | `formatter.current.durationMs = ⏎   int((epochTime() - formatter.current.started) * 1000)` ⇒ `formatter.current.durationMs = ⏎   int((epochTime() - formatter.current.started) * 1)` | SURVIVED | SURVIVED | TIMING ONLY — killable only by asserting a duration, which this task rules out. |
| M10 | M | `  gCapturedResult = formatter.current ⏎  ⏎ method suiteEnded` ⇒ `  discard ⏎  ⏎ method suiteEnded` | KILLED | KILLED | RUN: 7 cases |
| M11 | M | `if suite.len > 0: suite & "::" & name else: name` ⇒ `if suite.len >= 0: suite & "::" & name else: name` | SURVIVED | KILLED | ENTRY: 4 cases |
| M12 | M | `of "list": ⏎   return pmEntryDescribe` ⇒ `of "list": ⏎   return pmEntryList` | SURVIVED | KILLED | ENTRY: `entry_list_document_names_both_entries_and_every_test` |
| M13 | M | `of "main": ⏎   return pmEntryRun` ⇒ `of "main": ⏎   return pmEntryUnknown` | SURVIVED | KILLED | ENTRY: `entry_run_of_a_passing_binary_exits_zero_and_main_runs_the_same` |
| M14 | M | `list = true ⏎ testCasesOnly = true` ⇒ `list = true` | SURVIVED | KILLED | ENTRY: `entry_list_test_cases_prints_nothing` |
| M15 | M | `gExactNames.add(p["--run-exact=".len .. ^1])` ⇒ `gExactNames.add(p)` | SURVIVED | KILLED | ENTRY: `run_exact_runs_exactly_the_named_tests` |
| M16 | M | `runGiven = true ⏎ if i + 1 <= paramCount(): ⏎   inc i` ⇒ `runGiven = true ⏎ if false: ⏎   inc i` | SURVIVED | SURVIVED | NOT PROMISED — whether the word after `--run` is its value even when it spells a flag (`--run --list`) is not stated by the header; the documented spellings `--run <name>` and `--run=<name>` are both measured (refused with 64). |
| M17 | M | `elif p.startsWith("--run="): ⏎   runGiven = true ⏎ inc i` ⇒ `elif p.startsWith("--run="): ⏎   runGiven = false ⏎ inc i` | SURVIVED | KILLED | ENTRY: `run_under_the_entry_is_refused_and_nothing_runs`, `run_exact_together_with_run_is_a_usage_error` |
| M18 | M | `if list: ⏎   return (if testCasesOnly` ⇒ `if false: ⏎   return (if testCasesOnly` | SURVIVED | KILLED | ENTRY: 6 cases |
| M19 | M | `if runGiven and gExactNames.len > 0:` ⇒ `if runGiven or gExactNames.len > 0:` | SURVIVED | KILLED | ENTRY: 3 cases |
| M20 | M | `gEntryName = selector.name` ⇒ `discard` | SURVIVED | KILLED | ENTRY: `unknown_entry_exits_64_naming_the_entries` |
| M21 | M | `if selector.taken > 0: ⏎   return detectEntryMode(selector)` ⇒ `if selector.taken > 1: ⏎   return detectEntryMode(selector)` | SURVIVED | KILLED | ENTRY: 14 cases |
| M22 | M | `of "--list": ⏎   return pmListPlain` ⇒ `of "--list": ⏎   return pmListJson` | KILLED | KILLED | LIST: `list_plain_returns_one_name_per_line` |
| M23 | M | `gRunFilter = paramStr(i + 1)` ⇒ `gRunFilter = paramStr(i)` | KILLED | KILLED | RUN: 8 cases |
| M24 | M | `gRunFilter = p[len("--run=") .. ^1]` ⇒ `gRunFilter = p` | SURVIVED | KILLED | RUN: `run_equals_form_selects_like_run` |
| M25 | M | `gRunFilter = p[len("--run=") .. ^1] ⏎ return pmRunOne` ⇒ `gRunFilter = p[len("--run=") .. ^1]` | SURVIVED | SURVIVED | EQUIVALENT UNDER THE FORK — with the shim out of the way, the protocol-carrying `std/unittest` answers `--run=<name>` itself and writes the same document and exit code. |
| M26 | M | `writeShimProtocolLine(entry.suite & "::" & entry.name)` ⇒ `writeShimProtocolLine(entry.name)` | KILLED | KILLED | LIST: `list_plain_returns_one_name_per_line` |
| M27 | M | `node["suite"] = %entry.suite` ⇒ `node["suite"] = %entry.name` | KILLED | KILLED | LIST: `list_json_returns_valid_catalog` |
| M28 | M | `node["line"] = %entry.line` ⇒ `node["line"] = %0` | KILLED | KILLED | LIST: `list_json_returns_valid_catalog` |
| M29 | M | `summary["total"] = %gRegistry.len` ⇒ `summary["total"] = %(gRegistry.len - 1)` | SURVIVED | SURVIVED | NOT PROMISED — the `summary` block of `--list-json` is not part of the documented catalog (`tests` with `name`, `suite`, `file`, `line`). |
| M30 | M | `node["file"] = %entry.file` ⇒ `node["file"] = %""` | KILLED | KILLED | LIST: `list_json_returns_valid_catalog` |
| M31 | M | `if '\n' in name or '\r' in name:` ⇒ `if '\r' in name:` | SURVIVED | KILLED | ENTRY: `a_name_with_a_line_break_refuses_the_whole_list_with_70` |
| M32 | M | `quit(EntryUnlistableExitCode)` ⇒ `quit(0)` | SURVIVED | KILLED | ENTRY: `a_name_with_a_line_break_refuses_the_whole_list_with_70` |
| M33 | M | `"default": "main",` ⇒ `"default": "tests",` | SURVIVED | KILLED | ENTRY: `entry_list_document_names_both_entries_and_every_test` |
| M34 | M | `"entries": registeredEntryNames()}]}` ⇒ `"entries": newSeq[string]()}]}` | SURVIVED | KILLED | ENTRY: `entry_list_document_names_both_entries_and_every_test` |
| M35 | M | `"program": EntryProgramName,` ⇒ `"program": "",` | SURVIVED | KILLED | ENTRY: `entry_list_document_names_both_entries_and_every_test` |
| M36 | M | `if name notin known:` ⇒ `if name in known:` | SURVIVED | KILLED | ENTRY: `run_exact_runs_exactly_the_named_tests`, `run_exact_compares_the_name_as_written_not_as_a_pattern` |
| M37 | M | `  known.join(", ")) ⏎ quit(EntryUsageExitCode)` ⇒ `  known.join(", ")) ⏎ quit(0)` | SURVIVED | KILLED | ENTRY: `run_exact_compares_the_name_as_written_not_as_a_pattern` |
| M38 | M | `elif gEntryRunGiven: ⏎   stderr.writeLine` ⇒ `elif false: ⏎   stderr.writeLine` | SURVIVED | KILLED | ENTRY: `run_under_the_entry_is_refused_and_nothing_runs` |
| M39 | M | `entryTestName(suite, name) in gExactNames` ⇒ `entryTestName(suite, name) notin gExactNames` | SURVIVED | KILLED | ENTRY: 24 cases |
| M40 | M | `elif gEntryRunGiven: ⏎   entrypointsLinked` ⇒ `elif gEntryRunGiven: ⏎   true` | SURVIVED | KILLED | ENTRY: `run_under_the_entry_is_refused_and_nothing_runs` |
| M41 | M | `  entrypointsLinked ⏎ else: ⏎   true` ⇒ `  entrypointsLinked ⏎ else: ⏎   false` | SURVIVED | KILLED | ENTRY: 4 cases |
| M42 | M | `doc["exception"] = newJNull()` ⇒ `doc["exception"] = %""` | KILLED | KILLED | RUN: `abort_fixture_passing_case_document_unchanged` |
| M43 | M | `if skipReason.len > 0: ⏎   doc["skipReason"]` ⇒ `if skipReason.len >= 0: ⏎   doc["skipReason"]` | KILLED | KILLED | RUN: `abort_fixture_passing_case_document_unchanged`, `bare_skip_writes_no_reason` |
| M44 | M | `of stdUnittest.TestStatus.SKIPPED: "SKIP"` ⇒ `of stdUnittest.TestStatus.SKIPPED: "PASS"` | KILLED | KILLED | RUN: 3 cases |
| M45 | M | `of stdUnittest.TestStatus.SKIPPED: 2` ⇒ `of stdUnittest.TestStatus.SKIPPED: 0` | KILLED | KILLED | RUN: 3 cases |
| M46 | M | `result.status = stdUnittest.TestStatus.FAILED ⏎ result.inFlight = false` ⇒ `result.inFlight = false` | KILLED | KILLED | RUN: `require_failure_writes_fail_document_with_checkpoints`, `quit_in_body_writes_fail_document` |
| M47 | M | `if ": Check failed: " in cp: ⏎   failedCheck = cp` ⇒ `if ": Check failed: " in cp: ⏎   discard` | KILLED | KILLED | RUN: `require_failure_writes_fail_document_with_checkpoints` |
| M48 | M | ``` if current.failureSeen: ⏎   # ``check`` ``` ⇒ ``` if not current.failureSeen: ⏎   # ``check`` ``` | KILLED | KILLED | RUN: `require_failure_writes_fail_document_with_checkpoints`, `quit_in_body_writes_fail_document` |
| M49 | M | `if gRunFormatter != nil and gRunFormatter.current.inFlight:` ⇒ `if false:` | KILLED | KILLED | RUN: `require_failure_writes_fail_document_with_checkpoints`, `quit_in_body_writes_fail_document` |
| M50 | M | `if not captured.matched:` ⇒ `if captured.matched:` | KILLED | KILLED | RUN: 10 cases |
| M51 | M | `  gRunFilter ⏎ quit(1)` ⇒ `  gRunFilter ⏎ quit(0)` | KILLED | KILLED | RUN: `missing_test_writes_result_and_exits_nonzero` |
| M52 | M | `writeResultFile(resultFile, "FAIL", 0,` ⇒ `writeResultFile(resultFile, "PASS", 0,` | KILLED | KILLED | RUN: `missing_test_writes_result_and_exits_nonzero` |
| M53 | M | `quit(statusToExitCode(captured.status))` ⇒ `quit(0)` | KILLED | KILLED | RUN: 8 cases |
| M54 | M | `of pmEntryListTestCases: ⏎   quit(0)` ⇒ `of pmEntryListTestCases: ⏎   emitEntryList() ⏎   quit(0)` | SURVIVED | KILLED | ENTRY: `entry_list_test_cases_prints_nothing` |
| M55 | M | `   else: "unknown entry '" & gEntryName & "'") & ⏎   "; the entries are: main, tests") ⏎ quit(EntryUsageExitCode)` ⇒ `   else: "unknown entry '" & gEntryName & "'") & ⏎   "; the entries are: main, tests") ⏎ quit(0)` | SURVIVED | KILLED | ENTRY: `unknown_entry_exits_64_naming_the_entries`, `entrypoint_without_a_name_exits_64` |
| M56 | M | `  "--run matches them") ⏎ quit(EntryUsageExitCode)` ⇒ `  "--run matches them") ⏎ quit(0)` | SURVIVED | KILLED | ENTRY: `run_exact_together_with_run_is_a_usage_error` |
| M57 | M | `if gProtocolMode == pmDefault or gProtocolExitHookQueued:` ⇒ `if gProtocolExitHookQueued:` | SURVIVED | SURVIVED | EQUIVALENT — `handleProtocolExit` does nothing for `pmDefault`, so a hook queued there changes nothing. |
| M58 | M | `if entrypointsLinked and gProtocolMode in EntryModes: ⏎   return` ⇒ `if false: ⏎   return` | SURVIVED | SURVIVED | OUT OF REACH — the branch is taken only where nim-entrypoints is linked; nim-entrypoints is not in this dev shell, and adding it is a dependency change, not a test. |
| M59 | M | `gProtocolExitHookQueued = true` ⇒ `discard` | SURVIVED | SURVIVED | EQUIVALENT — the same hook queued more than once: every branch either quits on its first run or (`pmEntryRun` without a usage error) returns having done nothing. |
| M60 | M | `  stdUnittest.resetOutputFormatters() ⏎   stdUnittest.addOutputFormatter(SilentFormatter()) ⏎ of pmRunOne:` ⇒ `  stdUnittest.resetOutputFormatters() ⏎ of pmRunOne:` | SURVIVED | SURVIVED | EQUIVALENT UNDER THE FORK — this `std/unittest` does not re-add the console formatter after `resetOutputFormatters`, so the silent formatter has nothing to displace; `--list`/`--list-json` stay clean either way (both measured). |
| M61 | M | `of pmRunOne: ⏎   stdUnittest.disableParamFiltering() ⏎   stdUnittest.resetOutputFormatters()` ⇒ `of pmRunOne: ⏎   stdUnittest.disableParamFiltering()` | SURVIVED | SURVIVED | NOT PROMISED — the header promises the result file and the exit code for `--run`, not a silent standard output. |
| M62 | M | `# formatter reports them as in an ordinary run. ⏎ stdUnittest.disableParamFiltering()` ⇒ `# formatter reports them as in an ordinary run. ⏎ discard` | SURVIVED | KILLED | ENTRY: 5 cases |
| M63 | M | `restoreEntryStdout()` ⇒ `discard` | SURVIVED | SURVIVED | OUT OF REACH — `restoreEntryStdout` matters only where nim-entrypoints prints the list; where the shim prints it, the `suite` template diverts descriptor 1 again and the shim writes through the preserved stream. |
| M64 | M | `  pmEntryDescribe}: ⏎ divertStdoutToStderr()` ⇒ `  pmEntryDescribe}: ⏎ discard` | SURVIVED | KILLED | ENTRY: 4 cases |
| M65 | M | `want == ctpSuite & "::" or` ⇒ `false or` | SURVIVED | SURVIVED | EQUIVALENT UNDER THE FORK — see FINDING F1: the fork runs only the test whose full name is the `--run` value, so `<suite>::` never selects a case whatever the shim matches. |
| M66 | M | `if want == fq or want == testName or` ⇒ `if want == fq or` | SURVIVED | SURVIVED | EQUIVALENT UNDER THE FORK — FINDING F1 (a bare test name). |
| M67 | M | `(want == "" and testName != ""):` ⇒ `false:` | SURVIVED | SURVIVED | EQUIVALENT UNDER THE FORK — FINDING F1 (an empty `--run` value); it is not documented either. |
| M68 | M | `if want == fq or want == testName or` ⇒ `if want == testName or` | KILLED | KILLED | RUN: 9 cases |
| M69 | M | `if entryRunWanted(ctpSuite, testName, entrypointsLinked =` ⇒ `if true or entryRunWanted(ctpSuite, testName, entrypointsLinked =` | SURVIVED | KILLED | ENTRY: 19 cases |
| M70 | M | `line: ctpInfo.line))` ⇒ `line: 0))` | KILLED | KILLED | LIST: `list_json_returns_valid_catalog`; SMOKE: `registry_populated_at_module_init` |
| M71 | M | `suite: ctpSuite, ⏎ name: testName,` ⇒ `suite: "", ⏎ name: testName,` | KILLED | KILLED | LIST: `list_json_returns_valid_catalog`, `list_plain_returns_one_name_per_line`; SMOKE: `registry_populated_at_module_init`; ENTRY: 5 cases |
| M72 | M | `let ctpSuite = when declared(testSuiteName): testSuiteName else: ""` ⇒ `let ctpSuite = ""` | KILLED | KILLED | LIST: `list_json_returns_valid_catalog`, `list_plain_returns_one_name_per_line`; SMOKE: `registry_populated_at_module_init`; RUN: 9 cases; ENTRY: 5 cases |
| P01 | P | `if first.startsWith("--entrypoint="):` ⇒ `if false:` | SURVIVED | KILLED | ENTRY: 13 cases |
| P02 | P | `return (paramStr(2), 2)` ⇒ `return ("", 2)` | SURVIVED | KILLED | ENTRY: `entry_list_accepts_the_two_argument_selector` |
| P03 | P | `return ("", 1)` ⇒ `return ("", 0)` | SURVIVED | KILLED | ENTRY: `entrypoint_without_a_name_exits_64` |
| P04 | P | `if selector.name == "list": ⏎   return true` ⇒ `if selector.name == "list": ⏎   return false` | SURVIVED | KILLED | ENTRY: `entry_list_document_names_both_entries_and_every_test` |
| P05 | P | `if argument == "--list" or argument == "--list-json":` ⇒ `if argument == "--list":` | KILLED | KILLED | LIST: `list_json_returns_valid_catalog` |
| P06 | P | `if paramStr(i) in ["--list", "--list-test-cases"]:` ⇒ `if paramStr(i) in ["--list-test-cases"]:` | SURVIVED | KILLED | ENTRY: `entry_list_prints_every_name_one_per_line_on_stdout`, `entry_list_accepts_the_two_argument_selector` |
| P07 | P | `if argument == "--run" or argument.startsWith("--run="): ⏎   return false` ⇒ `if false: ⏎   return false` | SURVIVED | SURVIVED | EQUIVALENT — only decides whether a spare duplicate of descriptor 1 is kept in a run that prints no document. |
| P08 | P | `if saved == errFd:` ⇒ `if false:` | SURVIVED | SURVIVED | EQUIVALENT (measured) — with standard error closed (`2>&-`) the mutant and the original both deliver `--list-json` and `--list` complete on standard output, exit 0. |
| P09 | P | `shimProtocolStdout.write("\n")` ⇒ `discard` | KILLED | KILLED | LIST: `list_plain_returns_one_name_per_line`; ENTRY: `entry_list_prints_every_name_one_per_line_on_stdout`, `entry_list_accepts_the_two_argument_selector` |
| P10 | P | `if not shimProtocolStdoutPreserved: ⏎   return ⏎ flushFile(stdout) ⏎ if shimDup2Fd(shimSavedFd` ⇒ `if true: ⏎   return ⏎ flushFile(stdout) ⏎ if shimDup2Fd(shimSavedFd` | SURVIVED | SURVIVED | OUT OF REACH — as M63: a no-op `restoreEntryStdout` is observable only in a program built with nim-entrypoints. |
| P11 | P | `if not shimProtocolStdoutPreserved or shimStdoutDiverted:` ⇒ `if true:` | SURVIVED | KILLED | ENTRY: 4 cases |
| P12 | P | `preserveShimProtocolStdout()` ⇒ `discard` | KILLED | KILLED | LIST: `list_json_returns_valid_catalog`, `list_plain_returns_one_name_per_line`; ENTRY: 4 cases |
