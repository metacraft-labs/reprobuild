## The shim's tests in a `tests:` block of a classic program built with
## nim-entrypoints, beside a `testCase` and a `main:`. nim-entrypoints owns
## the arguments: it answers its run-time `tests` entry and lists the
## block's tests, and the shim reads none of its own flags after the
## selector, so `runPerTest` runs each test on its own.

import ct_test_unittest_parallel
import entrypoints
import entrypoints/tests

testCase "alpha":
  echo "PROTOMARK alpha"

tests:
  suite "math":
    echo "PROTOSUITE math"

    test "add":
      echo "PROTOMARK math::add"

    test "mul":
      echo "PROTOMARK math::mul" # mul's body

  test "loose":
    echo "PROTOMARK loose"

main:
  echo "PROTOMARK main"
