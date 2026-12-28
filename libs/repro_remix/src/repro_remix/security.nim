## Security-state commitments and the verified security state
## (spec §"Transparency log", checkpoints; §"Acceptance", rules 4 and 5;
## `Remix-Registry.md` §"Policy commitments and freshness").
##
## A checkpoint's scope carries three commitments, each the BLAKE3 digest
## of a list the log projects from its own leaves:
##
## - `policy:` — `(identity, position)` of every policy statement, every
##   `revoke-key` key-log entry and every `yank` statement, each identity
##   once, at its first leaf;
## - `keys:` — the head map, `(PrincipalId, head entry identity, head
##   position)` for every principal with a key log;
## - `owners:` — the ownership map, `(KeyId, PrincipalId)` for every key a
##   `genesis` or `add-key` entry ever named.
##
## `projectRecords` computes the three lists from a log's records in
## order; the registrar signs what it returns and the tests' local log
## uses the same function. `verifySecurityState` is the client side: it
## checks served lists against a verified checkpoint, every committed
## record's inclusion at its committed position, and every served key log
## against the committed head, and is the only constructor of a
## `SecurityState`. Acceptance takes nothing else.

import std/[algorithm, strutils, tables]

import ssz_serialization

import ./types
import ./identity
import ./codec
import ./verify
import ./translog
import ./statements
import ./keylog

const
  PolicyListContext* = "reproos.remix.policy-list.v2"
  KeyHeadsContext* = "reproos.remix.key-heads.v1"
  KeyOwnersContext* = "reproos.remix.key-owners.v1"
  PolicyScopePrefix* = "policy:"
  KeysScopePrefix* = "keys:"
  OwnersScopePrefix* = "owners:"
  MaxCommittedEntries* = 1 shl 20

type
  WitnessRequirement* = object
    ## Spec §"Statements", `witness`: a checkpoint of `log` is usable only
    ## with `witness` statements about that exact checkpoint, whose scope
    ## contains `scope`, from at least `threshold` distinct `keys`.
    log*: Digest32
    keys*: seq[Digest32]
    scope*: string
      ## `append-only` or `projection`.
    threshold*: int

  MirrorOf* = object
    ## A trusted log the client declares a mirror of `upstream`; origin is
    ## never inferred from what a log says about itself.
    log*: Digest32
    upstream*: Digest32

  TrustConfig* = object
    logKeys*: seq[Digest32]
    witnessRequirements*: seq[WitnessRequirement]
    mirrors*: seq[MirrorOf]
    localResolutionKeys*: seq[Digest32]
      ## Keys whose resolutions are accepted on this machine only
      ## (spec §"Resolutions"): a resolution author is one of these or a
      ## principal gated like a release author.
    policyKeys*: seq[Digest32]
    policyThreshold*: int
    policySuccessors*: seq[(Digest32, Digest32)]
      ## `(policy, successor)` digests: a statement issued under the
      ## successor may supersede one issued under the policy
      ## (spec §"Statements", supersession, condition 2).

  LoggedRecord* = object
    envelopeBytes*: seq[byte]
    index*: uint64
      ## Leaf position in the log.
    proof*: seq[Digest32]
      ## Inclusion proof against the checkpoint it is served with.

  CommittedEntry* = object
    identity*: Digest32
    position*: uint64

  KeyHead* = object
    principal*: Digest32
    head*: Digest32
    position*: uint64

  KeyOwner* = object
    key*: Digest32
    principal*: Digest32

  Projection* = object
    ## The log's own projection of its leaves at one tree size.
    policy*: seq[CommittedEntry]
    heads*: seq[KeyHead]
    owners*: seq[KeyOwner]

  SecurityEvidence* = object
    ## What a source serves. Nothing in it is trusted until
    ## `verifySecurityState` has checked it.
    checkpoint*: Envelope
    policy*: seq[CommittedEntry]
    heads*: seq[KeyHead]
    owners*: seq[KeyOwner]
    committed*: seq[LoggedRecord]
      ## The envelope and inclusion proof of every entry of `policy`.
    keyLogs*: seq[seq[LoggedRecord]]
      ## Complete key logs, through the committed head, of the principals
      ## the decision touches.
    witnesses*: seq[Envelope]
      ## `witness` statements about the checkpoint and the upstream
      ## checkpoints. Trust anchors: verified under configured keys, never
      ## by inclusion in the tree they attest.
    upstreamCheckpoints*: seq[Envelope]
      ## From a configured mirror: the upstream checkpoints its anchors
      ## name. Trust anchors as well.

  SecurityState* = object
    ## A verified snapshot. Its fields are private: only
    ## `verifySecurityState` fills them, so code elsewhere cannot hand
    ## acceptance a state nothing checked.
    verified: bool
    trust: TrustConfig
    checkpoint: Envelope
    cp: Checkpoint
    issuedAt: int64
      ## The oldest `issuedAt` along the chain: the checkpoint's own and,
      ## from a mirror, its upstream's.
    newestIssuedAt: int64
      ## The newest along the same chain: neither end may be dated ahead
      ## of the client's clock.
    fromMirror: bool
    policy: seq[(Envelope, uint64)]
      ## Policy statements meeting this client's quorum, with positions.
    yanks: seq[(Envelope, uint64)]
    notApplying: seq[Digest32]
      ## Committed policy statements below this client's quorum.
    owners: Table[Digest32, Digest32]
    heads: Table[Digest32, KeyHead]
    principals: Table[Digest32, Principal]

proc cmpD(a, b: Digest32): int =
  for i in 0 ..< 32:
    if a[i] != b[i]: return cmp(a[i], b[i])
  0

proc le64(x: uint64): seq[byte] =
  result = newSeq[byte](8)
  for i in 0 ..< 8: result[i] = byte((x shr (8 * i)) and 0xff)

# ---------------------------------------------------------------------------
# Commitments.
# ---------------------------------------------------------------------------

proc sortedPolicy(entries: seq[CommittedEntry]): seq[CommittedEntry] =
  result = entries
  result.sort(proc (a, b: CommittedEntry): int =
    let c = cmpD(a.identity, b.identity)
    if c != 0: c else: cmp(a.position, b.position))

proc policyCommitment*(entries: seq[CommittedEntry]): Digest32 =
  ## Over `identity ‖ u64le(position)` per entry, ascending by identity.
  var flat: seq[byte]
  for e in sortedPolicy(entries):
    flat.add e.identity
    flat.add le64(e.position)
  domainDigest(PolicyListContext, flat)

proc headsCommitment*(heads: seq[KeyHead]): Digest32 =
  ## Over `principal ‖ head ‖ u64le(position)`, ascending by principal.
  var hs = heads
  hs.sort(proc (a, b: KeyHead): int = cmpD(a.principal, b.principal))
  var flat: seq[byte]
  for h in hs:
    flat.add h.principal
    flat.add h.head
    flat.add le64(h.position)
  domainDigest(KeyHeadsContext, flat)

proc ownersCommitment*(owners: seq[KeyOwner]): Digest32 =
  ## Over `key ‖ principal`, ascending by key.
  var os = owners
  os.sort(proc (a, b: KeyOwner): int = cmpD(a.key, b.key))
  var flat: seq[byte]
  for o in os:
    flat.add o.key
    flat.add o.principal
  domainDigest(KeyOwnersContext, flat)

proc securityScope*(p: Projection): seq[string] =
  ## The checkpoint scope items, ascending.
  result = @[KeysScopePrefix & toHex(headsCommitment(p.heads)),
             OwnersScopePrefix & toHex(ownersCommitment(p.owners)),
             PolicyScopePrefix & toHex(policyCommitment(p.policy))]
  result.sort(cmp)

proc scopeValue(st: Statement; prefix: string): (bool, string) =
  for s in st.scope:
    if s.startsWith(prefix):
      return (true, s[prefix.len .. ^1])
  (false, "")

proc committedState*(st: Statement): (bool, string, string, string) =
  ## The three commitments a checkpoint statement carries, as hex.
  let (hp, p) = scopeValue(st, PolicyScopePrefix)
  let (hk, k) = scopeValue(st, KeysScopePrefix)
  let (ho, o) = scopeValue(st, OwnersScopePrefix)
  (hp and hk and ho, p, k, o)

# ---------------------------------------------------------------------------
# Projection (the log side).
# ---------------------------------------------------------------------------

proc isCommittedRecord*(env: Envelope): bool =
  ## Whether a record belongs in the committed `policy` list.
  case env.recordKind
  of rkStatement:
    isCommittedKind(env.body)
  of rkKeyLogEntry:
    decodeKeyLogEntry(env.body).operation == klRevokeKey
  else: false

proc entryPrincipal*(e: KeyLogEntry): Digest32 =
  if e.operation == klGenesis: Digest32(keyId(e.algorithm, e.publicKey))
  else: e.principal

proc projectRecords*(records: openArray[seq[byte]]; size: int): Projection =
  ## Project the first `size` records (envelope bytes, in log order). A
  ## record's position is its first leaf; later leaves of the same
  ## identity are skipped. The ownership map lists the keys each
  ## principal's replayed log validly added — a void `add-key` names no
  ## key — and a key a second principal also holds keeps its first owner
  ## (an honest registrar never logs such an entry).
  var seen: Table[Digest32, bool]
  var heads: Table[Digest32, KeyHead]
  var chains: Table[Digest32, seq[(Envelope, uint64)]]
  var order: seq[Digest32]
  var owners: Table[Digest32, Digest32]
  for i in 0 ..< size:
    let env = decodeEnvelope(records[i])
    let id = envelopeIdentity(env)
    if id in seen: continue
    seen[id] = true
    if isCommittedRecord(env):
      result.policy.add CommittedEntry(identity: id, position: uint64(i))
    if env.recordKind == rkKeyLogEntry:
      let e = decodeKeyLogEntry(env.body)
      let principal = entryPrincipal(e)
      heads[principal] = KeyHead(principal: principal, head: id, position: uint64(i))
      if principal notin chains: order.add principal
      chains.mgetOrPut(principal, @[]).add (env, uint64(i))
  # Owners in order of each principal's first entry, so "first owner" is
  # the principal whose log named the key first.
  var firstAdded: seq[(uint64, Digest32, Digest32)]
  for principal in order:
    try:
      for k, h in replayKeyLog(chains[principal]).keys:
        firstAdded.add (h.addedAt, k, principal)
    except RemixError:
      discard                 # an invalid log validly adds nothing
  firstAdded.sort(proc (a, b: (uint64, Digest32, Digest32)): int = cmp(a[0], b[0]))
  for (_, k, principal) in firstAdded:
    if k notin owners: owners[k] = principal
  result.policy = sortedPolicy(result.policy)
  for _, h in heads: result.heads.add h
  result.heads.sort(proc (a, b: KeyHead): int = cmpD(a.principal, b.principal))
  for k, p in owners: result.owners.add KeyOwner(key: k, principal: p)
  result.owners.sort(proc (a, b: KeyOwner): int = cmpD(a.key, b.key))

proc keyLogOf*(records: openArray[seq[byte]]; size: int;
               principal: Digest32): seq[uint64] =
  ## Positions of `principal`'s key-log entries among the first `size`
  ## records, first leaf per identity, in log order.
  var seen: Table[Digest32, bool]
  for i in 0 ..< size:
    let env = decodeEnvelope(records[i])
    if env.recordKind != rkKeyLogEntry: continue
    let id = envelopeIdentity(env)
    if id in seen: continue
    seen[id] = true
    if entryPrincipal(decodeKeyLogEntry(env.body)) == principal:
      result.add uint64(i)

# ---------------------------------------------------------------------------
# Wire forms of the served lists.
# ---------------------------------------------------------------------------

type
  CommittedEntryW = object
    identity: Digest32
    position: uint64
  KeyHeadW = object
    principal: Digest32
    head: Digest32
    position: uint64
  KeyOwnerW = object
    key: Digest32
    principal: Digest32

proc encodePolicyList*(xs: seq[CommittedEntry]): seq[byte] =
  var w: seq[CommittedEntryW]
  for x in xs: w.add CommittedEntryW(identity: x.identity, position: x.position)
  SSZ.encode(List[CommittedEntryW, MaxCommittedEntries].init(w))

proc decodePolicyList*(b: openArray[byte]): seq[CommittedEntry] =
  try:
    for x in asSeq(SSZ.decode(b, List[CommittedEntryW, MaxCommittedEntries])):
      result.add CommittedEntry(identity: x.identity, position: x.position)
  except SerializationError as e:
    refuse(rrMalformed, "policy list: " & e.msg)

proc encodeHeads*(xs: seq[KeyHead]): seq[byte] =
  var w: seq[KeyHeadW]
  for x in xs: w.add KeyHeadW(principal: x.principal, head: x.head, position: x.position)
  SSZ.encode(List[KeyHeadW, MaxCommittedEntries].init(w))

proc decodeHeads*(b: openArray[byte]): seq[KeyHead] =
  try:
    for x in asSeq(SSZ.decode(b, List[KeyHeadW, MaxCommittedEntries])):
      result.add KeyHead(principal: x.principal, head: x.head, position: x.position)
  except SerializationError as e:
    refuse(rrMalformed, "head map: " & e.msg)

proc encodeOwners*(xs: seq[KeyOwner]): seq[byte] =
  var w: seq[KeyOwnerW]
  for x in xs: w.add KeyOwnerW(key: x.key, principal: x.principal)
  SSZ.encode(List[KeyOwnerW, MaxCommittedEntries].init(w))

proc decodeOwners*(b: openArray[byte]): seq[KeyOwner] =
  try:
    for x in asSeq(SSZ.decode(b, List[KeyOwnerW, MaxCommittedEntries])):
      result.add KeyOwner(key: x.key, principal: x.principal)
  except SerializationError as e:
    refuse(rrMalformed, "ownership map: " & e.msg)

type
  CommittedListsW = object
    policy: List[CommittedEntryW, MaxCommittedEntries]
    heads: List[KeyHeadW, MaxCommittedEntries]
    owners: List[KeyOwnerW, MaxCommittedEntries]

proc encodeCommittedLists*(p: Projection): seq[byte] =
  ## Export-bundle entry kind 7: the three committed lists of one
  ## checkpoint.
  var w: CommittedListsW
  var pol: seq[CommittedEntryW]
  for x in p.policy: pol.add CommittedEntryW(identity: x.identity, position: x.position)
  var hs: seq[KeyHeadW]
  for x in p.heads: hs.add KeyHeadW(principal: x.principal, head: x.head, position: x.position)
  var os: seq[KeyOwnerW]
  for x in p.owners: os.add KeyOwnerW(key: x.key, principal: x.principal)
  w.policy = List[CommittedEntryW, MaxCommittedEntries].init(pol)
  w.heads = List[KeyHeadW, MaxCommittedEntries].init(hs)
  w.owners = List[KeyOwnerW, MaxCommittedEntries].init(os)
  SSZ.encode(w)

proc decodeCommittedLists*(b: openArray[byte]): Projection =
  try:
    let w = SSZ.decode(b, CommittedListsW)
    for x in asSeq(w.policy):
      result.policy.add CommittedEntry(identity: x.identity, position: x.position)
    for x in asSeq(w.heads):
      result.heads.add KeyHead(principal: x.principal, head: x.head, position: x.position)
    for x in asSeq(w.owners):
      result.owners.add KeyOwner(key: x.key, principal: x.principal)
  except SerializationError as e:
    refuse(rrMalformed, "committed lists: " & e.msg)

# ---------------------------------------------------------------------------
# Verification (the client side).
# ---------------------------------------------------------------------------

proc includedAt*(rec: LoggedRecord; recordKind: RecordKind; identity: Digest32;
                 cp: Checkpoint): bool =
  let leaf = hashLeaf(logLeaf(recordKind, identity, rec.envelopeBytes))
  verifyInclusion(leaf, rec.index, cp.treeSize, rec.proof, cp.rootHash)

const UpstreamScopePrefix* = "upstream:"

proc upstreamAnchor*(upstream, checkpointId: Digest32): string =
  ## The scope item a mirror's checkpoint carries for one upstream.
  UpstreamScopePrefix & toHex(upstream) & ":" & toHex(checkpointId)

proc witnessCount*(cp: Envelope; witnesses: seq[Envelope]; req: WitnessRequirement): int =
  ## Distinct configured keys attesting exactly `cp` with the required
  ## scope. Two statements from one key count once; a statement about
  ## another checkpoint (a refresh included) counts not at all.
  let cpId = envelopeIdentity(cp)
  var counted: seq[Digest32]
  for w in witnesses:
    if w.recordKind != rkStatement: continue
    let st = try: decodeStatement(w.body)
             except RemixError: continue     # no effect, whoever made it
    if st.kind != skWitness or st.subject != cpId or req.scope notin st.scope: continue
    if st.issuer notin req.keys or st.issuer in counted: continue
    let signers = try: verifiedSigners(w)
                  except RemixError: continue
    if signers != @[st.issuer]: continue
    counted.add st.issuer
  counted.len

proc requireWitnesses(trust: TrustConfig; cp: Envelope; logKey: Digest32;
                      witnesses: seq[Envelope]) =
  for req in trust.witnessRequirements:
    if req.log != logKey: continue
    if req.threshold < 1 or witnessCount(cp, witnesses, req) < req.threshold:
      refuse(rrMissingAuthorSignature, "the checkpoint lacks the " & req.scope &
             " witnesses the trust configuration requires")

proc signedTime(st: Statement): int64 =
  ## A checkpoint's `issuedAt`. The field is unsigned on the wire, and a
  ## log could sign a value no clock can represent.
  if st.issuedAt > uint64(high(int64)):
    refuse(rrBound, "checkpoint time is out of range")
  int64(st.issuedAt)

proc meetsQuorum*(env: Envelope; trust: TrustConfig): bool =
  ## Whether enough configured policy keys signed. Every signature must
  ## verify, but a valid one by another key is not counted rather than
  ## refused: the log admits statements under its own policy keys, and a
  ## key this client does not name can neither satisfy its quorum nor
  ## switch off a statement that meets it.
  if trust.policyThreshold < 1:
    refuse(rrForbiddenContent, "a quorum threshold must be at least one")
  var n = 0
  for s in verifiedSigners(env):
    if s in trust.policyKeys: inc n
  n >= trust.policyThreshold

proc verifySecurityState*(ev: SecurityEvidence; trust: TrustConfig): SecurityState =
  ## Refuses evidence that does not match the checkpoint's commitments. A
  ## served key log that does not reach its committed head is not refused
  ## here; it is simply not complete, and acceptance refuses any release
  ## that needs it.
  let cp = verifyCheckpoint(ev.checkpoint, trust.logKeys)
  let st = decodeStatement(ev.checkpoint.body)
  let (has, policyHex, keysHex, ownersHex) = committedState(st)
  if not has:
    refuse(rrForbiddenContent, "checkpoint lacks a policy, keys or owners commitment")
  if toHex(policyCommitment(ev.policy)) != policyHex:
    refuse(rrDigestMismatch, "policy list does not match the checkpoint's commitment")
  if toHex(headsCommitment(ev.heads)) != keysHex:
    refuse(rrDigestMismatch, "head map does not match the checkpoint's commitment")
  if toHex(ownersCommitment(ev.owners)) != ownersHex:
    refuse(rrDigestMismatch, "ownership map does not match the checkpoint's commitment")
  result.trust = trust
  result.checkpoint = ev.checkpoint
  result.cp = cp
  result.issuedAt = signedTime(st)
  result.newestIssuedAt = result.issuedAt
  requireWitnesses(trust, ev.checkpoint, cp.logKey, ev.witnesses)
  # A log the client configured as a mirror must name its upstream's
  # checkpoint, which is verified here under the upstream's own key and
  # witnesses; freshness is the oldest along the chain.
  for m in trust.mirrors:
    if m.log != cp.logKey: continue
    result.fromMirror = true
    var anchored = false
    for item in st.scope:
      let prefix = UpstreamScopePrefix & toHex(m.upstream) & ":"
      if not item.startsWith(prefix): continue
      var upCp: Envelope
      var found = false
      for u in ev.upstreamCheckpoints:
        if UpstreamScopePrefix & toHex(m.upstream) & ":" & toHex(envelopeIdentity(u)) == item:
          upCp = u
          found = true
      if not found:
        refuse(rrIncompleteEvidence, "the upstream checkpoint the mirror names was not carried")
      discard verifyCheckpoint(upCp, @[m.upstream])
      requireWitnesses(trust, upCp, m.upstream, ev.witnesses)
      let upTime = signedTime(decodeStatement(upCp.body))
      result.issuedAt = min(result.issuedAt, upTime)
      result.newestIssuedAt = max(result.newestIssuedAt, upTime)
      anchored = true
    if not anchored:
      refuse(rrForbiddenContent, "a checkpoint from a configured mirror lacks its upstream anchor")
  # The committed lists are well formed: each key, principal and identity
  # once, every position inside the tree.
  for o in ev.owners:
    if o.key in result.owners:
      refuse(rrForbiddenContent, "key " & toHex(o.key) & " is listed under two principals")
    result.owners[o.key] = o.principal
  for h in ev.heads:
    if h.principal in result.heads or h.position >= cp.treeSize:
      refuse(rrForbiddenContent, "head map lists a principal twice or past the tree")
    result.heads[h.principal] = h
  var committedAt: Table[Digest32, uint64]
  for e in ev.policy:
    if e.identity in committedAt or e.position >= cp.treeSize:
      refuse(rrForbiddenContent, "policy list lists a record twice or past the tree")
    committedAt[e.identity] = e.position
  # Every committed record is carried, at its committed (first-leaf)
  # position. An uncarried entry cannot be told apart from a withheld
  # block, so it is refused rather than assumed unrelated.
  var carried: Table[Digest32, bool]
  var revokes: Table[Digest32, uint64]
  for rec in ev.committed:
    let env = decodeEnvelope(rec.envelopeBytes)
    let id = envelopeIdentity(env)
    if id notin committedAt or committedAt[id] != rec.index:
      refuse(rrForbiddenContent, "a carried record is not in the committed list at its position")
    if not rec.includedAt(env.recordKind, id, cp):
      refuse(rrNotLogged, "a committed record's inclusion proof does not verify")
    let s = if env.recordKind == rkStatement: committedStatement(env) else: Statement()
    if not isCommittedRecord(env):
      refuse(rrForbiddenContent, "the committed list names a record of another kind")
    carried[id] = true
    case env.recordKind
    of rkKeyLogEntry:
      revokes[id] = rec.index
    else:
      if s.kind == skYank:
        if verifiedSigners(env) != @[s.issuer]:
          refuse(rrMissingAuthorSignature, "the committed yank " & toHex(id) &
            " is not signed by its issuer alone")
        result.yanks.add (env, rec.index)
      elif env.meetsQuorum(trust):
        result.policy.add (env, rec.index)
      else:
        # Logged under the registry's keys, not this client's, so the
        # record does not apply here (spec §"Record positions").
        result.notApplying.add id
  for e in ev.policy:
    if e.identity notin carried:
      refuse(rrIncompleteEvidence, "committed record " & toHex(e.identity) & " was not carried")
  # Key logs: each entry proven at its position, the chain replayed, and
  # complete only when its last entry is the committed head.
  for log in ev.keyLogs:
    if log.len == 0: continue
    var chain: seq[(Envelope, uint64)]
    for rec in log:
      let env = decodeEnvelope(rec.envelopeBytes)
      let id = envelopeIdentity(env)
      if not rec.includedAt(rkKeyLogEntry, id, cp):
        refuse(rrNotLogged, "a key-log entry's inclusion proof does not verify")
      if env.recordKind == rkKeyLogEntry and
         decodeKeyLogEntry(env.body).operation == klRevokeKey and
         (id notin revokes or revokes[id] != rec.index):
        refuse(rrForbiddenContent, "a revoke-key entry is not committed at its position")
      chain.add (env, rec.index)
    let p = replayKeyLog(chain)
    if p.id notin result.heads: continue
    let h = result.heads[p.id]
    if h.head != p.head or h.position != chain[^1][1]: continue
    for k, _ in p.keys:
      if result.owners.getOrDefault(k) != p.id:
        refuse(rrForbiddenContent, "key " & toHex(k) & " is not owned by the log that holds it")
    result.principals[p.id] = p
  result.verified = true

proc verified*(s: SecurityState): bool = s.verified
proc trust*(s: SecurityState): TrustConfig = s.trust
proc checkpoint*(s: SecurityState): Envelope = s.checkpoint
proc verifiedCheckpoint*(s: SecurityState): Checkpoint = s.cp
proc issuedAt*(s: SecurityState): int64 = s.issuedAt
proc newestIssuedAt*(s: SecurityState): int64 = s.newestIssuedAt
proc fromMirror*(s: SecurityState): bool = s.fromMirror
proc trustDigest*(t: TrustConfig): Digest32 =
  ## Identifies a trust configuration, so that a change between a decision
  ## and its use is noticed. Local to the client; never on the wire.
  var b: seq[byte]
  template num(n: int) = b.add le64(uint64(n))
  template ids(ds: seq[Digest32]) =
    num ds.len
    for d in ds: b.add d
  ids t.logKeys
  num t.witnessRequirements.len
  for w in t.witnessRequirements:
    b.add w.log
    ids w.keys
    num w.scope.len
    for c in w.scope: b.add byte(ord(c))
    num w.threshold
  num t.mirrors.len
  for m in t.mirrors:
    b.add m.log
    b.add m.upstream
  ids t.localResolutionKeys
  ids t.policyKeys
  num t.policyThreshold
  num t.policySuccessors.len
  for (p, q) in t.policySuccessors:
    b.add p
    b.add q
  domainDigest("reproos.remix.trust-config.v1", b)

proc policyStatements*(s: SecurityState): seq[(Envelope, uint64)] = s.policy
proc yanks*(s: SecurityState): seq[(Envelope, uint64)] = s.yanks
proc notApplying*(s: SecurityState): seq[Digest32] = s.notApplying
proc ownerOf*(s: SecurityState; key: Digest32): (bool, Digest32) =
  if key in s.owners: (true, s.owners[key]) else: (false, default(Digest32))
proc completeKeyState*(s: SecurityState; principal: Digest32): (bool, Principal) =
  ## The principal's replayed key log, only when it reached the committed
  ## head (acceptance rule 4).
  if principal in s.principals: (true, s.principals[principal])
  else: (false, Principal())
proc completePrincipals*(s: SecurityState): seq[Principal] =
  for _, p in s.principals: result.add p

# ---------------------------------------------------------------------------
# Omission evidence (spec §"Transparency log": portable evidence that a
# committed list leaves out a logged record).
# ---------------------------------------------------------------------------

type
  OmissionEvidence* = object
    checkpoint*: Envelope
    record*: LoggedRecord
      ## The omitted record, with its inclusion proof at or before
      ## `treeSize`.
    served*: seq[CommittedEntry]
      ## The list served for the checkpoint, matching its digest.

proc verifyOmissionEvidence*(ev: OmissionEvidence; trustedLogKeys: seq[Digest32]): bool =
  ## True when the checkpoint's own `policy` commitment provably leaves out
  ## a committed-kind record the same tree includes: anyone can check it
  ## without trusting the reporter. False when the record is in fact
  ## listed, or anything fails to verify.
  try:
    let cp = verifyCheckpoint(ev.checkpoint, trustedLogKeys)
    let st = decodeStatement(ev.checkpoint.body)
    let (has, policyHex, _, _) = committedState(st)
    if not has or toHex(policyCommitment(ev.served)) != policyHex: return false
    let env = decodeEnvelope(ev.record.envelopeBytes)
    let id = envelopeIdentity(env)
    if not isCommittedRecord(env): return false
    if not ev.record.includedAt(env.recordKind, id, cp): return false
    for e in ev.served:
      if e.identity == id: return false
    true
  except RemixError:
    false
