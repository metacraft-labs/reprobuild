## The add-on's secrets operations (ReproOS Add-On Mode §10.3, §7.7 step 3):
## what the operator runs, what the deploy agent's tick calls, and what the
## re-assert unit does at boot. The mechanics -- the key check, the retained
## envelope, the private no-follow materialisation, the rotation -- are
## ``addon_secrets``; this module adds the host's locks, the ledger and the
## current generation around them.
##
##   repro system addon secret put --service S --name N [--target T] < bytes
##       Seal one secret on the host to the host's own recipient key (the
##       operator path of §10.3: the plaintext arrives on stdin, never in an
##       argument or a file), merge it into the retained envelope and
##       re-materialise the current generation's secrets.
##   repro system addon rotate-recipient-key
##       Generate the next recipient key and print its public half (CRED-2).
##   (the deploy agent's tick, ``agent_split``, uses ``acceptSealedSection``
##   as its secrets sink and ``tickApply`` around its apply)
##
## Every write here holds the host-wide apply lock and the state
## directory's apply lock, the same two the switch takes, so a secret is
## never re-materialised under a running switch.

import std/[os, posix, strutils, tables]

import repro_core/host_apply_lock
import repro_infra
import repro_infra/apply_lock
import repro_infra/state_dir
import repro_infra/start_holds
import repro_infra/carried_state

import repro_deploy_agent/agent
import repro_deploy_agent/manifest
import repro_deploy_agent/secrets as agentSecrets
import repro_deploy_agent/tick_record
import repro_deploy_agent/tick_status
import repro_infra/addon_diagnostics
import repro_peer_cache/auth as peerAuth

import ./addon_apply
import ./addon_secrets
import ./apt_hook
import ./effective_floor
import ./fingerprint
import ./generation0
import ./host_exec
import ./ledger
import ./mutations
import ./preflight
import ./seams
import ./pending_plan
import ./static_tree
import ./switch
import ./transitions

template withSecretsLocks*(stateDir, what: string; body: untyped) =
  ## The switch's two locks, in the switch's order (host first).
  var hostLock = acquireHostApplyLock(what)
  try:
    var ownLock = false
    if applyLockOwner(stateDir) != getCurrentProcessId():
      let acq = tryAcquireApplyLock(stateDir)
      if not acq.acquired:
        raise newException(AddonSecretsFailed, what & ": another apply " &
          "holds the lock: " & describeApplyLockHolder(stateDir, acq))
      ownLock = true
    try:
      body
    finally:
      if ownLock: releaseApplyLock(stateDir)
  finally:
    hostLock.release()

proc currentGenerationProfile(stateDir: string): SystemProfile =
  ## The operator profile the current generation applied (empty on a host
  ## with no generation yet).
  let current = readCurrentGenerationId(stateDir)
  var text = ""
  if current.len > 0:
    let g = generationProfiles(stateDir, current)
    if g.found: text = g.user
  if text.len == 0 and fileExists(userProfilePath(stateDir)):
    text = readFile(userProfilePath(stateDir))
  if text.len > 0: parseSystemProfile(text, stored = true) else: SystemProfile()

proc composedLiveProfile*(ownText, userText: string; stateDir = ""):
    SystemProfile =
  ## The profile a ``secret put`` judges its consumers in: the generation's
  ## own resources and its user resources together, as the switch composes
  ## them (``runAddonApply``'s ``composed``), the user profile parsed as it
  ## was installed (``parseStoredUserProfile``). A credential consumer
  ## starts ``repro-addon-secrets.service``, which only the add-on's own
  ## profile defines: judged in the user profile alone it reaches
  ## everything, so the carried-state check never judges it (A13 review
  ## round 15, the first measurement of §13 decision 190).
  let user = if userText.len > 0: parseStoredUserProfile(userText, stateDir)
             else: SystemProfile()
  when mutated("secret-put-user-profile-only"):
    # FALSIFYING MUTATION: the user profile alone, as first landed.
    return user
  let own = if ownText.len > 0: parseSystemProfile(ownText) else: SystemProfile()
  SystemProfile(addOn: user.addOn, resources: own.resources & user.resources,
                secretFiles: user.secretFiles)

proc currentGenerationLiveProfile(stateDir: string): SystemProfile =
  ## ``composedLiveProfile`` of the current generation (its user profile
  ## alone for a generation applied before its own profile was kept).
  let current = readCurrentGenerationId(stateDir)
  var own, user = ""
  if current.len > 0:
    let g = generationProfiles(stateDir, current)
    if g.found:
      own = g.own
      user = g.user
  if user.len == 0 and fileExists(userProfilePath(stateDir)):
    user = readFile(userProfilePath(stateDir))
  composedLiveProfile(own, user, stateDir)

proc currentSecretDecls*(stateDir: string): seq[SecretFileDecl] =
  ## The current generation's ``secrets.secretFile`` declarations.
  currentGenerationProfile(stateDir).secretFiles

proc currentEnvelope*(stateDir: string; l: SecretsLayout): string =
  ## The envelope the current generation materialises from: its own copy,
  ## or -- for a generation committed before copies were kept -- the latest.
  let current = readCurrentGenerationId(stateDir)
  when mutated("secrets-single-retained-envelope"):
    return latestEnvelopePath(l)
  if current.len > 0 and fileExists(generationEnvelopeOf(stateDir, current)):
    generationEnvelopeOf(stateDir, current)
  else:
    latestEnvelopePath(l)

proc acceptSealedSection*(stateDir: string; l: SecretsLayout;
                          m: DeployManifest): string =
  ## The deploy agent's ``secretsSink`` on an add-on host: the section must
  ## open with the host's checked key and carry every entry the manifest's
  ## profile declares; then it is staged for the apply that follows
  ## (``stageEnvelope``). Nothing the host runs changes here: the apply's
  ## commit promotes it, a failed apply discards it. "" when staged, else
  ## why not (the tick reports ``aoSecretsFailed`` and applies nothing).
  try:
    var decls: seq[SecretFileDecl]
    try:
      decls = parseSystemProfile(m.profileText).secretFiles
    except CatchableError:
      discard        # the apply refuses an unreadable profile itself
    withSecretsLocks(stateDir, "staging a sealed secrets section"):
      stageEnvelope(l, RetainedEnvelope(target: m.target, sealed: m.secrets),
                    decls)
      # The declarations the apply will materialise are the stored
      # profile's -- the manifest's plus those of any unit the switch would
      # keep in place as drift -- so the switch's own plan decides whether
      # the staged section serves them (it writes nothing), and a section
      # that does not is refused here, as aoSecretsFailed, and discarded.
      try:
        discard runAddonApply(AddonApplyOptions(stateDir: stateDir,
          hostIdentity: readHostname(), userProfileText: m.profileText,
          planOnly: true, secretsEnvelope: stagedEnvelopePath(l)))
      except AddonSecretsFailed as e:
        discardStaged(l)
        raise e
      except CatchableError:
        discard   # not a secrets refusal: the apply reports it
    ""
  except CatchableError as e:
    e.msg

type ConsumerPlan = object
  exclusive, restart, pending: seq[string]

proc planConsumers(stateDir: string; services: seq[string]): ConsumerPlan =
  ## How the running units of the current generation that load a credential
  ## of ``services`` take the change (they read credentials at start), by
  ## the switch's own rule (§7.3): an exclusive unit -- the field or its
  ## content's ``X-Repro-Exclusive=true`` -- is stopped and confirmed
  ## exited before the secret changes and started after; another is
  ## restarted after; one with ``restartIfChanged = false`` is left, and the
  ## re-assert unit reports it until it restarts.
  for r in currentGenerationProfile(stateDir).resources:
    if r.kind != srkSystemdSystemUnit or r.suCredentials.len == 0 or
        credentialServiceOf(r.suName) notin services:
      continue
    let exclusive = isExclusiveUnit(r)
    if not (unitIsActive(r.suName) or
            (exclusive and unitAliveness(r.suName) != uaEmpty)):
      continue
    if r.suRestartHeld: result.pending.add(r.suName)
    elif exclusive: result.exclusive.add(r.suName)
    else: result.restart.add(r.suName)

proc secretPutJudged*(starts: openArray[string];
                      liveUnits: openArray[string]): seq[string] =
  ## The consumers a ``secret put`` starts or restarts (``starts``) that the
  ## carried-state cross-check judges (``liveUnits``, from
  ## ``carried_state.liveReachUnits``): each one, or an instance of a
  ## template among them (§13 decision 152's mapping). Empty when no carried
  ## state is on the host, which leaves ``liveUnits`` empty.
  when mutated("secret-put-unjudged"):
    # FALSIFYING MUTATION: a put restarts its consumers on whatever systemd
    # has loaded, as before the owner's decision of 2026-11-25.
    return
  for u in starts:
    if heldBy(u, liveUnits) and u notin result: result.add(u)

proc secretPutLiveProblems*(judged: openArray[string]; p: SystemProfile;
    show: proc (unit: string): Table[string, string] {.closure.};
    reload: proc () {.closure.};
    running: proc (tmpl: string): seq[string] {.closure.} = nil): seq[string] =
  ## A ``secret put`` treated as a switch for §11.1 (the owner's decision of
  ## 2026-11-25, "treat as a switch"): after the caller held ``judged``,
  ## systemd is reloaded and each is judged as systemd loaded it
  ## (``liveReachProblems``, shared with every switch). A problem refuses
  ## the put before any consumer is stopped or started.
  if judged.len == 0: return
  reload()
  liveReachProblems(judged, p, show, "/", running)

proc addEntry*(l: SecretsLayout; path, entry: string; content: LockedBytes;
              target: string; createIfAbsent: bool): string =
  ## Re-seal the envelope at ``path`` with ``entry`` added or replaced, to
  ## the key that opens it (the current key when there is no envelope and
  ## ``createIfAbsent``). The new payload is built in a locked buffer from
  ## the opened one and ``content`` (itself locked), and sealed in place.
  ## Returns the target it was sealed for, "" when nothing was there.
  let (present, env) = readEnvelopeFile(l, path)
  if not present and not createIfAbsent: return ""
  var opened: OpenedEnvelope
  var tgt = target
  var sealTo: PublicKeyBytes
  if present:
    if target.len > 0 and target != env.target:
      raise newException(AddonSecretsFailed, "secret put: the envelope at " &
        path & " is sealed for target '" & env.target & "', not '" &
        target & "'")
    tgt = env.target
    opened = openEnvelope(l, env)
    let keyPath = if opened.byNextKey: nextRecipientKeyPath(l)
                  else: recipientKeyPath(l)
    sealTo = derivePublicKey(loadRecipientKeyChecked(keyPath, l.owner))
  else:
    if tgt.len == 0: tgt = readHostname()
    sealTo = derivePublicKey(loadRecipientKeyChecked(recipientKeyPath(l),
                                                     l.owner))
  var parts: seq[tuple[path: string; mode: uint32; data: pointer; len: int]]
  var replaced = false
  for e in opened.entries:
    if e.path == entry:
      parts.add((entry, uint32(SecretFileMode), content.toPtr, content.len))
      replaced = true
    else:
      parts.add((e.path, e.mode, opened.buf.toPtr(e.off), e.len))
  if not replaced:
    parts.add((entry, uint32(SecretFileMode), content.toPtr, content.len))
  var payload = encodeLocked(l, parts)
  writeEnvelopeFile(l, path, sealLocked(sealTo, tgt, payload))
  tgt

proc readLockedFd*(l: SecretsLayout; fd: cint; what: string): LockedBytes =
  ## Everything readable from ``fd`` (stdin) into a buffer locked in RAM,
  ## never through a string; at most ``MaxPlaintextBytes`` (exactly that
  ## many is accepted: the buffer grows one byte past the cap, so the read
  ## that finds EOF has room, and only a byte beyond the cap refuses).
  ## The envelope the secret goes into is bounded separately, as a whole
  ## (``encodeLocked``).
  const limit = MaxPlaintextBytes + 1
  result = newLockedBytes(0, requireLock = l.lockPlaintext)
  while true:
    if result.len > MaxPlaintextBytes:
      raise newException(AddonSecretsFailed, what & " is larger than " &
        $MaxPlaintextBytes & " bytes")
    if result.len == result.capacity:
      grow(result, min(limit, 2 * result.capacity), l.lockPlaintext)
    let n = posix.read(fd, addr result.data[result.len],
                       result.capacity - result.len)
    if n < 0:
      if errno == EINTR: continue
      raise newException(AddonSecretsFailed, "cannot read " & what & ": " &
        osErrorMsg(osLastError()))
    if n == 0: break
    result.len += n

proc secretPut*(stateDir: string; l: SecretsLayout; service, name: string;
                content: LockedBytes; target = ""): seq[string] =
  ## ``repro system addon secret put``: seal ``content`` as the entry
  ## ``<service>/<name>`` to the host's own recipient key, merged into the
  ## latest envelope and into the current generation's own copy (the other
  ## entries are kept), then re-materialise the current generation's
  ## secrets and take the change into its running consumers. On a host the
  ## deploy agent drives, the producer's next section replaces the latest
  ## envelope whole, so a put entry lasts there only until the producer's
  ## next generation, unless the producer seals it too (spec §10.3).
  if not isSafeSecretComponent(service) or not isSafeSecretComponent(name):
    raise newException(AddonSecretsFailed, "secret put: --service and " &
      "--name must each be one path segment of letters, digits, '.', '-' " &
      "or '_', at most 64 bytes, not starting with '.'")
  guardPlaintext(l)
  withSecretsLocks(stateDir, "repro system addon secret put"):
    # The seam build can hold this process here, with the secret in its
    # heap, while a gate puts the guest under memory pressure.
    seamPause(stateDir, "secrets-holding-plaintext")
    discard reconcileRotation(l, ledgerCopyPath(stateDir))
    let entry = secretEntryPath(service, name)
    let tgt = addEntry(l, latestEnvelopePath(l), entry, content, target,
                       createIfAbsent = true)
    result.add("sealed " & entry & " into " & latestEnvelopePath(l) &
               " (target " & tgt & ")")
    let current = readCurrentGenerationId(stateDir)
    if current.len > 0:
      let copy = generationEnvelopeOf(stateDir, current)
      if addEntry(l, copy, entry, content, tgt, createIfAbsent = false).len > 0:
        result.add("sealed " & entry & " into " & copy)
    let decls = currentSecretDecls(stateDir)
    var declared = false
    for d in decls:
      if secretEntryPath(d.service, d.name) == entry: declared = true
    if not declared:
      result.add("note: the current generation declares no " &
        "secrets.secretFile for " & entry & "; it is not materialised")
    let source = currentEnvelope(stateDir, l)
    let changes = plannedSecretChanges(l, decls, source)
    let plan = planConsumers(stateDir, changes)
    # With carried state on the host a put is a switch for §11.1 (§13
    # decision 190): the consumers it will start or restart that the
    # carried-state cross-check judges are held, systemd is reloaded, and
    # each is judged as systemd loaded it; one loaded unconfined refuses
    # the put (ECarriedStatePending) before any consumer is stopped or
    # started, the holds kept, as a refused switch keeps them. The sealed
    # entry stays sealed and is materialised by the next switch, which
    # judges its consumers in turn.
    let judgeProfile = currentGenerationLiveProfile(stateDir)
    let judged = secretPutJudged(plan.exclusive & plan.restart,
      liveReachUnits(judgeProfile, CarriedStateDir, "/"))
    var putHolds: seq[string]
    if judged.len > 0:
      putHolds = writeHolds(judged, StartHoldName, StartHoldText)
      let problems = secretPutLiveProblems(judged, judgeProfile,
        proc (u: string): Table[string, string] = showUnit(u),
        proc () = daemonReload(),
        proc (t: string): seq[string] = hostRunningInstances(t))
      if problems.len > 0:
        raise newException(ECarriedStatePending, "secret put: " &
          entry & " is sealed but not materialised, and no consumer was " &
          "stopped or restarted: " & problems.join("; ") & " (§11.1: a " &
          "secret put judges its consumers as a switch does; the holds stay " &
          "until a switch's check passes)")
      # Passed: the holds go, and systemd is reloaded so the starts below
      # are not held, as a switch releases its holds after its check.
      removeHolds(putHolds)
      daemonReload()
    var stopped: seq[string]
    try:
      for u in plan.exclusive:
        stopExclusive(u)
        stopped.add(u)
        result.add(u & ": stopped and confirmed exited (exclusive)")
      discard materialiseFromEnvelope(l, decls, source)
    except CatchableError:
      # The exclusive units this put stopped are started again (confirmed
      # exited first, as the switch does) before the failure is reported:
      # a failed put must not leave a service down.
      for u in stopped:
        try:
          confirmExited([u], u)
          startUnit(u)
        except CatchableError as e2:
          stderr.writeLine("repro system addon secret put: restarting " & u &
                           " failed: " & e2.msg)
      raise
    if changes.len > 0:
      result.add("materialised: " & changes.join(", "))
    for u in plan.exclusive:
      confirmExited([u], u)
      startUnit(u)
      result.add(u & ": started")
    for u in plan.restart:
      restartUnit(u)
      result.add(u & ": restarted")
    for u in plan.pending:
      result.add(u & ": restart pending (restartIfChanged = false); the " &
        "re-assert unit reports it until the unit restarts")

proc retryPendingSecretsCommit*(stateDir: string; l: SecretsLayout) =
  ## A committed switch whose secrets were not yet kept (its record is still
  ## there and no switch is pending): keep them now. Runs before a tick
  ## stages a new section over the staged path, and in the re-assert.
  ## A rotation that waited for a generation's copy is finished here too.
  if hasPendingMarker(stateDir): return
  let current = readCurrentGenerationId(stateDir)
  if readSecretsSource(stateDir).len > 0:
    commitSecretsOf(stateDir, l, current)
  else:
    finishRotationOf(stateDir, l, current)

proc tickApply*(stateDir: string; l: SecretsLayout; m: DeployManifest;
                apply: proc(o: AddonApplyOptions): AddonApplyResult):
    tuple[ok: bool; message: string] =
  ## The add-on tick's apply of ``m``: from the section it staged, when it
  ## carries one. When the apply did not commit, the staged section is
  ## discarded (it never changes what the host runs); when it committed,
  ## the commit promoted it -- or, if keeping it failed, it stays staged and
  ## its record stays, for ``retryPendingSecretsCommit``.
  let staged = if m.hasSecrets: stagedEnvelopePath(l) else: ""
  try:
    let r = apply(AddonApplyOptions(stateDir: stateDir,
      hostIdentity: readHostname(), userProfileText: m.profileText,
      secretsEnvelope: staged))
    result = (true, "generation " & r.generationId &
      (if r.drift.len > 0: "; " & $r.drift.len & " object(s) left as " &
         "actionable drift" else: ""))
  except EAddOnUnsupportedBase, EApplyNeedsOperator, EApplyRolledBack,
         EApplyFailedAtFloor:
    # Typed through to the agent: aoUnsupportedBase, exit 2 (spec §7.9);
    # aoOperatorAction, exit 2, for a generation only an operator may apply
    # (spec §10.1, *An agent apply never weakens the floor*); aoRolledBack,
    # the deployment quarantined (spec §9.2, A8). Folded into ``(false,
    # msg)`` they would read as a retryable aoApplyFailed.
    try: discardStaged(l)
    except CatchableError: discard
    raise
  except CatchableError as e:
    result = (false, e.msg)
    try: discardStaged(l)
    except CatchableError: discard

proc rotateKey*(stateDir: string; l: SecretsLayout):
    tuple[publicKeyHex: string; created: bool] =
  ## ``repro system addon rotate-recipient-key``.
  withSecretsLocks(stateDir, "repro system addon rotate-recipient-key"):
    discard reconcileRotation(l, ledgerCopyPath(stateDir))
    result = rotateRecipientKey(l)

proc unitStartedAt(unit: string): int64 =
  ## When the unit last became active (seconds since the epoch), 0 unknown.
  try:
    let r = runSystemctl(["show", "--timestamp=unix", "-p",
                          "ActiveEnterTimestamp", "--value", "--", unit])
    let v = r.output.strip()
    if r.exitCode == 0 and v.startsWith("@"):
      return parseBiggestInt(v[1 .. ^1])
  except CatchableError:
    discard
  0

type SecretsCheck* = object
  status*: string            ## ok | deferred | degraded | drift
  notes*: seq[string]
  findings*: seq[string]

proc reassertSecrets*(stateDir: string; l: SecretsLayout): SecretsCheck =
  ## Step 3 of the re-assert unit (§7.7): under the switch's two locks,
  ## taken without waiting -- a switch or a ``secret put`` that holds one
  ## materialises the secrets itself, so this run defers to it -- finish
  ## what a crash may have cut short (the commit's envelope copy and key
  ## retirement, a rotation's public half and ledger digests), then
  ## re-materialise the current generation's secrets from its own
  ## envelope, start again every unit that FAILED before the secrets it
  ## loads were materialised by this run, and report every running unit
  ## that loads credentials older than its secrets (a pending restart).
  ## Never raises.
  result.status = "ok"
  var (hostLock, holder, _) = tryAcquireHostApplyLock(
    "re-materialising secrets")
  if holder.len > 0:
    result.status = "deferred"
    result.notes.add("secrets: deferred, an apply holds the host apply " &
                     "lock (" & holder & ")")
    return
  defer: hostLock.release()
  var ownLock = false
  if applyLockOwner(stateDir) != getCurrentProcessId():
    let acq = tryAcquireApplyLock(stateDir)
    if not acq.acquired:
      result.status = "deferred"
      result.notes.add("secrets: deferred, an apply holds " & stateDir &
                       "'s lock")
      return
    ownLock = true
  defer:
    if ownLock: releaseApplyLock(stateDir)
  try:
    if not hasPendingMarker(stateDir):
      let kept = readSecretsSource(stateDir).len == 0
      # When a switch committed and did not keep its secrets (it died, or the
      # copy failed), this keeps them; it also finishes a rotation that waits.
      retryPendingSecretsCommit(stateDir, l)
      if not kept:
        result.notes.add("secrets: retried keeping the committed " &
                         "generation's envelope")
    for line in reconcileRotation(l, ledgerCopyPath(stateDir)):
      result.notes.add("secrets: " & line)
    let profile = currentGenerationProfile(stateDir)
    let changed = materialiseFromEnvelope(l, profile.secretFiles,
      currentEnvelope(stateDir, l), seamStateDir = stateDir)
    result.notes.add("secrets: " & $profile.secretFiles.len & " declared" &
      (if changed.len > 0: ", materialised for " & changed.join(", ") else: ""))
    for r in profile.resources:
      if r.kind != srkSystemdSystemUnit or r.suCredentials.len == 0: continue
      let svc = credentialServiceOf(r.suName)
      if svc in changed and unitProperty(r.suName, "ActiveState") == "failed":
        # A consumer that failed for want of the secrets this run has just
        # put back -- the boot's secrets step deferred to an apply and the
        # unit started before anything materialised them -- is started
        # again, queued (`--no-block`): this runs on the boot path. A unit
        # that runs is left to the drift report below, and one that is
        # merely inactive stays so. An exclusive unit is started only by a
        # switch, which first confirms its predecessors exited (§7.3), so
        # here it is reported. A12 round-2 review.
        if isExclusiveUnit(r):
          result.findings.add("drift: " & r.suName & " failed before its " &
            "secrets were materialised; it is exclusive, so only an apply " &
            "starts it again")
          if result.status == "ok": result.status = "drift"
          continue
        try:
          if restartForChangedSecrets(r.suName, noBlock = true):
            result.notes.add("secrets: restarted " & r.suName & ", which " &
              "had failed before its secrets were materialised")
        except CatchableError as e:
          result.findings.add("degraded: secrets: restarting the failed " &
            r.suName & " failed: " & e.msg)
          result.status = "degraded"
        continue
      if not unitIsActive(r.suName): continue
      let since = unitStartedAt(r.suName)
      let newest = runDirMtimes(l, svc)
      if since > 0 and newest > since:
        result.findings.add("drift: " & r.suName & " runs with credentials " &
          "older than its secrets (they changed after it started); restart " &
          "it to load them")
        if result.status == "ok": result.status = "drift"
  except CatchableError as e:
    result.findings.add("degraded: secrets: " & e.msg)
    result.status = "degraded"

proc bootSecrets*(stateDir: string; l = defaultSecretsLayout()):
    tuple[ok: bool; line: string] =
  ## ``repro-addon-secrets.service`` (§7.7, §10.3): the current generation's
  ## secrets, re-materialised early in the boot and without waiting for
  ## anything slow -- the units that load them, and multi-user.target with
  ## them, are ordered after this. Both locks are tried once
  ## (``reassertSecrets``): an apply that holds one materialises its own
  ## generation's secrets, and waiting for it here would put that apply
  ## (or a recovery's confirm) on the base's boot path. The one exception
  ## is the state directory's lock left by a switch a crash killed in a
  ## previous boot (its recorded boot id is not this boot's): nothing
  ## holds it, whatever process its PID now names, so it is taken over, as
  ## the recovery would. Never raises.
  var tookStale = false
  try:
    let rec = readApplyLockRecord(stateDir)
    let boot = currentBootId()
    if rec.present and rec.bootId.len > 0 and boot.len > 0 and
        rec.bootId != boot and applyLockOwner(stateDir) != getCurrentProcessId():
      var policy = defaultApplyLockPolicy()
      policy.forceUnlock = true
      tookStale = tryAcquireApplyLock(stateDir, policy).acquired
  except CatchableError:
    discard
  defer:
    if tookStale: releaseApplyLock(stateDir)
  let r = reassertSecrets(stateDir, l)
  (r.status in ["ok", "drift", "deferred"],
   r.status & (if r.notes.len + r.findings.len > 0:
                 ": " & (r.notes & r.findings).join("; ") else: ""))

# ---------------------------------------------------------------------------
# Running where plaintext cannot be swapped.
# ---------------------------------------------------------------------------

proc hostHasSecrets*(l = defaultSecretsLayout()): bool =
  ## Whether this host keeps any sealed envelope (so an apply or a
  ## re-assert may open one). For root it is true as well when the
  ## generations' copies cannot be listed: there may be one. Another account
  ## is kept out of the state directory by its mode and opens none.
  if fileExists(latestEnvelopePath(l)) or fileExists(stagedEnvelopePath(l)):
    return true
  try: envelopeCopies(DefaultStateDir).len > 0
  except OSError: geteuid() == 0

proc reexecInNoSwapScope*(): int =
  ## Re-run this very command (same executable, same arguments, same stdin)
  ## in a transient scope of PID 1 with ``MemorySwapMax=0``, unless this
  ## process may already not swap. Returns -1 when the caller should go on
  ## (it is in such a group); otherwise it does not return on success
  ## (``execv``), and returns an exit status after printing why it could
  ## not. A process re-executed this way whose group may still swap is
  ## refused, never re-entered.
  # The plaintext itself is locked in RAM (``locked_buffer``) on every
  # host; the scope is defence in depth, and only where a cgroup v2 memory
  # controller makes ``MemorySwapMax=`` mean something.
  if not memoryControllerActive() or not processMaySwap(): return -1
  if getEnv(NoSwapScopeEnv) == "1":
    stderr.write("repro-addon: note: the scope's MemorySwapMax=0 did not " &
      "take (memory.swap.max is '" & ownCgroupSwapMax() & "'); the " &
      "plaintext is still locked in RAM\n")
    return -1
  var argv: seq[string]
  try:
    argv = noSwapScopeArgv(getAppFilename(), commandLineParams())
  except CatchableError as e:
    stderr.write("repro-addon: " & e.msg & "\n")
    return 1
  putEnv(NoSwapScopeEnv, "1")
  var cargs = allocCStringArray(argv)
  discard posix.execv(argv[0].cstring, cargs)
  deallocCStringArray(cargs)
  stderr.write("repro-addon: cannot run " & argv[0] & ": " &
    osErrorMsg(osLastError()) & "\n")
  1

# ---------------------------------------------------------------------------
# The CLI.
# ---------------------------------------------------------------------------

proc runSecretPutCommand*(service, name, target: string): int =
  ## ``repro system addon secret put --service S --name N [--target T]``;
  ## the secret is read from stdin, byte for byte.
  if service.len == 0 or name.len == 0:
    stderr.write("repro system addon secret put: --service and --name are " &
      "required\n")
    return 2
  let layout = defaultSecretsLayout()
  try:
    guardPlaintext(layout)   # before the plaintext is read
    let content = readLockedFd(layout, 0, "the secret on stdin")
    if content.len == 0:
      stderr.write("repro system addon secret put: no secret on stdin\n")
      return 2
    for line in secretPut(DefaultStateDir, layout, service, name, content,
                          target):
      stdout.write(line & "\n")
    0
  except CatchableError as e:
    stderr.write("repro system addon secret put: " & e.msg & "\n")
    1

proc runRotateRecipientKeyCommand*(): int =
  ## ``repro system addon rotate-recipient-key``.
  try:
    let r = rotateKey(DefaultStateDir, defaultSecretsLayout())
    stdout.write("next recipient public key: " & r.publicKeyHex & "\n")
    if not r.created:
      stdout.write("(a rotation was already pending; this is its key)\n")
    stdout.write("seal the next envelope to it; the current key is deleted " &
      "when the first envelope sealed to the new one opens\n")
    0
  except CatchableError as e:
    stderr.write("repro system addon rotate-recipient-key: " & e.msg & "\n")
    1

# ``repro system addon agent-tick`` moved to ``agent_split`` with milestone
# A8, beside the fetch and apply units it shares its apply with.
