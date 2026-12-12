## Boot-time re-assertion (ReproOS Add-On Mode §7.7) and the recovery of
## an interrupted switch.
##
## ``repro-addon-reassert.service`` runs ``repro system addon reassert
## --boot`` once per boot, wanted by ``repro-addon.target`` only, so
## nothing it does can hold up the base's boot. It:
##
## 1. **finishes or reverts an interrupted switch** from the pending
##    marker (``recoverPendingSwitch``):
##    - the switch had committed (``current`` names the marker's attempt):
##      only step 9's bookkeeping was lost; the generation's store root is
##      promoted from the pending root and the marker goes;
##    - it had not: the switch is REPLAYED from its write-ahead plan
##      (``pending_plan``), with the decisions it made before its first
##      write, to completion -- including the confirm step. A replay that
##      cannot complete is reverted by the switch itself to the generation
##      ``current`` names. Either way the host ends in exactly one of the
##      two generations. The marker's step is reported, never trusted: the
##      replay does not start from it, it re-does every step idempotently;
## 2. **checks** that ``/etc/repro/static`` points at ``current``'s tree,
##    that ``current``'s store objects are there, and that every ledger
##    object matches its digest;
## 3. re-materialises the current generation's secrets into
##    ``/run/repro/secrets`` from that generation's own sealed envelope,
##    under the switch's locks taken without waiting (it defers to an apply
##    that holds them), finishing a commit or a rotation a crash cut short
##    (``secrets_ops.reassertSecrets``, milestone A7); a secret it cannot
##    materialise makes the report ``degraded``, a running unit with
##    credentials older than its secrets ``drift``;
## 4. **reports** ``ok``, ``drift`` (with the objects) or ``degraded`` (the
##    store, the ledger or a recovery is broken). It never re-applies on
##    drift: that would undo an out-of-band change before anyone saw it.
##
## The report goes to stdout (the journal) and to
## ``<state dir>/addon/reassert-report``. In ``--boot`` mode nothing here
## raises and the exit status is 0, whatever happened.

import std/[os, posix, strutils, tables, times]

import repro_core/file_lock
import repro_core/host_apply_lock
import repro_infra/start_holds

import repro_infra
from repro_infra/start_holds import templateOf
import repro_infra/addon_diagnostics
import repro_local_store/store
import repro_peer_cache/auth as peerAuth
from repro_deploy_agent/secrets import ensureRecipientKeyFile

import ./addon_apply
import ./collision
import ./egress_converge
import ./generation0
import ./host_exec
import ./etc_write
import ./evidence
import ./ledger
import ./mutations
import ./pending_plan
import ./preflight
import ./root_snapshot
import ./static_tree
import ./store_root
import ./seams
import ./addon_secrets
import ./secrets_ops
import ./switch
import ./transitions
import ./network_guard
import ./network_link
import ./network_switch

type
  ReassertReport* = object
    status*: string          ## ok | drift | degraded
    recovery*: seq[string]   ## what was done about an interrupted switch
    findings*: seq[string]
    notes*: seq[string]

  RecoveryOutcome* = object
    resolved*: bool
    deferred*: bool
      ## A switch holds the host apply lock right now. That switch is the
      ## one that started this recovery (it restarts the reassert unit at
      ## step 7) or will finish its own marker, so there is nothing to
      ## recover yet and nothing to wait for.
    lines*: seq[string]
    swept*: seq[string]
      ## What the orphan sweep of the root snapshots deleted, and an
      ## ``EAddOnSnapshotLeft`` line for each it could not (spec §7.2).
      ## Apart from ``lines``: a sweep is not a recovered switch.
    sweepRan*: bool
      ## The recovery ran the orphan sweep for its state directory. False
      ## when it left the sweep to its caller (an apply's pending check,
      ## which sweeps once for the whole apply), to another apply (one
      ## holds the host apply lock) or to nobody (deferred, or the marker
      ## stays).

proc reassertReportPath*(stateDir: string): string =
  stateDir / "addon" / "reassert-report"

proc takeLockForRecovery(stateDir: string; atBoot: bool):
    tuple[ok: bool; why: string; took: bool] =
  ## The apply lock, so recovery never races a live switch. A lock taken
  ## in a previous boot (its recorded boot id is not this boot's) belongs
  ## to a switch the reset or power cut killed, whatever process its PID
  ## now names, and is taken over. A lock of this boot is respected unless
  ## its owner is dead; a lock that records no boot id (written by an
  ## older release) is judged by its owner's liveness alone.
  if applyLockOwner(stateDir) == getCurrentProcessId():
    # This process holds it already: an apply recovering first (see
    # `installPendingSwitchGuard`). It is that apply's to release.
    return (true, "", false)
  var policy = defaultApplyLockPolicy()
  let rec = readApplyLockRecord(stateDir)
  let boot = currentBootId()
  if atBoot and rec.present and rec.bootId.len > 0 and boot.len > 0 and
      rec.bootId != boot:
    policy.forceUnlock = true
  let acq = tryAcquireApplyLock(stateDir, policy)
  if acq.acquired: (true, "", true)
  else: (false, "a switch is in progress (" &
         describeApplyLockHolder(stateDir, acq) & "); not touching it", false)

proc removeTempLeftovers*(stateDir: string): seq[string] =
  ## A writer the crash interrupted between creating its temporary file
  ## and renaming it leaves ``.<leaf>.repro-tmp-<pid>`` (the no-follow
  ## writer's naming) or ``current.tmp-<pid>`` behind. Recovery removes
  ## exactly those names, without following anything, in the directories
  ## the interrupted switch wrote to (its plan's targets), ``/etc/repro``
  ## and the state directory.
  var dirs = @["/etc/repro", stateDir, stateDir / "addon"]
  if hasPendingPlan(stateDir):
    try:
      for sp in readPendingPlan(stateDir).plans:
        if sp.targetPath.len > 0 and parentDir(sp.targetPath) notin dirs:
          dirs.add(parentDir(sp.targetPath))
    except CatchableError:
      discard
  for d in dirs:
    if not dirExists(d) or symlinkExists(d): continue
    for kind, path in walkDir(d):
      if kind notin {pcFile, pcLinkToFile, pcLinkToDir}: continue
      let name = extractFilename(path)
      let ours = (name.startsWith(".") and ".repro-tmp-" in name and
                  name.rsplit('-', 1)[^1].allCharsInSet(Digits)) or
                 (d == stateDir and name.startsWith("current.tmp-"))
      if ours:
        try:
          if removeLeafNoFollow(path): result.add(path)
        except CatchableError:
          discard

proc finishCommittedSwitch(stateDir: string; m: PendingMarker): seq[string] =
  ## The switch committed (``current`` names its attempt) and died in
  ## step 9: promote its store root, apply retention, clear the marker.
  let current = readCurrentGenerationId(stateDir)
  var prefixIds: seq[PrefixIdBytes]
  let lp = generationLedgerPath(stateDir, current)
  if fileExists(lp):
    for e in readLedger(lp).entries:
      if e.class == lcStorePrefix and e.sha256.len > 0:
        prefixIds.add(parsePrefixIdHex(e.sha256))
  promotePendingRoot(current, prefixIds)
  var previous = ""
  try:
    previous = readGenerationEnvelope(pointerPath(stateDir, current)).previousGenerationId
  except CatchableError:
    discard
  # The same derivation as every other retention run: a generation a
  # running managed unit may still run from is held (spec §5.2). The
  # invocation table was not updated by the interrupted commit, so it can
  # only name an older generation for a unit -- which keeps more, never
  # less.
  let ledger = if fileExists(lp): readLedger(lp)
               else: readLedger(ledgerCopyPath(stateDir))
  # The committed generation owns its attempt's root snapshot, recorded
  # before the marker goes (spec §7.2).
  if m.rootSnapshot.len > 0:
    recordGenerationSnapshot(stateDir, current, m.rootSnapshot)
  let dropped = pruneGenerationRoots(current, previous,
    held = heldGenerations(stateDir, ledger, current))
  var notes = deleteGenerationSnapshots(stateDir, dropped, hostSnapshotSite())
  if m.purpose == "revert" and not (m.guardAttempt.len > 0 and
      hasRolledBackRecord(stateDir, m.revertOf)):
    # (A guarded revert records it at its own step 9, before its marker
    # goes; only one that died before doing so is recorded here.)
    recordRolledBack(stateDir, m.revertOf, m.fromGeneration, current,
      m.revertReason & " (the revert was finished at boot)", false)
    # This recovery completed the revert: the reverted attempt's root
    # snapshot goes (spec §13 decisions 105, 119).
    if m.revertSnapshot.len > 0:
      notes.add(deleteSnapshotByKey(stateDir, m.revertSnapshot,
        "the recovery's revert", hostSnapshotSite()).left)
  # Its committed ledger claimed the directories a revert recorded.
  clearRevertHoldDirs(stateDir)
  clearPendingMarker(stateDir)
  clearPendingPlan(stateDir)
  # A switch the rollback floor kept in place is resolved by its commit.
  if fileExists(floorHoldPath(stateDir)): removeFile(floorHoldPath(stateDir))
  @["the switch to " & current & " had committed (marker at step " &
    $m.step & "); finished its step 9"] & notes

proc queueRecordedStarts*(stateDir: string; host: LiveHost): seq[string] =
  ## At boot (A13 review round 12, M4): the start of each unit the records
  ## of triggers name -- the full apply's ``live-check-triggers``, then the
  ## add-on's ``triggers-to-restart``, triggers before their dependants --
  ## is queued (``systemctl start --no-block``), never waited for: a floored
  ## dependant is ordered after the re-assertion, so a blocking start here
  ## could wait out ``ReassertTimeoutMin``. Nothing leaves either record:
  ## the boot-confirm unit or the next recover confirms each through
  ## systemd. Returns the report's lines.
  var units: seq[string]
  for t in readLiveCheckTriggers(stateDir):
    if t notin units: units.add(t)
  let entries = readTriggerRestartEntries(stateDir)
  for pass in 0 .. 1:
    for e in entries:
      if (pass == 0) == (e.dependantOf.len == 0) and e.unit notin units:
        units.add(e.unit)
  for u in units:
    if host.resetFailed != nil: host.resetFailed(u)
    let q = if host.startNoBlock != nil: host.startNoBlock(u)
            else: (ok: false, output: "no queued start on this host")
    if q.ok:
      result.add("the start of " & u & " is queued (on a record of " &
        "triggers to start again); the boot-confirm unit or the next " &
        "`repro system addon recover` confirms it")
    else:
      result.add("systemctl start --no-block " & u & ": " & q.output.strip() &
        " (still pending: run `repro system addon recover` once its cause " &
        "is cleared)")

proc repairTriggerRecords*(stateDir: string; host0: LiveHost = LiveHost();
                           what = "add-on trigger record repair";
                           atBoot = false; holdDir = RuntimeUnitDir):
    RecoveryOutcome =
  ## Start again what the records of triggers name -- the full apply's
  ## ``live-check-triggers`` (an apply that died between its hold and its
  ## release, §13 decision 151) and the add-on's ``triggers-to-restart``
  ## (§13 decision 160) -- under the host apply lock (A13 review round 11,
  ## M2): every read-modify-write of either record happens under it, so a
  ## recover or the boot re-assert cannot race an apply that is writing
  ## them. Re-entrant: an apply that already holds the lock (its guard)
  ## passes.
  ##
  ## Of a dead full apply's holds only the recorded triggers' own are
  ## lifted, never a judged service's, and a trigger whose unit is still
  ## held stays on record for the next full apply, which starts it after
  ## its own check (``releaseRecordedTriggers``; the owner decision
  ## "re-hold, start after check", A13 review round 12, M3). ``holdDir`` is
  ## where the holds are (a test's scratch directory).
  ##
  ## ``atBoot`` (the re-assertion at boot, not the boot-confirm unit's run;
  ## round 12, M4): the starts are queued, not waited for, and the records
  ## are left for the boot-confirm unit or the next recover to confirm
  ## (``queueRecordedStarts``).
  let host = if host0.start == nil: addonLiveHost() else: host0
  var lock: HostApplyLock
  when not mutated("record-outside-host-lock"):
    try:
      lock = acquireHostApplyLock(what)
    except ELockTimeout as e:
      return RecoveryOutcome(resolved: false, lines: @["the records of " &
        "triggers to start again were left as they are: " & e.msg])
  defer: lock.release()
  if atBoot and not mutated("boot-record-starts-block") and
      (fileExists(stateDir / LiveCheckTriggersFile) or
       hasTriggersToRestart(stateDir)):
    # FALSIFYING MUTATION (when absent): the boot's starts block.
    return RecoveryOutcome(resolved: true,
                           lines: queueRecordedStarts(stateDir, host))
  var lines: seq[string]
  if fileExists(stateDir / LiveCheckTriggersFile):
    let r = releaseRecordedTriggers(stateDir, host, holdDir,
      reload = (if host0.start == nil: (proc () = daemonReload()) else: nil))
    if r.problems.len > 0:
      return RecoveryOutcome(resolved: false, lines: r.problems)
    if r.left.len > 0:
      lines.add("left for the next full apply, which starts " &
        (if r.left.len == 1: "it" else: "them") & " after its own " &
        "carried-state check: " & r.left.join(", ") & " (a unit " &
        (if r.left.len == 1: "it triggers" else: "they trigger") & " is " &
        "still held by a full apply that died before its release)")
    else:
      lines.add("the triggers an interrupted full apply stopped started again")
  if hasTriggersToRestart(stateDir):
    let r = retryTriggerRestarts(stateDir, host)
    return RecoveryOutcome(resolved: r.ok, lines: lines & r.lines)
  RecoveryOutcome(resolved: true, lines: lines)
proc commitStagedGeneration(stateDir, attempt: string): string =
  ## Commit ``attempt`` from the envelope its apply staged before the
  ## after-hook (``ApplyPhaseHooks.stageEnvelope``): the envelope durably
  ## in place, then `current` moved by a rename. "" on success, else why
  ## not. Neither replays nor re-confirms anything (§13 decision 117).
  let staged = stagedEnvelopePath(stateDir, attempt)
  if not fileExists(staged):
    return "no staged envelope at " & staged
  try:
    let env = readGenerationEnvelope(staged)
    if env.generationId != attempt:
      return staged & " stages generation " & env.generationId & ", not " &
        attempt
    writeGenerationEnvelope(pointerPath(stateDir, attempt), env)
    writeCurrentGenerationId(stateDir, attempt)
  except CatchableError as e:
    return "the commit failed: " & e.msg
  ""

proc recoverGuardedMarker(stateDir: string; m: PendingMarker; atBoot: bool;
                          driver: CollisionDriver;
                          confirmCap: int): RecoveryOutcome =
  ## A network switch's marker (spec §4.5 step 4 and its table; §13
  ## decisions 87, 102, 117, 121, 123, 125, 126), decided before anything
  ## else. The caller holds the host apply lock, so the owner is dead (or
  ## this is its own recovery).
  ##
  ## - ``disarmed``: its checks passed; it is committed (from the staged
  ##   envelope when `current` does not name it yet) without a replay or a
  ##   re-confirmation, and any timer of the attempt is stopped. A commit
  ##   that fails leaves the marker ``disarmed``, reported.
  ## - ``armed`` in this boot with a timer of the attempt pending: the
  ##   timer is the actor; recovery reports it and changes nothing.
  ## - every other un-disarmed state is reverted, never replayed: ``armed``
  ##   with no timer ("armed, its timer gone") or from an earlier boot
  ##   ("armed across a reboot"), ``fired`` and ``reverting`` (their
  ##   reason, with "; revert interrupted by a reboot" after a reboot). A
  ##   fresh guard timer is armed first when none of the attempt's is
  ##   loaded -- always after a reboot -- and the network objects are put
  ##   back from the guard's record before the revert. The attempt's
  ##   timers are stopped last.
  let g = readGuardedMarker(stateDir)
  let mm = if g.present: g.marker else: m
  let attempt = mm.guardAttempt
  let boot = currentBootId()
  let armedBoot = if mm.guardBoot.len > 0: mm.guardBoot else: mm.ownerBoot
  let sameBoot = armedBoot.len > 0 and armedBoot == boot
  let current = readCurrentGenerationId(stateDir)
  if mm.guard == "disarmed":
    if mm.attempt.len == 0:
      return RecoveryOutcome(resolved: false, lines: @["the network guard " &
        "is disarmed but the marker names no attempt to commit; the marker " &
        "stays"])
    if current != mm.attempt:
      let why = commitStagedGeneration(stateDir, mm.attempt)
      if why.len > 0:
        return RecoveryOutcome(resolved: false, lines: @["the network " &
          "generation " & mm.attempt & " was disarmed; committing it failed (" &
          why & "); the marker stays `disarmed`, nothing is reverted, and " &
          "the next recovery retries the commit (§13 decision 117)"])
    # The watch records the disarm in the generation log as it disarms; a
    # crash between the two leaves the record to this commit (§12.5
    # condition 4).
    if not hasGuardRecord(stateDir, mm.attempt, "disarmed"):
      let why = recordGuardEvent(stateDir, mm.attempt, attempt, "disarmed",
        "found disarmed by recovery")
      if why.len > 0: result.lines.add(why)
    result.lines.add(finishCommittedSwitch(stateDir, mm))
    result.lines.add("committed the disarmed network generation " &
      mm.attempt & " without replaying or re-confirming it (§13 decision 117)")
    for n in finishGuardRevert(stateDir, attempt): result.lines.add(n)
    result.resolved = true
    return
  if mm.guard == "armed" and sameBoot and loadedGuardTimers(attempt).len > 0:
    return RecoveryOutcome(resolved: true, deferred: true, lines: @["the " &
      "network guard of attempt " & attempt & " is armed and its timer is " &
      "pending: the timer is the actor; recovery changes nothing"])
  var reason =
    case mm.guard
    of "armed": (if sameBoot: TimerGoneReason else: ArmedAcrossRebootReason)
    else:
      (if mm.guardReason.len > 0: mm.guardReason else: mm.guard) &
        (if sameBoot: "" else: InterruptedByRebootSuffix)
  let b = beginGuardRevert(stateDir, mm, reason)
  result.lines.add(b.notes)
  if mm.guard == "armed": reason = b.reason
  try:
    for p in restoreNetworkObjects(readGuardRecord(stateDir), stateDir):
      result.lines.add("network restore: " & p)
  except CatchableError as e:
    result.lines.add("network restore: the guard record is unreadable: " &
      e.msg)
  if mm.purpose == "revert":
    # The revert of the attempt was itself interrupted: it is finished by
    # replaying it (a revert is never reverted).
    let cap = if atBoot: BootConfirmCapSec else: 0
    try:
      # The replayed revert records `rolled-back` itself, with this
      # reason, before its marker goes (spec §4.5 step 4).
      let r = runAddonApply(AddonApplyOptions(stateDir: stateDir,
        hostIdentity: readHostname(), replay: true, purpose: "replay",
        driver: driver, nonBlockingStarts: atBoot,
        revertOf: mm.revertOf, revertReason: guardDiagnostic(reason) &
          " (the revert was finished by recovery)",
        replayOf: mm.purpose, confirmCapSec: cap))
      # The replayed revert's own step 9 deleted the reverted attempt's
      # root snapshot and reported what it could not; the key is tried
      # here only when it did not, so a snapshot left is reported once.
      if mm.revertSnapshot.len > 0 and
          mm.revertSnapshot == r.revertSnapshotHandled:
        result.lines.add(r.snapshotLeft)
      elif mm.revertSnapshot.len > 0:
        result.lines.add(deleteSnapshotByKey(stateDir, mm.revertSnapshot,
          "the recovery's revert", hostSnapshotSite()).left)
      result.lines.add("finished the network guard's revert: generation " &
        r.generationId & " is current (" & reason & ")")
    except CatchableError as e:
      result.lines.add("the network guard's revert could not be finished " &
        "(" & e.msg & "); the marker keeps its state and the attempt's " &
        "timer, or the next recovery, finishes it")
      return
  else:
    try:
      let rv = revertAfterFailedReplay(stateDir, mm, "", driver,
        nonBlockingStarts = atBoot, confirmCapSec = confirmCap,
        guardReason = reason)
      if not rv.reverted:
        result.lines.add("the network switch could not be reverted: " &
          rv.why & "; the marker stays for an operator")
        return
      result.lines.add("reverted the network switch (" & reason & ") to " &
        mm.fromGeneration & ", re-applied as generation " & rv.generationId)
      result.lines.add(rv.snapshotLeft)
    except CatchableError as e:
      result.lines.add("the network guard's revert could not be completed " &
        "(" & e.msg & "); the marker keeps its state and the attempt's " &
        "timer, or the next recovery, finishes it")
      return
  for n in finishGuardRevert(stateDir, attempt): result.lines.add(n)
  result.resolved = true

proc recoverMarker(stateDir: string; atBoot: bool;
                   driver: CollisionDriver = nil;
                   bootConfirm = false): RecoveryOutcome =
  ## An interrupted switch's own recovery: finish it or revert it; with no
  ## marker, start again the triggers a revert could not (§13 decision 160).
  if not hasPendingMarker(stateDir):
    # A full apply that died between its hold and its release left the
    # triggers it stopped on record (§13 decision 151), and a revert those
    # it could not start (§13 decision 160): started again, under the host
    # apply lock; at boot queued, not waited for (A13 review round 12, M4).
    return repairTriggerRecords(stateDir, atBoot = atBoot and not bootConfirm)
  when mutated("reassert-skips-recovery"):
    # The negative control: an interrupted switch is left as it is found.
    return RecoveryOutcome(resolved: true,
      lines: @["(mutation reassert-skips-recovery: not recovered)"])
  var m: PendingMarker
  try:
    m = readPendingMarker(stateDir)
  except CatchableError as e:
    return RecoveryOutcome(resolved: false,
      lines: @["the pending marker is unreadable: " & e.msg])
  # The switch that owns this marker (re)starts repro-addon-reassert.service
  # while it holds the host apply lock, so waiting on it would stall that
  # switch for the whole deadline: when the holder IS the marker's owner,
  # live in this boot, recovery is that switch's own and this run defers.
  # Any other holder -- a deploy-agent tick, an operator apply -- does not
  # own the marker: it is waited for like any apply, and if it still holds
  # the lock at the deadline the run is degraded, never deferred, so an
  # interrupted switch is not silently left to the next boot.
  # §13 decision 157: at boot, a switch to a generation with a
  # health-checked floored unit is left to the boot-confirm unit, ordered
  # after this one, which replays it once the floored units can start. Only
  # where that unit is installed: a host without it keeps the replay here.
  when not mutated("boot-confirm-in-reassert"):
    if atBoot and not bootConfirm and fileExists(unitPath(BootConfirmUnit)):
      var plan: PendingPlan
      var planRead = false
      try:
        plan = readPendingPlan(stateDir)
        planRead = true
      except CatchableError: discard
      # And whenever the generation a revert would go back to has a
      # health-checked floored unit, whether or not the plan can be read:
      # a switch whose replay cannot run here (no plan: a reset before it
      # was written) is reverted, and a readable plan's replay can still
      # fail and revert; either revert confirms that generation, which
      # cannot pass inside this unit (A9 review round 17, finding 5: the
      # hard-reset gate on the real floor; the rule as round 18, L3, states
      # it in §10.1).
      var revertTarget = ""
      try:
        let g = generationProfiles(stateDir, m.fromGeneration)
        if g.found: revertTarget = g.user
        else:
          let rec = pendingFromProfiles(stateDir)
          if rec.found: revertTarget = rec.user
      except CatchableError: discard
      if (planRead and needsBootConfirm(plan.targetUserText)) or
          (revertTarget.len > 0 and needsBootConfirm(revertTarget) and
           not mutated("boot-confirm-revert-in-reassert")):
        try:
          createDir(stateDir / "addon")
          writeFileAtomic(bootConfirmFlagPath(stateDir), m.purpose & "\n", 0o600)
          return RecoveryOutcome(resolved: true, deferred: true,
            lines: @["the pending switch, or the generation its revert goes " &
                     "back to, has a health-checked floored unit, which " &
                     "cannot start while the re-assertion runs: it is left " &
                     "to " & BootConfirmUnit & ", which replays or reverts " &
                     "it after this unit (§13 decision 157)"])
        except CatchableError as e:
          discard e   # the replay below runs here, as before
  var (hostLock, holder, holderPids) =
    tryAcquireHostApplyLock("add-on switch recovery")
  if holder.len > 0 and m.guardAttempt.len > 0 and not atBoot:
    # `repro system addon recover` (or an apply's pending check) while the
    # owner of a network switch is alive waits for the host apply lock as
    # any apply does, bounded, and then acts on whatever the marker says,
    # or finds it gone (spec §4.5 step 4's table). The re-assert unit
    # defers to it instead (below).
    try:
      hostLock = acquireHostApplyLock("add-on switch recovery")
    except ELockTimeout as e:
      return RecoveryOutcome(resolved: false,
        lines: @["the network switch's owner holds the host apply lock: " &
                 e.msg & "; nothing was changed"])
    if not hasPendingMarker(stateDir):
      hostLock.release()
      return RecoveryOutcome(resolved: true, lines: @["waited for the " &
        "switch that held the host apply lock; its marker is gone, so " &
        "there is nothing to recover"])
    try: m = readPendingMarker(stateDir)
    except CatchableError as e:
      hostLock.release()
      return RecoveryOutcome(resolved: false,
        lines: @["the pending marker is unreadable: " & e.msg])
  elif holder.len > 0:
    if markerOwnerLive(m) and m.ownerPid in holderPids:
      return RecoveryOutcome(resolved: true, deferred: true,
        lines: @["the switch that owns the pending marker (pid " &
                 $m.ownerPid & ") holds the host apply lock; recovery is " &
                 "its own"])
    try:
      hostLock = acquireHostApplyLock("add-on switch recovery")
    except ELockTimeout as e:
      return RecoveryOutcome(resolved: false,
        lines: @["an interrupted switch is pending and another apply, not " &
                 "the switch that owns it, holds the host apply lock: " &
                 e.msg])
  defer: hostLock.release()
  let lock = takeLockForRecovery(stateDir, atBoot)
  if not lock.ok:
    return RecoveryOutcome(resolved: false, lines: @[lock.why])
  defer:
    if lock.took: releaseApplyLock(stateDir)
  seamPauseRecovery(stateDir)
  let swept = removeTempLeftovers(stateDir)
  if swept.len > 0:
    result.lines.add("removed temporary files a crashed write left: " &
      swept.join(", "))
  let header = "interrupted switch from " &
    (if m.fromGeneration.len > 0: m.fromGeneration else: "(no generation)") &
    " (" & (if m.purpose.len > 0: m.purpose else: "apply") & ", status " &
    m.status & ", last step completed " & $m.step & ")"
  result.lines.add(header)
  let current = readCurrentGenerationId(stateDir)
  # A network switch's guard is decided before anything below (spec §7.2
  # *Recovery*, §4.5 step 4): it is committed only once disarmed, and
  # otherwise reverted, never replayed.
  var guardedHere = m.guardAttempt.len > 0
  when mutated("recovery-replays-armed"):
    # FALSIFYING MUTATION (e2e_omarchy_addon_network_guard_reverts_lost_address,
    # control (a) after a reboot): an `armed` network marker falls through
    # to the replay below, re-applying the generation that cut the host off.
    if m.guard == "armed": guardedHere = false
  if guardedHere:
    let r = recoverGuardedMarker(stateDir, m, atBoot, driver,
                                 if atBoot: BootConfirmCapSec else: 0)
    result.lines.add(r.lines)
    result.resolved = r.resolved
    result.deferred = r.deferred
    return
  if m.attempt.len > 0 and current == m.attempt:
    try:
      result.lines.add(finishCommittedSwitch(stateDir, m))
      result.resolved = true
    except CatchableError as e:
      result.lines.add("finishing the committed switch failed: " & e.msg)
    return
  # At boot the replay's confirm and, if it fails, its revert's run inside
  # the re-assert unit's start timeout: each is capped (§7.7).
  let cap = if atBoot: BootConfirmCapSec else: 0
  try:
    let r = runAddonApply(AddonApplyOptions(stateDir: stateDir,
      hostIdentity: readHostname(), replay: true, purpose: "replay",
      driver: driver, nonBlockingStarts: atBoot,
      revertOf: m.revertOf, revertReason: m.revertReason,
      replayOf: m.purpose, confirmCapSec: cap))
    if m.purpose == "revert":
      # The interrupted switch was itself the revert of a failed one: the
      # failed attempt is recorded rolled-back now that the revert is done,
      # and its root snapshot goes (spec §13 decisions 105, 119).
      recordRolledBack(stateDir, m.revertOf, m.fromGeneration, r.generationId,
        m.revertReason & " (the revert was finished at boot)", false)
      # (Deleted once: by the replayed revert's step 9 when it was a
      # guarded one, which reported what it could not delete; else here.)
      if m.revertSnapshot.len > 0 and
          m.revertSnapshot == r.revertSnapshotHandled:
        result.lines.add(r.snapshotLeft)
      elif m.revertSnapshot.len > 0:
        result.lines.add(deleteSnapshotByKey(stateDir, m.revertSnapshot,
          "the recovery's revert", hostSnapshotSite()).left)
    result.lines.add("replayed the switch to completion: generation " &
      r.generationId & " is current")
    # What the replay kept rather than undo (an object changed since the
    # plan; a taken-over backup file whose restore no rule allows, spec
    # §4.3.1) is reported, as the apply itself reports its drift.
    for d in r.drift:
      result.lines.add("left in place as drift: " & d)
    result.resolved = true
  except AddonRolledBack as e:
    result.lines.add("the replay did not complete and was reverted: " & e.msg)
    result.resolved = true
  except CatchableError as e:
    # The replay failed without reverting itself. Revert from here
    # whenever a revert is possible (spec §7.2); keep the marker only when
    # it is not, or when the revert fails too.
    let failed = e.msg
    try:
      let rv = revertAfterFailedReplay(stateDir, m, failed, driver,
        nonBlockingStarts = atBoot, confirmCapSec = cap)
      if rv.reverted:
        result.lines.add("the replay failed (" & failed & "); reverted to " &
          m.fromGeneration & " (re-applied as generation " &
          rv.generationId & ", from " & rv.source & ")")
        result.lines.add(rv.snapshotLeft)
        result.resolved = true
      else:
        result.lines.add("the switch could be neither finished nor " &
          "reverted; the marker stays for an operator (`repro system " &
          "addon recover`): " & failed & "; no revert: " & rv.why)
    except CatchableError as e2:
      result.lines.add("the switch could be neither finished nor " &
        "reverted; the marker stays for an operator (`repro system addon " &
        "recover`): " & failed & "; the revert failed too: " & e2.msg)

proc afterRecovery*(rec: RecoveryOutcome; stateDir: string;
                    host: LiveHost = LiveHost(); atBoot = false): RecoveryOutcome =
  ## Once a marker is resolved, the triggers its switch left on record are
  ## started again too (§13 decision 160): the outcome is resolved only
  ## when none is left. ``host`` is systemctl unless a test gives another.
  result = rec
  when not mutated("recover-skips-triggers-after-marker"):
    if result.resolved and not result.deferred and
        hasTriggersToRestart(stateDir):
      let r = repairTriggerRecords(stateDir, host, atBoot = atBoot)
      result.lines.add(r.lines)
      result.resolved = r.resolved

proc recoverPendingSwitch*(stateDir: string; atBoot: bool;
                           driver: CollisionDriver = nil;
                           bootConfirm = false;
                           site = hostSnapshotSite();
                           sweep = true): RecoveryOutcome =
  ## Finish or revert an interrupted switch (see the module header), and
  ## start again the triggers a revert could not (§13 decision 160) --
  ## also those the switch it finishes or reverts leaves on record, so a
  ## resolved marker never leaves the host pending on a trigger.
  ## ``bootConfirm``: the boot-confirm unit's run (§13 decision 157), a
  ## boot run -- queued starts, the boot's confirm cap -- that replays the
  ## switch the re-assertion left to it instead of leaving it again. Its
  ## starts are queued (``--no-block``), never waited for: a unit ordered
  ## after this one would wait for it, and the confirm polls the units'
  ## health whatever their start jobs do.
  ##
  ## Then the orphan sweep of the add-on's root snapshots (spec §7.2, §7.7
  ## step 1; §13 decision 116): in every recovery, whether or not a marker
  ## was found, under the host apply lock and after the marker was decided.
  ## A recovery that deferred to the live switch leaves the sweep to that
  ## switch; one that finds another apply holding the lock leaves it to
  ## that apply's own pending check. A recovery that did not resolve the
  ## marker sweeps nothing: the marker stays for an operator, and the
  ## snapshots of the switch it records are its way back. ``site`` is
  ## where snapper is (a fixture tree in a unit test). ``sweep`` false is
  ## an apply's pending check asking for the recovery alone: that check
  ## runs the sweep itself, once, after every marker is decided
  ## (``checkPendingSwitches``), so one apply does not sweep -- and report
  ## a snapshot it cannot delete -- once per layer.
  result = afterRecovery(recoverMarker(stateDir, atBoot, driver, bootConfirm),
                         stateDir, atBoot = atBoot and not bootConfirm)
  if result.deferred: return
  when mutated("reassert-skips-recovery"):
    return
  when mutated("recovery-skips-snapshot-sweep"):
    return
  if not result.resolved:
    result.swept = @[diagnosticMessage(adSnapshotLeft, "the orphan sweep " &
      "did not run: the pending marker in " & stateDir & " stays")]
    return
  var runSweep = sweep
  when mutated("apply-sweeps-per-layer"):
    runSweep = true
  if not runSweep: return
  var (hostLock, holder, _) = tryAcquireHostApplyLock("add-on snapshot sweep")
  if holder.len > 0: return
  defer: hostLock.release()
  result.swept = sweepFor(stateDir, markerStateDirs(stateDir), site)
  result.sweepRan = true

type CommittedStarts* = object
  ## What a recovery starts again (``committedStarts``).
  start*: seq[string]  ## units to start, in ledger order
  kept*: seq[string]   ## units a revert holds, kept down
  skipped*: seq[string] ## units that run only at boot, never started here
  alreadyRan*: seq[string]
    ## run-once units (``Type=oneshot`` without ``RemainAfterExit=``) that
    ## already succeeded this boot, left alone (§13 decision 197)

proc committedStarts*(entries: openArray[LedgerEntry];
                      holdPresent: proc (path: string): bool;
                      ranOnceThisBoot: proc (unit: string): bool): CommittedStarts =
  ## The units of the current ledger a recovery starts again (§7.7): every
  ## unit the generation left started, but targets (they follow their
  ## units), the re-assert unit (it is the one running), the units that run
  ## only at boot (``BootOnlyUnits``) and the units a revert holds (§13
  ## decision 133: its hold fails the start, and a queued one would be
  ## reported as started although it never ran). A hold names its unit or
  ## its template; ``holdPresent`` tells whether the hold file the ledger
  ## records is still there. A run-once unit that already succeeded this
  ## boot (``ranOnceThisBoot``, §13 decision 197) is left alone: it is
  ## inactive because it ran, not because the dead switch kept it from
  ## running. One that failed this boot, or never ran, is started.
  var held: seq[string]
  when not mutated("recovery-starts-held-units"):
    for e in entries:
      if e.class == lcRevertHold and e.unit.len > 0 and holdPresent(e.path):
        held.add(e.unit)
  for e in entries:
    if e.class != lcUnit or not e.started or e.unit.len == 0 or
        e.unit.endsWith(".target") or e.unit == ReassertUnit:
      continue
    when not mutated("recovery-starts-boot-only-units"):
      if e.unit in BootOnlyUnits:
        result.skipped.add(e.unit)
        continue
    let tmpl = templateOf(e.unit)
    if e.unit in held or (tmpl.len > 0 and tmpl in held):
      result.kept.add(e.unit)
      continue
    when not mutated("recovery-reruns-run-once-units"):
      if ranOnceThisBoot(e.unit):
        result.alreadyRan.add(e.unit)
        continue
    result.start.add(e.unit)

proc startedLine*(unit: string; noBlock: bool; exitCode: int;
                  output, conditionResult: string): string =
  ## The report line for one start. A queued start (``--no-block``) is not
  ## waited for, so only that it was queued is known. A start systemd
  ## skipped because a condition of the unit does not hold
  ## (``ConditionResult=no``, systemd.unit(5) "Conditions and Asserts")
  ## ran nothing and is reported as skipped, not as started.
  if exitCode != 0:
    return "started " & unit & " (failed: " & output.strip() & ")"
  if noBlock:
    return "started " & unit & " (queued)"
  if conditionResult.strip() == "no":
    return "skipped " & unit & " (its condition does not hold, so " &
      "systemd ran nothing)"
  "started " & unit

proc ranOnceThisBootOf*(show: string): bool =
  ## Whether ``systemctl show`` output of one unit (``Type``,
  ## ``RemainAfterExit``, ``Result``, ``ExecMainExitTimestampMonotonic``)
  ## is a run-once unit that has succeeded since this boot began: a
  ## ``Type=oneshot`` unit without ``RemainAfterExit=yes`` whose main
  ## process exited this boot (the monotonic clock starts at the boot, and
  ## systemd reports 0 for a unit that has not run since;
  ## systemd.exec(5), org.freedesktop.systemd1(5)) with ``Result=success``.
  var kv: Table[string, string]
  for l in show.splitLines():
    let i = l.find('=')
    if i > 0: kv[l[0 ..< i]] = l[i + 1 .. ^1].strip()
  var exited = 0'i64
  try: exited = parseBiggestInt(kv.getOrDefault("ExecMainExitTimestampMonotonic", "0"))
  except ValueError: exited = 0
  kv.getOrDefault("Type") == "oneshot" and
    kv.getOrDefault("RemainAfterExit") != "yes" and
    kv.getOrDefault("Result") == "success" and exited > 0

proc startCommittedUnits*(stateDir: string; noBlock: bool): seq[string] =
  ## After a recovery: every unit the current generation started is
  ## started if it is not active (a boot may have tried it from the
  ## interrupted state and given up), as ``committedStarts`` selects them.
  ## ``--no-block`` at boot, where the boot transaction owns the order.
  let lp = ledgerCopyPath(stateDir)
  if not fileExists(lp): return
  let c = committedStarts(readLedger(lp).entries,
    proc (p: string): bool = fileExists(p),
    proc (u: string): bool = ranOnceThisBootOf(runSystemctl(@["show", "-p",
      "Type,RemainAfterExit,Result,ExecMainExitTimestampMonotonic", "--",
      u]).output))
  for u in c.skipped:
    result.add("left " & u & " alone: it runs only at boot")
  for u in c.alreadyRan:
    result.add("left " & u & " alone: it already ran this boot")
  for u in c.kept:
    result.add("kept " & u & " down: a revert holds it (its floor " &
               "check refused it; an apply whose check passes releases it)")
  for u in c.start:
    # Never a second instance beside one that is still alive (an
    # exclusive unit whose stop could not be confirmed, §7.3).
    if not unitIsActive(u) and unitAliveness(u) == uaEmpty:
      let args = if noBlock: @["start", "--no-block", "--", u]
                 else: @["start", "--", u]
      let r = runSystemctl(args)
      var cond = ""
      if r.exitCode == 0 and not noBlock:
        cond = runSystemctl(@["show", "-p", "ConditionResult", "--value",
                              "--", u]).output
      result.add(startedLine(u, noBlock, r.exitCode, r.output, cond))

proc checkCurrent*(stateDir: string; r: var ReassertReport) =
  ## Step 2 of the module header, adding to ``r``.
  if not dirExists(StoreRoot):
    r.findings.add("degraded: the store " & StoreRoot & " is missing")
    r.status = "degraded"
  let current = readCurrentGenerationId(stateDir)
  if current.len == 0:
    r.findings.add("degraded: no current generation")
    r.status = "degraded"
    return
  let lp = ledgerCopyPath(stateDir)
  if not fileExists(lp):
    r.findings.add("degraded: no add-on ledger at " & lp)
    r.status = "degraded"
    return
  var l: Ledger
  try:
    l = readLedger(lp)
  except CatchableError as e:
    r.findings.add("degraded: the ledger is unreadable: " & e.msg)
    r.status = "degraded"
    return
  if l.generation != current:
    r.findings.add("degraded: the ledger copy describes " & l.generation &
      ", not the current generation " & current)
    r.status = "degraded"
  let quarantined = readStoreQuarantine()
  for e in l.entries:
    if e.class == lcStorePrefix and not dirExists(e.path):
      r.findings.add("degraded: store object " & e.path & " is missing")
      r.status = "degraded"
    elif e.class == lcStorePrefix and e.path in quarantined:
      # Spec §13 decision 46: verification found its bytes altered.
      r.findings.add("degraded: store object " & e.path & " is quarantined " &
        "(its bytes differed from its realisation digest)")
      r.status = "degraded"
    if e.class == lcStaticLink:
      let target = readStaticTarget()
      if target != e.linkTarget:
        r.findings.add("drift: " & StaticLinkPath & " points at " &
          (if target.len > 0: target else: "nothing") & ", current's tree is " &
          e.linkTarget)
        if r.status == "ok": r.status = "drift"
  for e in l.entries:
    if e.class in {lcStorePrefix, lcStaticLink}: continue
    # A copy's declared mode and group as well as its bytes (spec §7.2),
    # as ``addon verify`` compares them.
    let d = try: observeDrift(e, declared = true)
            except CatchableError as ex: ex.msg
    if d.len == 0: continue
    if d.startsWith("dangling"):
      r.findings.add("degraded: " & $e.class & " " & e.path & ": " & d)
      r.status = "degraded"
    else:
      r.findings.add("drift: " & $e.class & " " & e.path & ": " & d)
      if r.status == "ok": r.status = "drift"
    if e.class == lcUnit and e.collision == "replace":
      r.notes.add(e.unit & ": the add-on's /etc unit shadows the package's")

type
  SwitchRecovery* = proc (stateDir: string): RecoveryOutcome {.closure,
                                                              gcsafe.}
    ## How the apply guard recovers a switch: `recoverPendingSwitch` in
    ## production; a test seam records the call instead of driving
    ## systemctl and /etc on the test machine.

proc guardStateDirs*(applyStateDir: string;
                     pointer = AddonStateDirPointer;
                     pointerOwner = 0): seq[string] =
  ## Where an interrupted add-on switch's marker can be: the state
  ## directory of the apply asking, the add-on's own state directory as
  ## bootstrap recorded it (an add-on bootstrapped with `--state-dir X` is
  ## found even by an apply that was not given X, such as a deploy-agent
  ## tick), the resolved system state directory, and the default.
  ## Deduplicated, in that order (``root_snapshot.markerStateDirs``).
  markerStateDirs(applyStateDir, pointer, pointerOwner)

proc ownerlessSwitchMayBeLive*(stateDir: string; pid: int): string =
  ## For a marker that records no owner (a build before 931aae1ed2 wrote
  ## it): why its switch may still be running, or "" when it cannot be.
  ## Those builds held the state directory's apply lock for the whole
  ## switch -- taken before the marker was written, released after it was
  ## cleared -- and recorded their PID in it. So a live old switch always
  ## leaves a lock record whose PID is running. No record, our own, or a
  ## dead holder means no old switch is running. This uses no wall clock
  ## (a host without an RTC can run with a wrong one until NTP syncs), and a
  ## reused PID can only err towards refusing.
  let rec = readApplyLockRecord(stateDir)
  if rec.present and rec.pid > 0 and rec.pid != pid and
      processAlive(rec.pid):
    return "its state directory's apply lock is held by pid " & $rec.pid &
      ", which is running: it may be the older build's switch"
  ""

proc checkPendingSwitches*(applyStateDir: string; recover: SwitchRecovery;
                           pid = getCurrentProcessId();
                           bootId = currentBootId();
                           pointer = AddonStateDirPointer;
                           pointerOwner = 0;
                           target = SystemProfile(); hasTarget = false;
                           site = hostSnapshotSite()):
    tuple[ok: bool; why: string; notes: seq[string]; sweepDone: bool] =
  ## The apply-side check (§7.7), run with the host apply lock held. For
  ## each pending marker: one written by this process, in this boot, is
  ## the caller's own switch and is left to it. A marker an older build
  ## wrote (no owner recorded) is recovered unless that build's switch may
  ## still be running (``ownerlessSwitchMayBeLive``), in which case the
  ## apply refuses. Every other marker belongs to a switch that is gone,
  ## whatever process now has its PID: it is recovered first, and the
  ## apply refuses when recovery does not resolve it.
  ##
  ## Then the orphan sweep, once per apply and state directory (spec §7.2,
  ## §13 decision 116). A recovery this check ran reports whether it swept
  ## (``sweepRan``); a directory it did not sweep is swept here -- also
  ## when a later marker is not resolved and the apply refuses, so a
  ## recovered directory is swept whatever becomes of the others. Nothing
  ## is swept for ``applyStateDir`` while the caller's own switch is under
  ## way there (its marker is the caller's): the engine apply inside a
  ## switch runs this check again, and the sweep for that switch is the
  ## pending check's of the apply that started it (a fresh apply's own, or,
  ## for a replay or a revert, the recovery's or the apply's that runs it).
  ## ``sweepDone`` tells the caller the sweep of ``applyStateDir`` is done
  ## for this apply.
  var recoveredUnswept: seq[string]
  var ownSwitch, applyDirSwept = false
  template sweepRecovered() =
    # The directories a recovery of this check resolved and left unswept.
    when not mutated("recovery-skips-snapshot-sweep"):
      for d in recoveredUnswept:
        result.notes.add(sweepFor(d, markerStateDirs(d, pointer,
          pointerOwner), site))
        if d == applyStateDir: applyDirSwept = true
      recoveredUnswept.setLen(0)
  for dir in guardStateDirs(applyStateDir, pointer, pointerOwner):
    if not hasPendingMarker(dir):
      # §13 decision 160: a revert left triggers it could not start again;
      # the apply retries them first and refuses while one still fails.
      if hasTriggersToRestart(dir):
        let rec = recover(dir)
        if not rec.resolved:
          # Unless the apply's generation changes or removes every trigger
          # still on record (the owner decision "allow the fixing apply"):
          # its commit clears them (``pendingSwitchCommitted``).
          if hasTarget and hasTriggersToRestart(dir) and
              unresolvedRestartEntries(dir, target).len == 0:
            continue
          sweepRecovered()
          return (false, dir & ": " & rec.lines.join("; "), result.notes,
                  false)
      continue
    var m = PendingMarker()
    var readable = true
    try:
      m = readPendingMarker(dir)
    except CatchableError:
      readable = false
    if readable:
      if markerOwnedByCaller(m, pid, bootId):
        if dir == applyStateDir: ownSwitch = true
        continue
      if m.ownerPid == 0:
        let live = ownerlessSwitchMayBeLive(dir, pid)
        if live.len > 0:
          sweepRecovered()
          return (false, "the pending marker in " & dir & " records no " &
            "owner (an older build wrote it) and " & live, result.notes,
            false)
    let rec = recover(dir)
    result.notes.add(rec.swept)
    if not (rec.resolved and not rec.deferred):
      sweepRecovered()
      return (false, dir & ": " & rec.lines.join("; "), result.notes, false)
    if rec.sweepRan:
      if dir == applyStateDir: applyDirSwept = true
    else:
      recoveredUnswept.add(dir)
  # Every apply's pending check runs the orphan sweep once the markers are
  # decided (spec §7.2, §13 decision 116); the caller holds the host apply
  # lock. What it deleted and what it could not are the caller's to print.
  sweepRecovered()
  when mutated("apply-sweeps-per-layer"):
    ownSwitch = false
    applyDirSwept = false
  when not mutated("recovery-skips-snapshot-sweep"):
    if not (ownSwitch or applyDirSwept):
      result.notes.add(sweepFor(applyStateDir, markerStateDirs(applyStateDir,
        pointer, pointerOwner), site))
    result.sweepDone = true
  result.ok = true

proc fullApplyRecordProfile*(target: SystemProfile): SystemProfile =
  ## What a full apply's generation is compared with the record of triggers
  ## to restart as: ``restartRecordProfile``, the form every entry was
  ## rendered against (A13 review round 12, M2) -- so a generation that
  ## differs from it only in shape resolves nothing. ``runInfraApply``
  ## passes the generation as its author wrote it, and the digest leaves
  ## the carried-state requirement's drop-ins out on both sides
  ## (``withoutRequirementDropIns``, A13 review round 13, M-A).
  restartRecordProfile(target)

proc fullApplyStartResolved*(applyStateDir: string; target: SystemProfile;
                             host: LiveHost = LiveHost();
                             pointer = AddonStateDirPointer;
                             pointerOwner = 0): seq[string] =
  ## A full apply's fixing path, before its commit (the owner decision "yes,
  ## same as 175", A13 review round 12, M2): in each add-on state directory
  ## the apply guards, what its generation resolves of the record of
  ## triggers to restart is started and confirmed
  ## (``startResolvedRestartEntries``), under the host apply lock the apply
  ## holds. Returns the problems, each an error of the apply.
  when mutated("full-apply-fixing-skips-starts"):
    # FALSIFYING MUTATION: a full apply commits a resolution without
    # starting what it resolved.
    return
  for dir in guardStateDirs(applyStateDir, pointer, pointerOwner):
    if not hasTriggersToRestart(dir): continue
    for pr in startResolvedRestartEntries(dir, fullApplyRecordProfile(target),
                                          host):
      result.add(dir & ": " & pr)

proc fullApplyCommitted*(applyStateDir: string; target: SystemProfile;
                         clean: bool; pointer = AddonStateDirPointer;
                         pointerOwner = 0) =
  ## Once a full apply has committed: the entries its generation resolves
  ## leave the record -- only when the apply is ``clean``; one with an error
  ## (a resolved trigger that did not start among them) clears nothing (A13
  ## review round 12, M2).
  when not mutated("full-apply-clears-with-errors"):
    # FALSIFYING MUTATION (when absent): an apply with errors clears too.
    if not clean: return
  for dir in guardStateDirs(applyStateDir, pointer, pointerOwner):
    try: discard clearResolvedRestartEntries(dir, fullApplyRecordProfile(target))
    except CatchableError: discard

proc installPendingSwitchGuard*(recover: SwitchRecovery = nil;
                                pointer = AddonStateDirPointer;
                                pointerOwner = 0) =
  ## Make every `runInfraApply` on this host run `checkPendingSwitches`
  ## before it mutates anything (ReproOS Add-On Mode §7.7).
  var r = recover
  if r == nil:
    r = proc (dir: string): RecoveryOutcome {.closure, gcsafe.} =
      {.cast(gcsafe).}:
        # The check sweeps once itself, after every marker is decided.
        recoverPendingSwitch(dir, atBoot = false, sweep = false)
  pendingSwitchGuard = proc (applyStateDir: string; target: SystemProfile;
                            hasTarget: bool):
      tuple[ok: bool; why: string; notes: seq[string]; sweepDone: bool] {.
        closure, gcsafe.} =
    {.cast(gcsafe).}:
      checkPendingSwitches(applyStateDir, r, pointer = pointer,
        pointerOwner = pointerOwner,
        target = fullApplyRecordProfile(target), hasTarget = hasTarget)
  pendingSwitchStartResolved = proc (applyStateDir: string;
                                     target: SystemProfile): seq[string]
      {.closure, gcsafe.} =
    {.cast(gcsafe).}:
      fullApplyStartResolved(applyStateDir, target, pointer = pointer,
                             pointerOwner = pointerOwner)
  pendingSwitchCommitted = proc (applyStateDir: string; target: SystemProfile;
                                 clean: bool) {.closure, gcsafe.} =
    {.cast(gcsafe).}:
      fullApplyCommitted(applyStateDir, target, clean, pointer = pointer,
                         pointerOwner = pointerOwner)

installPendingSwitchGuard()

proc renderReassert*(r: ReassertReport): string =
  result = "repro-addon reassert: " & r.status & "\n"
  for x in r.recovery: result.add("  recovery: " & x & "\n")
  for f in r.findings: result.add("  " & f & "\n")
  for n in r.notes: result.add("  note: " & n & "\n")

const QuarantinedFinding = " is quarantined "
  ## How ``checkCurrent`` words a store object in use that verification
  ## quarantined.

proc storeFindings*(findings: openArray[string]):
    seq[tuple[trigger: string; found: seq[string]]] =
  ## The re-assert's store findings grouped under the DET-AO-5 trigger that
  ## names what happened (spec §10.4): a quarantined object -- present, its
  ## bytes other than at realisation -- is ``store-digest-mismatch``; an
  ## absent object or store is ``store-object-missing``. Empty groups are
  ## left out.
  var missing, altered: seq[string]
  for f in findings:
    if not ("store object" in f or ("the store " & StoreRoot) in f): continue
    when mutated("reassert-store-trigger-missing"):
      missing.add(f)    # FALSIFYING BUILD: session 1's single trigger
    else:
      if QuarantinedFinding in f: altered.add(f) else: missing.add(f)
  if missing.len > 0: result.add(("store-object-missing", missing))
  if altered.len > 0: result.add(("store-digest-mismatch", altered))

proc recordReassertEvidence*(r: ReassertReport; stateDir: string;
                             atBoot: bool; site = defaultSite(DefaultStateDir);
                             bootIdPath = "/proc/sys/kernel/random/boot_id") =
  ## The re-assert's evidence record (DET-AO-4): one per run, a detection
  ## when the result is ``drift`` or ``degraded``, with the boot id so the
  ## off-host check can require one per boot (DET-AO-8). A missing store
  ## object is also a store-integrity detection (DET-AO-5). Never raises.
  var site = site
  site.stateDir = stateDir
  let boot = try: readFile(bootIdPath).strip()
             except IOError, OSError: ""
  let fields = @[("status", r.status), ("bootId", boot),
                 ("purpose", if atBoot: "boot" else: "operator"),
                 ("count", $r.findings.len),
                 ("message", (r.recovery & r.findings).join("; "))]
  try:
    discard recordEvidence(EvidenceEvent(detector: edReassert,
      category: (if r.status in ["drift", "degraded"]: ecDetection
                 else: ecAudit),
      trigger: r.status, kind: "reassert-" & r.status, fields: fields,
      attest: true), site)
    for (trigger, found) in storeFindings(r.findings):
      discard recordEvidence(EvidenceEvent(detector: edStore,
        category: ecDetection, trigger: trigger,
        fields: @[("bootId", boot), ("message", found.join("; "))],
        attest: true), site)
  except CatchableError as e:
    stderr.write("repro-addon: cannot write the re-assert's evidence " &
      "record: " & e.msg & "\n")

var lateKeyNoFollow {.importc: "O_NOFOLLOW", header: "<fcntl.h>".}: cint
proc cRename(src, dst: cstring): cint {.importc: "rename", header: "<stdio.h>".}

proc writePublicHalf(pubPath, pubHex: string) =
  ## ``pubPath`` holding exactly ``pubHex``, ``0444``: written beside it
  ## (``O_EXCL | O_NOFOLLOW``) and renamed over it, so a stale or foreign
  ## file -- or a symbolic link -- at ``pubPath`` is replaced, never
  ## written through.
  let tmp = pubPath & ".new-" & $getCurrentProcessId()
  discard posix.unlink(tmp.cstring)
  let fd = posix.open(tmp.cstring,
                      O_WRONLY or O_CREAT or O_EXCL or lateKeyNoFollow, Mode(0o444))
  if fd < 0: raiseOSError(osLastError(), tmp)
  let line = pubHex & "\n"
  if posix.write(fd, unsafeAddr line[0], line.len) != line.len:
    discard posix.close(fd)
    discard posix.unlink(tmp.cstring)
    raiseOSError(osLastError(), tmp)
  discard fsync(fd)
  discard posix.close(fd)
  if cRename(tmp.cstring, pubPath.cstring) != 0:
    let err = osLastError()
    discard posix.unlink(tmp.cstring)
    raiseOSError(err, pubPath)

proc ensureLateKeyPair*(keyPath, pubPath: string):
    tuple[pubHex: string; created, pubRewritten: bool] =
  ## The deferred recipient key at ``keyPath`` -- created when missing,
  ## ``0400``, never replacing one (``ensureRecipientKeyFile``) -- and its
  ## public half at ``pubPath``, always DERIVED from the key: a
  ## ``recipient.pub`` that is missing, or that is not the key's (a key
  ## removed while its ``.pub`` stayed, a hand edit), is rewritten, so the
  ## half an operator registers is never one no key on the host matches.
  result.created = not fileExists(keyPath)
  let key = ensureRecipientKeyFile(keyPath)
  result.pubHex = peerAuth.publicKeyHex(key.publicKey)
  var current = ""
  if fileExists(pubPath) and not symlinkExists(pubPath):
    try: current = readFile(pubPath).strip()
    except IOError: current = ""
  if current != result.pubHex:
    result.pubRewritten = fileExists(pubPath) or symlinkExists(pubPath)
    writePublicHalf(pubPath, result.pubHex)

proc createLateRecipientKey*(stateDir: string): seq[string] =
  ## A host bootstrapped with ``--defer-recipient-key`` (an image's assembly
  ## boot, spec §6.5.2) creates its own secrets recipient key here, at its
  ## first real boot, so no image ever carries one: generated on the host,
  ## ``0400`` from the start and never replacing a key, its public half
  ## beside it and always the key's own (``ensureLateKeyPair``). Not during
  ## the assembly boot itself (``ImageAssemblyDir`` present). Every later
  ## boot reports the public half again: an operator reads it from this
  ## unit's journal, which a distribution may keep in RAM only (Raspberry
  ## Pi OS). Returns the notes for the report; raises on a failure, which
  ## the caller reports.
  let ledgerPath = ledgerCopyPath(stateDir)
  if not fileExists(ledgerPath): return
  var deferred = false
  for e in readLedger(ledgerPath).entries:
    if e.class == lcLateKey and e.path == RecipientKeyPath: deferred = true
  if not deferred: return
  if dirExists(ImageAssemblyDir):
    return @["recipient key: deferred; this is an image's assembly boot, " &
             "which creates none"]
  let k = ensureLateKeyPair(RecipientKeyPath, RecipientPubPath)
  if k.pubRewritten:
    result.add("recipient key: " & RecipientPubPath & " was not the key's " &
      "public half; rewritten from the key")
  if not k.created:
    result.add("recipient key: this host's own; public half " & k.pubHex)
    return
  result.add("recipient key: created this host's own; public half " & k.pubHex)
  discard recordEvidence(EvidenceEvent(detector: edBootstrap,
    category: ecAudit, trigger: "recipient-key", kind: "recipient-key",
    fields: @[("recipientKey", k.pubHex), ("path", RecipientKeyPath)]),
    defaultSite(stateDir))

proc runAddonReassert*(stateDir = DefaultStateDir; atBoot = false;
                       driver: CollisionDriver = nil;
                       bootConfirm = false): ReassertReport =
  ## Recover, check, report. Never raises: every failure is a finding.
  result.status = "ok"
  try:
    let rec = recoverPendingSwitch(stateDir, atBoot, driver, bootConfirm)
    result.recovery = rec.lines
    # The sweep's report (spec §7.2): what it deleted, and an
    # `EAddOnSnapshotLeft` line for each it could not. Neither is drift of
    # the host's configuration, so neither changes the status.
    result.notes.add(rec.swept)
    if rec.deferred:
      # Mid-switch: the live state is the switch's, not drift. Report and
      # leave the check to the run after the switch.
      result.status = "deferred"
      try:
        createDir(stateDir / "addon")
        writeFileAtomic(reassertReportPath(stateDir),
          "time\t" & $now().utc & "\n" & renderReassert(result), 0o600)
      except CatchableError:
        discard
      return
    if not rec.resolved:
      result.status = "degraded"
    elif rec.lines.len > 0:
      result.recovery.add(startCommittedUnits(stateDir, noBlock = atBoot))
  except CatchableError as e:
    result.recovery.add("recovery failed: " & e.msg)
    result.status = "degraded"
  # §13 decision 187: at boot, a missing egress table (a flush while the
  # observer was active) is converged by reloading the observer unit,
  # before the ledger is checked.
  if atBoot and not mutated("reassert-skips-egress-reload"):
    try:
      let lp = ledgerCopyPath(stateDir)
      if fileExists(lp):
        result.notes.add(convergeEgressTable(readLedger(lp)))
    except CatchableError as e:
      result.notes.add("the egress table was not checked: " & e.msg)
  try:
    checkCurrent(stateDir, result)
  except CatchableError as e:
    result.findings.add("degraded: " & e.msg)
    result.status = "degraded"
  # A deferred recipient key (spec §6.5.2): the host's own, created once.
  try:
    result.notes.add(createLateRecipientKey(stateDir))
  except CatchableError as e:
    result.findings.add("degraded: cannot create the deferred recipient " &
      "key: " & e.msg)
    result.status = "degraded"
  # --- Step 3 (milestone A7): secrets. BEGIN A7 hook -------------------
  let sec = reassertSecrets(stateDir, defaultSecretsLayout())
  result.notes.add(sec.notes)
  result.findings.add(sec.findings)
  if sec.status == "degraded":
    result.status = "degraded"
  elif sec.status == "drift" and result.status == "ok":
    result.status = "drift"
  # --- END A7 hook -----------------------------------------------------
  try:
    createDir(stateDir / "addon")
    writeFileAtomic(reassertReportPath(stateDir),
      "time\t" & $now().utc & "\n" & renderReassert(result), 0o600)
  except CatchableError:
    discard
  recordReassertEvidence(result, stateDir, atBoot)

# ---------------------------------------------------------------------------
# The guard's verbs: `revert-network` (the timer's) and `confirm`.
# ---------------------------------------------------------------------------

proc runRevertNetwork*(stateDir, previous, attempt, reason: string): int =
  ## ``repro system addon revert-network <previous> --attempt <id>
  ## [--reason <text>]``: what a guard timer runs, from the out-of-store
  ## copy ``/var/lib/repro/bin/repro`` (spec §4.5 step 4, "revert-network,
  ## when its timer fires"):
  ##
  ## 1. arm the successor (10 s, decision 109) before waiting for anything;
  ## 2. take the guard lock (blocking); with no marker of this attempt, or
  ##    a ``disarmed`` one, stop the successor and exit 0 changing nothing
  ##    else; otherwise name the successor as the current timer;
  ## 3. on ``armed``: write ``fired`` with its own reason ("guard timer
  ##    fired", or ``--reason`` for a fresh timer) and put the previous
  ##    generation's network objects back from the guard's record -- no
  ##    store needed;
  ## 4. try the host apply lock without waiting: with it (the owner is
  ##    dead), complete the revert as recovery does, which stops the
  ##    attempt's timers last; without it, or when the revert cannot
  ##    complete (the store unreadable), leave the successor armed.
  ##
  ## Never refuses: always exit 0, everything said on stdout (the journal).
  let own = ownGuardUnit()
  let tag = if own.len > 0: own else: "revert-network"
  proc say(s: string) = stdout.writeLine(tag & ": " & s)
  # 1.
  # Verified and repaired first, as before every arm (decision 128): the
  # successor runs the copy this process runs from, and a stale or
  # damaged copy is rewritten (atomically) from the store's add-on binary.
  let (succ, verified) = armVerifiedGuardTimer(stateDir, attempt, previous,
                                               reason, SuccessorIntervalSec)
  if verified.len > 0: say(verified)
  if succ.problem.len > 0:
    say(succ.problem & "; going on with no successor (§13 decisions 125, 126)")
  else:
    say("armed the successor " & succ.unit & " (" & $SuccessorIntervalSec & " s)")
  seamPause(stateDir, "revert-network-before-lock")
  # 2-3.
  var before = ""
  let firedReason = if reason.len > 0: reason else: GuardTimerReason
  let u = updateGuardedMarker(stateDir, attempt,
    proc (m: var PendingMarker): bool =
      before = m.guard
      if m.guard == "disarmed": return false
      if succ.unit.len > 0: m.guardTimer = succ.unit
      if m.guard == "armed":
        m.guard = "fired"
        m.guardReason = firedReason
      true)
  if not u.found or before == "disarmed":
    if succ.unit.len > 0: stopGuardUnit(succ.unit)
    say((if not u.found: "no pending marker names attempt " & attempt
         else: "the guard of attempt " & attempt & " is disarmed") &
        "; stopped the successor, changed nothing else")
    return 0
  if before == "armed":
    say("the guard of attempt " & attempt & " fired (" & firedReason & ")")
    try:
      let problems = restoreNetworkObjects(readGuardRecord(stateDir), stateDir)
      if problems.len == 0:
        say("restored the previous generation's network objects")
      for p in problems: say("network restore: " & p)
    except CatchableError as e:
      say("network restore: the guard record is unreadable: " & e.msg)
  else:
    say("the guard of attempt " & attempt & " is " & before &
        "; its network restore is done or the reverting actor's")
  seamPause(stateDir, "revert-network-mid-revert")
  # 4.
  var (hostLock, holder, _) = tryAcquireHostApplyLock("network guard revert")
  if holder.len > 0:
    say("the host apply lock is held (" & holder & "); the successor stays " &
        "armed")
    return 0
  defer: hostLock.release()
  let r = recoverPendingSwitch(stateDir, atBoot = false)
  for l in r.lines: say(l)
  if not r.resolved:
    say("the revert did not complete; the successor stays armed")
  0

proc runConfirm*(stateDir, generation: string): int =
  ## ``repro system addon confirm <gen>`` (spec §4.5 step 3): from an SSH
  ## session created after the switch wrote its last network object
  ## (logind's creation time, threat model T55) and from an address the
  ## host does not hold itself, confirm the pending network generation;
  ## the watching apply disarms on it once every invariant holds.
  if not hasPendingMarker(stateDir):
    stderr.writeLine("confirm: no switch is pending")
    return 2
  let m = readPendingMarker(stateDir)
  if m.guardAttempt.len == 0 or m.guard != "armed":
    stderr.writeLine("confirm: the pending switch has no armed network " &
      "guard (" & (if m.guard.len > 0: m.guard else: "none") & ")")
    return 2
  if generation != m.attempt:
    stderr.writeLine("confirm: the pending network generation is " &
      (if m.attempt.len > 0: m.attempt else: "(not yet allocated)") &
      ", not " & generation)
    return 2
  let s = readLogindSession(sessionOfPid(getCurrentProcessId()))
  let host = observeHostNetwork()
  let why = if host.ok:
              confirmProblem(s, m.guardWrittenMono, hostAddressTexts(host))
            else:
              "the host's addresses cannot be read (" & host.why & ")"
  if why.len > 0:
    stderr.writeLine("confirm: refused: " & why & "; the switch is not " &
      "confirmed (spec §4.5 step 3)")
    return 1
  writeConfirm(stateDir, m.guardAttempt, s)
  stdout.writeLine("confirm: generation " & generation & " confirmed from " &
    "SSH session " & s.id & " (" & s.remoteHost & "); the apply disarms " &
    "the guard once every invariant holds")
  0
