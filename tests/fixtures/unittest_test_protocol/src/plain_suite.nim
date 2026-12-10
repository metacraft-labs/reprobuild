## The same tests over `std/unittest` alone. Built test-only, the pinned
## fork's `std/unittest` answers `test/1`; built classic (`plain_classic`),
## it answers nothing. The suite body prints a line of its own.

import std/unittest

suite "math":
  echo "PROTOSUITE math"

  test "add":
    echo "PROTOMARK math::add"

  test "mul":
    echo "PROTOMARK math::mul" # mul's body

test "loose":
  echo "PROTOMARK loose"
