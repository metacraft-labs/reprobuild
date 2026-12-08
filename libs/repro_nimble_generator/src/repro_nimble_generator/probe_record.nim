## A version record from what the probe reported (NPC-AREQ8 step 3).
##
## The probe's output is `nimble dump --json` of one `.nimble`, evaluated on
## the probe's platform. This module reads it, as hostile data: every key
## must be one Nimble 0.20 writes, with the shape it writes, and every
## requirement must be one the static reader's requirement grammar reads
## (NPC-AREQ6). Anything else is ``ProbeDumpError``, and the version stays
## `unreadable` with the reason `probe_bad_output`.
##
## The record keeps what the static reading of the same file established
## (the reader class, `has_tasks`, `has_hooks`, the `.nimble` digest, the
## foreign dependencies) and takes from the dump what the probe evaluated:
## `requires` (the `nim` entries apart), `version`, `srcDir`, `binDir`,
## `bin`, `backend`, `paths` and the `install*`/`skip*` lists. The dump
## has no conditions (the probe evaluated them on its platform), no
## `feature` blocks and no `namedBin` targets, so a probed record has
## none: its requirements hold on the probe's platform only, which
## `platform_limited` says (spec § 4.3 step 3).

import std/[json, options, strutils]

import repro_domain_types/nimble_index
import repro_nimble_reader/requirements

type
  ProbeDumpError* = object of CatchableError
    ## The dump is not one this reader takes.

const
  DumpStringKeys = ["name", "version", "nimblePath", "author", "desc",
    "license", "binDir", "srcDir", "backend", "nimDir", "testEntryPoint"]
  DumpListKeys = ["skipDirs", "skipFiles", "skipExt", "installDirs",
    "installFiles", "installExt", "bin", "paths", "entryPoints"]
  MaxDumpRequirements = 512
  MaxDumpListItems = 512

proc bad(msg: string) {.noreturn.} =
  raise newException(ProbeDumpError, msg)

proc strList(j: JsonNode; key: string): seq[string] =
  if j.kind != JArray: bad("`" & key & "` is not a list")
  if j.len > MaxDumpListItems: bad("`" & key & "` has more than " &
    $MaxDumpListItems & " items")
  for x in j:
    if x.kind != JString: bad("`" & key & "` holds a non-string")
    result.add x.getStr

proc requirementText*(name, str: string): string =
  ## A dump's requirement (`name`, Nimble's `$` of its version range) as
  ## the requirement text Nimble reads back: `any version` is the bare
  ## name, a special version (`#head`) follows the name, an exact version
  ## is `== <v>`, and an operator range follows it after a space.
  let s = str.strip()
  if s == "any version": name
  elif s.startsWith("#"): name & s
  elif s.len > 0 and s[0] in {'0'..'9'}: name & " == " & s
  else: name & " " & s

proc taskRequiresKey(key: string): bool =
  ## `<task>Requires`, the dump's `taskRequires` of one task.
  key.len > "Requires".len and key.endsWith("Requires")

proc requirementEntry(r: Requirement): RequirementEntry =
  case r.target.kind
  of tkPackage:
    result.targetKind = rtPackage
    result.target = r.target.name
  of tkUrl:
    result.targetKind = rtUrl
    result.target = r.target.url
    result.subdir = r.target.subdir
  case r.version.kind
  of vkAny: result.versionKind = rvAny
  of vkHead: result.versionKind = rvHead
  of vkRange:
    result.versionKind = rvRange
    result.constraint = r.version.normalized
  of vkCommit:
    result.versionKind = rvCommit
    result.constraint = r.version.commit
  of vkRef:
    result.versionKind = rvRef
    result.constraint = r.version.refName
  result.features = r.features
  result.source = r.source

proc readRequires(j: JsonNode; key: string; nim, reqs: var seq[RequirementEntry]) =
  if j.kind != JArray: bad("`" & key & "` is not a list")
  if j.len > MaxDumpRequirements: bad("`" & key & "` has more than " &
    $MaxDumpRequirements & " entries")
  for e in j:
    if e.kind != JObject: bad("`" & key & "` holds a non-object")
    for k, _ in e.pairs:
      if k notin ["name", "str", "ver"]:
        bad("a requirement of `" & key & "` has the unknown key " & k.escape())
    let n = e.getOrDefault("name")
    let s = e.getOrDefault("str")
    if n.isNil or n.kind != JString or s.isNil or s.kind != JString:
      bad("a requirement of `" & key & "` lacks a string `name` or `str`")
    let text = requirementText(n.getStr, s.getStr)
    let reading = readRequirements(text)
    if reading.errors.len > 0:
      let err = reading.errors[0]
      bad("requirement " & err.input.escape() & " is " & $err.kind & ": " &
        err.reason)
    for r in reading.requirements:
      if isNimTarget(r): nim.add requirementEntry(r)
      else: reqs.add requirementEntry(r)

proc probedRecord*(dump: string; staticRead: VersionRecord;
                   platform: string): VersionRecord =
  ## The record the probe read: ``staticRead`` (the `read` edge's record of
  ## the same `.nimble`) with what ``dump`` evaluated, flagged `uses_probe`
  ## and `platform_limited` to ``platform``. Raises ``ProbeDumpError``.
  var j: JsonNode
  try:
    j = parseJson(dump)
  except CatchableError as e:
    bad("not JSON: " & e.msg)
  if j.kind != JObject: bad("not a JSON object")
  result = staticRead
  result.nim = @[]
  result.requires = @[]
  result.features = @[]
  result.layout.conditional = @[]
  result.binaries.namedBin = @[]
  var sawRequires = false
  for k, v in j.pairs:
    if k in DumpStringKeys:
      if v.kind != JString: bad("`" & k & "` is not a string")
      case k
      of "srcDir": result.layout.srcDir = v.getStr
      of "binDir": result.binaries.binDir = v.getStr
      of "backend": result.binaries.backend = v.getStr
      else: discard
    elif k in DumpListKeys:
      let xs = strList(v, k)
      case k
      of "skipDirs": result.layout.skipDirs = xs
      of "skipFiles": result.layout.skipFiles = xs
      of "skipExt": result.layout.skipExt = xs
      of "installDirs": result.layout.installDirs = xs
      of "installFiles": result.layout.installFiles = xs
      of "installExt": result.layout.installExt = xs
      of "bin": result.binaries.bin = xs
      of "paths": result.layout.paths = xs
      else: discard
    elif k == "requires":
      sawRequires = true
      readRequires(v, k, result.nim, result.requires)
    elif taskRequiresKey(k):
      # A task's requirements apply only while developing the package
      # (`taskRequires`); the record does not hold them, but they must
      # still be well formed.
      var tn, tr: seq[RequirementEntry]
      readRequires(v, k, tn, tr)
    else:
      bad("unknown key " & k.escape())
  if not sawRequires: bad("no `requires`")
  result.flags = result.flags - {flUnreadable} + {flUsesProbe,
    flPlatformLimited}
  result.flags = result.flags - ProbeFailureFlags
  result.probePlatform = platform
  # The record codec's bounds (requirements, binaries, paths): a dump past
  # them is not representable.
  try:
    discard encodeShard(NimbleShard(shardBits: 0, bucket: 0, packages: @[
      PackageEnvelope(name: "probe", origins: @[PackageOrigin(
        url: "https://probe.invalid/", vcs: ovGit)], versions: @[result])]))
  except NimbleIndexError as e:
    bad("the dump does not fit a record: " & e.msg)

proc failedRecord*(staticRead: VersionRecord; reason: RecordFlag):
    VersionRecord =
  ## ``staticRead``, `unreadable`, carrying the probe's ``reason`` (one of
  ## ``ProbeFailureFlags``).
  doAssert reason in ProbeFailureFlags
  result = staticRead
  result.flags = result.flags - ProbeFailureFlags -
    {flUsesProbe, flPlatformLimited} + {flUnreadable, reason}
  result.probePlatform = ""
