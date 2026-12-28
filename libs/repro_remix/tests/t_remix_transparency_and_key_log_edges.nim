## Edge cases of the transparency log, signed statements and key logs.
##
## Complements the end-to-end signature/transparency/revocation test with
## the boundaries it does not reach: inclusion proofs bound to their tree
## size, consistency proofs bound to the earlier root, log leaves that
## commit to the exact signed bytes, quorum restricted to policy
## statements, checkpoint order, equivocation evidence that needs two
## different roots, and key-log histories (activation position, roles,
## no re-adding a key the principal already held).
##
## Real ECDSA keys, real key-log chains and the in-memory `MerkleLog`.

import std/[sequtils, unittest]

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

# --- the world -------------------------------------------------------------

type World = object
  log: MerkleLog
  records: seq[seq[byte]] # envelope bytes by position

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

proc decide(w: World; pos: uint64): Decision =
  ## Acceptance under the security state the whole log commits to.
  let l = LocalLog(log: w.log, records: w.records, key: logKey)
  let s = l.state(trust)
  acceptRelease(AcceptanceInput(release: l.logged(pos, s.checkpoint), security: s))

proc keyEntries(w: var World; envs: seq[Envelope]): seq[(Envelope, uint64)] =
  for e in envs:
    result.add (e, w.logRecord(e))

proc genesisOf(k: PeerKeypair; roles: set[Role] = {roleAuthor}): Envelope =
  entrySigned(KeyLogEntry(operation: klGenesis, algorithm: saEcdsaP256,
    publicKey: @(k.publicKey), roles: roles + {roleManage}), @[k])

proc policyStatement(kind: StatementKind; signers: seq[PeerKeypair];
                     scope = @["block"]): Envelope =
  result = newStatementEnvelope(Statement(kind: kind,
    subjectKind: sbRelease, subject: d32(7), scope: scope,
    issuer: (if kind in PersonalKinds: d32(8) else: default(Digest32))))
  for s in signers: result.signEnvelope(s)

suite "Remix transparency log — proof edges":

  test "an inclusion proof for a smaller tree does not verify a larger claimed size":
    var log: MerkleLog
    for i in 0 ..< 5: discard log.append(@[byte(i)])
    let proof4 = log.inclusionProof(0, 4)
    check verifyInclusion(log.leaves[0], 0, 4, proof4, log.root(4))
    check not verifyInclusion(log.leaves[0], 0, 5, proof4, log.root(4))
    # A lone leaf is the root of a one-leaf tree, not of a two-leaf tree.
    check verifyInclusion(log.leaves[0], 0, 1, @[], log.leaves[0])
    check not verifyInclusion(log.leaves[0], 0, 2, @[], log.leaves[0])

  test "a consistency proof is bound to the earlier root, not only the later one":
    var log: MerkleLog
    for i in 0 ..< 6: discard log.append(@[byte(i)])
    var fork: MerkleLog
    for i in [0, 9, 2]: discard fork.append(@[byte(i)])
    let proof = log.consistencyProof(3, 6)
    check verifyConsistency(3, 6, log.root(3), log.root(), proof)
    check not verifyConsistency(3, 6, fork.root(), log.root(), proof)
    check not verifyConsistency(3, 6, d32(5), log.root(), proof)

  test "the log leaf commits to the exact signed bytes, not only the identity":
    let k = generateKeypair()
    let signed = release("leaf", k)
    var unsigned = signed
    unsigned.signatures = @[]
    let id = envelopeIdentity(signed)
    check envelopeIdentity(unsigned) == id
    check logLeaf(rkManifest, id, encodeEnvelope(signed)) !=
          logLeaf(rkManifest, id, encodeEnvelope(unsigned))
    # A logged record presented with other bytes for the same identity is
    # not included.
    var w: World
    let pos = w.logRecord(signed)
    discard w.logRecord(release("other", k))
    let cpEnv = w.checkpoint()
    let cp = verifyCheckpoint(cpEnv, trust.logKeys)
    let rec = w.logged(pos, cpEnv)
    check rec.includedAt(rkManifest, id, cp)
    var swapped = rec
    swapped.envelopeBytes = encodeEnvelope(unsigned)
    check not swapped.includedAt(rkManifest, id, cp)

suite "Remix statements — quorum, checkpoint order and equivocation":

  test "a quorum of policy keys on a non-policy statement is refused":
    check verifyQuorum(policyStatement(skVerdict, @[policyA, policyB]),
      trust.policyKeys, 2).kind == skVerdict
    for (kind, scope) in {skReview: @["files"], skVouch: @["files"], skYank: @[],
                          skPublication: @[]}:
      let env = policyStatement(kind, @[policyA, policyB, policyC], scope)
      check refusal(proc () = discard verifyQuorum(env, trust.policyKeys, 2)) ==
        $rrForbiddenContent

  test "checkpoints are consistent in either order":
    var w: World
    for i in 0 ..< 6: discard w.logRecord(release("o" & $i, logKey))
    let early = verifyCheckpoint(w.checkpoint(3), trust.logKeys)
    let late = verifyCheckpoint(w.checkpoint(), trust.logKeys)
    let proof = w.log.consistencyProof(3, 6)
    let (forward, _) = checkConsistency(early, late, proof)
    let (backward, _) = checkConsistency(late, early, proof)
    check forward
    check backward

  test "a forked earlier checkpoint is not consistent with the honest later one":
    var honest, fork: World
    for i in 0 ..< 6: discard honest.logRecord(release("h" & $i, logKey))
    for name in ["h0", "forked", "h2"]: discard fork.logRecord(release(name, logKey))
    let forked = verifyCheckpoint(fork.checkpoint(), trust.logKeys)
    let late = verifyCheckpoint(honest.checkpoint(), trust.logKeys)
    let (ok, _) = checkConsistency(forked, late, honest.log.consistencyProof(3, 6))
    check not ok

  test "the same checkpoint twice is not equivocation evidence":
    var w: World
    for i in 0 ..< 4: discard w.logRecord(release("e" & $i, logKey))
    let cp = verifyCheckpoint(w.checkpoint(), trust.logKeys)
    check not verifyEquivocationEvidence(EquivocationEvidence(a: cp, b: cp),
                                         trust.logKeys)
    let again = verifyCheckpoint(w.checkpoint(), trust.logKeys)
    check not verifyEquivocationEvidence(EquivocationEvidence(a: cp, b: again),
                                         trust.logKeys)

suite "Remix key logs — activation, roles and re-adding keys":

  test "a key is not active before the position it was added at":
    var w: World
    let k1 = generateKeypair()
    let k2 = generateKeypair()
    let genesis = genesisOf(k1)
    var chain = w.keyEntries(@[genesis])
    let early = w.logRecord(release("early", k2))         # before k2 is added
    let add2 = entrySigned(KeyLogEntry(principal: kid(k1), sequence: 1,
      previous: envelopeIdentity(genesis), operation: klAddKey,
      algorithm: saEcdsaP256, publicKey: @(k2.publicKey), roles: {roleAuthor}),
          @[k1, k2])
    chain.add w.keyEntries(@[add2])
    let addedAt = chain[^1][1]
    let onTime = w.logRecord(release("ontime", k2))
    let p = replayKeyLog(chain)
    check not p.keyActiveAt(kid(k2), early, {roleAuthor})
    check not p.keyActiveAt(kid(k2), addedAt - 1, {roleAuthor})
    check p.keyActiveAt(kid(k2), addedAt, {roleAuthor})
    check kid(k2) notin p.activeKeys(early)
    let d = w.decide(early)
    check not d.accepted
    check d.reason == rrInactiveKey
    check w.decide(onTime).accepted

  test "a field that the operation doesn't use has to be empty, one it uses filled":
    let k = generateKeypair()
    let key = @(k.publicKey)
    proc made(e: KeyLogEntry): string =
      refusal(proc () = doAssert decodeKeyLogEntry(encodeKeyLogEntry(e)).operation == e.operation)
    let genesis = KeyLogEntry(operation: klGenesis, algorithm: saEcdsaP256, publicKey: key,
      roles: {roleAuthor, roleManage}, recoveryKeys: @[d32(1)], recoveryThreshold: 1)
    let added = KeyLogEntry(operation: klAddKey, algorithm: saEcdsaP256, publicKey: key,
      roles: {roleAuthor})
    let removed = KeyLogEntry(operation: klRemoveKey, target: d32(1))
    let revoked = KeyLogEntry(operation: klRevokeKey, target: d32(1), compromisedFrom: 3)
    let recovery = KeyLogEntry(operation: klSetRecovery, recoveryKeys: @[d32(1)],
      recoveryThreshold: 1)
    for e in [genesis, added, removed, revoked, recovery]: check made(e) == "accepted"
    var bad = genesis
    bad.roles = {roleAuthor}
    check made(bad) == $rrMalformed
    for e in [genesis, added, recovery]:
      bad = e
      bad.target = d32(1)
      check made(bad) == $rrNonCanonical
    for e in [removed, revoked]:
      bad = e
      bad.target = default(Digest32)
      check made(bad) == $rrNonCanonical
    for e in [genesis, added, removed, recovery]:
      bad = e
      bad.compromisedFrom = 1
      check made(bad) == $rrNonCanonical
    for e in [added, removed, revoked]:
      bad = e
      bad.recoveryKeys = @[d32(1)]
      bad.recoveryThreshold = 1
      check made(bad) == $rrNonCanonical
    for e in [removed, revoked, recovery]:
      bad = e
      bad.roles = {roleAuthor}
      check made(bad) == $rrNonCanonical
    bad = recovery
    bad.recoveryThreshold = 2
    check made(bad) != "accepted"
    bad.recoveryKeys = @[]
    bad.recoveryThreshold = 0
    check made(bad) == "accepted"

  test "a second genesis entry refuses the whole log":
    let k = generateKeypair()
    let first = genesisOf(k)
    let second = entrySigned(KeyLogEntry(principal: kid(k), sequence: 1,
      previous: envelopeIdentity(first), operation: klGenesis, algorithm: saEcdsaP256,
      publicKey: @(k.publicKey), roles: {roleManage}), @[k])
    check replayKeyLog(@[(first, 0'u64)]).voided.len == 0
    check refusal(proc () = discard replayKeyLog(@[(first, 0'u64), (second, 1'u64)])) ==
      $rrMalformed

  test "the last way to write an entry can't be given up, and a void attempt changes nothing":
    let owner = generateKeypair()
    let recovery = generateKeypair()
    let next = generateKeypair()
    var chain = @[(entrySigned(KeyLogEntry(operation: klGenesis, algorithm: saEcdsaP256,
      publicKey: @(owner.publicKey), roles: {roleAuthor, roleManage},
      recoveryKeys: @[kid(recovery)], recoveryThreshold: 1), @[owner]), 0'u64)]
    proc add(e: KeyLogEntry; signers: seq[PeerKeypair]) =
      var entry = e
      entry.principal = kid(owner)
      entry.sequence = uint64(chain.len)
      entry.previous = envelopeIdentity(chain[^1][0])
      chain.add (entrySigned(entry, signers), uint64(chain.len))
    let giveUp = KeyLogEntry(operation: klSetRecovery)
    let kept = chain
    add(giveUp, @[recovery])                       # the owner's key remains
    check replayKeyLog(chain).voided.len == 0
    check replayKeyLog(chain).recoveryThreshold == 0
    add(KeyLogEntry(operation: klRemoveKey, target: kid(owner)), @[owner])
    check replayKeyLog(chain).voided == @[2'u64]
    chain = kept
    add(KeyLogEntry(operation: klRemoveKey, target: kid(owner)), @[owner])
    add(giveUp, @[recovery])                       # nobody would remain
    check replayKeyLog(chain).voided == @[2'u64]
    # So the recovery key still counts, for what comes later and for a
    # window that starts in the past.
    add(KeyLogEntry(operation: klAddKey, algorithm: saEcdsaP256, publicKey: @(next.publicKey),
      roles: {roleManage}), @[recovery, next])
    add(KeyLogEntry(operation: klRevokeKey, target: kid(owner), compromisedFrom: 1), @[recovery])
    let p = replayKeyLog(chain)
    check p.voided == @[1'u64, 2]                  # the removal fell into the window
    check p.keyActiveAt(kid(next), 5, {roleManage})
    check not p.keyActiveAt(kid(owner), 1, {roleAuthor})
    check p.keyActiveAt(kid(owner), 0, {roleAuthor})

  test "a recovery set whose giving up was void stays, also when a later window brings a key back":
    let (a, b, recovery) = (generateKeypair(), generateKeypair(), generateKeypair())
    var chain: seq[(Envelope, uint64)]
    proc add(e: KeyLogEntry; signers: seq[PeerKeypair]) =
      var entry = e
      if chain.len > 0:
        entry.principal = kid(a)
        entry.sequence = uint64(chain.len)
        entry.previous = envelopeIdentity(chain[^1][0])
      chain.add (entrySigned(entry, signers), uint64(chain.len))
    proc state(): (seq[uint64], int, bool, bool) =
      let p = replayKeyLog(chain)
      (p.voided, p.recoveryThreshold, p.keyActiveAt(kid(a), 20, {roleManage}),
       p.keyActiveAt(kid(b), 20, {roleManage}))
    add(KeyLogEntry(operation: klGenesis, algorithm: saEcdsaP256, publicKey: @(a.publicKey),
      roles: {roleManage}, recoveryKeys: @[kid(recovery)], recoveryThreshold: 1), @[a])
    add(KeyLogEntry(operation: klAddKey, algorithm: saEcdsaP256, publicKey: @(b.publicKey),
      roles: {roleManage}), @[a, b])
    add(KeyLogEntry(operation: klRevokeKey, target: kid(a)), @[b])
    add(KeyLogEntry(operation: klRemoveKey, target: kid(b)), @[b])
    add(KeyLogEntry(operation: klSetRecovery), @[recovery])       # nobody would remain
    check state() == (@[4'u64], 1, false, false)
    # The window makes B's entries void, so A is back; the set stays.
    add(KeyLogEntry(operation: klRevokeKey, target: kid(b), compromisedFrom: 1), @[recovery])
    check state() == (@[2'u64, 3, 4], 1, true, false)
    # With A removed as well, a second attempt is void like the first.
    let before = chain
    add(KeyLogEntry(operation: klRemoveKey, target: kid(a)), @[recovery])
    add(KeyLogEntry(operation: klSetRecovery), @[recovery])
    check state() == (@[2'u64, 3, 4, 7], 1, false, false)
    chain = before
    # Now that A can write, the set can be given up, and only once.
    add(KeyLogEntry(operation: klSetRecovery), @[recovery])
    check state() == (@[2'u64, 3, 4], 0, true, false)
    add(KeyLogEntry(operation: klRevokeKey, target: kid(a), compromisedFrom: 0), @[recovery])
    check state() == (@[2'u64, 3, 4, 7], 0, true, false)

  test "a window never begins after its revocation, also for a key added later":
    let (a, b, recovery) = (generateKeypair(), generateKeypair(), generateKeypair())
    var chain = @[(entrySigned(KeyLogEntry(operation: klGenesis, algorithm: saEcdsaP256,
      publicKey: @(a.publicKey), roles: {roleManage}, recoveryKeys: @[kid(recovery)],
      recoveryThreshold: 1), @[a]), 0'u64)]
    proc add(e: KeyLogEntry; signers: seq[PeerKeypair]) =
      var entry = e
      entry.principal = kid(a)
      entry.sequence = uint64(chain.len)
      entry.previous = envelopeIdentity(chain[^1][0])
      chain.add (entrySigned(entry, signers), uint64(chain.len))
    let start = chain
    add(KeyLogEntry(operation: klRevokeKey, target: kid(b), compromisedFrom: 9), @[recovery])
    add(KeyLogEntry(operation: klAddKey, algorithm: saEcdsaP256, publicKey: @(b.publicKey),
      roles: {roleManage}), @[a, b])
    for pos in 0'u64 .. 10: check not replayKeyLog(chain).keyActiveAt(kid(b), pos, {roleManage})
    # So B is nobody who could write after the set is given up.
    add(KeyLogEntry(operation: klRemoveKey, target: kid(a)), @[a])
    add(KeyLogEntry(operation: klSetRecovery), @[recovery])
    check replayKeyLog(chain).voided == @[1'u64, 4]
    check replayKeyLog(chain).recoveryThreshold == 1
    # Of a key that is there, what it signed before the revocation counts.
    chain = start
    add(KeyLogEntry(operation: klAddKey, algorithm: saEcdsaP256, publicKey: @(b.publicKey),
      roles: {roleManage}), @[a, b])
    add(KeyLogEntry(operation: klRevokeKey, target: kid(b), compromisedFrom: 9), @[recovery])
    let p = replayKeyLog(chain)
    check p.revocations.mapIt(it.compromisedFrom) == @[2'u64]
    check p.keyActiveAt(kid(b), 1, {roleManage})
    check not p.keyActiveAt(kid(b), 2, {roleManage})

  test "a release after a recovery revocation is blocked, whatever later start it names":
    var w: World
    let (owner, recovery) = (generateKeypair(), generateKeypair())
    let genesis = entrySigned(KeyLogEntry(operation: klGenesis, algorithm: saEcdsaP256,
      publicKey: @(owner.publicKey), roles: {roleAuthor, roleManage},
      recoveryKeys: @[kid(recovery)], recoveryThreshold: 1), @[owner])
    discard w.keyEntries(@[genesis])
    let before = w.logRecord(release("before", owner))
    discard w.keyEntries(@[entrySigned(KeyLogEntry(principal: kid(owner), sequence: 1,
      previous: envelopeIdentity(genesis), operation: klRevokeKey, target: kid(owner),
      compromisedFrom: 50), @[recovery])])
    let after = w.logRecord(release("after", owner))
    check w.decide(before).accepted
    check (w.decide(after).accepted, w.decide(after).reason) == (false, rrRevokedKey)

  test "a key is active only in the roles it was given":
    var w: World
    let reviewer = generateKeypair()
    let chain = w.keyEntries(@[genesisOf(reviewer, {roleReviewer})])
    let pos = w.logRecord(release("byreviewer", reviewer))
    let p = replayKeyLog(chain)
    check p.keyActiveAt(kid(reviewer), pos, {roleReviewer})
    check not p.keyActiveAt(kid(reviewer), pos, {roleAuthor, roleMaintainer})
    let d = w.decide(pos)
    check not d.accepted
    check d.reason == rrInactiveKey

  test "a removed key cannot be added back to the same principal":
    var w: World
    let k1 = generateKeypair()
    let k2 = generateKeypair()
    let genesis = genesisOf(k1)
    let add2 = entrySigned(KeyLogEntry(principal: kid(k1), sequence: 1,
      previous: envelopeIdentity(genesis), operation: klAddKey,
      algorithm: saEcdsaP256, publicKey: @(k2.publicKey), roles: {roleAuthor}),
          @[k1, k2])
    # Retirement is self-signed: another key's signature is void.
    proc removal(signer: PeerKeypair): Envelope =
      entrySigned(KeyLogEntry(principal: kid(k1), sequence: 2,
        previous: envelopeIdentity(add2), operation: klRemoveKey,
        target: kid(k2)), @[signer])
    let notRetired = replayKeyLog(w.keyEntries(@[genesis, add2, removal(k1)]))
    check notRetired.voided == @[2'u64]
    let rm2 = removal(k2)
    let readd = entrySigned(KeyLogEntry(principal: kid(k1), sequence: 3,
      previous: envelopeIdentity(rm2), operation: klAddKey,
      algorithm: saEcdsaP256, publicKey: @(k2.publicKey), roles: {roleAuthor}),
          @[k1, k2])
    let chain = w.keyEntries(@[genesis, add2, rm2])
    let p = replayKeyLog(chain)
    check not p.keyActiveAt(kid(k2), chain[^1][1], {roleAuthor})
    # Adding it back is a void entry: it stays in the chain and the key
    # stays retired.
    let again = replayKeyLog(chain & @[(readd, chain[^1][1] + 1)])
    check again.voided == @[3'u64]
    check not again.keyActiveAt(kid(k2), chain[^1][1] + 1, {roleAuthor})
