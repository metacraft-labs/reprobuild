## ``ext_repro_action`` v2's output anatomy never fails the build whose
## output it reads.
##
## WHY. ``output_anatomy.outputAnatomy`` runs during the build, once per
## executed action, on that action's primary output. The spec makes it best
## effort ("nothing here may fail a build"): an output it cannot classify
## has NULL section bytes. Before the bounds checks in
## ``repro_hcr_linkgraph/binary``, an ELF output whose ``e_shoff`` lies above
## ``high(int)`` raised ``RangeDefect`` inside the reader; the anatomy caught
## only ``CatchableError``, so the Defect aborted the build's teardown.
##
## WHAT THIS CHECKS, on files written to disk and read through the shipped
## ``outputAnatomy``:
##   * a well-formed ELF executable gets its role and its section bytes by
##     role (the vacuity guard: the classifier really reads these files);
##   * the same file with ``e_shoff`` above ``high(int)``, with a section
##     count near 2^63, or truncated inside its section table keeps its role
##     (read from the header alone) and has UNKNOWN bytes, and no exception
##     of any kind leaves ``outputAnatomy``.
##
## NO MOCKS: the shipped functions on real files. The malformed outputs are
## written byte by byte: no toolchain emits one, and they are the input under
## test.

import std/[os, unittest]

import repro_build_engine/output_anatomy

proc putU16(s: var string; at: int; v: uint64) =
  for i in 0 ..< 2: s[at + i] = char((v shr (8 * i)) and 0xff)

proc putU32(s: var string; at: int; v: uint64) =
  for i in 0 ..< 4: s[at + i] = char((v shr (8 * i)) and 0xff)

proc putU64(s: var string; at: int; v: uint64) =
  for i in 0 ..< 8: s[at + i] = char((v shr (8 * i)) and 0xff)

const
  CodeBytes = 48
  DataBytes = 24
  DebugBytes = 80
  ShOff = 64 + CodeBytes + DataBytes + DebugBytes + 40 ## after .shstrtab

proc executableFixture(): string =
  ## ET_EXEC with .text (code), .data (data), .debug_info (debug) and
  ## .shstrtab (other), the section header table last.
  let shstr = "\0.text\0.data\0.debug_info\0.shstrtab\0"
  doAssert shstr.len <= 40
  result = newString(ShOff + 5 * 64)
  result[0 ..< 4] = "\x7fELF"
  result[4] = '\x02'; result[5] = '\x01'; result[6] = '\x01'
  result.putU16(16, 2) # ET_EXEC
  result.putU16(18, 62)
  result.putU64(0x28, ShOff)
  result.putU16(0x34, 64)
  result.putU16(0x3a, 64)
  result.putU16(0x3c, 5)
  result.putU16(0x3e, 4)
  result[64 + CodeBytes + DataBytes + DebugBytes ..<
         64 + CodeBytes + DataBytes + DebugBytes + shstr.len] = shstr
  proc section(s: var string; i: int; name, typ: uint32; flags: uint64;
               offset, size: int) =
    let h = ShOff + i * 64
    s.putU32(h, name); s.putU32(h + 4, typ); s.putU64(h + 8, flags)
    s.putU64(h + 24, uint64(offset)); s.putU64(h + 32, uint64(size))
  result.section(1, 1, 1, 0x6, 64, CodeBytes)
  result.section(2, 7, 1, 0x3, 64 + CodeBytes, DataBytes)
  result.section(3, 13, 1, 0, 64 + CodeBytes + DataBytes, DebugBytes)
  result.section(4, 25, 3, 0, 64 + CodeBytes + DataBytes + DebugBytes,
    shstr.len)

proc written(bytes, name: string): string =
  result = getTempDir() / "t_output_anatomy_" & $getCurrentProcessId() & "_" & name
  writeFile(result, bytes)

suite "output anatomy is best effort":

  test "t_well_formed_output_has_its_section_bytes":
    let path = written(executableFixture(), "ok")
    defer: removeFile(path)
    let anatomy = outputAnatomy(path)
    check anatomy.role == "executable"
    check anatomy.bytes.known
    check anatomy.bytes.code == CodeBytes
    check anatomy.bytes.data == DataBytes
    check anatomy.bytes.debug == DebugBytes

  test "t_malformed_outputs_have_unknown_bytes_and_never_raise":
    var cases: seq[(string, string)]
    var offsetHuge = executableFixture()
    offsetHuge.putU64(0x28, 0xffff_ffff_ffff_ff00'u64)
    cases.add ("e_shoff above high(int)", offsetHuge)
    var countHuge = executableFixture()
    countHuge.putU16(0x3c, 0) # count deferred to section 0's sh_size
    countHuge.putU64(ShOff + 32, 0x7fff_ffff_ffff_fff0'u64)
    cases.add ("section count near 2^63", countHuge)
    var nameHuge = executableFixture()
    nameHuge.putU64(ShOff + 4 * 64 + 32, 0xffff_ffff_ffff_fff0'u64)
    cases.add ("section-name table size near 2^64", nameHuge)
    cases.add ("truncated in its section table",
      executableFixture()[0 ..< ShOff + 100])
    for i, (label, bytes) in cases:
      let path = written(bytes, "bad" & $i)
      defer: removeFile(path)
      var raised = ""
      var anatomy: OutputAnatomy
      try:
        anatomy = outputAnatomy(path)
      except CatchableError as e:
        raised = $e.name & ": " & e.msg
      except Defect as e:
        raised = $e.name & ": " & e.msg
      checkpoint label & (if raised.len > 0: " raised " & raised else: "")
      check raised == ""
      check anatomy.role == "executable"
      check not anatomy.bytes.known
