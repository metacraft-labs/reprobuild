## Mirror synchronisation (`Remix-Registry.md` §"Federation and mirrors
## (M7)").
##
## A mirror is a second registry. `MirrorSync` plays the part of an intake
## for it: it pulls from the upstream read front, verifies everything
## offline against the upstream log key, and delivers the very same record
## bytes into the mirror's own Boundary spool, so the mirror re-logs them
## under its own key without changing any identity. Policy statements are
## copied into the mirror's Interior-only policy inbox.
##
## Before every round it demands a consistency proof from the last
## upstream checkpoint it accepted. A log that cannot produce one has
## rewritten history or is showing this mirror a different view; the round
## stops and the evidence is kept.

import std/[algorithm, os, sequtils, sets, strutils, tables]

import repro_remix

import ./boundary
import ./registrar
import ./client
import ./index

type
  SyncOutcome* = enum
    soSynced
    soNothingNew
    soSplitView
      ## Upstream's checkpoint is not consistent with the last one accepted.

  MirrorSync* = ref object
    upstream*: Fetch
    upstreamTrust*: TrustConfig
    spool: Spool
    policyInbox: string
    logDir: string
      ## The mirror's own log, as its registrar keeps it on disk.
    loggedPolicy: seq[Digest32]
    logRead: int
      ## The policy statements among the first `logRead` records of it.
    policySettled: bool
      ## The mirror has logged every statement of the last checkpoint.
    curate*: proc (e: IndexEntry): bool
      ## Which releases to carry; nil = all. Curation drops releases, never
      ## policy statements.
    copyPolicy*: bool
      ## True for every honest mirror. Exists so tests can build the
      ## dishonest one whose omission clients must detect.
    lastCheckpoint*: Envelope
    haveLast: bool
    statePath: string
      ## The last accepted upstream checkpoint, kept on disk so that a
      ## restarted mirror still demands consistency with it.
    delivered: Table[Digest32, bool]
    evidence*: seq[(Envelope, Envelope)]
      ## Checkpoint pairs that failed consistency.

proc newMirrorSync*(upstream: Fetch; upstreamTrust: TrustConfig;
                    mirrorRoot: string): MirrorSync =
  let cfg = registrar.RegistrarConfig(spoolDir: mirrorRoot / "boundary" / "spool",
    policyInbox: mirrorRoot / "interior" / "policy-inbox")
  createDir(cfg.policyInbox)
  result = MirrorSync(upstream: upstream, upstreamTrust: upstreamTrust,
    spool: initSpool(cfg.spoolDir), policyInbox: cfg.policyInbox,
    logDir: mirrorRoot / "interior" / "data" / "log",
    copyPolicy: true, statePath: mirrorRoot / "interior" / "mirror-upstream-checkpoint")
  if fileExists(result.statePath):
    let s = readFile(result.statePath)
    var b = newSeq[byte](s.len)
    for i, c in s: b[i] = byte(ord(c))
    result.lastCheckpoint = decodeEnvelope(b)
    result.haveLast = true

proc deliver(m: MirrorSync; t: MessageType; payload: seq[byte]) =
  discard m.spool.deliver("mirror-sync", encodeMessage(BoundaryMessage(
    msgType: t, intake: "mirror-sync", rateKey: "mirror-sync", payload: payload)))

proc must(f: Fetch; path: string): seq[byte] =
  let (status, body) = f(path)
  if status != 200:
    refuse(rrMissingBlob, "upstream returned " & $status & " for " & path)
  body

proc readLoggedPolicy(m: MirrorSync) =
  ## Take in what the mirror's registrar has logged since the last look.
  while true:
    let path = m.logDir / align($m.logRead, 12, '0')
    if not fileExists(path): return
    let s = readFile(path)
    var b = newSeq[byte](s.len)
    for i, c in s: b[i] = byte(ord(c))
    let env = decodeEnvelope(b)
    if env.recordKind == rkStatement and isCommittedKind(env.body) and
       committedStatement(env).kind in PolicyKinds:
      m.loggedPolicy.add statementId(env)
    inc m.logRead

proc carryPolicy(m: MirrorSync; size: int) =
  ## Hand the policy statements of the upstream's checkpoint at `size` to
  ## the mirror's registrar, each with its position in the upstream's log.
  ## Whether a later statement lifts a block depends on their order, so the
  ## mirror's log must hold them in the upstream's: what it has logged has
  ## to be the beginning of the upstream's list. If it isn't, nothing is
  ## mirrored, because a log can't be put in order afterwards.
  if not m.copyPolicy: return
  # The snapshot is verified: each position is proven against the checkpoint.
  let policy = committedPolicyAt(fetchPolicySnapshot(m.upstream, m.upstreamTrust, size))
  # The registrar refuses what this version can't read and what its policy
  # keys don't confirm, also when a key that it doesn't know signed besides
  # enough known ones. Without this, such a block would be dropped on the
  # way, and the mirror would offer what the upstream blocks.
  for (p, _) in policy:
    try: discard verifyQuorum(p, m.upstreamTrust.policyKeys, m.upstreamTrust.policyThreshold)
    except RemixError as e:
      refuse(e.reason, "this mirror can't confirm the upstream's committed statement " &
        toHex(statementId(p)) & ", so nothing is mirrored; the upstream may have a newer " &
        "version or newer policy keys: " & e.msg)
  let order = policy.mapIt(statementId(it[0]))
  # An earlier version named the files after the statement alone. Those are
  # fetched again.
  for id in order: removeFile(m.policyInbox / (toHex(id) & ".stmt"))
  m.readLoggedPolicy()
  # The mirror's operator can have logged statements of its own besides.
  let upstreams = toHashSet(order)
  let logged = m.loggedPolicy.filterIt(it in upstreams)
  for i, id in logged:
    if order[i] != id:
      refuse(rrForbiddenContent, "the mirror's log doesn't hold the upstream's policy " &
        "statements in the upstream's order, first at " & toHex(id) & ", so nothing is " &
        "mirrored; the mirror has to be filled again from an empty log")
  for (p, position) in policy[logged.len .. ^1]:
    let bytes = encodeEnvelope(p)
    var s = newString(bytes.len)
    for i, b in bytes: s[i] = char(b)
    let name = policyFileName(position, statementId(p))
    writeFile(m.policyInbox / (name & ".tmp"), s)
    moveFile(m.policyInbox / (name & ".tmp"), m.policyInbox / name)
  m.policySettled = logged.len == policy.len

proc sync*(m: MirrorSync): SyncOutcome =
  let cpEnv = decodeEnvelope(m.upstream.must("/v1/checkpoint/latest"))
  let cp = verifyCheckpoint(cpEnv, m.upstreamTrust.logKeys)
  if cp.treeSize > uint64(high(int)):
    refuse(rrBound, "the upstream names an impossible tree size")
  if m.haveLast:
    let last = verifyCheckpoint(m.lastCheckpoint, m.upstreamTrust.logKeys)
    if cp.treeSize < last.treeSize:
      m.evidence.add (m.lastCheckpoint, cpEnv)
      return soSplitView
    if cp.treeSize == last.treeSize:
      if cp.rootHash != last.rootHash or
         committedState(decodeStatement(cpEnv.body)) !=
           committedState(decodeStatement(m.lastCheckpoint.body)):
        m.evidence.add (m.lastCheckpoint, cpEnv)
        return soSplitView
      # The last round's statements may not be logged yet, or an earlier
      # version may have left them without their places.
      if not m.policySettled: m.carryPolicy(int(cp.treeSize))
      return soNothingNew
    let (status, body) = m.upstream("/v1/consistency/" & $last.treeSize & "/" & $cp.treeSize)
    var ok = false
    if status == 200:
      let (_, _, path) = decodeProof(body)
      ok = checkConsistency(last, cp, path)[0]
    if not ok:
      m.evidence.add (m.lastCheckpoint, cpEnv)
      return soSplitView
  # Policy first: a mirror must never carry a release without the policy
  # that applies to it.
  m.policySettled = false
  m.carryPolicy(int(cp.treeSize))
  let snapshot = decodeIndex(m.upstream.must("/v1/index/" & $cp.treeSize))
  for e in snapshot.entries:
    if e.release in m.delivered: continue
    if not m.curate.isNil and not m.curate(e): continue
    let accepted = fetchAndAccept(m.upstream, e.release, m.upstreamTrust)
    # A mirror replicates the log; a block is enforced where a release is
    # installed, and the mirror carries the block with it. Anything else
    # that fails acceptance is not carried.
    if not accepted.decision.accepted and
       accepted.decision.reason != rrBlockedByPolicy: continue
    # Key logs in chain order, then blobs, then manifests ancestors-first,
    # each as the exact upstream bytes. (Bundle entries are sorted by
    # digest, which is neither order.)
    var keyLogs: seq[(uint64, Digest32, seq[byte])]
    for be in accepted.bundle.entries:
      if be.kind == bekKeyLogEnvelope and be.digest notin m.delivered:
        let entry = decodeKeyLogEntry(decodeEnvelope(be.bytes).body)
        keyLogs.add (entry.sequence, be.digest, be.bytes)
    keyLogs.sort(proc (a, b: (uint64, Digest32, seq[byte])): int = cmp(a[0], b[0]))
    for (_, digest, bytes) in keyLogs:
      m.deliver(mtSubmitRelease, bytes)
      m.delivered[digest] = true
    for be in accepted.bundle.entries:
      if be.kind == bekBlob and be.digest notin m.delivered:
        m.deliver(mtSubmitBlob, be.bytes)
        m.delivered[be.digest] = true
    var pending: seq[(Digest32, seq[Digest32], seq[byte])]
    for be in accepted.bundle.entries:
      if be.kind == bekManifestEnvelope:
        let v = decodeAndVerify(be.bytes)
        if Digest32(v.id) notin m.delivered:
          pending.add (Digest32(v.id), v.manifest.parents, be.bytes)
    while pending.len > 0:
      var progressed = false
      var rest: seq[(Digest32, seq[Digest32], seq[byte])]
      for (id, parents, bytes) in pending:
        var ready = true
        for p in parents:
          if p notin m.delivered: ready = false
        if ready:
          m.deliver(mtSubmitRelease, bytes)
          m.delivered[id] = true
          progressed = true
        else:
          rest.add (id, parents, bytes)
      if not progressed:
        refuse(rrIncompleteLineage, "bundle lineage does not close")
      pending = rest
  m.lastCheckpoint = cpEnv
  m.haveLast = true
  let bytes = encodeEnvelope(cpEnv)
  var s = newString(bytes.len)
  for i, b in bytes: s[i] = char(b)
  writeFile(m.statePath & ".tmp", s)
  moveFile(m.statePath & ".tmp", m.statePath)
  soSynced
