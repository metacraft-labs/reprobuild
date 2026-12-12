## Fixture test binary for the shim's classic listing and selection, its
## refusal of a command line addressed to an entry selector
## (``--entrypoint=tests``) or a protocol, and the
## result-file details the three-tests fixture does not reach, driven by
## ``t_tests_entry_lists_and_selects_exactly`` and
## ``t_test_binary_run_one_writes_result_file``.
##
## * ``outside_any_suite`` — passes; a test outside every suite, which
##   ``--list`` names ``::outside_any_suite``
## * ``entry::passes`` — passes, printing ``body-ran: entry::passes``
## * ``entry::skips_with_reason`` — skips, giving a reason
## * ``entry::bare_skip`` — skips with no reason
## * ``failures::fails_a_check`` — fails a ``check``
## * ``failures::raises`` — raises an exception out of its body
## * ``outer::inner::deep`` — passes, printing ``body-ran:
##   outer::inner::deep``; a test in a suite inside another, named after
##   both
##
## The ``entry`` suite body also writes a line to standard output before its
## tests; a listing must not carry it. Every name and outcome is fixed: the
## tests assert them exactly.

import ct_test_unittest_parallel

test "outside_any_suite":
  check 3 * 3 == 9

suite "entry":
  echo "entry-suite-body-output"

  test "passes":
    # Printed by the body itself, so a run is seen even where no console
    # report is (the protocol-carrying std/unittest prints none for its
    # own ``--run``).
    echo "body-ran: entry::passes"
    check 1 + 1 == 2

  test "skips_with_reason":
    skip("fixture reason: not on this platform")

  test "bare_skip":
    skip()

suite "failures":
  test "fails_a_check":
    check 2 + 2 == 5

  test "raises":
    raise newException(ValueError, "fixture-raised-value-error")

suite "outer":
  suite "inner":
    test "deep":
      echo "body-ran: outer::inner::deep"
      check 2 * 2 == 4
