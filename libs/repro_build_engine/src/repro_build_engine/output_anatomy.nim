## What an action produced, as ``ext_repro_action`` version 2 records it:
## the output's ROLE and its bytes by SECTION ROLE.
##
## Normative specification: ``Build-Layout-Analysis-And-Search.md`` § T2 and
## § Telemetry changes; ``RunQuota-Observation-Store.md`` § Reprobuild action
## extension.
##
## THE ROLE is read from the file's own header, not from its name: an
## archive's ``!<arch>`` magic; an ELF ``e_type`` (``ET_REL`` an object,
## ``ET_EXEC`` an executable, ``ET_DYN`` a shared library when it is named
## like one and an executable otherwise, since a position-independent
## executable is ``ET_DYN`` too); a Mach-O ``filetype`` (``MH_OBJECT``,
## ``MH_EXECUTE``, ``MH_DYLIB``/``MH_BUNDLE``); a COFF object's machine
## field; a PE image's ``MZ`` (a ``.dll`` is shared). Anything else is
## ``other``. ``test-binary`` is the spec's role for an executable built as
## a test; no action says so today, so it is not assigned here.
##
## THE BYTES come from the section classifier shared with the T2 view
## (``repro_hcr_linkgraph/section_roles``, through
## ``binary.readSectionTable``):
## code, read-only data plus data, and debug, each the sum of the on-disk
## size of the sections of that role (a ``.bss`` occupies none). An output
## the classifier cannot read has no bytes (``known`` false), which the row
## writes as NULL; zero debug bytes is a measurement and is written as 0.
##
## ONLY THE SECTION TABLE IS READ. This runs once per executed action during
## the build, on outputs that may be gigabyte debug executables, and the
## bytes by role need nothing but the section headers: ``readSectionTable``
## reads the file header, the section (or load command) table and the
## section names by positional reads, capped at
## ``MaxSectionTableReadBytes``. It never reads section contents, symbols or
## relocations, so its cost does not grow with the output's size. An output
## whose tables exceed the cap has no bytes (NULL).
##
## BEST EFFORT: this reads an output after its action settled, and nothing
## here may fail a build. Any error is "not classifiable" -- including a
## ``Defect``: the readers are written to raise only ``ValueError`` on a
## malformed file, and this guard keeps a reader bug from ever aborting the
## build whose output it describes.

import std/[os, strutils]

import repro_hcr_linkgraph/binary
import repro_hcr_linkgraph/section_roles

import ./action_extension

type
  OutputAnatomy* = object
    role*: string
      ## One of ``OutputRoles``.
    bytes*: SectionBytes

proc readPrefix(path: string; count: int): string =
  try:
    var file: File
    if not open(file, path, fmRead):
      return ""
    defer: close(file)
    result = newString(count)
    let got = readBuffer(file, addr result[0], count)
    result.setLen(max(0, got))
  except CatchableError:
    result = ""

proc u16le(data: string; at: int): int =
  if at + 2 > data.len: return -1
  ord(data[at]) or (ord(data[at + 1]) shl 8)

proc u32le(data: string; at: int): int64 =
  if at + 4 > data.len: return -1
  var value = 0'i64
  for i in 0 ..< 4:
    value = value or (int64(ord(data[at + i])) shl (8 * i))
  value

proc looksShared(path: string): bool =
  let name = path.extractFilename.toLowerAscii
  name.endsWith(".so") or ".so." in name or name.endsWith(".dylib") or
    name.endsWith(".dll")

proc outputRoleOf*(path: string): string =
  ## The role of the file at ``path`` from its header; ``other`` when it is
  ## none of the kinds above or cannot be read.
  let head = readPrefix(path, 64)
  if head.len < 4:
    return "other"
  if head.startsWith("!<arch>\n"):
    return "archive"
  if head.startsWith("\x7fELF"):
    # e_type at 16, in the file's byte order (EI_DATA at 5: 1 little, 2 big).
    if head.len < 18: return "other"
    let eType =
      if ord(head[5]) == 2: (ord(head[16]) shl 8) or ord(head[17])
      else: ord(head[16]) or (ord(head[17]) shl 8)
    case eType
    of 1: return "object"
    of 2: return "executable"
    of 3: return (if looksShared(path): "shared" else: "executable")
    else: return "other"
  let magic = u32le(head, 0)
  if magic in [0xfeedface'i64, 0xfeedfacf'i64]:
    case u32le(head, 12)
    of 1: return "object"
    of 2: return "executable"
    of 6, 8: return "shared"
    else: return "other"
  if head.startsWith("MZ"):
    return (if looksShared(path): "shared" else: "executable")
  # A COFF object starts with its machine: AMD64, ARM64, i386.
  if u16le(head, 0) in [0x8664, 0xaa64, 0x14c]:
    return "object"
  "other"

proc sectionBytesOf*(path: string): SectionBytes =
  ## The bytes of the file at ``path`` by section role; ``known`` false when
  ## the classifier cannot read it (it raises on a malformed file and on a
  ## container it does not read, such as a 32-bit ELF or a fat Mach-O).
  try:
    let sections = readSectionTable(path)
    result.known = true
    for section in sections:
      case section.role
      of srCode: result.code += int64(section.fileSize)
      of srReadOnlyData, srData: result.data += int64(section.fileSize)
      of srDebug: result.debug += int64(section.fileSize)
      of srOther: discard
  except CatchableError, Defect:
    result = SectionBytes()

proc outputAnatomy*(path: string): OutputAnatomy =
  ## The role and section bytes of one output. An archive is a container of
  ## objects, not one image: its bytes are left unknown (T3's archive
  ## reader attributes its members).
  try:
    result.role = outputRoleOf(path)
    if result.role in ["object", "executable", "shared"]:
      result.bytes = sectionBytesOf(path)
  except CatchableError, Defect:
    result = OutputAnatomy(role: "other")
