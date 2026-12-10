## The fixture package of `test_unittest_binaries_answer_test_protocol`.
##
## Four test binaries of the same tests (`math::add`, `math::mul`, `loose`),
## each collected through `runPerTest`:
##
## * `shim_suite`: `suite` / `test` of `ct_test_unittest_parallel`, nothing
##   else, built test-only (`-d:entrypoint=tests`). The shim's `suite` and
##   `test` are then the `std/unittest`'s of the codetracer Nim fork
##   reprobuild pins, which answers the `test/1` protocol for them, and the
##   program carries the Executable Protocol Note that says so.
## * `plain_suite`: the same tests over `std/unittest` alone, built
##   test-only: the same protocol, without the shim.
## * `plain_classic`: `plain_suite`'s source built without the define: no
##   note, no protocol.
## * `shim_entry_suite`: the shim's tests in a `tests:` block of a classic
##   program built with nim-entrypoints and both of its entries, which
##   answers its run-time `tests` entry. `entryDefinesPlaceholder` holds its
##   defines: `-d:entrypoint=main,tests` with a nim-entrypoints that builds
##   `main` alone by default, none with an older one, whose default is every
##   entry and which takes one name in `-d:entrypoint=`. The test sets it to
##   `-d:entrypoint=tests` for its refused-compile control, a test-only
##   build in which the tests entry of `std/unittest` meets
##   nim-entrypoints' and the compile stops.
##
## `runPerTest` does not read the note yet, so it runs each of the first
## three as one whole-binary run, and the fourth per test through the entry.
##
## The test copies this package to a scratch directory and fills in the
## placeholders before building it:
##
## * `__SHIM_SRC__`: `ct_test_unittest_parallel`'s `src/` in this checkout;
## * `__ENTRYPOINTS_SRC__` and `__EXEC_PROTOCOLS_SRC__`: nim-entrypoints'
##   and nim-exec-protocols' `src/` directories, as this repository's
##   `config.nims` finds them (nim-entrypoints imports nim-exec-protocols);
## * `__NATIVE_BACKEND__`: the C compiler Nim calls (`gcc`, or `clang` on
##   macOS), which the compile edges name as a tool they use.
## * `entryDefinesPlaceholder`: the entry binary's defines, a `seq[string]`
##   literal (spelt as an identifier, like the per-entry fixture's
##   `perTestBinariesPlaceholder`, because it stands where an expression
##   goes and this file is in `just format`'s file set).

import repro_project_dsl
import ct_test_nim_unittest

const
  ShimSrc = "__SHIM_SRC__"
  EntrypointsSrc = "__ENTRYPOINTS_SRC__"
  ExecProtocolsSrc = "__EXEC_PROTOCOLS_SRC__"

package unittest_test_protocol:
  defaultToolProvisioning "path"

  uses:
    "nim"
    "__NATIVE_BACKEND__"

  build:
    let shim = buildNimUnittest.build(
      source = "src/shim_suite.nim",
      binary = "build/test-bin/shim_suite",
      defines = @["entrypoint=tests"],
      paths = @[ShimSrc],
      actionId = "unittest_protocol.compile.shim")
    let plain = buildNimUnittest.build(
      source = "src/plain_suite.nim",
      binary = "build/test-bin/plain_suite",
      defines = @["entrypoint=tests"],
      actionId = "unittest_protocol.compile.plain")
    let classic = buildNimUnittest.build(
      source = "src/plain_suite.nim",
      binary = "build/test-bin/plain_classic",
      actionId = "unittest_protocol.compile.classic")
    let entry = buildNimUnittest.build(
      source = "src/shim_entry_suite.nim",
      binary = "build/test-bin/shim_entry_suite",
      defines = entryDefinesPlaceholder,
      paths = @[ShimSrc, EntrypointsSrc, ExecProtocolsSrc],
      actionId = "unittest_protocol.compile.entry")
    discard collect("test", [
      shim.testBinary.runPerTest(actionId = "unittest_protocol.tests.shim"),
      plain.testBinary.runPerTest(actionId = "unittest_protocol.tests.plain"),
      classic.testBinary.runPerTest(actionId = "unittest_protocol.tests.classic"),
      entry.testBinary.runPerTest(actionId = "unittest_protocol.tests.entry")])
