## An operator's review and apply of the deploy agent's pending manifest
## (ReproOS Add-On Mode §10.1, *An agent apply never weakens the floor*;
## operator decision Q16 of 2026-12-12).
##
## An unattended tick refuses a generation that introduces or upgrades a
## running unit's hardening floor, or weakens a unit's confinement
## (``addon_apply.agentApplyRefusal``, ``aoOperatorAction``). On a host
## whose manifests the deploy agent delivers -- signed RDMF manifests with
## sealed secrets and substitute actions -- the operator acts through the
## agent itself:
##
## - ``repro deploy-agent --operator-plan`` (``planPendingManifest``)
##   selects and verifies the pending manifest exactly as a tick does,
##   opens its sealed section without writing it, plans its generation
##   through the add-on switch with nothing written, and prints every
##   introduced floor, floor upgrade, waiver and exception with the plan
##   digest (``operatorPlanDigest``);
## - ``repro deploy-agent --operator-apply <plan-digest>``
##   (``applyReviewedPlan``) plans again, refuses before anything is
##   written when the digest differs from the one given, and otherwise
##   applies that manifest once as the operator's apply: its secrets are
##   materialised, the switch is pinned to the reviewed add-on plan (it
##   refuses with ``EPlanStale`` under its lock when the host changed
##   since) and is not judged by ``agentApplyRefusal``, and the sequence
##   is recorded, so the next unattended tick is converged.

import std/[strutils]

import repro_deploy_agent
import repro_infra/addon_diagnostics

import ./addon_apply
from ./fingerprint import sha256Hex
import ./mutations

const
  OperatorPlanDigestHexLen* = 32
    ## The plan digest's length in hex digits: 128 bits, as the add-on plan
    ## id (``planIdOf``).
  OperatorPlanDigestTag = "repro-deploy-agent-operator-plan v1"

type
  AddonPlanHook* = proc(m: DeployManifest; sink: proc(r: AddonApplyResult)
                        {.closure, gcsafe.}): tuple[ok: bool; message: string]
                       {.closure, gcsafe.}
    ## Plans ``m``'s generation through the add-on switch with nothing
    ## written, and hands the plan to ``sink`` (production:
    ## ``agent_switch.addonAgentApplyHook`` with ``planOnly``). Raises as
    ## the apply hook does for an unsupported base.

  OperatorApplyHookFor* = proc(addonPlanId, digest: string): ApplyHook
                              {.closure, gcsafe.}
    ## The apply hook of the operator's apply of the reviewed plan: the
    ## switch pinned to ``addonPlanId`` and carrying ``digest``.

  OperatorPlan* = object
    manifest*: DeployManifest
    addonPlan*: AddonApplyResult
    digest*: string
    envelope*: seq[byte]     ## the manifest's verified bytes

  OperatorStep* = object
    ## The result of a plan or an apply. ``exitCode`` follows the agent's
    ## classes: 0 done, 1 retryable, 2 an operator must look again.
    exitCode*: int
    pending*: bool           ## a pending manifest was planned
    plan*: OperatorPlan
    outcome*: AgentOutcome   ## what the agent's gates or the apply said
    attempted*: bool
      ## the reviewed digest matched and the apply went ahead (its secrets
      ## and the switch): recorded as a tick, whatever its outcome
    applied*: bool           ## the apply ran and recorded the sequence
    message*: string

proc operatorPlanDigest*(manifestBytes: openArray[byte];
                         addonPlanId: string): string =
  ## The digest of an operator's reviewed plan: the signed manifest's
  ## bytes as the agent fetched and verified them (its target, sequence,
  ## deployment, profile, bundle, sealed section, actions, attestations
  ## and signature) and the add-on plan id of its generation on this host
  ## (the profile texts, the ledger, every target's and unit's observed
  ## state; ``planIdOf``). Either one changing gives another digest.
  var bytes = newString(manifestBytes.len)
  for i, b in manifestBytes: bytes[i] = char(b)
  sha256Hex(OperatorPlanDigestTag & "\n" & sha256Hex(bytes) & "\n" &
    addonPlanId & "\n")[0 ..< OperatorPlanDigestHexLen]

proc isPlanDigest*(s: string): bool =
  ## Whether ``s`` is spelled as a plan digest: 32 lower-case hex digits.
  s.len == OperatorPlanDigestHexLen and s.allCharsInSet(HexDigits) and
    s.toLowerAscii() == s

proc operatorDigestRefusal*(given, computed: string): string =
  ## Why `--operator-apply <given>` may not apply the plan whose digest is
  ## ``computed`` ("" when it may).
  when mutated("operator-apply-skips-digest-check"):
    return ""
  if given != computed:
    return "the pending plan's digest is " & computed & ", not the " &
      given & " that was reviewed: the manifest or this host changed " &
      "since `--operator-plan`; review it again"
  ""

proc refusedStep(outcome: AgentOutcome; message: string; exitCode = 2):
    OperatorStep =
  OperatorStep(exitCode: exitCode, outcome: outcome, message: message)

proc planPendingManifest*(cfg: AgentConfig; deps: AgentDeps;
                          plan: AddonPlanHook): OperatorStep =
  ## `--operator-plan`: the manifest a tick would apply next, verified and
  ## gated as the tick does (``selectManifest``, ``gateSelected`` with
  ## nothing written), its sealed section opened but not written, and its
  ## generation planned by ``plan``. Writes nothing.
  let sel = selectManifest(cfg, deps)
  if not sel.found:
    return refusedStep(sel.outcome, "no manifest is pending: " &
      sel.outcome.message, deployAgentExitCode(sel.outcome.kind))
  let gate = gateSelected(cfg, deps, sel.manifest, readOnly = true)
  if not gate.pending:
    return refusedStep(gate.outcome, "no manifest is pending: " &
      gate.outcome.message, deployAgentExitCode(gate.outcome.kind))
  let secrets = acceptSecrets(cfg, sel.manifest, checkOnly = true)
  if not secrets.ok:
    return refusedStep(secrets.outcome, secrets.outcome.message)
  var planned: AddonApplyResult
  var got = false
  let sink = proc(r: AddonApplyResult) {.closure, gcsafe.} =
    {.cast(gcsafe).}:
      planned = r
      got = true
  let m = sel.manifest
  var r: tuple[ok: bool; message: string]
  try:
    r = plan(m, sink)
  except EAddOnUnsupportedBase as e:
    return refusedStep(AgentOutcome(kind: aoUnsupportedBase,
      target: cfg.target, sequence: m.sequence,
      deploymentId: m.deploymentId, message: e.msg,
      errorCode: "unsupported_base"), "the host's base is outside the " &
      "supported matrix: " & e.msg)
  except CatchableError as e:
    r = (false, e.msg)
  if not r.ok or not got:
    return refusedStep(AgentOutcome(kind: aoApplyFailed, target: cfg.target,
      sequence: m.sequence, deploymentId: m.deploymentId,
      message: r.message, errorCode: "apply_failed"),
      "sequence " & $m.sequence & " cannot be planned: " & r.message, 1)
  result = OperatorStep(exitCode: 0, pending: true,
    plan: OperatorPlan(manifest: m, addonPlan: planned,
                       digest: operatorPlanDigest(sel.bytes, planned.planId),
                       envelope: sel.bytes),
    outcome: AgentOutcome(kind: aoWaiting, target: cfg.target,
      sequence: m.sequence, deploymentId: m.deploymentId))

proc applyReviewedPlan*(cfg: AgentConfig; deps: AgentDeps;
                        plan: AddonPlanHook; applyFor: OperatorApplyHookFor;
                        reviewed: string): OperatorStep =
  ## `--operator-apply <reviewed>`: plan the pending manifest again
  ## (``planPendingManifest``), refuse with nothing written when its digest
  ## is not ``reviewed``, and otherwise materialise its secrets and apply
  ## it once through ``applyFor`` -- pinned to the add-on plan reviewed --
  ## recording its sequence as a tick's apply does (``applySelected``).
  if not isPlanDigest(reviewed):
    return refusedStep(AgentOutcome(target: cfg.target),
      "'" & reviewed & "' is not a plan digest (" &
      $OperatorPlanDigestHexLen & " lower-case hex digits, as " &
      "`--operator-plan` prints it)")
  let planned = planPendingManifest(cfg, deps, plan)
  if not planned.pending:
    var r = planned
    r.exitCode = 2
    r.message = planned.message & "; nothing to apply"
    return r
  let why = operatorDigestRefusal(reviewed, planned.plan.digest)
  if why.len > 0:
    var r = refusedStep(planned.outcome, why & "; nothing was written")
    r.plan = planned.plan
    return r
  let m = planned.plan.manifest
  let secrets = acceptSecrets(cfg, m)
  if not secrets.ok:
    var r = refusedStep(secrets.outcome, secrets.outcome.message)
    r.plan = planned.plan
    r.pending = true
    r.attempted = true
    return r
  let outcome = applySelected(cfg, AgentDeps(apply: applyFor(
    planned.plan.addonPlan.planId, planned.plan.digest),
    httpGet: deps.httpGet, nowUnix: deps.nowUnix), m, planned.plan.envelope)
  result = OperatorStep(exitCode: deployAgentExitCode(outcome.kind),
    pending: true, plan: planned.plan, outcome: outcome, attempted: true,
    applied: outcome.kind == aoApplied,
    message: (if outcome.kind == aoApplied:
        "the operator applied the reviewed plan " & planned.plan.digest &
        " of sequence " & $m.sequence & ": " & outcome.message
      else: outcome.message))
  if result.applied:
    result.outcome.message = "operator apply of the reviewed plan " &
      planned.plan.digest & ": " & outcome.message
