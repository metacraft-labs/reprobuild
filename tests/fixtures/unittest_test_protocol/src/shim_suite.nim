## Tests of `ct_test_unittest_parallel`, nothing else. Built test-only, the
## program answers the earlier `test/1` through the pinned fork's
## `std/unittest`; built without the define, it keeps the shim's classic
## flags. Each
## test prints a marker no other test prints, so a run's output says which
## tests it ran. The suite body prints a line of its own.

import ct_test_unittest_parallel

suite "math":
  echo "PROTOSUITE math"

  test "add":
    echo "PROTOMARK math::add"

  test "mul":
    echo "PROTOMARK math::mul" # mul's body

test "loose":
  echo "PROTOMARK loose"
