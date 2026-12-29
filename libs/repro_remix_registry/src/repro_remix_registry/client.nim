## Registry client: submit records and accept releases offline from what
## the read front serves (`Remix-Registry.md` §"Read API",
## `Remix-Protocol.md` §"Acceptance").
##
## The client trusts the read front for nothing. Every byte it uses is
## checked against signatures, the release identity, a signed checkpoint
## from a trusted log key, and inclusion proofs — including the positions
## of key-log entries, which decide whether an author key was active.

import std/[algorithm, httpclient, sets, strutils, tables]

import repro_remix

import ./registrar

type
  Fetch* = proc (path: string): (int, seq[byte])
    ## GET `path` on the read front: (HTTP status, body).

  AcceptedRelease* = object
    decision*: Decision
    manifest*: Manifest
    envelopeBytes*: seq[byte]
    bundle*: Bundle
    treeSize*: uint64
      ## The checkpoint the decision was made against.

proc bytesOf(s: string): seq[byte] =
  result = newSeq[byte](s.len)
  for i, c in s: result[i] = byte(ord(c))

proc httpFetch*(base: string): Fetch =
  ## A `Fetch` over HTTP against `base` (e.g. "http://127.0.0.1:8080").
  result = proc (path: string): (int, seq[byte]) =
    let c = newHttpClient(timeout = 10_000)
    try:
      let resp = c.request(base & path, HttpGet)
      (resp.code.int, bytesOf(resp.body))
    finally:
      c.close()

proc submit*(intakeBase, kind: string; payload: openArray[byte]): (int, string) =
  ## POST one record to the intake. Returns (status, spool name).
  let c = newHttpClient(timeout = 30_000)
  try:
    var body = newString(payload.len)
    for i, b in payload: body[i] = char(b)
    let resp = c.request(intakeBase & "/v1/submit/" & kind, HttpPost, body)
    (resp.code.int, resp.body)
  finally:
    c.close()

proc must*(fetch: Fetch; path: string): seq[byte] =
  ## What is served at `path`; any other answer than 200 is a refusal.
  let (status, body) = fetch(path)
  if status == 503:
    refuse(rrMissingBlob, "the registry is unavailable for now, so nothing is known about " &
      path & "; it may be refilling")
  if status != 200:
    refuse(rrMissingBlob, "read front returned " & $status & " for " & path)
  body

proc fetchEvidence*(fetch: Fetch; size: uint64; principals: seq[Digest32]): SecurityEvidence =
  ## What the read front serves for the checkpoint at `size`: the
  ## checkpoint, the committed records with their proofs (the `policy`
  ## list is rebuilt from them, so a withheld record fails the digest),
  ## the head and ownership maps, and the key logs of `principals`.
  ## Nothing here is trusted; `verifySecurityState` checks all of it.
  result.checkpoint = decodeEnvelope(fetch.must("/v1/checkpoint/" & $size))
  if decodeStatement(result.checkpoint.body).treeSize != size:
    refuse(rrNotLogged, "served checkpoint is not at the requested size")
  for item in decodeKeyLogFile(fetch.must("/v1/policy/" & $size)):
    if item.treeSize != size:
      refuse(rrNotLogged, "a committed record's proof is not against the checkpoint")
    result.committed.add LoggedRecord(envelopeBytes: item.envelope,
      index: item.position, proof: item.proof)
    result.policy.add CommittedEntry(
      identity: envelopeIdentity(decodeEnvelope(item.envelope)), position: item.position)
  result.heads = decodeHeads(fetch.must("/v1/keys/" & $size))
  result.owners = decodeOwners(fetch.must("/v1/owners/" & $size))
  for pid in principals:
    var log: seq[LoggedRecord]
    for item in decodeKeyLogFile(fetch.must("/v1/key-log/" & toHex(pid))):
      if item.treeSize != size:
        refuse(rrNotLogged, "key-log proof is not against the release's checkpoint")
      log.add LoggedRecord(envelopeBytes: item.envelope, index: item.position,
                           proof: item.proof)
    result.keyLogs.add log

proc authorPrincipals(owners: seq[KeyOwner]; manifests: seq[Manifest]): seq[Digest32] =
  ## The principals whose key logs a decision about `manifests` needs,
  ## found through the served ownership map (verified afterwards).
  for m in manifests:
    for a in m.authors:
      for o in owners:
        if o.key == a and o.principal notin result:
          result.add o.principal

proc fetchAndAccept*(fetch: Fetch; release: Digest32; trust: TrustConfig): AcceptedRelease =
  ## Fetch a release and decide acceptance offline. Raises on malformed or
  ## missing input; a policy refusal is a non-accepted `Decision`.
  let hex = toHex(release)
  let envBytes = fetch.must("/v1/release/" & hex)
  let (index, treeSize, path) = decodeProof(fetch.must("/v1/release/" & hex & "/proof"))
  let bundle = readBundle(fetch.must("/v1/bundle/" & hex))
  let v = decodeAndVerify(envBytes)
  if Digest32(v.id) != release:
    refuse(rrDigestMismatch, "served release is not the requested identity")
  var ev = fetchEvidence(fetch, treeSize, @[])
  ev = fetchEvidence(fetch, treeSize, authorPrincipals(ev.owners, @[v.manifest]))
  result.decision = acceptRelease(AcceptanceInput(
    release: LoggedRecord(envelopeBytes: envBytes, index: index, proof: path),
    security: verifySecurityState(ev, trust)))
  result.manifest = v.manifest
  result.envelopeBytes = envBytes
  result.bundle = bundle
  result.treeSize = treeSize

# ---------------------------------------------------------------------------
# Offline bundles (`Remix-Registry.md` §"Federation and mirrors (M7)").
# ---------------------------------------------------------------------------

proc fetchPolicySnapshot*(fetch: Fetch; trust: TrustConfig; size = -1): SecurityEvidence =
  ## The evidence for the checkpoint (latest, or at `size`), verified:
  ## every committed record proven at its position, every list against the
  ## checkpoint's commitments. No key logs; callers add the ones their
  ## decision touches. Freshness is judged by the caller's gate.
  let which = (if size < 0: "latest" else: $size)
  let cpSize = decodeStatement(decodeEnvelope(fetch.must("/v1/checkpoint/" & which)).body).treeSize
  result = fetchEvidence(fetch, cpSize, @[])
  discard verifySecurityState(result, trust)

proc committedPolicyAt*(ev: SecurityEvidence): seq[(Envelope, uint64)] =
  ## The quorum-kind policy statements among the committed records, each
  ## with its position in the log, in the order of the log.
  for rec in ev.committed:
    let env = decodeEnvelope(rec.envelopeBytes)
    if env.recordKind == rkStatement and committedStatement(env).kind in PolicyKinds:
      result.add (env, rec.index)
  result.sort(proc (a, b: (Envelope, uint64)): int = cmp(a[1], b[1]))

proc committedPolicy*(ev: SecurityEvidence): seq[Envelope] =
  ## The same statements without their positions.
  for (env, _) in ev.committedPolicyAt: result.add env

proc exportOffline*(fetch: Fetch; release: Digest32; trust: TrustConfig): seq[byte] =
  ## One self-contained file with the evidence closure of the release
  ## (spec §"Acceptance"): its bundle (lineage, blobs, key-log entries),
  ## the latest checkpoint, the committed lists (entry kind 7) with every
  ## record they name, the complete key logs of every author principal,
  ## and an inclusion proof for every manifest, committed record and
  ## key-log entry against that checkpoint.
  let base = fetchPolicySnapshot(fetch, trust)
  let cpSize = decodeStatement(base.checkpoint.body).treeSize
  let inner = readBundle(fetch.must("/v1/bundle/" & toHex(release)))
  var manifests: seq[Manifest]
  for v in inner.manifests: manifests.add v.manifest
  let ev = fetchEvidence(fetch, cpSize, authorPrincipals(base.owners, manifests))
  discard verifySecurityState(ev, trust)
  var entries: seq[(BundleEntryKind, seq[byte])]
  for e in inner.entries:
    if e.kind in {bekManifestEnvelope, bekBlob}:
      entries.add (e.kind, e.bytes)
  entries.add (bekStatementEnvelope, encodeEnvelope(ev.checkpoint))
  entries.add (bekCommittedList, encodeCommittedLists(Projection(
    policy: ev.policy, heads: ev.heads, owners: ev.owners)))
  proc carry(rec: LoggedRecord) =
    let env = decodeEnvelope(rec.envelopeBytes)
    let kind = if env.recordKind == rkKeyLogEntry: bekKeyLogEnvelope
               else: bekStatementEnvelope
    entries.add (kind, rec.envelopeBytes)
    entries.add (bekTransparencyProof, encodeProofRecord(ProofRecord(
      recordKind: env.recordKind, identity: envelopeIdentity(env),
      leafIndex: rec.index, treeSize: cpSize, path: rec.proof)))
  for rec in ev.committed: carry(rec)
  for log in ev.keyLogs:
    for rec in log: carry(rec)
  for v in inner.manifests:
    let hex = toHex(Digest32(v.id))
    let (index, treeSize, path) = decodeProof(fetch.must("/v1/release/" & hex & "/proof"))
    if treeSize != cpSize:
      refuse(rrNotLogged, "release proof is not against the exported checkpoint")
    entries.add (bekTransparencyProof, encodeProofRecord(ProofRecord(
      recordKind: rkManifest, identity: Digest32(v.id), leafIndex: index,
      treeSize: treeSize, path: path)))
  writeBundle(entries)

proc planFromOffline*(bundleBytes: openArray[byte]; release: Digest32;
                      trust: TrustConfig; now, maxAge: int64;
                      memory: SecurityMemory; baseLock: Digest32;
                      activeMembers: seq[Digest32] = @[];
                      allowStaleOffline = false; source = srcBundle;
                      grantedPermissions: seq[Permission] = @[];
                      admittedLicenses: seq[string] = @[]): PlanResult =
  ## Install planning with no network: everything comes from the bundle,
  ## every position is proven, and the result goes through the same gate
  ## as every other install path. A bundle missing any of the evidence
  ## closure is refused; nothing fills a gap from another source.
  ## `memory` is required: an old bundle is the easiest way to present a
  ## machine with a state from before a block it already knows.
  if memory.isNil:
    refuse(rrForbiddenContent, "offline planning needs the machine's monotonic security state")
  let b = readBundle(bundleBytes)
  var ev: SecurityEvidence
  var haveCheckpoint, haveLists = false
  for e in b.entries:
    case e.kind
    of bekStatementEnvelope:
      let env = decodeEnvelope(e.bytes)
      let st = try: decodeStatement(env.body)
               except RemixError: continue     # a committed one is read below
      if st.kind == skLogCheckpoint and st.subject in trust.logKeys:
        if haveCheckpoint:
          refuse(rrDuplicate, "an offline bundle carries one checkpoint per trusted log")
        ev.checkpoint = env
        haveCheckpoint = true
      elif st.kind == skLogCheckpoint:
        ev.upstreamCheckpoints.add env     # a trust anchor: no proof
      elif st.kind == skWitness:
        ev.witnesses.add env               # a trust anchor: no proof
    of bekCommittedList:
      if haveLists:
        refuse(rrDuplicate, "an offline bundle carries one set of committed lists")
      let p = decodeCommittedLists(e.bytes)
      ev.policy = p.policy
      ev.heads = p.heads
      ev.owners = p.owners
      haveLists = true
    else: discard
  if not haveCheckpoint:
    refuse(rrNotLogged, "offline bundle has no checkpoint from a trusted log")
  if not haveLists:
    refuse(rrIncompleteEvidence, "offline bundle has no committed lists")
  let cpSize = verifyCheckpoint(ev.checkpoint, trust.logKeys).treeSize
  var proofs: Table[(RecordKind, Digest32), ProofRecord]
  for e in b.entries:
    if e.kind == bekTransparencyProof:
      let p = decodeProofRecord(e.bytes)
      if p.treeSize == cpSize and (p.recordKind, p.identity) notin proofs:
        proofs[(p.recordKind, p.identity)] = p
  proc proofFor(kind: RecordKind; id: Digest32): ProofRecord =
    if (kind, id) in proofs: return proofs[(kind, id)]
    refuse(rrNotLogged, "offline bundle lacks an inclusion proof for a record")
  # Committed records and key logs, each with its proof. Key-log entries
  # are grouped by principal; a group without its genesis holds only an
  # unrelated principal's committed revocation, which is carried in the
  # committed list and replays nothing.
  var committedIds: HashSet[Digest32]
  for c in ev.policy: committedIds.incl c.identity
  var chains: OrderedTable[Digest32, seq[LoggedRecord]]
  for e in b.entries:
    if e.kind notin {bekStatementEnvelope, bekKeyLogEnvelope}: continue
    let env = decodeEnvelope(e.bytes)
    let id = envelopeIdentity(env)
    # Checkpoints and witness statements are trust anchors, verified under
    # configured keys and never by inclusion in the tree they attest.
    if env.recordKind == rkStatement and id notin committedIds:
      let st = try: decodeStatement(env.body)
               except RemixError: continue   # no effect; a committed one is read
      if st.kind in {skLogCheckpoint, skWitness}: continue
    let p = proofFor(env.recordKind, id)
    let rec = LoggedRecord(envelopeBytes: e.bytes, index: p.leafIndex, proof: p.path)
    if id in committedIds: ev.committed.add rec
    if env.recordKind == rkKeyLogEntry:
      let pid = entryPrincipal(decodeKeyLogEntry(env.body))
      chains.mgetOrPut(pid, @[]).add rec
  for _, chain in chains:
    var sorted = chain
    sorted.sort(proc (a, b: LoggedRecord): int = cmp(a.index, b.index))
    if decodeKeyLogEntry(decodeEnvelope(sorted[0].envelopeBytes).body).operation == klGenesis:
      ev.keyLogs.add sorted
  let snap = buildPolicySnapshot(ev, trust, maxAge, allowStaleOffline)
  var candidates: seq[Candidate]
  var ancestors: seq[LoggedRecord]
  for e in b.entries:
    if e.kind != bekManifestEnvelope: continue
    let v = decodeAndVerify(e.bytes)
    let p = proofFor(rkManifest, Digest32(v.id))
    let rec = LoggedRecord(envelopeBytes: e.bytes, index: p.leafIndex, proof: p.path)
    if Digest32(v.id) == release: candidates.add Candidate(record: rec)
    else: ancestors.add rec
  if candidates.len != 1:
    refuse(rrMissingBlob, "the requested release is not in the bundle")
  let blobs = b.entries
  planInstall(source, candidates, ancestors, snap, baseLock, now,
    blobs = proc (id: Digest32): (bool, seq[byte]) =
      for e in blobs:
        if e.kind == bekBlob and e.digest == id: return (true, e.bytes)
      (false, newSeq[byte]()),
    grantedPermissions = grantedPermissions, admittedLicenses = admittedLicenses,
    memory = memory, activeMembers = activeMembers)

# ---------------------------------------------------------------------------
# Release views: registry API data -> the shared visible-state input.
# ---------------------------------------------------------------------------

proc judgeAsGate(fetch: Fetch; accepted: AcceptedRelease; trust: TrustConfig;
                 view: var ReleaseView):
    tuple[security: SecurityState, authors: HashSet[Digest32]] =
  ## Whether the install gate refuses the release, judged as the gate does:
  ## the release and each of its ancestors is accepted on its own. Of
  ## several refusals the view shows one: a block before any other, and the
  ## release's own before an ancestor's.
  let release = Digest32(accepted.decision.id)
  let size = accepted.treeSize
  var manifests: seq[Manifest]
  var parents: Table[Digest32, seq[Digest32]]
  for v in accepted.bundle.manifests:
    manifests.add v.manifest
    parents[Digest32(v.id)] = v.manifest.parents
  var best = high(int)
  template offer(rank: int; body: untyped) =
    if rank < best:
      best = rank
      view.refused = true
      view.cause = bcNone
      body
  proc offer(view: var ReleaseView; id: Digest32; d: Decision) =
    if d.accepted: return
    let own = id == release
    offer((if d.blocked: 0 else: 2) + (if own: 0 else: 1)):
      view.refusal = d.reason
      if d.blocked:
        view.cause = if not own: bcAncestor elif d.byKey: bcAuthorKey else: bcRelease
        if not own: view.ancestor = id
  view.offer(release, accepted.decision)
  let owners = decodeOwners(fetch.must("/v1/owners/" & $size))
  let security = verifySecurityState(
    fetchEvidence(fetch, size, authorPrincipals(owners, manifests)), trust)
  for v in accepted.bundle.manifests:
    if Digest32(v.id) == release: continue
    let hex = toHex(Digest32(v.id))
    let (index, treeSize, path) = decodeProof(fetch.must("/v1/release/" & hex & "/proof"))
    if treeSize != size:
      refuse(rrNotLogged, "the proofs of a release and its ancestors are not against one checkpoint")
    view.offer(Digest32(v.id), acceptRelease(AcceptanceInput(security: security,
      release: LoggedRecord(envelopeBytes: fetch.must("/v1/release/" & hex),
                            index: index, proof: path))))
  let lineage = walkLineage(accepted.decision.id,
    proc (id: ReleaseId): (bool, seq[Digest32]) =
      (Digest32(id) in parents, parents.getOrDefault(Digest32(id))))
  if not lineage.isComplete:
    offer(4): view.refusal = rrIncompleteLineage
  result.security = security
  for m in manifests:
    for key in m.authors:
      let (known, principal) = security.ownerOf(key)
      if known: result.authors.incl principal

proc viewFor*(fetch: Fetch; release: Digest32; trust: TrustConfig;
              localPlatform: string): ReleaseView =
  ## Everything a surface needs to call `deriveStates` for one release:
  ## the gate's verdict on the release and its ancestors, the release's
  ## statements, supersession from its name's history, and
  ## platform compatibility. Both desktop and web build views only here.
  let accepted = fetchAndAccept(fetch, release, trust)
  let (security, authors) = judgeAsGate(fetch, accepted, trust, result)
  var taken: Table[Digest32, Statement]
    ## Reviews and vouches so far, for one that is withdrawn later.
  for b in decodeEnvelopeList(fetch.must("/v1/release/" & toHex(release) & "/statements")):
    let env = decodeEnvelope(b)
    let st =
      try: decodeStatement(env.body)
      except RemixError:
        inc result.notUnderstood
        continue
    case st.kind
    of skVerdict, skRevocation, skYank:
      continue     # below, from what the gate reads
    of skPublication, skLogCheckpoint, skWitness:
      continue
    else:
      # Personal statements were role-checked at admission and are
      # verified here again before they influence what a user sees.
      try:
        if verifiedSigners(env) != @[st.issuer]: continue
      except RemixError:
        continue
      # An author of the release or of an ancestor says nothing about it.
      if st.kind in {skReview, skVouch, skAttestedInference}:
        let (known, principal) = security.ownerOf(st.issuer)
        if known and principal in authors: continue
      # A later statement of the same issuer takes back the one it names.
      let named = taken.getOrDefault(st.supersedes)
      if named.kind == st.kind and named.issuer == st.issuer and named.subject == st.subject:
        let at = result.statements.find(named)
        if at >= 0: result.statements.delete at
      if st.kind in {skReview, skVouch}: taken[envelopeIdentity(env)] = st
      if st.isWithdrawal: continue
    result.statements.add st
  let m = accepted.manifest
  # Blocks, warnings and yanks count here exactly as at the gate: under
  # quorum, not lifted, and also when this version can't read them whole.
  let effective = effectiveStatements(security)
  var standing: HashSet[Digest32]
  for id in effective.policyBlocks(release, @[]): standing.incl id
  for id in effective.warnings(release): standing.incl id
  for id in effective.yanksOf(security, release, m.authors): standing.incl id
  for (env, _) in security.policyStatements & security.yanks:
    if envelopeIdentity(env) in standing: result.statements.add committedStatement(env)
  let slash = m.remixName.find('/')
  let (status, names) = fetch("/v1/name/" & m.remixName[0 ..< slash] & "/" &
                              m.remixName[slash + 1 .. ^1])
  if status == 200:
    let history = decodeNameFile(names)
    result.superseded = history.len > 0 and history[0] != release
  elif status != 404:
    refuse(rrMissingBlob, "read front returned " & $status & " for the history of " & m.remixName)
  if m.platforms.len > 0 and localPlatform notin m.platforms:
    result.incompatibleAxis = "platform"
