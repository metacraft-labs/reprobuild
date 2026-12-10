## Pins the edge-case behaviour of the peer-cache wire codec, the peer
## registry, `Endpoint` equality, the tier-2 cache and tier-2 candidate
## ordering:
##
## - `decodeFrame` accepts exactly the documented version per message
##   kind (v1 for legacy kinds, v2 only for `mkAdvertiseV2`); a lower
##   version is refused just like a higher one.
## - Hello's `capTier2` bit, a v1 delta-mode Advertise and a v2
##   signature survive an encode/decode round trip.
## - Decoders refuse malformed payloads: a bool tag other than 0/1, a
##   `found = false` action-record reply that carries entry bytes, a
##   selector list above `MaxSelectorsPerResponse`, and a refusal reason
##   above `MaxRefusalReasonBytes`; a reason truncated to exactly the cap
##   by `encodeRefused` decodes.
## - The registry refuses a replayed or stale v1 delta (needs a
##   snapshot), applies an in-order v2 delta and flags a gapped one, lets
##   a snapshot clear a suspect peer, honours a snapshot's removed list,
##   returns `findPeersWithBlob` in ascending peer-id byte order, records
##   the tier-2 bit, and reports no snapshot need for an unknown peer.
## - `Endpoint` equality includes the port.
## - `Tier2Cache` counts upstream misses, self-advertises a blob pulled
##   from upstream, and seeds its self-advertised set from a warm store.
## - `sortTier2First` puts tier-2 peers first, preserving order within
##   each group.

import std/[options, os, strutils, unittest]

import repro_peer_cache

proc edgeDigest(tag: byte): BlobDigest =
  var raw: array[32, byte]
  for i in 0 ..< 32:
    raw[i] = byte((int(tag) * 13 + 5 * i + 1) and 0xff)
  blobDigestFromBytes(raw)

proc edgePeer(first: byte): PeerId =
  ## Peer id whose FIRST byte is `first`, so byte order is obvious.
  var raw: array[32, byte]
  raw[0] = first
  for i in 1 ..< 32:
    raw[i] = byte((int(first) + 17 * i) and 0xff)
  peerIdFromBytes(raw)

proc rawFrame(version: uint16; kind: MessageKind;
              payload: openArray[byte]): seq[byte] =
  ## A wire frame with an arbitrary version stamp (`encodeFrame` always
  ## stamps the correct one).
  result = @[]
  result.add(byte(version and 0xff'u16))
  result.add(byte((version shr 8) and 0xff'u16))
  let k = uint16(ord(kind))
  result.add(byte(k and 0xff'u16))
  result.add(byte((k shr 8) and 0xff'u16))
  let n = payload.len
  result.add(byte(n and 0xff))
  result.add(byte((n shr 8) and 0xff))
  result.add(byte((n shr 16) and 0xff))
  result.add(byte((n shr 24) and 0xff))
  for b in payload:
    result.add(b)

proc helloPayload(): seq[byte] =
  encodeHello(Hello(peerId: edgePeer(0x01), listenPort: 7000'u16,
                    capabilities: 0'u32, capTier2: false))

proc newEdgeRegistry(): PeerRegistry =
  newPeerRegistry(edgePeer(0xf0), initEndpoint("127.0.0.1", Port(1)))

proc snapshotV1(sequence: uint64; added: seq[BlobDigest];
                removed: seq[BlobDigest] = @[]): Advertise =
  Advertise(sequence: sequence, mode: amSnapshot,
            added: added, removed: removed)

proc deltaV1(sequence: uint64; added: seq[BlobDigest];
             removed: seq[BlobDigest] = @[]): Advertise =
  Advertise(sequence: sequence, mode: amDelta,
            added: added, removed: removed)

proc freshTempDir(name: string): string =
  result = getTempDir() / name
  if dirExists(result):
    removeDir(result)

proc missingUpstream(d: BlobDigest): Option[seq[byte]] {.gcsafe.} =
  none(seq[byte])

proc servingUpstream(served: BlobDigest;
                     payload: seq[byte]): UpstreamCacheClient =
  result = proc(d: BlobDigest): Option[seq[byte]] {.gcsafe.} =
    if d == served: some(payload) else: none(seq[byte])

# ---------------------------------------------------------------------------
# Codec.
# ---------------------------------------------------------------------------

suite "peer-cache codec edges":
  test "edge: decodeFrame refuses a v1-stamped mkAdvertiseV2 frame":
    let payload = encodeAdvertiseV2(AdvertiseV2(
      sequence: 1'u64, mode: amSnapshot, filterCapacity: 1'u32,
      filterCount: 0'u32, filterBytes: @[], signature: @[]))
    # Sanity: the correctly stamped v2 frame decodes.
    let good = decodeFrame(encodeFrame(mkAdvertiseV2, payload))
    check good.version == PeerCacheProtocolVersionV2
    check good.messageKind == mkAdvertiseV2
    expect PeerCacheCodecError:
      discard decodeFrame(rawFrame(PeerCacheProtocolVersion,
                                   mkAdvertiseV2, payload))

  test "edge: decodeFrame refuses a version-0 Hello frame":
    expect PeerCacheCodecError:
      try:
        discard decodeFrame(rawFrame(0'u16, mkHello, helloPayload()))
      except PeerCacheCodecError as err:
        check err.msg.toLowerAscii().contains("version")
        raise

  test "edge: Hello with capTier2 = true round-trips":
    let msg = Hello(peerId: edgePeer(0x22), listenPort: 4242'u16,
                    capabilities: 3'u32, capTier2: true)
    let decoded = decodeHello(encodeHello(msg))
    check decoded.capTier2
    check decoded.listenPort == 4242'u16
    check decoded.capabilities == 3'u32
    check decoded.peerId == msg.peerId

  test "edge: Hello with a capTier2 tag byte of 2 is refused":
    var payload = encodeHello(Hello(peerId: edgePeer(0x23),
      listenPort: 1'u16, capabilities: 0'u32, capTier2: true))
    payload[^1] = 2'u8
    expect PeerCacheCodecError:
      discard decodeHello(payload)

  test "edge: FetchResponse with a truncated tag byte of 2 is refused":
    var payload = encodeFetchResponse(FetchResponse(
      digest: edgeDigest(0x01), truncated: false, payload: @[1'u8, 2'u8]))
    # The bool follows the 32-byte digest.
    payload[32] = 2'u8
    expect PeerCacheCodecError:
      discard decodeFetchResponse(payload)

  test "edge: v1 Advertise in delta mode round-trips":
    let msg = deltaV1(7'u64, @[edgeDigest(0x02)], @[edgeDigest(0x03)])
    let decoded = decodeAdvertise(encodeAdvertise(msg))
    check decoded.mode == amDelta
    check decoded.sequence == 7'u64
    check decoded.added == @[edgeDigest(0x02)]
    check decoded.removed == @[edgeDigest(0x03)]

  test "edge: AdvertiseV2 64-byte signature round-trips byte for byte":
    var sig = newSeq[byte](64)
    for i in 0 ..< sig.len:
      sig[i] = byte(i + 1)
    let msg = AdvertiseV2(sequence: 9'u64, mode: amSnapshot,
      filterCapacity: 1'u32, filterCount: 0'u32,
      filterBytes: @[0xaa'u8, 0xbb'u8], signature: sig)
    let decoded = decodeAdvertiseV2(encodeAdvertiseV2(msg))
    check decoded.signature == sig
    check decoded.filterBytes == @[0xaa'u8, 0xbb'u8]

  test "edge: found=false action-record reply carrying one entry byte is refused":
    let payload = encodeGetActionRecordResponse(GetActionRecordResponse(
      weakFingerprint: edgeDigest(0x04), strongFingerprint: edgeDigest(0x05),
      found: false, entry: @[0x42'u8]))
    expect PeerCacheCodecError:
      discard decodeGetActionRecordResponse(payload)

  test "edge: found=false action-record reply with no entry bytes decodes":
    let decoded = decodeGetActionRecordResponse(
      encodeGetActionRecordResponse(GetActionRecordResponse(
        weakFingerprint: edgeDigest(0x04),
        strongFingerprint: edgeDigest(0x05), found: false, entry: @[])))
    check not decoded.found
    check decoded.entry.len == 0

  test "edge: selector list one above MaxSelectorsPerResponse is refused":
    var selectors = newSeq[MemoSelector](MaxSelectorsPerResponse + 1)
    for i in 0 ..< selectors.len:
      selectors[i] = MemoSelector(pathSetDigest: edgeDigest(0x06),
                                  strongFingerprint: edgeDigest(0x07))
    let payload = encodeGetSelectorsResponse(GetSelectorsResponse(
      weakFingerprint: edgeDigest(0x08), selectors: selectors))
    expect PeerCacheCodecError:
      discard decodeGetSelectorsResponse(payload)

  test "edge: selector list of exactly MaxSelectorsPerResponse decodes":
    var selectors = newSeq[MemoSelector](MaxSelectorsPerResponse)
    for i in 0 ..< selectors.len:
      selectors[i] = MemoSelector(pathSetDigest: edgeDigest(0x06),
                                  strongFingerprint: edgeDigest(0x07))
    let decoded = decodeGetSelectorsResponse(encodeGetSelectorsResponse(
      GetSelectorsResponse(weakFingerprint: edgeDigest(0x08),
                           selectors: selectors)))
    check decoded.selectors.len == MaxSelectorsPerResponse

  test "edge: an over-long refusal reason is truncated to the cap and decodes":
    let longReason = repeat('r', MaxRefusalReasonBytes + 88)
    let decoded = decodeRefused(encodeRefused(RefusedNotice(
      refusedTag: 3'u16, refusalClass: 2'u8, reason: longReason)))
    check decoded.reason.len == MaxRefusalReasonBytes
    check decoded.reason == longReason[0 ..< MaxRefusalReasonBytes]
    check decoded.refusedTag == 3'u16
    check decoded.refusalClass == 2'u8

  test "edge: decodeRefused rejects a reason one byte over the cap":
    let n = MaxRefusalReasonBytes + 1
    var payload: seq[byte] = @[]
    payload.add(1'u8) # refusedTag (u16 LE)
    payload.add(0'u8)
    payload.add(1'u8) # refusalClass
    payload.add(byte(n and 0xff)) # reason length (u32 LE)
    payload.add(byte((n shr 8) and 0xff))
    payload.add(0'u8)
    payload.add(0'u8)
    for i in 0 ..< n:
      payload.add(byte(ord('x')))
    expect PeerCacheCodecError:
      discard decodeRefused(payload)

# ---------------------------------------------------------------------------
# Registry.
# ---------------------------------------------------------------------------

suite "peer-cache registry edges":
  test "edge: a v1 delta replaying an old sequence is refused and needs a snapshot":
    let reg = newEdgeRegistry()
    let peer = edgePeer(0x40)
    reg.addPeer(peer, initEndpoint("127.0.0.1", Port(40000)))
    reg.applyAdvertise(peer, snapshotV1(5'u64, @[edgeDigest(0x10)]))
    reg.applyAdvertise(peer, deltaV1(6'u64, @[edgeDigest(0x11)]))
    check not reg.needsSnapshot(peer)
    check reg.findPeersWithBlob(edgeDigest(0x11)) == @[peer]
    # Replay of sequence 6 carrying a new digest.
    reg.applyAdvertise(peer, deltaV1(6'u64, @[edgeDigest(0x12)]))
    check reg.needsSnapshot(peer)
    check reg.findPeersWithBlob(edgeDigest(0x12)).len == 0

  test "edge: a v1 delta older than the last sequence needs a snapshot":
    let reg = newEdgeRegistry()
    let peer = edgePeer(0x41)
    reg.addPeer(peer, initEndpoint("127.0.0.1", Port(40001)))
    reg.applyAdvertise(peer, snapshotV1(10'u64, @[edgeDigest(0x13)]))
    reg.applyAdvertise(peer, deltaV1(3'u64, @[edgeDigest(0x14)]))
    check reg.needsSnapshot(peer)

  test "edge: v2 in-order delta is applied and a gapped v2 delta needs a snapshot":
    let reg = newEdgeRegistry()
    let peer = edgePeer(0x42)
    reg.addPeer(peer, initEndpoint("127.0.0.1", Port(40002)))
    # The sender's side: a registry whose self set we advertise.
    let sender = newPeerRegistry(peer, initEndpoint("127.0.0.1", Port(40002)))
    sender.selfAddBlob(edgeDigest(0x20))
    var snap = sender.snapshotV2For(edgePeer(0xf0))
    snap.sequence = 1'u64
    reg.applyAdvertiseV2(peer, snap)
    check not reg.needsSnapshot(peer)
    check reg.findPeersWithBlob(edgeDigest(0x20)) == @[peer]

    sender.selfAddBlob(edgeDigest(0x21))
    var delta = sender.snapshotV2For(edgePeer(0xf0))
    delta.mode = amDelta
    delta.sequence = 2'u64
    reg.applyAdvertiseV2(peer, delta)
    check not reg.needsSnapshot(peer)
    check reg.findPeersWithBlob(edgeDigest(0x21)) == @[peer]

    sender.selfAddBlob(edgeDigest(0x22))
    var gapped = sender.snapshotV2For(edgePeer(0xf0))
    gapped.mode = amDelta
    gapped.sequence = 5'u64
    reg.applyAdvertiseV2(peer, gapped)
    check reg.needsSnapshot(peer)

  test "edge: a v1 snapshot clears a suspect peer":
    let reg = newEdgeRegistry()
    let peer = edgePeer(0x43)
    reg.addPeer(peer, initEndpoint("127.0.0.1", Port(40003)))
    reg.applyAdvertise(peer, snapshotV1(1'u64, @[edgeDigest(0x30)]))
    reg.applyAdvertise(peer, deltaV1(9'u64, @[])) # gap
    check reg.needsSnapshot(peer)
    reg.applyAdvertise(peer, snapshotV1(10'u64, @[edgeDigest(0x31)]))
    check not reg.needsSnapshot(peer)
    check reg.findPeersWithBlob(edgeDigest(0x31)) == @[peer]

  test "edge: a v1 snapshot does not advertise digests on its removed list":
    let reg = newEdgeRegistry()
    let peer = edgePeer(0x44)
    reg.addPeer(peer, initEndpoint("127.0.0.1", Port(40004)))
    reg.applyAdvertise(peer, snapshotV1(1'u64,
      @[edgeDigest(0x32), edgeDigest(0x33)], removed = @[edgeDigest(0x33)]))
    check reg.findPeersWithBlob(edgeDigest(0x32)) == @[peer]
    check reg.findPeersWithBlob(edgeDigest(0x33)).len == 0

  test "edge: findPeersWithBlob returns peers in ascending id order":
    let reg = newEdgeRegistry()
    let low = edgePeer(0x10)
    let mid = edgePeer(0x20)
    let high = edgePeer(0x30)
    let d = edgeDigest(0x34)
    for p in [high, low, mid]:
      reg.addPeer(p, initEndpoint("127.0.0.1", Port(40005)))
      reg.applyAdvertise(p, snapshotV1(1'u64, @[d]))
    check reg.findPeersWithBlob(d) == @[low, mid, high]

  test "edge: setPeerTier2 records the tier-2 bit":
    let reg = newEdgeRegistry()
    let peer = edgePeer(0x45)
    reg.addPeer(peer, initEndpoint("127.0.0.1", Port(40006)))
    check not reg.isPeerTier2(peer)
    reg.setPeerTier2(peer, true)
    check reg.isPeerTier2(peer)
    reg.setPeerTier2(peer, false)
    check not reg.isPeerTier2(peer)

  test "edge: needsSnapshot is false for an unknown peer":
    let reg = newEdgeRegistry()
    check not reg.needsSnapshot(edgePeer(0x46))

  test "edge: sortTier2First puts tier-2 peers first and keeps group order":
    let reg = newEdgeRegistry()
    let a = edgePeer(0x50)
    let b = edgePeer(0x51)
    let c = edgePeer(0x52)
    let t = edgePeer(0x53)
    for p in [a, b, c, t]:
      reg.addPeer(p, initEndpoint("127.0.0.1", Port(40007)))
    reg.setPeerTier2(b, true)
    reg.setPeerTier2(t, true)
    check sortTier2First(reg, @[a, b, c, t]) == @[b, t, a, c]

# ---------------------------------------------------------------------------
# Types.
# ---------------------------------------------------------------------------

suite "peer-cache endpoint equality":
  test "edge: Endpoint equality includes the port":
    let a = initEndpoint("127.0.0.1", Port(1000))
    let b = initEndpoint("127.0.0.1", Port(1001))
    check not (a == b)
    check a == initEndpoint("127.0.0.1", Port(1000))
    check not (a == initEndpoint("127.0.0.2", Port(1000)))

# ---------------------------------------------------------------------------
# Tier-2 cache.
# ---------------------------------------------------------------------------

suite "peer-cache tier-2 cache edges":
  test "edge: tier-2 lookup counts an upstream miss":
    let dir = freshTempDir("repro_peer_cache_edges_tier2_miss")
    let ds = newDiskStore(dir, maxBytes = 1024'u64 * 1024'u64)
    let reg = newEdgeRegistry()
    let tier = newTier2Cache(ds, reg, missingUpstream)
    check tier.lookup(edgeDigest(0x60)).isNone
    check tier.upstreamMisses == 1'u64
    check tier.upstreamHits == 0'u64
    check tier.localHits == 0'u64
    removeDir(dir)

  test "edge: a blob pulled from upstream joins the self-advertised snapshot":
    let dir = freshTempDir("repro_peer_cache_edges_tier2_pull")
    let ds = newDiskStore(dir, maxBytes = 1024'u64 * 1024'u64)
    let reg = newEdgeRegistry()
    let d = edgeDigest(0x61)
    let payload = @[0x01'u8, 0x02'u8, 0x03'u8]
    let tier = newTier2Cache(ds, reg, servingUpstream(d, payload))
    check d notin reg.snapshotFor(edgePeer(0x01)).added
    let got = tier.lookup(d)
    check got.isSome
    check got.get() == payload
    check tier.upstreamHits == 1'u64
    check d in reg.snapshotFor(edgePeer(0x01)).added
    removeDir(dir)

  test "edge: a tier-2 cache over a warm store advertises the stored blobs":
    let dir = freshTempDir("repro_peer_cache_edges_tier2_warm")
    let ds = newDiskStore(dir, maxBytes = 1024'u64 * 1024'u64)
    let d1 = edgeDigest(0x62)
    let d2 = edgeDigest(0x63)
    check ds.store(d1, @[0x11'u8])
    check ds.store(d2, @[0x22'u8, 0x33'u8])
    let reg = newEdgeRegistry()
    discard newTier2Cache(ds, reg)
    let snap = reg.snapshotFor(edgePeer(0x01))
    check d1 in snap.added
    check d2 in snap.added
    removeDir(dir)
