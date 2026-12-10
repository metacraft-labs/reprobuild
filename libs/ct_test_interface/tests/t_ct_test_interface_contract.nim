## t_ct_test_interface_contract — what ``ct_test_interface`` promises to
## every runner and adapter that imports it, asserted as values.
##
## Why this exists
## ---------------
## The repository-level schema tests
## (``tests/unit/t_test_execution_extension_is_framework_neutral.nim`` and
## ``tests/unit/t_extension_ladders_compose_the_sql_tables.nim``) hold the
## ladders to the tables a store runs. They do not hold the parts of the
## contract a SECOND runner reads from this library and copies into its own
## declaration:
##
## 1. *The registry triples.* Every runner declares the IDENTICAL
##    ``(owner, extension_id, schema_version)`` for a table — the module
##    comments say so, and that is why the constants are shared rather than
##    copied. A triple that drifts on one side is a different extension to
##    the store, so the values are pinned here rather than only compared
##    with each other. The dotted name prose uses is pinned with them.
## 2. *The required-column list.* ``testExecutionRequiredColumns`` exists so
##    the OS-8 clause is assertable: a runner records an outcome iff it can
##    fill EXACTLY these. A list that silently lost or repeated a name would
##    tell a second runner the wrong thing while the table stayed correct.
## 3. *The re-export.* Each extension module re-exports ``runquota_ladder``
##    so a declarer that imports only that module can inspect the ladder.
##    Every other test imports several of them, which hides a module that
##    stopped re-exporting.
## 4. *The handle shapes.* Adapters inherit ``TestBinary`` and Reprobuild
##    fills every handle with ``<HandleType>(path: <value>)``.
##
## NO MOCKS. The subjects are the shipped constants, procs and types.

import std/unittest

import ct_test_interface
import ct_test_interface/test_execution_extension
import ct_test_interface/codetracer_test_extension
import ct_test_interface/test_run_context_extension

# Each module ON ITS OWN must hand a declarer the ladder API: these imports
# name the module that is supposed to re-export it, so a module that stopped
# doing so fails to compile here even while its neighbours still export it.
from ct_test_interface/test_execution_extension import LadderStep,
  LadderColumn, ladderColumnNames, ladderTableName
from ct_test_interface/codetracer_test_extension import LadderStep,
  LadderColumn, ladderColumnNames, ladderTableName
from ct_test_interface/test_run_context_extension import LadderStep,
  LadderColumn, ladderColumnNames, ladderTableName

type
  AdapterBinary = object of TestBinary
    ## The shape a per-framework adapter declares: inherit the base record
    ## and add whatever the framework needs.
    framework: string

proc requiredInLadder(steps: openArray[LadderStep]): seq[string] =
  ## The ``not null`` columns the ladder declares, in ladder order: what the
  ## store will refuse a row without.
  for step in steps:
    for op in step:
      case op.kind
      of lokCreateTable:
        for column in op.columns:
          if column.required: result.add(column.name)
      of lokAddColumn:
        if op.column.required: result.add(op.column.name)
      of lokCreateIndex: discard

suite "ct_test_interface: the registry triples every runner declares":

  test "the generic test layer is reprobuild.test-execution.v1":
    check TestExecutionExtensionOwner == "reprobuild"
    check TestExecutionExtensionId == "test_execution"
    check TestExecutionSchemaVersion == 1
    check registeredTestExecutionName() == "reprobuild.test-execution.v1"
    check ladderTableName(TestExecutionExtensionId) == "ext_test_execution"

  test "the CodeTracer layer is codetracer.test.v1":
    check CodetracerTestExtensionOwner == "codetracer"
    check CodetracerTestExtensionId == "codetracer_test"
    check CodetracerTestSchemaVersion == 1
    check registeredCodetracerTestName() == "codetracer.test.v1"
    check ladderTableName(CodetracerTestExtensionId) == "ext_codetracer_test"

  test "the run-context layer is reprobuild.test-run-context.v1":
    check TestRunContextExtensionOwner == "reprobuild"
    check TestRunContextExtensionId == "test_run_context"
    check TestRunContextSchemaVersion == 1
    check registeredTestRunContextName() == "reprobuild.test-run-context.v1"
    check ladderTableName(TestRunContextExtensionId) == "ext_test_run_context"

  test "the revision is owned with the generic layer, not by a framework":
    # A revision is a property of the invocation, so the run-context table
    # sits under the same owner as the generic layer.
    check TestRunContextExtensionOwner == TestExecutionExtensionOwner
    check TestRunContextExtensionOwner != CodetracerTestExtensionOwner

suite "ct_test_interface: what a runner must supply":

  test "recording an outcome takes exactly test_id, status and attempt":
    check testExecutionRequiredColumns() == @["test_id", "status", "attempt"]

  test "the exported required list is the set the store enforces":
    # The list a second runner reads and the ``not null`` set of the table
    # it writes into are one list, not two that may disagree.
    check testExecutionRequiredColumns() ==
      requiredInLadder(testExecutionMigrations())

  test "no CodeTracer or run-context column is required":
    check requiredInLadder(codetracerTestMigrations()).len == 0
    check requiredInLadder(testRunContextMigrations()).len == 0

  test "each module's row columns are the columns its ladder declares":
    check ladderColumnNames(testRunContextMigrations(),
      int(TestRunContextSchemaVersion)) ==
      @[LadderKeyHostColumn, LadderKeyExecutionColumn, "git_commit",
        "git_branch"]
    check testRunContextColumns() == @["git_commit", "git_branch"]

suite "ct_test_interface: test-binary handles":

  test "an adapter handle inherits TestBinary and is built from its path":
    let handle = AdapterBinary(path: "/build/t_case", framework: "nim")
    check handle.path == "/build/t_case"
    check handle of TestBinary
    check TestBinary(handle).path == "/build/t_case"

  test "every handle is a value: an unset handle has an empty path":
    # Reprobuild declares a typed output before it binds the path; a handle
    # that has not been bound yet reads as no path, not as a crash.
    var binary: TestBinary
    var results: TestResultsHandle
    var catalog: TestCatalogHandle
    check binary.path == ""
    check results.path == ""
    check catalog.path == ""

  test "copying a handle does not alias it":
    let original = TestResultsHandle(path: "/out/results.json")
    var copy = original
    copy.path = "/out/other.json"
    check original.path == "/out/results.json"
    let catalog = TestCatalogHandle(path: "/out/catalog.json")
    var catalogCopy = catalog
    catalogCopy.path = ""
    check catalog.path == "/out/catalog.json"

  test "a test id is the fully-qualified string itself":
    let id: TestId = "mySuite::myTest"
    let asString: string = id
    check asString == "mySuite::myTest"
