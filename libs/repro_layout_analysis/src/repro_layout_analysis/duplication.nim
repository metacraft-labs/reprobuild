## T3 — duplication (`repro graph --view=duplication`): a whole-program join
## of the defined symbols of every linked image (executables and shared
## libraries) of a repository.
##
## IDENTITY. Two definitions are the same code when they have the same name
## and size, the same source file when they are local (ELF `STT_FILE`), and
## the same relocation-normalized bytes where those are known
## (`binary.symbolIdentityDigest`: always for objects, for images linked
## with `--emit-relocs`). Within one (name, size, file) group, definitions
## are split by digest; a definition without a digest joins the group's only
## digest, or, when there are several, a group of its own.
##
## OUTPUT. Bytes summed over images, bytes in the union, the duplication
## factor (summed / union) and the duplicated bytes (summed - union), and
## the duplicated bytes attributed to the object or archive member, crate or
## package that defines them, with the images that carry each. Definers are
## the relocatable inputs: objects and archive members (static libraries,
## rlibs) among the artifacts read. COMDAT groups (a COMDAT section in the
## defining object, or a weak definition in an image: C++ inline functions
## and template instantiations) and generic instantiations (Rust: `$LT$` in
## a legacy name, `_RI` in a v0 name) are reported as units of their own.
##
## The same join over a Nix closure (`closureDuplicationRows`) finds one
## package present at several store paths.

import std/[algorithm, json, os, sets, strutils, tables]
import repro_hcr_linkgraph/binary
import ./envelope, ./artifacts

type
  DuplicationUnit* = enum
    duSymbol = "symbol"
    duObject = "object"
    duCrate = "crate"
    duPackage = "package"

  UnitKind* = enum
    ukSymbol = "symbol"
    ukComdat = "comdat"
    ukGeneric = "generic"

  Definer = object
    label, crate, package: string

  DefinerSym = object
    definer: int
    identity: string
    sourceFile: string
    comdat: bool

  Occurrence = object
    image: int
    identity: string
    weak: bool

  IdentityGroup* = object
    name*: string
    size*: uint64
    sourceFile*: string
    identity*: string
    images*: seq[int] ## one entry per occurrence
    weak*: bool

  DuplicationTotals* = object
    images*: int
    summedBytes*: uint64
    unionBytes*: uint64
    duplicatedBytes*: uint64

const Unattributed* = "(unattributed)"

proc parseDuplicationUnit*(text: string): DuplicationUnit =
  for u in DuplicationUnit:
    if $u == text: return u
  raise newException(ValueError,
    "unknown --unit '" & text & "' (want symbol, object, crate or package)")

proc stripCargoHash(stem: string): string =
  let dash = stem.rfind('-')
  if dash > 0 and stem.len - dash - 1 == 16 and
      stem[dash + 1 .. ^1].allCharsInSet(HexDigits):
    stem[0 ..< dash]
  else: stem

proc nixStorePackage*(path: string): string =
  ## `name-1.2` for a path under `/nix/store/<hash>-name-1.2/...`, else "".
  let marker = "/nix/store/"
  let at = path.find(marker)
  if at < 0: return ""
  let rest = path[at + marker.len .. ^1]
  let entry = rest.split('/')[0]
  if entry.len > 33 and entry[32] == '-': entry[33 .. ^1] else: ""

proc packageNameOfStoreEntry*(entry: string): string =
  ## `openssl` for `openssl-3.0.13`, `python3.12-requests` for
  ## `python3.12-requests-2.31.0`: the components before the first one that
  ## starts with a digit.
  var parts: seq[string]
  for p in entry.split('-'):
    if p.len > 0 and p[0] in Digits and parts.len > 0: break
    parts.add p
  parts.join("-")

proc definerFor(a: ArtifactSummary; u: UnitSummary): Definer =
  result.label = a.unitLabel(u)
  let file = a.path.extractFilename
  let stem = file.splitFile.name
  if a.isArchive and file.endsWith(".rlib"):
    var s = stripCargoHash(stem)
    if s.startsWith("lib"): s = s[3 .. ^1]
    result.crate = s
  let nix = nixStorePackage(a.path)
  if nix.len > 0:
    result.package = nix
  elif a.isArchive:
    var s = stripCargoHash(stem)
    if s.startsWith("lib"): s = s[3 .. ^1]
    result.package = s
  else:
    result.package = a.path.parentDir.extractFilename
  if result.crate.len == 0:
    result.crate = result.package

proc isGeneric(name: string): bool =
  name.contains("$LT$") or name.startsWith("_RI")

proc isImage(u: UnitSummary): bool =
  u.kind in {bkExecutable, bkSharedLibrary}

type
  DuplicationJoin* = object
    ## The join, fed one artifact at a time (`add`) so that only the
    ## interned symbol groups stay in memory, never every artifact's summary
    ## at once: a Cargo debug target's executables hold tens of millions of
    ## symbol definitions. Feed artifacts in path order for deterministic
    ## image numbering.
    imagePaths: seq[string]
    definers: seq[Definer]
    bySizeName: Table[(string, uint64), seq[DefinerSym]]
    byName: Table[string, seq[DefinerSym]]
    groups: Table[(string, uint64, string), seq[Occurrence]]
    noIdentityImages: int
    gaps: seq[string]

proc add*(j: var DuplicationJoin; a: ArtifactSummary) =
  for g in a.gaps: j.gaps.add g
  for u in a.units:
    if u.kind == bkRelocatable:
      let d = j.definers.len
      j.definers.add definerFor(a, u)
      for s in u.symbols:
        let ds = DefinerSym(definer: d, identity: s.identity,
          sourceFile: s.sourceFile.extractFilename, comdat: s.comdat.len > 0)
        j.bySizeName.mgetOrPut((s.name, s.size), @[]).add ds
        j.byName.mgetOrPut(s.name, @[]).add ds
    elif isImage(u):
      let image = j.imagePaths.len
      j.imagePaths.add a.unitLabel(u)
      if u.symbols.len == 0:
        j.gaps.add a.unitLabel(u) & " has no defined symbols to join " &
          "(stripped, or symbols only in a separate debug file)"
      var anyIdentity = false
      for s in u.symbols:
        if s.identity.len > 0: anyIdentity = true
        let file = if s.binding == sbLocal: s.sourceFile.extractFilename else: ""
        j.groups.mgetOrPut((s.name, s.size, file), @[]).add Occurrence(
          image: image, identity: s.identity, weak: s.binding == sbWeak)
      if not anyIdentity and u.symbols.len > 0:
        inc j.noIdentityImages

iterator identityGroups(j: DuplicationJoin): IdentityGroup =
  ## Each (name, size, file) group split by relocation-normalized digest.
  for k, occs in j.groups.pairs:
    var digests: seq[string]
    for o in occs:
      if o.identity.len > 0 and o.identity notin digests: digests.add o.identity
    if digests.len == 0:
      var g = IdentityGroup(name: k[0], size: k[1], sourceFile: k[2])
      for o in occs:
        g.images.add o.image
        if o.weak: g.weak = true
      yield g
    else:
      digests.sort()
      var byDigest = initOrderedTable[string, IdentityGroup]()
      for d in digests:
        byDigest[d] = IdentityGroup(name: k[0], size: k[1], sourceFile: k[2], identity: d)
      for o in occs:
        let d =
          if o.identity.len > 0: o.identity
          elif digests.len == 1: digests[0]
          else: ""
        if d notin byDigest:
          byDigest[d] = IdentityGroup(name: k[0], size: k[1], sourceFile: k[2], identity: d)
        byDigest[d].images.add o.image
        if o.weak: byDigest[d].weak = true
      for g in byDigest.values: yield g

proc envelope*(j: DuplicationJoin; unit: DuplicationUnit;
               scope: EnvelopeScope; against: MeasuredAgainst;
               gaps: openArray[string] = [];
               extraRows: openArray[JsonNode] = []): Envelope =
  result = newLayoutEnvelope("duplication", scope, against)
  for g in gaps: result.gaps.add g
  for g in j.gaps: result.gaps.add g
  let imagePaths = j.imagePaths
  let definers = j.definers
  let noIdentityImages = j.noIdentityImages
  var totals = DuplicationTotals(images: imagePaths.len)
  for g in j.identityGroups:
    totals.unionBytes += g.size
    totals.summedBytes += g.size * uint64(g.images.len)
  totals.duplicatedBytes = totals.summedBytes - totals.unionBytes

  # Attribution.
  proc attribute(g: IdentityGroup): (int, bool) =
    ## The defining unit (-1 when none is among the inputs) and whether the
    ## definition lies in a COMDAT section there.
    var candidates = j.bySizeName.getOrDefault((g.name, g.size))
    if candidates.len == 0:
      candidates = j.byName.getOrDefault(g.name)
    if g.sourceFile.len > 0:
      var same: seq[DefinerSym]
      for c in candidates:
        if c.sourceFile == g.sourceFile: same.add c
      if same.len > 0: candidates = same
    if g.identity.len > 0:
      var same: seq[DefinerSym]
      for c in candidates:
        if c.identity == g.identity: same.add c
      if same.len > 0: candidates = same
    if candidates.len == 0:
      return (-1, false)
    var best = candidates[0]
    for c in candidates:
      if definers[c.definer].label < definers[best.definer].label: best = c
    (best.definer, best.comdat)

  proc keyOf(d: int): string =
    if d < 0: return Unattributed
    case unit
    of duObject: definers[d].label
    of duCrate: definers[d].crate
    of duPackage: definers[d].package
    of duSymbol: definers[d].label

  type Agg = object
    duplicated, summed, union: uint64
    symbols: int
    images: HashSet[int]
    kinds: array[UnitKind, uint64]
  var aggs = initTable[string, Agg]()
  var kindTotals: array[UnitKind, tuple[dup, summed, union: uint64]]
  var symbolRows: seq[JsonNode]
  var unattributedDup = 0'u64
  for g in j.identityGroups:
    let (d, comdat) = attribute(g)
    let kind =
      if isGeneric(g.name): ukGeneric
      elif comdat or g.weak: ukComdat
      else: ukSymbol
    let copies = uint64(g.images.len)
    let dup = g.size * (copies - 1)
    kindTotals[kind].dup += dup
    kindTotals[kind].summed += g.size * copies
    kindTotals[kind].union += g.size
    if d < 0: unattributedDup += dup
    if copies < 2'u64:
      continue
    if unit == duSymbol:
      var images: seq[string]
      var seen = initHashSet[int]()
      for i in g.images:
        if i notin seen:
          seen.incl i
          images.add imagePaths[i]
      images.sort()
      symbolRows.add %*{
        "row": "symbol", "symbol": g.name, "size": measured(g.size),
        "source_file": (if g.sourceFile.len > 0: %g.sourceFile else: newJNull()),
        "identity": (if g.identity.len > 0: %g.identity else: newJNull()),
        "unit_kind": $kind, "copies": copies, "images": images,
        "duplicated_bytes": measured(dup),
        "definer": (if d < 0: newJNull() else: %definers[d].label),
        "crate": (if d < 0: newJNull() else: %definers[d].crate),
        "package": (if d < 0: newJNull() else: %definers[d].package)}
    else:
      let key = keyOf(d)
      var agg = aggs.getOrDefault(key)
      agg.duplicated += dup
      agg.summed += g.size * copies
      agg.union += g.size
      inc agg.symbols
      for i in g.images: agg.images.incl i
      agg.kinds[kind] += dup
      aggs[key] = agg

  let factor =
    if totals.unionBytes == 0'u64: missingMeasure("no defined symbols in any image")
    else: measuredRatio(float(totals.summedBytes) / float(totals.unionBytes))
  result.rows.add %*{
    "row": "total", "unit": $unit, "images": totals.images,
    "summed_bytes": measured(totals.summedBytes),
    "union_bytes": measured(totals.unionBytes),
    "duplicated_bytes": measured(totals.duplicatedBytes),
    "duplication_factor": factor,
    "unattributed_duplicated_bytes": measured(unattributedDup),
    "definers": definers.len}
  for k in UnitKind:
    result.rows.add %*{
      "row": "unit-kind", "unit_kind": $k,
      "summed_bytes": measured(kindTotals[k].summed),
      "union_bytes": measured(kindTotals[k].union),
      "duplicated_bytes": measured(kindTotals[k].dup)}
  if unit == duSymbol:
    symbolRows.sort(proc(x, y: JsonNode): int =
      result = cmp(y["duplicated_bytes"]["value"].getBiggestInt,
                   x["duplicated_bytes"]["value"].getBiggestInt)
      if result == 0: result = cmp(x["symbol"].getStr, y["symbol"].getStr)
      if result == 0: result = cmp(x{"identity"}.getStr, y{"identity"}.getStr))
    for r in symbolRows: result.rows.add r
  else:
    var aggKeys: seq[string]
    for k in aggs.keys: aggKeys.add k
    aggKeys.sort(proc(x, y: string): int =
      result = cmp(aggs[y].duplicated, aggs[x].duplicated)
      if result == 0: result = cmp(x, y))
    for k in aggKeys:
      let agg = aggs[k]
      var images: seq[string]
      for i in agg.images: images.add imagePaths[i]
      images.sort()
      var kinds = newJObject()
      for uk in UnitKind: kinds[$uk] = measured(agg.kinds[uk])
      result.rows.add %*{
        "row": $unit, $unit: k, "duplicated_bytes": measured(agg.duplicated),
        "summed_bytes": measured(agg.summed), "union_bytes": measured(agg.union),
        "symbols": agg.symbols, "images": images,
        "duplicated_by_unit_kind": kinds}
  for r in extraRows: result.rows.add r

  if imagePaths.len == 0:
    result.rows.setLen(0)
    for r in extraRows: result.rows.add r
  if noIdentityImages > 0:
    result.gaps.add $noIdentityImages & " images carry no relocation " &
      "information (not linked with --emit-relocs): their symbols are " &
      "joined on name, size and source file only"
  if definers.len == 0 and totals.duplicatedBytes > 0'u64:
    result.gaps.add "no objects or archives among the inputs: duplicated " &
      "bytes cannot be attributed to a definer"

  # A finding for the largest attributed definer of duplicated bytes.
  if unit != duSymbol and result.rows.len > 0:
    for r in result.rows:
      if r{"row"}.getStr != $unit: continue
      let key = r[$unit].getStr
      let dup = r["duplicated_bytes"]["value"].getBiggestInt
      if key == Unattributed or dup <= 0: continue
      let imageCount = r["images"].len
      result.findings.add Finding(
        id: "static-duplication:" & key,
        kind: "static-duplication",
        confidence: 0.9,
        subjects: @[key],
        evidence: %*{"duplicated_bytes": dup, "images": imageCount,
                     "symbols": r["symbols"]},
        estimatedImpact: %*{"bytes_saved": measured(dup)},
        caveats: @["a shared library adds a load-time cost and its own copy",
                   "code that differs only by inlining is counted as distinct"],
        next: @["repro graph --view=duplication --unit=symbol --json"],
        recipeChange: "In repro.nim, link " & key & " as a shared library " &
          "in this profile (or merge its " & $imageCount & " consumers into " &
          "one multi-call binary): " & humanBytes(float(dup)) & " of it is " &
          "copied into " & $imageCount & " images.")
      break
  result.settleStatus()

proc duplicationEnvelope*(artifacts: openArray[ArtifactSummary];
                          unit: DuplicationUnit;
                          scope: EnvelopeScope; against: MeasuredAgainst;
                          gaps: openArray[string] = [];
                          extraRows: openArray[JsonNode] = []): Envelope =
  ## The join over summaries already in memory, in path order.
  var sorted = @artifacts
  sorted.sort(proc(x, y: ArtifactSummary): int = cmp(x.path, y.path))
  var j: DuplicationJoin
  for a in sorted: j.add a
  j.envelope(unit, scope, against, gaps, extraRows)

proc storePathBytes*(path: string): int64 =
  ## Apparent bytes of a store path, each inode once.
  var seen = initHashSet[(uint64, uint64)]()
  proc add(p: string): int64 =
    let info = getFileInfo(p, followSymlink = false)
    let key = (uint64(info.id.device), uint64(info.id.file))
    if key in seen: return 0
    seen.incl key
    info.size
  if not (dirExists(path) or fileExists(path) or symlinkExists(path)):
    return 0
  result = add(path)
  if dirExists(path) and not symlinkExists(path):
    for p in walkDirRec(path, yieldFilter = {pcFile, pcDir, pcLinkToFile, pcLinkToDir},
                        followFilter = {pcDir}):
      result += add(p)

proc closureDuplicationRows*(storePaths: openArray[string];
                             sizeOf: proc (p: string): int64 = storePathBytes): seq[JsonNode] =
  ## One row per package present at more than one store path of a Nix
  ## closure. Its duplicated bytes are all but the largest copy.
  var byPackage = initTable[string, seq[string]]()
  for p in storePaths:
    let entry = p.extractFilename
    if entry.len <= 33 or entry[32] != '-': continue
    byPackage.mgetOrPut(packageNameOfStoreEntry(entry[33 .. ^1]), @[]).add p
  var names: seq[string]
  for k, v in byPackage:
    if v.len > 1: names.add k
  names.sort()
  for n in names:
    var paths = byPackage[n]
    paths.sort()
    var sizes = newJArray()
    var total, largest = 0'i64
    for p in paths:
      let b = sizeOf(p)
      total += b
      largest = max(largest, b)
      sizes.add %*{"store_path": p, "bytes": measured(b)}
    result.add %*{"row": "nix-package", "package": n, "store_paths": sizes,
                  "copies": paths.len, "duplicated_bytes": measured(total - largest)}

const DuplicationTableColumns* = [
  LayoutColumn(title: "row", key: "row"),
  LayoutColumn(title: "subject", key: "subject"),
  LayoutColumn(title: "duplicated", key: "duplicated_bytes", bytes: true),
  LayoutColumn(title: "summed", key: "summed_bytes", bytes: true),
  LayoutColumn(title: "union", key: "union_bytes", bytes: true),
  LayoutColumn(title: "factor", key: "duplication_factor")]

proc renderDuplicationTable*(env: Envelope): string =
  ## The table form. Each row's subject is whatever it is about.
  var shown = env
  shown.rows = @[]
  for r in env.rows:
    var c = r.copy
    let subject =
      case r{"row"}.getStr
      of "total": $r{"images"}.getInt & " images"
      of "unit-kind": r{"unit_kind"}.getStr
      of "symbol": r{"symbol"}.getStr & " x" & $r{"copies"}.getInt
      of "nix-package": r{"package"}.getStr & " x" & $r{"copies"}.getInt
      of "superseded": $r{"count"}.getInt & " older Cargo variants"
      else: r{r{"row"}.getStr}.getStr
    c["subject"] = %subject
    shown.rows.add c
  shown.renderLayoutTable(DuplicationTableColumns)
