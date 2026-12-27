## An in-process transparency log with the registrar's projection.
##
## The smallest honest log: records appended in order, checkpoints signed
## over the security-state commitments `projectRecords` computes, and the
## evidence a client is served, built from the same bytes. Tests, tools
## and single-user private logs (spec §"Acceptance", "Private releases")
## use it; the registry double computes the same projection over its own
## leaves.

import std/algorithm

import ./types
import ./identity
import ./codec
import ./verify
import ./translog
import ./statements
import ./security
import ../../../repro_peer_cache/src/repro_peer_cache/auth as peerAuth

type
  LocalLog* = object
    log*: MerkleLog
    records*: seq[seq[byte]]
      ## Envelope bytes by position.
    key*: PeerKeypair

proc initLocalLog*(key: PeerKeypair): LocalLog =
  LocalLog(key: key)

proc size*(l: LocalLog): int = l.log.size

proc append*(l: var LocalLog; env: Envelope): uint64 =
  ## Append a leaf, duplicates included: deduplication is the registrar's
  ## admission rule, and readers must cope with a log that skips it.
  let bytes = encodeEnvelope(env)
  let pos = l.log.append(logLeaf(env.recordKind, envelopeIdentity(env), bytes))
  l.records.add bytes
  uint64(pos)

proc projection*(l: LocalLog; size = -1): Projection =
  projectRecords(l.records, if size < 0: l.size else: size)

proc checkpoint*(l: LocalLog; size = -1; issuedAt = 0'i64;
                 extraScope: seq[string] = @[]): Envelope =
  ## A checkpoint of the first `size` leaves, committing to their
  ## projection; `extraScope` carries what is not committed state, such as
  ## a mirror's upstream anchors.
  let n = if size < 0: l.size else: size
  var scope = securityScope(l.projection(n)) & extraScope
  scope.sort(cmp)
  result = newStatementEnvelope(Statement(kind: skLogCheckpoint,
    subjectKind: sbLog, subject: Digest32(keyIdOf(l.key)), treeSize: uint64(n),
    rootHash: l.log.root(n), scope: scope,
    issuedAt: uint64(max(issuedAt, 0))))
  result.signEnvelope(l.key)

proc treeSizeOf(cp: Envelope): int = int(decodeStatement(cp.body).treeSize)

proc logged*(l: LocalLog; pos: uint64; cp: Envelope): LoggedRecord =
  LoggedRecord(envelopeBytes: l.records[pos], index: pos,
               proof: l.log.inclusionProof(int(pos), treeSizeOf(cp)))

proc evidence*(l: LocalLog; cp: Envelope; principals: seq[Digest32] = @[];
               allPrincipals = true): SecurityEvidence =
  ## Everything an honest source serves for `cp`: the committed lists,
  ## every committed record with its proof, and the complete key logs of
  ## `principals` (of every principal when `allPrincipals`).
  let n = treeSizeOf(cp)
  let p = l.projection(n)
  result = SecurityEvidence(checkpoint: cp, policy: p.policy, heads: p.heads,
                            owners: p.owners)
  for e in p.policy:
    result.committed.add l.logged(e.position, cp)
  var wanted = principals
  if allPrincipals:
    wanted = @[]
    for h in p.heads: wanted.add h.principal
  for principal in wanted:
    var log: seq[LoggedRecord]
    for pos in keyLogOf(l.records, n, principal):
      log.add l.logged(pos, cp)
    result.keyLogs.add log

proc state*(l: LocalLog; trust: TrustConfig; size = -1; issuedAt = 0'i64): SecurityState =
  ## The verified state an honest source's evidence yields.
  verifySecurityState(l.evidence(l.checkpoint(size, issuedAt)), trust)
