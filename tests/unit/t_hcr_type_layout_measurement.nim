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

  test "a declared change is kept and a measured one is added":
    let declared = [
      HcrTypeLayoutChange(typeName: "Probe", oldSize: 24, newSize: 40)]
    let measured = [
      HcrTypeLayoutChange(typeName: "S", oldSize: 8, newSize: 12),
      HcrTypeLayoutChange(typeName: "Probe", oldSize: 1, newSize: 2)]
    check mergeHcrTypeLayoutChanges(declared, measured) == @[
      HcrTypeLayoutChange(typeName: "Probe", oldSize: 24, newSize: 40),
      HcrTypeLayoutChange(typeName: "S", oldSize: 8, newSize: 12)]
    check mergeHcrTypeLayoutChanges([], measured) == @measured
    check mergeHcrTypeLayoutChanges(declared, []) == @declared
