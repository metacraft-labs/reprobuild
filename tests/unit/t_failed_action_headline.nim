## The console headline of a failed action names an exit code only for an
## action whose process ran.
##
## An inline-RunQuota action that RunQuota failed before it started used to
## read "repro build: action failed: ct-test (exit code 1)", and the reader
## looked for a compile error in a command that never ran.
## `failedActionHeadline` is what
## `repro build` prints (`emitFailedActionSummaries`); the end-to-end case,
## with a real daemon failing a real queued action, is in
## tests/integration/t_inline_grant_wait_survives_a_stalled_daemon.nim.

import std/[strutils, unittest]

import repro_build_engine

suite "failed action headline":
  test "a command that ran and failed names its exit code":
    check failedActionHeadline(ActionResult(id: "ct-test", status: asFailed,
      exitCode: 2, launched: true)) ==
      "repro build: action failed: ct-test (exit code 2)"

  test "an action RunQuota stopped before it started names the reason, not an exit code":
    let headline = failedActionHeadline(ActionResult(id: "ct-test",
      status: asFailed, exitCode: 0, launched: false,
      reason: RunQuotaNotStartedReason))
    check headline ==
      "repro build: action not started: ct-test (runquota: not started)"
    check "exit code" notin headline

  test "an action that failed before a launch without a reason still names no exit code":
    check failedActionHeadline(ActionResult(id: "gen", status: asFailed,
      exitCode: 0, launched: false)) == "repro build: action not started: gen"
