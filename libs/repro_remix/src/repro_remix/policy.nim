## Policy commitments, freshness and proof records
## (`Remix-Registry.md` §"Policy commitments and freshness").
##
## The commitments themselves and their verification are in
## `security.nim`. A client's policy snapshot is valid only when the
## evidence it was handed matches the checkpoint's commitments and the
## checkpoint is fresh, so a source that withholds a revocation is caught
## either as stale or as inconsistent.

import std/[algorithm, strutils]

import ssz_serialization

import ./types
import ./identity
import ./codec
import ./verify
import ./statements
import ./keylog
import ./acceptance
import ./install

type
  ProofRecord* = object
    ## An inclusion proof for one logged record, carried in offline
    ## bundles as entry kind 5.
    recordKind*: RecordKind
    identity*: Digest32
    leafIndex*: uint64
    treeSize*: uint64
    path*: seq[Digest32]

  ProofRecordW = object
    recordKind: uint8
    identity: Digest32
    leafIndex: uint64
    treeSize: uint64
    path: List[Digest32, 64]

proc buildPolicySnapshot*(ev: SecurityEvidence; trust: TrustConfig;
                          maxAgeSeconds: int64;
                          allowStaleOffline = false): PolicySnapshot =
  ## Verify served security evidence (spec §"Acceptance", rules 4 and 5)
  ## into the snapshot the gate consults. Freshness is judged by the gate
  ## against the checkpoint's signed `issuedAt`.
  PolicySnapshot(security: verifySecurityState(ev, trust),
    maxAgeSeconds: maxAgeSeconds, allowStaleOffline: allowStaleOffline)

proc missingPolicy*(mirror, upstream: seq[Envelope]): seq[Digest32] =
  ## Upstream policy statements the mirror does not carry: each one is
  ## missing-revocation evidence against the mirror.
  var have: seq[Digest32]
  for e in mirror: have.add statementId(e)
  for e in upstream:
    let id = statementId(e)
    if id notin have: result.add id

proc encodeProofRecord*(p: ProofRecord): seq[byte] =
  SSZ.encode(ProofRecordW(recordKind: uint8(ord(p.recordKind)), identity: p.identity,
    leafIndex: p.leafIndex, treeSize: p.treeSize, path: List[Digest32, 64].init(p.path)))

proc decodeProofRecord*(b: openArray[byte]): ProofRecord =
  var w: ProofRecordW
  try:
    w = SSZ.decode(b, ProofRecordW)
  except SerializationError as e:
    refuse(rrMalformed, "proof record: " & e.msg)
  if w.recordKind < 1 or w.recordKind > uint8(ord(RecordKind.high)):
    refuse(rrUnknownVocabulary, "proof record kind")
  ProofRecord(recordKind: RecordKind(w.recordKind), identity: w.identity,
    leafIndex: w.leafIndex, treeSize: w.treeSize, path: asSeq(w.path))
