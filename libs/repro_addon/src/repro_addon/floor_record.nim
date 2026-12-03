## Re-establishing a lost sequence floor from the Evidence sink's record
## (ReproOS Add-On Mode spec §9.1, "The sequence floor"; threat model T2,
## G58; milestone A19).
##
## WHY. The agent's floor (``<target>.seq``, ``agent.sequenceStatePath``) is
## the only thing that keeps a validly signed, unexpired, OLDER manifest
## from applying again. A disk restore or a re-bootstrap can lose it, and an
## agent that read the lost floor as 0 would apply that older manifest. An
## agent enrolled for its target therefore refuses with ``aoFloorMissing``
## (``agent.floorMissing``) until the floor is written again from an
## authenticated source. This module is that source's two halves:
##
## * the Evidence zone (``repro-evidence-sink addon-floor``,
##   ``evidence_sink_cli``): every deploy-agent tick heartbeat carries the
##   floor the tick left (``floor``) and, since G57, a host evidence number
##   signed over the record's digest by the host's attestation key. The sink
##   exports the verified heartbeat of the host and target with the highest
##   floor, as the sink stored it (``renderFloorRecord``);
## * the host (``repro system addon floor-recover``, and bootstrap's
##   ``--floor-from``): the export is checked again -- the signature under
##   the host's attestation key, for the host id it names; the detector; the
##   target; the floor's value -- and only then is the floor written, never
##   lower than one already there (``raiseFloorTo``).
##
## THE EXPORT. Four lines, nothing else:
##
##     repro-addon-floor-record v1
##     host <the sink-stamped sender id, 64 hex>
##     sink-seq <the sink sequence it was stored at>
##     record <the record's sink encoding, hex>
##
## The record is the sink's own bytes; nothing of it needs to be trusted
## unverified. The host id is bound by the signature (its statement's
## ``host`` line, ``evidence_seq.seqStatement``): a record signed for one id
## does not verify for another. ``sink-seq`` is informational only (the
## sink's own sequence is not signed by anyone the host knows), and is
## reported, never used.
##
## WHAT IT CANNOT PROVE: freshness. The signature proves the host itself
## reported that floor at some time; it does not prove that no later tick
## reported a higher one. The sink exports the highest floor it holds for
## the host, so the exported value is fresh as long as the export reaches
## the host unaltered over the operator's channel; an older genuine record
## substituted on the way would yield a lower floor. Bootstrap and
## ``floor-recover`` never lower a floor that is still there, which bounds
## the damage to the case the floor is gone entirely. The producer-signed
## recovery response the spec names as the other source (§9.1) would close
## this; it is not built yet.

import std/[options, os, strutils]

import repro_peer_cache/evidence_record
import repro_deploy_agent/agent

import ./evidence_seq
import ./mutations

const
  FloorRecordHeader* = "repro-addon-floor-record v1"
  FloorField* = "floor"
    ## The tick heartbeat's field: the floor the tick left (``floorText``).
  AppliedSequenceField* = "appliedSequence"
    ## The tick heartbeat's applied sequence (the current generation's agent
    ## record); a floor's lower bound in a heartbeat that has no ``floor``.
  TickDetectorName* = "addon-agent-tick"
    ## The detector of the records a floor is recovered from:
    ## ``evidence.edAgentTick`` (not imported, so the Evidence zone's sink
    ## can use this module without the host's record writer).

type
  FloorRecordError* = object of CatchableError
    ## An export that is not one, or one that does not verify. Nothing was
    ## written.

  FloorRecord* = object
    hostId*: string            ## the sink-stamped sender id (64 hex)
    sinkSeq*: uint64           ## informational, never trusted
    body*: seq[byte]           ## the record as the sink stored it
    record*: EvidenceRecord

  FloorVerdict* = object
    value*: uint64             ## the floor the record reports
    evidenceSeq*: uint64       ## the record's verified evidence number

  FloorRaise* = object
    previous*: Option[uint64]  ## the floor that was there, if any
    floor*: uint64             ## the floor there now
    wrote*: bool               ## false: the floor there was already as high

proc toHexText(b: openArray[byte]): string =
  const digits = "0123456789abcdef"
  for x in b:
    result.add(digits[int(x) shr 4])
    result.add(digits[int(x) and 15])

proc renderFloorRecord*(hostId: string; sinkSeq: uint64;
                        body: openArray[byte]): string =
  FloorRecordHeader & "\nhost " & hostId & "\nsink-seq " & $sinkSeq &
    "\nrecord " & toHexText(body) & "\n"

proc parseFloorRecord*(text: string): FloorRecord =
  ## The export ``renderFloorRecord`` writes, strictly: its four lines in
  ## order, a 64-hex host id, a decimal sink sequence and a record that
  ## decodes. Raises ``FloorRecordError``.
  var lines: seq[string]
  for l in text.strip(leading = false).splitLines(): lines.add(l)
  if lines.len != 4 or lines[0] != FloorRecordHeader:
    raise newException(FloorRecordError, "not a floor record export (" &
      FloorRecordHeader & ", then host, sink-seq and record lines)")
  proc value(line, key: string): string =
    if not line.startsWith(key & " "):
      raise newException(FloorRecordError, "expected a " & key & " line, " &
        "not: " & line[0 ..< min(line.len, 40)])
    line[key.len + 1 .. ^1]
  result.hostId = value(lines[1], "host").toLowerAscii()
  if result.hostId.len != 64 or not result.hostId.allCharsInSet(HexDigits):
    raise newException(FloorRecordError, "the host id is not 64 hex")
  let s = value(lines[2], "sink-seq")
  if s.len == 0 or s.len > 20 or not s.allCharsInSet(Digits):
    raise newException(FloorRecordError, "the sink sequence is not a number")
  try: result.sinkSeq = parseBiggestUInt(s).uint64
  except ValueError:
    raise newException(FloorRecordError, "the sink sequence is out of range")
  let hex = value(lines[3], "record")
  if hex.len == 0 or hex.len mod 2 != 0 or not hex.allCharsInSet(HexDigits):
    raise newException(FloorRecordError, "the record is not hex")
  result.body = newSeq[byte](hex.len div 2)
  for i in 0 ..< result.body.len:
    result.body[i] = byte(parseHexInt(hex[2 * i .. 2 * i + 1]))
  try: result.record = decodeEvidenceRecord(result.body)
  except CatchableError as e:
    raise newException(FloorRecordError, "the record does not decode: " &
      e.msg)

proc hasField(r: EvidenceRecord; name: string): bool =
  for (k, _) in r.fields:
    if k == name: return true

proc decimal(s: string): Option[uint64] =
  if s.len == 0 or s.len > 20 or not s.allCharsInSet(Digits): return
  try: some(parseBiggestUInt(s).uint64)
  except ValueError: none(uint64)

proc floorValueOf*(r: EvidenceRecord): tuple[ok: bool; value: uint64;
                                            why: string] =
  ## The floor a tick heartbeat reports: its ``floor`` field, which must be
  ## a decimal (a tick that found its floor ``missing`` or ``unreadable``
  ## reports none). A heartbeat from an engine older than G58 has no such
  ## field; its ``appliedSequence`` -- the sequence of the generation the
  ## host was on, which is never above the floor -- is the lower bound it
  ## does report.
  if r.hasField(FloorField):
    let v = decimal(r.field(FloorField))
    if v.isNone:
      return (false, 0'u64, "the tick reported its floor as " &
        r.field(FloorField) & ", not a number")
    return (true, v.get, "")
  let v = decimal(r.field(AppliedSequenceField))
  if v.isNone:
    return (false, 0'u64, "the tick reported no floor and no applied sequence")
  (true, v.get, "")

proc floorCarrierRefusal*(r: EvidenceRecord; target: string): string =
  ## Why ``r`` is not a record a floor of ``target`` is taken from, or "":
  ## it must be a deploy-agent tick heartbeat for exactly that target.
  if r.detector != TickDetectorName or r.category != ecHeartbeat:
    return "the record is a " & r.detector & " " & $r.category &
      " record, not a deploy-agent tick heartbeat"
  if r.field("target") != target:
    return "the record is for target " & r.field("target") & ", not " & target
  ""

proc verifyFloorRecord*(fr: FloorRecord; target: string;
                        keys: openArray[string]): FloorVerdict =
  ## ``fr``'s floor for ``target``, once its evidence number verifies under
  ## one of ``keys`` (the host's attestation keys) for the host id it names,
  ## it is a tick heartbeat of ``target``, and its floor parses. Raises
  ## ``FloorRecordError`` naming the first check that failed.
  let refusal = floorCarrierRefusal(fr.record, target)
  if refusal.len > 0: raise newException(FloorRecordError, refusal)
  when mutated("floor-recovery-unverified"):
    # FALSIFYING BUILD: the record's word is taken without its signature.
    result.evidenceSeq = seqOf(fr.record).n
  else:
    let v = verifyEvidenceSeq(fr.record, [fr.hostId], keys)
    if not v.ok:
      raise newException(FloorRecordError, "the record's evidence number " &
        "does not verify for host " & fr.hostId & ": " & v.why)
    result.evidenceSeq = v.n
  let f = floorValueOf(fr.record)
  if not f.ok: raise newException(FloorRecordError, f.why)
  result.value = f.value

# ---------------------------------------------------------------------------
# The host side: writing the floor.
# ---------------------------------------------------------------------------

proc existingFloor*(cfg: AgentConfig): tuple[present: bool; value: uint64] =
  ## The floor at ``sequenceStatePath(cfg)``: absent, or its value. Raises
  ## ``FloorRecordError`` for one that is there and does not read (empty,
  ## not a number, not a file): it is never overwritten by a recovery,
  ## whose value might be lower than what it held.
  let path = sequenceStatePath(cfg)
  if not (fileExists(path) or symlinkExists(path) or dirExists(path)):
    return
  if symlinkExists(path) or dirExists(path):
    # Not the agent's own record (it writes a regular file by rename): a
    # dangling link or a directory would otherwise read as 0, and a link to
    # a file would be read through.
    raise newException(FloorRecordError, "the floor " & path & " is a " &
      "link or a directory, not a floor file; it is left as it is: " &
      "remove it, then re-establish it")
  var plain = cfg
  plain.floorRequired = false
  try:
    result = (true, readLastAppliedSequence(plain))
  except CatchableError as e:
    raise newException(FloorRecordError, "the floor " & path & " is there " &
      "and unreadable (" & e.msg & "); it is left as it is: remove it, " &
      "then re-establish it")

proc raiseFloorTo*(cfg: AgentConfig; value: uint64): FloorRaise =
  ## Make the floor at least ``value``: write it when there is none or the
  ## one there is lower, durably (``writeStateFileDurably``); keep the one
  ## there, unwritten, when it is as high or higher. A floor never moves
  ## down (spec §9.1). Raises ``FloorRecordError`` for an unreadable floor.
  let cur = existingFloor(cfg)
  if cur.present: result.previous = some(cur.value)
  when mutated("floor-recovery-lowers-floor"):
    # FALSIFYING BUILD: the recovered value is written whatever was there.
    writeLastAppliedSequence(cfg, value)
    return FloorRaise(previous: result.previous, floor: value, wrote: true)
  if cur.present and cur.value >= value:
    result.floor = cur.value
    return
  writeLastAppliedSequence(cfg, value)
  result.floor = value
  result.wrote = true

proc recoverFloor*(cfg: AgentConfig; exportText: string;
                   keys, boundHostIds: openArray[string]):
    tuple[record: FloorRecord; verdict: FloorVerdict; raised: FloorRaise] =
  ## Verify the export and raise ``cfg``'s floor to its value. With
  ## ``boundHostIds`` non-empty the export must name one of them (the
  ## host's own sink credential id); empty, the id the export names is the
  ## one the signature is checked for (an operator gave the key that goes
  ## with it). Raises ``FloorRecordError``, having written nothing, when any
  ## check fails.
  result.record = parseFloorRecord(exportText)
  if boundHostIds.len > 0 and result.record.hostId notin boundHostIds:
    raise newException(FloorRecordError, "the record is host " &
      result.record.hostId & "'s, not this host's (" &
      boundHostIds.join(", ") & ")")
  result.verdict = verifyFloorRecord(result.record, cfg.target, keys)
  result.raised = raiseFloorTo(cfg, result.verdict.value)
