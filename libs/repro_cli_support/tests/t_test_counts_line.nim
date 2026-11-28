## The closing count line of ``repro test`` (``repro_cli_support/test_counts``):
## how settlements are
## counted and how the line is spelled. Pure functions, so no project, no
## engine and no mock; ``tests/integration/t_repro_test_ends_with_test_counts``
## drives the same line through a real ``repro test``.

import std/[json, strutils, unittest]

import repro_cli_support/test_counts

suite "repro test closing count":
  test "each settlement lands in exactly one of executed, cached, skipped":
    var c: TestCommandCounts
    for s in [tcsPassed, tcsPassed, tcsFailed, tcsReused, tcsNotRun,
        tcsNotRun]:
      c.add(s)
    check c.executed == 3
    check c.passed == 2
    check c.failed == 1
    check c.cached == 1
    check c.skipped == 2
    check c.total == 6
    check c.executed == c.passed + c.failed

  test "a run that reused every result executed nothing":
    var c: TestCommandCounts
    c.add(tcsReused)
    c.add(tcsReused)
    check testCountsLine(c) == "TEST-COUNTS: executed=0 passed=0 failed=0 " &
      "skipped=0 cached=2 total=2 unit=test-commands"

  test "the total line opens with the four fields the auditor parses":
    var c: TestCommandCounts
    c.add(tcsPassed)
    let words = testCountsLine(c).splitWhitespace
    check words[0] == "TEST-COUNTS:"
    check words[1 .. 4] == @["executed=1", "passed=1", "failed=0",
      "skipped=0"]

  test "a breakdown does not repeat the total's prefix":
    var c: TestCommandCounts
    c.add(tcsFailed)
    let line = perNodeCountsLine("'fast'", c)
    check "TEST-COUNTS" notin line
    check line == "repro test: counts for 'fast': executed=1 passed=0 " &
      "failed=1 skipped=0 cached=0 total=1 unit=test-commands"

  test "the JSON form carries the same numbers":
    var c: TestCommandCounts
    c.add(tcsPassed)
    c.add(tcsNotRun)
    let j = %c
    check j["executed"].getInt == 1
    check j["passed"].getInt == 1
    check j["failed"].getInt == 0
    check j["skipped"].getInt == 1
    check j["cached"].getInt == 0
    check j["total"].getInt == 2
    check j["unit"].getStr == "test-commands"
