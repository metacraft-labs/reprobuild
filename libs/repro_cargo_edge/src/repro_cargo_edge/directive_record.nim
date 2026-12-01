## The normalised directive records a build-script run edge writes and the
## units it feeds read.
##
## The run-edge half of the directive interpreter (`build_script_output`)
## writes one record per directive kind; the launcher of each unit the run
## feeds (`launcher`) reads them. This module is the format both share, and
## nothing else. The launcher is an executable of its own whose image is a
## declared input of every fed unit, so it links this codec rather than the
## interpreter that writes the records. It does link `cargo_plan` and
## `record_mode` for the plan's types, so a change to either changes its
## image, and with it the key of every fed unit.
##
## Each record is a fixed-schema binary record: the length-prefixed magic
## `DirectiveRecordMagic`, a `u16` schema version, a `u32` payload length and
## the SSZ-encoded payload (the run that wrote it, the kind, the values in the
## order the script printed them), the envelope `cargo_plan` uses. A value
## names its paths against logical roots: a path inside the writing run's
## `OUT_DIR` as `${OUT_DIR}` (`OutDirRootLabel`), any other path under a
## declared root as that root's token, and `$` as `$$`
## (`record_mode.logicalize`).

import std/strutils

import ssz_serialization
import repro_core/codec

const
  DirectiveRecordMagic* = "reprobuild.cargoBuildScriptDirectives.v1"
  DirectiveRecordSchemaVersion* = 1'u16
  DirectiveRecordExt* = ".rbsz"
  OutDirRootLabel* = "OUT_DIR"
    ## The token of a path inside the run's own `OUT_DIR`.
  SlotDirectiveKinds* = ["rustc-cfg", "rustc-check-cfg", "rustc-env",
    "rustc-link-lib", "rustc-link-search-in-out-dir",
    "rustc-link-search-outside-out-dir", "rustc-link-arg",
    "rustc-link-arg-bins", "rustc-link-arg-bin", "rustc-link-arg-tests",
    "rustc-link-arg-examples", "rustc-link-arg-benches",
    "rustc-link-arg-cdylib"]
    ## The kinds a unit's slot is filled from: the sentinel kinds the record
    ## stub prints (`record_mode.sentinelLines`), one file each.
  DirectiveKinds* = @SlotDirectiveKinds & @["metadata", "rerun-if-changed",
    "rerun-if-env-changed", "warning"]
    ## Every kind a run edge writes a file for. `metadata` is the `links`
    ## metadata (`KEY=VALUE`), which the runs of the package's immediate
    ## dependents receive as `DEP_<LINKS>_<KEY>`.
  MaxRecordTextBytes* = 1 shl 20
  MaxRecordValues* = 1 shl 16

type
  DirectiveRecord* = object
    run*: string    ## the plan id of the run that wrote it
    kind*: string
    values*: seq[string]  ## normalised, in printed order

  DirectiveRecordError* = object of CatchableError

  SszText* = List[byte, MaxRecordTextBytes]
  DirectiveRecordSsz = object
    run, kind: SszText
    values: List[SszText, MaxRecordValues]

proc recordFail*(msg: string) {.noreturn.} =
  raise newException(DirectiveRecordError, msg)

proc toText*(s: string): SszText =
  if s.len > MaxRecordTextBytes:
    recordFail("a directive value exceeds " & $MaxRecordTextBytes & " bytes")
  SszText.init(toBytes(s))

proc encodeDirectiveRecord*(r: DirectiveRecord): seq[byte] =
  ## The record's bytes (see the module docstring).
  if r.kind notin DirectiveKinds:
    recordFail("not a build-script directive kind: " & r.kind.escape())
  if r.values.len > MaxRecordValues:
    recordFail("a build script printed more than " & $MaxRecordValues &
      " directives of kind " & r.kind)
  var values: seq[SszText]
  for v in r.values: values.add toText(v)
  let wire = DirectiveRecordSsz(run: toText(r.run), kind: toText(r.kind),
    values: List[SszText, MaxRecordValues].init(values))
  var payload: seq[byte]
  try:
    payload = SSZ.encode(wire)
  except SszError as err:
    recordFail("could not encode a directive record: " & err.msg)
  except IOError as err:
    recordFail("could not encode a directive record: " & err.msg)
  result.writeString(DirectiveRecordMagic)
  result.writeU16Le(DirectiveRecordSchemaVersion)
  result.writeU32Le(uint32(payload.len))
  result.add payload

proc decodeDirectiveRecord*(bytes: openArray[byte]): DirectiveRecord =
  ## The inverse of `encodeDirectiveRecord`. Raises `DirectiveRecordError` on
  ## a wrong magic, an unknown version, a length that does not match, an
  ## invalid payload or a kind that is not one of `DirectiveKinds`.
  var pos = 0
  var version: uint16
  var length: uint32
  try:
    let magic = readString(bytes, pos)
    if magic != DirectiveRecordMagic:
      recordFail("not a build-script directive record: magic " &
        magic.escape())
    version = readU16Le(bytes, pos)
    length = readU32Le(bytes, pos)
  except EnvelopeError as err:
    recordFail("a truncated build-script directive record: " & err.msg)
  if version != DirectiveRecordSchemaVersion:
    recordFail("unsupported build-script directive record version " &
      $version)
  if uint64(pos) + uint64(length) != uint64(bytes.len):
    recordFail("a build-script directive record whose length does not match")
  var wire: DirectiveRecordSsz
  try:
    wire = SSZ.decode(bytes.toOpenArray(pos, bytes.high), DirectiveRecordSsz)
  except SszError as err:
    recordFail("an invalid build-script directive record: " & err.msg)
  except IOError as err:
    recordFail("an unreadable build-script directive record: " & err.msg)
  result.run = fromBytes(wire.run.asSeq())
  result.kind = fromBytes(wire.kind.asSeq())
  for v in wire.values.asSeq(): result.values.add fromBytes(v.asSeq())
  if result.kind notin DirectiveKinds:
    recordFail("a build-script directive record of unknown kind " &
      result.kind.escape())

proc directiveFileName*(kind: string): string = kind & DirectiveRecordExt

proc writeRecordBytes*(path: string; bytes: openArray[byte]) =
  ## Write ``bytes`` to ``path`` in place. Not through a temporary sibling:
  ## inside a monitored edge that sibling would be a write outside the
  ## declared outputs, and a run that fails part-way is discarded whole by
  ## the engine, so no reader sees a partial file.
  var f = open(path, fmWrite)
  try:
    if bytes.len > 0 and
        f.writeBuffer(unsafeAddr bytes[0], bytes.len) != bytes.len:
      raise newException(IOError, "short write to " & path)
  finally:
    f.close()

proc writeDirectiveRecord*(path: string; r: DirectiveRecord) =
  writeRecordBytes(path, encodeDirectiveRecord(r))

proc readDirectiveRecord*(path: string): DirectiveRecord =
  decodeDirectiveRecord(toBytes(readFile(path)))
