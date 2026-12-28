## ReproOS-Remix-Protocol-And-Registry M3/M6 verification, refined
## contract: supersession (spec §"Statements"), the blocking predicate
## (§"Blocking", rules 1 and 2), the client's monotonic security state and
## the gate's yank rule (§"Install planning (M6)", gate steps 1 and 5).
##
## Threat-model falsifier 9, and the rule that a yank refuses its own
## release only. Real keys, a real log and real proofs; every statement
## is logged and committed, as the gate requires.

import std/[sequtils, unittest]

import repro_remix
import ../../repro_peer_cache/src/repro_peer_cache/auth as peerAuth

proc d32(seed: byte): Digest32 =
  for i in 0 ..< 32: result[i] = seed xor byte(i)

proc kid(k: PeerKeypair): Digest32 = Digest32(keyIdOf(k))

let logKey = generateKeypair()
let policyA = generateKeypair()
let policyB = generateKeypair()
let policyV1 = d32(0x51)
let policyV2 = d32(0x52)
let trust = TrustConfig(logKeys: @[kid(logKey)],
  policyKeys: @[kid(policyA), kid(policyB)], policyThreshold: 2)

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

proc policy(subjectKind: SubjectKind; subject: Digest32; scope: seq[string];
            supersedes = default(Digest32); issuedUnder = policyV1;
            issuedAt = 0'u64): Envelope =
  result = newStatementEnvelope(Statement(kind: skVerdict, subjectKind: subjectKind,
    subject: subject, scope: scope, policy: issuedUnder, supersedes: supersedes,
    issuedAt: issuedAt))
  result.signEnvelope(policyA)
  result.signEnvelope(policyB)

proc yank(release: Digest32; k: PeerKeypair; supersedes = default(Digest32)): Envelope =
  result = newStatementEnvelope(Statement(kind: skYank, subjectKind: sbRelease,
    subject: release, issuer: kid(k), supersedes: supersedes))
  result.signEnvelope(k)

proc genesis(k: PeerKeypair): Envelope =
  entrySigned(KeyLogEntry(operation: klGenesis, algorithm: saEcdsaP256,
    publicKey: @(k.publicKey), roles: {roleAuthor, roleManage}), @[k])

proc idAt(l: LocalLog; pos: uint64): Digest32 = Digest32(decodeAndVerify(l.records[pos]).id)
proc sid(e: Envelope): Digest32 = statementId(e)

proc decide(l: LocalLog; pos: uint64; t = trust): Decision =
  let s = l.state(t)
  acceptRelease(AcceptanceInput(release: l.logged(pos, s.checkpoint), security: s))

proc plan(l: LocalLog; members: seq[uint64]; ancestors: seq[uint64] = @[];
          src = srcRegistry; memory: SecurityMemory = nil; now = 1000'i64;
          issuedAt = 1000'i64; activeMembers: seq[Digest32] = @[]): PlanResult =
  let cp = l.checkpoint(issuedAt = issuedAt)
  let snap = buildPolicySnapshot(l.evidence(cp), trust, 0)
  planInstall(src, members.mapIt(Candidate(record: l.logged(it, cp))),
              ancestors.mapIt(l.logged(it, cp)), snap, d32(9), now,
              admittedLicenses = @["MIT"], memory = memory,
              activeMembers = activeMembers)

proc reasons(r: PlanResult): seq[RemixRefusal] = r.refusals.mapIt(it.reason)

suite "Remix — supersession and the blocking predicate":

  test "a displaced block stays displaced: S0 (block) <- S1 (block) <- S2 (allow)":
    var l = initLocalLog(logKey)
    let a = generateKeypair()
    discard l.append(genesis(a))
    let r = l.append(release("r", a))
    let id = l.idAt(r)
    let s0 = policy(sbRelease, id, @["block"], issuedAt = 1)
    discard l.append(s0)
    check l.decide(r).reason == rrBlockedByPolicy
    let s1 = policy(sbRelease, id, @["block"], supersedes = sid(s0), issuedAt = 2)
    discard l.append(s1)
    check l.decide(r).reason == rrBlockedByPolicy
    let s2 = policy(sbRelease, id, @[], supersedes = sid(s1), issuedAt = 3)
    discard l.append(s2)
    check l.decide(r).accepted
    let eff = effectiveStatements(l.state(trust))
    check eff.isDisplaced(sid(s0)) and eff.isDisplaced(sid(s1))
    check not eff.isDisplaced(sid(s2))
    # Re-logging the old block, as a log that skips deduplication would,
    # neither moves it nor brings it back.
    discard l.append(s0)
    check l.decide(r).accepted

  test "competing branches are settled by position, never by resurrecting a root":
    var l = initLocalLog(logKey)
    let a = generateKeypair()
    discard l.append(genesis(a))
    let r = l.append(release("r", a))
    let id = l.idAt(r)
    let root = policy(sbRelease, id, @["block"], issuedAt = 1)
    discard l.append(root)
    discard l.append(policy(sbRelease, id, @[], supersedes = sid(root), issuedAt = 2))
    check l.decide(r).accepted
    # A second branch off the same root, logged later: the latest
    # non-displaced statement is in force.
    discard l.append(policy(sbRelease, id, @["block"], supersedes = sid(root), issuedAt = 3))
    check l.decide(r).reason == rrBlockedByPolicy

  test "an unauthorized supersedes is ignored and the block stays":
    var l = initLocalLog(logKey)
    let a = generateKeypair()
    discard l.append(genesis(a))
    let r = l.append(release("r", a))
    let id = l.idAt(r)
    let blk = policy(sbRelease, id, @["block"], issuedAt = 1)
    discard l.append(blk)
    # Under another policy that the trust configuration does not name as
    # the successor: ignored.
    discard l.append(policy(sbRelease, id, @[], supersedes = sid(blk),
                            issuedUnder = policyV2, issuedAt = 2))
    check l.decide(r).reason == rrBlockedByPolicy
    # Named as the successor: it lifts the block.
    var t2 = trust
    t2.policySuccessors = @[(policyV1, policyV2)]
    check l.decide(r, t2).accepted
    # A personal statement never lifts a block, whoever signed it.
    var l2 = initLocalLog(logKey)
    discard l2.append(genesis(a))
    let r2 = l2.append(release("r", a))
    let blk2 = policy(sbRelease, l2.idAt(r2), @["block"])
    discard l2.append(blk2)
    discard l2.append(yank(l2.idAt(r2), a, supersedes = sid(blk2)))
    check l2.decide(r2).reason == rrBlockedByPolicy

  test "a successor logged before its target displaces nothing":
    var l = initLocalLog(logKey)
    let a = generateKeypair()
    discard l.append(genesis(a))
    let r = l.append(release("r", a))
    let id = l.idAt(r)
    # The identity of a block is known before it is logged, so an allow
    # naming it can be logged first. Its edge is invalid: the block that
    # follows stays in force.
    let blk = policy(sbRelease, id, @["block"], issuedAt = 2)
    discard l.append(policy(sbRelease, id, @[], supersedes = sid(blk), issuedAt = 1))
    discard l.append(blk)
    check l.decide(r).reason == rrBlockedByPolicy
    check not effectiveStatements(l.state(trust)).isDisplaced(sid(blk))

  test "a policy block on a key blocks every release it authored, at any position":
    var l = initLocalLog(logKey)
    let a = generateKeypair()
    let b = generateKeypair()
    discard l.append(genesis(a))
    discard l.append(genesis(b))
    let before = l.append(release("before", a))
    discard l.append(policy(sbKey, kid(a), @["block"]))
    let after = l.append(release("after", a))
    let other = l.append(release("other", b))
    check l.decide(before).reason == rrBlockedByPolicy
    check l.decide(after).reason == rrBlockedByPolicy
    check l.decide(other).accepted

  test "a named successor lifts a block without naming it; another policy does not":
    var l = initLocalLog(logKey)
    let a = generateKeypair()
    discard l.append(genesis(a))
    let r = l.append(release("r", a))
    let id = l.idAt(r)
    discard l.append(policy(sbRelease, id, @["block"]))
    discard l.append(policy(sbRelease, id, @[], issuedUnder = d32(77)))
    check l.decide(r).reason == rrBlockedByPolicy
    var named = trust
    named.policySuccessors = @[(policyV1, d32(77))]
    check l.decide(r, named).accepted

  test "a signature by a key the client does not name neither counts nor voids":
    var l = initLocalLog(logKey)
    let a = generateKeypair()
    let stranger = generateKeypair()
    discard l.append(genesis(a))
    let r = l.append(release("r", a))
    let other = l.append(release("other", a))
    # Quorum met, plus a stray signature: the block applies.
    var extra = policy(sbRelease, l.idAt(r), @["block"])
    extra.signEnvelope(stranger)
    discard l.append(extra)
    # One configured key and a stranger: short of quorum, so it does not
    # apply, and it does not make the log unusable either.
    var short = newStatementEnvelope(Statement(kind: skVerdict, subjectKind: sbRelease,
      subject: l.idAt(other), scope: @["block"], policy: policyV1))
    short.signEnvelope(policyA)
    short.signEnvelope(stranger)
    discard l.append(short)
    check l.decide(r).reason == rrBlockedByPolicy
    check l.decide(other).accepted

  test "a checkpoint time no clock can hold is refused, not a crash":
    var l = initLocalLog(logKey)
    let a = generateKeypair()
    discard l.append(genesis(a))
    var st = decodeStatement(l.checkpoint().body)
    st.issuedAt = high(uint64)
    var cp = newStatementEnvelope(st)
    cp.signEnvelope(logKey)
    var reason = "accepted"
    try: discard verifySecurityState(l.evidence(cp), trust)
    except RemixError as e: reason = $e.reason
    check reason == $rrBound

suite "Remix — the gate's monotonic state and yank rule":

  test "a yank by a stolen, later revoked key does not undo its owner's yank":
    var l = initLocalLog(logKey)
    let a = generateKeypair()
    let recovery = generateKeypair()
    let g = entrySigned(KeyLogEntry(operation: klGenesis, algorithm: saEcdsaP256,
      publicKey: @(a.publicKey), roles: {roleAuthor, roleManage}, recoveryKeys: @[kid(recovery)],
      recoveryThreshold: 1), @[a])
    discard l.append(g)
    let r = l.append(release("r", a))
    let first = yank(l.idAt(r), a)
    discard l.append(first)
    let stolenFrom = uint64(l.size)
    discard l.append(yank(l.idAt(r), a, supersedes = sid(first)))
    # Before the revocation the second yank is simply the effective one.
    check l.plan(@[r]).reasons == @[rrYanked]
    discard l.append(entrySigned(KeyLogEntry(principal: kid(a), sequence: 1,
      previous: envelopeIdentity(g), operation: klRevokeKey, target: kid(a),
      compromisedFrom: stolenFrom), @[recovery]))
    # The release predates the window, so only the first yank stops it.
    check l.decide(r).accepted
    check l.plan(@[r]).reasons == @[rrYanked]

  test "a yank by a stolen, later revoked key has no effect":
    var l = initLocalLog(logKey)
    let a = generateKeypair()
    let recovery = generateKeypair()
    let g = entrySigned(KeyLogEntry(operation: klGenesis, algorithm: saEcdsaP256,
      publicKey: @(a.publicKey), roles: {roleAuthor, roleManage}, recoveryKeys: @[kid(recovery)],
      recoveryThreshold: 1), @[a])
    discard l.append(g)
    let r = l.append(release("r", a))
    check l.plan(@[r]).reasons.len == 0
    let stolenFrom = uint64(l.size)
    discard l.append(yank(l.idAt(r), a))
    check l.plan(@[r]).reasons == @[rrYanked]
    discard l.append(entrySigned(KeyLogEntry(principal: kid(a), sequence: 1,
      previous: envelopeIdentity(g), operation: klRevokeKey, target: kid(a),
      compromisedFrom: stolenFrom), @[recovery]))
    check l.plan(@[r]).reasons.len == 0

  test "a yank its named issuer did not sign refuses the log's state":
    var l = initLocalLog(logKey)
    let a = generateKeypair()
    discard l.append(genesis(a))
    let r = l.append(release("r", a))
    let first = yank(l.idAt(r), a)
    discard l.append(first)
    var forged = newStatementEnvelope(Statement(kind: skYank, subjectKind: sbRelease,
      subject: l.idAt(r), issuer: kid(a), supersedes: sid(first)))
    forged.signEnvelope(generateKeypair())
    discard l.append(forged)
    var why = ""
    try: discard l.plan(@[r])
    except RemixError as e: why = $e.reason
    check why == $rrMissingAuthorSignature

  test "a snapshot older than one already verified is stale (falsifier 9)":
    var l = initLocalLog(logKey)
    let a = generateKeypair()
    discard l.append(genesis(a))
    let r = l.append(release("r", a))
    var old = l                                   # the log before the block
    discard l.append(policy(sbRelease, l.idAt(r), @["block"]))
    let memory = newSecurityMemory()
    let current = l.plan(@[r], memory = memory)
    check current.reasons == @[rrBlockedByPolicy]
    # An old bundle or lock carrying a checkpoint from before the block.
    let replay = old.plan(@[r], src = srcBundle, memory = memory)
    check replay.stalePolicy
    check not replay.ok
    # Without the memory (a machine that never saw the block) the old
    # snapshot is accepted: the memory is what refuses it.
    check old.plan(@[r], src = srcBundle).ok

  test "a checkpoint from the future is not yet valid":
    var l = initLocalLog(logKey)
    let a = generateKeypair()
    discard l.append(genesis(a))
    let r = l.append(release("r", a))
    check l.plan(@[r], now = 1000, issuedAt = 1000 + DefaultMaxSkewSeconds + 1).stalePolicy
    let memory = newSecurityMemory(maxSkewSeconds = 60)
    check l.plan(@[r], memory = memory, now = 1000, issuedAt = 1059).ok
    check l.plan(@[r], memory = memory, now = 1000, issuedAt = 1061).stalePolicy

  test "a yank stops new installs of its own release on every path":
    var l = initLocalLog(logKey)
    let a = generateKeypair()
    discard l.append(genesis(a))
    let r = l.append(release("r", a))
    discard l.append(yank(l.idAt(r), a))
    for src in [srcRegistry, srcBundle, srcLock, srcCache, srcCli, srcDesktop,
                srcAgent, srcApi]:
      checkpoint $src
      check l.plan(@[r], src = src).reasons == @[rrYanked]
    # A running installation is left alone.
    check l.plan(@[r], activeMembers = @[l.idAt(r)]).ok

  test "a yank about an ancestor refuses nothing and is reported for acknowledgement":
    var l = initLocalLog(logKey)
    let up = generateKeypair()
    let down = generateKeypair()
    discard l.append(genesis(up))
    discard l.append(genesis(down))
    let parent = l.append(release("parent", up))
    let child = l.append(release("child", down, @[l.idAt(parent)]))
    let y = yank(l.idAt(parent), up)
    discard l.append(y)
    let p = l.plan(@[child], @[parent])
    check p.ok
    check p.ancestorYanks == @[sid(y)]
    check p.plan.ancestorYanks == @[sid(y)]
    # An ancestor that is also a member is refused as a member.
    check rrYanked in l.plan(@[child, parent], @[parent]).reasons

  test "only an author's yank is effective":
    var l = initLocalLog(logKey)
    let a = generateKeypair()
    let stranger = generateKeypair()
    discard l.append(genesis(a))
    discard l.append(genesis(stranger))
    let r = l.append(release("r", a))
    discard l.append(yank(l.idAt(r), stranger))
    check l.plan(@[r]).ok

  test "warnings about members and ancestors are reported with the plan":
    var l = initLocalLog(logKey)
    let a = generateKeypair()
    discard l.append(genesis(a))
    let parent = l.append(release("parent", a))
    let child = l.append(release("child", a, @[l.idAt(parent)]))
    let w1 = policy(sbRelease, l.idAt(parent), @["warn"])
    let w2 = policy(sbRelease, l.idAt(child), @["warn"])
    discard l.append(w1)
    discard l.append(w2)
    let p = l.plan(@[child], @[parent])
    check p.ok
    check sid(w1) in p.warnings and sid(w2) in p.warnings
    check p.plan.warnings.len == 2

  test "a warning stays until its own policy or that policy's successor lifts it":
    let a = generateKeypair()
    var l = initLocalLog(logKey)
    discard l.append(genesis(a))
    let r = l.append(release("r", a))
    let id = l.idAt(r)
    let warning = policy(sbRelease, id, @["warn"], issuedAt = 1)
    discard l.append(warning)
    proc warned(t = trust): seq[Digest32] = effectiveStatements(l.state(t)).warnings(id)
    check warned() == @[sid(warning)]
    # A client that names a second policy as the first one's successor.
    var named = trust
    named.policySuccessors = @[(policyV1, policyV2)]
    # A later verdict under an unrelated policy does not hide it, even one
    # that claims to supersede it. The successor's lifts it either way.
    discard l.append(policy(sbRelease, id, @[], issuedUnder = policyV2, issuedAt = 2))
    check warned() == @[sid(warning)]
    check warned(named).len == 0
    discard l.append(policy(sbRelease, id, @[], supersedes = sid(warning),
                            issuedUnder = policyV2, issuedAt = 3))
    check warned() == @[sid(warning)]
    check l.plan(@[r]).warnings == @[sid(warning)]
    check warned(named).len == 0
    # An unrelated policy's warning stands beside it.
    let other = policy(sbRelease, id, @["warn"], issuedUnder = policyV2, issuedAt = 4)
    discard l.append(other)
    check warned().len == 2 and sid(warning) in warned() and sid(other) in warned()
    # The issuing policy lifts its own, without naming it, and only that.
    discard l.append(policy(sbRelease, id, @[], issuedAt = 5))
    check warned() == @[sid(other)]

  test "a revocation neither warns nor lifts a warning":
    let a = generateKeypair()
    var l = initLocalLog(logKey)
    discard l.append(genesis(a))
    let r = l.append(release("r", a))
    let id = l.idAt(r)
    proc revocation(scope: seq[string]; at: uint64): Envelope =
      result = newStatementEnvelope(Statement(kind: skRevocation, subjectKind: sbRelease,
        subject: id, scope: scope, policy: policyV1, issuedAt: at))
      result.signEnvelope(policyA)
      result.signEnvelope(policyB)
    expect RemixError: discard revocation(@["warn"], 1)
    check stateForStatement(Statement(kind: skVerdict, scope: @["warn"])) == (true, vsWarning)
    let warning = policy(sbRelease, id, @["warn"], issuedAt = 2)
    discard l.append(warning)
    discard l.append(revocation(@[], 3))
    check effectiveStatements(l.state(trust)).warnings(id) == @[sid(warning)]
