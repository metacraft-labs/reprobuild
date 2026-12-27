## T2 — section anatomy (`repro graph --view=sections`): per artifact, its
## bytes by section role (code, rodata, data, debug, other), so "is debug
## information the lever here?" is answered before anyone changes a
## debuginfo setting.
##
## Each role carries two numbers, both read from the artifact: `bytes`, the
## sections' sizes (a `.bss` counts its memory size), and `file_bytes`, the
## bytes the sections occupy in the file (a `.bss` counts 0). An archive is
## one row summing its object members.

import std/[algorithm, json, options, os]
import repro_hcr_linkgraph/section_roles
import ./envelope, ./artifacts

const DebugShareFindingThreshold* = 0.5
  ## An artifact whose section file bytes are at least this share debug
  ## information gets a `debuginfo-dominates` finding.

type RoleTotals = array[SectionRole, tuple[bytes, fileBytes: uint64]]

proc roleTotals(a: ArtifactSummary): RoleTotals =
  for u in a.units:
    for s in u.sections:
      result[s.role].bytes += s.size
      result[s.role].fileBytes += s.fileSize

proc artifactKind(a: ArtifactSummary): string =
  if a.isArchive: "archive"
  elif a.units.len == 1: $a.units[0].kind
  else: "unknown"

proc artifactFormat(a: ArtifactSummary): string =
  if a.isArchive: "archive/" & a.archiveFormat
  elif a.units.len == 1: $a.units[0].format
  else: "unknown"

proc sectionsRow*(a: ArtifactSummary): JsonNode =
  let totals = roleTotals(a)
  var roles = newJObject()
  var sectionFileBytes = 0'u64
  for role in SectionRole:
    roles[$role] = %*{"bytes": measured(totals[role].bytes),
                      "file_bytes": measured(totals[role].fileBytes)}
    sectionFileBytes += totals[role].fileBytes
  result = %*{
    "artifact": a.path,
    "digest": a.digest,
    "format": artifactFormat(a),
    "kind": artifactKind(a),
    "machine": (if a.units.len > 0: a.units[0].machine else: ""),
    "units": a.units.len,
    "members": (if a.isArchive: %a.members.len else: newJNull()),
    "file_bytes": measured(a.fileBytes),
    "roles": roles
  }
  result["debug_share"] =
    if sectionFileBytes == 0'u64:
      missingMeasure("the artifact has no section bytes")
    else:
      measuredRatio(float(totals[srDebug].fileBytes) / float(sectionFileBytes))

proc sectionsEnvelope*(artifacts: openArray[ArtifactSummary];
                       scope: EnvelopeScope; against: MeasuredAgainst;
                       gaps: openArray[string] = []): Envelope =
  result = newLayoutEnvelope("sections", scope, against)
  for g in gaps: result.gaps.add g
  var sorted = @artifacts
  sorted.sort(proc(x, y: ArtifactSummary): int = cmp(x.path, y.path))
  for a in sorted:
    for g in a.gaps: result.gaps.add g
    if a.units.len == 0:
      if not a.isArchive:
        continue # an unsupported file: its gap says why
    let row = sectionsRow(a)
    result.rows.add row
    let share = numberValue(row["debug_share"])
    if share.isSome and share.get >= DebugShareFindingThreshold:
      let debugBytes = row["roles"]["debug"]["file_bytes"]["value"].getBiggestInt
      result.findings.add Finding(
        id: "debuginfo-dominates:" & a.digest[^16 .. ^1],
        kind: "debuginfo-dominates",
        confidence: 1.0,
        subjects: @[a.path],
        evidence: %*{"debug_share": share.get, "debug_file_bytes": debugBytes,
                     "file_bytes": a.fileBytes},
        estimatedImpact: %*{"bytes_saved_per_copy": measured(debugBytes)},
        caveats: @["debug information may be needed to debug or symbolize " &
          "this artifact; split it rather than drop it where that matters"],
        next: @["repro graph --view=sections --json",
                "repro stats footprint"],
        recipeChange: "In repro.nim, build " & a.path.extractFilename &
          " without debug information in this profile, or with split debug " &
          "information (for example -gsplit-dwarf, or Cargo's " &
          "split-debuginfo = \"packed\"): it would save " &
          humanBytes(float(debugBytes)) & " per copy.")
  result.settleStatus()

const SectionsTableColumns* = [
  LayoutColumn(title: "artifact", key: "artifact"),
  LayoutColumn(title: "kind", key: "kind"),
  LayoutColumn(title: "code", key: "roles.code.file_bytes", bytes: true),
  LayoutColumn(title: "rodata", key: "roles.rodata.file_bytes", bytes: true),
  LayoutColumn(title: "data", key: "roles.data.file_bytes", bytes: true),
  LayoutColumn(title: "debug", key: "roles.debug.file_bytes", bytes: true),
  LayoutColumn(title: "other", key: "roles.other.file_bytes", bytes: true),
  LayoutColumn(title: "file", key: "file_bytes", bytes: true)]

proc renderSectionsTable*(env: Envelope): string =
  env.renderLayoutTable(SectionsTableColumns)
