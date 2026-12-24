## Format-neutral facts about an object file or a linked image: the input of
## the layout-analysis tools (T1-T3 of `Build-Layout-Analysis-And-Search.md`).
##
## `elf.nim`, `macho.nim` and `coff.nim` read one architecture's relocatable
## objects in the depth hot-code reloading needs. This reader is broader and
## shallower: every ELF64, Mach-O 64-bit and COFF/PE file, relocatable or
## linked, reduced to what the analyses need:
##
## - sections with flags, memory size, bytes in the file and a role
##   (`section_roles.nim`);
## - defined symbols with sizes. ELF records sizes; Mach-O and COFF do not,
##   so a symbol's size there is the distance to the next symbol of its
##   section, or to the section's end, and is marked `sizeInferred`;
## - the libraries an image needs (`DT_NEEDED`, `LC_LOAD_*DYLIB`, PE import
##   descriptors);
## - COMDAT groups (ELF `SHT_GROUP`, COFF `IMAGE_SCN_LNK_COMDAT`);
## - relocation sites, wherever the file has them: every relocatable object,
##   and an ELF image linked with `--emit-relocs`. They are what makes
##   `normalizedSymbolBytes` a relocation-normalized identity.
##
## Structural defects raise `ValueError`. A file that is a valid container of
## an unsupported kind (a 32-bit ELF, a universal Mach-O) raises
## `UnsupportedBinaryError` so callers can report it as a gap rather than a
## failure.
##
## NO FIELD OF THE FILE REACHES AN `int` UNCHECKED. Every 64-bit offset,
## size or count is compared against the file's length (`fileOffset`,
## `checkRange`, `checkedCount`) BEFORE it is converted or multiplied, and
## the comparisons are written so they cannot wrap (`size > len - offset`,
## never `offset + size > len`). A malformed or hostile file therefore
## raises `ValueError` -- a gap -- and never `RangeDefect`, `OverflowDefect`
## or `IndexDefect`, which no caller's `except CatchableError` would catch.

import std/[algorithm, strutils, tables]
from repro_core/paths import extendedPath
import repro_hash
import repro_hcr_linkgraph/section_roles

type
  UnsupportedBinaryError* = object of ValueError

  BinaryFormat* = enum
    bfElf = "elf"
    bfMachO = "macho"
    bfCoff = "coff"
    bfPe = "pe"

  BinaryKind* = enum
    bkRelocatable = "object"
    bkExecutable = "executable"
    bkSharedLibrary = "shared-library"
    bkOther = "other"

  SymbolBinding* = enum
    sbLocal = "local"
    sbGlobal = "global"
    sbWeak = "weak"

  BinarySymbolType* = enum
    bstFunction = "function"
    bstData = "data"
    bstOther = "other"

  BinarySection* = object
    index*: int
    name*: string
    segment*: string     ## Mach-O only
    flags*: uint64
    sectionType*: uint32 ## ELF sh_type; Mach-O and COFF: 0
    address*: uint64     ## VA (ELF/Mach-O), RVA (PE), 0 in most objects
    size*: uint64        ## the section's size in memory
    fileOffset*: uint64
    fileSize*: uint64    ## bytes in the file; 0 for .bss and zero-fill
    role*: SectionRole
    comdat*: string      ## the COMDAT group signature, "" outside one

  BinarySymbol* = object
    name*: string
    sectionIndex*: int ## index into `sections`
    address*: uint64   ## in the same space as `BinarySection.address`
    size*: uint64
    sizeInferred*: bool
    binding*: SymbolBinding
    symType*: BinarySymbolType
    sourceFile*: string ## ELF: the governing STT_FILE of a local symbol

  RelocationSite* = object
    sectionIndex*: int ## the section the relocation patches
    offset*: uint64    ## offset within that section
    width*: uint8

  BinaryFacts* = object
    path*: string ## a file path, or `archive.a(member.o)`
    format*: BinaryFormat
    kind*: BinaryKind
    machine*: string
    sections*: seq[BinarySection]
    symbols*: seq[BinarySymbol] ## defined symbols only, sorted by section and address
    needed*: seq[string]
    comdatGroups*: seq[string]
    relocations*: seq[RelocationSite] ## sorted by section and offset
    notes*: seq[string] ## what this file could not tell, as sentences
    data*: string

# ---------------------------------------------------------------------------
# Little-endian readers with bounds checks.
# ---------------------------------------------------------------------------

proc u8(d: string; p: int): uint8 =
  if p < 0 or p >= d.len:
    raise newException(ValueError, "truncated file: byte " & $p)
  uint8(ord(d[p]))

proc u16(d: string; p: int): uint16 =
  if p < 0 or p + 2 > d.len:
    raise newException(ValueError, "truncated file: uint16 at " & $p)
  uint16(ord(d[p])) or (uint16(ord(d[p + 1])) shl 8)

proc u32(d: string; p: int): uint32 =
  if p < 0 or p + 4 > d.len:
    raise newException(ValueError, "truncated file: uint32 at " & $p)
  uint32(ord(d[p])) or (uint32(ord(d[p + 1])) shl 8) or
    (uint32(ord(d[p + 2])) shl 16) or (uint32(ord(d[p + 3])) shl 24)

proc u64(d: string; p: int): uint64 =
  uint64(u32(d, p)) or (uint64(u32(d, p + 4)) shl 32)

proc i16(d: string; p: int): int16 = cast[int16](u16(d, p))
proc i32(d: string; p: int): int32 = cast[int32](u32(d, p))

proc cstr(d: string; p, limit: int): string =
  if p < 0 or p >= limit or limit > d.len:
    raise newException(ValueError, "string offset " & $p & " outside its table")
  var i = p
  while i < limit and d[i] != '\0':
    result.add d[i]
    inc i

proc fixedStr(d: string; p, n: int): string =
  if p < 0 or p + n > d.len:
    raise newException(ValueError, "truncated file: name at " & $p)
  for i in 0 ..< n:
    if d[p + i] == '\0':
      break
    result.add d[p + i]

proc checkRange(d: string; offset, size: uint64; what: string) =
  if offset > uint64(d.len) or size > uint64(d.len) - offset:
    raise newException(ValueError, what & " lies outside the file")

proc fileOffset(d: string; value: uint64; what: string): int =
  ## A 64-bit offset field as an `int`, refused when it lies past the file:
  ## the conversion can then never raise `RangeDefect`.
  if value > uint64(d.len):
    raise newException(ValueError, what & " " & $value &
      " lies past the end of the file (" & $d.len & " bytes)")
  int(value)

proc checkedCount(d: string; offset, count, entrySize: uint64;
                  what: string): int =
  ## `count` entries of `entrySize` bytes at `offset`, refused unless all of
  ## them lie inside the file. Divides instead of multiplying, so a count
  ## near 2^64 cannot wrap the product past the check.
  if entrySize == 0'u64 or offset > uint64(d.len) or
      count > (uint64(d.len) - offset) div entrySize:
    raise newException(ValueError, what & " (" & $count & " entries of " &
      $entrySize & " bytes at " & $offset & ") lies outside the file")
  int(count)

proc unsupported(what: string) =
  raise newException(UnsupportedBinaryError, what)

proc finish(facts: var BinaryFacts) =
  facts.symbols.sort(proc(a, b: BinarySymbol): int =
    result = cmp(a.sectionIndex, b.sectionIndex)
    if result == 0: result = cmp(a.address, b.address)
    if result == 0: result = cmp(a.name, b.name))
  facts.relocations.sort(proc(a, b: RelocationSite): int =
    result = cmp(a.sectionIndex, b.sectionIndex)
    if result == 0: result = cmp(a.offset, b.offset))

proc inferSizes(facts: var BinaryFacts; symbols: var seq[BinarySymbol]) =
  ## Mach-O and COFF record no symbol sizes: a symbol extends to the next
  ## symbol at a higher address in its section, or to the section's end.
  ## Symbols at the same address (aliases) get the same size.
  var bySection = initTable[int, seq[int]]()
  for i, s in symbols:
    bySection.mgetOrPut(s.sectionIndex, @[]).add i
  for sectionIndex, ids in bySection.mpairs:
    var addrs: seq[uint64]
    for i in ids:
      addrs.add symbols[i].address
    addrs.sort()
    let section = facts.sections[sectionIndex]
    let sectionEnd = section.address + section.size
    for i in ids:
      let a = symbols[i].address
      var next = sectionEnd
      let k = addrs.upperBound(a)
      if k < addrs.len:
        next = addrs[k]
      symbols[i].size = if next > a: next - a else: 0'u64
      symbols[i].sizeInferred = true

# ---------------------------------------------------------------------------
# ELF64.
# ---------------------------------------------------------------------------

const
  EtRel = 1'u16
  EtExec = 2'u16
  EtDyn = 3'u16
  ShtSymtab = 2'u32
  ShtStrtab = 3'u32
  ShtRela = 4'u32
  ShtDynamic = 6'u32
  ShtNobits = 8'u32
  ShtRel = 9'u32
  ShtDynsym = 11'u32
  ShtGroup = 17'u32
  ShtSymtabShndx = 18'u32
  ShnLoreserve = 0xff00'u32
  ShnXindex = 0xffff'u32
  PtInterp = 3'u32
  DtNull = 0'i64
  DtNeeded = 1'i64
  DtFlags1 = 0x6fff_fffb'i64
  Df1Pie = 0x0800_0000'u64
  EmX86_64 = 62'u16
  EmAarch64 = 183'u16

proc elfMachineName(m: uint16): string =
  case m
  of EmX86_64: "x86_64"
  of EmAarch64: "aarch64"
  of 243: "riscv64"
  of 21: "ppc64"
  of 22: "s390x"
  of 258: "loongarch64"
  else: "elf-machine-" & $m

proc elfRelocationWidth(machine: uint16; typeCode: uint32): uint8 =
  case machine
  of EmX86_64:
    case typeCode
    of 1, 16, 17, 18, 24, 25, 27, 28, 29, 30, 31, 33, 36, 38: 8'u8
    of 2, 3, 4, 9, 10, 11, 19, 20, 21, 22, 23, 26, 32, 34, 41, 42, 43: 4'u8
    of 12, 13: 2'u8
    of 14, 15: 1'u8
    else: 0'u8
  of EmAarch64:
    case typeCode
    of 257, 260: 8'u8 # R_AARCH64_ABS64, PREL64
    of 0: 0'u8
    else: 4'u8
  else: 4'u8

proc parseElf(d: string; facts: var BinaryFacts) =
  if u8(d, 4) != 2'u8:
    unsupported("32-bit ELF is not supported: " & facts.path)
  if u8(d, 5) != 1'u8:
    unsupported("big-endian ELF is not supported: " & facts.path)
  facts.format = bfElf
  let eType = u16(d, 16)
  let machine = u16(d, 18)
  facts.machine = elfMachineName(machine)
  let phoff = fileOffset(d, u64(d, 0x20), "e_phoff")
  let shoff = fileOffset(d, u64(d, 0x28), "e_shoff")
  let phentsize = int(u16(d, 0x36))
  let phnum = int(u16(d, 0x38))
  let shentsize = int(u16(d, 0x3a))
  var shnum64 = uint64(u16(d, 0x3c))
  var shstrndx = uint32(u16(d, 0x3e))
  case eType
  of EtRel: facts.kind = bkRelocatable
  of EtExec: facts.kind = bkExecutable
  of EtDyn: facts.kind = bkSharedLibrary
  else: facts.kind = bkOther
  var hasInterp = false
  if phoff > 0 and phnum > 0:
    if phentsize < 4:
      raise newException(ValueError, "unexpected e_phentsize " & $phentsize)
    discard checkedCount(d, uint64(phoff), uint64(phnum), uint64(phentsize),
      "program header table")
    for i in 0 ..< phnum:
      if u32(d, phoff + i * phentsize) == PtInterp:
        hasInterp = true
  if shoff == 0:
    facts.notes.add "no section header table (stripped of section headers)"
    return
  if shentsize != 64:
    raise newException(ValueError, "unexpected e_shentsize " & $shentsize)
  if shnum64 == 0'u64:
    shnum64 = u64(d, shoff + 32)
  if shstrndx == ShnXindex:
    shstrndx = u32(d, shoff + 40)
  let shnum = checkedCount(d, uint64(shoff), shnum64, uint64(shentsize),
    "section header table")
  type Raw = object
    name, typ, link, info: uint32
    flags, address, offset, size, entsize: uint64
  var raw = newSeq[Raw](shnum)
  for i in 0 ..< shnum:
    let b = shoff + i * shentsize
    raw[i] = Raw(name: u32(d, b), typ: u32(d, b + 4), flags: u64(d, b + 8),
      address: u64(d, b + 16), offset: u64(d, b + 24), size: u64(d, b + 32),
      link: u32(d, b + 40), info: u32(d, b + 44), entsize: u64(d, b + 56))
  if int(shstrndx) >= shnum:
    raise newException(ValueError, "e_shstrndx out of range")
  let shstr = raw[int(shstrndx)]
  checkRange(d, shstr.offset, shstr.size, "section name table")
  let shstrLimit = int(shstr.offset + shstr.size)
  for i in 0 ..< shnum:
    let r = raw[i]
    let name = if i == 0: "" else: cstr(d, int(shstr.offset) + int(r.name), shstrLimit)
    let fileSize = if r.typ == ShtNobits: 0'u64 else: r.size
    if fileSize > 0:
      checkRange(d, r.offset, fileSize, "section " & name)
    facts.sections.add BinarySection(index: i, name: name, flags: r.flags,
      sectionType: r.typ, address: r.address, size: r.size,
      fileOffset: r.offset, fileSize: fileSize,
      role: if i == 0: srOther else: elfSectionRole(name, r.typ, r.flags))

  # The static symbol table, else the dynamic one (a stripped image).
  var symtab = -1
  var dynsym = -1
  var shndxTable = -1
  for i in 0 ..< shnum:
    case raw[i].typ
    of ShtSymtab: symtab = i
    of ShtDynsym: dynsym = i
    of ShtSymtabShndx: shndxTable = i
    else: discard
  let symIndex = if symtab >= 0: symtab else: dynsym
  if symtab < 0 and facts.kind != bkRelocatable:
    facts.notes.add(if dynsym >= 0:
      "stripped: only the dynamic symbol table (exported symbols) was read"
    else: "stripped: no symbol table")

  var symbolNames: seq[string]
  if symIndex >= 0:
    let st = raw[symIndex]
    if int(st.link) >= shnum:
      raise newException(ValueError, "symbol table string link out of range")
    let strtab = raw[int(st.link)]
    checkRange(d, st.offset, st.size, "symbol table")
    checkRange(d, strtab.offset, strtab.size, "symbol string table")
    let strLimit = int(strtab.offset + strtab.size)
    let count = int(st.size div 24'u64)
    var currentFile = ""
    var symbols: seq[BinarySymbol]
    for k in 0 ..< count:
      let p = int(st.offset) + k * 24
      let nameOff = u32(d, p)
      let info = u8(d, p + 4)
      var shndx = uint32(u16(d, p + 6))
      let value = u64(d, p + 8)
      let size = u64(d, p + 16)
      let name = if nameOff == 0: "" else: cstr(d, int(strtab.offset) + int(nameOff), strLimit)
      symbolNames.add name
      let typ = info and 0x0f'u8
      let bindv = info shr 4
      if typ == 4'u8: # STT_FILE
        currentFile = name
        continue
      if shndx == ShnXindex and shndxTable >= 0 and raw[shndxTable].link == uint32(symIndex):
        let x = raw[shndxTable]
        checkRange(d, x.offset, x.size, "SHT_SYMTAB_SHNDX section")
        if uint64(k) >= x.size div 4'u64:
          raise newException(ValueError,
            "SHT_SYMTAB_SHNDX section has no entry for symbol " & $k)
        shndx = u32(d, int(x.offset) + k * 4)
      if shndx == 0'u32 or (shndx >= ShnLoreserve and shndx != ShnXindex):
        continue # undefined, absolute or common
      if typ == 3'u8 or name.len == 0: # STT_SECTION, or unnamed
        continue
      if int(shndx) >= shnum:
        continue
      let binding =
        case bindv
        of 0: sbLocal
        of 2: sbWeak
        else: sbGlobal
      let symType =
        case typ
        of 2, 10: bstFunction # STT_FUNC, STT_GNU_IFUNC
        of 1, 5, 6: bstData   # STT_OBJECT, STT_COMMON, STT_TLS
        else: bstOther
      # ET_REL st_value is an offset within the section; give it the
      # section's address so every format addresses bytes the same way.
      let address =
        if facts.kind == bkRelocatable: raw[int(shndx)].address + value
        else: value
      symbols.add BinarySymbol(name: name, sectionIndex: int(shndx),
        address: address, size: size, binding: binding, symType: symType,
        sourceFile: if binding == sbLocal: currentFile else: "")
    facts.symbols = symbols

  # COMDAT groups.
  for i in 0 ..< shnum:
    if raw[i].typ != ShtGroup or raw[i].size < 4'u64:
      continue
    checkRange(d, raw[i].offset, raw[i].size, "SHT_GROUP section")
    if (u32(d, int(raw[i].offset)) and 1'u32) == 0'u32:
      continue
    var signature = ""
    if int(raw[i].link) == symtab and int(raw[i].info) < symbolNames.len:
      signature = symbolNames[int(raw[i].info)]
    facts.comdatGroups.add signature
    for m in 1 ..< int(raw[i].size div 4'u64):
      let member = int(u32(d, int(raw[i].offset) + m * 4))
      if member > 0 and member < shnum:
        facts.sections[member].comdat = signature

  # Relocations against the static symbol table: every relocatable object,
  # and images linked with --emit-relocs. Dynamic relocations (.rela.dyn,
  # .rela.plt) name the dynamic symbol table and patch data, not code
  # identity, so they are left out.
  for i in 0 ..< shnum:
    let r = raw[i]
    if r.typ notin [ShtRela, ShtRel] or symtab < 0 or int(r.link) != symtab:
      continue
    let target = int(r.info)
    if target <= 0 or target >= shnum:
      continue
    let entSize = if r.typ == ShtRela: 24 else: 16
    checkRange(d, r.offset, r.size, "relocation section")
    for k in 0 ..< int(r.size div uint64(entSize)):
      let p = int(r.offset) + k * entSize
      let rOffset = u64(d, p)
      let typeCode = uint32(u64(d, p + 8) and 0xffff_ffff'u64)
      let width = elfRelocationWidth(machine, typeCode)
      if width == 0'u8:
        continue
      let offset =
        if facts.kind == bkRelocatable: rOffset
        else: rOffset - raw[target].address
      facts.relocations.add RelocationSite(sectionIndex: target,
        offset: offset, width: width)

  # Needed libraries, and whether an ET_DYN file is a PIE executable.
  var pieFlag = false
  for i in 0 ..< shnum:
    let r = raw[i]
    if r.typ != ShtDynamic:
      continue
    if int(r.link) >= shnum:
      continue
    let dynstr = raw[int(r.link)]
    checkRange(d, r.offset, r.size, "dynamic section")
    checkRange(d, dynstr.offset, dynstr.size, "dynamic string table")
    let limit = int(dynstr.offset + dynstr.size)
    for k in 0 ..< int(r.size div 16'u64):
      let p = int(r.offset) + k * 16
      let tag = cast[int64](u64(d, p))
      let val = u64(d, p + 8)
      if tag == DtNull:
        break
      if tag == DtNeeded:
        if val >= dynstr.size:
          raise newException(ValueError,
            "DT_NEEDED name offset " & $val & " lies outside its string table")
        facts.needed.add cstr(d, int(dynstr.offset) + int(val), limit)
      elif tag == DtFlags1 and (val and Df1Pie) != 0'u64:
        pieFlag = true
  if facts.kind == bkSharedLibrary and (pieFlag or hasInterp):
    facts.kind = bkExecutable

# ---------------------------------------------------------------------------
# Mach-O 64-bit.
# ---------------------------------------------------------------------------

const
  MhMagic64 = 0xfeedfacf'u32
  FatMagic = 0xcafebabe'u32
  LcSegment64 = 0x19'u32
  LcSymtab = 0x2'u32
  LcLoadDylib = 0xc'u32
  LcLoadWeakDylib = 0x8000_0018'u32
  LcReexportDylib = 0x8000_001f'u32
  LcLazyLoadDylib = 0x20'u32
  LcLoadUpwardDylib = 0x8000_0023'u32

proc machoCpuName(cpu: uint32): string =
  case cpu
  of 0x0100_0007'u32: "x86_64"
  of 0x0100_000c'u32: "arm64"
  else: "macho-cpu-" & $cpu

proc parseMachO(d: string; facts: var BinaryFacts) =
  facts.format = bfMachO
  facts.machine = machoCpuName(u32(d, 4))
  let fileType = u32(d, 12)
  facts.kind =
    case fileType
    of 1: bkRelocatable
    of 2: bkExecutable
    of 6, 8: bkSharedLibrary # MH_DYLIB, MH_BUNDLE
    else: bkOther
  let ncmds = int(u32(d, 16))
  var p = 32
  var symoff, nsyms, stroff, strsize = 0
  var hasSymtab = false
  type RelocTable = object
    section: int
    offset, count: int
  var relocTables: seq[RelocTable]
  for c in 0 ..< ncmds:
    let cmd = u32(d, p)
    let cmdsize = int(u32(d, p + 4))
    if cmdsize < 8 or p + cmdsize > d.len:
      raise newException(ValueError, "bad Mach-O load command size")
    case cmd
    of LcSegment64:
      let nsects = int(u32(d, p + 64))
      if cmdsize < 72 or nsects > (cmdsize - 72) div 80:
        raise newException(ValueError,
          "LC_SEGMENT_64 lists more sections than its command holds")
      for s in 0 ..< nsects:
        let b = p + 72 + s * 80
        let sectname = fixedStr(d, b, 16)
        let segname = fixedStr(d, b + 16, 16)
        let address = u64(d, b + 32)
        let size = u64(d, b + 40)
        let offset = uint64(u32(d, b + 48))
        let reloff = int(u32(d, b + 56))
        let nreloc = int(u32(d, b + 60))
        let flags = u32(d, b + 64)
        let zerofill = machoSectionIsZerofill(flags)
        let fileSize = if zerofill: 0'u64 else: size
        if fileSize > 0:
          checkRange(d, offset, fileSize, "section " & segname & "," & sectname)
        let index = facts.sections.len
        facts.sections.add BinarySection(index: index, name: sectname,
          segment: segname, flags: uint64(flags), address: address,
          size: size, fileOffset: offset, fileSize: fileSize,
          role: machoSectionRole(segname, sectname, flags))
        if nreloc > 0:
          relocTables.add RelocTable(section: index, offset: reloff, count: nreloc)
    of LcSymtab:
      symoff = int(u32(d, p + 8))
      nsyms = int(u32(d, p + 12))
      stroff = int(u32(d, p + 16))
      strsize = int(u32(d, p + 20))
      hasSymtab = true
    of LcLoadDylib, LcLoadWeakDylib, LcReexportDylib, LcLazyLoadDylib,
        LcLoadUpwardDylib:
      let nameOff = int(u32(d, p + 8))
      facts.needed.add cstr(d, p + nameOff, p + cmdsize)
    else: discard
    p += cmdsize
  if not hasSymtab:
    facts.notes.add "no symbol table"
  else:
    checkRange(d, uint64(symoff), uint64(nsyms) * 16'u64, "symbol table")
    checkRange(d, uint64(stroff), uint64(strsize), "string table")
    var symbols: seq[BinarySymbol]
    for k in 0 ..< nsyms:
      let b = symoff + k * 16
      let strx = int(u32(d, b))
      let ntype = u8(d, b + 4)
      let nsect = int(u8(d, b + 5))
      let ndesc = u16(d, b + 6)
      let value = u64(d, b + 8)
      if (ntype and 0xe0'u8) != 0'u8: continue # N_STAB
      if (ntype and 0x0e'u8) != 0x0e'u8: continue # not N_SECT
      if nsect < 1 or nsect > facts.sections.len: continue
      let name = if strx == 0: "" else: cstr(d, stroff + strx, stroff + strsize)
      if name.len == 0 or name.startsWith("ltmp") or name.startsWith("l_") or
          name.startsWith("L"):
        continue # assembler-local labels, not definitions
      let section = facts.sections[nsect - 1]
      if value < section.address or value >= section.address + section.size:
        continue # a marker such as __mh_execute_header, not a definition
      let binding =
        if (ntype and 0x01'u8) == 0'u8: sbLocal
        elif (ndesc and 0x80'u16) != 0'u16: sbWeak
        else: sbGlobal
      symbols.add BinarySymbol(name: name, sectionIndex: nsect - 1,
        address: value, binding: binding,
        symType: if section.role == srCode: bstFunction
                 elif section.role in {srData, srReadOnlyData}: bstData
                 else: bstOther)
    inferSizes(facts, symbols)
    facts.symbols = symbols
  for t in relocTables:
    checkRange(d, uint64(t.offset), uint64(t.count) * 8'u64, "relocation table")
    for k in 0 ..< t.count:
      let b = t.offset + k * 8
      let address = u32(d, b)
      if (address and 0x8000_0000'u32) != 0'u32:
        continue # scattered: not produced for 64-bit targets
      let info = u32(d, b + 4)
      let length = (info shr 25) and 3'u32
      let typ = info shr 28
      if facts.machine == "arm64" and typ == 10'u32:
        continue # ARM64_RELOC_ADDEND only modifies the next entry
      facts.relocations.add RelocationSite(sectionIndex: t.section,
        offset: uint64(address), width: uint8(1'u32 shl length))
  if facts.kind == bkRelocatable:
    # Object sections have addresses; relocation and symbol offsets are
    # relative to the section start and to the object's address 0.
    discard

# ---------------------------------------------------------------------------
# COFF objects and PE images.
# ---------------------------------------------------------------------------

const
  CoffAmd64 = 0x8664'u16
  CoffArm64 = 0xaa64'u16
  CoffI386 = 0x014c'u16
  CoffLnkComdat = 0x0000_1000'u32
  CoffCntUninitialized = 0x0000_0080'u32
  ImageFileDll = 0x2000'u16

proc coffMachineName(m: uint16): string =
  case m
  of CoffAmd64: "x86_64"
  of CoffArm64: "arm64"
  of CoffI386: "i386"
  else: "coff-machine-0x" & toHex(int(m), 4).toLowerAscii

proc coffRelocationWidth(machine, typeCode: uint16): uint8 =
  case machine
  of CoffAmd64:
    case typeCode
    of 0x0001: 8'u8
    of 0x0002 .. 0x0009, 0x000b, 0x000e, 0x0010: 4'u8
    of 0x000a: 2'u8
    of 0x000c: 1'u8
    else: 0'u8
  of CoffArm64:
    case typeCode
    of 0x000e: 8'u8 # IMAGE_REL_ARM64_ADDR64
    of 0x000d: 2'u8 # SECTION
    of 0x0000: 0'u8
    else: 4'u8
  else:
    if typeCode == 0: 0'u8 else: 4'u8

proc parseCoffBody(d: string; facts: var BinaryFacts; hdr: int;
                   isImage: bool) =
  let machine = u16(d, hdr)
  facts.machine = coffMachineName(machine)
  let nsections = int(u16(d, hdr + 2))
  let symPtr = int(u32(d, hdr + 8))
  let nsyms = int(u32(d, hdr + 12))
  let optSize = int(u16(d, hdr + 16))
  let characteristics = u16(d, hdr + 18)
  let opt = hdr + 20
  let sectTable = opt + optSize
  let strBase = symPtr + nsyms * 18
  let strSize =
    if symPtr > 0 and strBase + 4 <= d.len: int(u32(d, strBase)) else: 0
  proc longName(off: int): string =
    if strSize == 0 or off < 4 or off >= strSize:
      raise newException(ValueError, "COFF string offset " & $off & " outside its table")
    cstr(d, strBase + off, strBase + strSize)

  var importRva = 0'u32
  if isImage:
    facts.format = bfPe
    facts.kind = if (characteristics and ImageFileDll) != 0'u16: bkSharedLibrary
                 else: bkExecutable
    let magic = u16(d, opt)
    let dirBase =
      case magic
      of 0x10b'u16: opt + 96
      of 0x20b'u16: opt + 112
      else: raise newException(ValueError, "unknown PE optional header magic")
    let ndirs = int(u32(d, dirBase - 4))
    if ndirs > 1:
      importRva = u32(d, dirBase + 8)
  else:
    facts.format = bfCoff
    facts.kind = bkRelocatable

  type RelocTable = object
    section, offset, count: int
  var relocTables: seq[RelocTable]
  for s in 0 ..< nsections:
    let b = sectTable + s * 40
    var name = fixedStr(d, b, 8)
    if name.len > 1 and name[0] == '/' and name[1] in Digits:
      name = longName(parseInt(name[1 .. ^1]))
    let virtualSize = u32(d, b + 8)
    let virtualAddress = u32(d, b + 12)
    let rawSize = u32(d, b + 16)
    let rawPtr = u32(d, b + 20)
    let relocPtr = int(u32(d, b + 24))
    let nrelocs = int(u16(d, b + 32))
    let chars = u32(d, b + 36)
    let uninitialized = (chars and CoffCntUninitialized) != 0'u32
    let size = if isImage and virtualSize > 0'u32: uint64(virtualSize)
               else: uint64(rawSize)
    let fileSize = if uninitialized or rawPtr == 0'u32: 0'u64
                   else: uint64(rawSize)
    if fileSize > 0:
      checkRange(d, uint64(rawPtr), fileSize, "section " & name)
    facts.sections.add BinarySection(index: s, name: name,
      flags: uint64(chars), address: uint64(virtualAddress), size: size,
      fileOffset: uint64(rawPtr), fileSize: fileSize,
      role: coffSectionRole(name, chars))
    if not isImage and nrelocs > 0:
      relocTables.add RelocTable(section: s, offset: relocPtr, count: nrelocs)

  if symPtr == 0 or nsyms == 0:
    if isImage:
      facts.notes.add "no COFF symbol table: symbols of a PE image are in its PDB"
  else:
    checkRange(d, uint64(symPtr), uint64(nsyms) * 18'u64, "COFF symbol table")
    var symbols: seq[BinarySymbol]
    var sectionDefined = newSeq[bool](nsections)
    var k = 0
    while k < nsyms:
      let b = symPtr + k * 18
      var name: string
      if u32(d, b) == 0'u32:
        name = longName(int(u32(d, b + 4)))
      else:
        name = fixedStr(d, b, 8)
      let value = u32(d, b + 8)
      let sectionNumber = int(i16(d, b + 12))
      let typ = u16(d, b + 14)
      let storage = u8(d, b + 16)
      let aux = int(u8(d, b + 17))
      k += 1 + aux
      if sectionNumber < 1 or sectionNumber > nsections:
        continue
      let si = sectionNumber - 1
      # A section-definition symbol: static, named like its section, with an
      # auxiliary record; the first other symbol of a COMDAT section is the
      # COMDAT symbol.
      if storage == 3'u8 and aux > 0 and value == 0'u32 and
          name == facts.sections[si].name:
        continue
      if storage notin [2'u8, 3'u8, 105'u8]:
        continue # external, static, weak external
      if name.len == 0 or name.startsWith(".L") or name.startsWith("$"):
        continue
      if (facts.sections[si].flags and uint64(CoffLnkComdat)) != 0'u64 and
          not sectionDefined[si]:
        sectionDefined[si] = true
        facts.sections[si].comdat = name
        facts.comdatGroups.add name
      let binding =
        case storage
        of 3: sbLocal
        of 105: sbWeak
        else: sbGlobal
      let section = facts.sections[si]
      symbols.add BinarySymbol(name: name, sectionIndex: si,
        address: section.address + uint64(value), binding: binding,
        symType: if (typ and 0x30'u16) == 0x20'u16 or section.role == srCode:
                   bstFunction
                 elif section.role in {srData, srReadOnlyData}: bstData
                 else: bstOther)
    inferSizes(facts, symbols)
    facts.symbols = symbols

  for t in relocTables:
    checkRange(d, uint64(t.offset), uint64(t.count) * 10'u64, "relocation table")
    for k in 0 ..< t.count:
      let b = t.offset + k * 10
      let width = coffRelocationWidth(machine, u16(d, b + 8))
      if width == 0'u8:
        continue
      facts.relocations.add RelocationSite(sectionIndex: t.section,
        offset: uint64(u32(d, b)), width: width)

  if isImage and importRva != 0'u32:
    let sections = facts.sections
    proc rvaToOffset(rva: uint32): int =
      for s in sections:
        if uint64(rva) >= s.address and uint64(rva) < s.address + max(s.size, s.fileSize):
          return int(s.fileOffset + (uint64(rva) - s.address))
      -1
    var p = rvaToOffset(importRva)
    if p < 0:
      facts.notes.add "import directory lies outside every section"
    else:
      while p + 20 <= d.len:
        let nameRva = u32(d, p + 12)
        if nameRva == 0'u32 and u32(d, p) == 0'u32 and u32(d, p + 16) == 0'u32:
          break
        let nameOff = rvaToOffset(nameRva)
        if nameOff >= 0:
          facts.needed.add cstr(d, nameOff, d.len)
        p += 20

# ---------------------------------------------------------------------------
# Entry points.
# ---------------------------------------------------------------------------

proc looksLikeCoffObject(d: string): bool =
  if d.len < 20:
    return false
  let machine = u16(d, 0)
  machine in [CoffAmd64, CoffArm64, CoffI386, 0x01c4'u16]

proc isBinaryData*(data: string): bool =
  ## Whether `data` starts like a file this reader understands (it may still
  ## raise `UnsupportedBinaryError`).
  if data.len < 4:
    return false
  if data.startsWith("\x7fELF") or data.startsWith("MZ"):
    return true
  let magic = u32(data, 0)
  if magic == MhMagic64 or magic == 0xfeedface'u32 or magic == FatMagic or
      magic == 0xbebafeca'u32:
    return true
  looksLikeCoffObject(data)

proc parseBinary*(data: string; path = ""): BinaryFacts =
  ## The facts of an object or image held in memory. `path` names it in
  ## diagnostics and in the result.
  result.path = path
  if data.len < 4:
    raise newException(ValueError, "file too small to be an object or image: " & path)
  if data.startsWith("\x7fELF"):
    if data.len < 64:
      raise newException(ValueError, "truncated ELF header: " & path)
    parseElf(data, result)
  elif data.startsWith("MZ"):
    let peOff = int(u32(data, 0x3c))
    if peOff + 24 > data.len or data[peOff ..< peOff + 4] != "PE\0\0":
      unsupported("MZ file without a PE header: " & path)
    parseCoffBody(data, result, peOff + 4, isImage = true)
  else:
    let magic = u32(data, 0)
    if magic == MhMagic64:
      parseMachO(data, result)
    elif magic == FatMagic or magic == 0xbebafeca'u32:
      unsupported("universal (fat) Mach-O is not supported; thin it first: " & path)
    elif magic == 0xfeedface'u32:
      unsupported("32-bit Mach-O is not supported: " & path)
    elif u16(data, 0) == 0'u16 and u16(data, 2) == 0xffff'u16:
      unsupported("COFF import or bigobj member is not supported: " & path)
    elif looksLikeCoffObject(data):
      parseCoffBody(data, result, 0, isImage = false)
    else:
      unsupported("not an ELF, Mach-O or COFF/PE file: " & path)
  result.data = data
  finish(result)

proc parseBinaryFile*(path: string): BinaryFacts =
  parseBinary(readFile(extendedPath(path)), path)

# ---------------------------------------------------------------------------
# Symbol bytes and identity.
# ---------------------------------------------------------------------------

proc symbolBytes*(facts: BinaryFacts; symbol: BinarySymbol): seq[byte] =
  ## The bytes the symbol occupies in the file; empty for zero-fill.
  if symbol.sectionIndex < 0 or symbol.sectionIndex >= facts.sections.len:
    return @[]
  let section = facts.sections[symbol.sectionIndex]
  if section.fileSize == 0'u64 or symbol.address < section.address:
    return @[]
  let rel = symbol.address - section.address
  # Never `rel + symbol.size > fileSize`: an st_size near 2^64 wraps that sum
  # below the section's size and the check passes.
  if symbol.size > section.fileSize or rel > section.fileSize - symbol.size:
    return @[]
  if section.fileOffset > uint64(facts.data.len) or
      section.fileSize > uint64(facts.data.len) - section.fileOffset:
    return @[] # facts without the file's bytes (or a section past them)
  let start = int(section.fileOffset + rel)
  result = newSeq[byte](int(symbol.size))
  for i in 0 ..< int(symbol.size):
    result[i] = byte(ord(facts.data[start + i]))

proc relocationSitesIn*(facts: BinaryFacts; symbol: BinarySymbol): seq[RelocationSite] =
  ## The relocation sites that fall inside the symbol, if the file has any.
  if symbol.sectionIndex < 0 or symbol.sectionIndex >= facts.sections.len:
    return @[]
  let section = facts.sections[symbol.sectionIndex]
  if symbol.address < section.address:
    return @[]
  let lo = symbol.address - section.address
  # Saturating: `lo + symbol.size` wraps for an st_size near 2^64.
  let hi = if symbol.size > high(uint64) - lo: high(uint64)
           else: lo + symbol.size
  var k = facts.relocations.lowerBound(RelocationSite(sectionIndex: symbol.sectionIndex, offset: lo),
    proc(a, b: RelocationSite): int =
      result = cmp(a.sectionIndex, b.sectionIndex)
      if result == 0: result = cmp(a.offset, b.offset))
  while k < facts.relocations.len and
      facts.relocations[k].sectionIndex == symbol.sectionIndex and
      facts.relocations[k].offset < hi:
    result.add facts.relocations[k]
    inc k

proc normalizedSymbolBytes*(facts: BinaryFacts; symbol: BinarySymbol): seq[byte] =
  ## The symbol's bytes with every relocation site zeroed: the same
  ## normalization as `analysis.normalizedFunctionBytes`, over any format.
  result = facts.symbolBytes(symbol)
  if result.len == 0:
    return
  let section = facts.sections[symbol.sectionIndex]
  let lo = symbol.address - section.address
  for site in facts.relocationSitesIn(symbol):
    let start = int(site.offset - lo)
    for i in 0 ..< int(site.width):
      if start + i < result.len:
        result[start + i] = 0

proc hasRelocationInfo*(facts: BinaryFacts): bool =
  ## Whether relocation sites are known: always for an object, and for an
  ## image only when it was linked keeping them (`--emit-relocs`).
  facts.kind == bkRelocatable or facts.relocations.len > 0

proc symbolIdentityDigest*(facts: BinaryFacts; symbol: BinarySymbol): string =
  ## `blake3-256:<hex>` of the relocation-normalized bytes, or "" when they
  ## are not comparable: zero-fill, or an image whose relocation sites are
  ## unknown (its bytes embed addresses that differ between images).
  if not facts.hasRelocationInfo:
    return ""
  let bytes = facts.normalizedSymbolBytes(symbol)
  if bytes.len == 0:
    return ""
  "blake3-256:" & toHex(casDigest(bytes, hdCasContent).bytes)

proc fileDigest*(data: string): string =
  ## The content digest an artifact's derived facts are keyed by.
  if data.len == 0:
    return "blake3-256:" & toHex(casDigest(newSeq[byte](), hdCasContent).bytes)
  "blake3-256:" & toHex(casDigest(data.toOpenArrayByte(0, data.high), hdCasContent).bytes)

# ---------------------------------------------------------------------------
# Section tables only, read from a file with bounded positional reads.
# ---------------------------------------------------------------------------

const
  MaxSectionTableReadBytes* = 64 * 1024 * 1024
    ## The most bytes `readSectionTable` reads from one file: its headers,
    ## its section (or load command) table and the section-name strings. A
    ## real section table is kilobytes, and a few megabytes for an object
    ## built with one section per function; a file that would need more is
    ## refused (`ValueError`) rather than read.

type SectionTableReader = object
  file: File
  fileSize: uint64
  budget: int ## bytes still allowed by `MaxSectionTableReadBytes`

proc readAt(r: var SectionTableReader; offset, count: uint64;
            what: string): string =
  ## `count` bytes at `offset`, refused when they lie outside the file or
  ## would exceed the read budget. Never reads more than it returns.
  if offset > r.fileSize or count > r.fileSize - offset:
    raise newException(ValueError, what & " lies outside the file")
  if count > uint64(r.budget):
    raise newException(ValueError, what & " (" & $count &
      " bytes) exceeds the section-table read cap of " &
      $MaxSectionTableReadBytes & " bytes")
  r.budget -= int(count)
  result = newString(int(count))
  if count == 0'u64:
    return
  r.file.setFilePos(int64(offset))
  if r.file.readBuffer(addr result[0], int(count)) != int(count):
    raise newException(IOError, what & ": short read")

proc checkInFile(r: SectionTableReader; offset, size: uint64; what: string) =
  if offset > r.fileSize or size > r.fileSize - offset:
    raise newException(ValueError, what & " lies outside the file")

proc elfSectionTable(r: var SectionTableReader; head: string): seq[BinarySection] =
  if u8(head, 4) != 2'u8:
    unsupported("32-bit ELF is not supported")
  if u8(head, 5) != 1'u8:
    unsupported("big-endian ELF is not supported")
  let shoff = u64(head, 0x28)
  let shentsize = u16(head, 0x3a)
  var shnum = uint64(u16(head, 0x3c))
  var shstrndx = uint32(u16(head, 0x3e))
  if shoff == 0'u64:
    return @[] # no section header table
  if shentsize != 64'u16:
    raise newException(ValueError, "unexpected e_shentsize " & $shentsize)
  if shnum == 0'u64 or shstrndx == ShnXindex:
    let first = r.readAt(shoff, 64, "section header 0")
    if shnum == 0'u64: shnum = u64(first, 32)
    if shstrndx == ShnXindex: shstrndx = u32(first, 40)
  if shoff > r.fileSize or shnum > (r.fileSize - shoff) div 64'u64:
    raise newException(ValueError, "section header table lies outside the file")
  let table = r.readAt(shoff, shnum * 64'u64, "section header table")
  let count = int(shnum)
  if int(shstrndx) >= count:
    raise newException(ValueError, "e_shstrndx out of range")
  let s = int(shstrndx) * 64
  let names = r.readAt(u64(table, s + 24), u64(table, s + 32),
    "section name table")
  for i in 0 ..< count:
    let b = i * 64
    let typ = u32(table, b + 4)
    let flags = u64(table, b + 8)
    let size = u64(table, b + 32)
    let offset = u64(table, b + 24)
    let name = if i == 0: "" else: cstr(names, int(u32(table, b)), names.len)
    let fileSize = if typ == ShtNobits: 0'u64 else: size
    if fileSize > 0'u64:
      r.checkInFile(offset, fileSize, "section " & name)
    result.add BinarySection(index: i, name: name, flags: flags,
      sectionType: typ, address: u64(table, b + 16), size: size,
      fileOffset: offset, fileSize: fileSize,
      role: if i == 0: srOther else: elfSectionRole(name, typ, flags))

proc machoSectionTable(r: var SectionTableReader; head: string): seq[BinarySection] =
  let ncmds = int(u32(head, 16))
  let cmds = r.readAt(32, uint64(u32(head, 20)), "load commands")
  var p = 0
  for c in 0 ..< ncmds:
    let cmd = u32(cmds, p)
    let cmdsize = int(u32(cmds, p + 4))
    if cmdsize < 8 or cmdsize > cmds.len - p:
      raise newException(ValueError, "bad Mach-O load command size")
    if cmd == LcSegment64:
      let nsects = int(u32(cmds, p + 64))
      if cmdsize < 72 or nsects > (cmdsize - 72) div 80:
        raise newException(ValueError,
          "LC_SEGMENT_64 lists more sections than its command holds")
      for s in 0 ..< nsects:
        let b = p + 72 + s * 80
        let sectname = fixedStr(cmds, b, 16)
        let segname = fixedStr(cmds, b + 16, 16)
        let size = u64(cmds, b + 40)
        let offset = uint64(u32(cmds, b + 48))
        let flags = u32(cmds, b + 64)
        let fileSize = if machoSectionIsZerofill(flags): 0'u64 else: size
        if fileSize > 0'u64:
          r.checkInFile(offset, fileSize, "section " & segname & "," & sectname)
        result.add BinarySection(index: result.len, name: sectname,
          segment: segname, flags: uint64(flags), address: u64(cmds, b + 32),
          size: size, fileOffset: offset, fileSize: fileSize,
          role: machoSectionRole(segname, sectname, flags))
    p += cmdsize

proc coffSectionTable(r: var SectionTableReader; hdrOffset: uint64;
                      isImage: bool): seq[BinarySection] =
  let hdr = r.readAt(hdrOffset, 20, "COFF file header")
  let nsections = uint64(u16(hdr, 2))
  let symPtr = uint64(u32(hdr, 8))
  let nsyms = uint64(u32(hdr, 12))
  let optSize = uint64(u16(hdr, 16))
  if isImage:
    let magic = u16(r.readAt(hdrOffset + 20, 2, "PE optional header"), 0)
    if magic notin [0x10b'u16, 0x20b'u16]:
      raise newException(ValueError, "unknown PE optional header magic")
  let table = r.readAt(hdrOffset + 20 + optSize, nsections * 40'u64,
    "COFF section table")
  var strings = ""
  var stringsRead = false
  for s in 0 ..< int(nsections):
    let b = s * 40
    var name = fixedStr(table, b, 8)
    if name.len > 1 and name[0] == '/' and name[1] in Digits:
      if not stringsRead:
        stringsRead = true
        let strBase = symPtr + nsyms * 18'u64
        if symPtr > 0'u64:
          let strSize = u32(r.readAt(strBase, 4, "COFF string table size"), 0)
          strings = r.readAt(strBase, uint64(strSize), "COFF string table")
      let off = parseInt(name[1 .. ^1])
      if off < 4 or off >= strings.len:
        raise newException(ValueError, "COFF string offset " & $off &
          " outside its table")
      name = cstr(strings, off, strings.len)
    let virtualSize = u32(table, b + 8)
    let rawSize = u32(table, b + 16)
    let rawPtr = u32(table, b + 20)
    let chars = u32(table, b + 36)
    let size = if isImage and virtualSize > 0'u32: uint64(virtualSize)
               else: uint64(rawSize)
    let fileSize =
      if (chars and CoffCntUninitialized) != 0'u32 or rawPtr == 0'u32: 0'u64
      else: uint64(rawSize)
    if fileSize > 0'u64:
      r.checkInFile(uint64(rawPtr), fileSize, "section " & name)
    result.add BinarySection(index: s, name: name, flags: uint64(chars),
      address: uint64(u32(table, b + 12)), size: size,
      fileOffset: uint64(rawPtr), fileSize: fileSize,
      role: coffSectionRole(name, chars))

proc readSectionTable*(path: string): seq[BinarySection] =
  ## The sections of the ELF64, Mach-O 64-bit or COFF/PE file at `path`,
  ## exactly as `parseBinary` lists them, read WITHOUT reading the file:
  ## only its headers, its section (or load command) table and the section
  ## names, by positional reads, at most `MaxSectionTableReadBytes` in all.
  ## The cost is independent of the file's size, so a build may ask it of a
  ## gigabyte debug executable. Raises like `parseBinary`: `ValueError` for
  ## a malformed file (or one past the read cap), `UnsupportedBinaryError`
  ## for a container it does not read.
  var r = SectionTableReader(budget: MaxSectionTableReadBytes)
  if not open(r.file, extendedPath(path), fmRead):
    raise newException(IOError, "cannot open " & path)
  defer: close(r.file)
  r.fileSize = uint64(max(0'i64, getFileSize(r.file)))
  let head = r.readAt(0, min(64'u64, r.fileSize), "file header")
  if head.len < 4:
    raise newException(ValueError, "file too small to be an object or image: " & path)
  if head.startsWith("\x7fELF"):
    if head.len < 64:
      raise newException(ValueError, "truncated ELF header: " & path)
    return elfSectionTable(r, head)
  if head.startsWith("MZ"):
    let peOff = uint64(u32(head, 0x3c))
    if r.readAt(peOff, 4, "PE signature") != "PE\0\0":
      unsupported("MZ file without a PE header: " & path)
    return coffSectionTable(r, peOff + 4, isImage = true)
  let magic = u32(head, 0)
  if magic == MhMagic64:
    return machoSectionTable(r, head)
  if magic == FatMagic or magic == 0xbebafeca'u32:
    unsupported("universal (fat) Mach-O is not supported; thin it first: " & path)
  if magic == 0xfeedface'u32:
    unsupported("32-bit Mach-O is not supported: " & path)
  if head.len >= 4 and u16(head, 0) == 0'u16 and u16(head, 2) == 0xffff'u16:
    unsupported("COFF import or bigobj member is not supported: " & path)
  if looksLikeCoffObject(head):
    return coffSectionTable(r, 0, isImage = false)
  unsupported("not an ELF, Mach-O or COFF/PE file: " & path)
