## The `RBSG` ("Reprobuild System Generation") per-generation envelope
## (M69 Phase B — System-Profile-And-Infra-Apply.md "State Directory").
##
## The system state directory mirrors the home state dir's slim shape:
## a small pointer envelope per generation, `current` marking the
## active one, no `history.bin`. Phase A committed a generation
## DIRECTORY and its `log/apply.log`; Phase B adds the per-generation
## envelope (`generations/<id>/pointer.bin`) the spec's layout names —
## so `repro system history` can enumerate generations and
## `repro system rollback` can re-apply a prior generation's
## `system.nim`.
##
## The envelope carries the `system.nim` text the generation applied:
## the system intent layer is per-host and not synced, and the system
## state dir has no CAS, so the profile text is embedded directly
## (it is small — a handful of resource stanzas).
##
## On-disk shape (little-endian throughout), modelled on the M62 RBPT
## and the M69 RBIP / RBSL envelopes:
##
##   offset 0  : magic            4 bytes ASCII "RBSG"
##   offset 4  : schemaVersion    u16 LE
##   offset 6  : bodyLength       u32 LE
##   offset 10 : body             bodyLength bytes
##   trailing  : checksum         32 bytes BLAKE3-256
##   trailing  : hostTag          32 bytes HMAC-SHA256 (schema 3 only)
##
## Body field order (audited, NO extras):
##
##   1. generationId        length-prefixed UTF-8
##   2. activationTimestamp i64 LE (unix epoch seconds)
##   3. hostIdentity        length-prefixed UTF-8
##   4. planId              length-prefixed UTF-8
##   5. profileDigestHex    length-prefixed UTF-8 (BLAKE3 hex)
##   6. profileText         length-prefixed UTF-8 (the applied system.nim)
##   7. appliedCount        u32 LE
##   8. noOpCount           u32 LE
##   9. previousGenerationId length-prefixed UTF-8 (schema 2 only; the
##                          generation `current` named when this one was
##                          committed, "" for the first)
##
## Schema 2 added field 9. It is an input to the generation id, so two
## commits within one second get distinct ids (reprobuild-pm issue
## 2026-10-18-system-generation-ids-collide-within-one-second), and it
## orders generations whose whole-second `activationTimestamp`s tie. The
## reader accepts schema 1 (no field 9, read as "") so generations written
## by earlier builds stay listed.
##
## Schema 3 keeps schema 2's body and checksum and appends a host tag: the
## HMAC-SHA256, under this host's generation key (`generation_key`), of
## everything before the checksum. The checksum detects damage but says
## nothing about which host wrote the file; the tag says this host did.
## `writeGenerationEnvelope` always writes schema 3. A
## reader that holds the key sets `hostRecorded` when the tag verifies and
## the envelope names the directory it sits in. Only such a generation is
## re-applied by a rollback: `resolveGenerationId` picks the default target
## among them, and `runSystemRollback` refuses any other. Envelopes of
## schema 1 and 2, written before the tag existed, stay listed in the
## history but are not re-applied: nothing tells them apart from one another
## account put there.
##
## The writer / reader are STRICT — extra body bytes, a bad checksum,
## or an unsupported schema version fail closed via `EPlanCorrupt`
## (the system-scope corrupt-envelope error; an envelope is an
## envelope).

import std/[algorithm, os, strutils]
when defined(posix):
  import std/posix

import blake3
import repro_core
from repro_core/private_state import ensurePrivateDir
when defined(posix):
  from repro_core/private_state import openPrivateFile, writeAllFd
when defined(windows):
  # POSIX writes these markers itself, with temp names add-on recovery knows.
  from repro_core/durable_replace import replaceFileDurably,
    removeStaleDurableTemps

import ./errors
import ./generation_key
import ./state_dir

export generation_key

const
  GenMagic* = "RBSG"
  GenSchemaVersion*: uint16 = 3
    ## Written by `writeGenerationEnvelope`: schema 2 plus the host tag.
  GenSchemaVersionUntagged*: uint16 = 2
    ## Readable, and what `encodeGeneration` produces without a key; never
    ## written to a state directory.
  GenSchemaVersionV1: uint16 = 1
    ## Readable, never written: carries no `previousGenerationId`.
  GenHeaderSize = 4 + 2 + 4
  GenTrailerSize = 32

type
  GenerationEnvelope* = object
    ## In-memory view of an `RBSG` generation envelope.
    schemaVersion*: uint16
    generationId*: string
    activationTimestamp*: int64
    hostIdentity*: string
    planId*: string
    profileDigestHex*: string
    profileText*: string
    appliedCount*: int
    noOpCount*: int
    previousGenerationId*: string
      ## The generation `current` named when this one was committed ("" for
      ## the first generation of a state dir, and for schema-1 envelopes).
    hostRecorded*: bool
      ## Set by the reader, never encoded: the envelope carries a host tag
      ## that verifies under this host's generation key, and (when read
      ## from a state directory) names the generation directory it is in.

  GenerationRecord* = object
    ## One enumerated system-scope generation. `isActive` is true when
    ## `current` points at this generation.
    generationId*: string
    pointerPath*: string
    envelope*: GenerationEnvelope
    isActive*: bool

# ---------------------------------------------------------------------------
# Encode.
# ---------------------------------------------------------------------------

proc encodeBody(env: GenerationEnvelope): seq[byte] =
  result.writeString(env.generationId)
  result.writeU64Le(uint64(env.activationTimestamp))
  result.writeString(env.hostIdentity)
  result.writeString(env.planId)
  result.writeString(env.profileDigestHex)
  result.writeString(env.profileText)
  result.writeU32Le(uint32(env.appliedCount))
  result.writeU32Le(uint32(env.noOpCount))
  result.writeString(env.previousGenerationId)

proc encodeGeneration*(env: GenerationEnvelope;
                       hostKey: openArray[byte] = []): seq[byte] =
  ## Serialize a generation envelope to RBSG bytes. Deterministic for
  ## a fixed input. With `hostKey` the bytes are schema 3, tagged under
  ## that key; without, schema 2 (no tag).
  let body = encodeBody(env)
  result = newSeqOfCap[byte](GenHeaderSize + body.len + GenTrailerSize +
    GenerationTagSize)
  for ch in GenMagic:
    result.add(byte(ord(ch)))
  result.writeU16Le(if hostKey.len > 0: GenSchemaVersion
                    else: GenSchemaVersionUntagged)
  result.writeU32Le(uint32(body.len))
  for b in body:
    result.add(b)
  let checksum = blake3.digest(result)
  let tag = (if hostKey.len > 0: generationTag(hostKey, result)
             else: default(array[GenerationTagSize, byte]))
  for b in checksum:
    result.add(b)
  if hostKey.len > 0:
    for b in tag:
      result.add(b)

# ---------------------------------------------------------------------------
# Decode.
# ---------------------------------------------------------------------------

proc decodeGenerationBytes*(bytes: openArray[byte];
                            filePath = "<memory>";
                            hostKey: openArray[byte] = []):
    GenerationEnvelope =
  ## Strict reader: validates magic / version / body-length bounds and
  ## the trailing BLAKE3 checksum BEFORE returning any field. A schema-3
  ## envelope's host tag is checked against `hostKey` (when one is given)
  ## and sets `hostRecorded`; a tag that does not verify is not an error,
  ## the envelope is just not one this host recorded.
  if bytes.len < GenHeaderSize + GenTrailerSize:
    raisePlanCorrupt("envelope",
      filePath & ": file is too short to be an RBSG generation envelope")
  for i in 0 ..< 4:
    if bytes[i] != byte(ord(GenMagic[i])):
      raisePlanCorrupt("magic", filePath & ": expected '" & GenMagic & "'")
  var pos = 4
  let version = readU16Le(bytes, pos)
  if version != GenSchemaVersion and version != GenSchemaVersionUntagged and
      version != GenSchemaVersionV1:
    raisePlanCorrupt("schemaVersion",
      filePath & ": unsupported RBSG schema version " & $version)
  let bodyLen = int(readU32Le(bytes, pos))
  let tagLen = (if version == GenSchemaVersion: GenerationTagSize else: 0)
  if pos + bodyLen + GenTrailerSize + tagLen != bytes.len:
    raisePlanCorrupt("bodyLength",
      filePath & ": declared body length " & $bodyLen &
      " disagrees with file size " & $bytes.len)
  let bodyEnd = pos + bodyLen
  var prefix = newSeqOfCap[byte](bodyEnd)
  for i in 0 ..< bodyEnd:
    prefix.add(bytes[i])
  let expected = blake3.digest(prefix)
  for i in 0 ..< 32:
    if bytes[bodyEnd + i] != expected[i]:
      raisePlanCorrupt("trailingChecksum",
        filePath & ": BLAKE3-256 trailing checksum mismatch")
  if tagLen > 0 and hostKey.len > 0:
    let expectedTag = generationTag(hostKey, prefix)
    result.hostRecorded = tagsEqual(expectedTag,
      bytes.toOpenArray(bodyEnd + GenTrailerSize,
                        bodyEnd + GenTrailerSize + tagLen - 1))
  result.schemaVersion = version
  result.generationId = readString(bytes, pos)
  result.activationTimestamp = int64(readU64Le(bytes, pos))
  result.hostIdentity = readString(bytes, pos)
  result.planId = readString(bytes, pos)
  result.profileDigestHex = readString(bytes, pos)
  result.profileText = readString(bytes, pos)
  result.appliedCount = int(readU32Le(bytes, pos))
  result.noOpCount = int(readU32Le(bytes, pos))
  if version >= GenSchemaVersionUntagged:
    result.previousGenerationId = readString(bytes, pos)
  if pos != bodyEnd:
    raisePlanCorrupt("body",
      filePath & ": trailing " & $(bodyEnd - pos) &
      " bytes after the audited field set (extras are forbidden)")

# ---------------------------------------------------------------------------
# File I/O.
# ---------------------------------------------------------------------------

proc layoutStateDir(pointerFilePath: string): string =
  ## `<state-dir>` of `<state-dir>/generations/<id>/pointer.bin`, or "" for
  ## a path laid out otherwise: it names no state directory whose key could
  ## tag or check the envelope.
  let generations = parentDir(parentDir(pointerFilePath))
  if extractFilename(pointerFilePath) != PointerFileName or
      extractFilename(generations) != GenerationsDirName:
    return ""
  parentDir(generations)

proc writeGenerationEnvelope*(pointerFilePath: string;
                              env: GenerationEnvelope) =
  ## Atomically and durably write the generation envelope: a temporary
  ## file, fsynced, renamed over the target, and the directory fsynced, so
  ## a power cut after this returns cannot bring back a missing or
  ## zero-length envelope (the generation would exist under `current` with
  ## no record of what it is).
  ##
  ## The envelope is tagged with the state directory's generation key
  ## (created on first use), so it is one this host recorded.
  let stateDir = layoutStateDir(pointerFilePath)
  if stateDir.len == 0:
    raiseSystemStateDirInvalid(pointerFilePath & " is not " &
      "<state-dir>/" & GenerationsDirName & "/<id>/" & PointerFileName)
  let key = loadOrCreateGenerationKey(stateDir)
  let bytes = encodeGeneration(env, key)
  let parent = parentDir(pointerFilePath)
  if parent.len > 0:
    ensurePrivateDir(parent)
  var s = newString(bytes.len)
  for i, b in bytes:
    s[i] = char(b)
  let tmp = pointerFilePath & ".tmp"
  when defined(posix):
    # Mode 0600, set explicitly: the envelope embeds the applied profile.
    let fd = openPrivateFile(tmp, O_WRONLY or O_TRUNC)
    try:
      writeAllFd(fd, s, tmp)
      if posix.fsync(fd) != 0:
        raiseOSError(osLastError(), "fsync " & tmp)
    finally:
      discard posix.close(fd)
    moveFile(tmp, pointerFilePath)    # rename(2) over the old envelope
    if parent.len > 0: fsyncDirPath(parent)
  else:
    # Never remove the old envelope before the new one is in place: a write-
    # through rename of a synced temporary file replaces it in one step.
    discard removeStaleDurableTemps(pointerFilePath)
    replaceFileDurably(pointerFilePath, s)

proc readGenerationEnvelope*(pointerFilePath: string): GenerationEnvelope =
  if not fileExists(pointerFilePath):
    raisePlanCorrupt("file", pointerFilePath & ": no such generation envelope")
  let raw = readFile(pointerFilePath)
  var bytes = newSeq[byte](raw.len)
  for i, ch in raw:
    bytes[i] = byte(ord(ch))
  # Outside a state directory's layout there is no key to check the tag
  # with, and the envelope reads as not recorded by this host.
  let stateDir = layoutStateDir(pointerFilePath)
  result = decodeGenerationBytes(bytes, pointerFilePath,
    if stateDir.len > 0: readGenerationKey(stateDir) else: @[])
  # A recorded envelope copied under another generation's name is not
  # that generation.
  if result.hostRecorded and
      result.generationId != extractFilename(parentDir(pointerFilePath)):
    result.hostRecorded = false

# ---------------------------------------------------------------------------
# Generation enumeration (`repro system history`).
# ---------------------------------------------------------------------------

proc orderTiesByCommitChain(sorted: seq[GenerationRecord]):
    seq[GenerationRecord] =
  ## `activationTimestamp` has whole-second resolution, so generations
  ## committed within one second tie. Within each run of tied records, put
  ## them in commit order: a record whose `previousGenerationId` names
  ## another record of the same run comes after that record. Records with
  ## no such link keep the id order `sorted` already has (the only order
  ## schema-1 envelopes, which record no predecessor, can have). The
  ## result is deterministic for a fixed directory.
  var i = 0
  while i < sorted.len:
    var j = i
    while j + 1 < sorted.len and
        sorted[j + 1].envelope.activationTimestamp ==
        sorted[i].envelope.activationTimestamp:
      inc j
    var pending = sorted[i .. j]
    while pending.len > 0:
      # The first pending record whose predecessor is not itself still
      # pending. Should no record qualify (a cycle, which this writer
      # cannot produce: a predecessor is always committed first), the
      # first in id order is taken so the walk always terminates.
      var pick = 0
      for k, rec in pending:
        var waits = false
        for other in pending:
          if other.generationId != rec.generationId and
              other.generationId == rec.envelope.previousGenerationId:
            waits = true
            break
        if not waits:
          pick = k
          break
      result.add(pending[pick])
      pending.delete(pick)
    i = j + 1

proc enumerateSystemGenerations*(stateDir: string): seq[GenerationRecord] =
  ## Walk `<state-dir>/generations/` and return one record per
  ## directory holding a parseable `pointer.bin`, sorted oldest-first
  ## by `activationTimestamp` (ties broken by id for determinism). A
  ## directory WITHOUT a `pointer.bin` (a Phase-A generation, or a
  ## partial apply) is skipped — `history` reports only the
  ## envelope-bearing generations.
  let root = generationsRoot(stateDir)
  if not dirExists(root):
    return @[]
  let activeId = readCurrentGenerationId(stateDir)
  for kind, entry in walkDir(root, relative = false):
    if kind notin {pcDir, pcLinkToDir}:
      continue
    let id = extractFilename(entry)
    if id.startsWith("."):
      continue
    let pointerFile = entry / PointerFileName
    if not fileExists(pointerFile):
      continue
    # An envelope that does not parse names no generation; one such file
    # must not take the whole history (and every rollback) down with it.
    var env: GenerationEnvelope
    try:
      env = readGenerationEnvelope(pointerFile)
    except EPlanCorrupt, IOError, OSError:
      continue
    result.add(GenerationRecord(
      generationId: id,
      pointerPath: pointerFile,
      envelope: env,
      isActive: id == activeId))
  result.sort(proc(a, b: GenerationRecord): int =
    if a.envelope.activationTimestamp < b.envelope.activationTimestamp: -1
    elif a.envelope.activationTimestamp > b.envelope.activationTimestamp: 1
    else: cmp(a.generationId, b.generationId))
  result = orderTiesByCommitChain(result)

proc resolveGenerationId*(stateDir, requested: string): string =
  ## Resolve a (possibly partial) generation id to a full id. An empty
  ## `requested` returns the immediately-previous generation: the newest,
  ## by activation timestamp, that this host recorded (`hostRecorded`) and
  ## that is not the active one. A non-empty value is matched exactly, then
  ## as an unambiguous prefix; whether that generation may be re-applied is
  ## decided from the envelope `runSystemRollback` re-applies.
  let all = enumerateSystemGenerations(stateDir)
  if requested.len == 0:
    # all is oldest-first; the active one is the newest, "previous" is
    # the newest recorded one that is not the active one.
    let activeId = readCurrentGenerationId(stateDir)
    for i in countdown(all.high, 0):
      if all[i].generationId != activeId and all[i].envelope.hostRecorded:
        return all[i].generationId
    raiseSystemStateDirInvalid(
      "no previous system generation recorded by this host to roll back to")
  # Exact match.
  for rec in all:
    if rec.generationId == requested:
      return requested
  # Unambiguous prefix.
  var matches: seq[string]
  for rec in all:
    if rec.generationId.startsWith(requested):
      matches.add(rec.generationId)
  if matches.len == 0:
    raiseSystemStateDirInvalid(
      "no system generation matches id '" & requested & "'")
  if matches.len > 1:
    matches.sort()
    raiseSystemStateDirInvalid(
      "generation id '" & requested & "' is ambiguous: " &
      matches.join(", "))
  return matches[0]
