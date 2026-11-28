## The closing count of a ``repro test`` run: how many of the test commands
## the selection names ran in this invocation, how many of those passed and
## failed, how many were answered without running, and how many did not run
## at all.
##
## A green run that executed nothing must not look like a tested one, so a
## result the run reused (an action-cache hit, an up-to-date action, a
## certificate the local store already holds for this content) is counted as
## ``cached``, never as ``executed``. Every test command lands in exactly one
## of ``executed``, ``cached`` and ``skipped``; ``executed`` is ``passed`` plus
## ``failed``.
##
## The unit is the TEST COMMAND (one action of the build graph, typically one
## test binary), not the test case inside it: the engine knows exactly how
## each action settled, while a per-case count needs one output parser per
## test framework. The line says so (``unit=test-commands``).
##
## The total line's prefix and its first four fields are the form the
## CI-test-coverage campaign proposed for every test runner
## (``TEST-COUNTS: executed=N passed=N failed=N skipped=N``), which its
## auditor parses and sums; extra fields follow those four. A run therefore
## prints the ``TEST-COUNTS:`` prefix exactly once, and per-node breakdowns
## use a different prefix (``perNodeCountsLine``) so they are not summed
## twice.

import std/json

type
  TestCommandSettlement* = enum
    ## How one test command of the selection settled in this run.
    tcsNotRun
      ## Not run: the build stopped before it, a dependency failed, or the
      ## graph never scheduled it.
    tcsPassed
      ## This run launched it and it succeeded.
    tcsFailed
      ## It failed in this run, whether its process exited non-zero or it
      ## could not be launched. A failure is never hidden in ``skipped``.
    tcsReused
      ## Answered without running: an action-cache hit, an up-to-date
      ## action, or a certificate the local store already holds.

  TestCommandCounts* = object
    executed*, passed*, failed*, skipped*, cached*: int

const TestCountsUnit* = "test-commands"
  ## What the counts count (see the module comment).

proc add*(counts: var TestCommandCounts; settlement: TestCommandSettlement) =
  ## Count one test command.
  case settlement
  of tcsNotRun:
    inc counts.skipped
  of tcsPassed:
    inc counts.executed
    inc counts.passed
  of tcsFailed:
    inc counts.executed
    inc counts.failed
  of tcsReused:
    inc counts.cached

proc total*(counts: TestCommandCounts): int =
  ## Every test command counted.
  counts.executed + counts.cached + counts.skipped

proc countFields(counts: TestCommandCounts): string =
  "executed=" & $counts.executed & " passed=" & $counts.passed &
    " failed=" & $counts.failed & " skipped=" & $counts.skipped &
    " cached=" & $counts.cached & " total=" & $counts.total &
    " unit=" & TestCountsUnit

proc testCountsLine*(counts: TestCommandCounts): string =
  ## The run's one total line.
  "TEST-COUNTS: " & countFields(counts)

proc perNodeCountsLine*(scope: string; counts: TestCommandCounts): string =
  ## A breakdown for one certificate-producing node or shard, in a form that
  ## does not repeat the ``TEST-COUNTS:`` prefix.
  "repro test: counts for " & scope & ": " & countFields(counts)

proc `%`*(counts: TestCommandCounts): JsonNode =
  ## The same numbers for a JSON report.
  %*{"executed": counts.executed, "passed": counts.passed,
    "failed": counts.failed, "skipped": counts.skipped,
    "cached": counts.cached, "total": counts.total, "unit": TestCountsUnit}
