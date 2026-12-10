## `measureHcrTypeLayoutChanges`: the layout changes `repro watch --hcr` and
## `repro hcr coordinate` put in a patch request's `changedTypes`, the set the
## in-process agent refuses unmanaged types from.
##
## The parser and the comparator are the real ones. Only the process seam the
## comparator is built around (`DwarfDumpRunner`) is supplied here: a stub
## `llvm-dwarfdump` on a private search path, whose runner hands back dumps in
## the shape that tool prints. What runs a real dumper over real objects, end
## to end, is `e2e_hcr_watch_layout_change_of_an_unmanaged_type_is_refused`.
##
## The refusal cases are the point. An object built without debug information
## dumps as headers with exit status 0 and parses to no types at all, and no
## dumper on the search path leaves nothing to compare. Either one read as
## "no type changed" would send a layout change through unrefused.

import std/[json, os, strutils, tempfiles, unittest]
import repro_hcr_agent/protocol
import repro_hcr_linkgraph/type_layout
import repro_cli_support/hcr_type_layout

type StructFact = tuple[name: string, members: seq[string]]

proc dieOffset(n: int): string = "0x" & toHex(n, 8).toLowerAscii()

proc llvmDump(objectPath: string; structs: openArray[StructFact]): string =
  ## `llvm-dwarfdump --debug-info` for an object whose structs hold `int`
  ## members laid out back to back.
  result = objectPath & ":\tfile format elf64-x86-64\n\n" &
    ".debug_info contents:\n" &
    "0x00000000: Compile Unit: length = 0x00000200, format = DWARF32, " &
    "version = 0x0005, unit_type = DW_UT_compile, abbr_offset = 0x0000, " &
    "addr_size = 0x08 (next unit at 0x00000204)\n\n" &
    "0x0000000c: DW_TAG_compile_unit\n" &
    "              DW_AT_language\t(DW_LANG_C11)\n" &
    "              DW_AT_name\t(\"patchable.c\")\n\n"
  var offset = 0x20
  for fact in structs:
    result.add dieOffset(offset) & ":   DW_TAG_structure_type\n" &
      "                DW_AT_name\t(\"" & fact.name & "\")\n" &
      "                DW_AT_byte_size\t(0x" &
        toHex(4 * fact.members.len, 2).toLowerAscii() & ")\n\n"
    offset += 0x10
    for index, member in fact.members:
      result.add dieOffset(offset) & ":     DW_TAG_member\n" &
        "                  DW_AT_name\t(\"" & member & "\")\n" &
        "                  DW_AT_type\t(0x00000100 \"int\")\n" &
        "                  DW_AT_data_member_location\t(0x" &
          toHex(4 * index, 2).toLowerAscii() & ")\n\n"
      offset += 0x10
    result.add dieOffset(offset) & ":     NULL\n\n"
    offset += 0x10
  result.add "0x00000100:   DW_TAG_base_type\n" &
    "                DW_AT_byte_size\t(0x04)\n" &
    "                DW_AT_encoding\t(DW_ATE_signed)\n" &
    "                DW_AT_name\t(\"int\")\n\n" &
    "0x00000107:   NULL\n"

proc headersOnlyDump(objectPath: string): string =
  ## What `llvm-dwarfdump --debug-info` prints, with exit status 0, for an
  ## object compiled without `-g`.
  objectPath & ":\tfile format elf64-x86-64\n\n.debug_info contents:\n"

type Fixture = object
  root: string
  toolDir: string
  oldObject: string
  newObject: string

proc newFixture(): Fixture =
  result.root = createTempDir("hcr-type-layout-", "")
  result.toolDir = result.root / "bin"
  createDir(result.toolDir)
  # Resolution only asks whether the candidate exists on the search path;
  # the runner below is what answers for it.
  writeFile(result.toolDir / "llvm-dwarfdump", "")
  result.oldObject = result.root / "baseline.o"
  result.newObject = result.root / "patch.o"
  writeFile(result.oldObject, "")
  writeFile(result.newObject, "")

proc hostAnswering(fixture: Fixture; oldDump, newDump: string): DwarfToolHost =
  let oldObject = fixture.oldObject
  newDwarfToolHost(
    proc (executablePath: string; args: seq[string]):
        tuple[output: string, exitCode: int] {.closure.} =
      doAssert executablePath.endsWith("llvm-dwarfdump")
      doAssert args[0] == "--debug-info"
      let dump = if args[^1] == oldObject: oldDump else: newDump
      (output: dump, exitCode: 0),
    [fixture.toolDir])

suite "hcr type layout measurement":
  test "a field inserted before another is measured as the struct's sizes":
    let fixture = newFixture()
    defer: removeDir(fixture.root)
    let host = fixture.hostAnswering(
      llvmDump(fixture.oldObject, [("S", @["a", "b"])]),
      llvmDump(fixture.newObject, [("S", @["pad", "a", "b"])]))
    let measured = measureHcrTypeLayoutChanges(fixture.oldObject,
      fixture.newObject, host)
    check measured.changedTypes ==
      @[HcrTypeLayoutChange(typeName: "S", oldSize: 8, newSize: 12)]
    check "type-layout-incompatible: struct 'S' size changed from 8 to 12" in
      measured.reasons
    check "type-layout-incompatible: struct 'S' member 'pad' was added" in
      measured.reasons
    # The record names the tool that produced the layouts, for each object.
    check measured.toolIdentity.count("tool:llvm-dwarfdump") == 2
    check measured.toolIdentity.contains("search-path:" & fixture.toolDir)
    let recorded = hcrTypeLayoutJson(measured)
    check recorded["changedTypes"] ==
      %*[{"typeName": "S", "oldSize": 8, "newSize": 12}]
    check recorded["reasons"].len == measured.reasons.len

  test "a body-only change measures no type":
    let fixture = newFixture()
    defer: removeDir(fixture.root)
    let dump = llvmDump(fixture.oldObject, [("S", @["a", "b"])])
    let measured = measureHcrTypeLayoutChanges(fixture.oldObject,
      fixture.newObject, fixture.hostAnswering(dump, dump))
    check measured.changedTypes.len == 0
    check measured.reasons.len == 0

  test "each changed type is named once, in name order":
    let fixture = newFixture()
    defer: removeDir(fixture.root)
    let host = fixture.hostAnswering(
      llvmDump(fixture.oldObject, [("Zeta", @["a", "b"]),
        ("Same", @["a"]), ("Alpha", @["x", "y", "z"])]),
      llvmDump(fixture.newObject, [("Zeta", @["b", "a", "c"]),
        ("Same", @["a"]), ("Alpha", @["x"])]))
    let measured = measureHcrTypeLayoutChanges(fixture.oldObject,
      fixture.newObject, host)
    check measured.changedTypes == @[
      HcrTypeLayoutChange(typeName: "Alpha", oldSize: 12, newSize: 4),
      HcrTypeLayoutChange(typeName: "Zeta", oldSize: 8, newSize: 12)]
    # Several differences per type, one entry per type.
    check measured.reasons.len > measured.changedTypes.len

  test "an object without debug information is refused, not read as unchanged":
    let fixture = newFixture()
    defer: removeDir(fixture.root)
    let host = fixture.hostAnswering(
      llvmDump(fixture.oldObject, [("S", @["a", "b"])]),
      headersOnlyDump(fixture.newObject))
    # Without the refusal this dump parses to no types and the comparison
    # finds no change at all.
    check extractTypeLayoutsFromDwarf(headersOnlyDump(fixture.newObject)).len == 0
    var message = ""
    try:
      discard measureHcrTypeLayoutChanges(fixture.oldObject,
        fixture.newObject, host)
    except HcrTypeLayoutUnmeasured as e:
      message = e.msg
    check message.contains("the patch object " & fixture.newObject &
      " carries no debug information")
    check message.contains("the patch is not sent")

  test "no DWARF dumper on the search path is a refusal":
    let fixture = newFixture()
    defer: removeDir(fixture.root)
    let host = newDwarfToolHost(
      proc (executablePath: string; args: seq[string]):
          tuple[output: string, exitCode: int] {.closure.} =
        doAssert false, "nothing is on the search path, so nothing runs"
        ("", 1),
      [fixture.root / "empty"])
    var message = ""
    try:
      discard measureHcrTypeLayoutChanges(fixture.oldObject,
        fixture.newObject, host)
    except HcrTypeLayoutUnmeasured as e:
      message = e.msg
    check message.contains("the type layouts of the baseline object " &
      fixture.oldObject & " could not be read")
    check message.contains("the patch is not sent")

  test "a declared change carries the measured sizes, and a measured one is added":
    let declared = [
      HcrTypeLayoutChange(typeName: "Probe", oldSize: 24, newSize: 40),
      HcrTypeLayoutChange(typeName: "Managed", oldSize: 16, newSize: 32)]
    let measured = [
      HcrTypeLayoutChange(typeName: "S", oldSize: 8, newSize: 12),
      HcrTypeLayoutChange(typeName: "Probe", oldSize: 1, newSize: 2)]
    # The objects, not the document, say what the sizes are; a declared type
    # the objects say nothing about is kept as declared.
    check mergeHcrTypeLayoutChanges(declared, measured) == @[
      HcrTypeLayoutChange(typeName: "Probe", oldSize: 1, newSize: 2),
      HcrTypeLayoutChange(typeName: "Managed", oldSize: 16, newSize: 32),
      HcrTypeLayoutChange(typeName: "S", oldSize: 8, newSize: 12)]
    check mergeHcrTypeLayoutChanges([], measured) == @measured
    check mergeHcrTypeLayoutChanges(declared, []) == @declared

# ---------------------------------------------------------------------------
# Dumps of objects in the shapes real compilers produce, rendered in both
# dumpers' formats from one description. In an entry's attributes, `@0x4f|int`
# is a reference (LLVM prints the name it found beside the offset, GNU prints
# the offset alone), `#S` a string, `=8` a constant, `!` a set flag and
# `L:c` / `L:c++` the unit's language; anything else is printed verbatim.
# ---------------------------------------------------------------------------

type
  DumpFormat = enum dfLlvm, dfGnu
  Entry = tuple[offset, depth: int, tag: string, attrs: seq[string]]

proc renderValue(value: string; format: DumpFormat): string =
  if value.startsWith("@"):
    let bar = value.find('|')
    let offset = parseHexInt(value[1 ..< bar])
    case format
    of dfLlvm: "0x" & toHex(offset, 8).toLowerAscii() & " \"" &
      value[bar + 1 .. ^1] & "\""
    of dfGnu: "<0x" & toHex(offset).strip(trailing = false,
      chars = {'0'}).toLowerAscii() & ">"
  elif value.startsWith("#"):
    (if format == dfLlvm: "\"" & value[1 .. ^1] & "\"" else: value[1 .. ^1])
  elif value.startsWith("="):
    let n = parseInt(value[1 .. ^1])
    (if format == dfLlvm: "0x" & toHex(n, 2).toLowerAscii() else: $n)
  elif value == "!":
    (if format == dfLlvm: "true" else: "1")
  elif value == "L:c":
    (if format == dfLlvm: "DW_LANG_C11" else: "29\t(C11)")
  elif value == "L:c++":
    (if format == dfLlvm: "DW_LANG_C_plus_plus_14" else: "33\t(C++14)")
  else:
    value

proc render(entries: openArray[Entry]; format: DumpFormat): string =
  case format
  of dfLlvm:
    result = "x.o:\tfile format elf64-x86-64\n\n.debug_info contents:\n" &
      "0x00000000: Compile Unit: length = 0x00000400, format = DWARF32, " &
      "version = 0x0005, unit_type = DW_UT_compile, abbr_offset = 0x0000, " &
      "addr_size = 0x08 (next unit at 0x00000404)\n\n"
  of dfGnu:
    result = "\nx.o:     file format elf64-x86-64\n\nContents of the " &
      ".debug_info section:\n\n  Compilation Unit @ offset 0:\n" &
      "   Length:        0x400 (32-bit)\n   Version:       5\n" &
      "   Unit Type:     DW_UT_compile (1)\n"
  for entry in entries:
    let offsetHex = toHex(entry.offset).strip(trailing = false,
      chars = {'0'}).toLowerAscii()
    case format
    of dfLlvm:
      result.add "0x" & toHex(entry.offset, 8).toLowerAscii() & ":" &
        repeat(' ', 1 + 2 * entry.depth) &
        (if entry.tag.len > 0: entry.tag else: "NULL") & "\n"
    of dfGnu:
      result.add " <" & $entry.depth & "><" & offsetHex & ">: Abbrev Number: " &
        (if entry.tag.len > 0: "1 (" & entry.tag & ")" else: "0") & "\n"
    for attr in entry.attrs:
      let eq = attr.find(' ')
      let name = attr[0 ..< eq]
      let value = renderValue(attr[eq + 1 .. ^1], format)
      case format
      of dfLlvm:
        result.add repeat(' ', 14 + 2 * entry.depth) & name & "\t(" & value &
          ")\n"
      of dfGnu:
        result.add "    <" & offsetHex & ">   " & alignLeft(name, 18) & ": " &
          value & "\n"
    if format == dfLlvm:
      result.add "\n"

proc unit(language: string; body: openArray[Entry]): seq[Entry] =
  result = @[(0xc, 0, "DW_TAG_compile_unit",
    @["DW_AT_language " & language, "DW_AT_name #patchable.c"])]
  result.add body

proc intType(offset: int): Entry =
  (offset, 1, "DW_TAG_base_type",
   @["DW_AT_byte_size =4", "DW_AT_name #int"])

proc intMember(offset: int; name: string; at: int; intAt = 0x200;
               depth = 2): Entry =
  (offset, depth, "DW_TAG_member",
   @["DW_AT_name #" & name, "DW_AT_type @0x" & toHex(intAt) & "|int",
     "DW_AT_data_member_location =" & $at])

proc getB(offset, paramType: int; printed: string): seq[Entry] =
  ## `int get_b(<paramType> *s)`, the patched function.
  @[(offset, 1, "DW_TAG_subprogram",
     @["DW_AT_external !", "DW_AT_name #get_b",
       "DW_AT_type @0x200|int", "DW_AT_low_pc 0x0000000000000000"]),
    (offset + 0x20, 2, "DW_TAG_formal_parameter",
     @["DW_AT_name #s", "DW_AT_type @0x" & toHex(offset + 0x40) & "|" &
       printed & " *"]),
    (offset + 0x30, 2, "", newSeq[string]()),
    (offset + 0x40, 1, "DW_TAG_pointer_type",
     @["DW_AT_byte_size =8", "DW_AT_type @0x" & toHex(paramType) & "|" &
       printed])]

proc structS(members: openArray[string]; named = true): seq[Entry] =
  ## `struct S` at 0x100 with int members back to back; anonymous (for a
  ## typedef to name) when not `named`.
  var attrs = @["DW_AT_byte_size =" & $(4 * members.len)]
  if named:
    attrs.insert("DW_AT_name #S", 0)
  result = @[(0x100, 1, "DW_TAG_structure_type", attrs)]
  for index, name in members:
    result.add intMember(0x110 + 0x10 * index, name, 4 * index)
  result.add (0x1f0, 2, "", newSeq[string]())

proc measureDumps(oldDump, newDump: string): HcrTypeLayoutMeasurement =
  let fixture = newFixture()
  defer: removeDir(fixture.root)
  measureHcrTypeLayoutChanges(fixture.oldObject, fixture.newObject,
    fixture.hostAnswering(oldDump, newDump))

proc refusalOf(oldDump, newDump: string): string =
  ## The refusal message, or "" when the measurement was made.
  try:
    discard measureDumps(oldDump, newDump)
  except HcrTypeLayoutUnmeasured as e:
    result = e.msg

proc typedefS(members: openArray[string]): seq[Entry] =
  unit("L:c", structS(members, named = false) & @[intType(0x200),
    (0x210, 1, "DW_TAG_typedef",
     @["DW_AT_name #S", "DW_AT_type @0x100|structure "])] &
    getB(0x300, 0x210, "S"))

suite "hcr type layout measurement: objects as compilers write them":
  test "a typedef'd anonymous struct is measured under its typedef name":
    # LLVM prints the typedef's target as `(0x00000100 "structure ")`; the
    # reference is the leading offset, not the whole text.
    for format in [dfLlvm, dfGnu]:
      let measured = measureDumps(render(typedefS(["a", "b"]), format),
        render(typedefS(["pad", "a", "b"]), format))
      checkpoint($format)
      check measured.changedTypes ==
        @[HcrTypeLayoutChange(typeName: "S", oldSize: 8, newSize: 12)]

  test "member types are named from the DIE tree, not from DIE offsets":
    # `char name[8]` and `const int k`, with every DIE shifted in the patch
    # object by a function added before them. GNU prints references as bare
    # offsets, so a member type named by its offset reads as changed.
    proc layout(shift: int): string =
      var entries = @[intType(0x200 + shift),
        (0x208 + shift, 1, "DW_TAG_base_type",
         @["DW_AT_byte_size =1", "DW_AT_name #char"]),
        (0x210 + shift, 1, "DW_TAG_array_type",
         @["DW_AT_type @0x" & toHex(0x208 + shift) & "|char"]),
        (0x218 + shift, 2, "DW_TAG_subrange_type", @["DW_AT_upper_bound =7"]),
        (0x220 + shift, 2, "", newSeq[string]()),
        (0x228 + shift, 1, "DW_TAG_const_type",
         @["DW_AT_type @0x" & toHex(0x200 + shift) & "|int"]),
        (0x100 + shift, 1, "DW_TAG_structure_type",
         @["DW_AT_name #S", "DW_AT_byte_size =12"]),
        (0x110 + shift, 2, "DW_TAG_member",
         @["DW_AT_name #name", "DW_AT_type @0x" & toHex(0x210 + shift) &
           "|char[8]", "DW_AT_data_member_location =0"]),
        (0x120 + shift, 2, "DW_TAG_member",
         @["DW_AT_name #k", "DW_AT_type @0x" & toHex(0x228 + shift) &
           "|const int", "DW_AT_data_member_location =8"]),
        (0x130 + shift, 2, "", newSeq[string]())]
      if shift > 0:
        entries.add (0x30, 1, "DW_TAG_subprogram",
          @["DW_AT_name #added", "DW_AT_low_pc 0x0000000000000010"])
      render(unit("L:c", entries), dfGnu)
    let measured = measureDumps(layout(0), layout(0x40))
    check measured.changedTypes.len == 0
    check measured.reasons.len == 0

  test "both objects are read by the same dumper":
    # llvm-dwarfdump 18 exits 1 on objects built with -g3 (`At most two
    # relocations per offset are supported`), here on the patch object only.
    # Each side falling back on its own compared llvm-dwarfdump's reading of
    # the baseline with objdump's reading of the patch.
    let fixture = newFixture()
    defer: removeDir(fixture.root)
    writeFile(fixture.toolDir / "objdump", "")
    let entries = unit("L:c", @[intType(0x200),
      (0x208, 1, "DW_TAG_base_type",
       @["DW_AT_byte_size =1", "DW_AT_name #char"]),
      (0x210, 1, "DW_TAG_array_type", @["DW_AT_type @0x208|char"]),
      (0x218, 2, "DW_TAG_subrange_type", @["DW_AT_upper_bound =7"]),
      (0x220, 2, "", newSeq[string]()),
      (0x100, 1, "DW_TAG_structure_type",
       @["DW_AT_name #S", "DW_AT_byte_size =8"]),
      (0x110, 2, "DW_TAG_member",
       @["DW_AT_name #name", "DW_AT_type @0x210|char[8]",
         "DW_AT_data_member_location =0"]),
      (0x130, 2, "", newSeq[string]())])
    let newObject = fixture.newObject
    var ran: seq[string] = @[]
    let host = newDwarfToolHost(
      proc (executablePath: string; args: seq[string]):
          tuple[output: string, exitCode: int] {.closure.} =
        let tool = executablePath.extractFilename
        ran.add tool & " " & args[^1].extractFilename
        if tool == "llvm-dwarfdump":
          if args[^1] == newObject:
            ("error: At most two relocations per offset are supported\n", 1)
          else:
            (render(entries, dfLlvm), 0)
        else:
          (render(entries, dfGnu), 0),
      [fixture.toolDir])
    let measured = measureHcrTypeLayoutChanges(fixture.oldObject, newObject,
      host)
    check measured.changedTypes.len == 0
    check measured.toolIdentity.count("tool:objdump") == 2
    checkpoint($ran)

  test "same-named types in different namespaces are measured apart, by qualified name":
    proc layout(netMembers, entityMembers: openArray[string]): string =
      var entries = @[intType(0x200),
        (0x20, 1, "DW_TAG_namespace", @["DW_AT_name #net"])]
      entries.add (0x28, 2, "DW_TAG_structure_type",
        @["DW_AT_name #Node", "DW_AT_byte_size =" & $(4 * netMembers.len)])
      for i, name in netMembers:
        entries.add intMember(0x30 + 0x8 * i, name, 4 * i, depth = 3)
      entries.add (0x58, 3, "", newSeq[string]())
      entries.add (0x59, 2, "", newSeq[string]())
      entries.add (0x60, 1, "DW_TAG_namespace", @["DW_AT_name #ui"])
      entries.add (0x68, 2, "DW_TAG_structure_type",
        @["DW_AT_name #Node", "DW_AT_byte_size =8"])
      entries.add intMember(0x70, "a", 0, depth = 3)
      entries.add intMember(0x78, "b", 4, depth = 3)
      entries.add (0x80, 3, "", newSeq[string]())
      entries.add (0x81, 2, "", newSeq[string]())
      entries.add (0x90, 1, "DW_TAG_namespace", @["DW_AT_name #MyApp"])
      entries.add (0x98, 2, "DW_TAG_structure_type",
        @["DW_AT_name #Entity", "DW_AT_byte_size =" & $(4 * entityMembers.len)])
      for i, name in entityMembers:
        entries.add intMember(0xa0 + 0x8 * i, name, 4 * i, depth = 3)
      entries.add (0xc8, 3, "", newSeq[string]())
      entries.add (0xc9, 2, "", newSeq[string]())
      render(unit("L:c++", entries), dfLlvm)
    let measured = measureDumps(layout(["a", "b"], ["hp"]),
      layout(["pad", "a", "b"], ["hp", "mana"]))
    # `ui::Node` is unchanged; `MyApp::Entity` is reported under the name a
    # program registers it as managed by.
    check measured.changedTypes == @[
      HcrTypeLayoutChange(typeName: "MyApp::Entity", oldSize: 4, newSize: 8),
      HcrTypeLayoutChange(typeName: "net::Node", oldSize: 8, newSize: 12)]

  test "a C++ class the patch object only declares is refused":
    # g++ describes a dynamic class only where its vtable is emitted: with
    # the key function defined elsewhere, `Widget` is declared and nothing
    # more, in both objects, however its fields changed.
    let dump = render(unit("L:c++", @[intType(0x200),
      (0x100, 1, "DW_TAG_structure_type",
       @["DW_AT_name #Widget", "DW_AT_declaration !"])] &
      getB(0x300, 0x100, "Widget")), dfLlvm)
    let message = refusalOf(dump, dump)
    check message.contains("the patched code uses Widget, which the patch " &
      "object")
    check message.contains("only declares")
    check message.contains("-femit-class-debug-always")

  test "a C struct the patched code only points to is not refused":
    # In C a declaration-only struct is incomplete in that translation unit:
    # its code cannot depend on the layout.
    let dump = render(unit("L:c", @[intType(0x200),
      (0x100, 1, "DW_TAG_structure_type",
       @["DW_AT_name #Opaque", "DW_AT_declaration !"])] &
      getB(0x300, 0x100, "Opaque")), dfGnu)
    check measureDumps(dump, dump).changedTypes.len == 0

  test "an object built with -g1 describes no types and is refused":
    let g1 = render(@[(0xc, 0, "DW_TAG_compile_unit",
        @["DW_AT_language L:c", "DW_AT_name #patchable.c"]),
      (0x33, 1, "DW_TAG_subprogram",
        @["DW_AT_external !", "DW_AT_name #get_b",
          "DW_AT_low_pc 0x0000000000000000"])], dfLlvm)
    let message = refusalOf(g1, g1)
    check message.contains("describes no types")

  test "a split-DWARF object is refused, whichever dumper reads it":
    # DWARF 4, GNU: objdump follows the skeleton to the .dwo, which in the
    # watch's shape the rebuild has overwritten, and reads the NEW layout on
    # both sides.
    let dwo = "\nx.o: Found separate debug object file: /w/p.dwo\n\n" &
      "Contents of the .debug_info.dwo section (loaded from /w/p.dwo):\n"
    var skeleton4 = render(@[(0xb, 0, "DW_TAG_compile_unit",
        @["DW_AT_GNU_dwo_name #p.dwo", "DW_AT_comp_dir #/w"])], dfGnu)
    let types = render(unit("L:c", structS(["pad", "a", "b"]) &
      @[intType(0x200)]), dfGnu)
    let message4 = refusalOf(skeleton4 & dwo & types, skeleton4 & dwo & types)
    check message4.contains("a split-DWARF unit")
    # DWARF 5, LLVM: a skeleton unit and nothing else.
    let skeleton5 = "x.o:\tfile format elf64-x86-64\n\n.debug_info " &
      "contents:\n0x00000000: Compile Unit: length = 0x00000031, format = " &
      "DWARF32, version = 0x0005, unit_type = DW_UT_skeleton, abbr_offset " &
      "= 0x0000, addr_size = 0x08, DWO_id = 0x02cd9b157019a35c (next unit " &
      "at 0x00000035)\n\n0x00000014: DW_TAG_skeleton_unit\n" &
      "              DW_AT_dwo_name\t(\"p.dwo\")\n\n"
    let message5 = refusalOf(skeleton5, skeleton5)
    check message5.contains("a split-DWARF unit")

  test "types in type units are refused":
    # -fdebug-types-section -gdwarf-4: `llvm-dwarfdump --debug-info` does not
    # print .debug_types, and the unit refers to S by signature only.
    let dump = render(unit("L:c++", @[intType(0x200),
      (0x6d, 1, "DW_TAG_pointer_type",
       @["DW_AT_byte_size =8", "DW_AT_type (0xda8883b125a45196)"])]), dfLlvm)
    let message = refusalOf(dump, dump)
    check message.contains("reference(s) to DIEs the dump does not contain")

  test "a type only the patch object describes is refused":
    # The baseline does not describe S at all (its code did not use it); the
    # running program may still hold S laid out by a header that has since
    # changed, and there is nothing to compare the patch's layout with.
    let before = render(unit("L:c", @[intType(0x200)] &
      getB(0x300, 0x200, "int")), dfLlvm)
    let after = render(unit("L:c", structS(["pad", "a", "b"]) &
      @[intType(0x200)] & getB(0x300, 0x100, "S")), dfLlvm)
    let message = refusalOf(before, after)
    check message.contains("describes S, which the baseline object")

  test "alignment, base classes and nested anonymous members are compared":
    proc aligned(alignment: int): string =
      render(unit("L:c", @[intType(0x200),
        (0x100, 1, "DW_TAG_structure_type",
         @["DW_AT_name #S", "DW_AT_byte_size =16",
           "DW_AT_alignment =" & $alignment]),
        intMember(0x110, "a", 0), (0x120, 2, "", newSeq[string]())]), dfLlvm)
    check measureDumps(aligned(4), aligned(16)).changedTypes ==
      @[HcrTypeLayoutChange(typeName: "S", oldSize: 16, newSize: 16)]
    proc derived(firstBase, secondBase: string): string =
      render(unit("L:c++", @[intType(0x200),
        (0x100, 1, "DW_TAG_structure_type",
         @["DW_AT_name #A", "DW_AT_byte_size =4"]),
        intMember(0x108, "a", 0), (0x10f, 2, "", newSeq[string]()),
        (0x110, 1, "DW_TAG_structure_type",
         @["DW_AT_name #B", "DW_AT_byte_size =4"]),
        intMember(0x118, "b", 0), (0x11f, 2, "", newSeq[string]()),
        (0x120, 1, "DW_TAG_structure_type",
         @["DW_AT_name #D", "DW_AT_byte_size =8"]),
        (0x128, 2, "DW_TAG_inheritance",
         @["DW_AT_type " & firstBase, "DW_AT_data_member_location =0"]),
        (0x130, 2, "DW_TAG_inheritance",
         @["DW_AT_type " & secondBase, "DW_AT_data_member_location =4"]),
        (0x138, 2, "", newSeq[string]())]), dfGnu)
    # `struct D : A, B` becomes `struct D : B, A`: same size, same members.
    check measureDumps(derived("@0x100|A", "@0x110|B"),
      derived("@0x110|B", "@0x100|A")).changedTypes ==
      @[HcrTypeLayoutChange(typeName: "D", oldSize: 8, newSize: 8)]
    proc nested(first, second: string): string =
      render(unit("L:c", @[intType(0x200),
        (0x100, 1, "DW_TAG_structure_type",
         @["DW_AT_name #S", "DW_AT_byte_size =8"]),
        (0x108, 2, "DW_TAG_member",
         @["DW_AT_name #in", "DW_AT_type @0x120|structure ",
           "DW_AT_data_member_location =0"]),
        (0x110, 2, "", newSeq[string]()),
        (0x120, 1, "DW_TAG_structure_type", @["DW_AT_byte_size =8"]),
        intMember(0x128, first, 0), intMember(0x130, second, 4),
        (0x138, 2, "", newSeq[string]())]), dfLlvm)
    # Inside an anonymous struct only its holder is measured.
    check measureDumps(nested("x", "y"), nested("y", "x")).changedTypes ==
      @[HcrTypeLayoutChange(typeName: "S", oldSize: 8, newSize: 8)]
