## ReproOS-Remix-Protocol-And-Registry M3 verification
## ``e2e_remix_signature_transparency_and_revocation``.
##
## "Valid release chains verify offline, equivocation or omission is
## detectable, and revoked keys cannot publish accepted new releases."
##
## End to end within one process: real ECDSA keys, real key-log chains, a
## real Merkle log producing real RFC 9162 proofs, real signed checkpoints.
## The log is the in-memory `MerkleLog`, which is the registry's local
## double; a client only ever sees the bytes it emits (leaves, proofs and
## signed checkpoints), exactly as it would from a remote log.

import std/[algorithm, random, tables, unittest]

import repro_remix
import ../../repro_peer_cache/src/repro_peer_cache/auth as peerAuth

proc d32(seed: byte): Digest32 =
  for i in 0 ..< 32: result[i] = seed xor byte(i)

proc kid(k: PeerKeypair): Digest32 = Digest32(keyIdOf(k))

proc sortedIds(xs: seq[Digest32]): seq[Digest32] =
  result = xs
  result.sort(proc (a, b: Digest32): int =
    for i in 0 ..< 32:
      if a[i] != b[i]: return cmp(a[i], b[i])
    0)

proc refusal(f: proc ()): string =
  try:
    f()
    "accepted"
  except RemixError as e:
    $e.reason

# --- the world -------------------------------------------------------------

type World = object
  log: MerkleLog
  records: seq[seq[byte]]   # envelope bytes by position

let logKey = generateKeypair()
let policyA = generateKeypair()
let policyB = generateKeypair()
let policyC = generateKeypair()
let trust = TrustConfig(logKeys: @[kid(logKey)],
  policyKeys: @[kid(policyA), kid(policyB), kid(policyC)], policyThreshold: 2)

proc logRecord(w: var World; env: Envelope): uint64 =
  let bytes = encodeEnvelope(env)
  let pos = w.log.append(logLeaf(env.recordKind, envelopeIdentity(env), bytes))
  w.records.add bytes
  uint64(pos)

proc checkpoint(w: World; size = -1; key = logKey): Envelope =
  let n = (if size < 0: w.log.size else: size)
  result = newStatementEnvelope(Statement(kind: skLogCheckpoint,
    subjectKind: sbLog, subject: kid(key), treeSize: uint64(n),
    rootHash: w.log.root(n), scope: securityScope(projectRecords(w.records, n))))
  result.signEnvelope(key)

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

proc logged(w: World; pos: uint64; cp: Envelope): LoggedRecord =
  let size = int(decodeStatement(cp.body).treeSize)
  LoggedRecord(envelopeBytes: w.records[pos], index: pos,
               proof: w.log.inclusionProof(int(pos), size))

proc local(w: World): LocalLog =
  LocalLog(log: w.log, records: w.records, key: logKey)

proc decide(w: World; pos: uint64): Decision =
  ## Accept from everything an honest source serves at the latest
  ## checkpoint: the committed lists and every complete key log.
  let cp = w.checkpoint()
  acceptRelease(AcceptanceInput(release: w.logged(pos, cp),
    security: verifySecurityState(w.local.evidence(cp), trust)))

proc keyEntries(w: var World; envs: seq[Envelope]): seq[(Envelope, uint64)] =
  for e in envs:
    result.add (e, w.logRecord(e))

suite "Remix M3 — signatures, transparency and revocation":

  test "a valid release chain verifies offline, and survives key rotation":
    var w: World
    let k1 = generateKeypair()
    let k2 = generateKeypair()
    let genesis = entrySigned(KeyLogEntry(operation: klGenesis,
      algorithm: saEcdsaP256, publicKey: @(k1.publicKey), roles: {roleAuthor, roleManage}), @[k1])
    var chain = w.keyEntries(@[genesis])
    let v1 = w.logRecord(release("v1", k1))
    # Rotate: add k2 (signed by k1, the genesis `manage` key), then k1
    # retires itself.
    let add2 = entrySigned(KeyLogEntry(principal: kid(k1), sequence: 1,
      previous: envelopeIdentity(genesis), operation: klAddKey,
      algorithm: saEcdsaP256, publicKey: @(k2.publicKey), roles: {roleAuthor, roleManage}),
      @[k1, k2])
    chain.add w.keyEntries(@[add2])
    let rm1 = entrySigned(KeyLogEntry(principal: kid(k1), sequence: 2,
      previous: envelopeIdentity(add2), operation: klRemoveKey, target: kid(k1)), @[k1])
    chain.add w.keyEntries(@[rm1])
    let v2 = w.logRecord(release("v2", k2))
    let late = w.logRecord(release("late", k1))
    let p = replayKeyLog(chain)
    check p.voided.len == 0
    check p.id == kid(k1)
    check w.decide(v1).accepted          # history is not rewritten
    check w.decide(v2).accepted
    let d = w.decide(late)
    check not d.accepted
    check d.reason == rrInactiveKey

  test "revoked keys cannot publish accepted new releases":
    var w: World
    let k = generateKeypair()
    let backup = generateKeypair()
    # The backup is the recovery set: only the recovery quorum declares a
    # window reaching back before its own position.
    let genesis = entrySigned(KeyLogEntry(operation: klGenesis,
      algorithm: saEcdsaP256, publicKey: @(k.publicKey), roles: {roleAuthor, roleManage},
      recoveryKeys: @[kid(backup)], recoveryThreshold: 1), @[k])
    var chain = w.keyEntries(@[genesis])
    let addB = entrySigned(KeyLogEntry(principal: kid(k), sequence: 1,
      previous: envelopeIdentity(genesis), operation: klAddKey,
      algorithm: saEcdsaP256, publicKey: @(backup.publicKey), roles: {roleAuthor}), @[k, backup])
    chain.add w.keyEntries(@[addB])
    let before = w.logRecord(release("before", k))
    let compromisedFrom = uint64(w.log.size)
    let stolen = w.logRecord(release("stolen", k))
    let revoke = entrySigned(KeyLogEntry(principal: kid(k), sequence: 2,
      previous: envelopeIdentity(addB), operation: klRevokeKey, target: kid(k),
      compromisedFrom: compromisedFrom), @[backup])
    chain.add w.keyEntries(@[revoke])
    let after = w.logRecord(release("after", k))
    let fixed = w.logRecord(release("fixed", backup))
    let p = replayKeyLog(chain)
    check w.decide(before).accepted
    check w.decide(stolen).reason == rrRevokedKey    # inside the window
    check w.decide(after).reason == rrRevokedKey     # after revocation
    check w.decide(fixed).accepted

  test "recovery needs the recovery quorum, not one recovery key":
    var w: World
    let lost = generateKeypair()
    let r1 = generateKeypair()
    let r2 = generateKeypair()
    let r3 = generateKeypair()
    let fresh = generateKeypair()
    let genesis = entrySigned(KeyLogEntry(operation: klGenesis,
      algorithm: saEcdsaP256, publicKey: @(lost.publicKey), roles: {roleAuthor, roleManage},
      recoveryKeys: sortedIds(@[kid(r1), kid(r2), kid(r3)]), recoveryThreshold: 2), @[lost])
    let base = w.keyEntries(@[genesis])
    proc addFresh(signers: seq[PeerKeypair]): Envelope =
      entrySigned(KeyLogEntry(principal: kid(lost), sequence: 1,
        previous: envelopeIdentity(genesis), operation: klAddKey,
        algorithm: saEcdsaP256, publicKey: @(fresh.publicKey), roles: {roleAuthor}),
        signers & @[fresh])
    # One recovery key is not the quorum: the entry is void, so the key it
    # adds never becomes active.
    # (In a copy of the log, since the two attempts are alternative
    # branches of one chain.)
    let one = addFresh(@[r1])
    var wv = w
    let voidChain = base & wv.keyEntries(@[one])
    check replayKeyLog(voidChain).voided == @[1'u64]
    let early = wv.logRecord(release("too-early", fresh))
    check wv.decide(early).reason == rrMissingAuthorSignature
    let two = addFresh(@[r1, r3])
    let chain = base & w.keyEntries(@[two])
    check replayKeyLog(chain).voided.len == 0
    let rel = w.logRecord(release("recovered", fresh))
    check w.decide(rel).accepted
    # A stranger's signature authorizes nothing: the entry is void.
    let stranger = generateKeypair()
    let forged = addFresh(@[stranger])
    check replayKeyLog(base & @[(forged, 5'u64)]).voided == @[1'u64]
    # A signature that does not verify makes the whole log invalid.
    var tampered = forged
    tampered.signatures[0].value[3] = tampered.signatures[0].value[3] xor 1
    check refusal(proc () = discard replayKeyLog(base & @[(tampered, 5'u64)])) == $rrBadSignature

  test "equivocation is detectable and the evidence is self-verifying":
    var honest, fork: World
    for i in 0 ..< 5:
      discard honest.logRecord(release("r" & $i, logKey))
      discard fork.logRecord(release("r" & $i, logKey))
    discard honest.logRecord(release("a", logKey))
    discard fork.logRecord(release("b", logKey))       # same size, other leaf
    let a = verifyCheckpoint(honest.checkpoint(), trust.logKeys)
    let b = verifyCheckpoint(fork.checkpoint(), trust.logKeys)
    let (consistent, evidence) = checkConsistency(a, b, @[])
    check not consistent
    check verifyEquivocationEvidence(evidence, trust.logKeys)
    # Two checkpoints of one honest log are consistent and are not evidence.
    let early = verifyCheckpoint(honest.checkpoint(3), trust.logKeys)
    let (ok, notEvidence) = checkConsistency(early, a, honest.log.consistencyProof(3, 6))
    check ok
    check not verifyEquivocationEvidence(notEvidence, trust.logKeys)

  test "omission is detectable: a log that drops a seen record cannot prove consistency":
    var w: World
    for i in 0 ..< 4: discard w.logRecord(release("x" & $i, logKey))
    let seen = verifyCheckpoint(w.checkpoint(), trust.logKeys)
    # The log later rewrites history without record 2.
    var dropped: World
    for i in [0, 1, 3, 4, 5]: discard dropped.logRecord(release("x" & $i, logKey))
    let later = verifyCheckpoint(dropped.checkpoint(), trust.logKeys)
    let (ok, _) = checkConsistency(seen, later, dropped.log.consistencyProof(4, 5))
    check not ok
    # The honest continuation is consistent.
    for i in 4 ..< 6: discard w.logRecord(release("x" & $i, logKey))
    let (ok2, _) = checkConsistency(seen, verifyCheckpoint(w.checkpoint(), trust.logKeys),
                                    w.log.consistencyProof(4, 6))
    check ok2

  test "checkpoints, inclusion proofs and policy quorum are enforced":
    var w: World
    let k = generateKeypair()
    let chain = w.keyEntries(@[entrySigned(KeyLogEntry(operation: klGenesis,
      algorithm: saEcdsaP256, publicKey: @(k.publicKey), roles: {roleAuthor, roleManage}), @[k])])
    let pos = w.logRecord(release("q", k))
    # A checkpoint signed by a key that is not a trusted log.
    let rogue = generateKeypair()
    let cp = w.checkpoint()
    var ev = w.local.evidence(cp)
    ev.checkpoint = w.checkpoint(key = rogue)
    check refusal(proc () = discard verifySecurityState(ev, trust)) == $rrForbiddenContent
    # A tampered inclusion proof.
    let s = verifySecurityState(w.local.evidence(cp), trust)
    var bad = w.logged(pos, cp)
    bad.proof[0][0] = bad.proof[0][0] xor 1
    check acceptRelease(AcceptanceInput(release: bad, security: s)).reason == rrNotLogged
    # A 2-of-3 block verdict blocks; one signature is not a quorum, so a
    # logged verdict with one does not apply.
    let id = decodeAndVerify(w.records[pos]).id
    var weak = newStatementEnvelope(Statement(kind: skVerdict,
      subjectKind: sbRelease, subject: Digest32(id), scope: @["block"], issuedAt: 1))
    weak.signEnvelope(policyA)
    discard w.logRecord(weak)
    check w.decide(pos).accepted
    var verdict = newStatementEnvelope(Statement(kind: skVerdict,
      subjectKind: sbRelease, subject: Digest32(id), scope: @["block"], issuedAt: 2))
    verdict.signEnvelope(policyA)
    verdict.signEnvelope(policyC)
    discard w.logRecord(verdict)
    check w.decide(pos).reason == rrBlockedByPolicy
    # An author cannot switch a block off by adding their own signature to
    # it: the signature is not counted, and the quorum still blocks. The
    # registry's own check refuses such a statement at admission.
    var w2: World
    discard w2.keyEntries(@[chain[0][0]])
    let pos2 = w2.logRecord(release("q", k))
    var mixed = newStatementEnvelope(Statement(kind: skVerdict,
      subjectKind: sbRelease, subject: Digest32(id), scope: @["block"]))
    mixed.signEnvelope(policyA)
    mixed.signEnvelope(policyC)
    mixed.signEnvelope(k)
    discard w2.logRecord(mixed)
    check w2.decide(pos2).reason == rrBlockedByPolicy
    check refusal(proc () = discard verifyQuorum(mixed, trust.policyKeys,
      trust.policyThreshold)) == $rrForbiddenContent

  test "a key cannot be added without proving possession, nor grafted between principals":
    var w: World
    let victim = generateKeypair()
    let thief = generateKeypair()
    let stranger = generateKeypair()
    let vg = entrySigned(KeyLogEntry(operation: klGenesis, algorithm: saEcdsaP256,
      publicKey: @(victim.publicKey), roles: {roleAuthor, roleManage}), @[victim])
    let tg = entrySigned(KeyLogEntry(operation: klGenesis, algorithm: saEcdsaP256,
      publicKey: @(thief.publicKey), roles: {roleAuthor, roleManage}), @[thief])
    let vChain = w.keyEntries(@[vg])
    let tChain = w.keyEntries(@[tg])
    # Without the added key's signature, an add-key is void.
    let claim = entrySigned(KeyLogEntry(principal: kid(thief), sequence: 1,
      previous: envelopeIdentity(tg), operation: klAddKey, algorithm: saEcdsaP256,
      publicKey: @(stranger.publicKey), roles: {roleAuthor}), @[thief])
    check replayKeyLog(tChain & @[(claim, 9'u64)]).voided == @[1'u64]
    # A thief holding the victim's key can co-sign it into their own log,
    # but a release by that key is refused once both logs are known.
    let graft = entrySigned(KeyLogEntry(principal: kid(thief), sequence: 1,
      previous: envelopeIdentity(tg), operation: klAddKey, algorithm: saEcdsaP256,
      publicKey: @(victim.publicKey), roles: {roleAuthor}), @[thief, victim])
    let tChain2 = tChain & w.keyEntries(@[graft])
    let pos = w.logRecord(release("grafted", victim))
    # The ownership map names the victim as the key's one owner, so a
    # source serving the thief's log holding it is refused outright.
    check refusal(proc () = discard w.decide(pos)) == $rrForbiddenContent

proc extend(w: var World; chain: var seq[(Envelope, uint64)]; e: KeyLogEntry;
            signers: seq[PeerKeypair]): Envelope =
  ## Append the next entry of `chain`'s principal, logged at the next
  ## position.
  var e = e
  let g = decodeKeyLogEntry(chain[0][0].body)
  e.principal = Digest32(keyId(g.algorithm, g.publicKey))
  e.sequence = uint64(chain.len)
  e.previous = envelopeIdentity(chain[^1][0])
  result = entrySigned(e, signers)
  chain.add (result, w.logRecord(result))

proc addKey(k: PeerKeypair; roles: set[Role]): KeyLogEntry =
  KeyLogEntry(operation: klAddKey, algorithm: saEcdsaP256,
              publicKey: @(k.publicKey), roles: roles)

suite "Remix M3 — key-log authorization and replay (refined contract)":

  test "a key without manage authorizes nothing in its own key log (falsifier 8)":
    var w: World
    let g = generateKeypair()
    let rev = generateKeypair()
    let x = generateKeypair()
    var chain = w.keyEntries(@[entrySigned(KeyLogEntry(operation: klGenesis,
      algorithm: saEcdsaP256, publicKey: @(g.publicKey), roles: {roleAuthor, roleManage}), @[g])])
    discard w.extend(chain, addKey(rev, {roleReviewer, roleBuilder, roleAuthor}), @[g, rev])
    # The operational key (every role but manage) adds an attacker key.
    discard w.extend(chain, addKey(x, {roleAuthor}), @[rev, x])
    let p = replayKeyLog(chain)
    check p.voided == @[2'u64]
    check kid(x) notin p.keys
    let pos = w.logRecord(release("by-x", x))
    check not w.decide(pos).accepted
    # Positive control, in a log of its own: the same addition signed by a
    # manage key stands.
    var w2: World
    var chain2 = w2.keyEntries(@[chain[0][0]])
    discard w2.extend(chain2, addKey(rev, {roleReviewer, roleManage}), @[g, rev])
    discard w2.extend(chain2, addKey(x, {roleAuthor}), @[rev, x])
    let p2 = replayKeyLog(chain2)
    check p2.voided.len == 0
    let pos2 = w2.logRecord(release("by-x-2", x))
    check w2.decide(pos2).accepted

  test "a stolen manage key cannot remove keys or replace recovery, and recovery revokes it (falsifier 14)":
    var w: World
    let a = generateKeypair()          # stolen
    let b = generateKeypair()
    let r1 = generateKeypair()
    let r2 = generateKeypair()
    let attacker = generateKeypair()
    var chain = w.keyEntries(@[entrySigned(KeyLogEntry(operation: klGenesis,
      algorithm: saEcdsaP256, publicKey: @(a.publicKey), roles: {roleAuthor, roleManage},
      recoveryKeys: sortedIds(@[kid(r1), kid(r2)]), recoveryThreshold: 2), @[a])])
    discard w.extend(chain, addKey(b, {roleAuthor, roleManage}), @[a, b])
    # The thief tries to lock B out and to take over recovery.
    discard w.extend(chain, KeyLogEntry(operation: klRemoveKey, target: kid(b)), @[a])
    discard w.extend(chain, KeyLogEntry(operation: klSetRecovery,
      recoveryKeys: @[kid(attacker)], recoveryThreshold: 1), @[a])
    var p = replayKeyLog(chain)
    check p.voided == @[2'u64, 3]
    check p.keys[kid(b)].removedAt == high(uint64)
    check p.recoveryKeys == sortedIds(@[kid(r1), kid(r2)])
    # The recovery quorum revokes A from before the theft.
    let stolenFrom = chain[1][1] + 1
    discard w.extend(chain, KeyLogEntry(operation: klRevokeKey, target: kid(a),
      compromisedFrom: stolenFrom), @[r1, r2])
    p = replayKeyLog(chain)
    check p.voided == @[2'u64, 3]
    check p.keys[kid(a)].windowStart == stolenFrom
    let late = w.logRecord(release("thief", a))
    check w.decide(late).reason == rrRevokedKey
    let byB = w.logRecord(release("owner", b))
    check w.decide(byB).accepted

  test "a manage revocation is not retroactive; a recovery revocation is (falsifier 19)":
    # The worked example of Remix-Protocol §"Key logs", "Replay".
    var w: World
    let a = generateKeypair()
    let b = generateKeypair()
    let r1 = generateKeypair()
    let r2 = generateKeypair()
    let x = generateKeypair()
    var chain = w.keyEntries(@[entrySigned(KeyLogEntry(operation: klGenesis,
      algorithm: saEcdsaP256, publicKey: @(a.publicKey), roles: {roleAuthor, roleManage},
      recoveryKeys: sortedIds(@[kid(r1), kid(r2)]), recoveryThreshold: 2), @[a])])
    discard w.extend(chain, addKey(b, {roleManage}), @[a, b])
    let compromisedFrom = uint64(w.log.size)
    let beforeAdd = w.logRecord(release("a-in-window", a))
    discard w.extend(chain, addKey(x, {roleAuthor}), @[a, x])
    let byX = w.logRecord(release("x", x))
    # B revokes A naming the earlier position; B is a manage key, so the
    # window starts at the revocation's own position.
    discard w.extend(chain, KeyLogEntry(operation: klRevokeKey, target: kid(a),
      compromisedFrom: compromisedFrom), @[b])
    let revokePos = chain[^1][1]
    let afterRevoke = w.logRecord(release("a-after", a))
    var p = replayKeyLog(chain)
    check p.voided.len == 0                 # valid, not void
    check p.keys[kid(a)].windowStart == revokePos
    check w.decide(beforeAdd).accepted   # nothing earlier is voided
    check w.decide(byX).accepted         # X stays added
    check w.decide(afterRevoke).reason == rrRevokedKey
    # The recovery quorum finishes the job: the window reaches back, the
    # add-key of X is void, and so is everything X signed.
    discard w.extend(chain, KeyLogEntry(operation: klRevokeKey, target: kid(a),
      compromisedFrom: compromisedFrom), @[r1, r2])
    p = replayKeyLog(chain)
    check p.voided == @[2'u64]
    check kid(x) notin p.keys
    check p.keys[kid(a)].windowStart == compromisedFrom
    check w.decide(beforeAdd).reason == rrRevokedKey
    check not w.decide(byX).accepted

  test "a recovery window on an added key voids what that key authorized inside it":
    var w: World
    let a = generateKeypair()
    let m = generateKeypair()
    let r = generateKeypair()
    let y = generateKeypair()
    var chain = w.keyEntries(@[entrySigned(KeyLogEntry(operation: klGenesis,
      algorithm: saEcdsaP256, publicKey: @(a.publicKey), roles: {roleAuthor, roleManage},
      recoveryKeys: @[kid(r)], recoveryThreshold: 1), @[a])])
    discard w.extend(chain, addKey(m, {roleManage}), @[a, m])
    let stolenFrom = uint64(w.log.size)
    discard w.extend(chain, addKey(y, {roleAuthor}), @[m, y])
    discard w.extend(chain, KeyLogEntry(operation: klRevokeKey, target: kid(m),
      compromisedFrom: stolenFrom), @[r])
    let p = replayKeyLog(chain)
    check p.voided == @[2'u64]
    check kid(y) notin p.keys

  test "two manage keys revoking each other: the first logged wins":
    var w: World
    let a = generateKeypair()
    let b = generateKeypair()
    var chain = w.keyEntries(@[entrySigned(KeyLogEntry(operation: klGenesis,
      algorithm: saEcdsaP256, publicKey: @(a.publicKey), roles: {roleAuthor, roleManage}), @[a])])
    discard w.extend(chain, addKey(b, {roleManage, roleAuthor}), @[a, b])
    discard w.extend(chain, KeyLogEntry(operation: klRevokeKey, target: kid(a)), @[b])
    discard w.extend(chain, KeyLogEntry(operation: klRevokeKey, target: kid(b)), @[a])
    let p = replayKeyLog(chain)
    check p.voided == @[3'u64]
    check p.keys[kid(a)].revoked
    check not p.keys[kid(b)].revoked

  test "retirement is self-signed, and the last manage key cannot leave without recovery":
    var w: World
    let a = generateKeypair()
    let b = generateKeypair()
    var chain = w.keyEntries(@[entrySigned(KeyLogEntry(operation: klGenesis,
      algorithm: saEcdsaP256, publicKey: @(a.publicKey), roles: {roleAuthor, roleManage}), @[a])])
    discard w.extend(chain, addKey(b, {roleAuthor}), @[a, b])
    # B retires itself; A, the only manage key and with no recovery set,
    # cannot.
    discard w.extend(chain, KeyLogEntry(operation: klRemoveKey, target: kid(b)), @[b])
    discard w.extend(chain, KeyLogEntry(operation: klRemoveKey, target: kid(a)), @[a])
    let p = replayKeyLog(chain)
    check p.voided == @[3'u64]
    check p.keys[kid(b)].removedAt == chain[2][1]
    check p.keys[kid(a)].removedAt == high(uint64)

suite "Remix M3 — RFC 9162 proofs over many tree shapes":

  test "every inclusion and consistency proof verifies, and every tampered one fails":
    var log: MerkleLog
    var rng = initRand(9162)
    var checked = 0
    for n in 1 .. 48:
      discard log.append(@[byte(n), byte(n shr 8)])
      let root = log.root()
      for i in 0 ..< n:
        let proof = log.inclusionProof(i, n)
        check verifyInclusion(log.leaves[i], uint64(i), uint64(n), proof, root)
        if proof.len > 0:
          var t = proof
          let j = rng.rand(t.high)
          let b = rng.rand(31)
          t[j][b] = t[j][b] xor 0x80
          check not verifyInclusion(log.leaves[i], uint64(i), uint64(n), t, root)
        inc checked
      for m in 1 .. n:
        let proof = log.consistencyProof(m, n)
        check verifyConsistency(uint64(m), uint64(n), log.root(m), root, proof)
        check not verifyConsistency(uint64(m), uint64(n), log.root(m), log.leaves[0], proof) or n == 1
        inc checked
    check checked > 2000
