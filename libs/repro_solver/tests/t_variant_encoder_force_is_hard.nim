## ``t_variant_encoder_force_is_hard`` — a ``vpForce`` contribution is a
## hard constraint of the encoded program, not the strongest preference.
##
## Below ``vpForce`` the priority bands are ``#minimize`` weights, and a
## constraint that leaves only another value satisfiable overrules them.
## A force means "the value is exactly this": the program assigns the
## forced value or has no model, and the unsatisfiable core names the
## force (with the origin of the contribution) beside what excludes it.
##
## Every case runs the real encoder and, where a solve is involved, real
## clingo through ``solve`` / ``solveVariants``; no doubles.

import std/[strutils, tables, unittest]

import repro_solver/variant_encoder
import repro_solver/version_encoder
import repro_solver/solver_api
import repro_solver/explainer

const ForceOrigin = "recipe.nim:12:5"

proc unsatOf(variants: openArray[VariantDecl];
             packages: openArray[PackageDecl]): ref EUnsatisfiable =
  try:
    discard solve(variants, packages)
  except EUnsatisfiable as e:
    return e
  return nil

proc coreSources(e: ref EUnsatisfiable;
                 variants: openArray[VariantDecl];
                 packages: openArray[PackageDecl]): seq[string] =
  for entry in explainUnsat(e.coreAtoms, variants, packages):
    result.add("[" & entry.kind & "] " & entry.source)

proc tlsWith(priority: VariantPriority): VariantDecl =
  newBoolVariant("enableTLS", contributions = [
    contribution(vpDefault, "false"),
    contribution(priority, "true", origin = ForceOrigin)])

proc tlsArmPackages(): seq[PackageDecl] =
  ## ``libssl >=1.0 <2.0`` always, and ``libssl >=2.0`` when
  ## ``enableTLS == true``: the gated arm holds only with TLS off.
  @[newPackage("app", versions = ["0.1.0"], depends = [
      newDependency("libssl", ">=1.0 <2.0"),
      newConditionalDependency("libssl", ">=2.0", "enableTLS", "true")]),
    newPackage("libssl", versions = ["1.0.0", "2.0.0"])]

suite "variant_encoder: a force is a constraint":
  test "a force is emitted as an integrity constraint, an override is not":
    check ":- not variant_assigned(\"enableTLS\", \"true\")." in
      encodeVariants([tlsWith(vpForce)])
    check ":- not variant_assigned(" notin
      encodeVariants([tlsWith(vpOverride)])

  test "the origin of a contribution is not part of the program":
    let a = newBoolVariant("enableTLS", contributions = [
      contribution(vpForce, "true", origin = "a.nim:1:1")])
    let b = newBoolVariant("enableTLS", contributions = [
      contribution(vpForce, "true", origin = "b.nim:2:2")])
    check encodeVariants([a]) == encodeVariants([b])

suite "solve: a force is never traded for the objective":
  test "control: a lone force resolves to the forced value":
    let sol = solve([tlsWith(vpForce)], [])
    check sol.variants["enableTLS"] == "true"

  test "premise: a gated uses: arm overrules an override":
    let sol = solve([tlsWith(vpOverride)], tlsArmPackages())
    check sol.variants["enableTLS"] == "false"
    check sol.packages["libssl"] == "1.0.0"

  test "a gated uses: arm that excludes the forced value is unsatisfiable":
    let variants = [tlsWith(vpForce)]
    let packages = tlsArmPackages()
    let e = unsatOf(variants, packages)
    require e != nil
    check coreSources(e, variants, packages) == @[
      "[depends_on] app -> libssl >=1.0 <2.0",
      "[depends_on] app -> libssl >=2.0 (when enableTLS==true)",
      "[force] enableTLS forced to true at " & ForceOrigin]
    check ("  - [force] enableTLS forced to true at " & ForceOrigin) in e.msg

  test "a conflicts: expression that excludes the forced value is unsatisfiable":
    let minimal = newEnumVariant("minimal", ["on"],
      contributions = [contribution(vpDefault, "on")],
      constraints = [conflictsExpr("on", "enableTLS", "true")])
    let variants = [tlsWith(vpForce), minimal]
    let e = unsatOf(variants, [])
    require e != nil
    check coreSources(e, variants, []) == @[
      "[constraint] minimal conflicts enableTLS==true (when minimal==on)",
      "[force] enableTLS forced to true at " & ForceOrigin]

  test "two forces of different values are unsatisfiable, both named":
    let v = newBoolVariant("enableTLS", contributions = [
      contribution(vpForce, "true", origin = "a.nim:1:1"),
      contribution(vpForce, "false", origin = "b.nim:2:2")])
    let e = unsatOf([v], [])
    require e != nil
    check coreSources(e, [v], []) == @[
      "[force] enableTLS forced to true at a.nim:1:1",
      "[force] enableTLS forced to false at b.nim:2:2"]

  test "solveVariants raises too, naming the forced variant":
    let minimal = newEnumVariant("minimal", ["on"],
      contributions = [contribution(vpDefault, "on")],
      constraints = [conflictsExpr("on", "enableTLS", "true")])
    var raised = false
    var core: seq[string] = @[]
    try:
      discard solveVariants([tlsWith(vpForce), minimal])
    except EVariantUnsatisfiable as e:
      raised = true
      core = e.unsatCore
    check raised
    check "enableTLS" in core
