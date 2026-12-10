## The type baseline `repro watch --hcr` keeps for a patchable object, and the
## bounds a DWARF dump of a layout measurement runs within.
##
## A watch session compares each patch with the type layouts the running
## program holds. Those are the layouts of the object it was built from only
## until a patch is applied: a patch that changes a managed type is accepted,
## the program migrates its instances, and from then on it holds the patch
## object's layouts. Compared with the build-time object instead, every later
## patch reports the same change again with the old size, and the program's
## reload callbacks migrate instances that were already migrated.
##
## The parser and the comparator are the real ones; the baseline tests answer
## the dumper's run from a stub on a private search path. The bounds tests run
## real processes: shell scripts standing in for a dumper that never finishes
## and one that never stops printing.

import std/[os, strutils, tempfiles, times, unittest]
import repro_hcr_agent/protocol
import repro_hcr_linkgraph/type_layout
import repro_cli_support/hcr_type_layout

proc llvmDump(sMembers: openArray[string]): string =
  ## `llvm-dwarfdump --debug-info` of a C object whose `struct S` holds the
  ## `int` members `sMembers`, back to back.
  result = "x.o:\tfile format elf64-x86-64\n\n.debug_info contents:\n" &
    "0x00000000: Compile Unit: length = 0x00000200, format = DWARF32, " &
    "version = 0x0005, unit_type = DW_UT_compile, abbr_offset = 0x0000, " &
    "addr_size = 0x08 (next unit at 0x00000204)\n\n" &
    "0x0000000c: DW_TAG_compile_unit\n" &
    "              DW_AT_language\t(DW_LANG_C11)\n\n" &
    "0x00000020:   DW_TAG_structure_type\n" &
    "                DW_AT_name\t(\"S\")\n" &
    "                DW_AT_byte_size\t(0x" &
      toHex(4 * sMembers.len, 2).toLowerAscii() & ")\n\n"
  for index, member in sMembers:
    result.add "0x" & toHex(0x30 + 0x10 * index, 8).toLowerAscii() &
      ":     DW_TAG_member\n" &
      "                  DW_AT_name\t(\"" & member & "\")\n" &
      "                  DW_AT_type\t(0x00000100 \"int\")\n" &
      "                  DW_AT_data_member_location\t(0x" &
        toHex(4 * index, 2).toLowerAscii() & ")\n\n"
  result.add "0x000000f0:     NULL\n\n" &
    "0x00000100:   DW_TAG_base_type\n" &
    "                DW_AT_byte_size\t(0x04)\n" &
    "                DW_AT_name\t(\"int\")\n\n" &
    "0x00000107:   NULL\n"

type Objects = object
  root: string
  toolDir: string
  generation0, patch1, patch2: string

proc newObjects(): Objects =
  result.root = createTempDir("hcr-type-baseline-", "")
  result.toolDir = result.root / "bin"
  createDir(result.toolDir)
  writeFile(result.toolDir / "llvm-dwarfdump", "")
  result.generation0 = result.root / "generation0.o"
  result.patch1 = result.root / "patch-generation1.o"
  result.patch2 = result.root / "patch-generation2.o"
  for path in [result.generation0, result.patch1, result.patch2]:
    writeFile(path, "")

suite "hcr type baseline":
  test "an applied patch's layouts are the baseline the next patch is compared with":
    let objects = newObjects()
    defer: removeDir(objects.root)
    var dumped: seq[string] = @[]
    let o = objects
    let host = newDwarfToolHost(
      proc (executablePath: string; args: seq[string]):
          tuple[output: string, exitCode: int] {.closure.} =
        dumped.add args[^1].extractFilename
        if args[^1] == o.generation0: (llvmDump(["a", "b"]), 0)
        else: (llvmDump(["a", "b", "c"]), 0),
      [objects.toolDir])
    var baseline = initHcrTypeBaseline(objects.generation0)
    # Patch 1 grows S (a managed type, say); the agent applies it.
    let first = measureHcrTypeLayoutChanges(baseline, objects.patch1, host)
    check first.changedTypes ==
      @[HcrTypeLayoutChange(typeName: "S", oldSize: 8, newSize: 12)]
    check first.baselineObject == objects.generation0
    adoptHcrTypeBaseline(baseline, first)
    check baseline.objectPath == objects.patch1
    # Patch 2 changes a function body only. S is as patch 1 left it.
    let second = measureHcrTypeLayoutChanges(baseline, objects.patch2, host)
    check second.changedTypes.len == 0
    check second.reasons.len == 0
    check second.baselineObject == objects.patch1
    # Each object is dumped once: the baseline is kept, not dumped again.
    check dumped == @["generation0.o", "patch-generation1.o",
      "patch-generation2.o"]

  test "a patch that is not applied leaves the baseline where it was":
    let objects = newObjects()
    defer: removeDir(objects.root)
    var dumped: seq[string] = @[]
    let o = objects
    let host = newDwarfToolHost(
      proc (executablePath: string; args: seq[string]):
          tuple[output: string, exitCode: int] {.closure.} =
        dumped.add args[^1].extractFilename
        if args[^1] == o.generation0: (llvmDump(["a", "b"]), 0)
        else: (llvmDump(["pad", "a", "b"]), 0),
      [objects.toolDir])
    var baseline = initHcrTypeBaseline(objects.generation0)
    let first = measureHcrTypeLayoutChanges(baseline, objects.patch1, host)
    check first.changedTypes ==
      @[HcrTypeLayoutChange(typeName: "S", oldSize: 8, newSize: 12)]
    # Refused: the program still holds S as it was built.
    let second = measureHcrTypeLayoutChanges(baseline, objects.patch2, host)
    check second.changedTypes ==
      @[HcrTypeLayoutChange(typeName: "S", oldSize: 8, newSize: 12)]
    check second.baselineObject == objects.generation0
    check dumped == @["generation0.o", "patch-generation1.o",
      "patch-generation2.o"]

suite "hcr dwarf dump bounds":
  # The bounded runner polls the dumper's pipe with poll(2); elsewhere the
  # dump runs unbounded, and these cases are not compiled.
  when defined(posix):
    proc stubDumper(dir, body: string) =
      ## An `llvm-dwarfdump` that is a shell script running `body`.
      createDir(dir)
      let path = dir / "llvm-dwarfdump"
      writeFile(path, "#!/bin/sh\n" & body & "\n")
      setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})

    proc refusal(objects: Objects; host: DwarfToolHost): string =
      try:
        discard measureHcrTypeLayoutChanges(objects.generation0,
          objects.patch1, host)
      except HcrTypeLayoutUnmeasured as e:
        result = e.msg

    test "a dump that runs past the time bound is stopped and the patch refused":
      let objects = newObjects()
      defer: removeDir(objects.root)
      let dir = objects.root / "slow"
      stubDumper(dir, "exec sleep 30")
      let started = epochTime()
      let message = refusal(objects,
        hcrDwarfToolHost(@[dir], timeoutMs = 500))
      check message.contains("did not finish within 500 ms")
      check message.contains("the patch is not sent")
      # Stopped at the bound, not when the dumper gave up.
      check epochTime() - started < 15.0

    test "a dump that prints past the output bound is stopped and the patch refused":
      let objects = newObjects()
      defer: removeDir(objects.root)
      let dir = objects.root / "loud"
      stubDumper(dir, "exec head -c 1048576 /dev/zero")
      let message = refusal(objects,
        hcrDwarfToolHost(@[dir], maxOutputBytes = 4096))
      check message.contains("printed more than 4096 bytes")
      check message.contains("the patch is not sent")

    test "a dump within the bounds is read in full":
      let objects = newObjects()
      defer: removeDir(objects.root)
      writeFile(objects.generation0 & ".dump", llvmDump(["a", "b"]))
      writeFile(objects.patch1 & ".dump", llvmDump(["pad", "a", "b"]))
      let dir = objects.root / "fixture"
      # `--debug-info OBJECT`: print the dump stored beside the object.
      stubDumper(dir, "exec cat \"$2.dump\"")
      let measured = measureHcrTypeLayoutChanges(objects.generation0,
        objects.patch1, hcrDwarfToolHost(@[dir], timeoutMs = 30_000,
          maxOutputBytes = 1 shl 20))
      check measured.changedTypes ==
        @[HcrTypeLayoutChange(typeName: "S", oldSize: 8, newSize: 12)]
