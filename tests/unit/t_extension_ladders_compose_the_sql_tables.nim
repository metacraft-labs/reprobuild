## Every extension ladder Reprobuild declares is data RunQuota accepts, it
## composes exactly the table the old SQL ladder created, and it declares
## exactly the columns its row writer sends.
##
## The rule under test is RunQuota's: an extension's table is declared as
## a ladder of data steps that RunQuota composes into DDL, and a store that
## already holds a table created by an older (SQL) ladder records the data
## ladder for it only when the steps compose exactly the columns that table
## has (``runquota_ladder``'s ``composeSteps`` and ``ladderColumnNames`` are
## the composer and the column list it compares).
##
## WHY THE OLD DDL IS KEPT HERE, AND ONLY HERE. Until RunQuota made ladders
## data, Reprobuild sent each table's ``create table`` as SQL text. Every
## store created then still holds that table, and RunQuota records a data
## ladder for it only when the declared steps "compose exactly the columns
## the table has"; otherwise the declaration is refused
## ``refused-ladder-conflict`` and capture for that extension is off on that
## host, with nothing reported. RunQuota compares column NAMES. This test
## holds the ladders to more than that, to the definitions themselves
## (storage type, ``not null``, the ``status`` check), because a ladder that
## kept the names and changed a type would give a store created after the
## port a different table from one created before it, and the two would
## then merge and answer queries differently. The texts below are the
## historical tables, verbatim from the last SQL ladders; they are a fixture
## describing stores that exist, not a second definition of the schema, and
## nothing outside this test reads them.
##
## THE ROW-WRITER CHECK. A row names its columns on the wire and is one
## buffered frame with no reply, so a column the writer sends that the
## ladder does not declare loses every row silently, and a declared column
## no writer sends is NULL forever. Both are caught here, at unit level,
## against the shipped column lists.
##
## NO MOCKS. The subjects are the shipped ladders, RunQuota's own composer
## and rule checker (``runquota_ladder``) and the shipped column lists.

import std/[strutils, unittest]

# ``runquota_ladder`` (the ladder types, ``composeSteps``, ``ladderRefusal``)
# comes through ``ct_test_interface``, which re-exports it.
import ct_test_interface/test_execution_extension
import ct_test_interface/codetracer_test_extension
import ct_test_interface/test_run_context_extension
import repro_build_engine/action_extension

import ./extension_ddl_support

proc composedDdl(extensionId: string; steps: openArray[LadderStep];
                 version: int64): string =
  ## The DDL RunQuota composes for the first ``version`` steps: the text a
  ## store runs when it creates the table from nothing.
  composeSteps(extensionId, steps, 0, int(version)).join("\n")

const
  SqlReproAction = """
create table ext_repro_action (
  host_id text not null,
  execution_id text not null,
  action_id text not null,
  action_kind text not null,
  compatibility_key text not null,
  cache_outcome text not null,
  cache_miss_reason text,
  weak_fingerprint text not null,
  strong_fingerprint text,
  pool text,
  pool_units integer not null,
  output_bytes integer not null,
  substituted integer not null,
  tool_kind text,
  tool_identity text,
  declared_inputs integer not null,
  declared_outputs integer not null,
  depfile_inputs integer not null,
  monitor_reads integer not null,
  monitor_writes integer not null,
  monitor_probes integer not null,
  primary key (host_id, execution_id),
  foreign key (host_id, execution_id)
    references executions (host_id, execution_id)
);
"""

  SqlTestExecution = """
create table ext_test_execution (
  host_id text not null,
  execution_id text not null,
  test_id text not null,
  suite text,
  status text not null
    check (status in
      ('pass', 'fail', 'skip', 'xfail', 'xpass', 'leak', 'timeout')),
  duration_ms integer,
  attempt integer not null,
  retry_of text,
  error_message text,
  skip_reason text,
  stdout_len integer,
  stderr_len integer,
  primary key (host_id, execution_id),
  foreign key (host_id, execution_id)
    references executions (host_id, execution_id)
);
"""

  SqlCodetracerTest = """
create table ext_codetracer_test (
  host_id text not null,
  execution_id text not null,
  recording_path text,
  trace_id text,
  trace_format_version text,
  recorder text,
  replay_ok integer,
  protocol_aware integer,
  run_name text,
  body_hash text,
  checkpoint_count integer,
  status_disagreement text,
  harness_error text,
  primary key (host_id, execution_id),
  foreign key (host_id, execution_id)
    references executions (host_id, execution_id)
);
"""

  SqlTestRunContext = """
create table ext_test_run_context (
  host_id text not null,
  execution_id text not null,
  git_commit text,
  git_branch text,
  primary key (host_id, execution_id),
  foreign key (host_id, execution_id)
    references executions (host_id, execution_id)
);
"""

type
  Declared = object
    ## One extension as Reprobuild declares it and writes its rows.
    extensionId: string
    schemaVersion: int64
    ladder: seq[LadderStep]
    rowColumns: seq[string]
    sqlTable: string
    sqlVersion: int64
      ## The version the SQL ladder's table is: the last one declared as SQL.
      ## A later version adds steps after it, so the ladder up to this
      ## version must compose that table.

proc declaredExtensions(): seq[Declared] =
  @[
    Declared(extensionId: ReproActionExtensionId,
      schemaVersion: ReproActionSchemaVersion,
      ladder: reproActionMigrations(), rowColumns: reproActionColumns(),
      sqlTable: SqlReproAction, sqlVersion: 1),
    Declared(extensionId: TestExecutionExtensionId,
      schemaVersion: TestExecutionSchemaVersion,
      ladder: testExecutionMigrations(), rowColumns: testExecutionColumns(),
      sqlTable: SqlTestExecution, sqlVersion: TestExecutionSchemaVersion),
    Declared(extensionId: CodetracerTestExtensionId,
      schemaVersion: CodetracerTestSchemaVersion,
      ladder: codetracerTestMigrations(), rowColumns: codetracerTestColumns(),
      sqlTable: SqlCodetracerTest, sqlVersion: CodetracerTestSchemaVersion),
    Declared(extensionId: TestRunContextExtensionId,
      schemaVersion: TestRunContextSchemaVersion,
      ladder: testRunContextMigrations(),
      rowColumns: testRunContextColumns(), sqlTable: SqlTestRunContext,
      sqlVersion: TestRunContextSchemaVersion)]

suite "Reprobuild's extension ladders":

  test "the fixture covers every extension Reprobuild declares, once":
    # Non-vacuity: four declarers, four distinct tables.
    let declared = declaredExtensions()
    check declared.len == 4
    for i in 0 ..< declared.len:
      for j in i + 1 ..< declared.len:
        check declared[i].extensionId != declared[j].extensionId

  test "each ladder keeps every rule RunQuota checks before composing":
    # A declaration that breaks a rule is refused ``refused-format`` and
    # writes no row, so the refusal is asserted here with its reason.
    for d in declaredExtensions():
      checkpoint("extension " & d.extensionId)
      check ladderRefusal(d.extensionId, d.ladder, int(d.schemaVersion)) == ""

  test "each ladder reaches exactly its declared version":
    # A version with no step to reach it is refused; a step beyond it
    # would be a version this client never declares.
    for d in declaredExtensions():
      checkpoint("extension " & d.extensionId)
      check d.schemaVersion >= 1
      check d.ladder.len == int(d.schemaVersion)

  test "each ladder declares exactly the columns its row writer sends":
    for d in declaredExtensions():
      checkpoint("extension " & d.extensionId)
      check ladderColumnNames(d.ladder, int(d.schemaVersion)) ==
        @[LadderKeyHostColumn, LadderKeyExecutionColumn] & d.rowColumns

  test "each ladder composes the table the SQL ladder created":
    for d in declaredExtensions():
      checkpoint("extension " & d.extensionId)
      let composed = composedDdl(d.extensionId, d.ladder, d.sqlVersion)
      checkpoint("composed: " & composed)
      # The same table name, so a store's existing table is the one the
      # ladder describes.
      check tableDefinitions(composed).len > 0
      check ("create table " & ladderTableName(d.extensionId) & " (") in
        composed
      check ("create table " & ladderTableName(d.extensionId) & " (") in
        d.sqlTable
      # Definition for definition: names, storage types, ``not null`` and
      # the ``status`` check, then the primary and foreign keys.
      check tableDefinitions(composed) == tableDefinitions(d.sqlTable)

  test "the comparison above tells a changed definition apart":
    # The positive control. Without it, a splitter that returned nothing
    # for both texts would pass the test above.
    var ladder = testExecutionMigrations()
    check tableDefinitions(SqlTestExecution).len == 14
    ladder[0][0].columns[1].required = true
    check tableDefinitions(composedDdl(TestExecutionExtensionId, ladder,
      TestExecutionSchemaVersion)) != tableDefinitions(SqlTestExecution)
    ladder = testExecutionMigrations()
    ladder[0][0].columns[2].allowed.setLen(6)
    check tableDefinitions(composedDdl(TestExecutionExtensionId, ladder,
      TestExecutionSchemaVersion)) != tableDefinitions(SqlTestExecution)
    ladder = testExecutionMigrations()
    ladder[0][0].columns[3].columnType = lctReal
    check tableDefinitions(composedDdl(TestExecutionExtensionId, ladder,
      TestExecutionSchemaVersion)) != tableDefinitions(SqlTestExecution)

  test "no ladder marks a column releasable":
    # The SQL ladders could not mark one, and marking a column releasable
    # is the owning product's statement that it carries no path, branch
    # name or command shape (§"A releasable column"). That statement is a
    # decision to take per column, not a side effect of the port.
    for d in declaredExtensions():
      checkpoint("extension " & d.extensionId)
      check releasableColumns(d.ladder, int(d.schemaVersion)).len == 0
