## Fixture test binary whose second test has a line break in its name, driven
## by ``t_tests_entry_lists_and_selects_exactly``: ``--list-json`` carries the
## name whole, and under an entry selector (``--entrypoint=tests --list``) the
## shim neither lists nor refuses it.

import ct_test_unittest_parallel

suite "names":
  test "ordinary":
    check true

  test "line\nbreak":
    check true
