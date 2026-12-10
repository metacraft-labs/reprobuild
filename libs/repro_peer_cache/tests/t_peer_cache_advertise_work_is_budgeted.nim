## Applying an advertisement costs the receiver CPU — every digest placed
## is hashed, and an insertion into a full pair of buckets evicts, hashing
## once per eviction — on the event loop that serves the node's other
## connections. So the work one frame causes is bounded:
##
##   * a digest repeated within a frame is applied once, and an insertion
##     evicts at most the receiver's `DefaultMaxKicks` times, whatever a
##     received filter's header asks for;
##   * a frame stops at the first insertion its filter refuses, and at its
##     step budget (`advertiseStepBudget`); either way the peer needs a
##     fresh snapshot;
##   * the asynchronous forms return to the event loop between slices, so
##     other work runs while a large frame is applied;
##   * an advertisement superseded while it runs in slices stops.
##
## Work is read from `AdvertiseReport.steps` (a step is a hash, or a look
## at a digest to drop a repeat), and how long the event loop is held from
## the number of slices that work ran in. Returns to the event loop are
## counted by a ticker coroutine that runs beside the application.

import std/[asyncdispatch, sequtils, tables, unittest]

import repro_peer_cache

{.used.}

const
  RepeatedDigests = 1_000_000
    ## 32 MB of digests: within one advertisement frame.
  OneBucketSlots = 16
    ## The widest bucket a received filter may declare.
  LongestSlice = AdvertiseSliceSteps + 2 + int(DefaultMaxKicks)
    ## The most steps one slice runs: a slice ends at `AdvertiseSliceSteps`
    ## steps, but finishes the insertion under way, which may take two
    ## hashes and `DefaultMaxKicks` evictions more.

proc filterHeader(numBuckets: uint32; bucketSize, fingerprintBits: uint8;
                  maxKicks: uint16): seq[byte] =
  ## The 12-byte header of a serialised filter (`cuckoo.nim`, "Wire
  ## format"), little-endian, with a count of zero.
  for shift in countup(0, 24, 8):
    result.add byte((numBuckets shr uint32(shift)) and 0xff'u32)
  result.add bucketSize
  result.add fingerprintBits
  result.add byte(maxKicks and 0xff'u16)
  result.add byte(maxKicks shr 8)
  for _ in 0 ..< 4:
    result.add 0'u8

proc oneBucketSnapshot(sequence: uint64): AdvertiseV2 =
  ## An empty filter of a single 16-slot bucket, 16-bit fingerprints, whose
  ## header asks for the longest eviction chains the wire can express.
  ## Every digest maps to that one bucket.
  var bytes = filterHeader(1, uint8(OneBucketSlots), 16, high(uint16))
  bytes.setLen(bytes.len + OneBucketSlots * 16 div 8)
  AdvertiseV2(sequence: sequence, mode: amSnapshot,
    filterCapacity: uint32(OneBucketSlots), filterCount: 0,
    filterBytes: bytes)

proc digestN(value: int): BlobDigest =
  var raw: array[32, byte]
  for i in 0 ..< 32:
    raw[i] = byte((i * 37 + 11) and 0xff)
  for i in 0 ..< 4:
    raw[i] = byte((value shr (8 * i)) and 0xff)
  blobDigestFromBytes(raw)

proc digestRange(first, count: int): seq[BlobDigest] =
  for i in first ..< first + count:
    result.add digestN(i)

proc peerIdN(value: byte): PeerId =
  var raw: array[32, byte]
  for i in 0 ..< 32:
    raw[i] = byte((int(value) + 3 * i + 5) and 0xff)
  peerIdFromBytes(raw)

proc newRegistryWithPeer(peer: PeerId): PeerRegistry =
  result = newPeerRegistry(peerIdN(0x01), initEndpoint("127.0.0.1", Port(1)))
  result.addPeer(peer, initEndpoint("127.0.0.1", Port(40002)))

type
  Ticker = ref object
    running: bool
    ticks: int

  Observed = object
    report: AdvertiseReport
    ticksDuring: int
      ## Times the ticker ran while the application was under way.

proc run(ticker: Ticker) {.async.} =
  while ticker.running:
    inc ticker.ticks
    await sleepAsync(0)

proc observe(application: proc (): Future[AdvertiseReport]): Observed =
  ## Runs `application` on the event loop beside a ticker.
  proc go(): Future[Observed] {.async.} =
    let ticker = Ticker(running: true)
    let ticking = ticker.run()
    let startTicks = ticker.ticks
    let report = await application()
    let ticksDuring = ticker.ticks - startTicks
    ticker.running = false
    await ticking
    return Observed(report: report, ticksDuring: ticksDuring)
  waitFor go()

suite "peer-cache advertisement work is budgeted":
  test "a frame repeating one digest a million times, into a filter whose header asks for 65535 evictions, costs a step per digest":
    let peer = peerIdN(0x02)
    let registry = newRegistryWithPeer(peer)
    check registry.applyAdvertiseV2(peer, oneBucketSnapshot(1)).outcome ==
      advApplied
    check registry.entries[peer].advertised.maxKicks == DefaultMaxKicks
    let d = digestN(7)
    let ad = Advertise(sequence: 2'u64, mode: amDelta,
      added: repeat(d, RepeatedDigests), removed: @[])
    let seen = observe(proc (): Future[AdvertiseReport] =
      registry.applyAdvertiseAsync(peer, ad))
    let report = seen.report
    checkpoint "outcome " & $report.outcome & ", steps " & $report.steps &
      " of " & $report.budget & ", slices " & $report.slices &
      ", ticker ran " & $seen.ticksDuring & " times meanwhile"
    check report.outcome == advApplied
    check registry.entries[peer].advertised.count == 1'u32
    # A look at every digest, and the two hashes that place the first.
    check report.steps <= RepeatedDigests + 2
    check report.steps <= report.budget
    check report.budget == advertiseStepBudget(ad)
    check report.slices > 1
    check report.slices >= report.steps div LongestSlice
    check seen.ticksDuring >= report.slices div 2
    check registry.findPeersWithBlob(d) == @[peer]
    check not registry.needsSnapshot(peer)

  test "a frame of distinct digests that overflows the filter stops at the first insertion the filter refuses":
    let peer = peerIdN(0x03)
    let registry = newRegistryWithPeer(peer)
    discard registry.applyAdvertiseV2(peer, oneBucketSnapshot(1))
    let ad = Advertise(sequence: 2'u64, mode: amDelta,
      added: digestRange(0, 100_000), removed: @[])
    let report = registry.applyAdvertise(peer, ad)
    checkpoint "outcome " & $report.outcome & ", steps " & $report.steps &
      " of " & $report.budget
    check report.outcome == advFilterFull
    check registry.entries[peer].advertised.count == uint32(OneBucketSlots)
    # Sixteen digests placed (a look and two hashes each), then one more
    # looked at, hashed twice and evicted for at most `DefaultMaxKicks`.
    check report.steps <=
      OneBucketSlots * 3 + 1 + 2 + int(DefaultMaxKicks)
    check registry.needsSnapshot(peer)
    check registry.findPeersWithBlob(digestN(0)).len == 0

  test "a frame that reaches its step budget stops there and the peer needs a snapshot":
    let peer = peerIdN(0x04)
    let registry = newRegistryWithPeer(peer)
    check registry.applyAdvertise(peer, Advertise(sequence: 1'u64,
      mode: amSnapshot, added: digestRange(0, 10), removed: @[])).outcome ==
      advApplied
    let large = Advertise(sequence: 2'u64, mode: amSnapshot,
      added: digestRange(1_000, 1_000), removed: @[])
    let stopped = registry.applyAdvertise(peer, large, budget = 100)
    checkpoint "outcome " & $stopped.outcome & ", steps " & $stopped.steps
    check stopped.outcome == advOverBudget
    check stopped.steps == 100
    check registry.needsSnapshot(peer)
    check registry.findPeersWithBlob(digestN(0)).len == 0
    let applied = registry.applyAdvertise(peer, large)
    check applied.outcome == advApplied
    check not registry.needsSnapshot(peer)
    for d in large.added:
      check registry.findPeersWithBlob(d) == @[peer]

  test "a snapshot that loads its filter to 90% applies within its budget":
    let peer = peerIdN(0x05)
    let registry = newRegistryWithPeer(peer)
    # 118,000 digests in the 131,072 slots `newCuckooFilter` gives them.
    let ad = Advertise(sequence: 1'u64, mode: amSnapshot,
      added: digestRange(0, 118_000), removed: @[])
    let seen = observe(proc (): Future[AdvertiseReport] =
      registry.applyAdvertiseAsync(peer, ad))
    let report = seen.report
    checkpoint "outcome " & $report.outcome & ", steps " & $report.steps &
      " of " & $report.budget & ", slices " & $report.slices &
      ", ticker ran " & $seen.ticksDuring & " times meanwhile"
    check report.outcome == advApplied
    check report.steps <= report.budget
    check report.slices >= report.steps div LongestSlice
    check seen.ticksDuring >= report.slices div 2
    var missing = 0
    for d in ad.added:
      if registry.findPeersWithBlob(d) != @[peer]:
        inc missing
    check missing == 0

  test "a received filter is read in slices":
    let peer = peerIdN(0x06)
    let registry = newRegistryWithPeer(peer)
    let sent = newCuckooFilter(capacity = 1_000_000'u32, seed = 0x51ce'i64)
    let digests = digestRange(0, 1_000)
    for d in digests:
      check sent.insert(bytes(d))
    let ad = AdvertiseV2(sequence: 1'u64, mode: amSnapshot,
      filterCapacity: 1_000_000'u32, filterCount: sent.count,
      filterBytes: sent.serialize())
    let seen = observe(proc (): Future[AdvertiseReport] =
      registry.applyAdvertiseV2Async(peer, ad))
    let report = seen.report
    checkpoint "outcome " & $report.outcome & ", steps " & $report.steps &
      " of " & $report.budget & ", slices " & $report.slices &
      ", ticker ran " & $seen.ticksDuring & " times meanwhile"
    check report.outcome == advApplied
    check report.slices > 1
    check report.slices >= report.steps div LongestSlice
    check seen.ticksDuring >= report.slices div 2
    for d in digests:
      check registry.findPeersWithBlob(d) == @[peer]

  test "an advertisement superseded while it runs in slices stops":
    let peer = peerIdN(0x07)
    let registry = newRegistryWithPeer(peer)
    discard registry.applyAdvertise(peer, Advertise(sequence: 1'u64,
      mode: amSnapshot, added: digestRange(0, 10), removed: @[]))
    # A delta large enough to need several slices; its first runs now.
    let pending = registry.applyAdvertiseAsync(peer, Advertise(
      sequence: 2'u64, mode: amDelta, added: digestRange(100, 100_000),
      removed: @[]))
    check not pending.finished
    # A snapshot arrives before the delta's next slice.
    let snapshot = Advertise(sequence: 3'u64, mode: amSnapshot,
      added: digestRange(200_000, 10), removed: @[])
    check registry.applyAdvertise(peer, snapshot).outcome == advApplied
    let report = waitFor pending
    checkpoint "outcome " & $report.outcome & ", steps " & $report.steps &
      ", slices " & $report.slices
    check report.outcome == advSuperseded
    # The delta changed only the filter the snapshot replaced.
    check not registry.needsSnapshot(peer)
    check registry.entries[peer].advertised.count == 10'u32
    for d in snapshot.added:
      check registry.findPeersWithBlob(d) == @[peer]
