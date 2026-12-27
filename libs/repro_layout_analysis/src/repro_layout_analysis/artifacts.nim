## The artifacts the layout tools read, reduced to what T2 and T3 need, and
## the derived-store table that caches that reduction by content digest
## (`Build-Layout-Analysis-And-Search.md` § Derived storage).
##
## An artifact is a file: an object, a linked image, or an archive whose
## object members are its units. Its summary keeps, per unit, the sections
## (name, role, size, on-disk size, COMDAT group) and the defined symbols of
## non-zero size in loaded sections (name, size, binding, source file,
## section role, COMDAT group, identity digest). The summary depends only on
## the file's bytes, so it is stored under the file's BLAKE3 digest and a
## second analysis of an unchanged artifact reads the store instead of the
## file's symbol table.
##
## The store is SQLite (`link-facts.sqlite` in the project's derived-store
## directory), opened through `repro_local_store`'s binding. It is a cache:
## deleting it loses nothing but time.

import std/[algorithm, json, math, os, options, sets, strutils, tables, times]
from repro_core/paths import extendedPath
import repro_hcr_linkgraph/[archive, binary, section_roles]
import repro_local_store/sqlite3_binding
import ./envelope

type
  SectionSummary* = object
    name*: string
    segment*: string
    role*: SectionRole
    size*: uint64
    fileSize*: uint64
    comdat*: string

  SymbolSummary* = object
    name*: string
    size*: uint64
    sizeInferred*: bool
    binding*: SymbolBinding
    symType*: BinarySymbolType
    sourceFile*: string
    role*: SectionRole ## the role of the section that holds it
    comdat*: string    ## the COMDAT group of that section, "" outside one
    identity*: string  ## relocation-normalized digest, "" when not comparable

  UnitSummary* = object
    member*: string ## archive member name; "" for a plain file
    format*: BinaryFormat
    kind*: BinaryKind
    machine*: string
    needed*: seq[string]
    notes*: seq[string]
    sections*: seq[SectionSummary]
    symbols*: seq[SymbolSummary]

  ArtifactSummary* = object
    path*: string
    digest*: string
    fileBytes*: int64
    isArchive*: bool
    archiveFormat*: string
    members*: seq[string] ## every archive member, objects or not
    units*: seq[UnitSummary]
    gaps*: seq[string]    ## what could not be read, as sentences
    fromStore*: bool

  LinkFactsStore* = object
    db: Database
    open*: bool

const
  StoreSchemaVersion = 1
  LinkFactsFileName* = "link-facts.sqlite"

# ---------------------------------------------------------------------------
# Numbers and tables of the present-state tools, over the shared envelope
# (`envelope.nim`, which BLO-M2 and BLO-M3 share).
# ---------------------------------------------------------------------------

proc newLayoutEnvelope*(tool: string; scope: EnvelopeScope;
                        against: MeasuredAgainst): Envelope =
  Envelope(tool: tool, scope: scope, measuredAgainst: against)

proc measured*(value: int64 | int | uint64; basis = bArtifact): JsonNode =
  ## A byte count or count read from an artifact: `{"value", "basis"}`.
  measuredJson(float(value), basis)

proc measuredRatio*(value: float; basis = bArtifact): JsonNode =
  measuredJson(value, basis)

proc missingMeasure*(reason: string; basis = bArtifact): JsonNode =
  ## A number that could not be obtained: `"value": null`, never 0, with the
  ## reason beside it.
  result = measuredJson(NaN, basis)
  result["missing"] = %reason

proc numberValue*(node: JsonNode): Option[float] =
  ## The value of a measured number; none when it is missing.
  if node.isNil or node.kind != JObject: return none(float)
  let v = node{"value"}
  if v.isNil: return none(float)
  case v.kind
  of JInt: some(float(v.getBiggestInt))
  of JFloat: some(v.getFloat)
  else: none(float)

proc humanBytes*(n: float): string =
  const units = ["B", "KiB", "MiB", "GiB", "TiB"]
  var v = n
  var u = 0
  while abs(v) >= 1024.0 and u < units.high:
    v /= 1024.0
    inc u
  if u == 0: $int64(v) & " B"
  else: formatFloat(v, ffDecimal, 2) & " " & units[u]

type
  LayoutColumn* = object
    title*: string
    key*: string     ## a row key; `a.b` reaches into a nested object
    bytes*: bool     ## print the value as a byte count

proc lookupKey(row: JsonNode; key: string): JsonNode =
  result = row
  for part in key.split('.'):
    if result.isNil or result.kind != JObject: return nil
    result = result{part}

proc renderLayoutTable*(env: Envelope; columns: openArray[LayoutColumn]): string =
  ## The envelope as text through the shared `renderEnvelopeText`, with
  ## nested keys flattened and byte counts made readable.
  var shown = env
  shown.rows = @[]
  var headers, keys: seq[string]
  for i, c in columns:
    headers.add c.title
    keys.add "c" & $i
  for row in env.rows:
    var flat = newJObject()
    for i, c in columns:
      let v = lookupKey(row, c.key)
      let n = numberValue(v)
      flat["c" & $i] =
        if c.bytes and n.isSome: %humanBytes(n.get)
        elif c.bytes and v != nil and v.kind in {JInt, JFloat}: %humanBytes(v.getFloat)
        else: %cellText(v)
    shown.rows.add flat
  renderEnvelopeText(shown, headers, keys)

proc unitLabel*(a: ArtifactSummary; u: UnitSummary): string =
  if u.member.len > 0: a.path & "(" & u.member & ")" else: a.path

# ---------------------------------------------------------------------------
# Reduction.
# ---------------------------------------------------------------------------

proc summarizeUnit(facts: BinaryFacts; member: string): UnitSummary =
  result = UnitSummary(member: member, format: facts.format, kind: facts.kind,
    machine: facts.machine, needed: facts.needed, notes: facts.notes)
  for s in facts.sections:
    result.sections.add SectionSummary(name: s.name, segment: s.segment,
      role: s.role, size: s.size, fileSize: s.fileSize, comdat: s.comdat)
  for sym in facts.symbols:
    if sym.size == 0'u64:
      continue
    let section = facts.sections[sym.sectionIndex]
    if section.role in {srDebug, srOther}:
      continue
    result.symbols.add SymbolSummary(name: sym.name, size: sym.size,
      sizeInferred: sym.sizeInferred, binding: sym.binding,
      symType: sym.symType, sourceFile: sym.sourceFile, role: section.role,
      comdat: section.comdat, identity: facts.symbolIdentityDigest(sym))

proc summarizeArtifact*(path, data: string): ArtifactSummary =
  ## Parse an artifact's bytes. Members and files this reader cannot parse
  ## are named in `gaps`; a malformed archive or image raises.
  result = ArtifactSummary(path: path, digest: fileDigest(data),
                           fileBytes: int64(data.len))
  if isArchiveData(data):
    let archive = parseArchive(data, path)
    result.isArchive = true
    result.archiveFormat = $archive.format
    for m in archive.members:
      result.members.add m.name
      let bytes =
        try: archive.memberData(data, m)
        except IOError, OSError:
          result.gaps.add "thin-archive member " & m.name & " of " & path &
            " is not readable"
          continue
        except ArchiveMemberPathError as e:
          result.gaps.add e.msg & " (not read)"
          continue
      if not isBinaryData(bytes):
        continue # lib.rmeta, import descriptors, ...
      try:
        result.units.add summarizeUnit(parseBinary(bytes, archive.memberLabel(m)), m.name)
      except UnsupportedBinaryError as e:
        result.gaps.add e.msg
      except ValueError as e:
        result.gaps.add "member " & m.name & " of " & path & " is malformed: " & e.msg
  else:
    try:
      result.units.add summarizeUnit(parseBinary(data, path), "")
    except UnsupportedBinaryError as e:
      result.gaps.add e.msg

# ---------------------------------------------------------------------------
# The derived-store table.
# ---------------------------------------------------------------------------

const SchemaSql = """
CREATE TABLE IF NOT EXISTS link_facts_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS link_artifacts (
  digest TEXT PRIMARY KEY, file_bytes INTEGER NOT NULL,
  is_archive INTEGER NOT NULL, archive_format TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS link_members (
  digest TEXT NOT NULL, ordinal INTEGER NOT NULL, name TEXT NOT NULL,
  PRIMARY KEY (digest, ordinal));
CREATE TABLE IF NOT EXISTS link_gaps (
  digest TEXT NOT NULL, ordinal INTEGER NOT NULL, text TEXT NOT NULL,
  PRIMARY KEY (digest, ordinal));
CREATE TABLE IF NOT EXISTS link_units (
  digest TEXT NOT NULL, unit INTEGER NOT NULL, member TEXT NOT NULL,
  format TEXT NOT NULL, kind TEXT NOT NULL, machine TEXT NOT NULL,
  needed TEXT NOT NULL, notes TEXT NOT NULL,
  PRIMARY KEY (digest, unit));
CREATE TABLE IF NOT EXISTS link_sections (
  digest TEXT NOT NULL, unit INTEGER NOT NULL, ordinal INTEGER NOT NULL,
  name TEXT NOT NULL, segment TEXT NOT NULL, role TEXT NOT NULL,
  size INTEGER NOT NULL, file_size INTEGER NOT NULL, comdat TEXT NOT NULL,
  PRIMARY KEY (digest, unit, ordinal));
CREATE TABLE IF NOT EXISTS link_symbols (
  digest TEXT NOT NULL, unit INTEGER NOT NULL, ordinal INTEGER NOT NULL,
  name TEXT NOT NULL, size INTEGER NOT NULL, size_inferred INTEGER NOT NULL,
  binding TEXT NOT NULL, sym_type TEXT NOT NULL, source_file TEXT NOT NULL,
  role TEXT NOT NULL, comdat TEXT NOT NULL, identity TEXT NOT NULL,
  PRIMARY KEY (digest, unit, ordinal));
"""

proc openLinkFactsStore*(path: string): LinkFactsStore =
  createDir(path.parentDir)
  result.db = sqlite3_binding.open(path)
  result.db.exec(SchemaSql)
  var s = result.db.prepare("SELECT value FROM link_facts_meta WHERE key = 'schema'")
  var stored = ""
  if s.step() == SqliteRow:
    stored = s.columnText(0)
  s.finalize()
  if stored.len == 0:
    result.db.exec("INSERT INTO link_facts_meta(key, value) VALUES ('schema', '" &
      $StoreSchemaVersion & "')")
  elif stored != $StoreSchemaVersion:
    # A cache from another schema: start it again rather than misread it.
    for t in ["link_artifacts", "link_members", "link_gaps", "link_units",
              "link_sections", "link_symbols"]:
      result.db.exec("DELETE FROM " & t)
    result.db.exec("UPDATE link_facts_meta SET value = '" & $StoreSchemaVersion &
      "' WHERE key = 'schema'")
  result.open = true

proc close*(store: var LinkFactsStore) =
  if store.open:
    store.db.close()
    store.open = false

proc parseEnumText[T: enum](text: string): T =
  for v in T:
    if $v == text: return v
  raise newException(ValueError, "unknown value in link-facts store: " & text)

proc lookup*(store: LinkFactsStore; digest: string): Option[ArtifactSummary] =
  if not store.open:
    return none(ArtifactSummary)
  var a = ArtifactSummary(digest: digest, fromStore: true)
  var s = store.db.prepare("SELECT file_bytes, is_archive, archive_format " &
    "FROM link_artifacts WHERE digest = ?")
  s.bindText(1, digest)
  if s.step() != SqliteRow:
    s.finalize()
    return none(ArtifactSummary)
  a.fileBytes = s.columnInt(0)
  a.isArchive = s.columnInt(1) != 0
  a.archiveFormat = s.columnText(2)
  s.finalize()
  s = store.db.prepare("SELECT name FROM link_members WHERE digest = ? ORDER BY ordinal")
  s.bindText(1, digest)
  while s.step() == SqliteRow: a.members.add s.columnText(0)
  s.finalize()
  s = store.db.prepare("SELECT text FROM link_gaps WHERE digest = ? ORDER BY ordinal")
  s.bindText(1, digest)
  while s.step() == SqliteRow: a.gaps.add s.columnText(0)
  s.finalize()
  s = store.db.prepare("SELECT member, format, kind, machine, needed, notes " &
    "FROM link_units WHERE digest = ? ORDER BY unit")
  s.bindText(1, digest)
  while s.step() == SqliteRow:
    var u = UnitSummary(member: s.columnText(0),
      format: parseEnumText[BinaryFormat](s.columnText(1)),
      kind: parseEnumText[BinaryKind](s.columnText(2)), machine: s.columnText(3))
    let needed = s.columnText(4)
    if needed.len > 0: u.needed = needed.split('\n')
    let notes = s.columnText(5)
    if notes.len > 0: u.notes = notes.split('\n')
    a.units.add u
  s.finalize()
  s = store.db.prepare("SELECT unit, name, segment, role, size, file_size, comdat " &
    "FROM link_sections WHERE digest = ? ORDER BY unit, ordinal")
  s.bindText(1, digest)
  while s.step() == SqliteRow:
    let u = int(s.columnInt(0))
    a.units[u].sections.add SectionSummary(name: s.columnText(1),
      segment: s.columnText(2), role: parseSectionRole(s.columnText(3)),
      size: uint64(s.columnInt(4)), fileSize: uint64(s.columnInt(5)),
      comdat: s.columnText(6))
  s.finalize()
  s = store.db.prepare("SELECT unit, name, size, size_inferred, binding, sym_type, " &
    "source_file, role, comdat, identity FROM link_symbols WHERE digest = ? " &
    "ORDER BY unit, ordinal")
  s.bindText(1, digest)
  while s.step() == SqliteRow:
    let u = int(s.columnInt(0))
    a.units[u].symbols.add SymbolSummary(name: s.columnText(1),
      size: uint64(s.columnInt(2)), sizeInferred: s.columnInt(3) != 0,
      binding: parseEnumText[SymbolBinding](s.columnText(4)),
      symType: parseEnumText[BinarySymbolType](s.columnText(5)),
      sourceFile: s.columnText(6), role: parseSectionRole(s.columnText(7)),
      comdat: s.columnText(8), identity: s.columnText(9))
  s.finalize()
  some(a)

proc record*(store: LinkFactsStore; a: ArtifactSummary) =
  if not store.open:
    return
  store.db.exec("BEGIN IMMEDIATE")
  try:
    for t in ["link_artifacts", "link_members", "link_gaps", "link_units",
              "link_sections", "link_symbols"]:
      var d = store.db.prepare("DELETE FROM " & t & " WHERE digest = ?")
      d.bindText(1, a.digest)
      discard d.step()
      d.finalize()
    var s = store.db.prepare("INSERT INTO link_artifacts VALUES (?, ?, ?, ?)")
    s.bindText(1, a.digest)
    s.bindInt(2, a.fileBytes)
    s.bindInt(3, if a.isArchive: 1 else: 0)
    s.bindText(4, a.archiveFormat)
    discard s.step()
    s.finalize()
    s = store.db.prepare("INSERT INTO link_members VALUES (?, ?, ?)")
    for i, m in a.members:
      s.reset()
      s.bindText(1, a.digest); s.bindInt(2, i); s.bindText(3, m)
      discard s.step()
    s.finalize()
    s = store.db.prepare("INSERT INTO link_gaps VALUES (?, ?, ?)")
    for i, g in a.gaps:
      s.reset()
      s.bindText(1, a.digest); s.bindInt(2, i); s.bindText(3, g)
      discard s.step()
    s.finalize()
    var su = store.db.prepare("INSERT INTO link_units VALUES (?, ?, ?, ?, ?, ?, ?, ?)")
    var ss = store.db.prepare("INSERT INTO link_sections VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)")
    var sy = store.db.prepare("INSERT INTO link_symbols VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)")
    for ui, u in a.units:
      su.reset()
      su.bindText(1, a.digest); su.bindInt(2, ui); su.bindText(3, u.member)
      su.bindText(4, $u.format); su.bindText(5, $u.kind); su.bindText(6, u.machine)
      su.bindText(7, u.needed.join("\n")); su.bindText(8, u.notes.join("\n"))
      discard su.step()
      for i, sec in u.sections:
        ss.reset()
        ss.bindText(1, a.digest); ss.bindInt(2, ui); ss.bindInt(3, i)
        ss.bindText(4, sec.name); ss.bindText(5, sec.segment); ss.bindText(6, $sec.role)
        ss.bindInt(7, int64(sec.size)); ss.bindInt(8, int64(sec.fileSize))
        ss.bindText(9, sec.comdat)
        discard ss.step()
      for i, sym in u.symbols:
        sy.reset()
        sy.bindText(1, a.digest); sy.bindInt(2, ui); sy.bindInt(3, i)
        sy.bindText(4, sym.name); sy.bindInt(5, int64(sym.size))
        sy.bindInt(6, if sym.sizeInferred: 1 else: 0)
        sy.bindText(7, $sym.binding); sy.bindText(8, $sym.symType)
        sy.bindText(9, sym.sourceFile); sy.bindText(10, $sym.role)
        sy.bindText(11, sym.comdat); sy.bindText(12, sym.identity)
        discard sy.step()
    su.finalize(); ss.finalize(); sy.finalize()
    store.db.exec("COMMIT")
  except CatchableError:
    store.db.exec("ROLLBACK")
    raise

proc storedArtifactCount*(store: LinkFactsStore): int =
  if not store.open: return 0
  var s = store.db.prepare("SELECT COUNT(*) FROM link_artifacts")
  if s.step() == SqliteRow: result = int(s.columnInt(0))
  s.finalize()

# ---------------------------------------------------------------------------
# Loading and discovery.
# ---------------------------------------------------------------------------

proc loadArtifact*(path: string; store: LinkFactsStore): ArtifactSummary =
  ## The summary of the artifact at `path`, from the store when its digest is
  ## there, else parsed and recorded.
  ##
  ## A THIN ARCHIVE IS NEVER CACHED. It holds only member headers; its members'
  ## bytes live in separate files, so the archive's digest does not change
  ## when a member is rebuilt with the same name and size, and a cached
  ## summary would report the old member's symbols. It is parsed every time,
  ## from the member files as they are now.
  let data = readFile(extendedPath(path))
  if data.startsWith(ThinMagic):
    return summarizeArtifact(path, data)
  let digest = fileDigest(data)
  let cached = store.lookup(digest)
  if cached.isSome:
    result = cached.get
    result.path = path
    return
  result = summarizeArtifact(path, data)
  store.record(result)

proc looksLikeArtifact*(path: string): bool =
  ## Whether the file starts like an archive, an object or an image. Reads
  ## at most 8 bytes.
  var f: File
  if not open(f, extendedPath(path)):
    return false
  defer: f.close()
  var head = newString(8)
  let n = f.readBuffer(addr head[0], 8)
  if n < 4:
    return false
  head.setLen(n)
  isArchiveData(head) or isBinaryData(head)

proc cargoVariantName*(fileName: string): string =
  ## `name` for a Cargo `deps/` artifact `name-<16 hex>[.ext]`, else "".
  let stem = fileName.splitFile.name
  let dash = stem.rfind('-')
  if dash <= 0 or stem.len - dash - 1 != 16:
    return ""
  for c in stem[dash + 1 .. ^1]:
    if c notin HexDigits: return ""
  stem[0 ..< dash] & fileName.splitFile.ext

proc discoverArtifacts*(roots: openArray[string]; gaps: var seq[string];
                        superseded: var seq[string]): seq[string] =
  ## Every artifact under `roots` (files, or directories walked
  ## recursively), each file once: hard links and symlinks to a file already
  ## found are dropped. Of the Cargo variants `name-<hash>` of one artifact
  ## name in one directory, only the newest is kept (cargo links the
  ## newest); the others are returned in `superseded`. They are stale build
  ## units, not missing inputs, so they are not gaps.
  var seen = initHashSet[(uint64, uint64)]()
  var found: seq[string]
  template consider(path: string) =
    let p = path
    try:
      let info = getFileInfo(p, followSymlink = true)
      if info.kind == pcFile:
        let key = (uint64(info.id.device), uint64(info.id.file))
        if key notin seen and looksLikeArtifact(p):
          seen.incl key
          found.add p
    except OSError:
      gaps.add "unreadable: " & p
  var ordered = @roots
  ordered.sort()
  for r in ordered:
    if dirExists(r):
      var files: seq[string]
      for p in walkDirRec(r, yieldFilter = {pcFile, pcLinkToFile}):
        files.add p
      files.sort()
      for p in files: consider(p)
    elif fileExists(r):
      consider(r)
    else:
      gaps.add "not found: " & r
  # Newest per Cargo variant name.
  var newest = initTable[string, (Time, string)]()
  for p in found:
    let v = cargoVariantName(p.extractFilename)
    if v.len == 0: continue
    let key = p.parentDir / v
    let t = getLastModificationTime(p)
    if key notin newest or t > newest[key][0] or
        (t == newest[key][0] and p > newest[key][1]):
      newest[key] = (t, p)
  for p in found:
    let v = cargoVariantName(p.extractFilename)
    if v.len > 0 and newest[p.parentDir / v][1] != p:
      superseded.add p
      continue
    result.add p
