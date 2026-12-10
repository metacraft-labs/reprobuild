## Under `tmTls` a node applies a peer's cuckoo-filter advertisement
## (`mkAdvertiseV2`) only when it carries a signature that verifies under
## the key the TLS session bound to that peer. An advertisement without a
## signature is refused and counted with the ones whose signature fails;
## a signed one applies (the control).
##
## Peer A writes the unsigned frame itself (`sendRawFrameForTesting`), so
## nothing on the sending side adds a signature; the signed one goes
## through `sendAdvertiseV2`, which signs with A's TLS-bound key.

import std/[asyncdispatch, os, times, unittest]

import repro_peer_cache

{.used.}

const
  PollIntervalMs = 50
  MaxWaitMs = 3_000

proc pumpFor(budgetMs: int; done: proc (): bool): bool =
  var waited = 0
  while waited < budgetMs:
    if done():
      return true
    try: poll(0) except ValueError: discard
    sleep(PollIntervalMs)
    waited += PollIntervalMs
  done()

proc digestN(value: byte): BlobDigest =
  var raw: array[32, byte]
  for i in 0 ..< 32:
    raw[i] = byte((int(value) * 17 + i) and 0xff)
  blobDigestFromBytes(raw)

proc filterAdvertising(sequence: uint64; d: BlobDigest): AdvertiseV2 =
  let cf = newCuckooFilter(capacity = 64'u32)
  doAssert cf.insert(bytes(d))
  AdvertiseV2(sequence: sequence, mode: amSnapshot, filterCapacity: 64'u32,
    filterCount: cf.count, filterBytes: cf.serialize())

suite "peer-cache TLS node refuses unsigned filter advertisements":
  test "an unsigned AdvertiseV2 is refused under tmTls and a signed one applies":
    let peers = waitFor spawnLoopbackTlsPeers(2,
      fleetTag = "unsigned_v2_" & $epochTime())
    try:
      waitFor dialAllLoopbackClients(peers)
      let a = peers[0]
      let b = peers[1]
      check pumpFor(MaxWaitMs, proc (): bool = b.registry.peerCount() >= 1)
      check pumpFor(MaxWaitMs, proc (): bool = a.registry.peerCount() >= 1)

      # 1) Unsigned: the frame A writes carries no signature at all.
      let unsignedDigest = digestN(0x11)
      let unsignedAd = filterAdvertising(1'u64, unsignedDigest)
      check unsignedAd.signature.len == 0
      waitFor a.client.sendRawFrameForTesting(b.peerId, mkAdvertiseV2,
        encodeAdvertiseV2(unsignedAd))
      check pumpFor(MaxWaitMs,
        proc (): bool = b.server.signatureRejectedCount >= 1)
      check b.registry.findPeersWithBlob(unsignedDigest).len == 0

      # 2) Signed (the control): the same shape, signed with A's TLS-bound
      # key, applies.
      let signedDigest = digestN(0x22)
      waitFor a.client.sendAdvertiseV2(b.peerId,
        filterAdvertising(2'u64, signedDigest))
      check pumpFor(MaxWaitMs, proc (): bool =
        b.registry.findPeersWithBlob(signedDigest) == @[a.peerId])
      check b.registry.findPeersWithBlob(unsignedDigest).len == 0
      check b.server.signatureRejectedCount == 1
    finally:
      waitFor shutdownLoopbackPeers(peers)
