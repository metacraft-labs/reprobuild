## ReproOS-Remix-Protocol-And-Registry M3 verification, refined contract:
## the checkpoint's `policy`, `keys` and `owners` commitments, acceptance
## rule 4 (complete key state), and record positions at the first leaf.
##
## Threat-model falsifiers 7, 12, 13 and 20, and the reader's side of
## copies of a logged record: a record's position is its first leaf.
##
## Everything is real bytes: ECDSA keys, a Merkle log with RFC 9162
## proofs, checkpoints signed over the projection `projectRecords`
## computes. A dishonest source is modelled by editing what it serves.

import std/[tables, unittest]

import repro_remix
import ../../repro_peer_cache/src/repro_peer_cache/auth as peerAuth

proc d32(seed: byte): Digest32 =
  for i in 0 ..< 32: result[i] = seed xor byte(i)

proc kid(k: PeerKeypair): Digest32 = Digest32(keyIdOf(k))

proc refusal(f: proc ()): string =
  try:
    f()
    "accepted"
  except RemixError as e:
    $e.reason

let logKey = generateKeypair()
let policyA = generateKeypair()
let policyB = generateKeypair()
let trust = TrustConfig(logKeys: @[kid(logKey)],
  policyKeys: @[kid(policyA), kid(policyB)], policyThreshold: 2)

proc release(name: string; signer: PeerKeypair): Envelope =
  let m = Manifest(remixName: "u/" & name, version: "1.0.0",
    intent: "Release " & name & ".", license: "MIT",
    targets: @[Target(original: OriginalRef(package: "firefox",
      interfaceFingerprint: d32(1), catalogWorkspace: "reprobuild-packages",
      catalogRemote: "https://github.com/metacraft-labs/reprobuild-packages",
      catalogRevision: "0123456789abcdef0123456789abcdef01234567",
      catalogInterfaceArtifact: d32(2)), constraintKind: ckExactFingerprint)],
    authors: @[kid(signer)])
  result = newManifestEnvelope(m)
  result.signEnvelope(signer)

proc genesis(k: PeerKeypair; recovery: seq[PeerKeypair] = @[]): Envelope =
  var ids: seq[Digest32]
  for r in recovery: ids.add kid(r)
  entrySigned(KeyLogEntry(operation: klGenesis, algorithm: saEcdsaP256,
    publicKey: @(k.publicKey), roles: {roleAuthor, roleManage},
    recoveryKeys: ids, recoveryThreshold: uint8(ids.len)), @[k])

proc next(l: LocalLog; principal: Digest32; e: KeyLogEntry;
          signers: seq[PeerKeypair]): Envelope =
  ## The next entry of `principal`'s key log in `l`.
  let positions = keyLogOf(l.records, l.size, principal)
  var e = e
  e.principal = principal
  e.sequence = uint64(positions.len)
  e.previous = envelopeIdentity(decodeEnvelope(l.records[positions[^1]]))
  entrySigned(e, signers)

proc decide(l: LocalLog; pos: uint64; ev: SecurityEvidence): Decision =
  let s = verifySecurityState(ev, trust)
  acceptRelease(AcceptanceInput(release: l.logged(pos, ev.checkpoint), security: s))

proc blockVerdict(id: Digest32; issuedAt = 0'u64): Envelope =
  result = newStatementEnvelope(Statement(kind: skVerdict, subjectKind: sbRelease,
    subject: id, scope: @["block"], issuedAt: issuedAt))
  result.signEnvelope(policyA)
  result.signEnvelope(policyB)

suite "Remix M3 — complete key state and committed projections":

  test "a key log cut off before a revoke-key is incomplete, not clean (falsifier 7)":
    var l = initLocalLog(logKey)
    let a = generateKeypair()
    let r = generateKeypair()
    discard l.append(genesis(a, @[r]))
    let stolenFrom = uint64(l.size)
    let rel = l.append(release("stolen", a))
    discard l.append(l.next(kid(a), KeyLogEntry(operation: klRevokeKey,
      target: kid(a), compromisedFrom: stolenFrom), @[r]))
    let cp = l.checkpoint()
    # Honest source: the revocation is in the key log it serves.
    check l.decide(rel, l.evidence(cp)).reason == rrRevokedKey
    # The source drops the revoke-key from the key log. The committed
    # policy list still names it, and the head map names it as the head.
    var ev = l.evidence(cp)
    ev.keyLogs[0].setLen(1)
    check l.decide(rel, ev).reason == rrIncompleteKeyLog
    # It cannot hide the revocation from the committed list either.
    var ev2 = l.evidence(cp)
    ev2.keyLogs[0].setLen(1)
    ev2.policy = @[]
    ev2.committed = @[]
    check refusal(proc () = discard l.decide(rel, ev2)) == $rrDigestMismatch

  test "a key log cut off before a remove-key fails the committed head (falsifier 12)":
    var l = initLocalLog(logKey)
    let a = generateKeypair()
    let b = generateKeypair()
    let g = genesis(a)
    discard l.append(g)
    discard l.append(l.next(kid(a), KeyLogEntry(operation: klAddKey,
      algorithm: saEcdsaP256, publicKey: @(b.publicKey),
      roles: {roleAuthor, roleManage}), @[a, b]))
    discard l.append(l.next(kid(a), KeyLogEntry(operation: klRemoveKey, target: kid(a)), @[a]))
    let late = l.append(release("after-removal", a))
    let cp = l.checkpoint()
    check l.decide(late, l.evidence(cp)).reason == rrInactiveKey
    var ev = l.evidence(cp)
    ev.keyLogs[0].setLen(2)
    check l.decide(late, ev).reason == rrIncompleteKeyLog
    # Serving a head map that ends at the truncation does not match the
    # checkpoint's `keys` commitment.
    ev.heads[0].head = envelopeIdentity(decodeEnvelope(ev.keyLogs[0][^1].envelopeBytes))
    ev.heads[0].position = ev.keyLogs[0][^1].index
    check refusal(proc () = discard l.decide(late, ev)) == $rrDigestMismatch

  test "the ownership map decides whose log is replayed (falsifier 20)":
    var l = initLocalLog(logKey)
    let victim = generateKeypair()
    let thief = generateKeypair()
    discard l.append(genesis(victim))
    discard l.append(genesis(thief))
    # This log skips the registrar's uniqueness rule, so the thief's graft
    # of the victim's key is logged. The ownership map keeps the first
    # owner.
    discard l.append(l.next(kid(thief), KeyLogEntry(operation: klAddKey,
      algorithm: saEcdsaP256, publicKey: @(victim.publicKey), roles: {roleAuthor}),
      @[thief, victim]))
    let rel = l.append(release("grafted", victim))
    let cp = l.checkpoint()
    check l.projection().owners.len == 2
    # Served only the thief's log: the key's owner is the victim, whose
    # log was not served, and the thief's log holds a key it does not own.
    var ev = l.evidence(cp, @[kid(thief)], allPrincipals = false)
    check refusal(proc () = discard l.decide(rel, ev)) == $rrForbiddenContent
    var ev2 = l.evidence(cp, @[], allPrincipals = false)
    check l.decide(rel, ev2).reason == rrIncompleteKeyLog
    # A served map that lists one key under two principals is refused.
    var ev3 = l.evidence(cp)
    ev3.owners.add KeyOwner(key: kid(victim), principal: kid(thief))
    check refusal(proc () = discard verifySecurityState(ev3, trust)) == $rrDigestMismatch
    # Also when the log signs that very map: the digest then matches.
    proc signedOver(p: Projection): Envelope =
      result = newStatementEnvelope(Statement(kind: skLogCheckpoint, subjectKind: sbLog,
        subject: kid(logKey), treeSize: uint64(l.size), rootHash: l.log.root(),
        scope: securityScope(p)))
      result.signEnvelope(logKey)
    ev3.checkpoint = signedOver(Projection(policy: ev3.policy, heads: ev3.heads,
                                           owners: ev3.owners))
    check refusal(proc () = discard verifySecurityState(ev3, trust)) == $rrForbiddenContent

  test "a committed-list omission is portable evidence; a listed record is not (falsifier 13)":
    var l = initLocalLog(logKey)
    let a = generateKeypair()
    discard l.append(genesis(a))
    let rel = l.append(release("blocked", a))
    let verdict = blockVerdict(Digest32(decodeAndVerify(l.records[rel]).id))
    let vpos = l.append(verdict)
    # A dishonest log signs the true root with a projection that omits
    # the verdict.
    var p = l.projection()
    var honestPolicy = p.policy
    p.policy = @[]
    var cp = newStatementEnvelope(Statement(kind: skLogCheckpoint, subjectKind: sbLog,
      subject: kid(logKey), treeSize: uint64(l.size), rootHash: l.log.root(),
      scope: securityScope(p)))
    cp.signEnvelope(logKey)
    var ev = l.evidence(l.checkpoint())
    ev.checkpoint = cp
    ev.policy = @[]
    ev.committed = @[]
    # The client alone cannot tell: the served list matches the digest.
    check l.decide(rel, ev).accepted
    # Anyone holding the verdict can prove the omission.
    let omission = OmissionEvidence(checkpoint: cp, record: l.logged(vpos, cp), served: @[])
    check verifyOmissionEvidence(omission, trust.logKeys)
    # Negative control: against the honest checkpoint, which lists it, the
    # same tuple is not evidence.
    let honest = l.checkpoint()
    check not verifyOmissionEvidence(OmissionEvidence(checkpoint: honest,
      record: l.logged(vpos, honest), served: honestPolicy), trust.logKeys)
    check l.decide(rel, l.evidence(honest)).reason == rrBlockedByPolicy

  test "a record's position is its first leaf; a later leaf of it is refused":
    var l = initLocalLog(logKey)
    let a = generateKeypair()
    discard l.append(genesis(a))
    let rel = l.append(release("r", a))
    let verdict = blockVerdict(Digest32(decodeAndVerify(l.records[rel]).id))
    let first = l.append(verdict)
    discard l.append(release("filler", a))
    # The same statement logged again, as a log that skips deduplication
    # would.
    let again = l.append(verdict)
    let p = l.projection()
    check p.policy.len == 1
    check p.policy[0].position == first
    let cp = l.checkpoint()
    var ev = l.evidence(cp)
    check ev.committed[0].index == first
    ev.committed[0] = l.logged(again, cp)
    check refusal(proc () = discard verifySecurityState(ev, trust)) == $rrForbiddenContent
    # Moving the list entry to the later leaf too does not match the
    # checkpoint: the commitment binds positions, not just identities.
    ev.policy[0].position = again
    check refusal(proc () = discard verifySecurityState(ev, trust)) == $rrDigestMismatch
    check l.decide(rel, l.evidence(cp)).reason == rrBlockedByPolicy

  test "every committed record must be carried":
    var l = initLocalLog(logKey)
    let a = generateKeypair()
    discard l.append(genesis(a))
    let rel = l.append(release("r", a))
    discard l.append(blockVerdict(Digest32(decodeAndVerify(l.records[rel]).id)))
    var ev = l.evidence(l.checkpoint())
    ev.committed = @[]
    check refusal(proc () = discard verifySecurityState(ev, trust)) == $rrIncompleteEvidence

  test "a policy statement below this client's quorum does not apply":
    var l = initLocalLog(logKey)
    let a = generateKeypair()
    discard l.append(genesis(a))
    let rel = l.append(release("r", a))
    var weak = newStatementEnvelope(Statement(kind: skVerdict, subjectKind: sbRelease,
      subject: Digest32(decodeAndVerify(l.records[rel]).id), scope: @["block"]))
    weak.signEnvelope(policyA)
    discard l.append(weak)
    let s = l.state(trust)
    check s.notApplying.len == 1
    check acceptRelease(AcceptanceInput(release: l.logged(rel, s.checkpoint),
      security: s)).accepted

  test "equivocation covers the commitments; a refresh is not equivocation":
    var l = initLocalLog(logKey)
    let a = generateKeypair()
    discard l.append(genesis(a))
    discard l.append(release("r", a))
    let one = verifyCheckpoint(l.checkpoint(issuedAt = 100), trust.logKeys)
    let refresh = verifyCheckpoint(l.checkpoint(issuedAt = 200), trust.logKeys)
    check not verifyEquivocationEvidence(EquivocationEvidence(a: one, b: refresh), trust.logKeys)
    var p = l.projection()
    p.owners = @[]
    var forked = newStatementEnvelope(Statement(kind: skLogCheckpoint, subjectKind: sbLog,
      subject: kid(logKey), treeSize: uint64(l.size), rootHash: l.log.root(),
      scope: securityScope(p), issuedAt: 300))
    forked.signEnvelope(logKey)
    let f = verifyCheckpoint(forked, trust.logKeys)
    check verifyEquivocationEvidence(EquivocationEvidence(a: one, b: f), trust.logKeys)
