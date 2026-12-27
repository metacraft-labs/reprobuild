## What `repro graph --view=sections|duplication` cannot read is a GAP, never
## an abort and never a stale or out-of-tree answer.
##
## 1. A WRAPPED SYMBOL SIZE. An ELF symbol at offset 8 of a 16-byte `.text`
##    with `st_size` = 2^64 - 8 made `rel + size` wrap to 0, pass the bound,
##    and reach `newSeq[byte](int(size))`: `RangeDefect`, which the views'
##    `except CatchableError` does not catch. The symbol must now be read
##    with no comparable bytes (identity ""), and `relocationSitesIn` must
##    still find the relocation inside it (its `lo + size` saturates instead
##    of wrapping below `lo`).
## 2. OVERSIZED FIELDS (the shared reader bounds): an archive member whose
##    `e_shoff` lies above `high(int)` is a gap naming the member while its
##    siblings are still read; a plain object with that field, and an
##    archive whose member size runs past its end, raise `ValueError` (the
##    views report "could not read"), never a Defect.
## 3. THIN ARCHIVES ARE NOT CACHED. A thin archive holds only headers, so
##    rebuilding a member with the same name and size leaves the archive's
##    digest unchanged. The facts must follow the member file: after the
##    rebuild the new symbol is reported. The control is a regular archive,
##    which IS served from the store on its second read.
## 4. THIN MEMBERS STAY UNDER THE ARCHIVE'S DIRECTORY. `../outside.o` and an
##    absolute member name are refused as gaps and not read, while
##    `sub/../ok.o` (inside) is read.
##
## The ELF objects are written byte by byte: a malformed object is the input
## under test, and the thin-archive cases need two member files of exactly
## the same size, which a compiler does not promise.

import std/[os, strutils, tempfiles, unittest]
import repro_hcr_linkgraph/[archive, binary]
import repro_layout_analysis

proc putU16(s: var string; at: int; v: uint64) =
  for i in 0 ..< 2: s[at + i] = char((v shr (8 * i)) and 0xff)

proc putU32(s: var string; at: int; v: uint64) =
  for i in 0 ..< 4: s[at + i] = char((v shr (8 * i)) and 0xff)

proc putU64(s: var string; at: int; v: uint64) =
  for i in 0 ..< 8: s[at + i] = char((v shr (8 * i)) and 0xff)

const
  TextOff = 64
  TextLen = 16
  RelaOff = TextOff + TextLen          # one Elf64_Rela, 24 bytes
  SymOff = RelaOff + 24                # three Elf64_Sym: null, f, g
  StrOff = SymOff + 3 * 24
  ShOff = StrOff + 64                  # .strtab and .shstrtab, padded
  SymbolF = SymOff + 24                ## the Elf64_Sym of the symbol at +8

proc relocatableObject(symbol = "f_symbol"; size = 8'u64): string =
  ## ET_REL x86_64: `.text` (16 bytes), `.rela.text` (one R_X86_64_PC32 at
  ## offset 12), `.symtab` with `<symbol>` at offset 8 of `.text` (st_size
  ## `size`) and `g` at 0, `.strtab`, `.shstrtab`.
  doAssert symbol.len == 8
  result = newString(ShOff + 6 * 64)
  result[0 ..< 4] = "\x7fELF"
  result[4] = '\x02'; result[5] = '\x01'; result[6] = '\x01'
  result.putU16(16, 1)
  result.putU16(18, 62)
  result.putU64(0x28, ShOff)
  result.putU16(0x34, 64); result.putU16(0x3a, 64)
  result.putU16(0x3c, 6); result.putU16(0x3e, 5)
  for i in 0 ..< TextLen: result[TextOff + i] = char(0x90 + i)
  result.putU64(RelaOff, 12)                       # r_offset
  result.putU64(RelaOff + 8, (1'u64 shl 32) or 2)  # sym 1, R_X86_64_PC32
  let strtab = "\0" & symbol & "\0g\0"
  # Symbol 1: <symbol>, GLOBAL FUNC, section 1, value 8.
  result.putU32(SymbolF, 1)
  result[SymbolF + 4] = char(0x12)
  result.putU16(SymbolF + 6, 1)
  result.putU64(SymbolF + 8, 8)
  result.putU64(SymbolF + 16, size)
  # Symbol 2: g, GLOBAL FUNC, section 1, value 0, size 8.
  let g = SymOff + 48
  result.putU32(g, uint64(symbol.len + 2))
  result[g + 4] = char(0x12)
  result.putU16(g + 6, 1)
  result.putU64(g + 16, 8)
  let shstr = "\0.text\0.rela.text\0.symtab\0.strtab\0.shstrtab\0"
  result[StrOff ..< StrOff + strtab.len] = strtab
  let shstrOff = StrOff + 16
  result[shstrOff ..< shstrOff + shstr.len] = shstr
  doAssert shstrOff + shstr.len <= ShOff
  proc section(s: var string; i: int; name, typ: uint32; flags: uint64;
               offset, size: int; link = 0'u32; info = 0'u32; entsize = 0'u64) =
    let h = ShOff + i * 64
    s.putU32(h, name); s.putU32(h + 4, typ); s.putU64(h + 8, flags)
    s.putU64(h + 24, uint64(offset)); s.putU64(h + 32, uint64(size))
    s.putU32(h + 40, link); s.putU32(h + 44, info); s.putU64(h + 56, entsize)
  result.section(1, 1, 1, 0x6, TextOff, TextLen)
  result.section(2, 7, 4, 0x40, RelaOff, 24, link = 3, info = 1, entsize = 24)
  result.section(3, 18, 2, 0, SymOff, 72, link = 4, info = 1, entsize = 24)
  result.section(4, 26, 3, 0, StrOff, strtab.len)
  result.section(5, 34, 3, 0, shstrOff, shstr.len)

proc arHeader(name: string; size: int): string =
  name.alignLeft(16) & "0".alignLeft(12) & "0".alignLeft(6) &
    "0".alignLeft(6) & "644".alignLeft(8) & ($size).alignLeft(10) & "`\n"

proc regularArchive(members: openArray[(string, string)]): string =
  result = ArMagic
  for (name, bytes) in members:
    result.add arHeader(name & "/", bytes.len) & bytes
    if bytes.len mod 2 == 1: result.add '\n'

proc thinArchive(members: openArray[(string, int)]): string =
  ## Every name goes through the long-name table, as GNU `ar --thin` writes
  ## names with directories in them.
  var table = ""
  var offsets: seq[int]
  for (name, _) in members:
    offsets.add table.len
    table.add name & "/\n"
  result = ThinMagic & arHeader("//", table.len) & table
  if table.len mod 2 == 1: result.add '\n'
  for i, (_, size) in members:
    result.add arHeader("/" & $offsets[i], size)

proc symbolNamed(a: ArtifactSummary; name: string): SymbolSummary =
  for u in a.units:
    for s in u.symbols:
      if s.name == name: return s
  raise newException(KeyError, "no symbol " & name & " in " & a.path)

proc names(a: ArtifactSummary): seq[string] =
  for u in a.units:
    for s in u.symbols: result.add s.name

template noDefect(label: string; body: untyped) =
  ## `body` may raise `ValueError` or nothing; a Defect fails the case by name.
  var defect = ""
  try:
    body
  except Defect as e:
    defect = $e.name & ": " & e.msg
  checkpoint label & (if defect.len > 0: " raised " & defect else: "")
  check defect == ""

suite "malformed artifacts are gaps":

  test "t_a_wrapped_symbol_size_has_no_bytes_and_keeps_its_relocations":
    let ok = summarizeArtifact("ok.o", relocatableObject())
    check ok.symbolNamed("f_symbol").identity.startsWith("blake3-256:") # vacuity
    let bad = relocatableObject(size = high(uint64) - 7) # 2^64 - 8
    noDefect("summarizeArtifact"):
      let a = summarizeArtifact("bad.o", bad)
      check a.symbolNamed("f_symbol").identity == ""
      check a.symbolNamed("g").identity.startsWith("blake3-256:")
    noDefect("relocationSitesIn"):
      let facts = parseBinary(bad, "bad.o")
      var f: BinarySymbol
      for s in facts.symbols:
        if s.name == "f_symbol": f = s
      check facts.symbolBytes(f).len == 0
      let sites = facts.relocationSitesIn(f)
      check sites.len == 1 and sites[0].offset == 12

  test "t_oversized_header_fields_are_value_errors_or_member_gaps":
    var badObject = relocatableObject()
    badObject.putU64(0x28, 0xffff_ffff_ffff_ff00'u64)
    noDefect("archive with a bad member"):
      let a = summarizeArtifact("lib.a",
        regularArchive([("good.o", relocatableObject()), ("bad.o", badObject)]))
      check a.members == @["good.o", "bad.o"]
      check "f_symbol" in a.names # the good member is still read
      var named = false
      for gap in a.gaps:
        if "member bad.o of lib.a is malformed" in gap: named = true
      checkpoint $a.gaps
      check named
    for (label, bytes) in [
        ("object with e_shoff above high(int)", badObject),
        ("archive member past the end",
         ArMagic & arHeader("big.o/", 999_999_999) & "abcd")]:
      var refused = false
      noDefect(label):
        try:
          discard summarizeArtifact("bad", bytes)
        except ValueError:
          refused = true
      check refused

suite "thin archives":

  test "t_a_rebuilt_thin_archive_member_is_read_again":
    let dir = createTempDir("thin_cache_", "")
    defer: removeDir(dir)
    var store = openLinkFactsStore(dir / "derived" / LinkFactsFileName)
    defer: store.close()
    writeFile(dir / "m.o", relocatableObject("alpha_v1"))
    writeFile(dir / "libthin.a", thinArchive([("m.o", getFileSize(dir / "m.o").int)]))
    writeFile(dir / "libreg.a", regularArchive([("m.o", readFile(dir / "m.o"))]))
    let first = loadArtifact(dir / "libthin.a", store)
    check "alpha_v1" in first.names
    # Control: a regular archive is recorded and served from the store.
    discard loadArtifact(dir / "libreg.a", store)
    check loadArtifact(dir / "libreg.a", store).fromStore
    let recorded = store.storedArtifactCount
    # Rebuild the member: same name, same size, other symbol.
    let archiveBytes = readFile(dir / "libthin.a")
    writeFile(dir / "m.o", relocatableObject("omega_v2"))
    check readFile(dir / "libthin.a") == archiveBytes # same digest
    let second = loadArtifact(dir / "libthin.a", store)
    check not second.fromStore
    check "omega_v2" in second.names
    check "alpha_v1" notin second.names
    check store.storedArtifactCount == recorded # thin archives not recorded

  test "t_thin_member_names_outside_the_archive_directory_are_gaps":
    let dir = createTempDir("thin_paths_", "")
    defer: removeDir(dir)
    createDir(dir / "lib")
    createDir(dir / "lib" / "sub")
    let obj = relocatableObject()
    writeFile(dir / "outside.o", obj)        # ../outside.o from lib/
    writeFile(dir / "absolute.o", obj)
    writeFile(dir / "lib" / "ok.o", obj)
    let absolute = dir / "absolute.o"
    writeFile(dir / "lib" / "libthin.a", thinArchive([
      ("../outside.o", obj.len), (absolute, obj.len), ("sub/../ok.o", obj.len)]))
    let a = summarizeArtifact(dir / "lib" / "libthin.a",
                              readFile(dir / "lib" / "libthin.a"))
    checkpoint $a.gaps
    check a.members == @["../outside.o", absolute, "sub/../ok.o"]
    check a.units.len == 1 # only sub/../ok.o was read
    check a.units[0].member == "sub/../ok.o"
    var escaping, absoluteRefused = false
    for gap in a.gaps:
      if "'../outside.o' leaves the archive's directory" in gap: escaping = true
      if "'" & absolute & "' is absolute" in gap: absoluteRefused = true
    check escaping
    check absoluteRefused
