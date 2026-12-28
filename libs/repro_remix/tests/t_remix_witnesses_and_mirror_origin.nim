## ReproOS-Remix-Protocol-And-Registry M3/M7 verification, refined
## contract: `witness` statements and the witness predicate (spec
## §"Statements"), projection witnesses (§"Transparency log"), and origin
## declared by the client's trust configuration (§"Acceptance", "Across
## logs"; Remix-Registry §"Federation and mirrors").
##
## Threat-model falsifiers 13 (its projection-witness half), 15, 22 and
## 25. Real keys, real logs, real proofs.

import std/unittest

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
let upKey = generateKeypair()
let policyA = generateKeypair()
let policyB = generateKeypair()
let w1 = generateKeypair()
let w2 = generateKeypair()
let base = TrustConfig(logKeys: @[kid(logKey)],
  policyKeys: @[kid(policyA), kid(policyB)], policyThreshold: 2)

proc release(name: string; k: PeerKeypair): Envelope =
  result = newManifestEnvelope(Manifest(remixName: "u/" & name, version: "1.0.0",
    intent: "Release " & name & ".", license: "MIT",
    targets: @[Target(original: OriginalRef(package: "firefox",
      interfaceFingerprint: d32(1), catalogWorkspace: "reprobuild-packages",
      catalogRemote: "https://github.com/metacraft-labs/reprobuild-packages",
      catalogRevision: "0123456789abcdef0123456789abcdef01234567",
      catalogInterfaceArtifact: d32(2)), constraintKind: ckExactFingerprint)],
    authors: @[kid(k)]))
  result.signEnvelope(k)

proc genesis(k: PeerKeypair; recovery: seq[PeerKeypair] = @[]): Envelope =
  var ids: seq[Digest32]
  for r in recovery: ids.add kid(r)
  entrySigned(KeyLogEntry(operation: klGenesis, algorithm: saEcdsaP256,
    publicKey: @(k.publicKey), roles: {roleAuthor, roleManage}, recoveryKeys: ids,
    recoveryThreshold: uint8(ids.len)), @[k])

proc blockOf(id: Digest32): Envelope =
  result = newStatementEnvelope(Statement(kind: skVerdict, subjectKind: sbRelease,
    subject: id, scope: @["block"]))
  result.signEnvelope(policyA)
  result.signEnvelope(policyB)

proc requiring(scope: string; threshold = 1; keys = @[kid(w1), kid(w2)]): TrustConfig =
  result = base
  result.witnessRequirements = @[WitnessRequirement(log: kid(logKey), keys: keys,
    scope: scope, threshold: threshold)]

proc withWitnesses(l: LocalLog; cp: Envelope; ws: seq[Envelope]): SecurityEvidence =
  result = l.evidence(cp)
  result.witnesses = ws

suite "Remix — witnesses and projection witnesses":

  test "an honest witness refuses to attest a false projection (falsifier 13)":
    var l = initLocalLog(logKey)
    let a = generateKeypair()
    discard l.append(genesis(a))
    let r = l.append(release("r", a))
    discard l.append(blockOf(Digest32(decodeAndVerify(l.records[r]).id)))
    let honest = l.checkpoint()
    let (okHonest, wHonest) = attest(w1, l.records, honest, kid(logKey))
    check okHonest
    check "projection" in decodeStatement(wHonest.body).scope
    # The true root signed over a projection that omits the verdict.
    var p = l.projection()
    p.policy = @[]
    var forged = newStatementEnvelope(Statement(kind: skLogCheckpoint, subjectKind: sbLog,
      subject: kid(logKey), treeSize: uint64(l.size), rootHash: l.log.root(),
      scope: securityScope(p)))
    forged.signEnvelope(logKey)
    check not projectionMatches(l.records, forged)
    let (okForged, wForged) = attest(w1, l.records, forged, kid(logKey))
    check okForged                                     # append-only still holds
    check "projection" notin decodeStatement(wForged.body).scope
    # A client requiring a projection witness refuses the forged
    # checkpoint even though its served list matches its digest.
    var ev = l.withWitnesses(forged, @[wForged])
    ev.policy = @[]
    ev.committed = @[]
    check refusal(proc () = discard verifySecurityState(ev, requiring("projection"))) ==
      $rrMissingAuthorSignature
    check verifySecurityState(l.withWitnesses(honest, @[wHonest]),
                              requiring("projection")).verified

  test "the witness predicate counts distinct configured keys about that exact checkpoint":
    var l = initLocalLog(logKey)
    let a = generateKeypair()
    discard l.append(genesis(a))
    discard l.append(release("r", a))
    let cp = l.checkpoint(issuedAt = 100)
    let both = @["append-only", "projection"]
    let two = requiring("projection", threshold = 2)
    proc verdict(ws: seq[Envelope]; t = two): string =
      refusal(proc () = discard verifySecurityState(l.withWitnesses(cp, ws), t))
    let w1p = newWitnessStatement(cp, w1, both)
    let w2p = newWitnessStatement(cp, w2, both)
    check verdict(@[]) == $rrMissingAuthorSignature
    check verdict(@[w1p]) == $rrMissingAuthorSignature
    check verdict(@[w1p, newWitnessStatement(cp, w1, @["append-only"])]) ==
      $rrMissingAuthorSignature                       # one key counts once
    check verdict(@[w1p, newWitnessStatement(cp, w2, @["append-only"])]) ==
      $rrMissingAuthorSignature                       # append-only is not projection
    let refresh = l.checkpoint(issuedAt = 200)
    check verdict(@[w1p, newWitnessStatement(refresh, w2, both)]) ==
      $rrMissingAuthorSignature                       # about another checkpoint
    check verdict(@[w1p, newWitnessStatement(cp, logKey, both)]) ==
      $rrMissingAuthorSignature                       # the registry is no witness
    check verdict(@[w1p, w2p]) == "accepted"
    var broken = w2p                                  # counts not at all, and hides nobody
    broken.signatures[0].value[^1] = broken.signatures[0].value[^1] xor 1
    check verdict(@[w1p, broken]) == $rrMissingAuthorSignature
    check verdict(@[broken, w1p, w2p]) == "accepted"
    check verdict(@[newWitnessStatement(cp, w2, @["append-only"])],
                  requiring("append-only")) == "accepted"

  test "witness statements need no inclusion proof (falsifier 25)":
    # A witness attests a checkpoint, so it cannot be in the tree that
    # checkpoint commits to; it is a trust anchor, verified under the
    # configured witness key alone.
    var l = initLocalLog(logKey)
    let a = generateKeypair()
    discard l.append(genesis(a))
    let r = l.append(release("r", a))
    let cp = l.checkpoint()
    let w = newWitnessStatement(cp, w1, @["append-only", "projection"])
    let s = verifySecurityState(l.withWitnesses(cp, @[w]), requiring("projection"))
    check acceptRelease(AcceptanceInput(release: l.logged(r, cp), security: s)).accepted

suite "Remix — origin is declared, never inferred":

  proc mirrorTrust(): TrustConfig =
    result = base
    result.mirrors = @[MirrorOf(log: kid(logKey), upstream: kid(upKey))]

  test "a configured mirror's checkpoint without its upstream anchor is refused (falsifier 22)":
    var up = initLocalLog(upKey)
    var mi = initLocalLog(logKey)
    let a = generateKeypair()
    for l in [addr up, addr mi]:
      discard l[].append(genesis(a))
      discard l[].append(release("r", a))
    let upCp = up.checkpoint(issuedAt = 500)
    # Without the anchor the mirror poses as an origin: refused.
    let bare = mi.checkpoint(issuedAt = 900)
    check refusal(proc () = discard verifySecurityState(mi.evidence(bare), mirrorTrust())) ==
      $rrForbiddenContent
    # With it, but without carrying the upstream checkpoint: refused.
    let anchored = mi.checkpoint(issuedAt = 900,
      extraScope = @[upstreamAnchor(kid(upKey), envelopeIdentity(upCp))])
    check refusal(proc () = discard verifySecurityState(mi.evidence(anchored), mirrorTrust())) ==
      $rrIncompleteEvidence
    # Carried: accepted, and fresh only as the oldest along the chain.
    var ev = mi.evidence(anchored)
    ev.upstreamCheckpoints = @[upCp]
    let s = verifySecurityState(ev, mirrorTrust())
    check s.fromMirror
    check s.issuedAt == 500
    # A forged upstream checkpoint (not signed by the upstream key).
    var forged = upCp
    forged.signatures = @[]
    forged.signEnvelope(logKey)
    let fakeAnchor = mi.checkpoint(issuedAt = 900,
      extraScope = @[upstreamAnchor(kid(upKey), envelopeIdentity(forged))])
    var ev2 = mi.evidence(fakeAnchor)
    ev2.upstreamCheckpoints = @[forged]
    check refusal(proc () = discard verifySecurityState(ev2, mirrorTrust())) != "accepted"
    # The same log configured as an origin needs no anchor.
    check verifySecurityState(mi.evidence(bare), base).verified

  test "from a mirror, an author with any revocation is refused (falsifier 15)":
    # The upstream's window starts at upstream position 500; the mirror
    # re-logged the release at its own, smaller position. Compared as
    # numbers, the release would sit before the window.
    var mi = initLocalLog(logKey)
    let a = generateKeypair()
    let r = generateKeypair()
    let g = genesis(a, @[r])
    discard mi.append(g)
    let rel = mi.append(release("r", a))
    discard mi.append(entrySigned(KeyLogEntry(principal: kid(a), sequence: 1,
      previous: envelopeIdentity(g), operation: klRevokeKey, target: kid(a),
      compromisedFrom: 500), @[r]))
    var up = initLocalLog(upKey)
    discard up.append(genesis(generateKeypair()))
    let upCp = up.checkpoint(issuedAt = 800)
    let cp = mi.checkpoint(issuedAt = 900,
      extraScope = @[upstreamAnchor(kid(upKey), envelopeIdentity(upCp))])
    var ev = mi.evidence(cp)
    ev.upstreamCheckpoints = @[upCp]
    let fromMirror = verifySecurityState(ev, mirrorTrust())
    check acceptRelease(AcceptanceInput(release: mi.logged(rel, cp),
      security: fromMirror)).reason == rrRevokedKey
    # The same evidence from a log configured as an origin is evaluated
    # as written: position 1 lies before the window at 500.
    let fromOrigin = verifySecurityState(mi.evidence(cp), base)
    check acceptRelease(AcceptanceInput(release: mi.logged(rel, cp),
      security: fromOrigin)).accepted

  test "from a mirror, a revocation with no window, or of a key not yet added, still refuses":
    var up = initLocalLog(upKey)
    discard up.append(genesis(generateKeypair()))
    let upCp = up.checkpoint(issuedAt = 800)
    proc decide(mi: LocalLog; rel: uint64): Decision =
      let cp = mi.checkpoint(issuedAt = 900,
        extraScope = @[upstreamAnchor(kid(upKey), envelopeIdentity(upCp))])
      var ev = mi.evidence(cp)
      ev.upstreamCheckpoints = @[upCp]
      acceptRelease(AcceptanceInput(release: mi.logged(rel, cp),
        security: verifySecurityState(ev, mirrorTrust())))
    let a = generateKeypair()
    let r = generateKeypair()
    let g = genesis(a, @[r])
    var never = initLocalLog(logKey)
    discard never.append(g)
    let first = never.append(release("r", a))
    check never.decide(first).accepted
    discard never.append(entrySigned(KeyLogEntry(principal: kid(a), sequence: 1,
      previous: envelopeIdentity(g), operation: klRevokeKey, target: kid(a),
      compromisedFrom: high(uint64)), @[r]))
    check never.decide(first).reason == rrRevokedKey
    # Revoked by recovery before it was added: void there, but a revocation.
    let k = generateKeypair()
    var early = initLocalLog(logKey)
    discard early.append(g)
    let rev = entrySigned(KeyLogEntry(principal: kid(a), sequence: 1,
      previous: envelopeIdentity(g), operation: klRevokeKey, target: kid(k),
      compromisedFrom: 500), @[r])
    discard early.append(rev)
    discard early.append(entrySigned(KeyLogEntry(principal: kid(a), sequence: 2,
      previous: envelopeIdentity(rev), operation: klAddKey, algorithm: saEcdsaP256,
      publicKey: @(k.publicKey), roles: {roleAuthor}), @[a, k]))
    let byK = early.append(release("k", k))
    check early.decide(byK).reason == rrRevokedKey

  test "an upstream checkpoint dated ahead of the clock is not hidden by the mirror's":
    var up = initLocalLog(upKey)
    var mi = initLocalLog(logKey)
    let a = generateKeypair()
    discard up.append(genesis(a))
    discard mi.append(genesis(a))
    let rel = mi.append(release("r", a))
    proc gate(upTime: int64): PlanResult =
      let upCp = up.checkpoint(issuedAt = upTime)
      let cp = mi.checkpoint(issuedAt = 1000,
        extraScope = @[upstreamAnchor(kid(upKey), envelopeIdentity(upCp))])
      var ev = mi.evidence(cp)
      ev.upstreamCheckpoints = @[upCp]
      gateEvidence(srcRegistry, @[Candidate(record: mi.logged(rel, cp))], @[],
        buildPolicySnapshot(ev, mirrorTrust(), 3600), 1000)
    check gate(1000).refusals.len == 0
    check gate(1_000_000).stalePolicy
