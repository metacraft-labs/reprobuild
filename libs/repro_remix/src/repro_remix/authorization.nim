## The built and authorized plan states, rollback and the switch token
## (spec §"Install planning (M6)": "Three states, not one", "One
## target-authorization check", "Rollback is its own transition", "The
## switch is a transaction").
##
## A gated plan authorizes showing it and building it, nothing more. The
## build writes a content-addressed build record; `recordBuild` is the
## only way to a `BuiltPlan`, and refuses a build whose measured
## capability delta exceeds what the request proposed. An approval is a
## signature over one built plan's digest. `authorize` re-gates the lock
## under the client's *current* security state immediately before the
## switch, so a block that arrived during the build is caught there, and
## returns a one-shot `SwitchToken`; so does `authorizeRollback`, which
## checks the target under the same current state without the forward
## base check. Neither trusts what it is handed: a rollback target is
## authorized by the approval signed for exactly its lock and build
## record, so a target assembled by hand is refused. Activation itself (the generation switch) is ReproOS's;
## what it consumes is the token.

import std/algorithm

import ./types
import ./identity
import ./codec
import ./verify
import ./security
import ./install
import ./composition
import ../../../repro_peer_cache/src/repro_peer_cache/auth as peerAuth

const
  BuildRecordContext = "reproos.remix.build-record.v1"
  BuiltPlanContext = "reproos.remix.built-plan.v1"
  ApprovalContext = "reproos.remix.approval.v1"
  SupplementalAckContext = "reproos.remix.supplemental-ack.v1"

type
  BuildRecord* = object
    ## What the built state measured. The lock never changes; this record
    ## is written beside it.
    lock*: Digest32
    generation*: Digest32
      ## The identity of the generation the build produced.
    artifacts*: seq[Digest32]
    testsPassed*: bool
    effectiveDelta*: seq[Permission]
      ## Capabilities measured on the built graph.
    deferredPassed*: seq[ConflictClass]
      ## The conflict classes composition defers to the built graph that
      ## were checked there and found clear.

  BuiltPlan* = ref object
    ## Only `recordBuild` constructs one.
    plan: InstallPlan
    record: BuildRecord
    recordId: Digest32

  Approval* = object
    ## An approval record: the approver's signature over exactly one built
    ## plan, the grants it issues and the warnings, ancestor yanks and
    ## one-way migrations it acknowledges.
    plan*: Digest32
    approver*: Digest32
    publicKey*: seq[byte]
    grants*: seq[Permission]
    acknowledged*: seq[Digest32]
    signature*: seq[byte]

  SupplementalAck* = object
    ## A signed acknowledgement of warnings that arrived after `target`
    ## (the digest of a lock and build record) was approved.
    target*: Digest32
    approver*: Digest32
    publicKey*: seq[byte]
    acknowledged*: seq[Digest32]
    signature*: seq[byte]

  Generation* = object
    ## An installed generation: a rollback or fallback target, as read from
    ## the machine's own records. `authorizeRollback` verifies all of it
    ## but `index`, which the activation service keeps.
    lockBytes*: seq[byte]
    compositionBytes*: seq[byte]
      ## The composition record the lock names.
    record*: BuildRecord
    approval*: Approval
    index*: uint64
      ## Installation order; the rollback floor is an index.

  ActiveState* = object
    ## The generation now active.
    generation*: Digest32
    revision*: uint64
      ## Grows with every switch and never repeats, so that leaving a
      ## generation and returning to it is noticed.

  SwitchTarget* = object
    ## Exactly what a consumed token permits switching to.
    lock*: Digest32
    buildRecord*: Digest32

  SwitchToken* = ref object
    ## One-shot. Consumed by the switch, which refuses it when anything it
    ## was issued against has changed.
    used: bool
    target: SwitchTarget
    leaving: ActiveState
    checkpoint: Digest32
      ## The security state it was validated under.
    trust: Digest32
    grants: seq[Permission]

  AuthResult* = object
    ok*: bool
    token*: SwitchToken
    refusals*: seq[GateRefusal]
    unacknowledged*: seq[Digest32]
      ## Warnings or ancestor yanks the approval does not acknowledge.

proc countBytes(n: int): seq[byte] =
  ## Lists are concatenated in what is hashed and signed, so each states
  ## its length.
  for i in 0 ..< 4: result.add byte((uint32(n) shr (8 * i)) and 0xff)

proc permBytes(ps: seq[Permission]): seq[byte] =
  var sorted = ps
  sorted.sort(proc (a, b: Permission): int =
    let c = cmp(ord(a.kind), ord(b.kind))
    if c != 0: c else: cmp(a.scope, b.scope))
  result.add countBytes(sorted.len)
  for p in sorted:
    result.add byte(ord(p.kind))
    result.add countBytes(p.scope.len)
    for c in p.scope: result.add byte(ord(c))

proc digestList(ds: seq[Digest32]): seq[byte] =
  var sorted = ds
  sorted.sort(proc (a, b: Digest32): int =
    for i in 0 ..< 32:
      if a[i] != b[i]: return cmp(a[i], b[i])
    0)
  result.add countBytes(sorted.len)
  for d in sorted: result.add d

proc classBytes(cs: seq[ConflictClass]): seq[byte] =
  var sorted = cs
  sorted.sort()
  result.add countBytes(sorted.len)
  for c in sorted: result.add byte(ord(c))

proc buildRecordId*(r: BuildRecord): Digest32 =
  domainDigest(BuildRecordContext, @(r.lock), @(r.generation), digestList(r.artifacts),
               @[byte(ord(r.testsPassed))], permBytes(r.effectiveDelta),
               classBytes(r.deferredPassed))

proc covered(needed, held: seq[Permission]): seq[Permission] =
  ## The members of `needed` that `held` does not contain.
  for p in needed:
    if p notin held: result.add p

proc recordBuild*(plan: InstallPlan; record: BuildRecord): BuiltPlan =
  ## The gated → built transition.
  plan.requireGated()
  if record.lock != plan.lockId:
    refuse(rrForbiddenContent, "the build record is for another lock")
  if not record.testsPassed:
    refuse(rrForbiddenContent, "the build's tests did not pass")
  for c in plan.composition.deferredChecks:
    if c notin record.deferredPassed:
      refuse(rrForbiddenContent, "the built graph did not pass the " & $c & " check")
  let excess = covered(record.effectiveDelta, plan.proposedGrants)
  if excess.len > 0:
    refuse(rrForbiddenContent, "the measured capability delta exceeds the proposed grant: " & $excess)
  BuiltPlan(plan: plan, record: record, recordId: buildRecordId(record))

proc plan*(b: BuiltPlan): InstallPlan = b.plan
proc record*(b: BuiltPlan): BuildRecord = b.record

proc builtPlanDigest*(lockId, recordId: Digest32): Digest32 =
  domainDigest(BuiltPlanContext, @lockId, @recordId)

proc builtPlanDigest*(b: BuiltPlan): Digest32 = builtPlanDigest(b.plan.lockId, b.recordId)

proc approvalMessage(a: Approval): Digest32 =
  domainDigest(ApprovalContext, @(a.plan), @(a.approver), permBytes(a.grants),
               digestList(a.acknowledged))

proc approve*(b: BuiltPlan; kp: PeerKeypair; grants: seq[Permission];
              acknowledged: seq[Digest32]): Approval =
  result = Approval(plan: b.builtPlanDigest, approver: Digest32(keyIdOf(kp)),
    publicKey: @(kp.publicKey), grants: grants, acknowledged: acknowledged)
  result.signature = @(peerAuth.signMessage(kp, approvalMessage(result)))

proc signedBy(approver: Digest32; publicKey, signature: seq[byte]; message: Digest32;
              approverKeys: seq[Digest32]): bool =
  if approver notin approverKeys: return false
  if publicKey.len != 65 or signature.len != 64: return false
  if Digest32(keyId(saEcdsaP256, publicKey)) != approver: return false
  var pk: PublicKeyBytes
  var sv: SignatureBytes
  for i in 0 ..< pk.len: pk[i] = publicKey[i]
  for i in 0 ..< sv.len: sv[i] = signature[i]
  peerAuth.verifySignature(pk, message, sv)

proc verifyApproval*(a: Approval; approverKeys: seq[Digest32]): bool =
  signedBy(a.approver, a.publicKey, a.signature, approvalMessage(a), approverKeys)

proc ackMessage(a: SupplementalAck): Digest32 =
  domainDigest(SupplementalAckContext, @(a.target), @(a.approver), digestList(a.acknowledged))

proc acknowledge*(target: Generation; kp: PeerKeypair;
                  acknowledged: seq[Digest32]): SupplementalAck =
  ## Acknowledge, for exactly this target, warnings its approval predates.
  result = SupplementalAck(
    target: builtPlanDigest(target.record.lock, buildRecordId(target.record)),
    approver: Digest32(keyIdOf(kp)), publicKey: @(kp.publicKey), acknowledged: acknowledged)
  result.signature = @(peerAuth.signMessage(kp, ackMessage(result)))

proc verifyAck*(a: SupplementalAck; approverKeys: seq[Digest32]): bool =
  signedBy(a.approver, a.publicKey, a.signature, ackMessage(a), approverKeys)

proc generationOf*(b: BuiltPlan; approval: Approval; index: uint64;
                   signedComposition: LoggedRecord = LoggedRecord()): Generation =
  ## What the activation service stores once `b` has been switched to.
  ## With resolutions, pass their authors' signed record: it is the same
  ## composition, and rolling back needs the signatures.
  Generation(lockBytes: b.plan.lockBytes,
    compositionBytes: (if signedComposition.envelopeBytes.len > 0: signedComposition.envelopeBytes
                       else: encodeEnvelope(b.plan.composition.envelope)),
    record: b.record, approval: approval, index: index)

proc sortedIds(cs: seq[Candidate]): seq[Digest32] =
  for c in cs: result.add Digest32(decodeAndVerify(c.record.envelopeBytes).id)
  result.sort(proc (a, b: Digest32): int =
    for i in 0 ..< 32:
      if a[i] != b[i]: return cmp(a[i], b[i])
    0)

proc targetCheck(source: InstallSource; lockBytes: seq[byte];
                 resolutionAuthors: seq[Digest32]; signedComposition: LoggedRecord;
                 candidates: seq[Candidate]; ancestors: seq[LoggedRecord];
                 snap: PolicySnapshot; memory: SecurityMemory; now: int64;
                 needed, granted, held: seq[Permission]; acknowledged: seq[Digest32];
                 installed: seq[Digest32]; ancestorYanks: bool;
                 result: var AuthResult) =
  ## The one target-authorization check shared by forward activation,
  ## rollback and fallback: the target's members are what its lock names;
  ## every member and ancestor is accepted in full under the current
  ## state (so a block, a revocation window or a voided author key all
  ## refuse); resolution authors pass the same check; every warning (and,
  ## for a new installation, every ancestor yank) is acknowledged; every
  ## capability the build measured was granted, and every grant is still
  ## held.
  if memory.isNil:
    refuse(rrForbiddenContent, "authorization needs the machine's monotonic security state")
  if sortedIds(candidates) != lockMembers(lockBytes):
    result.refusals.add GateRefusal(reason: rrForbiddenContent,
      detail: "the evidence supplied is not for the lock's members")
    return
  let regate = gateEvidence(source, candidates, ancestors, snap, now, memory,
                            activeMembers = installed)
  result.refusals.add regate.refusals
  result.refusals.add gateResolutions(lockComposition(lockBytes), resolutionAuthors,
                                      signedComposition, snap.security)
  var owed = regate.warnings
  if ancestorYanks: owed.add regate.ancestorYanks
  for w in owed:
    if w notin acknowledged: result.unacknowledged.add w
  let ungranted = covered(needed, granted)
  if ungranted.len > 0:
    result.refusals.add GateRefusal(reason: rrForbiddenContent,
      detail: "the build needs capabilities the approval does not grant: " & $ungranted)
  let missing = covered(granted, held)
  if missing.len > 0:
    result.refusals.add GateRefusal(reason: rrForbiddenContent,
      detail: "grants no longer held: " & $missing)

proc issue(result: var AuthResult; target: SwitchTarget; leaving: ActiveState;
           s: SecurityState; grants: seq[Permission]) =
  if result.refusals.len > 0 or result.unacknowledged.len > 0: return
  result.ok = true
  result.token = SwitchToken(target: target, leaving: leaving,
    checkpoint: envelopeIdentity(s.checkpoint), trust: s.trust.trustDigest, grants: grants)

proc authorize*(b: BuiltPlan; approval: Approval; approverKeys: seq[Digest32];
                candidates: seq[Candidate]; ancestors: seq[LoggedRecord];
                snap: PolicySnapshot; memory: SecurityMemory; now: int64;
                active: ActiveState; heldGrants: seq[Permission];
                signedComposition: LoggedRecord = LoggedRecord();
                activeLock: seq[byte] = @[]): AuthResult =
  ## The built → authorized transition, run immediately before the switch
  ## with evidence against the client's current security state.
  ## `signedComposition` is the resolution authors' signed record, needed
  ## when the plan has resolutions. `activeLock` is the active
  ## generation's lock: a yank does not refuse a release already in it.
  if b.isNil:
    refuse(rrForbiddenContent, "no built plan")
  if not verifyApproval(approval, approverKeys) or approval.plan != b.builtPlanDigest:
    result.refusals.add GateRefusal(reason: rrMissingAuthorSignature,
      detail: "the approval is not a valid approval of this built plan")
    return
  if active.generation != lockBase(b.plan.lockBytes):
    result.refusals.add GateRefusal(reason: rrForbiddenContent,
      detail: "the active generation is no longer the plan's base; rebuild")
    return
  var installed: seq[Digest32]
  if activeLock.len > 0:
    if envelopeIdentity(decodeEnvelope(activeLock)) != active.generation:
      result.refusals.add GateRefusal(reason: rrForbiddenContent,
        detail: "the lock supplied is not the active generation's")
      return
    installed = lockMembers(activeLock)
  targetCheck(b.plan.source, b.plan.lockBytes, b.plan.composition.requiredSigners,
              signedComposition, candidates, ancestors, snap, memory, now,
              b.record.effectiveDelta, approval.grants, heldGrants,
              approval.acknowledged, installed, true, result)
  result.issue(SwitchTarget(lock: b.plan.lockId, buildRecord: b.recordId), active,
               snap.security, approval.grants)

proc authorizeRollback*(target: Generation; approverKeys: seq[Digest32];
                        candidates: seq[Candidate]; ancestors: seq[LoggedRecord];
                        snap: PolicySnapshot; memory: SecurityMemory; now: int64;
                        expectedActive: Digest32; active: ActiveState; floor: uint64;
                        heldGrants: seq[Permission];
                        supplementalAcks: seq[SupplementalAck] = @[];
                        signedComposition: LoggedRecord = LoggedRecord()): AuthResult =
  ## The rollback transition. No base check against the target's own
  ## base, which is the generation it was built from; instead: the active
  ## generation is the one the caller expects to leave, the target lies
  ## at or above the rollback floor, and it passes the target check under
  ## the current state. A yank never refuses a generation that already
  ## contains the release. The target needs no new build approval, but the
  ## one it was installed under must verify for exactly its lock and build
  ## record: that signature is what shows it was built and approved.
  ## `approverKeys` therefore includes retired approver keys whose
  ## generations should stay reachable. Without `signedComposition` the
  ## stored record is used, which suffices for local resolution keys; a
  ## logged author needs the record with its inclusion proof.
  template no(r: RemixRefusal; d: string) =
    result.refusals.add GateRefusal(reason: r, detail: d)
    return
  if active.generation != expectedActive:
    no(rrForbiddenContent, "the active generation is not the one this rollback expects to leave")
  if target.index < floor:
    no(rrForbiddenContent, "the target lies below the rollback floor; crossing it needs a floor-crossing record")
  if target.record.lock != Digest32(envelopeIdentity(decodeEnvelope(target.lockBytes))):
    no(rrForbiddenContent, "the target's build record is for another lock")
  let recordId = buildRecordId(target.record)
  let digest = builtPlanDigest(target.record.lock, recordId)
  if not verifyApproval(target.approval, approverKeys) or target.approval.plan != digest:
    no(rrMissingAuthorSignature, "the target carries no valid approval of its lock and build record")
  if not target.record.testsPassed:
    no(rrForbiddenContent, "the target's build did not pass its tests")
  if target.compositionBytes.len == 0:
    no(rrIncompleteEvidence, "the target's composition record is missing")
  let composition = decodeEnvelope(target.compositionBytes)
  if envelopeIdentity(composition) != lockComposition(target.lockBytes):
    no(rrForbiddenContent, "the composition record is not the one the target's lock names")
  var acknowledged = target.approval.acknowledged
  for a in supplementalAcks:
    if not verifyAck(a, approverKeys) or a.target != digest:
      no(rrMissingAuthorSignature, "a supplemental acknowledgement is not valid for this target")
    acknowledged.add a.acknowledged
  let signed = if signedComposition.envelopeBytes.len > 0: signedComposition
               else: LoggedRecord(envelopeBytes: target.compositionBytes)
  targetCheck(srcLock, target.lockBytes, resolutionAuthors(composition), signed,
              candidates, ancestors, snap, memory, now, target.record.effectiveDelta,
              target.approval.grants, heldGrants, acknowledged,
              lockMembers(target.lockBytes), false, result)
  result.issue(SwitchTarget(lock: target.record.lock, buildRecord: recordId), active,
               snap.security, target.approval.grants)

proc consume*(t: SwitchToken; active: ActiveState; current: SecurityState;
              heldGrants: seq[Permission]; memory: SecurityMemory): SwitchTarget =
  ## The switch's linearization point: consume the token once, and only
  ## when the active generation, the security state, the trust
  ## configuration and the grants are those it was issued against. Returns
  ## the lock and build record to switch to, and nothing else may be
  ## switched to with it. `memory` shows whether `current` is still the
  ## newest state this machine has verified.
  if t.isNil or t.used:
    refuse(rrForbiddenContent, "no unused switch token")
  if active != t.leaving:
    refuse(rrForbiddenContent, "the active generation changed; re-authorize")
  if not current.verified or envelopeIdentity(current.checkpoint) != t.checkpoint:
    refuse(rrForbiddenContent, "the security state changed; re-authorize")
  if memory.isNil or memory.largestSize(current.verifiedCheckpoint.logKey) >
       current.verifiedCheckpoint.treeSize or memory.contradicts(current):
    refuse(rrForbiddenContent, "the machine has verified a newer state; re-authorize")
  if current.trust.trustDigest != t.trust:
    refuse(rrForbiddenContent, "the trust configuration changed; re-authorize")
  if covered(t.grants, heldGrants).len > 0:
    refuse(rrForbiddenContent, "a grant was withdrawn; re-authorize")
  t.used = true
  t.target
