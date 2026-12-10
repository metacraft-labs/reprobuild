# Mutation register — `libs/ct_test_interface`

**What is under test.** The cross-framework test contract every runner and
adapter imports: the three RunQuota extension declarations
(`test_execution_extension`, `codetracer_test_extension`,
`test_run_context_extension` — registry triple, ladder, row columns, required
columns, dotted name, the `runquota_ladder` re-export) and the handle types in
`types.nim`. The module is pure data, so every mutant is a changed value, a
dropped flag or element, a reordered list, a changed type shape or a dropped
re-export.

**Why this file exists in the repository.** A mutation summary is a claim
about what a suite can detect; every leg below is reproducible from this file
alone: the target, the exact text replaced, the exact replacement, and the
binary that goes red.

**How to re-measure one leg.** From the repository root, inside the dev shell,
with `../runquota` (or `$RUNQUOTA_SRC`) at the revision `repro.lock` pins:

```
cp <target> /tmp/leg.bak && sha256sum <target>          # record first
# apply the replacement below (python3 str.replace, exactly one occurrence;
# ⏎ in a cell stands for a newline, and a cell's leading spaces are
# indentation the replacement includes)
nim c --out:/tmp/leg-bin <test source> && /tmp/leg-bin    # must FAIL (or not compile)
cp /tmp/leg.bak <target> && sha256sum <target>          # must match the first hash
```

Restoration is by file copy against a hash recorded first, never by
re-editing. The pass ran the binaries in the order below (CONTRACT first in
the second pass) and stopped at the first that went red, so the *killed by*
column names the first binary to fail, not every one that would.

| short name | test source |
|---|---|
| `SMOKE` | `libs/ct_test_interface/tests/t_smoke_ct_test_interface.nim` |
| `NEUTRAL` | `tests/unit/t_test_execution_extension_is_framework_neutral.nim` |
| `LADDERS` | `tests/unit/t_extension_ladders_compose_the_sql_tables.nim` |
| `CONTRACT` | `libs/ct_test_interface/tests/t_ct_test_interface_contract.nim` (added by this pass) |

Targets, relative to `libs/ct_test_interface/src/`: `E` = `ct_test_interface/test_execution_extension.nim`, `C` = `ct_test_interface/codetracer_test_extension.nim`, `R` = `ct_test_interface/test_run_context_extension.nim`, `T01`–`T04` = `ct_test_interface/types.nim`, `T05` = `ct_test_interface.nim`.

Measured on **2026-12-10**: the first pass at `2075be954` (the `agents`
tip the work started from), the second at `422c9e93b` (this branch with
both test commits). Every leg restored to its recorded hash.

## Summary

| pass | tree | mutants | killed | survived | equivalent | kill rate |
|---|---|---|---|---|---|---|
| before | `2075be954` | 57 | 39 | 18 | 0 | 68.4% |
| after | `422c9e93b` | 57 | 57 | 0 | 0 | 100.0% |

No mutant was judged equivalent: each changes a value a runner, an adapter or
the store reads. No survivor revealed a defect in the module.

## Legs

| id | replace | with | before | after |
|---|---|---|---|---|
| E01 | `TestExecutionExtensionId* = "test_execution"` | `TestExecutionExtensionId* = "test_executions"` | LADDERS red: `each ladder composes the table the SQL ladder created` | CONTRACT red: `the generic test layer is reprobuild.test-execution.v1` |
| E02 | `TestExecutionExtensionOwner* = "reprobuild"` | `TestExecutionExtensionOwner* = "nim_unittest"` | **survived** | CONTRACT red: `the generic test layer is reprobuild.test-execution.v1` |
| E03 | `TestExecutionSchemaVersion* = 1'i64` | `TestExecutionSchemaVersion* = 2'i64` | NEUTRAL red | CONTRACT red: `the generic test layer is reprobuild.test-execution.v1` |
| E04 | `"pass", "fail", "skip", "xfail", "xpass", "leak", "timeout"]` | `"pass", "fail", "skip", "xfail", "xpass", "timeout"]` | NEUTRAL red: `the status vocabulary is the specification's seven and no more` | NEUTRAL red: `the status vocabulary is the specification's seven and no more` |
| E05 | `"pass", "fail", "skip", "xfail", "xpass", "leak", "timeout"]` | `"pass", "fail", "skip", "xfail", "xpassed", "leak", "timeout"]` | LADDERS red: `each ladder composes the table the SQL ladder created` | LADDERS red: `each ladder composes the table the SQL ladder created` |
| E06 | `"pass", "fail", "skip", "xfail", "xpass", "leak", "timeout"]` | `"fail", "pass", "skip", "xfail", "xpass", "leak", "timeout"]` | LADDERS red: `each ladder composes the table the SQL ladder created` | LADDERS red: `each ladder composes the table the SQL ladder created` |
| E07 | `  for status in TestExecutionStatuses:⏎    result.add` | `  for status in TestExecutionStatuses[0 .. ^2]:⏎    result.add` | NEUTRAL red: `the status vocabulary is the specification's seven and no more` | NEUTRAL red: `the status vocabulary is the specification's seven and no more` |
| E08 | `    result.add(ladderText(status))` | `    discard status` | NEUTRAL red: `the status vocabulary is the specification's seven and no more` | NEUTRAL red: `the status vocabulary is the specification's seven and no more` |
| E09 | `.withAllowed(⏎      statusAllowedValues())` | *(deleted)* | NEUTRAL red: `the status vocabulary is the specification's seven and no more` | NEUTRAL red: `the status vocabulary is the specification's seven and no more` |
| E10 | `ladderColumn("test_id", lctText, required = true)` | `ladderColumn("test_id", lctText)` | NEUTRAL red: `recording a test outcome requires no CodeTracer column` | CONTRACT red: `the exported required list is the set the store enforces` |
| E11 | `ladderColumn("status", lctText, required = true)` | `ladderColumn("status", lctText)` | NEUTRAL red: `recording a test outcome requires no CodeTracer column` | CONTRACT red: `the exported required list is the set the store enforces` |
| E12 | `ladderColumn("attempt", lctInteger, required = true)` | `ladderColumn("attempt", lctInteger)` | NEUTRAL red: `recording a test outcome requires no CodeTracer column` | CONTRACT red: `the exported required list is the set the store enforces` |
| E13 | `ladderColumn("suite", lctText),` | `ladderColumn("suite", lctText, required = true),` | NEUTRAL red: `recording a test outcome requires no CodeTracer column` | CONTRACT red: `the exported required list is the set the store enforces` |
| E14 | `ladderColumn("duration_ms", lctInteger),` | `ladderColumn("duration_ms", lctReal),` | LADDERS red: `each ladder composes the table the SQL ladder created` | LADDERS red: `each ladder composes the table the SQL ladder created` |
| E15 | `ladderColumn("retry_of", lctText),` | `ladderColumn("retry_of", lctInteger),` | LADDERS red: `each ladder composes the table the SQL ladder created` | LADDERS red: `each ladder composes the table the SQL ladder created` |
| E16 | `    ladderColumn("stdout_len", lctInteger),⏎` | *(deleted)* | NEUTRAL red: `the DDL declares every column the row builder sends` | NEUTRAL red: `the DDL declares every column the row builder sends` |
| E17 | `ladderColumn("stderr_len", lctInteger)])]]` | `ladderColumn("stderr_len", lctInteger, required = true)])]]` | NEUTRAL red: `recording a test outcome requires no CodeTracer column` | CONTRACT red: `the exported required list is the set the store enforces` |
| E18 | `"error_message", "skip_reason", "stdout_len", "stderr_len"]` | `"error_message", "skip_reason", "stderr_len", "stdout_len"]` | NEUTRAL red: `the generic layer carries exactly the specified columns` | NEUTRAL red: `the generic layer carries exactly the specified columns` |
| E19 | `"error_message", "skip_reason", "stdout_len", "stderr_len"]` | `"error_message", "skip_reason", "stdout_len"]` | NEUTRAL red: `the generic layer carries exactly the specified columns` | NEUTRAL red: `the generic layer carries exactly the specified columns` |
| E20 | `@["test_id", "status", "attempt"]` | `@["test_id", "status"]` | **survived** | CONTRACT red: `recording an outcome takes exactly test_id, status and attempt` |
| E21 | `@["test_id", "status", "attempt"]` | `@["test_id", "status", "attempt", "suite"]` | NEUTRAL red: `recording a test outcome requires no CodeTracer column` | CONTRACT red: `recording an outcome takes exactly test_id, status and attempt` |
| E22 | `@["test_id", "status", "attempt"]` | `@["test_id", "status", "attempt", "attempt"]` | **survived** | CONTRACT red: `recording an outcome takes exactly test_id, status and attempt` |
| E23 | `".test-execution.v"` | `".test_execution.v"` | **survived** | CONTRACT red: `the generic test layer is reprobuild.test-execution.v1` |
| E24 | `TestExecutionExtensionOwner & ".test-execution.v" & $TestExecutionSchemaVersion` | `"x.test-execution.v" & $TestExecutionSchemaVersion` | **survived** | CONTRACT red: `the generic test layer is reprobuild.test-execution.v1` |
| E25 | `".test-execution.v" & $TestExecutionSchemaVersion` | `".test-execution.v" & $(TestExecutionSchemaVersion + 1)` | **survived** | CONTRACT red: `the generic test layer is reprobuild.test-execution.v1` |
| E26 | `import runquota_ladder⏎export runquota_ladder` | `import runquota_ladder` | **survived** | CONTRACT compile error |
| E27 | `    ladderColumn("skip_reason", lctText),⏎    ladderColumn("stdout_len", lctInteger),` | `    ladderColumn("stdout_len", lctInteger),⏎    ladderColumn("skip_reason", lctText),` | LADDERS red: `each ladder declares exactly the columns its row writer sends` | LADDERS red: `each ladder declares exactly the columns its row writer sends` |
| C01 | `CodetracerTestExtensionId* = "codetracer_test"` | `CodetracerTestExtensionId* = "codetracer_tests"` | LADDERS red: `each ladder composes the table the SQL ladder created` | CONTRACT red: `the CodeTracer layer is codetracer.test.v1` |
| C02 | `CodetracerTestExtensionOwner* = "codetracer"` | `CodetracerTestExtensionOwner* = "codetracer_labs"` | **survived** | CONTRACT red: `the CodeTracer layer is codetracer.test.v1` |
| C03 | `CodetracerTestSchemaVersion* = 1'i64` | `CodetracerTestSchemaVersion* = 2'i64` | NEUTRAL red | CONTRACT red: `the CodeTracer layer is codetracer.test.v1` |
| C04 | `".test.v"` | `".tests.v"` | **survived** | CONTRACT red: `the CodeTracer layer is codetracer.test.v1` |
| C05 | `".test.v" & $CodetracerTestSchemaVersion` | `".test.v" & $(CodetracerTestSchemaVersion + 1)` | **survived** | CONTRACT red: `the CodeTracer layer is codetracer.test.v1` |
| C06 | `ladderColumn("recording_path", lctText),` | `ladderColumn("recording_path", lctText, required = true),` | NEUTRAL red: `recording a test outcome requires no CodeTracer column` | CONTRACT red: `no CodeTracer or run-context column is required` |
| C07 | `ladderColumn("replay_ok", lctInteger),` | `ladderColumn("replay_ok", lctText),` | LADDERS red: `each ladder composes the table the SQL ladder created` | LADDERS red: `each ladder composes the table the SQL ladder created` |
| C08 | `    ladderColumn("body_hash", lctText),⏎` | *(deleted)* | NEUTRAL red: `the DDL declares every column the row builder sends` | NEUTRAL red: `the DDL declares every column the row builder sends` |
| C09 | `ladderColumn("harness_error", lctText)])]]` | `ladderColumn("harness_error", lctText, required = true)])]]` | NEUTRAL red: `recording a test outcome requires no CodeTracer column` | CONTRACT red: `no CodeTracer or run-context column is required` |
| C10 | `"checkpoint_count", "status_disagreement", "harness_error"]` | `"checkpoint_count", "status_disagreement"]` | NEUTRAL red: `the DDL declares every column the row builder sends` | NEUTRAL red: `the DDL declares every column the row builder sends` |
| C11 | `@["recording_path", "trace_id",` | `@["trace_id", "recording_path",` | LADDERS red: `each ladder declares exactly the columns its row writer sends` | LADDERS red: `each ladder declares exactly the columns its row writer sends` |
| C12 | `import runquota_ladder⏎export runquota_ladder` | `import runquota_ladder` | **survived** | CONTRACT compile error |
| C13 | `  @[@[createTable([⏎    ladderColumn("recording_path"` | `  @[@[createTable([⏎    ladderColumn("checkpoint_count", lctInteger),⏎    ladderColumn("recording_path"` | NEUTRAL red: `both tables have the shape RunQuota's own gate requires` | NEUTRAL red: `both tables have the shape RunQuota's own gate requires` |
| C14 | `"run_name", "body_hash",⏎    "checkpoint_count"` | `"run_name", "body_hash",⏎    "checkpoint_count", "attempt"` | NEUTRAL red: `the two layers share no column` | NEUTRAL red: `the two layers share no column` |
| R01 | `TestRunContextExtensionId* = "test_run_context"` | `TestRunContextExtensionId* = "test_run_ctx"` | LADDERS red: `each ladder composes the table the SQL ladder created` | CONTRACT red: `the run-context layer is reprobuild.test-run-context.v1` |
| R02 | `TestRunContextExtensionOwner* = "reprobuild"` | `TestRunContextExtensionOwner* = "codetracer"` | **survived** | CONTRACT red: `the run-context layer is reprobuild.test-run-context.v1` |
| R03 | `TestRunContextSchemaVersion* = 1'i64` | `TestRunContextSchemaVersion* = 2'i64` | LADDERS red: `each ladder keeps every rule RunQuota checks before composing` | CONTRACT red: `the run-context layer is reprobuild.test-run-context.v1` |
| R04 | `".test-run-context.v"` | `".test_run_context.v"` | **survived** | CONTRACT red: `the run-context layer is reprobuild.test-run-context.v1` |
| R05 | `$TestRunContextSchemaVersion⏎` | `$(TestRunContextSchemaVersion + 1)⏎` | **survived** | CONTRACT red: `the run-context layer is reprobuild.test-run-context.v1` |
| R06 | `ladderColumn("git_commit", lctText),` | `ladderColumn("git_commit", lctText, required = true),` | LADDERS red: `each ladder composes the table the SQL ladder created` | CONTRACT red: `no CodeTracer or run-context column is required` |
| R07 | `ladderColumn("git_branch", lctText)])]]` | `ladderColumn("git_branch", lctInteger)])]]` | LADDERS red: `each ladder composes the table the SQL ladder created` | LADDERS red: `each ladder composes the table the SQL ladder created` |
| R08 | `  @["git_commit", "git_branch"]` | `  @["git_branch", "git_commit"]` | LADDERS red: `each ladder declares exactly the columns its row writer sends` | CONTRACT red: `each module's row columns are the columns its ladder declares` |
| R09 | `  @["git_commit", "git_branch"]` | `  @["git_commit"]` | LADDERS red: `each ladder declares exactly the columns its row writer sends` | CONTRACT red: `each module's row columns are the columns its ladder declares` |
| R10 | `import runquota_ladder⏎export runquota_ladder` | `import runquota_ladder` | **survived** | CONTRACT compile error |
| R11 | `  TestRunContextExtensionOwner & ".test-run-context.v" &` | `  ".test-run-context.v" &` | **survived** | CONTRACT red: `the run-context layer is reprobuild.test-run-context.v1` |
| T01 | `TestBinary* = object of RootObj` | `TestBinary* = object` | **survived** | CONTRACT compile error |
| T02 | `TestId* = string` | `TestId* = distinct string` | SMOKE compile error | CONTRACT compile error |
| T03 | `  TestResultsHandle* = object⏎` | `  TestResultsHandle* = ref object⏎` | **survived** | CONTRACT red |
| T04 | ``   TestCatalogHandle* = object⏎    ## Typed output of a `list` `` | ``   TestCatalogHandle* = object of TestBinary⏎    ## Typed output of a `list` `` | SMOKE compile error | CONTRACT compile error |
| T05 | `export types` | *(deleted)* | SMOKE compile error | CONTRACT compile error |

## The survivors of the first pass, and the case that now kills each

* **Registry owner** — E02, C02, R02. The owner is one of the three registry columns every runner declares identically; NEUTRAL only checked that the generic owner differs from CodeTracer's and does not contain `codetracer`, and nothing checked the run-context owner at all. Killed by `the generic test layer is reprobuild.test-execution.v1`, `the CodeTracer layer is codetracer.test.v1`, `the run-context layer is reprobuild.test-run-context.v1`, `the revision is owned with the generic layer, not by a framework`.
* **Dotted registered name** — E23, E24, E25, C04, C05, R04, R05, R11. NEUTRAL only asserted that the dotted name is NOT a storable identifier, which any string with a dot satisfies; the run-context name was never read. Killed by the three `… is <owner>.<name>.v1` cases.
* **Required-column list** — E20, E22. NEUTRAL checked each listed name is in the not-null set, not that the list IS that set, so a list that lost or repeated a name passed. Killed by `recording an outcome takes exactly test_id, status and attempt`, `the exported required list is the set the store enforces`.
* **`runquota_ladder` re-export** — E26, C12, R10. Every test imports two or more extension modules, so one module that stopped re-exporting was masked by its neighbours. Killed by the per-module `from … import LadderStep, …` lines at the top of CONTRACT (the leg fails to compile).
* **Handle shapes** — T01, T03. SMOKE builds each handle but never inherits `TestBinary` and never reads an unbound or copied handle. Killed by `an adapter handle inherits TestBinary and is built from its path` (T01, compile error); `every handle is a value: an unset handle has an empty path` (T03: a nil `ref` dereference aborts the binary).

## Stated limitations

* The pass is hand-rolled (the repository has no Nim mutation tool): one
  exact string replacement per leg, chosen by reading the module, not
  generated exhaustively.
* Mutants were run against the module's own tests and the two repository-level
  schema tests that import it. Consumers in other libraries (`ct_test_history`,
  `repro_generic_test_recorder`, `repro_test_stats`) were not part of the
  measurement, so a leg marked survived in the first pass may have been caught
  by a wider suite.
