## Role-checked statements through the registry Boundary
## (`Remix-Registry.md` §"Admission", statements): a release's reviews,
## vouches, yanks and evidence reach clients only when the signer held the
## required role at the statement's log position, and authors cannot review
## their own lineage (Trust And Reputation invariant). Real keys, real key
## logs, the real registrar; frames go straight into the spool.

import std/[os, sequtils, tempfiles, unittest]

import repro_remix
import repro_remix_registry
import ../../repro_peer_cache/src/repro_peer_cache/auth as peerAuth

proc bytesOf(s: string): seq[byte] = s.mapIt(byte(ord(it)))
proc d32(seed: byte): Digest32 =
  for i in 0 ..< 32: result[i] = seed xor byte(i)
proc kid(k: PeerKeypair): Digest32 = Digest32(keyIdOf(k))

let logKey = generateKeypair()

proc frame(payload: seq[byte]): seq[byte] =
  encodeMessage(BoundaryMessage(msgType: mtSubmitRelease, intake: "i", rateKey: "k",
                                payload: payload))

proc genesis(k: PeerKeypair; roles: set[Role]): seq[byte] =
  encodeEnvelope(entrySigned(KeyLogEntry(operation: klGenesis,
    algorithm: saEcdsaP256, publicKey: @(k.publicKey), roles: roles + {roleManage}), @[k]))

proc manifest(name: string; k: PeerKeypair; parents: seq[Digest32] = @[]): seq[byte] =
  var env = newManifestEnvelope(Manifest(remixName: name, version: "1.0.0",
    intent: "Fixture.", license: "MIT", targets: @[Target(original: OriginalRef(
      package: "firefox", interfaceFingerprint: d32(1),
      catalogWorkspace: "reprobuild-packages",
      catalogRemote: "https://github.com/metacraft-labs/reprobuild-packages",
      catalogRevision: "0123456789abcdef0123456789abcdef01234567",
      catalogInterfaceArtifact: d32(2)), constraintKind: ckExactFingerprint)],
    parents: parents, authors: @[kid(k)]))
  env.signEnvelope(k)
  encodeEnvelope(env)

proc statement(kind: StatementKind; subject: Digest32; k: PeerKeypair): seq[byte] =
  var env = newStatementEnvelope(Statement(kind: kind, subjectKind: sbRelease,
                                           subject: subject,
    issuer: (if kind in PersonalKinds: kid(k) else: default(Digest32)),
    scope: (case kind
      of skReview, skVouch, skAttestedInference: @["files"]
      of skBuildEvidence: @["lock:" & toHex(d32(3)), "platform:x86_64-linux"]
      else: @[])))
  env.signEnvelope(k)
  encodeEnvelope(env)

suite "Remix registry — role-checked statements":

  test "reviews, yanks and evidence are admitted only from the right role":
    let root = createTempDir("remix-statements-", "")
    defer: removeDir(root)
    let reg = newRegistrar(dirs(root), logKey)
    let spool = initSpool(dirs(root).spoolDir)
    let author = generateKeypair()
    let reviewer = generateKeypair()
    let builder = generateKeypair()
    let stranger = generateKeypair()
    for (k, roles) in [(author, {roleAuthor, roleReviewer, roleBuilder, roleAttestedInference}),
                       (reviewer, {roleReviewer, roleAttestedInference}),
                       (builder, {roleBuilder}), (stranger, {roleAuthor})]:
      discard spool.deliver("i", frame(genesis(k, roles)))
    discard reg.tick()
    let parent = manifest("alice/base", author)
    discard spool.deliver("i", frame(parent))
    discard reg.tick()
    let parentId = Digest32(decodeAndVerify(parent).id)
    let child = manifest("strange/child", stranger, @[parentId])
    discard spool.deliver("i", frame(child))
    discard reg.tick()
    let childId = Digest32(decodeAndVerify(child).id)

    proc submit(b: seq[byte]): Outcome =
      discard spool.deliver("i", frame(b))
      reg.tick()[0]

    # A reviewer reviews; a builder attaches evidence; the author yanks.
    check submit(statement(skReview, parentId, reviewer)).admitted
    check submit(statement(skBuildEvidence, parentId, builder)).admitted
    check submit(statement(skYank, parentId, author)).admitted
    # Wrong roles and wrong people are refused.
    check submit(statement(skReview, parentId, builder)).refusal == rrInactiveKey
    check submit(statement(skYank, parentId, stranger)).refusal == rrForbiddenContent
    check submit(statement(skBuildEvidence, parentId, reviewer)).refusal == rrInactiveKey
    # The author holds a reviewer role but may not review their own lineage —
    # neither their release nor a descendant someone else built on it.
    check submit(statement(skReview, parentId, author)).refusal == rrForbiddenContent
    check submit(statement(skReview, childId, author)).refusal == rrForbiddenContent
    # The same for a vouch and an attested review; what they built, they can show.
    for kind in [skVouch, skAttestedInference]:
      for id in [parentId, childId]:
        check submit(statement(kind, id, author)).refusal == rrForbiddenContent
      check submit(statement(kind, childId, reviewer)).admitted
    check submit(statement(skAttestedInference, parentId, builder)).refusal == rrInactiveKey
    check submit(statement(skBuildEvidence, parentId, author)).admitted
    # Policy kinds never come through the Boundary.
    check submit(statement(skVerdict, parentId, reviewer)).refusal == rrForbiddenContent
    # Two reviewers' identical judgements are two statements, both logged.
    let second = generateKeypair()
    discard spool.deliver("i", frame(genesis(second, {roleReviewer})))
    discard reg.tick()
    check submit(statement(skReview, parentId, second)).admitted
    # Claiming another key as issuer is refused.
    var forged = newStatementEnvelope(Statement(kind: skReview, subjectKind: sbRelease,
      subject: parentId, issuer: kid(reviewer), scope: @["files"]))
    forged.signEnvelope(second)
    check submit(encodeEnvelope(forged)).refusal == rrForbiddenContent
    # A statement about a release the registry does not hold.
    check submit(statement(skReview, d32(99), reviewer)).refusal == rrDanglingReference

  test "a key already held by one principal cannot be grafted into another":
    let root = createTempDir("remix-statements-", "")
    defer: removeDir(root)
    let reg = newRegistrar(dirs(root), logKey)
    let spool = initSpool(dirs(root).spoolDir)
    let victim = generateKeypair()
    let thief = generateKeypair()
    let vg = genesis(victim, {roleAuthor})
    let tgEnv = entrySigned(KeyLogEntry(operation: klGenesis, algorithm: saEcdsaP256,
      publicKey: @(thief.publicKey), roles: {roleAuthor, roleManage}), @[thief])
    discard spool.deliver("i", frame(vg))
    discard spool.deliver("i", frame(encodeEnvelope(tgEnv)))
    discard reg.tick()
    # The thief holds the victim's key and co-signs it into their own log.
    let graft = entrySigned(KeyLogEntry(principal: kid(thief), sequence: 1,
      previous: envelopeIdentity(tgEnv), operation: klAddKey, algorithm: saEcdsaP256,
      publicKey: @(victim.publicKey), roles: {roleAuthor}), @[thief, victim])
    discard spool.deliver("i", frame(encodeEnvelope(graft)))
    let o = reg.tick()
    check not o[0].admitted
    check o[0].refusal == rrForbiddenContent

  test "a recovery set that nobody could do without isn't given up, and still revokes":
    let root = createTempDir("remix-statements-", "")
    defer: removeDir(root)
    let cfg = dirs(root)
    let reg = newRegistrar(cfg, logKey)
    let spool = initSpool(cfg.spoolDir)
    let (a, b, recovery) = (generateKeypair(), generateKeypair(), generateKeypair())
    var logged: seq[(Envelope, uint64)]
    proc add(e: KeyLogEntry; signers: seq[PeerKeypair]): bool =
      ## Whether the registry logs it, after the last one that it logged.
      var entry = e
      if logged.len > 0:
        entry.principal = kid(a)
        entry.sequence = uint64(logged.len)
        entry.previous = envelopeIdentity(logged[^1][0])
      let env = entrySigned(entry, signers)
      discard spool.deliver("i", frame(encodeEnvelope(env)))
      for o in reg.tick():
        if o.admitted and o.identity == envelopeIdentity(env):
          logged.add (env, o.logIndex)
          return true
    let giveUp = KeyLogEntry(operation: klSetRecovery)
    check add(KeyLogEntry(operation: klGenesis, algorithm: saEcdsaP256, publicKey: @(a.publicKey),
      roles: {roleManage}, recoveryKeys: @[kid(recovery)], recoveryThreshold: 1), @[a])
    check add(KeyLogEntry(operation: klAddKey, algorithm: saEcdsaP256, publicKey: @(b.publicKey),
      roles: {roleManage}), @[a, b])
    check add(KeyLogEntry(operation: klRevokeKey, target: kid(a)), @[b])
    check add(KeyLogEntry(operation: klRemoveKey, target: kid(b)), @[b])
    check not add(giveUp, @[recovery])       # waits, and is tried again
    check add(KeyLogEntry(operation: klRevokeKey, target: kid(b),
                          compromisedFrom: logged[1][1]), @[recovery])
    for _ in 1 .. 20: check reg.tick().allIt(not it.admitted)
    check reg.log.size == logged.len
    let p = replayKeyLog(logged)
    check p.recoveryThreshold == 1
    check p.keyActiveAt(kid(a), 20, {roleManage})
    check not p.keyActiveAt(kid(b), 20, {roleManage})

  test "no author can make the committed list unreadable":
    let root = createTempDir("remix-statements-", "")
    defer: removeDir(root)
    let cfg = dirs(root)
    let reg = newRegistrar(cfg, logKey)
    let spool = initSpool(cfg.spoolDir)
    proc submit(b: seq[byte]): Outcome =
      discard spool.deliver("i", frame(b))
      reg.tick()[0]
    let author = generateKeypair()
    check submit(genesis(author, {roleAuthor})).admitted
    let rel = manifest("alice/noisy", author)
    check submit(rel).admitted
    let relId = Digest32(decodeAndVerify(rel).id)
    proc yankWith(fill: int; at: uint64): seq[byte] =
      var env = newStatementEnvelope(Statement(kind: skYank, subjectKind: sbRelease,
        subject: relId, issuer: kid(author), issuedAt: at,
        extensions: @[Extension(id: "x", critical: false, payload: newSeq[byte](fill))]))
      env.signEnvelope(author)
      encodeEnvelope(env)
    let size = reg.log.size
    let big = submit(yankWith(MaxYankBytes, 1))
    check not big.admitted
    check big.refusal == rrOversize
    check reg.log.size == size
    # The largest that is admitted is still served and decoded.
    check submit(yankWith(MaxYankBytes - 1024, 2)).admitted
    for i in 1 ..< MaxYanksPerIssuer:
      check submit(yankWith(1, uint64(10 + i))).admitted
    let over = submit(yankWith(1, 99))
    check not over.admitted
    check over.refusal == rrBound
    discard reg.tick()
    check decodeKeyLogFile(bytesOf(readFile(cfg.publishDir / "current" / "v1" /
                                            "policy" / "latest"))).len == MaxYanksPerIssuer
    # The bound on all yanks together, on another release, counts those
    # logged before a restart.
    let rel2 = manifest("alice/second", author)
    check submit(rel2).admitted
    let second = statement(skYank, Digest32(decodeAndVerify(rel2).id), author)
    var full = cfg
    full.maxCommittedYanks = MaxYanksPerIssuer
    let restarted = newRegistrar(full, logKey)
    discard spool.deliver("i", frame(second))
    check restarted.tick()[0].refusal == rrBound
    full.maxCommittedYanks = MaxYanksPerIssuer + 1
    let roomier = newRegistrar(full, logKey)
    discard spool.deliver("i", frame(second))
    check roomier.tick()[0].admitted

  test "statements about one release cannot stop the registry publishing":
    let root = createTempDir("remix-statements-", "")
    defer: removeDir(root)
    let policyA = generateKeypair()
    var cfg = dirs(root)
    cfg.policyKeys = @[kid(policyA)]
    cfg.policyThreshold = 1
    cfg.maxPersonalPerRelease = 2
    let reg = newRegistrar(cfg, logKey)
    let spool = initSpool(cfg.spoolDir)
    proc submit(b: seq[byte]): Outcome =
      discard spool.deliver("i", frame(b))
      reg.tick()[0]
    let author = generateKeypair()
    check submit(genesis(author, {roleAuthor})).admitted
    let rel = manifest("alice/busy", author)
    check submit(rel).admitted
    let relId = Digest32(decodeAndVerify(rel).id)
    var refusals: seq[RemixRefusal]
    var reviewers: seq[PeerKeypair]
    var reviews: seq[Digest32]
    for i in 0 ..< 3:
      let reviewer = generateKeypair()
      check submit(genesis(reviewer, {roleReviewer})).admitted
      let review = statement(skReview, relId, reviewer)
      reviewers.add reviewer
      reviews.add statementId(decodeEnvelope(review))
      let o = submit(review)
      if not o.admitted: refusals.add o.refusal
    check refusals == @[rrBound]
    # A review can be taken back also when there is no room, once.
    proc back(k: PeerKeypair; named: Digest32; at = 0'u64): Outcome =
      var env = newStatementEnvelope(Statement(kind: skReview, subjectKind: sbRelease,
        subject: relId, issuer: kid(k), supersedes: named, issuedAt: at))
      env.signEnvelope(k)
      submit(encodeEnvelope(env))
    check back(reviewers[1], reviews[0]).refusal == rrBound     # not its own
    check back(reviewers[0], reviews[0]).admitted
    check back(reviewers[0], reviews[0], at = 1).refusal == rrBound
    # Strangers' statements never use up the author's right to withdraw.
    check submit(statement(skYank, relId, author)).admitted
    # Policy is never refused for want of room, and is served.
    var verdict = newStatementEnvelope(Statement(kind: skVerdict, subjectKind: sbRelease,
      subject: relId, scope: @["block"]))
    verdict.signEnvelope(policyA)
    check reg.addPolicyStatement(verdict)
    discard reg.tick()
    check decodeKeyLogFile(bytesOf(readFile(cfg.publishDir / "current" / "v1" /
                                            "policy" / "latest"))).len == 2

  test "a release too large to bundle does not hold up the next revocation":
    let root = createTempDir("remix-statements-", "")
    defer: removeDir(root)
    let policyA = generateKeypair()
    var cfg = dirs(root)
    cfg.policyKeys = @[kid(policyA)]
    cfg.policyThreshold = 1
    cfg.maxBundleEntries = 4            # a manifest, a key log, two statements
    let reg = newRegistrar(cfg, logKey)
    let spool = initSpool(cfg.spoolDir)
    proc submit(b: seq[byte]): Outcome =
      discard spool.deliver("i", frame(b))
      reg.tick()[0]
    let v1 = cfg.publishDir / "current" / "v1"
    let author = generateKeypair()
    check submit(genesis(author, {roleAuthor})).admitted
    let small = manifest("alice/small", author)
    let large = manifest("alice/large", author)
    check submit(small).admitted
    check submit(large).admitted
    let largeId = Digest32(decodeAndVerify(large).id)
    for i in 0 ..< 3:
      let reviewer = generateKeypair()
      check submit(genesis(reviewer, {roleReviewer})).admitted
      check submit(statement(skReview, largeId, reviewer)).admitted
    var verdict = newStatementEnvelope(Statement(kind: skVerdict, subjectKind: sbRelease,
      subject: largeId, scope: @["block"]))
    verdict.signEnvelope(policyA)
    check reg.addPolicyStatement(verdict)
    discard reg.tick()
    check decodeKeyLogFile(bytesOf(readFile(v1 / "policy" / "latest"))).len == 1
    check fileExists(v1 / "bundle" / toHex(Digest32(decodeAndVerify(small).id)))
    check fileExists(v1 / "release" / toHex(largeId))
    check not fileExists(v1 / "bundle" / toHex(largeId))
    var reported = 0
    for e in capturedEvents(cfg.captureDir):
      if e[1] == "bundle-refused": inc reported
    check reported == 1

  test "a revocation that changes nothing is not logged again":
    let root = createTempDir("remix-statements-", "")
    defer: removeDir(root)
    let reg = newRegistrar(dirs(root), logKey)
    let spool = initSpool(dirs(root).spoolDir)
    let owner = generateKeypair()
    let other = generateKeypair()
    let recovery = generateKeypair()
    var last = entrySigned(KeyLogEntry(operation: klGenesis, algorithm: saEcdsaP256,
      publicKey: @(owner.publicKey), roles: {roleAuthor, roleManage},
      recoveryKeys: @[kid(recovery)], recoveryThreshold: 1), @[owner])
    var sequence = 0'u64
    proc submit(e: KeyLogEntry; signers: seq[PeerKeypair]): Outcome =
      var entry = e
      entry.principal = kid(owner)
      entry.sequence = sequence + 1
      entry.previous = envelopeIdentity(last)
      let env = entrySigned(entry, signers)
      discard spool.deliver("i", frame(encodeEnvelope(env)))
      result = reg.tick()[0]
      if result.admitted:
        last = env
        inc sequence
    discard spool.deliver("i", frame(encodeEnvelope(last)))
    discard reg.tick()
    check submit(KeyLogEntry(operation: klAddKey, algorithm: saEcdsaP256,
      publicKey: @(other.publicKey), roles: {roleAuthor}), @[owner, other]).admitted
    let revoke = KeyLogEntry(operation: klRevokeKey, target: kid(other))
    check submit(revoke, @[owner]).admitted
    check submit(revoke, @[owner]).refusal == rrForbiddenContent
    # Recovery's revocation is a stronger one even with a later window, and
    # may still be moved earlier. Repeating it is refused.
    var later = revoke
    later.compromisedFrom = 500
    check submit(later, @[recovery]).admitted
    check submit(later, @[recovery]).refusal == rrForbiddenContent
    check submit(revoke, @[recovery]).admitted
    check submit(revoke, @[recovery]).refusal == rrForbiddenContent

  test "a logged record is logged once: resubmission, its ECDSA twin and the policy path append nothing":
    # Duplicates of every kind and on every intake path take no leaf, and
    # the committed list names the record once, at its first leaf.
    let root = createTempDir("remix-statements-", "")
    defer: removeDir(root)
    let policyA = generateKeypair()
    let policyB = generateKeypair()
    var cfg = dirs(root)
    cfg.policyKeys = @[kid(policyA), kid(policyB)]
    cfg.policyThreshold = 2
    let reg = newRegistrar(cfg, logKey)
    let spool = initSpool(cfg.spoolDir)
    proc submit(b: seq[byte]): Outcome =
      discard spool.deliver("i", frame(b))
      reg.tick()[0]
    let author = generateKeypair()
    check submit(genesis(author, {roleAuthor})).admitted
    let rel = manifest("alice/once", author)
    check submit(rel).admitted
    const n = [0xFF'u8, 0xFF, 0xFF, 0xFF, 0x00, 0x00, 0x00, 0x00, 0xFF, 0xFF, 0xFF,
      0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xBC, 0xE6, 0xFA, 0xAD, 0xA7, 0x17, 0x9E, 0x84,
      0xF3, 0xB9, 0xCA, 0xC2, 0xFC, 0x63, 0x25, 0x51]
      ## The P-256 group order.
    proc twinOf(env: Envelope): Envelope =
      ## The same envelope with its first signature's `s` replaced by
      ## `n - s`: a second valid signature anyone can derive.
      result = env
      var borrow = 0
      for i in countdown(31, 0):
        var d = int(n[i]) - int(result.signatures[0].value[32 + i]) - borrow
        borrow = (if d < 0: 1 else: 0)
        if d < 0: d += 256
        result.signatures[0].value[32 + i] = byte(d)
    let relId = Digest32(decodeAndVerify(rel).id)
    # A quorum statement, logged by the policy service.
    var verdict = newStatementEnvelope(Statement(kind: skVerdict, subjectKind: sbRelease,
      subject: relId, scope: @["block"]))
    verdict.signEnvelope(policyA)
    verdict.signEnvelope(policyB)
    let twin = twinOf(verdict)
    check twin.signatures[0].value != verdict.signatures[0].value
    check verifiedSigners(twin) == verifiedSigners(verdict)   # it verifies
    check reg.addPolicyStatement(verdict)
    let verdictAt = uint64(reg.log.size - 1)
    # A personal statement, through the spool.
    let yank = decodeEnvelope(statement(skYank, relId, author))
    let firstYank = submit(encodeEnvelope(yank))
    check firstYank.admitted
    let size = reg.log.size
    # Resubmissions and twins, through the policy path and the spool: each
    # gets its existing leaf and appends nothing.
    check not reg.addPolicyStatement(verdict)
    check not reg.addPolicyStatement(twin)
    # Through the spool a quorum statement is refused by kind before
    # admission (the Boundary does not relay policy yet), so it cannot take
    # a leaf there either.
    for env in [verdict, twin]:
      let o = submit(encodeEnvelope(env))
      check not o.admitted and o.refusal == rrForbiddenContent
    for env in [yank, twinOf(yank)]:
      let o = submit(encodeEnvelope(env))
      check o.admitted and o.logIndex == firstYank.logIndex
    check reg.log.size == size
    # The committed list names each once, at its first leaf.
    discard reg.tick()
    let served = decodeKeyLogFile(bytesOf(readFile(cfg.publishDir / "current" / "v1" /
                                                   "policy" / "latest")))
    check served.len == 2
    var positions: seq[uint64]
    for item in served: positions.add item.position
    check verdictAt in positions and firstYank.logIndex in positions
