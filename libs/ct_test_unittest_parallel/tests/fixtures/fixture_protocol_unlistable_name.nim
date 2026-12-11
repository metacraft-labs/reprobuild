## Fixture test binary whose second test has a line break in its name, driven
## by ``t_tests_entry_lists_and_selects_exactly``: ``--entrypoint=tests
## --list`` prints one name per line, so it must refuse this binary as a whole
## rather than print a list a tool would read wrongly.

import ct_test_unittest_parallel

suite "names":
  test "ordinary":
    check true

  test "line\nbreak":
    check true
