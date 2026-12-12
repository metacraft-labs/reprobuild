# ct_test_nim_unittest

Nim `std/unittest` adapter for the codetracer test framework.

Exposes:

- `NimUnittestBinary` — the typed handle reprobuild binds to a build edge
  via `outputs testBinary is NimUnittestBinary, binary`.
- `buildNimUnittest` — a reprobuild DSL `executable` that builds a Nim
  unittest test binary from a `.nim` source file.
- UFCS dispatch procs: `run(self: NimUnittestBinary; …)`,
  `list(self: NimUnittestBinary; …)`, `runTest(self: NimUnittestBinary; …)`,
  `runPerTest(self: NimUnittestBinary; …)`.

## Running a binary's tests one by one

A test binary says which protocols it answers in its
[Executable Protocol Note](https://github.com/metacraft-labs/nim-exec-protocols),
a short list of protocol ids carried in its own file. `runPerTest` reads that
note, without running the binary, and speaks the `test/2` protocol: one
built with [nim-entrypoints](https://github.com/metacraft-labs/nim-entrypoints)
(`import entrypoints/tests` and `testCase`s, compiled with
`-d:entrypoint=main,tests` or `-d:entrypoint=tests`) lists it, and then
`<binary> --exec-protocol=test/2 --out=<file> --list` names its tests and
`<binary> --exec-protocol=test/2 --out=<file> --run-exact=<test>` runs one
of them, each writing its answer to `<file>`. A binary whose note does not
list `test/2` is run as a whole, in one action, which runs every test and
fails when one does. That includes a plain `std/unittest` binary and one that
links `ct_test_unittest_parallel`.
`runPerTest` turns that into the build graph:

```nim
let edge = buildNimUnittest.build(
  source = "tests/suite.nim",
  binary = "build/test-bin/suite",
  defines = @["entrypoint=main,tests"],
  paths = @["<nim-entrypoints>/src", "<nim-exec-protocols>/src"])
discard collect("test", [edge.testBinary.runPerTest(actionId = "suite")])
```

A listing edge (`suite.list`) runs `repro-tests-fragment`, which lists the
binary's tests and writes a dynamic graph fragment with one action per test
(`suite.test.<name>`, after the test's short name). Each action runs
`repro-tests-fragment` again, in its run mode: it runs the one test and
judges it by the answer file the binary wrote, not by its exit code alone,
so a run that exits 0 without an answer fails. The answer file lives in the
action's scratch directory (`<fragment stem>.runs/<key>`), which the engine
empties before each run and never counts as evidence. The returned collector (`suite`) creates those actions
when it is about to run and waits for every one. Each test is monitored,
cached and reported on its own, keyed on the binary and what it read, and a
failing test fails only its own action. A binary that lists no tests, or a
name twice, fails the listing edge. `libs/ct_test_nim_unittest/src/
ct_test_nim_unittest/tests_fragment.nim` describes the records.

All tests of one binary share its bytes, so an edit of any of them reruns
every one. `runPerTest(..., perTestBinaries = true)` opts into one binary per
test instead: the listing still comes from this binary, and the fragment also
creates a compile per test (`suite.compile.<name>`), the binary's own compile
with nim-entrypoints' `-d:entrypointsTest=<qualified name>` and its own output
(`build/test-bin/suite.per-test/<name>/suite`) and nimcache. That define
compiles the one `testCase` and expands the others to nothing, so the binary
of a test whose code did not change comes out byte-identical, and its run,
which re-hashes an input whose metadata moved (the `hybrid` input-check
policy), is a cache hit: changing one test reruns only that test. It costs
a compile per test; it covers `testCase` tests only (the listing edge fails,
naming every test that belongs to a `tests:` block, and every qualified name
listed twice, before any compile is created); and a test whose lines an edit moves reruns too, because its line
numbers are in its binary.

## Usage from a reprobuild package

```nim
# In a reprobuild package's repro.nim (or generated repro.tests.nim):
import ct_test_nim_unittest

package myProject:
  uses:
    "nim >=2.2 <3.0"
    "ct-test-nim-unittest"

  build:
    let edge = buildNimUnittest(
      source = "tests/foo.nim",
      binary = "build/test-bin/foo")
    # `edge.testBinary` is statically typed `NimUnittestBinary`.
    # The path is populated at action emission.

    edge.testBinary.run()           # emits the execution edge
```

## Standalone usage (no reprobuild)

The library compiles and the dispatch procs work the same way when called
without going through reprobuild's typed-output machinery. A user can
build a unittest binary by any conventional means and wrap it manually:

```nim
let bin = NimUnittestBinary(path: "build/test-bin/foo")
discard bin.run()      # invokes the binary, returns a TestResultsHandle
```

In standalone use the dispatch procs invoke the binary directly via
`osproc`; in reprobuild mode they emit ordinary typed-tool edges.

## Implementation notes

The `buildNimUnittest` typed-tool's `cli:` block declares `output binary`
and an `outputs testBinary is NimUnittestBinary, binary` typed output.
The `build:` body lowers to a `nim_module.nim.c(...)` call with the
codetracer per-test conventions (`threadsOn`, `hintsOff`, `warningsOff`).

The UFCS dispatch procs (`run`, `list`, `runTest`) are currently
hand-authored — see the ~25-line boilerplate pattern documented in the
Typed-Outputs M1 milestone outcome notes. A follow-on milestone in
reprobuild will auto-generate this boilerplate from a CLI-only
`executable NimUnittestBinary` declaration; today the manual shape is
the canonical form.
