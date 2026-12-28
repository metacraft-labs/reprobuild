## ReproOS-Remix-Protocol-And-Registry M6 verification, refined
## contract: the gated → built → authorized plan states, the rollback
## transition and the one-shot switch token (spec §"Install planning
## (M6)").
##
## Threat-model falsifiers 11, 17 and 23. Activation itself is ReproOS's
## and is not run here; what it consumes — the token — is. Real keys, a
## real log, real proofs, and evidence re-fetched against the current
## checkpoint at every authorization, as a client would.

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

let logKey = generateKeypair()
let policyA = generateKeypair()
let policyB = generateKeypair()
let user = generateKeypair()
let trust = TrustConfig(logKeys: @[kid(logKey)],
  policyKeys: @[kid(policyA), kid(policyB)], policyThreshold: 2)
let net = Permission(kind: pkNetworkClient)

proc release(name: string; k: PeerKeypair; parents: seq[Digest32] = @[]): Envelope =
  result = newManifestEnvelope(Manifest(remixName: "u/" & name, version: "1.0.0",
    intent: "Release " & name & ".", license: "MIT",
    targets: @[Target(original: OriginalRef(package: "firefox",
      interfaceFingerprint: d32(1), catalogWorkspace: "reprobuild-packages",
      catalogRemote: "https://github.com/metacraft-labs/reprobuild-packages",
      catalogRevision: "0123456789abcdef0123456789abcdef01234567",
      catalogInterfaceArtifact: d32(2)), constraintKind: ckExactFingerprint)],
    parents: parents, authors: @[kid(k)]))
  result.signEnvelope(k)

proc verdict(id: Digest32; scope: string; policy = default(Digest32)): Envelope =
  result = newStatementEnvelope(Statement(kind: skVerdict, subjectKind: sbRelease,
    subject: id, scope: @[scope], policy: policy))
  result.signEnvelope(policyA)
  result.signEnvelope(policyB)

proc genesis(k: PeerKeypair; recovery: seq[PeerKeypair] = @[]): Envelope =
  var ids: seq[Digest32]
  for r in recovery: ids.add kid(r)
  entrySigned(KeyLogEntry(operation: klGenesis, algorithm: saEcdsaP256,
    publicKey: @(k.publicKey), roles: {roleAuthor, roleManage}, recoveryKeys: ids,
    recoveryThreshold: uint8(ids.len)), @[k])

proc idAt(l: LocalLog; pos: uint64): Digest32 = Digest32(decodeAndVerify(l.records[pos]).id)

type Now = object
  ## The client's view at one moment: a snapshot of the log as it stands
  ## and the evidence re-fetched against it.
  snap: PolicySnapshot
  cp: Envelope

proc state(l: LocalLog; t = trust): SecurityState =
  buildPolicySnapshot(l.evidence(l.checkpoint(issuedAt = 1000)), t, 0).security

proc at(generation: Digest32; revision = 1'u64): ActiveState =
  ActiveState(generation: generation, revision: revision)

const deferred = @[ccSymbol, ccFileOwnership, ccService, ccPort]

proc now(l: LocalLog): Now =
  let cp = l.checkpoint(issuedAt = 1000)
  Now(snap: buildPolicySnapshot(l.evidence(cp), trust, 0), cp: cp)

proc cands(l: LocalLog; n: Now; members: seq[uint64]): seq[Candidate] =
  members.mapIt(Candidate(record: l.logged(it, n.cp)))

proc gate(l: LocalLog; members: seq[uint64]; base = default(Digest32);
          ancestors: seq[uint64] = @[]): InstallPlan =
  let n = l.now
  let r = planInstall(srcRegistry, l.cands(n, members), ancestors.mapIt(l.logged(it, n.cp)),
    n.snap, base, 1000, grantedPermissions = @[net], admittedLicenses = @["MIT"])
  doAssert r.ok, $r.refusals
  r.plan

proc build(p: InstallPlan; generation: byte; delta = @[net]): BuiltPlan =
  recordBuild(p, BuildRecord(lock: p.lockId, generation: d32(generation),
    artifacts: @[d32(generation + 1)], testsPassed: true, effectiveDelta: delta,
    deferredPassed: deferred))

proc authorizeNow(l: LocalLog; b: BuiltPlan; a: Approval; members: seq[uint64];
                  active: Digest32; ancestors: seq[uint64] = @[];
                  held = @[net]; memory = newSecurityMemory();
                  activeLock: seq[byte] = @[]): AuthResult =
  let n = l.now
  authorize(b, a, @[kid(user)], l.cands(n, members), ancestors.mapIt(l.logged(it, n.cp)),
            n.snap, memory, 1000, at(active), held,
            activeLock = activeLock)

proc reasons(r: AuthResult): seq[RemixRefusal] = r.refusals.mapIt(it.reason)

suite "Remix M6 — built and authorized states":

  test "a plan gated before a block is not activated after it (falsifier 11)":
    var l = initLocalLog(logKey)
    let a = generateKeypair()
    discard l.append(genesis(a))
    let r = l.append(release("r", a))
    let built = l.gate(@[r]).build(1)
    let approval = built.approve(user, @[net], @[])
    # Authorized under the state as it was: a token.
    let ok = l.authorizeNow(built, approval, @[r], default(Digest32))
    check ok.ok
    # A block arrives during the build. The same approval, the same built
    # plan: re-authorization under the current state refuses.
    var later = l
    discard later.append(verdict(l.idAt(r), "block"))
    let blocked = later.authorizeNow(built, approval, @[r], default(Digest32))
    check not blocked.ok
    check blocked.reasons == @[rrBlockedByPolicy]
    # And the token issued before the block cannot be spent under the new
    # state.
    check refusal(proc () = discard ok.token.consume(at(default(Digest32)),
      later.state, @[net], newSecurityMemory())) == $rrForbiddenContent

  test "the switch token is one-shot and bound to the base it validated":
    var l = initLocalLog(logKey)
    let a = generateKeypair()
    discard l.append(genesis(a))
    let r = l.append(release("r", a))
    let built = l.gate(@[r]).build(1)
    let res = l.authorizeNow(built, built.approve(user, @[net], @[]), @[r], default(Digest32))
    check res.ok
    let zero = default(Digest32)
    let refused = $rrForbiddenContent
    let fresh = newSecurityMemory()
    check refusal(proc () = discard res.token.consume(at(d32(77)), l.state, @[net], fresh)) == refused
    # The same generation reached again by a later switch is another state.
    check refusal(proc () = discard res.token.consume(at(zero, 3), l.state, @[net], fresh)) == refused
    # A grant withdrawn, or a trust configuration changed, since validation.
    check refusal(proc () = discard res.token.consume(at(zero), l.state, @[], fresh)) == refused
    var other = trust
    other.policyThreshold = 1
    check refusal(proc () = discard res.token.consume(at(zero), l.state(other), @[net], fresh)) == refused
    check refusal(proc () = discard res.token.consume(at(zero), SecurityState(), @[net], fresh)) == refused
    # A caller that passes the old state although the machine knows more.
    var newer = l
    discard newer.append(verdict(l.idAt(r), "block"))
    let knows = newSecurityMemory()
    knows.remember(newer.state)
    check refusal(proc () = discard res.token.consume(at(zero), l.state, @[net], knows)) == refused
    check refusal(proc () = discard res.token.consume(at(zero), l.state, @[net], nil)) == refused
    # None of the refusals spent it. It names the lock and the build.
    let target = res.token.consume(at(zero), l.state, @[net], fresh)
    check target.lock == built.plan.lockId
    check target.buildRecord == buildRecordId(built.record)
    check refusal(proc () = discard res.token.consume(at(zero), l.state, @[net], fresh)) == refused

  test "the built state refuses a failed build, another lock or an unproposed capability":
    var l = initLocalLog(logKey)
    let a = generateKeypair()
    discard l.append(genesis(a))
    let r = l.append(release("r", a))
    let p = l.gate(@[r])
    check refusal(proc () = discard recordBuild(p, BuildRecord(lock: d32(5),
      testsPassed: true))) == $rrForbiddenContent
    check refusal(proc () = discard recordBuild(p, BuildRecord(lock: p.lockId,
      testsPassed: false))) == $rrForbiddenContent
    check refusal(proc () = discard p.build(1, @[net, Permission(kind: pkKernelModule)])) ==
      $rrForbiddenContent
    # Each conflict class deferred to the built graph must have passed.
    for i in 0 ..< deferred.len:
      var some = deferred
      some.delete(i)
      check refusal(proc () = discard recordBuild(p, BuildRecord(lock: p.lockId,
        testsPassed: true, deferredPassed: some))) == $rrForbiddenContent
    var nilPlan: InstallPlan
    check refusal(proc () = discard recordBuild(nilPlan, BuildRecord())) == $rrForbiddenContent

  test "an approval binds one built plan, by one configured approver":
    var l = initLocalLog(logKey)
    let a = generateKeypair()
    discard l.append(genesis(a))
    let r = l.append(release("r", a))
    let p = l.gate(@[r])
    let b1 = p.build(1)
    let b2 = p.build(2)                     # another build of the same lock
    let a1 = b1.approve(user, @[net], @[])
    check not l.authorizeNow(b2, a1, @[r], default(Digest32)).ok
    let stranger = generateKeypair()
    check not l.authorizeNow(b1, b1.approve(stranger, @[net], @[]), @[r], default(Digest32)).ok
    var tampered = a1
    tampered.grants = @[net, Permission(kind: pkSetuid)]
    check not l.authorizeNow(b1, tampered, @[r], default(Digest32)).ok
    # Re-pointing a valid approval at another built plan breaks its
    # signature, which nothing else would catch.
    var moved = a1
    moved.plan = b2.builtPlanDigest
    check not l.authorizeNow(b2, moved, @[r], default(Digest32)).ok
    check l.authorizeNow(b1, a1, @[r], default(Digest32)).ok

  test "a warning that arrived after approval must be acknowledged before the switch":
    var l = initLocalLog(logKey)
    let a = generateKeypair()
    discard l.append(genesis(a))
    let r = l.append(release("r", a))
    let built = l.gate(@[r]).build(1)
    let approval = built.approve(user, @[net], @[])
    let w = verdict(l.idAt(r), "warn")
    discard l.append(w)
    let res = l.authorizeNow(built, approval, @[r], default(Digest32))
    check not res.ok
    check res.unacknowledged == @[statementId(w)]
    check l.authorizeNow(built, built.approve(user, @[net], @[statementId(w)]),
                         @[r], default(Digest32)).ok

  test "two policies' warnings are each acknowledged":
    var l = initLocalLog(logKey)
    let a = generateKeypair()
    discard l.append(genesis(a))
    let r = l.append(release("r", a))
    let first = verdict(l.idAt(r), "warn", d32(0x51))
    let second = verdict(l.idAt(r), "warn", d32(0x52))
    discard l.append(first)
    discard l.append(second)
    let built = l.gate(@[r]).build(1)
    let one = l.authorizeNow(built, built.approve(user, @[net], @[statementId(second)]),
                             @[r], default(Digest32))
    check not one.ok
    check one.unacknowledged == @[statementId(first)]
    check l.authorizeNow(built,
      built.approve(user, @[net], @[statementId(first), statementId(second)]),
      @[r], default(Digest32)).ok

  test "a new installation acknowledges each yank about an ancestor":
    var l = initLocalLog(logKey)
    let up = generateKeypair()
    let down = generateKeypair()
    discard l.append(genesis(up))
    discard l.append(genesis(down))
    let parent = l.append(release("parent", up))
    let child = l.append(release("child", down, @[l.idAt(parent)]))
    var y = newStatementEnvelope(Statement(kind: skYank, subjectKind: sbRelease,
      subject: l.idAt(parent), issuer: kid(up)))
    y.signEnvelope(up)
    discard l.append(y)
    let built = l.gate(@[child], ancestors = @[parent]).build(1)
    let bare = l.authorizeNow(built, built.approve(user, @[net], @[]), @[child],
                              default(Digest32), @[parent])
    check bare.unacknowledged == @[statementId(y)]
    check l.authorizeNow(built, built.approve(user, @[net], @[statementId(y)]), @[child],
                         default(Digest32), @[parent]).ok

  test "a changed base or a withdrawn grant refuses authorization":
    var l = initLocalLog(logKey)
    let a = generateKeypair()
    discard l.append(genesis(a))
    let r = l.append(release("r", a))
    let built = l.gate(@[r]).build(1)
    let approval = built.approve(user, @[net], @[])
    check not l.authorizeNow(built, approval, @[r], d32(42)).ok
    check not l.authorizeNow(built, approval, @[r], default(Digest32), held = @[]).ok

  test "a capability the build needs but the approval does not grant refuses":
    var l = initLocalLog(logKey)
    let a = generateKeypair()
    discard l.append(genesis(a))
    let r = l.append(release("r", a))
    let built = l.gate(@[r]).build(1)
    check l.authorizeNow(built, built.approve(user, @[], @[]), @[r],
                         default(Digest32)).reasons == @[rrForbiddenContent]
    # A build that needs nothing is authorized without a grant.
    let quiet = l.gate(@[r]).build(2, delta = @[])
    check l.authorizeNow(quiet, quiet.approve(user, @[], @[]), @[r], default(Digest32),
                         held = @[]).ok

  test "authorization needs the monotonic state and obeys it":
    var l = initLocalLog(logKey)
    let a = generateKeypair()
    discard l.append(genesis(a))
    let r = l.append(release("r", a))
    let built = l.gate(@[r]).build(1)
    let approval = built.approve(user, @[net], @[])
    check refusal(proc () = discard l.authorizeNow(built, approval, @[r],
      default(Digest32), memory = nil)) == $rrForbiddenContent
    var later = l
    discard later.append(verdict(l.idAt(r), "block"))
    let memory = newSecurityMemory()
    memory.remember(later.state)
    check l.authorizeNow(built, approval, @[r], default(Digest32),
                         memory = memory).reasons == @[rrBlockedByPolicy]
    # Two states signed at one size: the second is refused.
    var fork = l
    discard fork.append(verdict(l.idAt(r), "warn"))
    check fork.size == later.size
    check fork.authorizeNow(built, approval, @[r], default(Digest32),
                            memory = memory).reasons == @[rrBlockedByPolicy]

  test "a yanked release that is already installed does not stop other installs":
    var l = initLocalLog(logKey)
    let a = generateKeypair()
    discard l.append(genesis(a))
    let y = l.append(release("installed", a))
    let lock = l.gate(@[y]).lockBytes
    let active = Digest32(envelopeIdentity(decodeEnvelope(lock)))
    let x = l.append(release("new", a))
    let built = l.gate(@[y, x], base = active).build(1)
    let approval = built.approve(user, @[net], @[])
    var withdrawn = newStatementEnvelope(Statement(kind: skYank, subjectKind: sbRelease,
      subject: l.idAt(y), issuer: kid(a)))
    withdrawn.signEnvelope(a)
    discard l.append(withdrawn)
    check l.authorizeNow(built, approval, @[y, x], active, activeLock = lock).ok
    # Only the active generation's own lock says what is installed.
    check l.authorizeNow(built, approval, @[y, x], active).reasons == @[rrYanked]
    check not l.authorizeNow(built, approval, @[y, x], active,
                             activeLock = built.plan.lockBytes).ok

  test "a resolution author blocked or revoked after planning refuses the switch":
    let resolver = generateKeypair()
    var l = initLocalLog(logKey)
    var ids: seq[Digest32]
    var at2: seq[uint64]
    let recovery = generateKeypair()
    let g = genesis(resolver, @[recovery])
    discard l.append(g)
    for i, name in ["left", "right"]:
      let k = generateKeypair()
      discard l.append(genesis(k))
      var m = decodeManifest(release(name, k).body)
      m.targets[0].original.interfaceFingerprint = d32(byte(10 + i))
      var env = newManifestEnvelope(m)
      env.signEnvelope(k)
      at2.add l.append(env)
      ids.add l.idAt(at2[^1])
    var ms = ids
    if $ReleaseId(ms[1]) < $ReleaseId(ms[0]): swap(ms[0], ms[1])
    let resolutions = @[Resolution(class: ccPackageVersion, members: ms, subject: "firefox",
      kind: rsSelectMember, selected: ids[0], author: kid(resolver))]
    proc none(id: Digest32): (bool, seq[byte]) = (false, newSeq[byte]())
    let comp = compose(ComposeInputs(
      members: at2.mapIt(MemberSpec(release: decodeAndVerify(l.records[it]))),
      resolutions: resolutions, blobs: none,
      parents: proc (id: ReleaseId): (bool, seq[Digest32]) = (true, newSeq[Digest32]()),
      isBlocked: proc (id: Digest32): bool = false,
      grantedPermissions: @[net], admittedLicenses: @["MIT"]))
    check comp.status == csReady
    var record = comp.envelope
    record.signEnvelope(resolver)
    let pos = l.append(record)
    let n = l.now
    let planned = planInstall(srcRegistry, l.cands(n, at2), @[], n.snap, default(Digest32),
      1000, resolutions = resolutions, grantedPermissions = @[net],
      admittedLicenses = @["MIT"], signedComposition = l.logged(pos, n.cp))
    check planned.ok
    let built = planned.plan.build(1)
    let approval = built.approve(user, @[net], @[])
    proc forward(l: LocalLog; carried = true): AuthResult =
      let n = l.now
      authorize(built, approval, @[kid(user)], l.cands(n, at2), @[], n.snap,
        newSecurityMemory(), 1000, at(default(Digest32)), @[net],
        signedComposition = (if carried: l.logged(pos, n.cp) else: LoggedRecord()))
    proc back(l: LocalLog; carried = true): AuthResult =
      let n = l.now
      authorizeRollback(generationOf(built, approval, 1), @[kid(user)], l.cands(n, at2),
        @[], n.snap, newSecurityMemory(), 1000, d32(8), at(d32(8)), 0, @[net],
        signedComposition = (if carried: l.logged(pos, n.cp) else: LoggedRecord()))
    check l.forward.ok
    check l.back.ok
    check l.forward(carried = false).reasons == @[rrMissingAuthorSignature]
    check l.back(carried = false).reasons == @[rrMissingAuthorSignature]
    # A local key's record is stored with the generation and is enough.
    var local = trust
    local.localResolutionKeys = @[kid(resolver)]
    let kept = generationOf(built, approval, 1, l.logged(pos, n.cp))
    let mine = buildPolicySnapshot(l.evidence(n.cp), local, 0)
    check authorizeRollback(kept, @[kid(user)], l.cands(n, at2), @[], mine,
      newSecurityMemory(), 1000, d32(8), at(d32(8)), 0, @[net]).ok
    var blocked = l
    var blk = newStatementEnvelope(Statement(kind: skVerdict, subjectKind: sbKey,
      subject: kid(resolver), scope: @["block"]))
    blk.signEnvelope(policyA)
    blk.signEnvelope(policyB)
    discard blocked.append(blk)
    check blocked.forward.reasons == @[rrBlockedByPolicy]
    check blocked.back.reasons == @[rrBlockedByPolicy]
    var revoked = l
    discard revoked.append(entrySigned(KeyLogEntry(principal: kid(resolver), sequence: 1,
      previous: envelopeIdentity(g), operation: klRevokeKey, target: kid(resolver),
      compromisedFrom: pos), @[recovery]))
    check revoked.forward.reasons == @[rrRevokedKey]
    check revoked.back.reasons == @[rrRevokedKey]

  test "different build records and grants never share an identity":
    # Each pair would hash alike if a list or a scope did not state its
    # full length.
    proc fill(n: int): string =
      for i in 0 ..< n: result.add 'x'
    let k2 = $char(ord(pkSetuid))
    let a = BuildRecord(effectiveDelta: @[
      Permission(kind: pkNetworkClient, scope: k2 & "\0\0" & fill(65533)),
      Permission(kind: pkSetuid)])
    let b = BuildRecord(effectiveDelta: @[Permission(kind: pkNetworkClient),
      Permission(kind: pkSetuid, scope: fill(65533) & k2 & "\0\0")])
    check a.buildRecordId != b.buildRecordId
    # A grant cannot be read as an acknowledgement: without the counts,
    # these two approvals would sign the same bytes.
    var l = initLocalLog(logKey)
    let author = generateKeypair()
    discard l.append(genesis(author))
    let r = l.append(release("r", author))
    let built = l.gate(@[r]).build(1)
    var warning: Digest32
    warning[0] = byte(ord(pkNetworkClient))
    warning[1] = 27
    for i in 5 ..< 32: warning[i] = byte(ord('x'))
    var moved = built.approve(user,
      @[Permission(kind: pkNetworkClient, scope: fill(27))], @[])
    check verifyApproval(moved, @[kid(user)])
    moved.grants = @[]
    moved.acknowledged = @[warning]
    check not verifyApproval(moved, @[kid(user)])

suite "Remix M6 — the rollback transition":

  proc installed(l: LocalLog; members: seq[uint64]; base: Digest32; index: uint64;
                 gen: byte): Generation =
    let built = l.gate(members, base).build(gen)
    generationOf(built, built.approve(user, @[net], @[]), index)

  proc rollback(l: LocalLog; target: Generation; members: seq[uint64];
                expected, active: Digest32; floor = 0'u64;
                acks: seq[SupplementalAck] = @[]): AuthResult =
    let n = l.now
    authorizeRollback(target, @[kid(user)], l.cands(n, members), @[], n.snap,
                      newSecurityMemory(), 1000, expected, at(active), floor, @[net], acks)

  test "rollback skips the forward base check but not the current state (falsifier 17)":
    var l = initLocalLog(logKey)
    let a = generateKeypair()
    discard l.append(genesis(a))
    let r1 = l.append(release("one", a))
    let r2 = l.append(release("two", a))
    let g0 = d32(100)
    let g1 = l.installed(@[r1], g0, 1, 1)           # built from G0
    let g2 = l.installed(@[r2], g1.record.lock, 2, 2)
    # Rolling G2 back to G1: G1's base is G0, which is not active. Allowed.
    let back = l.rollback(g1, @[r1], g2.record.lock, g2.record.lock)
    check back.ok
    check back.token.consume(at(g2.record.lock), l.state, @[net],
      newSecurityMemory()).lock == g1.record.lock
    # The same rollback once G1's release is blocked: refused.
    var later = l
    discard later.append(verdict(l.idAt(r1), "block"))
    check later.rollback(g1, @[r1], g2.record.lock, g2.record.lock).reasons ==
      @[rrBlockedByPolicy]

  test "rollback checks the generation it leaves and the rollback floor":
    var l = initLocalLog(logKey)
    let a = generateKeypair()
    discard l.append(genesis(a))
    let r1 = l.append(release("one", a))
    let g1 = l.installed(@[r1], d32(100), 1, 1)
    check not l.rollback(g1, @[r1], d32(7), d32(8)).ok
    check not l.rollback(g1, @[r1], d32(8), d32(8), floor = 2).ok
    check l.rollback(g1, @[r1], d32(8), d32(8), floor = 1).ok

  test "a target that was never built and approved is not a rollback target":
    var l = initLocalLog(logKey)
    let a = generateKeypair()
    discard l.append(genesis(a))
    let r1 = l.append(release("one", a))
    let good = l.installed(@[r1], d32(100), 1, 1)
    check l.rollback(good, @[r1], d32(8), d32(8)).ok
    # Assembled by hand around a real lock, with no approval at all.
    var bare = good
    bare.approval = Approval()
    check l.rollback(bare, @[r1], d32(8), d32(8)).reasons == @[rrMissingAuthorSignature]
    # A real approval moved to another build record of the same lock.
    var swapped = good
    swapped.record.effectiveDelta.add Permission(kind: pkSetuid)
    check l.rollback(swapped, @[r1], d32(8), d32(8)).reasons == @[rrMissingAuthorSignature]
    # Approved by a key this machine does not name.
    var foreign = good
    let stranger = generateKeypair()
    foreign.approval = l.gate(@[r1], d32(100)).build(1).approve(stranger, @[net], @[])
    check l.rollback(foreign, @[r1], d32(8), d32(8)).reasons == @[rrMissingAuthorSignature]
    # Without its composition record nobody can tell whose resolutions it has.
    var wrong = good
    wrong.compositionBytes = encodeEnvelope(l.gate(@[r1], d32(101)).composition.envelope)
    check l.rollback(wrong, @[r1], d32(8), d32(8)).reasons == @[rrForbiddenContent]
    # Its record altered to say the tests failed: no longer what was approved.
    var failed = good
    failed.record.testsPassed = false
    check l.rollback(failed, @[r1], d32(8), d32(8)).reasons == @[rrMissingAuthorSignature]
    # A grant withdrawn since it was installed.
    let n = l.now
    check not authorizeRollback(good, @[kid(user)], l.cands(n, @[r1]), @[], n.snap,
      newSecurityMemory(), 1000, d32(8), at(d32(8)), 0, @[]).ok
    # A measured capability the approval did not grant.
    let short = l.gate(@[r1], d32(100)).build(1)
    check l.rollback(generationOf(short, short.approve(user, @[], @[]), 1), @[r1],
                     d32(8), d32(8)).reasons == @[rrForbiddenContent]
    var opaque = good
    opaque.compositionBytes = @[]
    check l.rollback(opaque, @[r1], d32(8), d32(8)).reasons == @[rrIncompleteEvidence]

  test "a warning newer than the target needs an acknowledgement signed for it":
    var l = initLocalLog(logKey)
    let a = generateKeypair()
    discard l.append(genesis(a))
    let r1 = l.append(release("one", a))
    let g1 = l.installed(@[r1], d32(100), 1, 1)
    let g2 = l.installed(@[r1], d32(100), 2, 2)
    let w = verdict(l.idAt(r1), "warn")
    discard l.append(w)
    check l.rollback(g1, @[r1], d32(8), d32(8)).unacknowledged == @[statementId(w)]
    let ack = g1.acknowledge(user, @[statementId(w)])
    check l.rollback(g1, @[r1], d32(8), d32(8), acks = @[ack]).ok
    # Not for another target, not by another key, not altered.
    check not l.rollback(g2, @[r1], d32(8), d32(8), acks = @[ack]).ok
    check not l.rollback(g1, @[r1], d32(8), d32(8),
      acks = @[g1.acknowledge(generateKeypair(), @[statementId(w)])]).ok
    var altered = g1.acknowledge(user, @[])
    altered.acknowledged = @[statementId(w)]
    check not l.rollback(g1, @[r1], d32(8), d32(8), acks = @[altered]).ok

  test "a yank does not refuse rollback to a generation that contains the release":
    var l = initLocalLog(logKey)
    let a = generateKeypair()
    discard l.append(genesis(a))
    let r1 = l.append(release("one", a))
    let g1 = l.installed(@[r1], d32(100), 1, 1)
    var y = newStatementEnvelope(Statement(kind: skYank, subjectKind: sbRelease,
      subject: l.idAt(r1), issuer: kid(a)))
    y.signEnvelope(a)
    discard l.append(y)
    check l.rollback(g1, @[r1], d32(8), d32(8)).ok

  test "a target whose author key was voided through recovery is refused (falsifier 23)":
    var l = initLocalLog(logKey)
    let owner = generateKeypair()
    let r = generateKeypair()
    let x = generateKeypair()                 # added by the stolen owner key
    discard l.append(genesis(owner, @[r]))
    let stolenFrom = uint64(l.size)
    let g = decodeEnvelope(l.records[0])
    let addX = entrySigned(KeyLogEntry(principal: kid(owner), sequence: 1,
      previous: envelopeIdentity(g), operation: klAddKey, algorithm: saEcdsaP256,
      publicKey: @(x.publicKey), roles: {roleAuthor}), @[owner, x])
    discard l.append(addX)
    let rx = l.append(release("by-x", x))
    let gx = l.installed(@[rx], d32(100), 1, 1)
    check l.rollback(gx, @[rx], d32(8), d32(8)).ok
    # Recovery revokes the owner key from before the addition: the
    # add-key is void, X never held a key, and nothing names that with a
    # block. The rollback is still refused, by acceptance.
    discard l.append(entrySigned(KeyLogEntry(principal: kid(owner), sequence: 2,
      previous: envelopeIdentity(addX), operation: klRevokeKey, target: kid(owner),
      compromisedFrom: stolenFrom), @[r]))
    let res = l.rollback(gx, @[rx], d32(8), d32(8))
    check not res.ok
    check res.reasons.len == 1
    check res.reasons[0] in [rrInactiveKey, rrMissingAuthorSignature]
