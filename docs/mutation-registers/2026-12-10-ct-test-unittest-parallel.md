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

## Update 2026-12-11: the shim stands down under the selector

The shim no longer answers the run-time selector itself. When the first
argument is `--entrypoint[=<name>]` (also `--entrypoint <name>`) or
`--exec-protocol=<id>`, it reads none of its flags and leaves the command line
to `std/unittest` and, in a program that links it, nim-entrypoints. It keeps
the classic flags (`--list`, `--list-json`, `--run`, `$NIMTEST_RESULT_FILE`).
So the tests entry and the entry list described above are gone, and so is the
code 37 of the legs below mutated.

* **Retired, 37 legs:** M11–M21, M31–M41, M54–M56, M58, M62–M64, M69, P01–P04,
  P06, P10, P11. Each row says so and why: the code is gone. 33 of them were
  KILLED and 4 (M16, M58, M63, P10) had survived.
* **`t_tests_entry_lists_and_selects_exactly` rewritten, still 13 cases.**
  The cases that drove the classic flags now drive them without the selector
  (`--list`, `--run <name>`, `--run=<name>`, no argument). The cases that
  drove the tests entry or the entry list now check the stand-down. With the
  selector first, the shim lists nothing of its own, prints no entry list,
  refuses nothing (no 64, no 70), runs no test and writes no result file.
  Measured with the dev shell's `nim-fork-2.3.1-codetracer`: in a classic
  build without nim-entrypoints, `std/unittest` then runs no test either. It
  prints only the suite banners and the suite bodies' own output, and exits 0.
  The fixtures do not link nim-entrypoints. Where a program does,
  `t_shim_answers_test_protocol` checks that nim-entrypoints' own listing
  answers.
* **Re-measured on 2026-12-11** with the rewritten test, every leg still in the
  source that the register credited to ENTRY: M71, M72, P09 and P12 are
  KILLED. M65–M67 were measured again and SURVIVE, as F1 says. Three new legs
  for the stand-down itself are N01–N03, all KILLED. Each leg was applied as an
  exact single-match replacement. The three fixtures this test drives were
  rebuilt, the test binary was run, and the file was restored and compared
  byte for byte with `HEAD`. The baseline run after the last leg was 13 OK.
* **Not re-measured:** the legs credited only to RUN, LIST or SMOKE. Their
  replaced text still occurs exactly once in the current source (checked), but
  their kill status is the 2026-12-10 measurement.

| pass | tree | legs | killed | survived |
|---|---|---|---|---|
| after the stand-down | the shim that stands down, with the rewritten ENTRY test | 50 (84 − 37 retired + 3 new) | 35 | 15 (12 equivalent, 2 not promised, 1 timing-only) |

## Update 2026-12-12: a command line not addressed to the program is refused, and names carry every suite

Two behaviours of the shim's classic build changed.

* **Refusal.** In a classic program without nim-entrypoints, a first
  argument `--exec-protocol=<id>` or `--entrypoint[=<name>]` (also
  `--entrypoint <name>`) is not addressed to the program. The shim's first
  `suite` or `test` to run now refuses it before any test runs: no test, no
  answer file, a message on standard error that names `-d:entrypoint=tests`
  and `--import:unittest_entry`, and exit 64 (`refuseNotAddressed`,
  `protocol_output.nim`). This resolves FINDING F3. Where nim-entrypoints is
  in the program (decided where each `suite` / `test` is written) such a
  command line is still nim-entrypoints', and the shim reads none of its
  flags.
* **Names.** A test's classic name carries every enclosing suite, outermost
  first (`outer::inner::deep`), in `--list`, in `--list-json` (whose
  `suite` is the whole path) and in the `--run` match. The fork's
  `std/unittest` runs a `--run` case only when its own `<suite>::<test>`
  matches, taking `<suite>` from the `testSuiteName` in scope, so the shim
  puts the whole path there before it hands the case over (see F1).

What that does to the register:

* **N01–N03:** the text they replace is unchanged; the ENTRY cases that
  kill them were renamed (`the_two_argument_selector_is_refused_and_nothing_is_listed`,
  `run_after_the_selector_is_refused_and_nothing_runs`,
  `run_exact_with_run_after_the_selector_is_refused`) and now assert the
  refusal instead of the stand-down. Not re-measured.
* **M72:** its replaced text is gone. The line is now
  `let ctpSuite = when declared(ctpSuitePath): ctpSuitePath else: ""`; leg
  S02 below mutates it.
* **M65–M67, M68:** the match arms are unchanged; `ctpSuite` is now the
  whole path. Not re-measured.
* **`t_tests_entry_lists_and_selects_exactly`:** 13 → 15 cases (one for
  the test protocol refused with no answer, one for nested names), and the
  fixture `fixture_protocol_entry_cases` gains `outer::inner::deep`.
* **`t_shim_answers_test_protocol`:** its classic case (renamed `a classic
  build keeps the shim's flags and refuses a protocol`) asserts the refusal,
  and compiles a program whose only test is outside every suite, which only
  the `test` site can refuse (leg R02).

New legs, measured on 2026-12-12 against reprobuild `14f1aa8d4a` plus this
change, each applied as an exact single-match replacement, the three
fixtures ENTRY drives rebuilt, the test binary run, and both files restored
and compared with `cmp` (R07 drives `t_shim_answers_test_protocol`, which
compiles its own programs, instead):

| leg | file | replace ⇒ with | result | red at head, or disposition |
|---|---|---|---|---|
| R01 | M | `when not (declared(selectedEntry) or declared(frameworkArgs)): ⏎   refuseNotAddressed() ⏎ let ctpParentSuitePath` ⇒ `when false: ⏎   refuseNotAddressed() ⏎ let ctpParentSuitePath` | SURVIVED | EQUIVALENT — the `suite`'s own refusal: without it the suite's first `test` refuses, still before any test runs. Only the suite's own code ahead of that test runs, which the refusal does not promise to stop (module code ahead of it runs too). |
| R02 | M | ``` # As in ``suite``: before this test runs. ⏎   refuseNotAddressed() ``` ⇒ ``` # As in ``suite``: before this test runs. ⏎   discard ``` | KILLED | `t_shim_answers_test_protocol`: `a classic build keeps the shim's flags and refuses a protocol` (a program whose only test is outside every suite; ENTRY's fixtures all have a suite, whose refusal stands in, so ENTRY alone leaves it SURVIVED) |
| R03 | P | `if not firstArgumentIsForAnother(): ⏎   return ⏎ var program` ⇒ `if true: ⏎   return ⏎ var program` | KILLED | ENTRY: 12 cases (every refusal case, and the selector halves of `no_argument_runs_every_test_and_fails_when_one_failed`, `a_passing_binary_exits_zero_and_no_selector_runs_it`, `run_runs_exactly_the_named_test`, `a_name_with_a_line_break_is_whole_in_the_catalog_only`) |
| R04 | P | `exitNow(NotAddressedExitCode)` ⇒ `discard` | KILLED | ENTRY: the same 12 cases |
| R05 | P | `const NotAddressedExitCode* = 64` ⇒ `const NotAddressedExitCode* = 0` | KILLED | ENTRY: the same 12 cases |
| R06 | P | `"--import:unittest_entry (the std/unittest adapter)")` ⇒ `"(the std/unittest adapter)")` | KILLED | ENTRY: the same 12 cases |
| R07 | M | `when not (declared(selectedEntry) or declared(frameworkArgs)): ⏎   # As in ``suite``` ⇒ `when true: ⏎   # As in ``suite``` | KILLED | `t_shim_answers_test_protocol`: `with nim-entrypoints: test-only stops the compile, classic answers` (a program with nim-entrypoints would refuse its own selector) |
| S01 | M | `if ctpParentSuitePath.len > 0: ctpParentSuitePath & "::" & suiteName` ⇒ `if false: ctpParentSuitePath & "::" & suiteName` | KILLED | ENTRY: `list_prints_every_name_one_per_line_on_stdout`, `a_nested_suite_s_test_is_named_after_every_enclosing_suite` |
| S02 | M | `let ctpSuite = when declared(ctpSuitePath): ctpSuitePath else: ""` ⇒ `let ctpSuite = when declared(testSuiteName): testSuiteName else: ""` (the innermost suite, as before) | KILLED | ENTRY: `list_prints_every_name_one_per_line_on_stdout`, `a_nested_suite_s_test_is_named_after_every_enclosing_suite` |
| S03 | M | `let testSuiteName {.inject, used.} = ctpSuite` ⇒ `discard` | KILLED | ENTRY: `a_nested_suite_s_test_is_named_after_every_enclosing_suite` (the fork no longer runs `--run outer::inner::deep`) |

The baseline after the last leg: ENTRY 15 OK, `t_shim_answers_test_protocol` 9 OK.

| pass | legs | killed | survived |
|---|---|---|---|
| this update | 10 new (R01–R07, S01–S03) | 9 | 1 (R01, equivalent) |

## FINDING F2 — a line break in a name breaks the plain `--list`

`fixture_protocol_unlistable_name --list` prints `names::ordinary`, then
`names::line` and `break` on two lines, and exits 0. A tool reading the plain
list reads three tests, one of which does not exist. `--list-json` carries the
name whole (`"names::line\nbreak"`). Only the removed tests entry refused such
a name (exit 70). The classic `--list` never did, and its documentation says
nothing about it. The rewritten case asserts the catalog and the stand-down,
and pins the plain list as it is today (three lines, exit 0) with a comment
that it is not a promise. Either `--list` refuses such a name or the header
says that `--list-json` is the only listing that carries it.

## FINDING F3 — a selector nothing answers exits 0

**Resolved 2026-12-12:** such a command line is refused with exit 64; see
the update above. The text below is the finding as it was.

With the selector first, a classic program without nim-entrypoints runs no
test, writes no result file, prints only its suite banners and the suite
bodies' own output, and exits 0 (measured for `--entrypoint=tests` alone and
followed by `--list`, `--list-test-cases`, `--run` or `--run-exact=`, for
`--entrypoint tests --list`, and for `--entrypoint=list`, `--entrypoint=nope`,
`--entrypoint=main` and a bare `--entrypoint`). The shim has
stood down, so the code is `std/unittest`'s, which documents that it runs no
test and writes no answer and names no exit code. Reprobuild's own per-test
collection relies on that 0: it asks `--entrypoint=list` first and runs a
binary that prints no entry list as a whole. A person who types the
selector at a binary without entries sees what looks like a pass. The
stand-down cases pin the 0 as today's answer, with a comment that it is not
a promise.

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
| M11 | M | `if suite.len > 0: suite & "::" & name else: name` ⇒ `if suite.len >= 0: suite & "::" & name else: name` | SURVIVED | KILLED | ENTRY: 4 cases **RETIRED 2026-12-11** — the code is gone: `entryTestName`, the tests entry's naming was removed when the shim stopped answering the selector itself; nothing is left to mutate. |
| M12 | M | `of "list": ⏎   return pmEntryDescribe` ⇒ `of "list": ⏎   return pmEntryList` | SURVIVED | KILLED | ENTRY: `entry_list_document_names_both_entries_and_every_test` **RETIRED 2026-12-11** — the code is gone: the selector's entry dispatch (`list`) was removed when the shim stopped answering the selector itself; nothing is left to mutate. |
| M13 | M | `of "main": ⏎   return pmEntryRun` ⇒ `of "main": ⏎   return pmEntryUnknown` | SURVIVED | KILLED | ENTRY: `entry_run_of_a_passing_binary_exits_zero_and_main_runs_the_same` **RETIRED 2026-12-11** — the code is gone: the selector's entry dispatch (`main`) was removed when the shim stopped answering the selector itself; nothing is left to mutate. |
| M14 | M | `list = true ⏎ testCasesOnly = true` ⇒ `list = true` | SURVIVED | KILLED | ENTRY: `entry_list_test_cases_prints_nothing` **RETIRED 2026-12-11** — the code is gone: the tests entry's `--list-test-cases` was removed when the shim stopped answering the selector itself; nothing is left to mutate. |
| M15 | M | `gExactNames.add(p["--run-exact=".len .. ^1])` ⇒ `gExactNames.add(p)` | SURVIVED | KILLED | ENTRY: `run_exact_runs_exactly_the_named_tests` **RETIRED 2026-12-11** — the code is gone: the tests entry's `--run-exact=` parsing was removed when the shim stopped answering the selector itself; nothing is left to mutate. |
| M16 | M | `runGiven = true ⏎ if i + 1 <= paramCount(): ⏎   inc i` ⇒ `runGiven = true ⏎ if false: ⏎   inc i` | SURVIVED | SURVIVED | NOT PROMISED — whether the word after `--run` is its value even when it spells a flag (`--run --list`) is not stated by the header; the documented spellings `--run <name>` and `--run=<name>` are both measured (refused with 64). **RETIRED 2026-12-11** — the code is gone: the tests entry's `--run` refusal parsing was removed when the shim stopped answering the selector itself; nothing is left to mutate. |
| M17 | M | `elif p.startsWith("--run="): ⏎   runGiven = true ⏎ inc i` ⇒ `elif p.startsWith("--run="): ⏎   runGiven = false ⏎ inc i` | SURVIVED | KILLED | ENTRY: `run_under_the_entry_is_refused_and_nothing_runs`, `run_exact_together_with_run_is_a_usage_error` **RETIRED 2026-12-11** — the code is gone: the tests entry's `--run=` refusal parsing was removed when the shim stopped answering the selector itself; nothing is left to mutate. |
| M18 | M | `if list: ⏎   return (if testCasesOnly` ⇒ `if false: ⏎   return (if testCasesOnly` | SURVIVED | KILLED | ENTRY: 6 cases **RETIRED 2026-12-11** — the code is gone: the tests entry's list mode was removed when the shim stopped answering the selector itself; nothing is left to mutate. |
| M19 | M | `if runGiven and gExactNames.len > 0:` ⇒ `if runGiven or gExactNames.len > 0:` | SURVIVED | KILLED | ENTRY: 3 cases **RETIRED 2026-12-11** — the code is gone: the tests entry's `--run-exact`/`--run` usage check was removed when the shim stopped answering the selector itself; nothing is left to mutate. |
| M20 | M | `gEntryName = selector.name` ⇒ `discard` | SURVIVED | KILLED | ENTRY: `unknown_entry_exits_64_naming_the_entries` **RETIRED 2026-12-11** — the code is gone: the selector's entry name record was removed when the shim stopped answering the selector itself; nothing is left to mutate. |
| M21 | M | `if selector.taken > 0: ⏎   return detectEntryMode(selector)` ⇒ `if selector.taken > 1: ⏎   return detectEntryMode(selector)` | SURVIVED | KILLED | ENTRY: 14 cases **RETIRED 2026-12-11** — the code is gone: the selector dispatch into the tests entry was removed when the shim stopped answering the selector itself; nothing is left to mutate. |
| M22 | M | `of "--list": ⏎   return pmListPlain` ⇒ `of "--list": ⏎   return pmListJson` | KILLED | KILLED | LIST: `list_plain_returns_one_name_per_line` |
| M23 | M | `gRunFilter = paramStr(i + 1)` ⇒ `gRunFilter = paramStr(i)` | KILLED | KILLED | RUN: 8 cases |
| M24 | M | `gRunFilter = p[len("--run=") .. ^1]` ⇒ `gRunFilter = p` | SURVIVED | KILLED | RUN: `run_equals_form_selects_like_run` |
| M25 | M | `gRunFilter = p[len("--run=") .. ^1] ⏎ return pmRunOne` ⇒ `gRunFilter = p[len("--run=") .. ^1]` | SURVIVED | SURVIVED | EQUIVALENT UNDER THE FORK — with the shim out of the way, the protocol-carrying `std/unittest` answers `--run=<name>` itself and writes the same document and exit code. |
| M26 | M | `writeShimProtocolLine(entry.suite & "::" & entry.name)` ⇒ `writeShimProtocolLine(entry.name)` | KILLED | KILLED | LIST: `list_plain_returns_one_name_per_line` |
| M27 | M | `node["suite"] = %entry.suite` ⇒ `node["suite"] = %entry.name` | KILLED | KILLED | LIST: `list_json_returns_valid_catalog` |
| M28 | M | `node["line"] = %entry.line` ⇒ `node["line"] = %0` | KILLED | KILLED | LIST: `list_json_returns_valid_catalog` |
| M29 | M | `summary["total"] = %gRegistry.len` ⇒ `summary["total"] = %(gRegistry.len - 1)` | SURVIVED | SURVIVED | NOT PROMISED — the `summary` block of `--list-json` is not part of the documented catalog (`tests` with `name`, `suite`, `file`, `line`). |
| M30 | M | `node["file"] = %entry.file` ⇒ `node["file"] = %""` | KILLED | KILLED | LIST: `list_json_returns_valid_catalog` |
| M31 | M | `if '\n' in name or '\r' in name:` ⇒ `if '\r' in name:` | SURVIVED | KILLED | ENTRY: `a_name_with_a_line_break_refuses_the_whole_list_with_70` **RETIRED 2026-12-11** — the code is gone: the tests entry's line-break refusal was removed when the shim stopped answering the selector itself; nothing is left to mutate. |
| M32 | M | `quit(EntryUnlistableExitCode)` ⇒ `quit(0)` | SURVIVED | KILLED | ENTRY: `a_name_with_a_line_break_refuses_the_whole_list_with_70` **RETIRED 2026-12-11** — the code is gone: the tests entry's exit 70 was removed when the shim stopped answering the selector itself; nothing is left to mutate. |
| M33 | M | `"default": "main",` ⇒ `"default": "tests",` | SURVIVED | KILLED | ENTRY: `entry_list_document_names_both_entries_and_every_test` **RETIRED 2026-12-11** — the code is gone: the `entrypoints/1` entry list was removed when the shim stopped answering the selector itself; nothing is left to mutate. |
| M34 | M | `"entries": registeredEntryNames()}]}` ⇒ `"entries": newSeq[string]()}]}` | SURVIVED | KILLED | ENTRY: `entry_list_document_names_both_entries_and_every_test` **RETIRED 2026-12-11** — the code is gone: the `entrypoints/1` entry list was removed when the shim stopped answering the selector itself; nothing is left to mutate. |
| M35 | M | `"program": EntryProgramName,` ⇒ `"program": "",` | SURVIVED | KILLED | ENTRY: `entry_list_document_names_both_entries_and_every_test` **RETIRED 2026-12-11** — the code is gone: the `entrypoints/1` entry list was removed when the shim stopped answering the selector itself; nothing is left to mutate. |
| M36 | M | `if name notin known:` ⇒ `if name in known:` | SURVIVED | KILLED | ENTRY: `run_exact_runs_exactly_the_named_tests`, `run_exact_compares_the_name_as_written_not_as_a_pattern` **RETIRED 2026-12-11** — the code is gone: the `--run-exact` name check was removed when the shim stopped answering the selector itself; nothing is left to mutate. |
| M37 | M | `  known.join(", ")) ⏎ quit(EntryUsageExitCode)` ⇒ `  known.join(", ")) ⏎ quit(0)` | SURVIVED | KILLED | ENTRY: `run_exact_compares_the_name_as_written_not_as_a_pattern` **RETIRED 2026-12-11** — the code is gone: the `--run-exact` refusal exit 64 was removed when the shim stopped answering the selector itself; nothing is left to mutate. |
| M38 | M | `elif gEntryRunGiven: ⏎   stderr.writeLine` ⇒ `elif false: ⏎   stderr.writeLine` | SURVIVED | KILLED | ENTRY: `run_under_the_entry_is_refused_and_nothing_runs` **RETIRED 2026-12-11** — the code is gone: the tests entry's `--run` refusal was removed when the shim stopped answering the selector itself; nothing is left to mutate. |
| M39 | M | `entryTestName(suite, name) in gExactNames` ⇒ `entryTestName(suite, name) notin gExactNames` | SURVIVED | KILLED | ENTRY: 24 cases **RETIRED 2026-12-11** — the code is gone: the `--run-exact` selection was removed when the shim stopped answering the selector itself; nothing is left to mutate. |
| M40 | M | `elif gEntryRunGiven: ⏎   entrypointsLinked` ⇒ `elif gEntryRunGiven: ⏎   true` | SURVIVED | KILLED | ENTRY: `run_under_the_entry_is_refused_and_nothing_runs` **RETIRED 2026-12-11** — the code is gone: the tests entry's `--run` refusal was removed when the shim stopped answering the selector itself; nothing is left to mutate. |
| M41 | M | `  entrypointsLinked ⏎ else: ⏎   true` ⇒ `  entrypointsLinked ⏎ else: ⏎   false` | SURVIVED | KILLED | ENTRY: 4 cases **RETIRED 2026-12-11** — the code is gone: the tests entry's run guard was removed when the shim stopped answering the selector itself; nothing is left to mutate. |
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
| M54 | M | `of pmEntryListTestCases: ⏎   quit(0)` ⇒ `of pmEntryListTestCases: ⏎   emitEntryList() ⏎   quit(0)` | SURVIVED | KILLED | ENTRY: `entry_list_test_cases_prints_nothing` **RETIRED 2026-12-11** — the code is gone: the tests entry's `--list-test-cases` exit was removed when the shim stopped answering the selector itself; nothing is left to mutate. |
| M55 | M | `   else: "unknown entry '" & gEntryName & "'") & ⏎   "; the entries are: main, tests") ⏎ quit(EntryUsageExitCode)` ⇒ `   else: "unknown entry '" & gEntryName & "'") & ⏎   "; the entries are: main, tests") ⏎ quit(0)` | SURVIVED | KILLED | ENTRY: `unknown_entry_exits_64_naming_the_entries`, `entrypoint_without_a_name_exits_64` **RETIRED 2026-12-11** — the code is gone: the unknown-entry refusal was removed when the shim stopped answering the selector itself; nothing is left to mutate. |
| M56 | M | `  "--run matches them") ⏎ quit(EntryUsageExitCode)` ⇒ `  "--run matches them") ⏎ quit(0)` | SURVIVED | KILLED | ENTRY: `run_exact_together_with_run_is_a_usage_error` **RETIRED 2026-12-11** — the code is gone: the `--run-exact`/`--run` usage refusal was removed when the shim stopped answering the selector itself; nothing is left to mutate. |
| M57 | M | `if gProtocolMode == pmDefault or gProtocolExitHookQueued:` ⇒ `if gProtocolExitHookQueued:` | SURVIVED | SURVIVED | EQUIVALENT — `handleProtocolExit` does nothing for `pmDefault`, so a hook queued there changes nothing. |
| M58 | M | `if entrypointsLinked and gProtocolMode in EntryModes: ⏎   return` ⇒ `if false: ⏎   return` | SURVIVED | SURVIVED | OUT OF REACH — the branch is taken only where nim-entrypoints is linked; nim-entrypoints is not in this dev shell, and adding it is a dependency change, not a test. **RETIRED 2026-12-11** — the code is gone: the hook skip where nim-entrypoints answers the entry was removed when the shim stopped answering the selector itself; nothing is left to mutate. |
| M59 | M | `gProtocolExitHookQueued = true` ⇒ `discard` | SURVIVED | SURVIVED | EQUIVALENT — the same hook queued more than once: every branch either quits on its first run or (`pmEntryRun` without a usage error) returns having done nothing. |
| M60 | M | `  stdUnittest.resetOutputFormatters() ⏎   stdUnittest.addOutputFormatter(SilentFormatter()) ⏎ of pmRunOne:` ⇒ `  stdUnittest.resetOutputFormatters() ⏎ of pmRunOne:` | SURVIVED | SURVIVED | EQUIVALENT UNDER THE FORK — this `std/unittest` does not re-add the console formatter after `resetOutputFormatters`, so the silent formatter has nothing to displace; `--list`/`--list-json` stay clean either way (both measured). |
| M61 | M | `of pmRunOne: ⏎   stdUnittest.disableParamFiltering() ⏎   stdUnittest.resetOutputFormatters()` ⇒ `of pmRunOne: ⏎   stdUnittest.disableParamFiltering()` | SURVIVED | SURVIVED | NOT PROMISED — the header promises the result file and the exit code for `--run`, not a silent standard output. |
| M62 | M | `# formatter reports them as in an ordinary run. ⏎ stdUnittest.disableParamFiltering()` ⇒ `# formatter reports them as in an ordinary run. ⏎ discard` | SURVIVED | KILLED | ENTRY: 5 cases **RETIRED 2026-12-11** — the code is gone: the tests entry's run set-up was removed when the shim stopped answering the selector itself; nothing is left to mutate. |
| M63 | M | `restoreEntryStdout()` ⇒ `discard` | SURVIVED | SURVIVED | OUT OF REACH — `restoreEntryStdout` matters only where nim-entrypoints prints the list; where the shim prints it, the `suite` template diverts descriptor 1 again and the shim writes through the preserved stream. **RETIRED 2026-12-11** — the code is gone: `restoreEntryStdout` was removed when the shim stopped answering the selector itself; nothing is left to mutate. |
| M64 | M | `  pmEntryDescribe}: ⏎ divertStdoutToStderr()` ⇒ `  pmEntryDescribe}: ⏎ discard` | SURVIVED | KILLED | ENTRY: 4 cases **RETIRED 2026-12-11** — the code is gone: the tests entry's stdout diversion was removed when the shim stopped answering the selector itself; nothing is left to mutate. |
| M65 | M | `want == ctpSuite & "::" or` ⇒ `false or` | SURVIVED | SURVIVED | EQUIVALENT UNDER THE FORK — see FINDING F1: the fork runs only the test whose full name is the `--run` value, so `<suite>::` never selects a case whatever the shim matches. **Re-measured 2026-12-11: SURVIVED**, as F1 predicts; the rewritten ENTRY case `run_compares_the_full_name_as_written_not_as_a_pattern` measures the fork's refusal of these spellings, not the shim's arm. |
| M66 | M | `if want == fq or want == testName or` ⇒ `if want == fq or` | SURVIVED | SURVIVED | EQUIVALENT UNDER THE FORK — FINDING F1 (a bare test name). **Re-measured 2026-12-11: SURVIVED**, as F1 predicts; the rewritten ENTRY case `run_compares_the_full_name_as_written_not_as_a_pattern` measures the fork's refusal of these spellings, not the shim's arm. |
| M67 | M | `(want == "" and testName != ""):` ⇒ `false:` | SURVIVED | SURVIVED | EQUIVALENT UNDER THE FORK — FINDING F1 (an empty `--run` value); it is not documented either. **Re-measured 2026-12-11: SURVIVED**, as F1 predicts; the rewritten ENTRY case `run_compares_the_full_name_as_written_not_as_a_pattern` measures the fork's refusal of these spellings, not the shim's arm. |
| M68 | M | `if want == fq or want == testName or` ⇒ `if want == testName or` | KILLED | KILLED | RUN: 9 cases |
| M69 | M | `if entryRunWanted(ctpSuite, testName, entrypointsLinked =` ⇒ `if true or entryRunWanted(ctpSuite, testName, entrypointsLinked =` | SURVIVED | KILLED | ENTRY: 19 cases **RETIRED 2026-12-11** — the code is gone: the tests entry's run guard in `test` was removed when the shim stopped answering the selector itself; nothing is left to mutate. |
| M70 | M | `line: ctpInfo.line))` ⇒ `line: 0))` | KILLED | KILLED | LIST: `list_json_returns_valid_catalog`; SMOKE: `registry_populated_at_module_init` |
| M71 | M | `suite: ctpSuite, ⏎ name: testName,` ⇒ `suite: "", ⏎ name: testName,` | KILLED | KILLED | LIST: `list_json_returns_valid_catalog`, `list_plain_returns_one_name_per_line`; SMOKE: `registry_populated_at_module_init`; ENTRY: 5 cases. **Re-measured 2026-12-11: KILLED** — ENTRY: `list_prints_every_name_one_per_line_on_stdout`, `a_name_with_a_line_break_is_whole_in_the_catalog_only` |
| M72 | M | `let ctpSuite = when declared(testSuiteName): testSuiteName else: ""` ⇒ `let ctpSuite = ""` | KILLED | KILLED | LIST: `list_json_returns_valid_catalog`, `list_plain_returns_one_name_per_line`; SMOKE: `registry_populated_at_module_init`; RUN: 9 cases; ENTRY: 5 cases. **Re-measured 2026-12-11: KILLED** — ENTRY: `list_prints_every_name_one_per_line_on_stdout`, `run_runs_exactly_the_named_test`, `a_name_with_a_line_break_is_whole_in_the_catalog_only` **REPLACED 2026-12-12** — the line now reads `ctpSuitePath`, the whole suite path; leg S02 mutates it. |
| P01 | P | `if first.startsWith("--entrypoint="):` ⇒ `if false:` | SURVIVED | KILLED | ENTRY: 13 cases **RETIRED 2026-12-11** — the code is gone: the selector parser (`--entrypoint=`) was removed when the shim stopped answering the selector itself; nothing is left to mutate. |
| P02 | P | `return (paramStr(2), 2)` ⇒ `return ("", 2)` | SURVIVED | KILLED | ENTRY: `entry_list_accepts_the_two_argument_selector` **RETIRED 2026-12-11** — the code is gone: the selector parser (`--entrypoint <name>`) was removed when the shim stopped answering the selector itself; nothing is left to mutate. |
| P03 | P | `return ("", 1)` ⇒ `return ("", 0)` | SURVIVED | KILLED | ENTRY: `entrypoint_without_a_name_exits_64` **RETIRED 2026-12-11** — the code is gone: the selector parser (bare `--entrypoint`) was removed when the shim stopped answering the selector itself; nothing is left to mutate. |
| P04 | P | `if selector.name == "list": ⏎   return true` ⇒ `if selector.name == "list": ⏎   return false` | SURVIVED | KILLED | ENTRY: `entry_list_document_names_both_entries_and_every_test` **RETIRED 2026-12-11** — the code is gone: the selector's `list` claim of stdout was removed when the shim stopped answering the selector itself; nothing is left to mutate. |
| P05 | P | `if argument == "--list" or argument == "--list-json":` ⇒ `if argument == "--list":` | KILLED | KILLED | LIST: `list_json_returns_valid_catalog` |
| P06 | P | `if paramStr(i) in ["--list", "--list-test-cases"]:` ⇒ `if paramStr(i) in ["--list-test-cases"]:` | SURVIVED | KILLED | ENTRY: `entry_list_prints_every_name_one_per_line_on_stdout`, `entry_list_accepts_the_two_argument_selector` **RETIRED 2026-12-11** — the code is gone: the tests entry's stdout claim was removed when the shim stopped answering the selector itself; nothing is left to mutate. |
| P07 | P | `if argument == "--run" or argument.startsWith("--run="): ⏎   return false` ⇒ `if false: ⏎   return false` | SURVIVED | SURVIVED | EQUIVALENT — only decides whether a spare duplicate of descriptor 1 is kept in a run that prints no document. |
| P08 | P | `if saved == errFd:` ⇒ `if false:` | SURVIVED | SURVIVED | EQUIVALENT (measured) — with standard error closed (`2>&-`) the mutant and the original both deliver `--list-json` and `--list` complete on standard output, exit 0. |
| P09 | P | `shimProtocolStdout.write("\n")` ⇒ `discard` | KILLED | KILLED | LIST: `list_plain_returns_one_name_per_line`; ENTRY: `entry_list_prints_every_name_one_per_line_on_stdout`, `entry_list_accepts_the_two_argument_selector`. **Re-measured 2026-12-11: KILLED** — ENTRY: `list_prints_every_name_one_per_line_on_stdout` |
| P10 | P | `if not shimProtocolStdoutPreserved: ⏎   return ⏎ flushFile(stdout) ⏎ if shimDup2Fd(shimSavedFd` ⇒ `if true: ⏎   return ⏎ flushFile(stdout) ⏎ if shimDup2Fd(shimSavedFd` | SURVIVED | SURVIVED | OUT OF REACH — as M63: a no-op `restoreEntryStdout` is observable only in a program built with nim-entrypoints. **RETIRED 2026-12-11** — the code is gone: `restoreEntryStdout` was removed when the shim stopped answering the selector itself; nothing is left to mutate. |
| P11 | P | `if not shimProtocolStdoutPreserved or shimStdoutDiverted:` ⇒ `if true:` | SURVIVED | KILLED | ENTRY: 4 cases **RETIRED 2026-12-11** — the code is gone: the tests entry's stdout diversion was removed when the shim stopped answering the selector itself; nothing is left to mutate. |
| P12 | P | `preserveShimProtocolStdout()` ⇒ `discard` | KILLED | KILLED | LIST: `list_json_returns_valid_catalog`, `list_plain_returns_one_name_per_line`; ENTRY: 4 cases. **Re-measured 2026-12-11: KILLED** — ENTRY: `list_prints_every_name_one_per_line_on_stdout`, `a_name_with_a_line_break_is_whole_in_the_catalog_only` |
| N01 | P | `first.startsWith("--entrypoint=") or first == "--entrypoint"` ⇒ `false or first == "--entrypoint"` | — | — | Added 2026-12-11. KILLED — ENTRY: `the_two_argument_selector_is_another_s_and_the_shim_lists_nothing`, `run_after_the_selector_is_not_the_shim_s_and_nothing_runs`, `run_exact_with_run_after_the_selector_is_not_the_shim_s`, `a_name_with_a_line_break_is_whole_in_the_catalog_only` |
| N02 | P | `first.startsWith("--entrypoint=") or first == "--entrypoint"` ⇒ `first.startsWith("--entrypoint=") or false` | — | — | Added 2026-12-11. KILLED — ENTRY: `the_two_argument_selector_is_another_s_and_the_shim_lists_nothing` |
| N03 | M | `if firstArgumentIsForAnother(): ⏎   return ⏎ var i = 1` ⇒ `if false: ⏎   return ⏎ var i = 1` | — | — | Added 2026-12-11. KILLED — ENTRY: `the_two_argument_selector_is_another_s_and_the_shim_lists_nothing`, `run_after_the_selector_is_not_the_shim_s_and_nothing_runs`, `run_exact_with_run_after_the_selector_is_not_the_shim_s`, `a_name_with_a_line_break_is_whole_in_the_catalog_only` |
