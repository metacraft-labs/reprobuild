## Fixture for ``t_shim_answers_test_protocol``: the shapes a test program
## takes around its tests, from the codetracer Nim fork's
## ``tests/stdlib/munittest_exec_protocol_shapes_fixture.nim``
## (https://github.com/metacraft-labs/nim, branch ``codetracer``), written
## with ``ct_test_unittest_parallel``'s ``suite`` / ``test``: nested suites,
## a loop of tests, a block around a test, a ``{.nimcall.}`` procedure in a
## suite, and module code. A test-only build (``-d:entrypoint=tests``) runs
## them where they stand, as a classic build does. Every body prints a marker
## on standard output, and so does the code between the tests, so a run shows
## what ran and how often.

import ct_test_unittest_parallel

echo "marker: module code"

suite "outer":
  echo "marker: outer code"
  suite "inner":
    test "deep":
      echo "marker: outer::inner::deep"
      check true
  test "shallow":
    echo "marker: outer::shallow"
    check true

for i in 1 .. 2:
  echo "marker: loop code ", i
  test "loop " & $i:
    echo "marker: loop ", i
    check i in [1, 2]

block:
  let local = 40
  test "in block":
    echo "marker: in block ", local + 2
    check local == 40

suite "procs":
  proc twice(x: int): int {.nimcall.} = x * 2
  test "nimcall":
    echo "marker: procs::nimcall ", twice(2)
    check twice(2) == 4
