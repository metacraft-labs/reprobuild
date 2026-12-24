## The section-role classifier of `repro graph --view=sections` (T2 of
## `Build-Layout-Analysis-And-Search.md`), shared with the
## `ext_repro_action` v2 section bytes.
##
## Every section of an ELF, Mach-O or COFF/PE file is given one of five
## roles, derived only from the section's own name and flags so the split is
## comparable across the three formats:
##
## - `code`: executable (`SHF_EXECINSTR`, `S_ATTR_*_INSTRUCTIONS`,
##   `IMAGE_SCN_CNT_CODE`/`MEM_EXECUTE`);
## - `debug`: debug information (`.debug_*`, `.zdebug_*`, the Mach-O
##   `__DWARF` segment or `S_ATTR_DEBUG`, COFF `.debug$S`/`$T`/`$P` and DWARF
##   in COFF);
## - `data`: loaded and writable, or zero-filled (`.data`, `.bss`,
##   `__DATA*`, `IMAGE_SCN_MEM_WRITE`, uninitialized data);
## - `rodata`: loaded and read-only (`.rodata`, `.eh_frame`, `.note.*`,
##   `__TEXT` non-code, `.rdata`, `.pdata`, `.xdata`);
## - `other`: everything not loaded at run time and not debug information:
##   symbol and string tables, relocation sections, `.comment`, `.drectve`,
##   `.llvm_addrsig`.
##
## A relocation section is `other` even when it relocates debug information
## (`.rela.debug_info`): the role describes the section's own bytes, so a
## count of `.debug_*` sections by name (`size -A`) is the independent check
## for `debug`.

import std/strutils

type
  SectionRole* = enum
    srCode = "code"
    srReadOnlyData = "rodata"
    srData = "data"
    srDebug = "debug"
    srOther = "other"

const
  ElfShtNobits = 8'u32
  ElfShfWrite = 0x1'u64
  ElfShfAlloc = 0x2'u64
  ElfShfExecinstr = 0x4'u64

  MachOSectionTypeMask = 0xff'u32
  MachOZerofill = 0x1'u32
  MachOGbZerofill = 0xc'u32
  MachOThreadLocalZerofill = 0x12'u32
  MachOAttrPureInstructions = 0x8000_0000'u32
  MachOAttrSomeInstructions = 0x0000_0400'u32
  MachOAttrDebug = 0x0200_0000'u32

  CoffCntCode = 0x0000_0020'u32
  CoffCntInitializedData = 0x0000_0040'u32
  CoffCntUninitializedData = 0x0000_0080'u32
  CoffMemExecute = 0x2000_0000'u32
  CoffMemWrite = 0x8000_0000'u32

proc isDebugName(name: string): bool =
  name.startsWith(".debug") or name.startsWith(".zdebug")

proc elfSectionRole*(name: string; shType: uint32; shFlags: uint64): SectionRole =
  if isDebugName(name):
    return srDebug
  if (shFlags and ElfShfAlloc) == 0'u64:
    return srOther
  if (shFlags and ElfShfExecinstr) != 0'u64:
    return srCode
  if shType == ElfShtNobits or (shFlags and ElfShfWrite) != 0'u64:
    return srData
  srReadOnlyData

proc machoSectionIsZerofill*(flags: uint32): bool =
  let t = flags and MachOSectionTypeMask
  t == MachOZerofill or t == MachOGbZerofill or t == MachOThreadLocalZerofill

proc machoSectionRole*(segname, sectname: string; flags: uint32): SectionRole =
  # `__LD,__compact_unwind` carries S_ATTR_DEBUG so the linker strips it,
  # but it is unwind input, not debug information.
  if segname == "__LD":
    return srOther
  if segname == "__DWARF" or (flags and MachOAttrDebug) != 0'u32:
    return srDebug
  if (flags and (MachOAttrPureInstructions or MachOAttrSomeInstructions)) != 0'u32:
    return srCode
  if machoSectionIsZerofill(flags):
    return srData
  if segname == "__TEXT":
    return srReadOnlyData
  if segname.startsWith("__DATA"):
    return srData
  srOther

proc coffSectionRole*(name: string; characteristics: uint32): SectionRole =
  if isDebugName(name):
    return srDebug
  if (characteristics and (CoffCntCode or CoffMemExecute)) != 0'u32:
    return srCode
  if (characteristics and CoffCntUninitializedData) != 0'u32:
    return srData
  if (characteristics and CoffCntInitializedData) != 0'u32:
    if (characteristics and CoffMemWrite) != 0'u32:
      return srData
    return srReadOnlyData
  srOther

proc parseSectionRole*(text: string): SectionRole =
  for role in SectionRole:
    if $role == text:
      return role
  raise newException(ValueError, "unknown section role: " & text)
