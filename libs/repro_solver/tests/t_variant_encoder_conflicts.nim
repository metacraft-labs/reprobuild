## ``t_variant_encoder_conflicts`` — Spec-Implementation M2b encoder
## test for the ``conflicts:`` constraint form.
##
## Verifies that a ``conflicts:`` clause translates to the
## ``:- src, tgt.`` mutual-exclusion shape from the
## ``Configurable-System.md`` §"Constraint Expressions" spec.

import std/[strutils, tables, unittest]

import repro_solver/variant_encoder
import repro_solver/solver_api

suite "variant_encoder: conflicts":
  test "conflicts lowers to mutual-exclusion shape":
    let native = newBoolVariant("nativeTls",
      constraints = [conflictsExpr("true", "opensslTls", "true")])
    let openssl = newBoolVariant("opensslTls")
    let program = encodeVariants([native, openssl])

    # 1. The mutual-exclusion shape lands.
    check program.contains(
      ":- variant_assigned(\"nativeTls\", \"true\"), " &
      "variant_assigned(\"opensslTls\", \"true\").")

    # 2. NO "not" keyword in the conflicts shape (distinguishes from
    #    requires).
    var hasNotForConflict = false
    for line in program.splitLines():
      let s = line.strip()
      if s.startsWith(":-") and s.contains("\"nativeTls\""):
        if s.contains("not "):
          hasNotForConflict = true
    check not hasNotForConflict

    # 3. Both universes are present.
    check program.contains("variant_value(\"nativeTls\", \"true\").")
    check program.contains("variant_value(\"opensslTls\", \"true\").")

  test "conflicts forces the other variant off when one is on":
    # Both variants default to false. nativeTls=true is set by the
    # workspace; the conflicts clause then forces opensslTls=false.
    let native = newBoolVariant("nativeTls",
      contributions = [contribution(vpSet, "true")],
      constraints = [conflictsExpr("true", "opensslTls", "true")])
    let openssl = newBoolVariant("opensslTls",
      contributions = [contribution(vpDefault, "true")])
    let sol = solveVariants([native, openssl])

    # 1. The set value sticks for the source.
    check sol.assignments["nativeTls"] == "true"
    # 2. The conflict forced the target off despite its default.
    check sol.assignments["opensslTls"] == "false"
    # 3. Both variants are resolved.
    check sol.assignments.len == 2

  test "conflicts under double-force is unsatisfiable, not a silent flip":
    # Priority weights below ``prForce`` are soft preferences that the
    # integrity constraint dominates; a ``prForce`` is not one of them.
    # Both ``nativeTls`` and ``opensslTls`` are FORCED to ``true``, and
    # the conflict rule allows at most one of them to be ``true``. No
    # model honours both forces, so the solve is unsatisfiable. Picking
    # one force to drop (the old answer, under a tie in ``#minimize``)
    # would set a forced value aside without saying so.
    let native = newBoolVariant("nativeTls",
      contributions = [contribution(vpForce, "true")],
      constraints = [conflictsExpr("true", "opensslTls", "true")])
    let openssl = newBoolVariant("opensslTls",
      contributions = [contribution(vpForce, "true")])

    var raised = false
    var core: seq[string] = @[]
    try:
      discard solveVariants([native, openssl])
    except EVariantUnsatisfiable as e:
      raised = true
      core = e.unsatCore

    # 1. No assignment is returned: the forces cannot both hold.
    check raised
    # 2. Both forced variants are named among the participants.
    check "nativeTls" in core
    check "opensslTls" in core
