## Every Nim test that runs the built `repro` reaches the module that chooses
## the test's binary-cache route, so it keeps the rule when it is run by hand
## and not only under `scripts/run_tests.sh`.
##
## Rule: `CONTRIBUTING.md`, "Test fixtures: the binary-cache route is the
## test's own". Why this gate exists: the rule had been applied to one
## gate, and every other fixture that runs a built `repro` handed its child
## the caller's cache route. `repro_test_support/binary_cache_route` applies the rule when it is
## imported (`libs/repro_test_support/tests/
## t_a_fixture_child_inherits_no_callers_binary_cache_route.nim` shows that it
## does). This test shows that every test which needs it imports it: a test
## added tomorrow that runs `repro` and imports neither `repro_test_support`
## nor the module itself fails here, named, instead of inheriting a publisher
## shell's route whenever someone runs it outside the suite runner.
##
## Which tests run the built `repro` is the generator's own answer
## (`repro_tests.nim`'s `requiresReproBinary`, computed by
## `scripts/repro_binary_reachability.nim` from each test's import closure
## and symbol references). Whether a test reaches the module is the same
## analysis's import closure, so a test that gets the module through a shared
## fixture module counts.
##
## Positive and negative controls: the table must name tests that run
## `repro` (so the check is not vacuous), the analysis must see the module in
## the closure of the module's own regression test, and a scratch tree with
## one test that imports `repro_test_support` and one that does not must be
## told apart.
##
## Mocks: none. The analysis reads the real tree, and the scratch tree is real
## files.

import std/[os, strutils, tempfiles, unittest]

import repro_tests
# The generator classifies this file as running the built `repro` (it imports
# the reachability analysis, which names the binary), so it keeps the rule it
# checks.
import repro_test_support/binary_cache_route
import "../../scripts/repro_binary_reachability"

const
  RepoRoot = currentSourcePath().parentDir().parentDir().parentDir()
  RouteModule =
    "libs/repro_test_support/src/repro_test_support/binary_cache_route.nim"
  RouteRegressionTest = "libs/repro_test_support/tests/" &
    "t_a_fixture_child_inherits_no_callers_binary_cache_route.nim"

suite "tests that run the built repro choose their binary-cache route":

  test "every test classified as running repro reaches binary_cache_route":
    doAssert fileExists(RepoRoot / RouteModule), "missing " & RouteModule
    var sources: seq[string]
    for spec in reprobuildTestSpecs:
      if spec.requiresReproBinary and spec.source notin sources:
        sources.add spec.source
    # Not vacuous: hundreds of tests run the built `repro`.
    check sources.len > 100
    let reach = analyze(RepoRoot, sources & @[RouteRegressionTest])
    check reach.importsModule(RouteRegressionTest, RouteModule)
    var missing: seq[string]
    for source in sources:
      if not reach.importsModule(source, RouteModule):
        missing.add source
    if missing.len > 0:
      checkpoint "these tests run the built repro and import neither " &
        "repro_test_support nor repro_test_support/binary_cache_route, so " &
        "run by hand they hand the caller's binary-cache route to their " &
        "children:\n  " & missing.join("\n  ")
    check missing.len == 0

  test "the analysis tells a test that reaches the module from one that does not":
    let root = createTempDir("cache-route-gate-", "")
    defer: removeDir(root)
    let support = root / "libs" / "repro_test_support" / "src"
    createDir(support / "repro_test_support")
    createDir(root / "tests" / "unit")
    writeFile(support / "repro_test_support.nim",
      "import repro_test_support/binary_cache_route\n" &
      "export binary_cache_route\n")
    writeFile(support / "repro_test_support" / "binary_cache_route.nim",
      "proc ownBinaryCacheRoute*() = discard\nownBinaryCacheRoute()\n")
    writeFile(root / "tests" / "unit" / "t_reaches.nim",
      "import repro_test_support\n")
    writeFile(root / "tests" / "unit" / "t_does_not.nim",
      "import std/os\n")
    let reach = analyze(root, ["tests/unit/t_reaches.nim",
      "tests/unit/t_does_not.nim"])
    check reach.importsModule("tests/unit/t_reaches.nim", RouteModule)
    check not reach.importsModule("tests/unit/t_does_not.nim", RouteModule)
