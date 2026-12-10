## Edge behaviour of memo attestations (`memo_attestation.nim`), the SWIM
## membership state machine (`swim.nim`) and the two-phase publish/lookup
## (`two_phase.nim`).
##
## ATTESTATIONS:
##   * an attestation dated beyond the clock-skew allowance is refused as
##     dated in the future, even when it lies inside its leaf's window;
##   * an attestation by a revoked issuer is refused;
##   * an execution-lease leaf may not publish: `attest` raises for it, and
##     an entry a lease leaf signed anyway does not verify;
##   * a leaf from a CA the consumer does not trust is refused as such, and
##     is NOT reported as merely expired (which would spare the serving peer
##     from suspicion).
##
## SWIM (Das, Gupta & Motivala 2002):
##   * a peer suspected AT its current incarnation refutes by bumping it;
##   * a Suspected member is confirmed once `swimSuspectTimeoutMs` has passed,
##     and a Confirmed member is removed once `swimConfirmTimeoutMs` has passed
##     (the status time is back-dated, so no wall-clock wait);
##   * in the dissemination buffer a Suspect/Confirmed update supersedes a
##     pending same-incarnation Alive, and an Alive does not overwrite a
##     pending Suspect;
##   * same-incarnation Alive gossip does not clear a suspicion (only a
##     refutation with a higher incarnation does), and revives a Confirmed
##     member.
##
## TWO-PHASE:
##   * `decodeTwoPhaseBundle` refuses trailing bytes;
##   * a current-format (v4) memo entry passes `memoEntryRefusal`; a v3 entry
##     is refused naming its version;
##   * `publishTwoPhase` refuses a record whose input changed since the
##     execution;
##   * over real TLS between two in-process nodes, `fetchTwoPhase` reports an
##     expired attestation WITHOUT suspecting the serving peer, and rejects
##     (with suspicion) an entry whose record disagrees with its PathSet.
##
## MOCK POLICY — none: real host CAs, leaves and ECDSA signatures; the SWIM
## engine's own handlers with a capturing transport (no sockets); real TLS
## on 127.0.0.1 between two nodes in this process for the lookup suite.

import std/[asyncdispatch, monotimes, nativesockets, options, os, sets,
            strutils, tables, tempfiles, times, unittest]

import repro_cas_store
import repro_local_store
import repro_peer_cache
import repro_cli_support/peer_cache_wiring

import ./m7_test_pki

# ---------------------------------------------------------------------------
# Attestation fixtures.
# ---------------------------------------------------------------------------

proc hostNode(base, name: string): HostIdentity =
  let dir = base / name
  loadOrCreateHostIdentity(dir / "host-ca.crt", dir / "host-ca.key")

proc anchorsFor(base: string; ids: openArray[HostIdentity]): TrustAnchorSet =
  let dir = base / "anchors"
  createDir(dir)
  for id in ids:
    writeFile(dir / ($id.hostId & ".crt"), id.ca.certPem)
  loadTrustAnchorDir(dir)

proc unsignedEntry(weak: int): MemoEntry =
  var raw: array[32, byte]
  raw[0] = byte(weak)
  raw[1] = 0x5A
  let d = blobDigestFromBytes(raw)
  MemoEntry(weakFingerprint: d, pathSetDigest: d, strongFingerprint: d,
    recordBytes: @[byte 1, 2, 3], outputDigests: @[])

proc attestedEntry(weak: int; leaf: LeafCredential; now: int64): MemoEntry =
  result = unsignedEntry(weak)
  attest(result, leaf, now)

# ---------------------------------------------------------------------------
# SWIM fixtures.
# ---------------------------------------------------------------------------

proc swimPeer(n: int): PeerId =
  var raw: array[32, byte]
  raw[0] = byte(n)
  raw[31] = 0xA5
  peerIdFromBytes(raw)

proc swimEndpoint(n: int): Endpoint =
  initEndpoint("127.0.0.1", Port(17_000 + n))

proc capturingTransport(acks: ref seq[seq[byte]]): SwimTransport =
  ## A transport that records every ack the engine sends and drops
  ## everything else (no directory, no sockets).
  let dropFrame = proc (target: Endpoint; payload: seq[byte])
                      {.gcsafe, closure.} =
    discard
  let captureAck = proc (target: Endpoint; payload: seq[byte])
                       {.gcsafe, closure.} =
    acks[].add(payload)
  let dropStandalone = proc (target: Endpoint; kind: MessageKind;
                             payload: seq[byte]) {.gcsafe, closure.} =
    discard
  SwimTransport(sendProbe: dropFrame, sendAck: captureAck,
    sendProbeReq: dropFrame, sendIndirectAck: dropFrame,
    sendStandalone: dropStandalone)

proc newTestSwimEngine(n: int; cfg = defaultSwimConfig();
                       transport: SwimTransport = nil): SwimEngine =
  let self = swimPeer(n)
  let registry = newPeerRegistry(self, swimEndpoint(n))
  newSwimEngine(self, swimEndpoint(n), registry, cfg, transport)

proc member(n: int; status: SwimMemberStatus; incarnation: uint64): SwimMember =
  SwimMember(peerId: swimPeer(n), endpoint: swimEndpoint(n), status: status,
    incarnation: incarnation)

proc gossipStatusesAfterProbe(engine: SwimEngine; acks: ref seq[seq[byte]];
                              about: PeerId): seq[SwimMemberStatus] =
  ## Delivers one direct probe from a fresh peer and returns the statuses the
  ## engine's ack piggybacks for `about`.
  acks[].setLen(0)
  engine.handleProbe(SwimProbe(sourcePeerId: swimPeer(200),
    sourceEndpoint: swimEndpoint(200), targetPeerId: engine.selfPeerId,
    sourceIncarnation: 0'u64))
  doAssert acks[].len == 1
  let ack = decodeSwimAck(acks[][0])
  for m in ack.gossip:
    if m.peerId == about:
      result.add(m.status)

# ---------------------------------------------------------------------------
# Two-phase fixtures.
# ---------------------------------------------------------------------------

proc keyOf(label: string): BlobDigest =
  digestOf(label.toOpenArrayByte(0, label.high))

proc checksumRecord(inputs: openArray[string]): ActionResultRecord =
  ## A checksum-policy record of one execution that read `inputs` and
  ## produced no output blob: everything the publication rule asks of a
  ## record that may cross hosts, without the build engine.
  result.policy = ffpChecksum
  result.outputPayloadKind = opkCasBlobs
  for path in inputs:
    var input = observeFile(path, ffpChecksum)
    input.path = path
    result.inputs.add(input)

proc contextFor(ws, label: string): TwoPhaseContext =
  TwoPhaseContext(peerKey: keyOf(label), cwd: ws, workspaceRoot: ws,
    portable: false)

proc injectEntry(storage: PeerCacheStorage; cacheRoot: string;
                 ctx: TwoPhaseContext;
                 entryRecord, pathSetRecord: ActionResultRecord;
                 leaf: LeafCredential; issuedAt = 0'i64) =
  ## Writes into the node serving `cacheRoot` a memo entry carrying
  ## `entryRecord`, keyed by the PathSet of `pathSetRecord` (the identities
  ## observed here, so the consumer's strong fingerprint matches it), and the
  ## PathSet blob itself; attested by `leaf` at `issuedAt`.
  let pathSet = pathSetOf(normalizeRecord(pathSetRecord, ctx), ctx)
  let pathSetBytes = encodePeerPathSet(pathSet)
  let pathSetDigest = digestOf(pathSetBytes)
  let identities = identitiesFor(pathSet, ctx)
  var entry = MemoEntry(weakFingerprint: ctx.peerKey,
    pathSetDigest: pathSetDigest,
    strongFingerprint: twoPhaseStrongFingerprint(ctx.peerKey, pathSetDigest,
      identities),
    recordBytes: encodeActionResultRecord(normalizeRecord(entryRecord, ctx)),
    evidenceLevel: elComplete, evidenceSource: builtinEvidence("write-text"))
  var cas = openCasStore(cacheRoot)
  defer: cas.close()
  discard cas.casPut(pathSetBytes)
  attest(entry, leaf, issuedAt)
  doAssert storage.memo.writeMemoEntry(entry)

# ---------------------------------------------------------------------------

suite "memo attestation refusal edges":

  test "an attestation dated beyond the clock skew is refused even inside its leaf's window":
    let base = createTempDir("pc-att-future-", "")
    defer: removeDir(base)
    let a = hostNode(base, "a")
    let anchors = anchorsFor(base, [a])
    let noRevoked = initHashSet[PeerId]()
    let t0 = getTime().toUnix
    let leaf = mintLeaf(a, lrDaemon, now = t0)
    # Dated 15 minutes ahead: inside the leaf's hour, beyond the 5-minute
    # skew allowance.
    let issuedAt = t0 + LeafClockSkewSeconds + 600
    let entry = attestedEntry(1, leaf, issuedAt)
    let early = verifyAttestation(entry, anchors, noRevoked, t0)
    check not early.ok
    check not early.expired
    check "future" in early.reason
    # Control: once the consumer's clock is within the skew of it, the same
    # entry verifies.
    let later = verifyAttestation(entry, anchors, noRevoked, t0 + 700)
    check later.ok
    check later.issuer == a.hostId

  test "an attestation by a revoked issuer is refused":
    let base = createTempDir("pc-att-revoked-", "")
    defer: removeDir(base)
    let a = hostNode(base, "a")
    let anchors = anchorsFor(base, [a])
    let t0 = getTime().toUnix
    let entry = attestedEntry(2, mintLeaf(a, lrDaemon, now = t0), t0)
    # Control: not revoked, accepted.
    check verifyAttestation(entry, anchors, initHashSet[PeerId](), t0 + 60).ok
    let verdict = verifyAttestation(entry, anchors, toHashSet([a.hostId]),
      t0 + 60)
    check not verdict.ok
    check not verdict.expired
    check "revoked" in verdict.reason

  test "a lease-role leaf may not attest a memo entry, and its signature does not verify":
    let base = createTempDir("pc-att-lease-", "")
    defer: removeDir(base)
    let a = hostNode(base, "a")
    let anchors = anchorsFor(base, [a])
    let t0 = getTime().toUnix
    check lrLease notin PublishingRoles
    let leaseLeaf = mintLeaf(a, lrLease, now = t0)
    var refused = unsignedEntry(3)
    expect IdentityError:
      attest(refused, leaseLeaf, t0)
    # Signed by the lease leaf anyway (what a compromised lease would send):
    # the consumer refuses it by the leaf's role.
    var forged = unsignedEntry(3)
    forged.issuerHostId = leaseLeaf.hostId
    forged.issuerLeafDer = leaseLeaf.cert.certDer
    forged.issuedAtUnix = t0
    var sigBytes: seq[byte] = @[]
    withKeypair(leaseLeaf.key, kp):
      let sig = signMessage(kp, attestationMessage(forged))
      for b in sig:
        sigBytes.add(b)
    forged.issuerSignature = sigBytes
    let verdict = verifyAttestation(forged, anchors, initHashSet[PeerId](),
      t0 + 60)
    check not verdict.ok
    check "lease" in verdict.reason
    # Control: the same host's daemon leaf attests and verifies.
    let control = attestedEntry(3, mintLeaf(a, lrDaemon, now = t0), t0)
    check verifyAttestation(control, anchors, initHashSet[PeerId](),
      t0 + 60).ok

  test "a leaf from an untrusted CA is refused as an issuer, never reported as expired":
    let base = createTempDir("pc-att-unknown-ca-", "")
    defer: removeDir(base)
    let a = hostNode(base, "a")
    let stranger = hostNode(base, "stranger")
    let anchors = anchorsFor(base, [a]) # the stranger is not pinned
    let noRevoked = initHashSet[PeerId]()
    let t0 = getTime().toUnix
    let entry = attestedEntry(4, mintLeaf(stranger, lrDaemon, now = t0), t0)
    for at in [t0 + 60,
               t0 + MaxLeafTtlSeconds + LeafClockSkewSeconds + 60]:
      let verdict = verifyAttestation(entry, anchors, noRevoked, at)
      check not verdict.ok
      check not verdict.expired
      check "issuer leaf refused" in verdict.reason

suite "SWIM state machine edges (no sockets, no waits)":

  test "a peer suspected at its current incarnation refutes by bumping it":
    let engine = newTestSwimEngine(1)
    check engine.selfIncarnation == 0'u64
    engine.injectIncomingSuspect(SwimMember(peerId: engine.selfPeerId,
      endpoint: engine.selfEndpoint, status: smsSuspected, incarnation: 0'u64))
    check engine.selfIncarnation == 1'u64
    # A stale suspicion (an older incarnation) is already refuted.
    engine.injectIncomingSuspect(SwimMember(peerId: engine.selfPeerId,
      endpoint: engine.selfEndpoint, status: smsSuspected, incarnation: 0'u64))
    check engine.selfIncarnation == 1'u64
    # Suspected again at the new current incarnation: refutes again.
    engine.injectIncomingSuspect(SwimMember(peerId: engine.selfPeerId,
      endpoint: engine.selfEndpoint, status: smsSuspected, incarnation: 1'u64))
    check engine.selfIncarnation == 2'u64

  test "a Confirmed member is removed once swimConfirmTimeoutMs has passed":
    var cfg = defaultSwimConfig()
    cfg.swimSuspectTimeoutMs = 60_000
    cfg.swimConfirmTimeoutMs = 60_000
    let engine = newTestSwimEngine(10, cfg)
    for n in [11, 12]:
      engine.applyMemberUpdate(member(n, smsAlive, 1'u64))
      engine.applyMemberUpdate(member(n, smsConfirmed, 1'u64))
      check swimPeer(n) in engine.confirmedMembers()
    # Peer 11 was confirmed two minutes ago; peer 12 just now.
    var entry = engine.registry.entries[swimPeer(11)]
    entry.swimStatusSince = getMonoTime() - initDuration(seconds = 120)
    engine.registry.entries[swimPeer(11)] = entry
    waitFor engine.runProtocolPeriod()
    check not engine.registry.hasPeer(swimPeer(11))
    check engine.registry.hasPeer(swimPeer(12))
    check swimPeer(12) in engine.confirmedMembers()

  test "a Suspected member is confirmed once swimSuspectTimeoutMs has passed":
    var cfg = defaultSwimConfig()
    cfg.swimSuspectTimeoutMs = 60_000
    cfg.swimConfirmTimeoutMs = 600_000
    cfg.swimProbeTimeoutMs = 50
    let engine = newTestSwimEngine(15, cfg)
    engine.applyMemberUpdate(member(16, smsAlive, 1'u64))
    engine.applyMemberUpdate(member(16, smsSuspected, 1'u64))
    check engine.registry.entries[swimPeer(16)].swimStatus == smsSuspected
    # Suspected two minutes ago, twice the suspect timeout.
    var entry = engine.registry.entries[swimPeer(16)]
    entry.swimStatusSince = getMonoTime() - initDuration(seconds = 120)
    engine.registry.entries[swimPeer(16)] = entry
    waitFor engine.runProtocolPeriod()
    check engine.registry.entries[swimPeer(16)].swimStatus == smsConfirmed
    check swimPeer(16) in engine.confirmedMembers()

  test "a same-incarnation Suspect or Confirmed supersedes a pending Alive in the gossip buffer":
    let acks = new(seq[seq[byte]])
    let engine = newTestSwimEngine(20, transport = capturingTransport(acks))
    engine.running = true
    engine.enqueueGossip(member(21, smsAlive, 3'u64))
    engine.enqueueGossip(member(21, smsSuspected, 3'u64))
    check gossipStatusesAfterProbe(engine, acks, swimPeer(21)) ==
      @[smsSuspected]
    engine.enqueueGossip(member(21, smsConfirmed, 3'u64))
    check gossipStatusesAfterProbe(engine, acks, swimPeer(21)) ==
      @[smsConfirmed]

  test "a same-incarnation Alive does not overwrite a pending Suspect in the gossip buffer":
    let acks = new(seq[seq[byte]])
    let engine = newTestSwimEngine(30, transport = capturingTransport(acks))
    engine.running = true
    engine.enqueueGossip(member(31, smsSuspected, 5'u64))
    engine.enqueueGossip(member(31, smsAlive, 5'u64))
    check gossipStatusesAfterProbe(engine, acks, swimPeer(31)) ==
      @[smsSuspected]
    # A higher incarnation (a refutation) does replace it.
    engine.enqueueGossip(member(31, smsAlive, 6'u64))
    check gossipStatusesAfterProbe(engine, acks, swimPeer(31)) == @[smsAlive]

  test "same-incarnation Alive gossip leaves a suspicion standing and revives a Confirmed member":
    let engine = newTestSwimEngine(40)
    let p = swimPeer(41)
    engine.applyMemberUpdate(member(41, smsAlive, 4'u64))
    engine.applyMemberUpdate(member(41, smsSuspected, 4'u64))
    check p in engine.suspectedMembers()
    engine.applyMemberUpdate(member(41, smsAlive, 4'u64))
    check p in engine.suspectedMembers()
    check p notin engine.aliveMembers()
    # The member's own refutation (a higher incarnation) clears it.
    engine.applyMemberUpdate(member(41, smsAlive, 5'u64))
    check p in engine.aliveMembers()
    # A Confirmed member that is heard from Alive at the same incarnation is
    # revived.
    let r = swimPeer(42)
    engine.applyMemberUpdate(member(42, smsAlive, 2'u64))
    engine.applyMemberUpdate(member(42, smsConfirmed, 2'u64))
    check r in engine.confirmedMembers()
    engine.applyMemberUpdate(member(42, smsAlive, 2'u64))
    check r in engine.aliveMembers()
    check r notin engine.confirmedMembers()

suite "two-phase bundle, publish and memo-entry format edges":

  test "decodeTwoPhaseBundle refuses trailing bytes after the bundle":
    let bundle = TwoPhaseBundle(entryBytes: @[byte 1, 2, 3],
      pathSetBytes: @[byte 4, 5], identities: @["file:00", AbsentIdentity],
      blobs: @[@[byte 9, 9, 9]])
    let encoded = encodeTwoPhaseBundle(bundle)
    let back = decodeTwoPhaseBundle(encoded)
    check back.entryBytes == bundle.entryBytes
    check back.identities == bundle.identities
    check back.blobs == bundle.blobs
    var trailing = encoded
    trailing.add(0'u8)
    expect ValueError:
      discard decodeTwoPhaseBundle(trailing)

  test "a current-format memo entry is usable across hosts and a version-3 one is refused naming its version":
    let base = createTempDir("pc-two-phase-format-", "")
    defer: removeDir(base)
    let mainC = base / "main.c"
    writeFile(mainC, "int main;\n")
    let record = checksumRecord([mainC])
    var entry = unsignedEntry(5)
    entry.recordBytes = encodeActionResultRecord(record)
    entry.evidenceLevel = elComplete
    entry.evidenceSource = builtinEvidence("write-text")
    # What this build writes (level and source stated) decodes as the
    # current format, and passes the rule.
    let current = decodeMemoEntry(encodeMemoEntry(entry))
    check current.formatVersion == MemoEntryVersion
    check current.formatVersion >= FirstPublishedTraceEntryVersion
    check memoEntryRefusal(current, record) == ""
    # A level and no source is a version-3 entry: refused, naming it.
    var legacy = entry
    legacy.evidenceSource = UnstatedEvidence
    let v3 = decodeMemoEntry(encodeMemoEntry(legacy))
    check v3.formatVersion == 3'u16
    check "version 3" in memoEntryRefusal(v3, record)

  test "publishTwoPhase refuses a record whose input changed since execution":
    let base = createTempDir("pc-two-phase-publish-", "")
    defer: removeDir(base)
    let ws = base / "ws"
    createDir(ws / "src")
    let mainC = ws / "src" / "main.c"
    writeFile(mainC, "int main;\n")
    let identity = hostNode(base, "producer")
    let leaf = mintLeaf(identity, lrDaemon)
    let attestor: LeafProvider = proc(): LeafCredential {.gcsafe, closure.} =
      {.cast(gcsafe).}:
        leaf
    let store = openPeerMemoStore(base / "memo")
    var cas = openCasStore(base / "cas")
    defer: cas.close()
    let record = checksumRecord([mainC])
    # Control: unchanged since the execution, it is published.
    let published = publishTwoPhase(store, cas, record, contextFor(ws, "a"),
      attestor, elComplete, builtinEvidence("write-text"))
    checkpoint(published.reason)
    check published.published
    # The input is edited after the execution: old outputs must not be paired
    # with the new content.
    writeFile(mainC, "int main(void) { return 1; }\n")
    let refused = publishTwoPhase(store, cas, record, contextFor(ws, "b"),
      attestor, elComplete, builtinEvidence("write-text"))
    checkpoint(refused.reason)
    check not refused.published
    check "input changed since execution" in refused.reason
    check store.listSelectors(keyOf("b")).len == 0

suite "two-phase lookup: report-only expiry versus rejection, over real TLS":

  test "fetchTwoPhase reports an expired attestation without suspicion and rejects a record that disagrees with its PathSet":
    let base = createTempDir("pc-two-phase-lookup-", "")
    defer: removeDir(base)
    let nodeA = newTestNode(base, "a")
    let nodeB = newTestNode(base, "b")
    mutualTrust([nodeA, nodeB])
    let ws = base / "ws"
    createDir(ws / "src")
    let mainC = ws / "src" / "main.c"
    let extraH = ws / "src" / "extra.h"
    writeFile(mainC, "int main;\n")
    writeFile(extraH, "#define EXTRA 1\n")
    let record = checksumRecord([mainC])
    let wider = checksumRecord([mainC, extraH])
    let cacheA = base / "node-a"
    let cacheB = base / "node-b"
    var hostA = startPeerCacheHost(tlsConfig(nodeA), nodeA.identity.hostId,
      cacheRoot = cacheA)
    defer: hostA.stop()
    # Node A serves what is in its memo store as stored (an honest node
    # re-attests or withholds a stale entry; a re-serving or older one may
    # not).
    let rawStorageA = openPeerCacheStorage(cacheA)
    hostA.server.memoEntryReader = proc(weak, strong: BlobDigest):
        Option[seq[byte]] {.gcsafe.} =
      {.cast(gcsafe).}:
        rawStorageA.memo.readMemoEntryBytes(weak, strong)
    let freshLeaf = mintNodeCredential(nodeA.identity, lrDaemon,
      identityPolicyOf(tpHardened))
    # A one-minute leaf that expired before node A's host CA was minted plus
    # the skew, used inside the CA's window: valid at its issue time, expired
    # at the consumer's clock.
    let caNotBefore = certValidityWindow(nodeA.identity.ca.certDer).notBefore
    let staleLeaf = mintLeaf(nodeA.identity, lrDaemon, ttlSeconds = 60,
      now = caNotBefore - 100)
    let controlCtx = contextFor(ws, "lookup-control")
    injectEntry(rawStorageA, cacheA, controlCtx, record, record, freshLeaf)
    let expiredCtx = contextFor(ws, "lookup-expired")
    injectEntry(rawStorageA, cacheA, expiredCtx, record, record, staleLeaf,
      issuedAt = caNotBefore + 10)
    let disagreeCtx = contextFor(ws, "lookup-disagrees")
    injectEntry(rawStorageA, cacheA, disagreeCtx, record, wider, freshLeaf)
    var hostB = startPeerCacheHost(
      tlsConfig(nodeB, seeds = @[initEndpoint("127.0.0.1", hostA.actualPort)]),
      nodeB.identity.hostId, cacheRoot = cacheB)
    defer: hostB.stop()
    require hostB.client.connectedPeers().len == 1
    let storageB = openPeerCacheStorage(cacheB)

    # Control: a current-format entry with a fresh attestation whose record
    # matches its PathSet is a hit.
    let control = waitFor fetchTwoPhase(hostB.client, controlCtx,
      localReaderFor(@[storageB]))
    checkpoint("control: " & control.reason)
    check control.hit
    check control.publicationRuleMisses == 0
    check hostB.client.suspectMarks == 0

    # Expired attestation: refused and reported, but the serving peer is not
    # suspected (a stale entry is not a forgery).
    let expired = waitFor fetchTwoPhase(hostB.client, expiredCtx,
      localReaderFor(@[storageB]))
    checkpoint("expired: " & expired.reason)
    check expired.selectorsOffered == 1
    check expired.strongMisses == 0
    check not expired.hit
    check "re-attest" in expired.reason
    check hostB.client.suspectMarks == 0

    # A record that disagrees with the PathSet its selector names: a
    # rejection with suspicion, not a quiet declared-set miss.
    let disagrees = waitFor fetchTwoPhase(hostB.client, disagreeCtx,
      localReaderFor(@[storageB]))
    checkpoint("disagrees: " & disagrees.reason)
    check disagrees.selectorsOffered == 1
    check disagrees.strongMisses == 0
    check not disagrees.hit
    check "disagrees with its path set" in disagrees.reason
    check disagrees.declaredSetMisses == 0
    check disagrees.publicationRuleMisses == 0
    check hostB.client.suspectMarks == 1
