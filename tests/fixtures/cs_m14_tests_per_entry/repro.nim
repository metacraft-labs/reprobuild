## The fixture package of `test_cs_m14_repro_collects_tests_per_entry`.
##
## One test binary, built with nim-entrypoints from
## `src/per_entry_suite.nim` (the `testCase`s `alpha`, `beta` and `gamma`,
## and a `main:`), whose tests reach the `test` collection through
## `runPerTest`: `repro test` reads the binary's Executable Protocol Note,
## lists the tests through the `test/2` protocol it names, and runs each as
## an action of its own.
##
## The test copies this package to a scratch directory and fills in the
## three placeholders before building it:
##
## * `__ENTRYPOINTS_SRC__` and `__EXEC_PROTOCOLS_SRC__`: nim-entrypoints'
##   and nim-exec-protocols' `src/` directories, as this repository's
##   `config.nims` finds them (nim-entrypoints imports nim-exec-protocols);
## * `__NATIVE_BACKEND__`: the C compiler Nim calls (`gcc`, or `clang` on
##   macOS), which the compile edge names as a tool it uses;
## * `__TESTS_FRAGMENT_PRODUCER__`: empty, so the listing edge runs the
##   `repro-tests-fragment` beside the engine, or another producer.
## * `perTestBinariesPlaceholder`: `false` for one binary for every test
##   (the default), `true` for one binary per test.
##
## That placeholder stands where an expression goes, so it is spelt as an
## identifier rather than `__LIKE_THE_OTHERS__`: a leading `_` is no valid
## Nim token, and this file is in `just format`'s file set, which refuses a
## source the compiler's parser rejects.

import repro_project_dsl
import ct_test_nim_unittest

const
  EntrypointsSrc = "__ENTRYPOINTS_SRC__"
  ExecProtocolsSrc = "__EXEC_PROTOCOLS_SRC__"
  TestsFragmentProducer = "__TESTS_FRAGMENT_PRODUCER__"

package cs_m14_tests_per_entry:
  defaultToolProvisioning "path"

  uses:
    "nim"
    "__NATIVE_BACKEND__"

  build:
    let suite = buildNimUnittest.build(
      source = "src/per_entry_suite.nim",
      binary = "build/test-bin/per_entry_suite",
      # Both entries: nim-entrypoints compiles `tests` in only when the
      # build names it.
      defines = @["entrypoint=main,tests"],
      paths = @[EntrypointsSrc, ExecProtocolsSrc],
      actionId = "cs_m14.compile")
    let perTest = suite.testBinary.runPerTest(
      actionId = "cs_m14.tests",
      producer = TestsFragmentProducer,
      perTestBinaries = perTestBinariesPlaceholder)
    discard collect("test", [perTest])
