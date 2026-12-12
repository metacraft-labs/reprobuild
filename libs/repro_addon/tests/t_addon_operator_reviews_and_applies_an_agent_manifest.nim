## An operator reviews and applies the deploy agent's pending manifest
## (ReproOS Add-On Mode §10.1, *An agent apply never weakens the floor*;
## operator decision Q16, 2026-12-12): `repro deploy-agent --operator-plan`
## and `--operator-apply <plan-digest>`, unit level.
##
## On rpi2 (sequence 21) the agent stopped at ``aoOperatorAction`` and its
## refusal told the operator to run `repro system addon plan`, a command
## that does not exist; nothing could apply a signed manifest with sealed
## secrets once an operator had to. Here:
##
## * the refusal names `repro deploy-agent --operator-plan` and
##   `--operator-apply <plan-digest>`;
## * the plan verifies and gates the manifest as a tick does, opens its
##   sealed section, plans through the add-on hook with ``planOnly``, lists
##   the floor changes and gives a 32-hex digest -- and writes nothing: the
##   agent's and the add-on's state trees are byte for byte as before, no
##   secret is materialised, no agent is registered;
## * an apply with another digest -- a typo, or a host that changed since
##   the review -- is refused with nothing written;
## * the apply with the reviewed digest materialises the secrets, reaches
##   the switch pinned to the reviewed add-on plan and carrying the digest
##   (its agent record keeps it), records the sequence, and the next
##   unattended tick is converged;
## * an operator digest exempts an agent apply from the refusal only with
##   the plan pin (``agentRefusalApplies``).
##
## Falsifying builds (``scripts/run_addon_unit_mutation.sh``):
## ``operator-plan-writes`` (the plan registers the agent: case 2 red),
## ``operator-apply-skips-digest-check`` (a wrong digest applies: case 3
## red), ``operator-apply-unpinned`` (a digest alone exempts: case 6 red).
##
## MOCK JUSTIFICATION. The add-on switch is replaced by a model
## (``AddonApplyFn``) that plans and applies over a counter of host state:
## a real switch needs root, systemd and a bootstrapped host, which the VM
## gate ``e2e_addon_operator_applies_a_refused_agent_manifest`` provides.
## The model's refusal is the production one: ``agentRefusalApplies`` and
## ``agentApplyRefusal`` over the plan it reports. Everything else is
## production code on the real filesystem: the signed manifests, sealed
## secrets, the agent's selection and gates, its sequence floor, the add-on
## hook and the operator module.

import std/[algorithm, os, strutils, tempfiles, unittest]

import repro_deploy_agent
import repro_deploy_agent/secrets as agentSecrets
import repro_peer_cache/auth as peerAuth
import repro_addon/addon_apply
import repro_addon/agent_record
import repro_addon/agent_switch
import repro_addon/operator_apply

const
  Target = "rpi2"
  Profile = "fs.systemFile {\n  path = \"/etc/repro/op-q16\"\n" &
    "  content = \"q16\"\n}\n"

type HostModel = ref object
  ## The switch, modelled: the host's state is ``observed`` (what a plan id
  ## covers), every call is kept, and an apply commits a generation.
  observed: int
  calls: seq[AddonApplyOptions]
  generations: int

proc planIdOf(h: HostModel; o: AddonApplyOptions): string =
  planIdOf(@["user\t" & o.userProfileText, "host\t" & $h.observed])

proc switchModel(h: HostModel): AddonApplyFn =
  result = proc(o: AddonApplyOptions): AddonApplyResult {.closure, gcsafe.} =
    {.cast(gcsafe).}:
      h.calls.add(o)
      # The confinement changes rpi2's sequence 21 planned: running units
      # moving from no floor to floor version 5, and a waived unit.
      result.floorIntroduced = @["dnsmasq.service (no floor -> floor " &
        "version 5)", "searxng.service (no floor -> floor version 5)"]
      result.floorWeakened = @["netconsole-probe.service (whole floor " &
        "waived; systemd-journal)"]
      result.floorExceptions = @["netconsole-probe.service: serviceFloor: " &
        "systemd-journal"]
      result.planId = h.planIdOf(o)
      if o.planOnly: return
      if o.planId.len > 0 and o.planId != result.planId:
        raise newException(AddonApplyError, "the plan is stale")
      if agentRefusalApplies(o, "apply", false):
        let why = agentApplyRefusal(result)
        if why.len > 0: raise newException(AddonNeedsOperator, why)
      inc h.generations
      result.generationId = "gen-" & $h.generations

proc noUnits(unit: string): seq[string] {.gcsafe.} = @[]

proc tree(dir: string): seq[string] =
  ## Every file under ``dir`` with its bytes: what "writes nothing" means.
  if not dirExists(dir): return
  for f in walkDirRec(dir, yieldFilter = {pcFile, pcLinkToFile, pcDir}):
    result.add(f.relativePath(dir) & "\t" &
      (if fileExists(f): readFile(f) else: "<dir>"))
  result.sort()

type Bed = object
  tmp, agentState, addonState, secretsDir, keyPath: string
  signer: peerAuth.PeerKeypair
  host: HostModel
  cfg: AgentConfig

proc newBed(sequence: uint64): Bed =
  result.tmp = createTempDir("addon-op-q16-", "")
  result.agentState = result.tmp / "agent"
  result.addonState = result.tmp / "system"
  result.secretsDir = result.tmp / "agent" / "secrets"
  result.keyPath = result.tmp / "recipient.key"
  result.signer = peerAuth.generateKeypair()
  result.host = HostModel()
  createDir(result.addonState)
  let key = ensureRecipientKeyFile(result.keyPath)
  var m = DeployManifest(target: Target, sequence: sequence,
    deploymentId: "hms-" & $sequence, profileText: Profile)
  m.hasSecrets = true
  m.secrets = sealSecrets(key.publicKey, Target, @[SecretFile(
    path: "searxng.env", mode: 0o600, content: cast[seq[byte]]("k=v\n"))],
    RevokedRecipientKeys())
  signManifest(result.signer, m)
  let enc = encodeManifest(m)
  var bytes = newString(enc.len)
  for i, b in enc: bytes[i] = char(b)
  writeFile(result.tmp / "m.rdm", bytes)
  result.cfg = AgentConfig(target: Target, sources: @[result.tmp / "m.rdm"],
    anchors: anchorsFromKeypairs(@[result.signer.publicKey]),
    stateDir: result.agentState, secretsKeyPath: result.keyPath,
    secretsDir: result.secretsDir)

proc planHook(b: Bed): AddonPlanHook =
  let (addonState, agentState, host) = (b.addonState, b.agentState, b.host)
  result = proc(m: DeployManifest; sink: proc(r: AddonApplyResult)
                {.closure, gcsafe.}): tuple[ok: bool; message: string]
                {.closure, gcsafe.} =
    {.cast(gcsafe).}:
      addonAgentApplyHook(addonState, "rpi2", agentStateDir = agentState,
        apply = switchModel(host), unitNames = noUnits,
        planOnly = true,
        planSink = sink)(m)

proc applyFor(b: Bed): OperatorApplyHookFor =
  let (addonState, agentState, host) = (b.addonState, b.agentState, b.host)
  result = proc(addonPlanId, digest: string): ApplyHook {.closure, gcsafe.} =
    {.cast(gcsafe).}:
      addonAgentApplyHook(addonState, "rpi2", agentStateDir = agentState,
        apply = switchModel(host), unitNames = noUnits,
        operatorPlanId = addonPlanId, operatorPlanDigest = digest)

proc tickDeps(b: Bed): AgentDeps =
  AgentDeps(apply: addonAgentApplyHook(b.addonState, "rpi2",
    agentStateDir = b.agentState, apply = switchModel(b.host),
    unitNames = noUnits))

proc snapshot(b: Bed): seq[string] = tree(b.tmp)

suite "an operator reviews and applies the agent's pending manifest (Q16)":
  test "1. the unattended tick refuses and names the operator's two commands":
    let b = newBed(21)
    defer: removeDir(b.tmp)
    let o = runAgentTick(b.cfg, tickDeps(b))
    check o.kind == aoOperatorAction
    check deployAgentExitCode(o.kind) == 2
    check "repro deploy-agent --operator-plan" in o.message
    check "repro deploy-agent --operator-apply <plan-digest>" in o.message
    check "system addon plan" notin o.message
    check readLastAppliedSequence(b.cfg) == 0'u64

  test "2. --operator-plan lists the floor changes, gives a digest and writes nothing":
    let b = newBed(21)
    defer: removeDir(b.tmp)
    let before = b.snapshot()
    check before.len > 0                       # vacuity: the bed has files
    let step = planPendingManifest(b.cfg, AgentDeps(), b.planHook())
    check step.pending and step.exitCode == 0
    check isPlanDigest(step.plan.digest)
    check step.plan.manifest.sequence == 21'u64
    check step.plan.addonPlan.floorIntroduced.len == 2
    check step.plan.addonPlan.floorWeakened.len == 1
    check step.plan.addonPlan.floorExceptions.len == 1
    check b.host.calls.len == 1 and b.host.calls[0].planOnly
    check b.host.calls[0].operatorPlan == ""
    check b.snapshot() == before               # nothing written
    check not dirExists(b.secretsDir)
    check registeredAgentStates(b.addonState).len == 0
    # The same host and manifest plan to the same digest.
    check planPendingManifest(b.cfg, AgentDeps(), b.planHook()).plan.digest ==
      step.plan.digest

  test "3. --operator-apply with another digest is refused and writes nothing":
    let b = newBed(21)
    defer: removeDir(b.tmp)
    let reviewed = planPendingManifest(b.cfg, AgentDeps(), b.planHook())
    let before = b.snapshot()
    var wrong = reviewed.plan.digest
    wrong[0] = (if wrong[0] == '0': '1' else: '0')
    let r = applyReviewedPlan(b.cfg, AgentDeps(), b.planHook(), b.applyFor(),
                              wrong)
    check r.exitCode == 2 and not r.attempted and not r.applied
    check "not the " & wrong in r.message
    check b.snapshot() == before
    check b.host.generations == 0
    # The host changed since the review: the reviewed digest no longer
    # applies either.
    inc b.host.observed
    let stale = applyReviewedPlan(b.cfg, AgentDeps(), b.planHook(),
                                  b.applyFor(), reviewed.plan.digest)
    check stale.exitCode == 2 and not stale.attempted
    check b.snapshot() == before
    check b.host.generations == 0
    for bad in ["", "XYZ", repeat('A', 32), repeat('0', 31)]:
      let m = applyReviewedPlan(b.cfg, AgentDeps(), b.planHook(),
                                b.applyFor(), bad)
      check m.exitCode == 2 and not m.attempted
    check b.snapshot() == before

  test "4. --operator-apply with the reviewed digest applies once and records the sequence":
    let b = newBed(21)
    defer: removeDir(b.tmp)
    let reviewed = planPendingManifest(b.cfg, AgentDeps(), b.planHook())
    let r = applyReviewedPlan(b.cfg, AgentDeps(), b.planHook(), b.applyFor(),
                              reviewed.plan.digest)
    check r.applied and r.attempted and r.exitCode == 0
    check r.outcome.kind == aoApplied
    check reviewed.plan.digest in r.outcome.message
    check b.host.generations == 1
    let applied = b.host.calls[^1]
    check not applied.planOnly
    check applied.planId == reviewed.plan.addonPlan.planId
    check applied.operatorPlan == reviewed.plan.digest
    check applied.agentRecord.operatorPlan == reviewed.plan.digest
    check applied.agentSequence == 21'u64
    check readLastAppliedSequence(b.cfg) == 21'u64
    check readFile(b.secretsDir / "searxng.env") == "k=v\n"
    check registeredAgentStates(b.addonState) == @[b.agentState]
    # The next unattended tick is converged, and applies nothing.
    let next = runAgentTick(b.cfg, tickDeps(b))
    check next.kind == aoConverged
    check deployAgentExitCode(next.kind) == 0
    check b.host.generations == 1
    # Nothing is pending any more: neither a plan nor an apply.
    let again = planPendingManifest(b.cfg, AgentDeps(), b.planHook())
    check not again.pending and again.exitCode == 0
    let twice = applyReviewedPlan(b.cfg, AgentDeps(), b.planHook(),
                                  b.applyFor(), reviewed.plan.digest)
    check twice.exitCode == 2 and not twice.attempted
    check b.host.generations == 1

  test "5. a manifest the agent rejects is not planned":
    let b = newBed(21)
    defer: removeDir(b.tmp)
    var cfg = b.cfg
    cfg.anchors = anchorsFromKeypairs(@[peerAuth.generateKeypair().publicKey])
    let p = planPendingManifest(cfg, AgentDeps(), b.planHook())
    check not p.pending and p.exitCode == 2
    check p.outcome.kind == aoRejected
    check b.host.calls.len == 0
    # Its sealed section must open: a wrong recipient key refuses the plan.
    var noKey = b.cfg
    noKey.secretsKeyPath = b.tmp / "other.key"
    discard ensureRecipientKeyFile(noKey.secretsKeyPath)
    let s = planPendingManifest(noKey, AgentDeps(), b.planHook())
    check not s.pending and s.outcome.kind == aoSecretsFailed
    check b.host.calls.len == 0

  test "6. an operator digest exempts an agent apply only with the reviewed plan's pin":
    let agent = AddonApplyOptions(agentSequence: 21)
    check agentRefusalApplies(agent, "apply", false)
    check agentRefusalApplies(AddonApplyOptions(agentSequence: 21,
      operatorPlan: repeat('a', 32)), "apply", false)
    check agentRefusalApplies(AddonApplyOptions(agentSequence: 21,
      planId: repeat('b', 32)), "apply", false)
    check not agentRefusalApplies(AddonApplyOptions(agentSequence: 21,
      operatorPlan: repeat('a', 32), planId: repeat('b', 32)), "apply", false)
    check not agentRefusalApplies(AddonApplyOptions(), "apply", false)
    check not agentRefusalApplies(agent, "revert", false)
    check not agentRefusalApplies(agent, "apply", true)

  test "7. the agent record keeps the reviewed plan's digest":
    let r = AgentRecord(deploymentId: "hms-21", sequence: 21,
                        operatorPlan: repeat('c', 32))
    check "operator-plan\t" & repeat('c', 32) in render(r)
    check parseAgentRecord(render(r)) == r
    check "operator-plan" notin render(AgentRecord(deploymentId: "d",
                                                   sequence: 1))
