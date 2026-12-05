## The generic reconciler: given a desired `seq[ResourceInstance]`, the
## recorded bindings from the previous generation, and options, drive
## each resource through its registered driver in dependency order.
##
## The seven-step algorithm of `Resources-And-State.md` is unchanged;
## only the per-type leaf operations move behind `driver.*`, dispatched
## by a `typeId` registry lookup rather than a closed `case kind`.
##
## The per-resource decision is a MINIMAL generic re-statement of the
## home lib's `decideAction` (which is coupled to the `Resource` union
## via `state.desired.kind` and `digestOfResource`, so not importable
## for `ResourceInstance`). It reuses the home lib's `ResourceActionKind`
## enum so both lanes emit the same action vocabulary.

import std/[tables, options, sets, algorithm, times]

from repro_home_generations/pointer import Digest256
from repro_home_resources/types import ObservedState, ResourceActionKind,
  rakNoOp, rakCreate, rakUpdate, rakReplace, rakDestroy, rakAdopt,
  rakDriftBlocked
import repro_resources/instance
import repro_resources/state_store

type
  ReconcileOptions* = object
    reconcileDrift*: bool
      ## When true, an operator-mutated (drifted) resource is converged
      ## with an update rather than emitting `rakDriftBlocked`.

  ResourceAction* = object
    ## The generic-lane planned action for one resource.
    address*: string
    typeId*: string
    kind*: ResourceActionKind
    summary*: string

  ReconcileResult* = object
    actions*: seq[ResourceAction]         ## in applied (topological) order
    bindings*: seq[ResourceBinding]       ## recorded bindings after apply

proc orderingEdges(inst: ResourceInstance): seq[string] =
  ## The full set of ordering edges for `inst`: bare structural
  ## `dependsOn` PLUS every leased-consumption `consumes[].address` (L2 —
  ## consuming a leased state implies depending on that state existing).
  ## De-duplicated so a leased dep that is also listed bare counts once.
  var seen = initHashSet[string]()
  result = @[]
  for dep in inst.dependsOn:
    if not seen.containsOrIncl(dep):
      result.add(dep)
  for ld in inst.consumes:
    if not seen.containsOrIncl(ld.address):
      result.add(ld.address)

proc topoOrder*(desired: seq[ResourceInstance]): seq[ResourceInstance] =
  ## Deterministic topological order by `dependsOn` AND leased `consumes`
  ## edges (both are resource addresses). Raises on an unknown dependency
  ## or a cycle. A bare `dependsOn`-only graph orders exactly as pre-L2.
  var byAddr = initTable[string, ResourceInstance]()
  for inst in desired:
    if byAddr.hasKey(inst.address):
      raise newException(ValueError,
        "duplicate resource address '" & inst.address & "'")
    byAddr[inst.address] = inst

  var ordered: seq[ResourceInstance] = @[]
  var visited = initHashSet[string]()
  var onStack = initHashSet[string]()

  proc visit(addrKey: string) =
    if addrKey in visited: return
    if addrKey in onStack:
      raise newException(ValueError,
        "dependency cycle involving resource '" & addrKey & "'")
    onStack.incl(addrKey)
    let inst = byAddr[addrKey]
    # Sort deps for a stable, reproducible order independent of the
    # authored `dependsOn` / `consumes` sequence order.
    var deps = orderingEdges(inst)
    deps.sort()
    for dep in deps:
      if not byAddr.hasKey(dep):
        raise newException(KeyError,
          "resource '" & addrKey & "' depends on unknown address '" &
          dep & "'")
      visit(dep)
    onStack.excl(addrKey)
    visited.incl(addrKey)
    ordered.add(inst)

  # Visit in a stable order (authored order) so independent subgraphs
  # keep their declaration order.
  for inst in desired:
    visit(inst.address)
  ordered

proc decide*(desiredDigest: Digest256; observed: ObservedState;
            recorded: Option[ResourceBinding];
            options: ReconcileOptions): ResourceActionKind =
  ## Minimal generic decision, mirroring the home lib's `decideAction`
  ## branch structure for the desired-present case.
  if not observed.present:
    return rakCreate
  if observed.digest == desiredDigest:
    return rakNoOp                       # cache-hit: live state == desired
  # Observed differs from desired. If we recorded writing exactly what
  # is now observed, it is a safe update; if we never wrote it, the
  # diff is the initial-convergence delta (also an update); otherwise
  # it is operator drift.
  if recorded.isSome and recorded.get.present and
     recorded.get.postWriteDigest == observed.digest:
    return rakUpdate
  if recorded.isNone:
    return rakUpdate
  if options.reconcileDrift:
    return rakUpdate
  return rakDriftBlocked

proc collectLeaseHolders*(desired: seq[ResourceInstance]):
    Table[string, seq[LeasedDep]] =
  ## Group every leased-consumption edge by the STATE address it targets:
  ## `stateAddress -> seq[LeasedDep]` (each carrying its consumerId +
  ## policy). This is the per-state holder set being RENEWED this run.
  result = initTable[string, seq[LeasedDep]]()
  for inst in desired:
    for ld in inst.consumes:
      result.mgetOrPut(ld.address, @[]).add(ld)

proc foldEffectiveDeadline(rec: ResourceStateRecord): Option[Time] =
  ## The reaper's gate, derived from the holder sets (§2.3):
  ##
  ##   * any recorded keep holder -> `none` (keep dominates every dated holder);
  ##   * an UNKNOWN keep-holder set (`keepHoldersKnown == false`, a pre-v4
  ##     record still `none`) -> `none`: an anonymous keep pin may exist, and
  ##     re-arming a deadline under a pin we cannot see would let the reaper
  ##     destroy pinned state;
  ##   * otherwise MAX over the dated deadlines, so an `immediate` (now)
  ##     holder never SHORTENS a `delayed`/later one; `none` if there is no
  ##     dated holder at all.
  if rec.keepHolders.len > 0 or not rec.keepHoldersKnown:
    return none(Time)
  result = none(Time)
  for _, dl in rec.holders:
    if result.isNone or dl > result.get:
      result = some(dl)

proc applyHolderRenewal*(rec: var ResourceStateRecord; consumerId: string;
                         policy: LeasePolicy; now: Time) =
  ## Apply ONE consumer's renewal to `rec`'s lease fields in place. This is
  ## THE renewal primitive: reconcile's `mergeHolderDeadlines` folds it over
  ## a run's renewals, and the daemon's `udkLeaseRenew` handler
  ## (`repro_daemon_core/lease_registry.renewHolder`) applies it to one —
  ## so both sides of §4.3 (in-process store write, daemon registry) agree
  ## on what a renewal means.
  ##
  ##   * a DATED policy (`immediate`/`delayed`) sets `holders[consumerId] =
  ##     deadlineFrom(policy, now)` and removes the consumer from
  ##     `keepHolders` — a keep holder that renews under a dated policy gives
  ##     up its pin;
  ##   * `keep` removes the consumer from the dated map (it must not
  ##     masquerade as an expiring holder) and records it BY NAME in
  ##     `keepHolders`, which keeps the pin across runs until that same
  ##     consumer renews under a dated policy or the record is removed;
  ##   * `lastRenewed = now`, and `effectiveDeadline` is re-derived
  ##     (`foldEffectiveDeadline`).
  ##
  ## An unknown keep-holder set (`keepHoldersKnown == false`, a pre-v4 record
  ## still `none` — the decoder already marks a pre-v4 record that carries a
  ## dated deadline as known) stays unknown: this renewal's holders are
  ## recorded by name, but naming one holder does not prove there is no
  ## other, so it stays never-reap until the record is removed. The upgrade
  ## below covers an in-memory record constructed without the field (Nim's
  ## `false` default) beside a dated deadline: a dated deadline is never
  ## written under a keep pin, so there is no pin to lose.
  if not rec.keepHoldersKnown and rec.effectiveDeadline.isSome:
    rec.keepHoldersKnown = true
  let dl = deadlineFrom(policy, now)
  if dl.isSome:
    rec.holders[consumerId] = dl.get
    let at = rec.keepHolders.find(consumerId)
    if at >= 0:
      rec.keepHolders.delete(at)
  else:
    rec.holders.del(consumerId)
    if consumerId notin rec.keepHolders:
      rec.keepHolders.add(consumerId)
      rec.keepHolders.sort()           # canonical: ascending, no duplicates
  rec.lastRenewed = now
  rec.effectiveDeadline = foldEffectiveDeadline(rec)

proc mergeHolderDeadlines*(existing: Option[ResourceStateRecord];
                          renewals: seq[LeasedDep]; now: Time):
    tuple[holders: Table[string, Time]; keepHolders: seq[string];
          keepHoldersKnown: bool; effective: Option[Time]] =
  ## Apply this run's `renewals` to the lease state of the `existing` record
  ## (`none` when the state has no record yet) and return the merged lease
  ## fields to persist — the dated holders, the keep holders, whether the
  ## keep-holder set is complete, and the re-derived effective deadline.
  ## Each renewal is `applyHolderRenewal`; see it for the rules (§2.3).
  ##
  ## The WHOLE existing holder state goes in, not just the dated map: a keep
  ## holder from an earlier run is part of it, and a merge that could not see
  ## it would re-arm a reap deadline under a pinned state the moment any
  ## dated consumer renewed.
  var rec =
    if existing.isSome: existing.get
    else: ResourceStateRecord(holders: initTable[string, Time](),
                              keepHoldersKnown: true)   # nothing to not know
  for ld in renewals:
    applyHolderRenewal(rec, ld.consumerId, ld.policy, now)
  (holders: rec.holders, keepHolders: rec.keepHolders,
   keepHoldersKnown: rec.keepHoldersKnown, effective: rec.effectiveDeadline)

proc carriedProviderArtifact*(existing: Option[ResourceStateRecord];
                              thisRun: Option[ResourceProviderArtifactRef]):
    Option[ResourceProviderArtifactRef] =
  ## Which provider artifact a record being (re)written should carry
  ## (Ephemeral-State-Leases.md §4.2).
  ##
  ## THIS RUN'S ref wins when it has one — it just launched that provider, so
  ## it is the freshest route anybody has. Otherwise the EXISTING record's ref
  ## is carried forward, exactly as the lease fields are, and for the same
  ## reason: a run that reconciled this resource IN-PROCESS has not discovered
  ## that the provider binary is gone, it merely did not need it. Blanking the
  ## ref there would silently withdraw the only route a later reap has to an
  ## out-of-tree record, turning a reapable record into a permanently stuck one
  ## — and it would do so on the ordinary path, where nobody is looking.
  if thisRun.isSome:
    thisRun
  elif existing.isSome:
    existing.get.providerArtifact
  else:
    none(ResourceProviderArtifactRef)

proc writeUnconsumedStateRecord*(store: StateStore; inst: ResourceInstance;
                                 binding: ResourceBinding;
                                 providerArtifact =
                                   none(ResourceProviderArtifactRef)) =
  ## Persist the record of a resource NO consumer leases this run (a plain
  ## resource, or a leased state that is in the graph but unconsumed), with
  ## its lease fields CARRIED FORWARD unchanged from the existing record.
  ##
  ## A lease ends only by its own holder's renewal or by explicit teardown
  ## (Ephemeral-State-Leases §2.3): a keep holder stays recorded until that
  ## consumer renews under a dated policy, and a dated holder keeps its
  ## deadline until the reaper acts on it. A run that merely does not consume
  ## the state is neither, so it must not touch the lease. Writing the lease
  ## fields empty here (what this write used to do) silently dropped a keep
  ## holder's name, and turned a dated state into a never-reap one — its
  ## deadline gone, `effectiveDeadline` `none`.
  ##
  ## Everything else (identity, digest, attrs, …) is this run's. With no
  ## existing record, the lease fields are the empty defaults: nothing has
  ## leased it. An existing record that cannot be decoded is overwritten
  ## with those defaults, as this write always did: a non-leased reconcile
  ## has never failed on a damaged record, and there is no lease in it to
  ## carry forward that anyone could read.
  ##
  ## The read and the write are one step under the record lock (§4.6): a
  ## renew that landed between them would otherwise be overwritten by the
  ## lease fields this write read before it.
  var rec = buildStateRecord(inst, binding)
  withStateRecordLock(store, inst.address):
    var prior = none(ResourceStateRecord)
    if hasStateRecord(store, inst.address):
      try:
        prior = some(readStateRecord(store, inst.address))
      except IOError, StateStoreCodecError:
        discard
      if prior.isSome:
        let p = prior.get
        rec.holders = p.holders
        rec.keepHolders = p.keepHolders
        rec.keepHoldersKnown = p.keepHoldersKnown
        rec.effectiveDeadline = p.effectiveDeadline
        rec.lastRenewed = p.lastRenewed
    # The provider artifact is carried forward on the same terms as the lease
    # above — see `carriedProviderArtifact`.
    rec.providerArtifact = carriedProviderArtifact(prior, providerArtifact)
    writeStateRecord(store, rec)

proc writeRenewedStateRecord*(store: StateStore; inst: ResourceInstance;
                              binding: ResourceBinding;
                              renewals: seq[LeasedDep]; now: Time;
                              providerArtifact =
                                none(ResourceProviderArtifactRef)) =
  ## Persist the record of a leased state THIS run consumed: this run's
  ## `renewals` merged into the existing record's whole holder state
  ## (`mergeHolderDeadlines`), `lastRenewed = now`, and the provider artifact
  ## carried forward (`carriedProviderArtifact`).
  ##
  ## The read of the existing record and the write are ONE step under the
  ## record lock (Ephemeral-State-Leases.md §4.6). Two consumers of one state
  ## (or a consumer and the daemon's renew handler) that each read, merged
  ## and renamed would otherwise drop whichever holder the other added — and
  ## when the dropped one is a `keep` holder, the state loses its pin.
  ##
  ## `merged.effective` is `none` when this state has NO reap deadline (a
  ## recorded `keep` holder, or no dated holder) — persisted as an OPTIONAL
  ## deadline (`none` = never reap), NOT an epoch-0/PAST sentinel that the
  ## reaper's `deadline < now` gate would wrongly reap. The keep holders are
  ## written BY NAME, so the record says which of the two `none`s it is and
  ## who pins it.
  withStateRecordLock(store, inst.address):
    let existing =
      if hasStateRecord(store, inst.address):
        some(readStateRecord(store, inst.address))
      else:
        none(ResourceStateRecord)
    let merged = mergeHolderDeadlines(existing, renewals, now)
    writeStateRecord(store, inst, binding,
      holders = merged.holders,
      effectiveDeadline = merged.effective,
      lastRenewed = now,
      keepHolders = merged.keepHolders,
      keepHoldersKnown = merged.keepHoldersKnown,
      providerArtifact = carriedProviderArtifact(existing, providerArtifact))

# ---------------------------------------------------------------------------
# The consume hold (Ephemeral-State-Leases.md §2.3 / §4.6): in-flight liveness.
# ---------------------------------------------------------------------------

type
  HeldStateLocksObj = object
    ## The open in-use locks of one `StateConsumeHold`. Behind a `ref` so the
    ## hold can be copied freely (it travels inside result objects) while the
    ## locks are released exactly once: explicitly by `releaseConsumeHold`, or,
    ## failing that, when the last copy of the hold is dropped — so a hold the
    ## caller discarded does not keep its states in use for the rest of the
    ## process's life.
    locks: seq[ReproFileLock]

  HeldStateLocks = ref HeldStateLocksObj

  StateConsumeHold* = object
    ## The in-use holds one consume takes on the leased states it consumes,
    ## and the renewals it re-applies when the consume ENDS.
    ##
    ## Held from before the reuse decision until the consume ends — for a
    ## run-edge, until its command has exited — so the reaper, which must
    ## claim a state's in-use lock exclusively before destroying it, cannot
    ## destroy a state while a consume is using it, however long the consume
    ## outlives its `ttl`, and an `immediate` lease cannot be reaped before
    ## its consume finishes. A consumer that dies mid-run releases the holds
    ## with its file descriptors, so a crash never pins a state: its record
    ## keeps the deadline stamped when the consume started, and that lapses.
    store*: StateStore
    addresses*: seq[string]
      ## The consumed state addresses, sorted, each held once.
    renewals*: Table[string, seq[LeasedDep]]
      ## Per state address, the leases this consume renews.
    held: HeldStateLocks

proc `=destroy`(x: HeldStateLocksObj) =
  for lock in x.locks:
    var open = lock
    releaseStateLock(open)
  `=destroy`(x.locks)

proc holdConsumedStates*(store: StateStore; desired: seq[ResourceInstance];
                         onBusy: proc (address: string) {.closure.} = nil):
    StateConsumeHold =
  ## Take a shared in-use hold on every state `desired` consumes (each
  ## `consumes` target), in ascending address order. Blocks while a reap of
  ## one of them is in progress; `onBusy` is told which, once per address.
  ## On failure every hold already taken is released before the raise.
  result.store = store
  result.held = HeldStateLocks()
  result.renewals = collectLeaseHolders(desired)
  for address in result.renewals.keys:
    result.addresses.add(address)
  result.addresses.sort()
  try:
    for heldAddress in result.addresses:
      let address = heldAddress   # an owned copy, which the hook captures
      # `LockBusyHook` is gcsafe; the caller's hook (typically a stderr
      # notice) is called on this thread only, while it waits.
      let hook: LockBusyHook =
        if onBusy == nil: nil
        else: (proc () {.gcsafe.} =
                 {.cast(gcsafe).}: onBusy(address))
      result.held.locks.add(holdStateInUse(store, address, hook))
  except CatchableError:
    for lock in result.held.locks.mitems:
      releaseStateLock(lock)
    result.held.locks = @[]
    raise

proc isHeld*(hold: StateConsumeHold): bool =
  ## Whether the hold still pins its states (taken and not yet released).
  if hold.held == nil: return false
  for lock in hold.held.locks:
    if lock.isHeld: return true
  false

proc renewConsumedStatesAtEnd*(hold: StateConsumeHold; now: Time) =
  ## The end-of-consume renewal (§2.3): re-apply each consumed state's
  ## renewals at `now`, the moment the consume ENDED, so `delayed(ttl)` keeps
  ## the state `ttl` past the end of its last use and `immediate` makes it
  ## reapable from the end, not from the start. Each state is renewed under
  ## its record lock. A state whose record is gone is skipped (nothing
  ## reaps a held state, so only an explicit teardown removes one).
  for address in hold.addresses:
    withStateRecordLock(hold.store, address):
      if hasStateRecord(hold.store, address):
        var rec = readStateRecord(hold.store, address)
        for ld in hold.renewals.getOrDefault(address):
          applyHolderRenewal(rec, ld.consumerId, ld.policy, now)
        writeStateRecord(hold.store, rec)

proc releaseConsumeHold*(hold: var StateConsumeHold) =
  ## Drop every in-use hold. Idempotent; every copy of `hold` sees it.
  if hold.held == nil: return
  for lock in hold.held.locks.mitems:
    releaseStateLock(lock)

proc refuseQuarantinedConsumes*(store: StateStore;
                                leaseHolders: Table[string, seq[LeasedDep]]) =
  ## Refuse the whole consume, before ANY provider call, when one of the
  ## states it consumes has a quarantined record (Ephemeral-State-Leases.md
  ## §4.4): such an address reads as absent, and materializing it afresh
  ## could put a second instance beside one that still exists. Checked up
  ## front so no other state of the graph is created or changed first; the
  ## reuse decision re-checks each address under its in-use hold.
  var addresses: seq[string] = @[]
  for address in leaseHolders.keys:
    addresses.add(address)
  addresses.sort()
  for address in addresses:
    refuseQuarantinedAddress(store, address)

proc reconcileResources*(desired: seq[ResourceInstance];
                         recorded: seq[ResourceBinding] = @[];
                         options: ReconcileOptions = ReconcileOptions();
                         store: Option[StateStore] = none(StateStore);
                         now: Time = getTime()):
                         ReconcileResult =
  ## Drive the desired graph to convergence. Topologically orders by
  ## `dependsOn`, then per resource: look up the driver by `typeId`
  ## (hard error on unknown), `observe` -> `decide` -> `apply`,
  ## recording the returned binding. Pure w.r.t. process state — all
  ## real-world effect is confined to the driver callbacks, so it is
  ## unit-testable with an in-memory driver.
  ##
  ## L1 (Ephemeral-State-Leases §3) additive persistence: when `store`
  ## is `some`, a `ResourceStateRecord` is written for every resource
  ## whose binding is present after this reconcile (created/updated, or a
  ## no-op carrying a prior present binding) — the cross-run reuse index
  ## + the reaper's source of truth. When `store` is `none` (the default)
  ## the loop is BYTE-IDENTICAL to the pre-L1 behaviour: no store I/O, no
  ## record writes.
  ##
  ## L2 (Ephemeral-State-Leases §2.2/§2.3) — store-backed lease handling.
  ## When `store` is `some`, for a resource that is a leased STATE (i.e.
  ## some consumer's `consumes` targets its address this run):
  ##
  ##   * REUSE-OR-MATERIALIZE: if the store already has a PRESENT record
  ##     for the state whose `digest` matches the desired digest, the state
  ##     is up + current — REUSE it (emit `rakNoOp`, do NOT `observe`/
  ##     `apply`; this is the cross-run reuse the feature exists for). If
  ##     the record is absent/stale, materialize normally — UNLESS a record
  ##     for the address is in quarantine (§4.4): then the reconcile raises
  ##     `QuarantinedStateAddressError` before calling any provider.
  ##   * RENEW: set `holders[consumerId] = deadlineFrom(policy, now)` for
  ##     each dated consumer this run, record each `keep` consumer by name in
  ##     `keepHolders` (it pins with no deadline), set `lastRenewed = now`,
  ##     and recompute `effectiveDeadline = max(holders)` (none while any
  ##     keep holder — this run's or an earlier run's — is recorded). The
  ##     updated lease fields are persisted with the record.
  ##
  ## A non-leased resource (no `consumes` targeting it) follows the L1 path,
  ## carrying any lease its existing record holds forward unchanged
  ## (`writeUnconsumedStateRecord`); when `store` is `none` the whole loop is
  ## byte-identical to pre-L1. `now` is injectable for hermetic tests.
  result.actions = @[]
  result.bindings = @[]

  var recordedByAddr = initTable[string, ResourceBinding]()
  for b in recorded:
    recordedByAddr[b.address] = b

  let leaseHolders =
    if store.isSome: collectLeaseHolders(desired)
    else: initTable[string, seq[LeasedDep]]()
  if store.isSome:
    refuseQuarantinedConsumes(store.get, leaseHolders)

  # The in-use holds the reuse decisions below take (§4.6), released when
  # this reconcile returns or raises.
  var inUseHolds: seq[ReproFileLock] = @[]
  defer:
    for lock in inUseHolds.mitems:
      releaseStateLock(lock)

  for inst in topoOrder(desired):
    let def = lookupResourceProvider(inst.typeId)   # hard error on unknown
    let drv = def.driver
    let prior =
      if recordedByAddr.hasKey(inst.address): some(recordedByAddr[inst.address])
      else: none(ResourceBinding)

    let desiredDigest = drv.digest(inst)
    let renewals =
      if leaseHolders.hasKey(inst.address): leaseHolders[inst.address]
      else: @[]
    let isLeasedState = renewals.len > 0

    # L2 cross-run reuse: a leased state with a PRESENT, digest-matching
    # store record is already up + current — reuse it WITHOUT observing or
    # re-applying the provider (the store record is the reuse index).
    #
    # The decision is taken under an in-use hold (§4.6), kept until this
    # reconcile returns: a reap of this record already in progress is waited
    # out (it removes the record, and the state is then materialized afresh),
    # and no reap can start between the decision and the renewal below. A
    # caller that goes on USING the state holds its own (`holdConsumedStates`).
    #
    # A quarantined record is re-checked here, under the hold: a sweep in
    # another process may have moved this record aside since the up-front
    # check, and "no record" must then not read as "materialize" (§4.4). The
    # re-check comes AFTER the record probe: the sweep moves a record by an
    # atomic rename, so a probe that found no record was taken after any move
    # that emptied the path, and the quarantine listing that follows sees the
    # moved file. Checked the other way round, a move landing between the two
    # would read as "never recorded" and materialize a second instance.
    var reuseRec = none(ResourceStateRecord)
    if isLeasedState and store.isSome:
      inUseHolds.add(holdStateInUse(store.get, inst.address))
      let recorded = hasStateRecord(store.get, inst.address)
      refuseQuarantinedAddress(store.get, inst.address)
      if recorded:
        let rec = readStateRecord(store.get, inst.address)
        if rec.present and rec.digest == desiredDigest:
          reuseRec = some(rec)

    var effective = none(ResourceBinding)
    var action: ResourceActionKind

    if reuseRec.isSome:
      # Reuse path: no observe, no apply. Reconstruct the effective binding
      # from the persisted record so downstream reconciles + the result see
      # the recorded identity/digest.
      action = rakNoOp
      let rec = reuseRec.get
      let binding = ResourceBinding(
        address: rec.address, typeId: rec.typeId,
        resourceId: rec.identity, postWriteDigest: rec.digest,
        present: rec.present)
      result.bindings.add(binding)
      recordedByAddr[inst.address] = binding
      effective = some(binding)
    else:
      let observed = drv.observe(inst, prior)
      action = decide(desiredDigest, observed, prior, options)
      case action
      of rakCreate, rakUpdate, rakReplace, rakDestroy:
        let binding = drv.apply(inst, action, observed)
        result.bindings.add(binding)
        recordedByAddr[inst.address] = binding
        effective = some(binding)
      of rakNoOp, rakAdopt, rakDriftBlocked:
        # No apply. Carry the prior binding forward if we had one so a
        # subsequent reconcile still sees the recorded post-write digest.
        if prior.isSome:
          result.bindings.add(prior.get)
          effective = prior

    result.actions.add(ResourceAction(
      address: inst.address,
      typeId: inst.typeId,
      kind: action,
      summary: $action & " " & inst.address & " (" & inst.typeId & ")"))

    # L1/L2: persist a reconstructable record for a materialized resource,
    # only when a store is configured (opt-in — the no-store path is
    # untouched). For a leased state, also RENEW the lease (§2.3): merge
    # this run's holder deadlines into the record's holders and recompute
    # the reference-counted MAX effective deadline.
    if store.isSome and effective.isSome and effective.get.present:
      if isLeasedState:
        # This path reconciles IN-PROCESS, so it has no artifact of its own to
        # record — but an existing record may carry one from a session
        # reconcile of the same resource, and `writeRenewedStateRecord`
        # carries it forward rather than withdrawing a later reap's only route
        # to it (`carriedProviderArtifact`).
        writeRenewedStateRecord(store.get, inst, effective.get, renewals, now)
      else:
        # Not consumed this run: carry any existing lease forward untouched.
        writeUnconsumedStateRecord(store.get, inst, effective.get)
