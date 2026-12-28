## Witnesses (spec §"Statements", `witness`; §"Transparency log").
##
## A witness watches a log and attests its checkpoints in separate signed
## statements: `append-only` when the checkpoint extends the last one it
## attested, and `projection` when it replayed the leaves up to
## `treeSize` and found the checkpoint's root and its `policy`, `keys` and
## `owners` commitments equal to what the leaves give. A registrar that
## signs the true root over a projection of its own making is refused a
## `projection` attestation, which is how a trust configuration that
## requires one catches it.

import std/[algorithm, strutils]

import ./types
import ./identity
import ./codec
import ./verify
import ./translog
import ./statements
import ./security
import ../../../repro_peer_cache/src/repro_peer_cache/auth as peerAuth

proc newWitnessStatement*(cp: Envelope; key: PeerKeypair; scope: seq[string]): Envelope =
  var sc = scope
  sc.sort(cmp)
  result = newStatementEnvelope(Statement(kind: skWitness, subjectKind: sbStatement,
    subject: envelopeIdentity(cp), issuer: Digest32(keyIdOf(key)), scope: sc))
  result.signEnvelope(key)

proc rootOf(records: openArray[seq[byte]]; size: int): Digest32 =
  var log: MerkleLog
  for i in 0 ..< size:
    let env = decodeEnvelope(records[i])
    discard log.append(logLeaf(env.recordKind, envelopeIdentity(env), records[i]))
  log.root()

proc projectionMatches*(records: openArray[seq[byte]]; cp: Envelope): bool =
  ## Whether the leaves give the checkpoint's root and commitments.
  let st = decodeStatement(cp.body)
  if st.kind != skLogCheckpoint or st.treeSize > uint64(records.len): return false
  let n = int(st.treeSize)
  if rootOf(records, n) != st.rootHash: return false
  # What it can't read may belong into the lists.
  for i in 0 ..< n:
    let env = decodeEnvelope(records[i])
    if env.recordKind == rkStatement and not outsideList(env.body): return false
  var mine: seq[string]
  for item in securityScope(projectRecords(records, n)): mine.add item
  var theirs: seq[string]
  for item in st.scope:
    if item.startsWith(PolicyScopePrefix) or item.startsWith(KeysScopePrefix) or
       item.startsWith(OwnersScopePrefix):
      theirs.add item
  theirs.sort(cmp)
  mine == theirs

proc attest*(key: PeerKeypair; records: openArray[seq[byte]]; cp: Envelope;
             trustedLog: Digest32; last: Envelope = Envelope()): (bool, Envelope) =
  ## An honest witness over leaves it fetched itself (`/v1/leaves/`).
  ## `append-only` when `last` (the previous checkpoint it attested, if
  ## any) is a prefix of the same leaves; `projection` when the
  ## commitments match the leaves. Attests nothing when the root does not.
  let c = verifyCheckpoint(cp, @[trustedLog])
  if c.treeSize > uint64(records.len) or rootOf(records, int(c.treeSize)) != c.rootHash:
    return (false, Envelope())
  var scope: seq[string]
  if last.body.len == 0:
    scope.add "append-only"
  else:
    let p = verifyCheckpoint(last, @[trustedLog])
    if p.treeSize <= c.treeSize and rootOf(records, int(p.treeSize)) == p.rootHash:
      scope.add "append-only"
  if scope.len == 0:
    return (false, Envelope())          # `projection` alone says too little
  if projectionMatches(records, cp):
    scope.add "projection"
  (true, newWitnessStatement(cp, key, scope))
