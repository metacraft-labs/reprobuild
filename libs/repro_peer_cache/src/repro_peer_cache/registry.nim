## In-memory peer registry — Peer-Cache M0 + Peer-Cache-Scale M1.
##
## Maintains `peerId → endpoint + advertised blobs + lastSeen` for
## every peer this node has handshaken with. See
## `Peer-Cache.md` §"Advertisement index".
##
## Peer-Cache-Scale M1 changes the `advertised` representation from an
## exact `HashSet[BlobDigest]` to a probabilistic `CuckooFilter`. The
## filter is lazily allocated when the first advertisement arrives.
## `applyAdvertise` (v1) and `applyAdvertiseV2` (v2) both route through
## the same in-memory shape: v1 builds a filter from the digest list,
## v2 deserialises the wire bytes. `findPeersWithBlob` becomes
## probabilistic — false positives are bounded by the filter's
## configured FPR (default 1%), false negatives are impossible.
##
## An advertisement is a peer's input, and applying one costs this node
## CPU: every digest placed is hashed, and an insertion into a full pair
## of buckets evicts up to `maxKicks` times, hashing once per eviction.
## So applying one frame is bounded:
##
##   * a digest repeated within the frame is applied once;
##   * the eviction bound is this node's (`DefaultMaxKicks`; a received
##     filter's own value is ignored, see `cuckoo.startReading`);
##   * the frame has a step budget, `advertiseStepBudget`; a frame that
##     reaches it, or whose filter refuses an insertion, stops there, and
##     the peer needs a fresh snapshot (`needsSnapshot`);
##   * the work runs in slices of `AdvertiseSliceSteps` steps, and the
##     asynchronous forms (`applyAdvertiseAsync`, `applyAdvertiseV2Async`)
##     return to the event loop between two, so one large advertisement
##     does not hold up the node's other connections.

import std/[algorithm, asyncdispatch, monotimes, sets, tables]

import ./types
import ./cuckoo

export cuckoo

const
  DefaultPeerFilterCapacity* = 1024'u32
    ## Default cuckoo-filter capacity used when a peer's first
    ## advertisement is a v1 raw-digest list (we don't know the peer's
    ## intended capacity from a v1 frame, so we size for a comfortable
    ## working set and grow lazily if necessary). v2 frames carry an
    ## explicit `filterCapacity`.

  AdvertiseStepsPerDigest* = 8
    ## What one digest an advertisement carries may cost, in steps (a step
    ## is a hash, or a look at a digest to drop a repeat): a look, two
    ## hashes to place or remove it, and room for five evictions — about
    ## five times the average when a filter is filled to the 95% load
    ## `newCuckooFilter` sizes for (measured: 0.9 evictions per insertion).
  AdvertiseStepsFloor* = 2 * int(DefaultMaxKicks)
    ## Added to every frame's budget: room for one insertion that runs its
    ## whole eviction chain, however few digests the frame carries.
  AdvertiseSliceSteps* = 4096
    ## Steps between two returns to the event loop.
  FilterSlotsPerStep* = 16
    ## Slots of a received filter's body read per step.

type
  AdvertiseOutcome* = enum
    advApplied = "applied"
      ## The advertisement is in the registry.
    advUnknownPeer = "unknown-peer"
      ## From a peer this registry does not know: dropped.
    advSequenceGap = "sequence-gap"
      ## A delta whose sequence does not follow the last one: dropped, and
      ## the peer needs a fresh snapshot.
    advFilterFull = "filter-full"
      ## The peer's filter refused an insertion: the rest of the frame was
      ## not applied, and the peer needs a fresh snapshot.
    advOverBudget = "over-budget"
      ## The frame reached its step budget: the rest of it was not applied,
      ## and the peer needs a fresh snapshot.
    advSuperseded = "superseded"
      ## The peer was removed, or another advertisement of its began, while
      ## this one ran in slices: dropped. A delta already partly applied
      ## leaves the peer needing a fresh snapshot.

  AdvertiseReport* = object
    outcome*: AdvertiseOutcome
    steps*: int
      ## Work spent on the frame.
    budget*: int
      ## The frame's step budget.
    slices*: int
      ## Slices the work ran in. The asynchronous forms return to the
      ## event loop between two consecutive slices.

  PeerEntry* = object
    endpoint*: Endpoint
    advertised*: CuckooFilter
      ## Peer-Cache-Scale M1: cuckoo-filter representation of the
      ## peer's advertised blob set. Lazily allocated when the first
      ## advertisement arrives. `nil` while the peer has only
      ## handshaken.
    lastSeen*: MonoTime
    lastAdvertiseSequence*: uint64
    hasAdvertiseSequence*: bool
      ## False until the peer has sent at least one snapshot or delta
      ## advertisement; the sequence-gap check is skipped while this
      ## is false (the very first advertise from a fresh peer has no
      ## predecessor to compare against).
    suspect*: bool
      ## Set when a peer has returned a corrupt fetch response, an
      ## unexpected sequence gap that we couldn't recover from, or
      ## any other protocol-level inconsistency. M0 only flips this
      ## via `markSuspect`; M1 wires the BLAKE3-verification failure
      ## path into the same flag.
    swimStatus*: SwimMemberStatus
      ## Peer-Cache-Scale M0: SWIM lifecycle status. Distinct from the
      ## advertise-layer `suspect` flag above — SWIM's `Suspected`
      ## means "no probe ack in the last suspect window", whereas
      ## `suspect` means "this peer is mis-advertising blobs".
    swimIncarnation*: uint64
      ## Peer-Cache-Scale M0: incarnation number for SWIM refutation.
      ## Bumped by the peer itself on self-refute; mirrored locally as
      ## dissemination updates arrive.
    swimStatusSince*: MonoTime
      ## Peer-Cache-Scale M0: timestamp of the last `swimStatus`
      ## transition. The SWIM scheduler scans this to age
      ## `Suspected` → `Confirmed` and `Confirmed` → removed.
    isTier2*: bool
      ## Peer-Cache-Scale M2: mirrors the `cap_tier2` capability bit
      ## from the remote's `Hello` / `HelloOk`. Set when this peer is
      ## a tier-2 cache node so `requestFetch` can sort tier-2
      ## candidates ahead of ordinary peers.
    advertiseGeneration*: uint64
      ## Which advertisement began last for this peer. One running in
      ## slices stops when it is no longer the latest (`advSuperseded`).

  PeerRegistry* = ref object
    entries*: Table[PeerId, PeerEntry]
    selfPeerId*: PeerId
    selfEndpoint*: Endpoint
    selfAdvertised*: HashSet[BlobDigest]
      ## Self-side stays as a `HashSet` — the local node knows its
      ## own digests exactly and only converts to a `CuckooFilter`
      ## when emitting an `AdvertiseV2` snapshot.
    selfSequence*: uint64
    advertiseGenerations: uint64
      ## Advertisements begun so far, across every peer: the source of
      ## `PeerEntry.advertiseGeneration`.

proc newPeerRegistry*(selfPeerId: PeerId; selfEndpoint: Endpoint):
    PeerRegistry =
  result = PeerRegistry(
    entries: initTable[PeerId, PeerEntry](),
    selfPeerId: selfPeerId,
    selfEndpoint: selfEndpoint,
    selfAdvertised: initHashSet[BlobDigest](),
    selfSequence: 0'u64)

proc addPeer*(reg: PeerRegistry; peerId: PeerId; endpoint: Endpoint) =
  ## Registers a peer with no advertised blobs yet. Idempotent: a
  ## second call with the same peer ID refreshes the endpoint and
  ## `lastSeen` but preserves the advertised filter.
  if reg.entries.hasKey(peerId):
    var entry = reg.entries[peerId]
    entry.endpoint = endpoint
    entry.lastSeen = getMonoTime()
    reg.entries[peerId] = entry
  else:
    let now = getMonoTime()
    reg.entries[peerId] = PeerEntry(
      endpoint: endpoint,
      advertised: nil,
      lastSeen: now,
      lastAdvertiseSequence: 0'u64,
      hasAdvertiseSequence: false,
      suspect: false,
      swimStatus: smsAlive,
      swimIncarnation: 0'u64,
      swimStatusSince: now,
      isTier2: false)

proc setPeerTier2*(reg: PeerRegistry; peerId: PeerId; isTier2: bool) =
  ## Peer-Cache-Scale M2: records the remote's `cap_tier2` capability
  ## bit on the registry entry. Called by `client.nim` /
  ## `server.nim` after the handshake decodes `HelloOk` / `Hello`.
  ## No-op if the peer hasn't been registered yet.
  if reg.entries.hasKey(peerId):
    var entry = reg.entries[peerId]
    entry.isTier2 = isTier2
    reg.entries[peerId] = entry

proc isPeerTier2*(reg: PeerRegistry; peerId: PeerId): bool =
  ## Peer-Cache-Scale M2: convenience reader used by `requestFetch`
  ## when sorting candidates.
  if reg.entries.hasKey(peerId):
    reg.entries[peerId].isTier2
  else:
    false

proc removePeer*(reg: PeerRegistry; peerId: PeerId) =
  reg.entries.del(peerId)

proc hasPeer*(reg: PeerRegistry; peerId: PeerId): bool =
  reg.entries.hasKey(peerId)

proc digestBytes(d: BlobDigest): array[32, byte] = bytes(d)

proc advertiseStepBudget*(ad: Advertise): int =
  ## The steps applying `ad` may take: `AdvertiseStepsPerDigest` for every
  ## digest it carries, plus `AdvertiseStepsFloor`.
  AdvertiseStepsPerDigest * (ad.added.len + ad.removed.len) +
    AdvertiseStepsFloor

# ---------------------------------------------------------------------------
# Applying an advertisement, a slice at a time.
# ---------------------------------------------------------------------------

type
  ApplyPhase = enum
    phRemoved
      ## v1: going through `removed` (a snapshot collects them, a delta
      ## deletes them).
    phAdded
      ## v1: going through `added` (a snapshot collects the live ones, a
      ## delta inserts them).
    phPlace
      ## v1 snapshot: inserting the collected digests into a new filter.
    phRead
      ## v2: reading the received filter's body.
    phDone

  AdvertiseApplication = ref object
    reg: PeerRegistry
    peerId: PeerId
    generation: uint64
    sequence: uint64
    mode: AdvertiseMode
    removed: seq[BlobDigest]
    added: seq[BlobDigest]
    index: int
    seen: HashSet[BlobDigest]
      ## Snapshot: every digest removed or already collected. Delta: the
      ## digests of the list being gone through that were already applied.
    live: seq[BlobDigest]
    filter: CuckooFilter
      ## v1 snapshot: the filter being built. v1 delta: the peer's filter,
      ## changed in place. v2: the received filter (`reader.filter`).
    filterBytes: seq[byte]
    reader: FilterReader
    touched: bool
      ## A v1 delta has changed the peer's filter.
    phase: ApplyPhase
    report: AdvertiseReport

proc doneWith(app: AdvertiseApplication; outcome: AdvertiseOutcome):
    AdvertiseApplication =
  app.report.outcome = outcome
  app.phase = phDone
  app

proc ended(outcome: AdvertiseOutcome; budget: int): AdvertiseApplication =
  ## An application decided before any of it ran.
  AdvertiseApplication(phase: phDone,
    report: AdvertiseReport(outcome: outcome, budget: budget))

proc touch(reg: PeerRegistry; peerId: PeerId): bool =
  ## Notes that `peerId` advertised; false when the peer is unknown.
  if not reg.entries.hasKey(peerId):
    return false
  reg.entries[peerId].lastSeen = getMonoTime()
  true

proc sequenceFollows(reg: PeerRegistry; peerId: PeerId;
                     sequence: uint64): bool =
  ## A delta must carry the sequence after the last one applied. A gap
  ## marks the peer as needing a fresh snapshot.
  let entry = reg.entries[peerId]
  if entry.hasAdvertiseSequence and
      sequence != entry.lastAdvertiseSequence + 1:
    reg.entries[peerId].suspect = true
    return false
  true

proc begin(reg: PeerRegistry; peerId: PeerId; sequence: uint64;
           mode: AdvertiseMode; budget: int): AdvertiseApplication =
  ## Starts applying one advertisement from the known peer `peerId`. It
  ## becomes the peer's latest: one still running in slices stops.
  inc reg.advertiseGenerations
  reg.entries[peerId].advertiseGeneration = reg.advertiseGenerations
  AdvertiseApplication(reg: reg, peerId: peerId,
    generation: reg.advertiseGenerations, sequence: sequence, mode: mode,
    seen: initHashSet[BlobDigest](), phase: phRemoved,
    report: AdvertiseReport(outcome: advApplied, budget: budget))

proc beginAdvertise(reg: PeerRegistry; peerId: PeerId; ad: sink Advertise;
                    budget: int): AdvertiseApplication =
  ## A v1 advertisement: a snapshot replaces the peer's filter with one
  ## built from `added` minus `removed`; a delta deletes `removed` from
  ## it and inserts `added`.
  let budget = if budget < 0: advertiseStepBudget(ad) else: budget
  if not reg.touch(peerId):
    return ended(advUnknownPeer, budget)
  if ad.mode == amDelta and not reg.sequenceFollows(peerId, ad.sequence):
    return ended(advSequenceGap, budget)
  result = reg.begin(peerId, ad.sequence, ad.mode, budget)
  if ad.mode == amDelta:
    if reg.entries[peerId].advertised.isNil:
      reg.entries[peerId].advertised =
        newCuckooFilter(DefaultPeerFilterCapacity)
    result.filter = reg.entries[peerId].advertised
  result.removed = move ad.removed
  result.added = move ad.added

proc beginAdvertiseV2(reg: PeerRegistry; peerId: PeerId;
                      ad: sink AdvertiseV2): AdvertiseApplication =
  ## A v2 advertisement: the received filter replaces the peer's. Raises
  ## `CuckooFilterError`, before the filter's storage is allocated, when
  ## its header is out of bounds or its body is short (`startReading`).
  if not reg.touch(peerId):
    return ended(advUnknownPeer, 0)
  if ad.mode == amDelta and not reg.sequenceFollows(peerId, ad.sequence):
    return ended(advSequenceGap, 0)
  var filterBytes = move ad.filterBytes
  let reader = startReading(filterBytes)
  let slots = int(reader.filter.numBuckets) * int(reader.filter.bucketSize)
  result = reg.begin(peerId, ad.sequence, ad.mode,
    (slots + FilterSlotsPerStep - 1) div FilterSlotsPerStep +
      AdvertiseStepsFloor)
  result.filterBytes = move filterBytes
  result.reader = reader
  result.filter = reader.filter
  result.phase = phRead

proc current(app: AdvertiseApplication): bool =
  ## The peer is still known, and this is still its latest advertisement.
  app.reg.entries.hasKey(app.peerId) and
    app.reg.entries[app.peerId].advertiseGeneration == app.generation

proc stop(app: AdvertiseApplication; outcome: AdvertiseOutcome) =
  ## Ends the application short of applying all of it. What the registry
  ## holds for the peer is then incomplete or stale until its next
  ## snapshot: when this was the peer's latest advertisement, or when it
  ## changed the filter the peer still has in place.
  let wasCurrent = app.current()
  discard app.doneWith(outcome)
  if app.reg.entries.hasKey(app.peerId) and (wasCurrent or
      (app.touched and app.reg.entries[app.peerId].advertised == app.filter)):
    app.reg.entries[app.peerId].suspect = true

proc install(app: AdvertiseApplication) =
  var entry = app.reg.entries[app.peerId]
  entry.advertised = app.filter
  if app.mode == amSnapshot:
    entry.suspect = false
  entry.lastAdvertiseSequence = app.sequence
  entry.hasAdvertiseSequence = true
  app.reg.entries[app.peerId] = entry
  discard app.doneWith(advApplied)

proc charge(app: AdvertiseApplication; hashesBefore: int) =
  app.report.steps += app.filter.hashesComputed() - hashesBefore

proc runSlice(app: AdvertiseApplication; maxSteps: int): bool =
  ## Runs up to `maxSteps` more steps; an insertion is never split, so a
  ## slice can run over by one eviction chain. Returns true once the
  ## application is finished (`app.report`).
  if app.phase == phDone:
    return true
  inc app.report.slices
  if not app.current():
    app.stop(advSuperseded)
    return true
  let sliceEnd = app.report.steps + max(maxSteps, 1)
  while app.phase != phDone and app.report.steps < sliceEnd:
    if app.report.steps >= app.report.budget:
      app.stop(advOverBudget)
      break
    case app.phase
    of phRemoved:
      if app.index >= app.removed.len:
        app.phase = phAdded
        app.index = 0
        if app.mode == amDelta:
          app.seen.clear()
        continue
      let d = app.removed[app.index]
      inc app.index
      inc app.report.steps
      if app.seen.containsOrIncl(d) or app.mode == amSnapshot:
        continue
      let before = app.filter.hashesComputed()
      discard app.filter.delete(digestBytes(d))
      app.touched = true
      app.charge(before)
    of phAdded:
      if app.index >= app.added.len:
        if app.mode == amSnapshot:
          app.seen = initHashSet[BlobDigest]()
          app.filter = newCuckooFilter(
            max(uint32(app.live.len), DefaultPeerFilterCapacity))
          app.phase = phPlace
          app.index = 0
        else:
          app.install()
        continue
      let d = app.added[app.index]
      inc app.index
      inc app.report.steps
      if app.seen.containsOrIncl(d):
        continue
      if app.mode == amSnapshot:
        app.live.add d
        continue
      let before = app.filter.hashesComputed()
      let placed = app.filter.insert(digestBytes(d))
      app.touched = true
      app.charge(before)
      if not placed:
        app.stop(advFilterFull)
    of phPlace:
      if app.index >= app.live.len:
        app.install()
        continue
      let before = app.filter.hashesComputed()
      let placed = app.filter.insert(digestBytes(app.live[app.index]))
      inc app.index
      app.charge(before)
      if not placed:
        app.stop(advFilterFull)
    of phRead:
      if app.reader.finished():
        app.install()
        continue
      let slots = app.reader.readSlots(app.filterBytes,
        (sliceEnd - app.report.steps) * FilterSlotsPerStep)
      app.report.steps += (slots + FilterSlotsPerStep - 1) div
        FilterSlotsPerStep
    of phDone:
      discard
  app.phase == phDone

proc runAll(app: AdvertiseApplication): AdvertiseReport =
  while not app.runSlice(AdvertiseSliceSteps):
    discard
  app.report

proc runYielding(app: AdvertiseApplication): Future[AdvertiseReport]
    {.async.} =
  while not app.runSlice(AdvertiseSliceSteps):
    # Let the event loop serve the node's other connections.
    await sleepAsync(0)
  return app.report

proc applyAdvertiseV2*(reg: PeerRegistry; peerId: PeerId;
                       ad: AdvertiseV2): AdvertiseReport {.discardable.} =
  ## Peer-Cache-Scale M1: applies a v2 cuckoo-filter advertisement. The
  ## received filter replaces the peer's, for a snapshot and for a delta
  ## alike: the wire shape carries the full filter either way, and a delta
  ## must also follow the last sequence. The `filterCount` field is not
  ## consulted; the deserialised filter carries its own count. Raises
  ## `CuckooFilterError`, before allocating the filter, when its header is
  ## out of bounds or its body is short. Runs to completion;
  ## `applyAdvertiseV2Async` returns to the event loop between slices.
  reg.beginAdvertiseV2(peerId, ad).runAll()

proc applyAdvertiseV2Async*(reg: PeerRegistry; peerId: PeerId;
                            ad: AdvertiseV2): Future[AdvertiseReport]
    {.async.} =
  ## `applyAdvertiseV2`, returning to the event loop between slices.
  return await reg.beginAdvertiseV2(peerId, ad).runYielding()

proc applyAdvertise*(reg: PeerRegistry; peerId: PeerId; ad: Advertise;
                     budget = -1): AdvertiseReport {.discardable.} =
  ## Applies a v1 snapshot or delta advertisement from `peerId`. The
  ## v1 wire shape (raw digest lists) is converted to the v2 in-memory
  ## shape (cuckoo filter) before storage so `findPeersWithBlob` only
  ## needs to query the filter. Snapshot rebuilds the filter from the
  ## `added` list minus `removed`; delta deletes `removed` from the
  ## existing filter and inserts `added`. A digest repeated within a list
  ## is applied once.
  ##
  ## Sequence-gap detection mirrors the v1 semantics — the suspect flag is
  ## set on a detected gap and the gap-causing delta is dropped so the
  ## receiver can request a fresh snapshot. When the frame reaches its step
  ## `budget` (`advertiseStepBudget(ad)` unless given), or the filter
  ## refuses an insertion, the rest of the frame is not applied and the
  ## suspect flag is set the same way. Runs to completion;
  ## `applyAdvertiseAsync` returns to the event loop between slices.
  reg.beginAdvertise(peerId, ad, budget).runAll()

proc applyAdvertiseAsync*(reg: PeerRegistry; peerId: PeerId; ad: Advertise;
                          budget = -1): Future[AdvertiseReport] {.async.} =
  ## `applyAdvertise`, returning to the event loop between slices.
  return await reg.beginAdvertise(peerId, ad, budget).runYielding()

proc needsSnapshot*(reg: PeerRegistry; peerId: PeerId): bool =
  ## Returns `true` if the registry believes this peer's advertised
  ## set is stale because of a detected sequence-number gap.
  if not reg.entries.hasKey(peerId):
    return false
  reg.entries[peerId].suspect

proc findPeersWithBlob*(reg: PeerRegistry; digest: BlobDigest): seq[PeerId] =
  ## Returns every known peer whose cuckoo filter answers `query` true
  ## for `digest`. Order is lexicographic-by-peerId-bytes — stable
  ## across runs so callers (and tests) can rely on deterministic
  ## candidate ordering.
  ##
  ## Peer-Cache-Scale M1: the result is probabilistic. False positives
  ## are bounded by the per-peer filter FPR (default 1%); false
  ## negatives are impossible. The fetch path is expected to handle a
  ## false-positive "this peer doesn't actually have the blob"
  ## response gracefully — see `client.nim` §"`fetchBlob`".
  result = @[]
  let raw = digestBytes(digest)
  for peerId, entry in reg.entries.pairs:
    if entry.suspect:
      continue
    if entry.advertised.isNil:
      continue
    if entry.advertised.query(raw):
      result.add(peerId)
  result.sort do (a, b: PeerId) -> int:
    let
      aa = bytes(a)
      bb = bytes(b)
    var i = 0
    while i < aa.len:
      if aa[i] < bb[i]: return -1
      if aa[i] > bb[i]: return 1
      inc i
    0

proc markSuspect*(reg: PeerRegistry; peerId: PeerId) =
  ## Flags the peer as suspect (corrupt response, protocol violation).
  ## Suspect peers are skipped by `findPeersWithBlob` until they
  ## return clean.
  if reg.entries.hasKey(peerId):
    var entry = reg.entries[peerId]
    entry.suspect = true
    reg.entries[peerId] = entry

proc clearSuspect*(reg: PeerRegistry; peerId: PeerId) =
  if reg.entries.hasKey(peerId):
    var entry = reg.entries[peerId]
    entry.suspect = false
    reg.entries[peerId] = entry

proc updateLastSeen*(reg: PeerRegistry; peerId: PeerId) =
  if reg.entries.hasKey(peerId):
    var entry = reg.entries[peerId]
    entry.lastSeen = getMonoTime()
    reg.entries[peerId] = entry

proc endpointOf*(reg: PeerRegistry; peerId: PeerId): Endpoint =
  reg.entries[peerId].endpoint

proc peerCount*(reg: PeerRegistry): int =
  reg.entries.len

# ---------------------------------------------------------------------------
# Self advertisement.
# ---------------------------------------------------------------------------

proc setSelfAdvertised*(reg: PeerRegistry; digests: openArray[BlobDigest]) =
  ## Replaces this node's own advertised set. Used by clients/servers
  ## that maintain a local content inventory; M0 ships a stub usage
  ## (empty set) since the local-store wiring lands in M1.
  reg.selfAdvertised.clear()
  for d in digests:
    reg.selfAdvertised.incl(d)
  inc reg.selfSequence

proc selfAddBlob*(reg: PeerRegistry; digest: BlobDigest) =
  reg.selfAdvertised.incl(digest)
  inc reg.selfSequence

proc selfRemoveBlob*(reg: PeerRegistry; digest: BlobDigest) =
  reg.selfAdvertised.excl(digest)
  inc reg.selfSequence

proc snapshotFor*(reg: PeerRegistry; peerId: PeerId): Advertise =
  ## Builds an `Advertise{ mode: amSnapshot }` carrying this node's
  ## current self-advertised set, addressed at `peerId`. The peer ID
  ## isn't carried on the wire (it's implicit in the connection's
  ## handshake), but we accept it here so the snapshot generator can
  ## be specialised per-peer in M2 (e.g., to filter blobs the peer
  ## has already advertised back to us).
  discard peerId  # unused in M0
  result = Advertise(
    sequence: reg.selfSequence,
    mode: amSnapshot,
    added: newSeq[BlobDigest](reg.selfAdvertised.len),
    removed: @[])
  var i = 0
  for d in reg.selfAdvertised:
    result.added[i] = d
    inc i

proc snapshotV2For*(reg: PeerRegistry; peerId: PeerId;
                    capacity: uint32 = DefaultPeerFilterCapacity): AdvertiseV2 =
  ## Peer-Cache-Scale M1: builds an `AdvertiseV2{ mode: amSnapshot }`
  ## carrying this node's self-advertised set serialised as a cuckoo
  ## filter. Used by v2 senders; v1 callers continue to use
  ## `snapshotFor` until the unicast paths are upgraded in a
  ## follow-up.
  discard peerId
  let cap =
    if capacity < uint32(reg.selfAdvertised.len): uint32(reg.selfAdvertised.len)
    else: capacity
  let cf = newCuckooFilter(max(cap, 1'u32))
  for d in reg.selfAdvertised:
    discard cf.insert(digestBytes(d))
  result = AdvertiseV2(
    sequence: reg.selfSequence,
    mode: amSnapshot,
    filterCapacity: cap,
    filterCount: cf.count,
    filterBytes: cf.serialize())
