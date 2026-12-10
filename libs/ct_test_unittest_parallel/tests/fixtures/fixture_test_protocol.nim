## Fixture for ``t_shim_answers_test_protocol``: the tests of the codetracer
## Nim fork's ``tests/stdlib/munittest_exec_protocol_fixture.nim``
## (https://github.com/metacraft-labs/nim, branch ``codetracer``), written
## with ``ct_test_unittest_parallel``'s ``suite`` / ``test`` instead of
## ``std/unittest``'s, so that a test-only build of it (``-d:entrypoint=tests``)
## answers the ``test/1`` protocol through the shim exactly as that fixture
## answers it without the shim. That test compiles and runs it, in a scratch
## Nimble package, rather than the build graph, because it carries a failing
## test on purpose and is compiled in several variants (see the test).
##
## Every test body prints a marker on standard output, so a run shows which
## bodies ran and in what order. The suite body writes to standard output on
## its own account, which under ``test/1`` must stay there (nothing is
## redirected). Two tests share the short name ``add``, and two share a whole
## qualified name (``twin``): both compile, and are listed with their own ids.

import std/os
import ct_test_unittest_parallel

when defined(fixtureAbort):
  # A failing test ends the process from inside its body.
  abortOnError = true

test "outside":
  echo "marker: outside"
  check true

suite "math":
  echo "suite body noise"

  test "add":
    echo "marker: math::add"
    check 1 + 1 == 2

  test "mul":
    echo "marker: math::mul"
    check 2 * 3 == 7

  test "skipped":
    echo "marker: math::skipped"
    skip("not here")

  test "star*":
    echo "marker: math::star*"
    check true

suite "other":
  test "add":
    echo "marker: other::add"
    check true

  test "twin":
    echo "marker: other::twin 1"
    check true

  test "twin":
    echo "marker: other::twin 2"
    check true

  test "run values":
    # What a test sees of the run id and the slot (re-exported by the shim
    # from std/unittest), and that the environment variables are no longer
    # there for a program it would start.
    echo "marker: other::run values id=", unittestRunId(), " slot=",
      unittestSlot(), " env=", getEnv("EXEC_PROTOCOL_RUN_ID"), "/",
      getEnv("EXEC_PROTOCOL_SLOT")
    check true

  test "outer":
    echo "marker: other::outer"
    test "inner":
      echo "marker: other::inner"
      check defined(fixtureInnerPasses)

when defined(fixtureQuit):
  suite "ends":
    test "quits":
      echo "marker: ends::quits"
      quit(0)

when defined(fixtureHardExit):
  when defined(windows):
    proc hardExit(code: cint) {.importc: "_exit", header: "<stdlib.h>",
      noreturn.}
  else:
    proc hardExit(code: cint) {.importc: "_exit", header: "<unistd.h>",
      noreturn.}
  suite "ends":
    test "exits":
      echo "marker: ends::exits"
      flushFile(stdout)
      hardExit(0)

when defined(fixtureLineBreak):
  suite "names":
    test "line\nbreak":
      echo "marker: names::line break"
