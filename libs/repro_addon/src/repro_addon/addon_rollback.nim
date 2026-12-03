## ``repro system rollback`` on an add-on host (ReproOS Add-On Mode §7.5).
##
## A rollback re-applies a retained generation through the same switch as
## any apply (§7.2): the generation's own copies of the profiles it
## applied (``generations/<id>/addon-{own,user}.profile``) are applied as
## a new generation, with the system-scope conservatism every add-on apply
## already has -- an object that changed out of band is drift and refuses
## the rollback unless ``--reconcile-drift`` is given. Because it is an
## ordinary switch, a rollback is itself crash-consistent, confirmed by
## the target's health checks, and reverted if it cannot complete.
##
## The rollback floor of §7.5 (a signed manifest naming the oldest
## generation an automatic revert may return to) belongs to the deploy
## agent's manifest format and is not part of this operator command.
##
## **The agents are paused before the commit** (§9.3, milestone A18). The
## deploy agent only moves forward, so a rollback pauses every agent of the
## host (``agent_record.agentStatesToPause``). Under the host apply lock --
## the lock every agent apply also takes -- each agent's marker is written
## durably before the rollback's switch runs, so no kill, power cut or agent
## tick can find the host rolled back with an agent unpaused. The markers
## are taken back only when the switch fails without committing
## (``rollbackCommitted``). Two points are a test seam (``seams.nim``, the
## VM gate ``e2e_addon_rollback_pauses_before_commit``) and a crash point
## (``record_dir.crashPointHook``, the unit tests):
##
## - ``between-pause-markers``: after each marker but the last;
## - ``after-commit``: the rollback's generation is committed, its switch
##   finished, and nothing after it has run yet.
##
## Falsifying mutation ``rollback-pauses-after-commit``: the markers are
## written after ``after-commit`` (the order before A18), so a kill there
## leaves every agent unpaused on the rolled-back host.

import std/[os, strutils]

import repro_core/host_apply_lock
import repro_infra

import ./addon_apply
import ./agent_record
import ./collision
import ./evidence
import ./mutations
import ./record_dir
import ./seams
import ./static_tree

type
  AddonRollbackOptions* = object
    stateDir*: string
    hostIdentity*: string
    target*: string            ## "" = the generation before `current`
    reconcileDrift*: bool
    acceptBooting*: bool       ## ``--accept-booting`` (§13 decision 201)
    driver*: CollisionDriver
    alsoPause*: seq[string]
      ## Agent state directories to pause besides the registered and
      ## well-known ones: the configured A8 agent's before its first apply
      ## has created or registered its state (``AgentStateDir`` when
      ## ``AgentConfPath`` exists; the CLI passes it).

  AddonRollbackResult* = object
    fromGeneration*: string
    toGeneration*: string
    apply*: AddonApplyResult
    pausedAgents*: seq[string]
      ## The agent state directories this rollback paused (§9.3).

proc previousCommittedGeneration*(stateDir: string): string =
  ## The generation `current` was switched from, as its envelope records.
  let current = readCurrentGenerationId(stateDir)
  if current.len == 0: return ""
  try:
    readGenerationEnvelope(pointerPath(stateDir, current)).previousGenerationId
  except CatchableError:
    ""

proc rollbackPoint(stateDir, point: string) =
  ## A point a rollback may be stopped (seam build) or killed (unit test) at.
  seamPause(stateDir, point)
  if crashPointHook != nil: crashPointHook(point)

proc rollbackCommitted*(stateDir, fromGeneration: string;
                        e: ref CatchableError): bool =
  ## Whether a rollback whose switch raised ``e`` may have committed its
  ## generation, which decides whether its pause markers stay (§9.3: they
  ## are removed "only when the rollback fails without committing"). False
  ## only when it certainly did not:
  ##
  ## - a pending marker is left (an interrupted switch, a failed revert, a
  ##   failure held by a floor): a recovery may still finish it forward, so
  ##   the agents stay paused -- the safe direction;
  ## - ``AddonRolledBack``: the switch failed its confirmation and was
  ##   reverted. `current` names the revert's new generation, which re-applies
  ##   ``fromGeneration``'s profiles; the rollback's own generation never
  ##   committed;
  ## - otherwise `current` still names ``fromGeneration``: nothing committed.
  ##   Any other `current` (or one that cannot be read) is a commit.
  if hasPendingMarker(stateDir): return true
  if e of AddonRolledBack: return false
  try:
    readCurrentGenerationId(stateDir) != fromGeneration
  except CatchableError:
    true

proc pauseAroundCommit*(stateDir, fromGeneration: string;
                        dirs: openArray[string]; generation, operator: string;
                        commit: proc ()): seq[string] =
  ## Run ``commit`` (the rollback's switch) with every agent in ``dirs``
  ## paused on ``generation`` before it, and take the pauses back when it
  ## raises without having committed (``rollbackCommitted``). Returns the
  ## directories paused. The caller holds the host apply lock.
  var paused: seq[PausedAgent]
  let between = proc (point: string) = rollbackPoint(stateDir, point)
  when not mutated("rollback-pauses-after-commit"):
    paused = pauseAgentsDurably(dirs, generation, operator, between)
  try:
    commit()
  except CrashPointKill:
    raise                  # a test's kill: nothing after it runs
  except CatchableError as e:
    if paused.len > 0:
      if not rollbackCommitted(stateDir, fromGeneration, e):
        let left = unpauseAgentsDurably(paused)
        if left.len > 0:
          e.msg.add("\nthe rollback did not commit, but the pause of these " &
            "agents could not be taken back (remove it with `repro system " &
            "addon resume`): " & left.join("; "))
      else:
        # The host may be rolled back: the operator must learn that the
        # agents stay paused, or the failure reads as "nothing changed".
        var dirsPaused: seq[string]
        for p in paused: dirsPaused.add(p.dir)
        e.msg.add("\nthe rollback may have committed, so the deploy agent " &
          "of " & dirsPaused.join(", ") & " stays paused (spec §9.3); " &
          "`repro system addon resume` lets it apply again")
    raise
  rollbackPoint(stateDir, "after-commit")
  when mutated("rollback-pauses-after-commit"):
    # FALSIFYING MUTATION: the order before A18 -- the markers follow the
    # commit, so a kill at `after-commit` leaves every agent unpaused.
    paused = pauseAgentsDurably(dirs, generation, operator, between)
  for p in paused: result.add(p.dir)

proc runAddonRollback*(opts: AddonRollbackOptions): AddonRollbackResult =
  let stateDir = if opts.stateDir.len > 0: opts.stateDir else: DefaultStateDir
  # The host apply lock every agent apply also takes (spec §9.3), held from
  # before the first pause marker to after the commit: no agent tick runs
  # between them. The switch below takes it again (re-entrant).
  var hostLock = acquireHostApplyLock("repro system rollback (state " &
                                      stateDir & ")")
  defer: hostLock.release()
  if hasPendingMarker(stateDir):
    raise newException(AddonApplyError, "an interrupted switch is pending " &
      "(" & pendingMarkerPath(stateDir) & "); run `repro system addon " &
      "recover` before rolling back")
  result.fromGeneration = readCurrentGenerationId(stateDir)
  result.toGeneration = if opts.target.len > 0: opts.target
                        else: previousCommittedGeneration(stateDir)
  if result.toGeneration.len == 0:
    raise newException(AddonApplyError, "there is no generation before " &
      (if result.fromGeneration.len > 0: result.fromGeneration
       else: "the current one") & " to roll back to")
  if result.toGeneration == result.fromGeneration:
    raise newException(AddonApplyError, result.toGeneration &
      " is already the current generation")
  if not fileExists(pointerPath(stateDir, result.toGeneration)):
    raise newException(AddonApplyError, result.toGeneration &
      " is not a committed generation of this host (no " &
      pointerPath(stateDir, result.toGeneration) & ")")
  let g = generationProfiles(stateDir, result.toGeneration)
  if not g.found:
    raise newException(AddonApplyError, result.toGeneration &
      " predates the per-generation profile copies a rollback re-applies " &
      "(" & generationDir(stateDir, result.toGeneration) & "/" &
      AddonUserProfileName & "); re-apply its profile with `repro infra " &
      "apply --profile` instead")
  # A local rollback pauses the deploy agents (spec §9.3): otherwise the
  # next tick re-applies the latest sequence over the operator's rollback.
  # Each agent's marker names the generation and the operator; `repro
  # system addon resume` clears them. Written before the switch commits.
  var dirs = agentStatesToPause(stateDir)
  for d in opts.alsoPause:
    if d notin dirs: dirs.add(d)
  var applied: AddonApplyResult
  let toGeneration = result.toGeneration
  let commit = proc () =
    applied = runAddonApply(AddonApplyOptions(stateDir: stateDir,
      hostIdentity: opts.hostIdentity, ownProfileText: g.own,
      userProfileText: g.user, storedTarget: true,
      reconcileDrift: opts.reconcileDrift, acceptBooting: opts.acceptBooting,
      driver: opts.driver, purpose: "rollback",
      # Its secrets come from the target generation's own envelope copy; a
      # copy that no longer opens refuses the rollback before anything is
      # written (spec §10.3).
      secretsFromGeneration: toGeneration))
  result.pausedAgents = pauseAroundCommit(stateDir, result.fromGeneration,
    dirs, result.toGeneration, currentOperator(), commit)
  result.apply = applied
  # An operator rollback is a DET-AO-7 detection (spec §10.4): it moved the
  # host off what the producer published, and paused its agents.
  try:
    discard recordEvidence(EvidenceEvent(detector: edRollback,
      category: ecDetection, trigger: "operator-rollback",
      fields: @[("previousGeneration", result.fromGeneration),
                ("message", "paused: " & result.pausedAgents.join(", "))],
      attest: true), defaultSite(stateDir))
  except CatchableError as e:
    stderr.write("repro-addon: cannot write the rollback's evidence record: " &
      e.msg & "\n")
