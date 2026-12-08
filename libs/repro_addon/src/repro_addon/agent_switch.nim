## The deploy agent on an add-on host (ReproOS Add-On Mode §9, §7.4, §7.5,
## §9.3): every agent apply goes through the add-on switch, so it takes the
## host lock, writes the pending marker, is ledgered, is retained as an
## add-on generation that records its ``deploymentId`` and sequence, and can
## be rolled back with `repro system rollback`. Both agent entry points use
## this module: the full engine's `repro deploy-agent` (which compiles a Nim
## profile first and keeps its legacy `--secrets-dir`) and the static
## binary's `repro system addon agent-tick` (canonical text, add-on secrets).
##
## Migration. A host whose agent applied before this existed (rpi2: plain
## `repro infra apply` generations in the agent's own state directory, and
## only generation 0 in the add-on's) is taken over by one switch of the
## profile the agent last applied, read from its current generation. Every
## object that profile declares is on the host already, byte for byte, so
## the switch adopts each one without writing it and restarts nothing (spec
## §9 "Migration"); generation-0 objects the profile declares (rpi2's
## caches.conf and deploy-signer anchors) are superseded the same way. The
## next apply then diffs the new manifest against that generation like any
## other. `planLegacyMigration` is the same switch with nothing written.

import std/[json, os, strutils]

import repro_deploy_agent
import repro_deploy_agent/agent_mutations
import repro_deploy_agent/apply_hook
import repro_infra
import repro_infra/addon_diagnostics
import repro_profile
from repro_dsl_stdlib/packages/apt_closure import AptDebFetcher

import ./addon_apply
import ./agent_checks
import ./agent_record
import ./attestation
import ./mutations
import ./fingerprint
import ./handback_reannotate
import ./prebootstrap_handback
import ./static_tree
from ./generation0 import StoreRoot

type
  ManifestCompiler* = proc(m: DeployManifest):
      tuple[ok: bool; canonical, actionsJson, revision, error: string]
      {.closure, gcsafe.}
    ## Compiles a manifest's source profile somewhere other than this
    ## process (``verified_compile.unprivilegedCompile``) and returns what
    ## it emitted, untrusted.
  AddonApplyFn* = proc(o: AddonApplyOptions): AddonApplyResult {.closure,
                                                               gcsafe.}
    ## `runAddonApply` in production; a test records the options.
  OutputsInstaller* = proc(m: DeployManifest;
                           actions: seq[ProfileBuildAction]): string
      {.closure, gcsafe.}
    ## Puts the build actions' outputs an unprivileged fetch staged into
    ## the store, each verified against its pinned closure digest first
    ## (``engine_split.stagedInstaller``); "" or why not. With one, the
    ## switch builds and substitutes nothing itself.

proc hostAddonStateDir*(pointer = AddonStateDirPointer): string =
  ## The add-on's state directory on this host: the one bootstrap recorded,
  ## else the default.
  let recorded = readAddonStateDirPointer(pointer)
  if recorded.len > 0: recorded else: DefaultStateDir

proc hostAddonStateDirChecked*(pointer = AddonStateDirPointer; owner = 0):
    tuple[dir, untrusted: string] =
  ## ``hostAddonStateDir`` with the reason the recorded pointer is not
  ## trusted (``untrusted``; "" when it is trusted or there is none). A
  ## pointer that exists is bootstrap's mark that this is an add-on host;
  ## one that is not trusted (owned by another user, writable by group or
  ## others, a symbolic link) must not silently turn into "no add-on here".
  let r = readAddonStateDirPointerChecked(pointer, owner)
  result.untrusted = r.why
  result.dir = if r.dir.len > 0: r.dir else: DefaultStateDir

type EngineAgentRoute* = enum
  ## How the full engine's `repro deploy-agent` applies on this host.
  earPlainApply      ## not an add-on host: the ordinary `repro infra apply`
  earAddonSwitch     ## an add-on host: through the add-on switch, held to
                     ## every A8 rule (spec §9, §9.1; owner decision B3)
  earRefuseSharedState
    ## an add-on host whose agent was given the add-on's own state
    ## directory as its ``--state-dir``: refused, nothing applied
  earRefuseUntrustedPointer
    ## the add-on's state-directory pointer exists but is not trusted:
    ## refused, nothing applied -- it cannot say where the add-on's state
    ## is, and it says this host is an add-on host

proc samePath(a, b: string): bool =
  ## Whether ``a`` and ``b`` name one directory: the same file when both
  ## exist (a symbolic link or a bind mount spelling it twice), else the
  ## same normalised absolute path.
  try:
    if dirExists(a) and dirExists(b):
      return sameFile(a, b)
  except OSError:
    discard
  normalizedPath(absolutePath(a)) == normalizedPath(absolutePath(b))

proc engineAgentRoute*(addonState, agentStateDir: string;
                       pointerUntrusted = ""): EngineAgentRoute =
  ## The route of one engine agent tick (spec §9, decision 29). On an
  ## add-on host every agent apply is an A8 apply. An agent whose own
  ## state directory IS the add-on's has no separate state to keep its
  ## sequence floor, quarantine and pause in, and its records would land
  ## among the switch's; it used to fall through to the plain apply hook --
  ## no attestation block, a compile in this root process, no
  ## management-path, prefix or pin check -- so it is refused instead, and
  ## never routed around the A8 rules.
  ##
  ## ``pointerUntrusted`` is why bootstrap's state-directory pointer was not
  ## trusted (``hostAddonStateDirChecked``). A pointer exists only on an
  ## add-on host; an untrusted one used to read as "no pointer", so the
  ## default directory was probed, found empty, and the tick took the plain
  ## apply. It is refused instead: an A8 apply or none (decision 29).
  if pointerUntrusted.len > 0:
    when not agentMutated("engine-agent-ignores-untrusted-pointer"):
      return earRefuseUntrustedPointer
  if not isAddonHost(addonState):
    return earPlainApply
  if samePath(addonState, agentStateDir):
    when agentMutated("engine-agent-shares-addon-state"):
      return earPlainApply
    else:
      return earRefuseSharedState
  earAddonSwitch

proc agentRecordOf*(m: DeployManifest): AgentRecord =
  ## What the generation an apply of ``m`` commits records of it, including
  ## the producer-side digests its generation attestation names (spec
  ## §10.5).
  AgentRecord(deploymentId: m.deploymentId, sequence: m.sequence,
    profileDigest: manifestProfileDigestOf(m),
    closuresDigest: closureDigestsDigest(m.closureDigests))

proc defaultAddonApply(): AddonApplyFn =
  result = proc(o: AddonApplyOptions): AddonApplyResult {.closure, gcsafe.} =
    {.cast(gcsafe).}:
      runAddonApply(o)

proc addonAgentApplyHook*(stateDir, hostIdentity: string;
                          agentStateDir = "";
                          compiler: ManifestCompiler = nil;
                          dispatcher: BuildActionDispatcher = nil;
                          apply: AddonApplyFn = nil;
                          driftSink: proc(d: string) {.closure, gcsafe.} = nil;
                          unitNames: UnitNamesResolver = systemdUnitNames;
                          legacySecretsDir = "";
                          storeRoot = StoreRoot;
                          planOnly = false;
                          planSink: proc(r: AddonApplyResult) {.closure,
                            gcsafe.} = nil;
                          operatorPlanId = "";
                          operatorPlanDigest = "";
                          installOutputs: OutputsInstaller = nil;
                          aptFetch: AptDebFetcher = nil):
    ApplyHook =
  ## The agent's apply on an add-on host: the manifest's profile through
  ## the add-on switch into ``stateDir``, recording the manifest's
  ## deployment and sequence. An unsupported base is raised through, as the
  ## agent expects (``aoUnsupportedBase``); every other failure is
  ## ``ok = false``. ``agentStateDir`` (the agent's own state) is
  ## registered with the add-on, so an operator rollback pauses this agent
  ## (§9.3).
  ##
  ## The full engine's agent makes every check the add-on agent's apply
  ## unit makes (A8, owner decision B3): a source profile is compiled by
  ## ``compiler`` -- never in this (root) process -- and applied only when
  ## the compile reproduces the signed pin; the compiled profile may not
  ## widen the managed prefixes; no profile may touch the management path;
  ## and every build action is bound to the closure digest the manifest
  ## pins and may materialise its outputs only in a canonical store prefix
  ## under ``storeRoot`` (``stagedCwdRefusal``, spec §9.1): its ``cwd`` is
  ## the compiler's word, and the dispatcher builds there as root.
  ## Freshness, the sequence floor, quarantine and the pause are the tick's
  ## (``requireAttestations``).
  ##
  ## ``legacySecretsDir`` is the full engine's `--secrets-dir`: registered
  ## with the add-on, a hand-written `LoadCredential=` from under it is the
  ## legacy delivery §10.3 accepts.
  ##
  ## ``planOnly``: an operator's review of the manifest (`repro
  ## deploy-agent --operator-plan`, spec §10.1). Every check above is
  ## made, and the switch only plans (``AddonApplyOptions.planOnly``):
  ## nothing is registered, memoised or written, and ``planSink`` receives
  ## the plan. ``operatorPlanId`` and ``operatorPlanDigest``: the
  ## operator's apply of the plan it reviewed (`--operator-apply`): the
  ## switch is pinned to that add-on plan (``planId``) and carries the
  ## reviewed plan's digest (``operatorPlan``), which the generation's
  ## agent record keeps.
  ##
  ## ``installOutputs`` and ``aptFetch`` are the root half's sources when
  ## an unprivileged fetch staged the outputs and the archives (spec §9.1,
  ## decision 199): the outputs are verified and installed before the
  ## switch, which then neither builds nor substitutes (no dispatcher, no
  ## actions) and takes each ``.deb`` from the staged copy, never the
  ## network.
  let run = if apply != nil: apply else: defaultAddonApply()
  result = proc(m: DeployManifest): tuple[ok: bool; message: string] {.gcsafe.} =
    {.cast(gcsafe).}:
      var text = m.profileText
      var resolved: seq[ProfileBuildAction]
      let source = not isCanonicalProfileText(m.profileText)
      when not agentMutated("engine-agent-skips-a8"):
        if source:
          if compiler == nil:
            return (false, "the manifest's profile is source and this " &
              "agent has no unprivileged compiler; nothing was written")
          # A source profile no pin can vouch for is refused before it is
          # compiled (``compiledProfilePrecheck``).
          let early = compiledProfilePrecheck(m)
          if early.len > 0:
            if not planOnly: recordCompiledProfileRefusal(m, early)
            return (false, early)
          # A compile this engine already refused for this very pin is not
          # run again on the next tick.
          let memo = memoisedCompileRefusal(stateDir, m)
          if memo.len > 0:
            return (false, memo & " (decided by an earlier tick for this " &
              "sequence; not compiled again)")
          let c = compiler(m)
          if not c.ok:
            return (false, "the profile did not compile: " & c.error)
          let pin = compiledProfileCheck(m, c.canonical, c.actionsJson,
                                         c.revision)
          if pin.len > 0:
            if not planOnly:
              recordCompiledProfileRefusal(m, pin)
              memoiseCompileRefusal(stateDir, m, pin)
            return (false, pin)
          text = c.canonical
          if c.actionsJson.len > 0:
            resolved = to(parseJson(c.actionsJson), seq[ProfileBuildAction])
        var prof: SystemProfile
        try: prof = parseAddOnUserProfile(text)
        except CatchableError as e:
          return (false, "the profile does not parse: " & e.msg)
        let refusal = agentProfileRefusal(m, prof, source, stateDir, unitNames)
        if refusal.len > 0:
          return (false, refusal)
      else:
        if source and compiler != nil:
          let c = compiler(m)
          if not c.ok: return (false, "the profile did not compile: " & c.error)
          text = c.canonical
          if c.actionsJson.len > 0:
            resolved = to(parseJson(c.actionsJson), seq[ProfileBuildAction])
      # A producer's explicit action set wins, as in the plain hook.
      var actions = if m.buildActions.len > 0: m.buildActions else: resolved
      when not agentMutated("engine-agent-skips-a8"):
        let pinned = pinActionsToClosureDigests(m, actions)
        if pinned.refusal.len > 0:
          return (false, "closure digests: " & pinned.refusal &
            "; nothing was written")
        actions = pinned.actions
        for a in actions:
          let bad = stagedCwdRefusal(a.cwd, storeRoot)
          if bad.len > 0:
            return (false, "build action " & a.id & " may not materialise " &
              "there: " & bad & "; nothing was written")
      if installOutputs != nil:
        let why = installOutputs(m, actions)
        if why.len > 0:
          return (false, why)
      try:
        var writes = not planOnly
        when mutated("operator-plan-writes"):
          # Falsifying build: the operator's plan registers the agent with
          # the add-on as an apply does.
          writes = true
        if writes and agentStateDir.len > 0:
          registerAgentState(stateDir, agentStateDir)
        if writes and legacySecretsDir.len > 0:
          registerLegacySecretsDir(stateDir, legacySecretsDir)
        var record = agentRecordOf(m)
        record.operatorPlan = operatorPlanDigest
        let staged = installOutputs != nil
        let r = run(AddonApplyOptions(stateDir: stateDir,
          hostIdentity: hostIdentity, userProfileText: text,
          buildActions: (if staged: @[] else: actions),
          buildActionDispatcher: (if staged: nil else: dispatcher),
          aptFetch: aptFetch,
          agentRecord: record, agentSequence: m.sequence,
          rollbackFloor: m.rollbackFloor, planOnly: planOnly,
          planId: operatorPlanId, operatorPlan: operatorPlanDigest,
          legacySecretsDirs: (if legacySecretsDir.len > 0: @[legacySecretsDir]
                              else: @[])))
        if planOnly:
          if planSink != nil: planSink(r)
          return (true, "planned add-on plan " & r.planId)
        if driftSink != nil:
          for d in r.drift: driftSink("apply drift " & d)
        # Below the signed rollback floor a failure keeps the generation
        # (§7.5, A8): the agent reports it, as the apply unit's hook does.
        if r.failedAtFloor.len > 0:
          raise newException(EApplyFailedAtFloor, r.failedAtFloor.join("; "))
        return (true, "add-on generation " & r.generationId &
          (if r.drift.len > 0: "; " & $r.drift.len & " object(s) left as " &
             "actionable drift" else: ""))
      except EAddOnUnsupportedBase, EApplyFailedAtFloor:
        raise
      except AddonNeedsOperator as e:
        # Refused for an operator to act (§10.1): not retried.
        raise newException(EApplyNeedsOperator, e.msg)
      except AddonRolledBack as e:
        # Attempted, failed its confirmation, reverted (§7.5): the agent's
        # quarantine outcome, as in the apply unit's hook.
        raise newException(EApplyRolledBack, e.msg)
      except AddonFailedAtFloor as e:
        # Failed after its flip, not committed, and kept from reverting by
        # the floor (§7.5, A8): the same outcome as a committed failure.
        raise newException(EApplyFailedAtFloor, e.msg)
      except CatchableError as e:
        return (false, e.msg)

# ---------------------------------------------------------------------------
# Migration from an agent that applied outside the switch.
# ---------------------------------------------------------------------------

proc legacyAgentGeneration*(legacyStateDir: string): string =
  ## The agent's own current generation, "" when it has none.
  try: readCurrentGenerationId(legacyStateDir)
  except CatchableError: ""

proc needsLegacyMigration*(stateDir, legacyStateDir: string): bool =
  ## The add-on store has never received an agent apply, and the agent's
  ## own state directory holds a generation it applied outside the switch.
  legacyStateDir.len > 0 and
    absolutePath(legacyStateDir) != absolutePath(stateDir) and
    isAddonHost(stateDir) and not anyAgentGeneration(stateDir) and
    legacyAgentGeneration(legacyStateDir).len > 0

proc legacyLastDeployment(legacyStateDir, target: string):
    tuple[sequence: uint64; deploymentId: string] =
  ## The last sequence the legacy agent applied and its deployment id, from
  ## its own records (``<target>.seq`` and the last tick's status).
  ##
  ## Only called for an agent with a generation of its own, which it
  ## recorded its floor for when it applied it: an absent floor there was
  ## LOST, not "nothing applied" (spec §9.1, threat model G58), and the
  ## migration would record sequence 0 for that generation. It is refused
  ## instead; the agent's tick refuses the same floor first, and the floor
  ## is re-established (``repro system addon floor-recover``) before the
  ## migration runs.
  let cfg = AgentConfig(target: target, stateDir: legacyStateDir,
                        floorRequired: true)
  if floorMissing(cfg):
    raise newException(AddonApplyError, "the legacy agent applied " &
      "generation " & legacyAgentGeneration(legacyStateDir) & " but its " &
      "sequence floor " & sequenceStatePath(cfg) & " is missing: it was " &
      "lost, and the migration would record sequence 0; re-establish it " &
      "with `repro system addon floor-recover --state-dir " & legacyStateDir &
      "` first")
  # A floor that is there and does not read (empty, corrupt, a link) is not
  # "sequence 0" either: the migration is refused, as the tick refuses it.
  try: result.sequence = readLastAppliedSequence(cfg)
  except CatchableError as e:
    raise newException(AddonApplyError, "the legacy agent's sequence " &
      "floor does not read, and the migration would record sequence 0: " &
      e.msg)
  try:
    let j = parseJson(readFile(tickStatusPath(legacyStateDir, target)))
    if j.hasKey("deploymentId") and j.hasKey("sequence") and
        j["sequence"].getBiggestInt() == result.sequence.BiggestInt:
      result.deploymentId = j["deploymentId"].getStr()
  except CatchableError:
    discard

proc migrationOptions(stateDir, legacyStateDir, target,
                      hostIdentity: string;
                      legacySecretsDir = ""): AddonApplyOptions =
  ## The switch a migration runs: the profile the legacy agent's current
  ## generation applied, recorded as that agent's last deployment.
  let gen = legacyAgentGeneration(legacyStateDir)
  if gen.len == 0:
    raise newException(AddonApplyError, legacyStateDir & " holds no " &
      "current agent generation: nothing to migrate")
  # §13 decision 203: the switch checks every object it adopts against
  # generation 0's pre-bootstrap fingerprint, so it needs one that really
  # is pre-bootstrap. Refused before anything is written otherwise.
  let fpPath = preBootstrapFingerprintPath(stateDir)
  if not fileExists(fpPath):
    raise newException(AddonApplyError, "the migration needs generation " &
      "0's pre-bootstrap fingerprint at " & fpPath & " (copy it there " &
      "from the preflight evidence: `repro system addon fingerprint` " &
      "taken before bootstrap) so that a hand-back deletes what the " &
      "legacy agent created (spec §9, decision 203); nothing was written")
  let fpText = readFile(fpPath)
  let why = try:
      preBootstrapMismatch(parseFingerprint(fpText),
                           generation0LedgerOf(stateDir))
    except CatchableError as e: e.msg
  if why.len > 0:
    raise newException(AddonApplyError, fpPath & " is not generation 0's " &
      "pre-bootstrap fingerprint: " & why & "; nothing was written")
  let env = readGenerationEnvelope(pointerPath(legacyStateDir, gen))
  let last = legacyLastDeployment(legacyStateDir, target)
  AddonApplyOptions(stateDir: stateDir, hostIdentity: hostIdentity,
    preBootstrapBase: fpText,
    userProfileText: env.profileText,
    agentSequence: last.sequence,
    agentRecord: AgentRecord(deploymentId: last.deploymentId,
      sequence: last.sequence, migratedFrom: gen),
    legacySecretsDirs: (if legacySecretsDir.len > 0: @[legacySecretsDir]
                        else: @[]))

proc migrateLegacyAgentState*(stateDir, legacyStateDir, target,
                              hostIdentity: string;
                              apply: AddonApplyFn = nil;
                              legacySecretsDir = ""): AddonApplyResult =
  ## Commit the profile the legacy agent last applied as an add-on
  ## generation. The objects are the agent's own writes, unchanged since, so
  ## the switch adopts them as they are (spec §4.3, "present, unowned,
  ## identical"): nothing is written and no unit is restarted. An object
  ## that differs refuses the switch with nothing written, and the migration
  ## is retried by the next tick.
  let run = if apply != nil: apply else: defaultAddonApply()
  # The options first: their refusals (no legacy generation, no or a
  # post-bootstrap pre-bootstrap fingerprint) leave nothing written, the
  # registry included.
  let o = migrationOptions(stateDir, legacyStateDir, target, hostIdentity,
                           legacySecretsDir)
  if legacySecretsDir.len > 0:
    registerLegacySecretsDir(stateDir, legacySecretsDir)
  run(o)

proc planLegacyMigration*(stateDir, legacyStateDir, target,
                          hostIdentity: string;
                          apply: AddonApplyFn = nil;
                          legacySecretsDir = "";
                          probeArchives = false): AddonApplyResult =
  ## What the migration would do, decided and reported with nothing written
  ## (``planOnly``): every object it would adopt, write or refuse, and the
  ## service transitions. ``stateDir`` and ``legacyStateDir`` may be copies
  ## of the host's (`repro system addon migration-plan`). With
  ## ``probeArchives`` every closure archive step 1 would fetch is asked
  ## for (an HTTP ``HEAD``) and one not served is a refusal.
  let run = if apply != nil: apply else: defaultAddonApply()
  # Nothing is registered: a plan writes nothing, the directory is this
  # apply's only.
  var o = migrationOptions(stateDir, legacyStateDir, target, hostIdentity,
                           legacySecretsDir)
  o.planOnly = true
  o.probeArchives = probeArchives
  run(o)
