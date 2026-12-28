## ReproOS-Remix-Protocol-And-Registry M2/M6 verification, refined
## contract: resolution authors are gated like authors (spec
## §"Resolutions"; §"Blocking", rule 6).
##
## Threat-model falsifier 16: "A resolution signed by a policy-blocked
## key, or by a key with no key log and not named as a local resolution
## key, enters a gated plan." Two members pin one package at different
## interface fingerprints; a `select-member` resolution settles it, and
## the gate decides whether its author may.

import std/[algorithm, sequtils, unittest]

import repro_remix
import ../../repro_peer_cache/src/repro_peer_cache/auth as peerAuth

proc d32(seed: byte): Digest32 =
  for i in 0 ..< 32: result[i] = seed xor byte(i)

proc kid(k: PeerKeypair): Digest32 = Digest32(keyIdOf(k))

let logKey = generateKeypair()
let policyA = generateKeypair()
let policyB = generateKeypair()
let trust = TrustConfig(logKeys: @[kid(logKey)],
  policyKeys: @[kid(policyA), kid(policyB)], policyThreshold: 2)

proc release(name: string; k: PeerKeypair; fingerprint: byte): Envelope =
  result = newManifestEnvelope(Manifest(remixName: "u/" & name, version: "1.0.0",
    intent: "Release " & name & ".", license: "MIT",
    targets: @[Target(original: OriginalRef(package: "firefox",
      interfaceFingerprint: d32(fingerprint), catalogWorkspace: "reprobuild-packages",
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

type Fixture = object
  l: LocalLog
  a, b: uint64
  resolutions: seq[Resolution]
  record: Envelope
    ## The composition record, unsigned.

proc fixture(resolver: PeerKeypair): Fixture =
  result.l = initLocalLog(logKey)
  let alice = generateKeypair()
  discard result.l.append(genesis(alice))
  result.a = result.l.append(release("a", alice, 10))
  result.b = result.l.append(release("b", alice, 11))
  let va = decodeAndVerify(result.l.records[result.a])
  let vb = decodeAndVerify(result.l.records[result.b])
  var ms = @[Digest32(va.id), Digest32(vb.id)]
  ms.sort(proc (x, y: Digest32): int =
    for i in 0 ..< 32:
      if x[i] != y[i]: return cmp(x[i], y[i])
    0)
  result.resolutions = @[Resolution(class: ccPackageVersion, members: ms,
    subject: "firefox", kind: rsSelectMember, selected: Digest32(va.id),
    author: kid(resolver))]
  let noBlobs = proc (id: Digest32): (bool, seq[byte]) = (false, newSeq[byte]())
  let noParents = proc (id: ReleaseId): (bool, seq[Digest32]) = (true, newSeq[Digest32]())
  let notBlocked = proc (id: Digest32): bool = false
  let comp = compose(ComposeInputs(members: @[MemberSpec(release: va), MemberSpec(release: vb)],
    resolutions: result.resolutions, baseLock: d32(9), blobs: noBlobs,
    parents: noParents, isBlocked: notBlocked, admittedLicenses: @["MIT"]))
  doAssert comp.status == csReady
  result.record = comp.envelope

proc signed(f: Fixture; signers: seq[PeerKeypair]): Envelope =
  result = f.record
  for k in signers: result.signEnvelope(k)

proc gate(f: Fixture; record: LoggedRecord; t = trust): PlanResult =
  let cp = f.l.checkpoint()
  let snap = buildPolicySnapshot(f.l.evidence(cp), t, 0)
  planInstall(srcCli, @[Candidate(record: f.l.logged(f.a, cp)),
                        Candidate(record: f.l.logged(f.b, cp))], @[], snap, d32(9), 0,
              resolutions = f.resolutions, admittedLicenses = @["MIT"],
              signedComposition = record)

proc logRecord(f: var Fixture; env: Envelope): uint64 = f.l.append(env)

proc reasons(r: PlanResult): seq[RemixRefusal] = r.refusals.mapIt(it.reason)

suite "Remix — resolution authors are gated like authors (falsifier 16)":

  test "a logged principal's resolution, logged, plans":
    let resolver = generateKeypair()
    var f = fixture(resolver)
    discard f.logRecord(genesis(resolver))
    let env = f.signed(@[resolver])
    let pos = f.logRecord(env)
    let r = f.gate(f.l.logged(pos, f.l.checkpoint()))
    check r.ok

  test "a key with no key log and not a local resolution key is refused":
    let resolver = generateKeypair()
    var f = fixture(resolver)
    let env = f.signed(@[resolver])
    # Not logged: refused for lack of proof.
    check f.gate(LoggedRecord(envelopeBytes: encodeEnvelope(env))).reasons == @[rrNotLogged]
    # Logged, but its author has no key log.
    let pos = f.logRecord(env)
    check f.gate(f.l.logged(pos, f.l.checkpoint())).reasons == @[rrMissingAuthorSignature]

  test "a local resolution key is accepted on this machine without a log":
    let resolver = generateKeypair()
    let f = fixture(resolver)
    var local = trust
    local.localResolutionKeys = @[kid(resolver)]
    check f.gate(LoggedRecord(envelopeBytes: encodeEnvelope(f.signed(@[resolver]))), local).ok

  test "a policy-blocked resolution author is refused":
    let resolver = generateKeypair()
    var f = fixture(resolver)
    discard f.logRecord(genesis(resolver))
    var blk = newStatementEnvelope(Statement(kind: skVerdict, subjectKind: sbKey,
      subject: kid(resolver), scope: @["block"]))
    blk.signEnvelope(policyA)
    blk.signEnvelope(policyB)
    discard f.logRecord(blk)
    let pos = f.logRecord(f.signed(@[resolver]))
    check f.gate(f.l.logged(pos, f.l.checkpoint())).reasons == @[rrBlockedByPolicy]
    # A local resolution key is no way around the block.
    var local = trust
    local.localResolutionKeys = @[kid(resolver)]
    check f.gate(LoggedRecord(envelopeBytes: encodeEnvelope(f.signed(@[resolver]))),
                 local).reasons == @[rrBlockedByPolicy]

  test "a resolution author revoked over the record's position is refused":
    let resolver = generateKeypair()
    let recovery = generateKeypair()
    var f = fixture(resolver)
    let g = genesis(resolver, @[recovery])
    discard f.logRecord(g)
    let pos = f.logRecord(f.signed(@[resolver]))
    discard f.logRecord(entrySigned(KeyLogEntry(principal: kid(resolver), sequence: 1,
      previous: envelopeIdentity(g), operation: klRevokeKey, target: kid(resolver),
      compromisedFrom: pos), @[recovery]))
    check f.gate(f.l.logged(pos, f.l.checkpoint())).reasons == @[rrRevokedKey]

  test "the record must be this composition, signed by exactly its resolution authors":
    let resolver = generateKeypair()
    let other = generateKeypair()
    var local = trust
    local.localResolutionKeys = @[kid(resolver), kid(other)]
    let f = fixture(resolver)
    check f.gate(LoggedRecord(), local).reasons == @[rrMissingAuthorSignature]
    check f.gate(LoggedRecord(envelopeBytes: encodeEnvelope(f.record)), local).ok == false
    check not f.gate(LoggedRecord(envelopeBytes: encodeEnvelope(
      f.signed(@[resolver, other]))), local).ok
    check not f.gate(LoggedRecord(envelopeBytes: encodeEnvelope(f.signed(@[other]))), local).ok
    # A validly signed record of another composition (another base).
    var otherRecord = decodeEnvelope(encodeEnvelope(f.record))
    let noBlobs = proc (id: Digest32): (bool, seq[byte]) = (false, newSeq[byte]())
    let noParents = proc (id: ReleaseId): (bool, seq[Digest32]) = (true, newSeq[Digest32]())
    let notBlocked = proc (id: Digest32): bool = false
    otherRecord = compose(ComposeInputs(members: @[
        MemberSpec(release: decodeAndVerify(f.l.records[f.a])),
        MemberSpec(release: decodeAndVerify(f.l.records[f.b]))],
      resolutions: f.resolutions, baseLock: d32(8), blobs: noBlobs, parents: noParents,
      isBlocked: notBlocked, admittedLicenses: @["MIT"])).envelope
    otherRecord.signEnvelope(resolver)
    check f.gate(LoggedRecord(envelopeBytes: encodeEnvelope(otherRecord)), local).reasons ==
      @[rrForbiddenContent]
    var wrong = f.signed(@[resolver])
    wrong.body[^1] = wrong.body[^1] xor 1
    check not f.gate(LoggedRecord(envelopeBytes: encodeEnvelope(wrong)), local).ok
