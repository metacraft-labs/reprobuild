## A `force` contribution to a variant is a hard constraint of the solve: the
## solve assigns the forced value or fails, and a constraint can never quietly
## overrule it.
##
## `c.force value` means "the value is exactly this", and a variant resolves by
## the same priority lattice as every other Configurable, where nothing
## outranks a `prForce`. Below `prForce` the bands are preferences: a gated
## `uses:` constraint that cannot hold with the preferred value makes the solve
## give the preference up. If `prForce` is weighted like those bands, the same
## thing happens to it — the solve returns the other value, and nothing says a
## forced value was set aside.
##
## The fixture: `enableTLS: variant bool = false`, an unconditional
## `libssl >=1.0 <2.0`, and a `uses:` arm gated on `enableTLS == true` that
## wants `libssl >=2.0`. One `libssl` version is chosen, so the gated arm can
## hold only while `enableTLS` is `false`.
##
## * control: a lone force of `true` resolves to `true`;
## * premise: an OVERRIDE of `true` (a preference) is overruled by the gated
##   constraint, and the solve returns `false` — the lattice below `prForce`
##   is negotiable, and this case shows the fixture really does exclude `true`;
## * the property: a FORCE of `true` against the same constraint does not come
##   back `false`. `true` is unsatisfiable here, so the only acceptable answer
##   is a structured unsatisfiable error whose message names the forced
##   contribution's source site and the gated constraint that excludes it.
##
## Test-double policy: NO mocks, doubles, or fakes. Every answer comes from a
## real clingo solve through `finalizeVariants()`; the contributions go
## through the real `ConfigContext.addContribution`, and the gated arm through
## the real `registerSolverDependency` the `package` macro emits. Whether a
## weight can outvote a constraint is a claim about clingo's optimum, and only
## clingo can settle it.

import std/[strutils, tables, unittest]

import repro_dsl_stdlib/configurables/variants
import repro_dsl_stdlib/configurables/api
import repro_dsl_stdlib/configurables/types
import repro_dsl_stdlib/configurables/context
import repro_solver

const LibSsl = "libssl"

proc declareTls(): Configurable[bool] =
  ## `enableTLS: variant bool = false`, the unconditional `libssl` range, and
  ## the `enableTLS`-gated arm whose range excludes every version the
  ## unconditional one admits.
  result = variantImpl[bool](false, "enableTLS", captureSite(ckDefault))
  registerSolverDependency("appTls", LibSsl, LibSsl & " >=1.0 <2.0")
  registerSolverDependency("appTls", LibSsl, LibSsl & " >=2.0",
                           "enableTLS", "true")

proc contribute(v: Configurable[bool]; priority: ContributionPriority;
                value: bool; site: SourceSite) =
  let ctx = currentVariantContext()
  ctx.addContribution(ctx.nodeOf(v.id), priority, cvBool(value), site)

proc siteText(site: SourceSite): string =
  site.file & ":" & $site.line & ":" & $site.column

template withScenario(body: untyped) =
  resetVariantState()
  try:
    body
  finally:
    resetVariantState()

suite "a forced variant value is a hard constraint of the solve":

  test "control: a lone force of true resolves to true":
    withScenario:
      let tls = variantImpl[bool](false, "enableTLS", captureSite(ckDefault))
      tls.contribute(prForce, true, captureSite(ckForce))
      finalizeVariants()
      check lastSolverSolution().variants["enableTLS"] == "true"
      check tls.value == true

  test "premise: the gated constraint overrules an override of true":
    withScenario:
      let tls = declareTls()
      tls.contribute(prOverride, true, captureSite(ckOverride))
      finalizeVariants()
      check lastSolverSolution().variants["enableTLS"] == "false"
      check tls.value == false

  test "a force of true is not overruled silently by the gated constraint":
    withScenario:
      let tls = declareTls()
      let forceSite = captureSite(ckForce)
      tls.contribute(prForce, true, forceSite)
      var outcome = ""
      var message = ""
      try:
        finalizeVariants()
        outcome = "solved enableTLS=" &
          lastSolverSolution().variants.getOrDefault("enableTLS", "<none>")
      except EUnsatisfiable as e:
        outcome = "unsatisfiable"
        message = e.msg
      checkpoint("outcome: " & outcome)
      checkpoint("message: " & message)
      # The defect: the force is weighed against the constraint and loses.
      check outcome != "solved enableTLS=false"
      # `true` cannot hold with the gated arm, so the solve has to fail ...
      check outcome == "unsatisfiable"
      # ... naming the forced contribution by its source site ...
      check "enableTLS" in message
      check siteText(forceSite) in message
      # ... and the gated constraint that excludes the forced value.
      check (LibSsl & " >=2.0") in message
      check "when enableTLS==true" in message
