## Install planning and the non-bypassable safety gate
## (`Remix-Protocol.md` §"Install planning (M6)").
##
## Every way of installing a Remix — from the registry, from an offline
## bundle, from an old install lock, from a cached artifact, and through
## the CLI, desktop, agent and API entry points that sit on those — ends in
## `planInstall`. `planInstall` is the only constructor of an
## `InstallPlan`: its fields are private to this module, so code elsewhere
## cannot hold a plan the gate has not passed. A plan is what activation
## consumes; no plan, no build, no activation.
##
## The gate re-decides from the *current* policy snapshot every time. A
## lock written before a release was blocked is re-gated when replayed, so
## an old lock is not a way around a new block (Invariant I-7).

import std/[algorithm, tables]

import ssz_serialization

import ./types
import ./identity
import ./codec
import ./verify
import ./lineage
import ./statements
import ./keylog
import ./security
import ./blocking
import ./acceptance
import ./composition

const
  MaxLockMembers* = MaxParents
  DefaultMaxSkewSeconds* = 300'i64

type
  InstallSource* = enum
    ## Where an install request came from. Recorded in the plan for audit;
    ## the gate treats every source identically.
    srcRegistry = 1
    srcBundle = 2
    srcLock = 3
    srcCache = 4
    srcCli = 5
    srcDesktop = 6
    srcAgent = 7
    srcApi = 8

  PolicySnapshot* = object
    ## What the gate consults: a verified security state (checkpoint,
    ## committed policy, complete key logs) and the client's freshness
    ## policy. Its age is the checkpoint's signed `issuedAt`.
    security*: SecurityState
    maxAgeSeconds*: int64
      ## Older than this: `stale-policy`, refuse (unless the organization
      ## policy allows offline installs from a frozen snapshot).
    allowStaleOffline*: bool

  SecurityMemory* = ref object
    ## The client's monotonic security state (spec §"Install planning
    ## (M6)"): per trusted log key, the largest tree size it has verified.
    ## A log is append-only, so a snapshot at that size or larger carries
    ## every block and revocation an earlier one did; a smaller one could
    ## roll a known block back and is refused as stale. A block is lifted
    ## only by a statement verified in a snapshot at least that large.
    ## Two different checkpoints of one size are two histories, and
    ## the second is refused.
    largest: Table[Digest32, (uint64, Digest32)]
      ## Tree size, and the digest of its root and commitments.
    maxSkewSeconds*: int64
      ## A checkpoint whose `issuedAt` is further ahead of the client's
      ## clock than this is not yet valid.

  Candidate* = object
    ## One release to gate, with how it was logged.
    record*: LoggedRecord
    variant*: seq[VariantValue]

  GateRefusal* = object
    release*: Digest32
    reason*: RemixRefusal
    detail*: string

  InstallPlan* = ref object
    ## Only `planInstall` constructs one. A `ref` so that the zero value is
    ## `nil` rather than a plausible-looking plan; activation calls
    ## `requireGated`, which refuses `nil` and anything not marked here.
    gated: bool
    source: InstallSource
    lockId: Digest32
    lockBytes: seq[byte]
    composition: Composition
    snapshotCheckpoint: Digest32
    warnings: seq[Digest32]
    ancestorYanks: seq[Digest32]
    proposedGrants: seq[Permission]
      ## The grants the request proposed; the built state measures the
      ## effective delta against them.

  PlanResult* = object
    ok*: bool
    plan*: InstallPlan
    refusals*: seq[GateRefusal]
    stalePolicy*: bool
    conflicts*: seq[Conflict]
    warnings*: seq[Digest32]
      ## In-force warnings about any member or ancestor; the approval must
      ## acknowledge each (the authorized state).
    ancestorYanks*: seq[Digest32]
      ## Effective yanks about an ancestor that is not a member. They
      ## refuse nothing; a new installation's approval acknowledges them.

  InstallLockW = object
    members: List[Digest32, MaxLockMembers]
    composition: Digest32
    baseLock: Digest32
    policyCheckpoint: Digest32

proc requireGated*(p: InstallPlan) =
  ## The precondition of every activation path.
  if p.isNil or not p.gated:
    refuse(rrForbiddenContent, "no gated install plan")

proc source*(p: InstallPlan): InstallSource = p.source
proc lockId*(p: InstallPlan): Digest32 = p.lockId
proc lockBytes*(p: InstallPlan): seq[byte] = p.lockBytes
proc composition*(p: InstallPlan): Composition = p.composition
proc warnings*(p: InstallPlan): seq[Digest32] = p.warnings
proc ancestorYanks*(p: InstallPlan): seq[Digest32] = p.ancestorYanks
proc proposedGrants*(p: InstallPlan): seq[Permission] = p.proposedGrants

proc newSecurityMemory*(maxSkewSeconds = DefaultMaxSkewSeconds): SecurityMemory =
  SecurityMemory(maxSkewSeconds: maxSkewSeconds)

proc largestSize*(m: SecurityMemory; logKey: Digest32): uint64 =
  m.largest.getOrDefault(logKey)[0]

proc historyDigest(s: SecurityState): Digest32 =
  ## What two honest checkpoints of one size always agree on.
  let st = decodeStatement(s.checkpoint.body)
  let (_, policy, keys, owners) = committedState(st)
  var b = @(st.rootHash)
  for x in [policy, keys, owners]:
    for c in x: b.add byte(ord(c))
  domainDigest("reproos.remix.verified-history.v1", b)

proc contradicts*(m: SecurityMemory; s: SecurityState): bool =
  ## Whether `s` has the size of the remembered checkpoint but another
  ## tree or other committed lists.
  let cp = s.verifiedCheckpoint
  let (size, history) = m.largest.getOrDefault(cp.logKey)
  size > 0 and cp.treeSize == size and s.historyDigest != history

proc remember*(m: SecurityMemory; s: SecurityState) =
  ## Record a verified state; the largest size only ever grows.
  let cp = s.verifiedCheckpoint
  if cp.treeSize > m.largestSize(cp.logKey):
    m.largest[cp.logKey] = (cp.treeSize, s.historyDigest)

proc cmpD(a, b: Digest32): int =
  for i in 0 ..< 32:
    if a[i] != b[i]: return cmp(a[i], b[i])
  0

proc gateOne(c: Candidate; snap: PolicySnapshot): seq[GateRefusal] =
  ## Gate one release under the snapshot: the same acceptance rule a
  ## client applies to anything it fetches.
  let d = acceptRelease(AcceptanceInput(release: c.record, security: snap.security))
  if not d.accepted:
    result.add GateRefusal(release: Digest32(d.id), reason: d.reason, detail: d.detail)

proc gateSteps(source: InstallSource; candidates: seq[Candidate];
               ancestors: seq[LoggedRecord]; snap: PolicySnapshot; now: int64;
               memory: SecurityMemory; activeMembers: seq[Digest32];
               result: var PlanResult; known: var Table[Digest32, seq[Digest32]];
               verified: var seq[VerifiedManifest]) =
  ## Gate steps 1, 2, 3 and 5: freshness and the monotonic state,
  ## acceptance of every member and ancestor, the supplied lineage, and
  ## the yank rule, with the warnings the approval must acknowledge.
  if snap.maxAgeSeconds > 0 and now - snap.security.issuedAt > snap.maxAgeSeconds and
     not (snap.allowStaleOffline and source in {srcBundle, srcLock, srcCache}):
    result.stalePolicy = true
    result.refusals.add GateRefusal(reason: rrBlockedByPolicy,
                                    detail: "stale-policy: refresh before installing")
    return
  let maxSkew = if memory.isNil: DefaultMaxSkewSeconds else: memory.maxSkewSeconds
  let newest = snap.security.newestIssuedAt
  if newest > now and newest - now > maxSkew:
    result.stalePolicy = true
    result.refusals.add GateRefusal(reason: rrBlockedByPolicy,
      detail: "stale-policy: the checkpoint is not yet valid by this machine's clock")
    return
  if not memory.isNil:
    let cp = snap.security.verifiedCheckpoint
    if cp.treeSize < memory.largestSize(cp.logKey):
      result.stalePolicy = true
      result.refusals.add GateRefusal(reason: rrBlockedByPolicy,
        detail: "stale-policy: the snapshot is at tree size " & $cp.treeSize &
                ", older than the " & $memory.largestSize(cp.logKey) &
                " this machine has verified")
      return
    if memory.contradicts(snap.security):
      result.stalePolicy = true
      result.refusals.add GateRefusal(reason: rrBlockedByPolicy,
        detail: "stale-policy: the log signed two different states at tree size " &
                $cp.treeSize)
      return
    memory.remember(snap.security)
  # Gate members and ancestors with one rule.
  for a in ancestors:
    let v = decodeAndVerify(a.envelopeBytes)
    known[Digest32(v.id)] = v.manifest.parents
    result.refusals.add gateOne(Candidate(record: a), snap)
  for c in candidates:
    let v = decodeAndVerify(c.record.envelopeBytes)
    known[Digest32(v.id)] = v.manifest.parents
    verified.add v
    result.refusals.add gateOne(c, snap)
  # Gate step 5 and the warnings the approval must acknowledge, over the
  # effective statements of the snapshot.
  let eff = effectiveStatements(snap.security)
  var memberIds: seq[Digest32]
  for v in verified: memberIds.add Digest32(v.id)
  for a in ancestors:
    let v = decodeAndVerify(a.envelopeBytes)
    let id = Digest32(v.id)
    for w in eff.warnings(id):
      if w notin result.warnings: result.warnings.add w
    if id notin memberIds:
      for y in eff.yanksOf(snap.security, id, v.manifest.authors):
        if y notin result.ancestorYanks: result.ancestorYanks.add y
  for v in verified:
    let id = Digest32(v.id)
    for w in eff.warnings(id):
      if w notin result.warnings: result.warnings.add w
    if id notin activeMembers and eff.yanksOf(snap.security, id, v.manifest.authors).len > 0:
      result.refusals.add GateRefusal(release: id, reason: rrYanked,
        detail: "its author withdrew it; new installations are refused")
  # Every ancestor of every member must have been supplied and gated.
  let supplied = known
  for v in verified:
    let l = walkLineage(v.id, proc (id: ReleaseId): (bool, seq[Digest32]) =
      let k = Digest32(id)
      if k in supplied: (true, supplied[k]) else: (false, @[]))
    for m in l.missing:
      result.refusals.add GateRefusal(release: Digest32(m), reason: rrIncompleteLineage,
        detail: "ancestor not supplied, so it cannot be gated")
  if result.refusals.len > 0:
    return

proc gateEvidence*(source: InstallSource; candidates: seq[Candidate];
                   ancestors: seq[LoggedRecord]; snap: PolicySnapshot; now: int64;
                   memory: SecurityMemory = nil;
                   activeMembers: seq[Digest32] = @[]): PlanResult =
  ## The gate's evidence steps without composing or writing a lock: what
  ## re-authorization and rollback re-decide under the current state for
  ## a lock whose composition was decided when it was gated.
  var known = initTable[Digest32, seq[Digest32]]()
  var verified: seq[VerifiedManifest]
  gateSteps(source, candidates, ancestors, snap, now, memory, activeMembers,
            result, known, verified)

proc gateResolutions*(composition: Digest32; authors: seq[Digest32];
                      signed: LoggedRecord; s: SecurityState): seq[GateRefusal] =
  ## Resolution authors are gated like authors (§"Resolutions"; §"Blocking"
  ## rule 6): the record is exactly this composition, signed by exactly its
  ## resolution authors, and each is a local resolution key or a principal
  ## whose key passes acceptance rules 3 and 4 at the record's logged
  ## position. No author, local or not, may be under an effective block.
  if authors.len == 0: return
  template no(r: RemixRefusal; d: string) =
    return @[GateRefusal(release: composition, reason: r, detail: d)]
  if signed.envelopeBytes.len == 0:
    no(rrMissingAuthorSignature, "resolutions need their authors' signed composition record")
  let env = decodeEnvelope(signed.envelopeBytes)
  if env.recordKind != rkComposition or envelopeIdentity(env) != composition:
    no(rrForbiddenContent, "the signed record is not this composition")
  try:
    verifySignatures(env, authors)
  except RemixError as e:
    no(e.reason, "resolution signatures: " & e.msg)
  let eff = effectiveStatements(s)
  for author in authors:
    if author notin s.trust.localResolutionKeys:
      if not signed.includedAt(rkComposition, composition, s.verifiedCheckpoint):
        no(rrNotLogged, "resolution author " & $KeyId(author) &
           " is not a local resolution key, and the record is not proven logged")
      let (ok, reason, detail) = s.authorKeyAt(author, signed.index)
      if not ok:
        no(reason, "resolution author: " & detail)
    if eff.policyBlocks(default(Digest32), @[author]).len > 0:
      no(rrBlockedByPolicy, "resolution author " & $KeyId(author) & " is blocked by policy")

proc planInstall*(source: InstallSource; candidates: seq[Candidate];
                  ancestors: seq[LoggedRecord]; snap: PolicySnapshot;
                  baseLock: Digest32; now: int64;
                  resolutions: seq[Resolution] = @[];
                  blobs: proc (id: Digest32): (bool, seq[byte]) = nil;
                  grantedPermissions: seq[Permission] = @[];
                  admittedLicenses: seq[string] = @[];
                  memory: SecurityMemory = nil;
                  activeMembers: seq[Digest32] = @[];
                  signedComposition: LoggedRecord = LoggedRecord()): PlanResult =
  ## The single gate. Every member and every ancestor must be accepted
  ## under the current snapshot; then the members are composed; only a
  ## `csReady` composition yields a plan. `memory` is the client's
  ## monotonic security state, which the gate consults and advances. It
  ## may be nil only for a plan that is shown and never activated:
  ## `authorize` requires it.
  ## `activeMembers` are the releases of the active generation, which a
  ## yank does not stop (gate step 5). With resolutions,
  ## `signedComposition` is the standalone composition record signed by
  ## its resolution authors — with its inclusion proof when any author is
  ## a logged principal rather than a local resolution key.
  var known = initTable[Digest32, seq[Digest32]]()
  var verified: seq[VerifiedManifest]
  gateSteps(source, candidates, ancestors, snap, now, memory, activeMembers,
            result, known, verified)
  if result.refusals.len > 0:
    return
  # Compose. Blocking was decided above by the gate, so composition's own
  # `isBlocked` input has nothing further to report here.
  var members: seq[MemberSpec]
  for i, v in verified:
    members.add MemberSpec(release: v, variant: candidates[i].variant)
  let noBlobs = proc (id: Digest32): (bool, seq[byte]) = (false, newSeq[byte]())
  let parentsOf = proc (id: ReleaseId): (bool, seq[Digest32]) =
    let k = Digest32(id)
    if k in known: (true, known[k]) else: (false, newSeq[Digest32]())
  let notBlocked = proc (id: Digest32): bool = false
  let comp = compose(ComposeInputs(members: members, resolutions: resolutions,
    baseLock: baseLock, blobs: (if blobs.isNil: noBlobs else: blobs),
    parents: parentsOf, isBlocked: notBlocked,
    grantedPermissions: grantedPermissions, admittedLicenses: admittedLicenses))
  result.conflicts = comp.conflicts
  if comp.status != csReady:
    result.refusals.add GateRefusal(reason: rrForbiddenContent,
      detail: "composition is " & $comp.status)
    return
  let unauthorized = gateResolutions(comp.id, comp.requiredSigners, signedComposition,
                                     snap.security)
  if unauthorized.len > 0:
    return PlanResult(refusals: unauthorized, conflicts: comp.conflicts)
  # The install lock: members, composition, base lock and the checkpoint
  # the decision was made against.
  var memberIds: seq[Digest32]
  for v in verified: memberIds.add Digest32(v.id)
  memberIds.sort(cmpD)
  let cpId = envelopeIdentity(snap.security.checkpoint)
  let body = SSZ.encode(InstallLockW(members: List[Digest32, MaxLockMembers].init(memberIds),
    composition: comp.id, baseLock: baseLock, policyCheckpoint: cpId))
  let env = Envelope(schemaVersion: RemixSchemaVersion, requiredFeatures: 0,
                     recordKind: rkInstallLock, body: body)
  result.ok = true
  result.plan = InstallPlan(gated: true, source: source, lockId: envelopeIdentity(env),
    lockBytes: encodeEnvelope(env), composition: comp, snapshotCheckpoint: cpId,
    warnings: result.warnings, ancestorYanks: result.ancestorYanks,
    proposedGrants: grantedPermissions)

proc lockMembers*(lockBytes: openArray[byte]): seq[Digest32] =
  ## Read an install lock's member releases, to replay it through
  ## `planInstall` with source `srcLock`. Reading a lock grants nothing.
  let env = decodeEnvelope(lockBytes)
  if env.recordKind != rkInstallLock:
    refuse(rrUnknownRecordKind, "not an install lock")
  try:
    asSeq(SSZ.decode(env.body, InstallLockW).members)
  except SerializationError as e:
    refuse(rrMalformed, "install lock: " & e.msg)

proc lockComposition*(lockBytes: openArray[byte]): Digest32 =
  ## The composition an install lock was written for.
  let env = decodeEnvelope(lockBytes)
  if env.recordKind != rkInstallLock:
    refuse(rrUnknownRecordKind, "not an install lock")
  try:
    SSZ.decode(env.body, InstallLockW).composition
  except SerializationError as e:
    refuse(rrMalformed, "install lock: " & e.msg)

proc lockBase*(lockBytes: openArray[byte]): Digest32 =
  ## The generation an install lock was planned over.
  let env = decodeEnvelope(lockBytes)
  if env.recordKind != rkInstallLock:
    refuse(rrUnknownRecordKind, "not an install lock")
  try:
    SSZ.decode(env.body, InstallLockW).baseLock
  except SerializationError as e:
    refuse(rrMalformed, "install lock: " & e.msg)

