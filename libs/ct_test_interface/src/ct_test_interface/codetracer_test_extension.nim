## ``ext_codetracer_test`` — the CodeTracer-specific test layer.
##
## Normative specification:
##
## * ``codetracer-specs/Planned-Features/Nim-Parallel-Test-Framework.md``
##   §17.1.2 "Layer 3 — ``ext_codetracer_test`` (owned by this
##   project)";
## * ``reprobuild-specs/RunQuota-Observation-Store.md`` §"Domain
##   Extensions" → "Generic test-execution extension", last paragraph.
##
## **THIS EXISTS SO THE GENERIC LAYER DOES NOT HAVE TO CARRY IT.**
## Every column below is a fact that only CodeTracer's runner has, and
## the split is load-bearing rather than tidy: OS-8 requires
## ``ext_test_execution`` to be populated by at least two different
## runners, and a schema that only this runner can fill has failed it.
## So the rule applied here is the converse of the one applied there —
## a column belongs in THIS table exactly when a second runner
## (pytest, cargo-nextest, go test) would have to invent a value for
## it, or store NULL forever.
##
## Two families live here:
##
## 1. The trace facts §17.1.2 names — ``recording_path``, ``trace_id``,
##    ``trace_format_version``, ``recorder``, ``replay_ok``. These are
##    NULL for a test that records no trace, which is every test in
##    reprobuild's own suite; they are here because the specification
##    names them and because a store that gained the columns later
##    would have to migrate every row.
##
## 2. The facts CodeTracer's Tier-1 binary protocol produces —
##    ``protocol_aware``, ``run_name``, ``body_hash``,
##    ``checkpoint_count``, ``status_disagreement``, ``harness_error``.
##    These are the ones that are non-NULL in an ordinary run, and each
##    is meaningless outside this protocol: ``run_name`` is the catalog's
##    own identifier and the ONLY string that may be handed to ``--run``
##    (rebuilding it from suite + name is not round-trip safe, which is
##    exactly why it cannot live in the generic layer's ``test_id``);
##    ``body_hash`` comes from the codetracer-nim ``std/unittest`` fork's
##    ``--list-json`` catalog; and ``status_disagreement`` is the
##    two-channel rule that this protocol's result document plus exit
##    code makes checkable.
##
## **EVERY COLUMN IS NULLABLE EXCEPT THE SPINE KEYS.** That is what
## makes "no CodeTracer-specific column is required to record a test
## outcome" (M20's gate) true by construction rather than by promise: a
## runner that never declares this extension at all still writes a
## complete generic row, and a runner that declares it may leave every
## column empty.
##
## **NO RUNQUOTA CLIENT DEPENDENCY**, for the same reason
## ``test_execution_extension`` has none: pure identifiers, the table's
## ladder (RunQuota's import-free ``runquota_ladder`` data) and column
## names.

import runquota_ladder
export runquota_ladder
  # The ladder's types and their ``==`` are part of this module's API: a
  # declarer that compares or inspects the ladder must not need to know
  # which package defines them.

const
  CodetracerTestExtensionId* = "codetracer_test"
    ## The registry ``extension_id``; RunQuota composes
    ## ``ext_codetracer_test`` from it. Decomposed rather than spelled,
    ## because ``isStorableIdentifier`` admits ``[a-z][a-z0-9_]*`` only
    ## and the dotted rendering is not an id.
  CodetracerTestExtensionOwner* = "codetracer"
    ## Unlike the generic layer's, this owner IS a single product. That
    ## asymmetry is the whole design: one table is owned by the build
    ## system that hosts every framework, the other by the one framework
    ## whose facts it carries.
  CodetracerTestSchemaVersion* = 1'i64

proc registeredCodetracerTestName*(): string =
  ## The dotted name prose uses, rendered from the three registry
  ## columns that actually store it.
  CodetracerTestExtensionOwner & ".test.v" & $CodetracerTestSchemaVersion

proc codetracerTestMigrations*(): seq[LadderStep] =
  ## The ladder, as data RunQuota composes into DDL (§"Domain Extensions"
  ## → "Declarations are data"). ``[i]`` takes the table from version
  ## ``i`` to ``i + 1``; the spine keys, the primary key and the foreign
  ## key to ``executions`` are RunQuota's.
  ##
  ## Step 1 of the forward-only ladder: version 0 → version 1. Its
  ## columns are the ones the SQL ladder created, type for type, so a
  ## store that table already exists in records this ladder for it
  ## (§"A table an older ladder created";
  ## ``tests/unit/t_extension_ladders_compose_the_sql_tables.nim``).
  ## Every column is nullable: see the module comment.
  @[@[createTable([
    ladderColumn("recording_path", lctText),
    ladderColumn("trace_id", lctText),
    ladderColumn("trace_format_version", lctText),
    ladderColumn("recorder", lctText),
    ladderColumn("replay_ok", lctInteger),
    ladderColumn("protocol_aware", lctInteger),
    ladderColumn("run_name", lctText),
    ladderColumn("body_hash", lctText),
    ladderColumn("checkpoint_count", lctInteger),
    ladderColumn("status_disagreement", lctText),
    ladderColumn("harness_error", lctText)])]]

proc codetracerTestColumns*(): seq[string] =
  @["recording_path", "trace_id", "trace_format_version", "recorder",
    "replay_ok", "protocol_aware", "run_name", "body_hash",
    "checkpoint_count", "status_disagreement", "harness_error"]
