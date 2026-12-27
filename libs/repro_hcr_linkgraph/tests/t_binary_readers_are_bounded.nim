## The binary and archive readers are BOUNDED, in two senses.
##
## 1. BY THE FILE'S LENGTH. A malformed header field is refused with
##    `ValueError` -- a gap a caller reports -- and never with `RangeDefect`,
##    `OverflowDefect` or `IndexDefect`, which no caller's
##    `except CatchableError` catches. Before these checks a 64-bit offset or
##    count from the file went straight into `int(...)` or into
##    `offset + count * size`: an ELF whose `e_shoff` is above `high(int)`
##    raised `RangeDefect`, and a section count near 2^63 raised
##    `OverflowDefect`, aborting the build whose output it was.
##
## 2. BY THE HEADERS. `readSectionTable`, which `ext_repro_action` v2 calls
##    on every executed action's output during the build, reads the file
##    header, the section table and the section names, and nothing else: its
##    memory does not grow with the file. A sparse 1 GiB ELF whose only
##    section lies at its end is classified with the process's peak RSS
##    growing by under 64 MiB; reading the file whole (`parseBinaryFile`)
##    grows it by the whole gigabyte. Where a host compiler is present, the
##    header-only table is also required to equal `parseBinary`'s, section by
##    section, on real ELF objects, executables and shared libraries, and,
##    when that compiler is clang, on Mach-O (x86_64, arm64) and COFF objects.
##
## HOW. Every malformed case starts from a well-formed fixture first shown to
## parse (the vacuity guard: the field the case corrupts is really read),
## then corrupts exactly one field and requires `ValueError`. A Defect is
## caught by `checkRefused` and reported as the failure it is, so one case
## cannot abort the rest. The fixtures are written byte by byte here: a
## malformed file is the input under test and no toolchain emits one.

import std/[os, osproc, posix, strtabs, strutils, unittest]
import repro_core/process_streams
import repro_test_support/reasoned_skip

import repro_hcr_linkgraph/archive
import repro_hcr_linkgraph/binary

# ---------------------------------------------------------------------------
# A minimal ELF64 little-endian writer.
# ---------------------------------------------------------------------------

type FixtureSection = object
  name: string
  typ: uint32
  flags: uint64
  data: string
  link, info: uint32
  entsize: uint64

proc putU16(s: var string; at: int; v: uint64) =
  for i in 0 ..< 2: s[at + i] = char((v shr (8 * i)) and 0xff)

proc putU32(s: var string; at: int; v: uint64) =
  for i in 0 ..< 4: s[at + i] = char((v shr (8 * i)) and 0xff)

proc putU64(s: var string; at: int; v: uint64) =
  for i in 0 ..< 8: s[at + i] = char((v shr (8 * i)) and 0xff)

proc le64(v: uint64): string =
  result = newString(8)
  result.putU64(0, v)

type ElfFixture = object
  bytes: string
  shoff: int
  dataOffsets: seq[int] ## file offset of each section's data

proc headerAt(f: ElfFixture; section: int): int = f.shoff + section * 64

proc buildElf(eType: uint16; sections: openArray[FixtureSection]): ElfFixture =
  ## Header, then every section's data, then `.shstrtab`, then the section
  ## header table (index 0 is the null section; `sections` start at 1 and
  ## `.shstrtab` is last).
  var shstr = "\0"
  var nameOffsets: seq[int]
  for s in sections:
    nameOffsets.add shstr.len
    shstr.add s.name & "\0"
  let shstrName = shstr.len
  shstr.add ".shstrtab\0"
  var body = newString(64)
  result.dataOffsets = @[0]
  for s in sections:
    while body.len mod 8 != 0: body.add '\0'
    result.dataOffsets.add body.len
    body.add s.data
  let shstrOffset = body.len
  body.add shstr
  while body.len mod 8 != 0: body.add '\0'
  result.shoff = body.len
  let count = sections.len + 2
  body.add newString(count * 64)
  body[0 ..< 4] = "\x7fELF"
  body[4] = '\x02'; body[5] = '\x01'; body[6] = '\x01'
  body.putU16(16, eType)
  body.putU16(18, 62) # x86_64
  body.putU32(20, 1)
  body.putU64(0x28, uint64(result.shoff))
  body.putU16(0x34, 64)
  body.putU16(0x3a, 64)
  body.putU16(0x3c, uint64(count))
  body.putU16(0x3e, uint64(count - 1))
  for i, s in sections:
    let h = result.shoff + (i + 1) * 64
    body.putU32(h, uint64(nameOffsets[i]))
    body.putU32(h + 4, s.typ)
    body.putU64(h + 8, s.flags)
    body.putU64(h + 24, uint64(result.dataOffsets[i + 1]))
    body.putU64(h + 32, uint64(s.data.len))
    body.putU32(h + 40, s.link)
    body.putU32(h + 44, s.info)
    body.putU64(h + 56, s.entsize)
  let h = result.shoff + (count - 1) * 64
  body.putU32(h, uint64(shstrName))
  body.putU32(h + 4, 3)
  body.putU64(h + 24, uint64(shstrOffset))
  body.putU64(h + 32, uint64(shstr.len))
  result.bytes = body

proc sharedLibraryFixture(): ElfFixture =
  ## `.text`, `.dynstr` and a `.dynamic` naming `libneeded.so`.
  let dynstr = "\0libneeded.so\0"
  let dynamic = le64(1) & le64(1) & le64(0) & le64(0) # DT_NEEDED 1, DT_NULL
  buildElf(3, [
    FixtureSection(name: ".text", typ: 1, flags: 0x6, data: "\xc3".repeat(16)),
    FixtureSection(name: ".dynstr", typ: 3, flags: 0x2, data: dynstr),
    FixtureSection(name: ".dynamic", typ: 6, flags: 0x3, data: dynamic,
                   link: 2, entsize: 16)])

const Huge = 0xffff_ffff_ffff_ff00'u64 ## above high(int) as an offset

type Outcome = enum
  parsed, refusedValueError, escapedDefect

template checkRefused(label: string; body: untyped) =
  ## Evaluating `body` must raise `ValueError`. A Defect is caught and reported as the
  ## failure it is, so one case cannot abort the others.
  var outcome = parsed
  var msg = ""
  try:
    discard body
  except ValueError as e:
    outcome = refusedValueError
    msg = e.msg
  except Defect as e:
    outcome = escapedDefect
    msg = $e.name & ": " & e.msg
  checkpoint label & ": " & $outcome & " " & msg
  check outcome == refusedValueError

proc onDisk(bytes: string; name: string): string =
  result = getTempDir() / "t_binary_readers_refuse_" & $getCurrentProcessId() &
    "_" & name
  writeFile(result, bytes)

suite "binary readers refuse malformed fields with ValueError":

  test "t_elf_offsets_above_the_file_are_value_errors":
    let fx = sharedLibraryFixture()
    # Vacuity guard: the well-formed fixture parses, through both readers.
    let facts = parseBinary(fx.bytes, "fixture.so")
    check facts.needed == @["libneeded.so"]
    check facts.sections.len == 5
    let path = onDisk(fx.bytes, "ok.so")
    defer: removeFile(path)
    check readSectionTable(path).len == 5
    for field in [0x20, 0x28]: # e_phoff, e_shoff
      var bad = fx.bytes
      bad.putU64(field, Huge)
      checkRefused("parseBinary field 0x" & toHex(field, 2),
        parseBinary(bad, "bad.so"))
      let badPath = onDisk(bad, "bad" & $field & ".so")
      defer: removeFile(badPath)
      if field == 0x28:
        checkRefused("readSectionTable e_shoff",
          readSectionTable(badPath))

  test "t_elf_section_count_near_2_63_is_a_value_error":
    # e_shnum 0 defers the count to section 0's sh_size (more than 0xff00
    # sections). A count near 2^63 overflowed `shoff + shnum * shentsize`.
    let fx = sharedLibraryFixture()
    var bad = fx.bytes
    bad.putU16(0x3c, 0)
    bad.putU64(fx.headerAt(0) + 32, 0x7fff_ffff_ffff_fff0'u64)
    checkRefused("parseBinary shnum", parseBinary(bad, "bad.so"))
    let path = onDisk(bad, "count.so")
    defer: removeFile(path)
    checkRefused("readSectionTable shnum",
      readSectionTable(path))
    # Control: the same deferral with the true count parses.
    var good = fx.bytes
    good.putU16(0x3c, 0)
    good.putU64(fx.headerAt(0) + 32, 5)
    check parseBinary(good, "good.so").sections.len == 5

  test "t_elf_dynamic_string_fields_outside_the_file_are_value_errors":
    let fx = sharedLibraryFixture()
    # Vacuity guard: the dynamic section is really read.
    check parseBinary(fx.bytes, "ok.so").needed == @["libneeded.so"]
    var badTable = fx.bytes
    badTable.putU64(fx.headerAt(2) + 24, Huge) # .dynstr sh_offset
    checkRefused("dynstr offset",
      parseBinary(badTable, "bad.so"))
    var badName = fx.bytes
    badName.putU64(fx.dataOffsets[3] + 8, Huge) # DT_NEEDED d_val
    checkRefused("DT_NEEDED offset",
      parseBinary(badName, "bad.so"))

  test "t_elf_program_header_table_past_the_file_is_a_value_error":
    let fx = sharedLibraryFixture()
    check parseBinary(fx.bytes, "ok.so").kind == bkSharedLibrary # vacuity
    var bad = fx.bytes
    bad.putU64(0x20, uint64(bad.len - 8)) # e_phoff inside, table outside
    bad.putU16(0x36, 56)
    bad.putU16(0x38, 0xffff)
    checkRefused("program headers",
      parseBinary(bad, "bad.so"))

suite "archive reader refuses oversized decimals with ValueError":

  proc header(name, size: string): string =
    result = name.alignLeft(16) & "0".alignLeft(12) & "0".alignLeft(6) &
      "0".alignLeft(6) & "644".alignLeft(8) & size.alignLeft(10) & "`\n"

  test "t_archive_member_and_name_fields_past_the_end_are_value_errors":
    let ok = ArMagic & header("a.o/", "4") & "abcd"
    check parseArchive(ok, "ok.a").members.len == 1 # vacuity guard
    checkRefused("member size",
      parseArchive(ArMagic & header("a.o/", "9999999999") &
        "abcd", "bad.a"))
    checkRefused("long-name table size",
      parseArchive(ArMagic & header("//", "9999999999") &
        "x", "bad.a"))
    checkRefused("BSD name length",
      parseArchive(ArMagic & header("#1/9999999999999", "4") &
        "abcd", "bad.a"))
    let longNames = "a_long_member_name.o/\n"
    let withTable = ArMagic & header("//", $longNames.len) & longNames
    check parseArchive(withTable & header("/0", "2") & "xy", "ok.a").members[0].name ==
      "a_long_member_name.o"
    checkRefused("long-name offset",
      parseArchive(withTable & header("/999999999999999", "2") &
        "xy", "bad.a"))

# ---------------------------------------------------------------------------
# Header-only reads.
# ---------------------------------------------------------------------------

proc peakRssBytes(): int64 =
  var usage: RUsage
  doAssert getrusage(RUSAGE_SELF, addr usage) == 0
  # Linux reports ru_maxrss in KiB, macOS in bytes.
  when defined(macosx): int64(usage.ru_maxrss)
  else: int64(usage.ru_maxrss) * 1024

proc sameSections(a, b: seq[BinarySection]): bool =
  if a.len != b.len: return false
  for i in 0 ..< a.len:
    let x = a[i]
    let y = b[i]
    if x.index != y.index or x.name != y.name or x.segment != y.segment or
        x.flags != y.flags or x.sectionType != y.sectionType or
        x.address != y.address or x.size != y.size or
        x.fileOffset != y.fileOffset or x.fileSize != y.fileSize or
        x.role != y.role:
      checkpoint "section " & $i & " differs: " & $x & " vs " & $y
      return false
  true

suite "readSectionTable reads only the headers":

  test "t_section_table_of_a_sparse_gigabyte_elf_reads_kilobytes":
    const Gap = 1024 * 1024 * 1024
    let fx = buildElf(2, [
      FixtureSection(name: ".text", typ: 1, flags: 0x6, data: "\xc3".repeat(16)),
      FixtureSection(name: ".debug_info", typ: 1, flags: 0, data: "d".repeat(32))])
    # Move .debug_info's bytes to the end of a 1 GiB sparse file.
    var head = fx.bytes
    head.putU64(fx.headerAt(2) + 24, uint64(Gap))
    let path = getTempDir() / "t_binary_readers_sparse_" & $getCurrentProcessId()
    block:
      var f = open(path, fmWrite)
      f.write(head)
      f.setFilePos(Gap)
      f.write("d".repeat(32))
      f.close()
    defer: removeFile(path)
    check getFileSize(path) == Gap + 32
    let before = peakRssBytes()
    let sections = readSectionTable(path)
    let grown = peakRssBytes() - before
    checkpoint "peak RSS grew by " & $grown & " bytes"
    check sections.len == 4
    check sections[1].name == ".text" and sections[1].fileSize == 16
    check sections[2].name == ".debug_info" and sections[2].fileSize == 32
    check sections[2].fileOffset == uint64(Gap)
    check grown < 64 * 1024 * 1024

  test "t_section_table_past_the_read_cap_is_refused":
    # A section-name table larger than the cap is not read.
    let fx = sharedLibraryFixture()
    let okPath = onDisk(fx.bytes, "cap-ok.so")
    defer: removeFile(okPath)
    check readSectionTable(okPath).len == 5 # vacuity: the table is read
    var bad = fx.bytes
    let shstr = fx.headerAt(4) # `.shstrtab`, the last section
    bad.putU64(shstr + 24, 0)
    bad.putU64(shstr + 32, uint64(MaxSectionTableReadBytes + 1))
    let path = getTempDir() / "t_binary_readers_cap_" & $getCurrentProcessId()
    block:
      var f = open(path, fmWrite)
      f.write(bad)
      f.setFilePos(MaxSectionTableReadBytes + 8)
      f.write("\0")
      f.close()
    defer: removeFile(path)
    checkRefused("over the cap", readSectionTable(path))

  test "t_section_table_equals_the_full_parse_on_compiled_files":
    let cc = findExe("cc")
    if cc.len == 0:
      skip("no host C compiler (cc) on PATH; the equivalence case compiles real files")
    else:
      let dir = getTempDir() / "t_binary_readers_cc_" & $getCurrentProcessId()
      createDir(dir)
      defer: removeDir(dir)
      writeFile(dir / "lib.c",
        "int shared_value = 3;\nint twice(int x) { return 2 * x + shared_value; }\n")
      writeFile(dir / "main.c",
        "#include <stdio.h>\nint twice(int);\nstatic char buf[4096];\n" &
        "int main(void) { buf[0] = 1; printf(\"%d\\n\", twice(buf[0])); return 0; }\n")
      var outputs: seq[string]
      for (args, output) in [
          (@["-g", "-c", "lib.c", "-o", "lib.o"], "lib.o"),
          (@["-g", "-fPIC", "-shared", "lib.c", "-o", "libtwice.so"], "libtwice.so"),
          (@["-g", "main.c", "lib.c", "-o", "main"], "main"),
          (@["-O2", "main.c", "lib.c", "-o", "main-nodebug"], "main-nodebug")]:
        let p = startProcess(cc, workingDir = dir, args = args,
                             options = {poStdErrToStdOut})
        let text = drainStream(p.outputStream)
        let code = p.waitForExit()
        p.close()
        checkpoint "cc " & args.join(" ") & ": " & text
        check code == 0
        outputs.add dir / output
      # clang also writes Mach-O and COFF objects for this header-free file.
      let version = execProcess(cc, args = ["--version"], options = {})
      if "clang" in version:
        # A Nix cc wrapper adds hardening flags (`-fPIC`) that clang refuses
        # for a COFF target; empty `NIX_HARDENING_ENABLE` turns them off and
        # means nothing outside Nix.
        let env = newStringTable(modeCaseSensitive)
        for key, value in envPairs(): env[key] = value
        env["NIX_HARDENING_ENABLE"] = ""
        for (target, output) in [("x86_64-apple-macos11", "lib-macho.o"),
                                 ("aarch64-apple-macos11", "lib-macho-arm64.o"),
                                 ("x86_64-pc-windows-msvc", "lib-coff.obj")]:
          let p = startProcess(cc, workingDir = dir, options = {poStdErrToStdOut},
            args = ["--target=" & target, "-g", "-c", "lib.c", "-o", output],
            env = env)
          let text = drainStream(p.outputStream)
          let code = p.waitForExit()
          p.close()
          checkpoint "cc --target=" & target & ": " & text
          check code == 0
          outputs.add dir / output
      for path in outputs:
        let full = parseBinaryFile(path).sections
        let headerOnly = readSectionTable(path)
        checkpoint path.extractFilename
        check full.len > 3 # vacuity: a real section table was compared
        check sameSections(headerOnly, full)
