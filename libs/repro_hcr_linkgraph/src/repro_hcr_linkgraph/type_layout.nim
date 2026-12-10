# type_layout.nim
#
# Pre-Flight Binary AST Type Layout Validation for Reprobuild HCR (HAX-M1)
#
# Design doc: reprobuild-specs/HCR/Patch-Loading-Lifecycle.md §3
#             reprobuild-specs/HCR/Binary-Diffing-And-Symbol-Resolution.md §4
# Related milestones:
# - reprobuild-specs/HCR-Advanced-Lifecycle-And-Tooling.milestones.org (HAX-M1)

import std/[algorithm, os, strutils, sequtils, tables, sets]

type
  CompositeTypeKind* = enum
    ctkStruct
    ctkUnion
    ctkClass

  TypeMemberFact* = object
    name*: string
    typeName*: string
    offsetBytes*: int64
    bitSize*: int64
    bitOffset*: int64

  CompositeTypeLayout* = object
    name*: string
    kind*: CompositeTypeKind
    byteSize*: int64
    alignment*: int64
    members*: seq[TypeMemberFact]
    isExported*: bool

  TypeMutationKind* = enum
    tmkCompatibleUnchanged
    tmkCompatibleInternal
    tmkIncompatibleSize
    tmkIncompatibleMemberOffset
    tmkIncompatibleMemberType
    tmkIncompatibleFieldOrder
    tmkIncompatibleMemberAdded
    tmkIncompatibleMemberRemoved
    tmkIncompatibleAlignment

  TypeDiffFact* = object
    structName*: string
    mutationKind*: TypeMutationKind
    memberName*: string
    expectedOffset*: int64
    observedOffset*: int64
    expectedSize*: int64
    observedSize*: int64
    isRefusal*: bool
    reason*: string

  DwarfToolProbe* = object
    ## One CONFIGURED probe of the DWARF-dumper plan, together with what the
    ## resolution actually observed for it. Every configured candidate gets a
    ## row — including the ones the search path did not carry (``resolvedPath``
    ## empty, ``attempted`` false) — because "the tool was not installed here"
    ## is exactly the fact that makes two hosts disagree.
    binName*: string
    args*: seq[string]
    resolvedPath*: string
      ## Absolute path the search-path walk produced, or ``""`` when no
      ## directory on the search path carried this candidate.
    attempted*: bool
      ## True when the probe was actually executed.
    exitCode*: int
      ## Meaningful only when ``attempted``; ``-1`` when the run itself raised.
    outputBytes*: int
      ## Size of the captured stdout. Zero output is a rejection even at
      ## exit code 0, which is the existing loop's behaviour.
    accepted*: bool
      ## True for the single probe whose output was used.
    diagnostic*: string
      ## Non-empty when the probe was executed and rejected.

  DwarfToolResolution* = object
    ## Package-Model class 2 (PATH-only executable) resolution record.
    ##
    ## The spec's class-2 tier is the weakest one reprobuild admits, and it
    ## still demands that "the resulting action identity records the search
    ## path, the resolved executable path, and configured probes". This object
    ## IS that record. It is returned from every entry point that resolves a
    ## DWARF dumper, so the resolution cannot be performed and discarded —
    ## which is what ``docs/ambient-execution-linter.md`` calls "not class 2;
    ## it is unclassified".
    ##
    ## The four configured candidates (``dwarfdump`` / ``llvm-dwarfdump`` /
    ## ``objdump`` / ``readelf``) do NOT emit the same DWARF text, so which one
    ## the host happened to carry changes the extracted layouts. Whoever owns
    ## the action identity for a type-layout validation MUST fold
    ## ``dwarfToolIdentity`` into it; otherwise two hosts produce different
    ## layout facts under one cache key.
    searchPath*: seq[string]
      ## The directories the resolver walked, in order.
    probes*: seq[DwarfToolProbe]
      ## Every configured probe, in the configured order.
    toolName*: string
      ## Candidate whose output was used; ``""`` when none succeeded.
    resolvedExecutablePath*: string
      ## The winning candidate's resolved executable path.
    argv*: seq[string]
      ## The argv actually handed to the runner (``argv[0]`` is the resolved
      ## executable path, not the bare candidate name).

  DwarfDumpRunner* = proc (executablePath: string; args: seq[string]):
      tuple[output: string, exitCode: int] {.closure.}
    ## The execution half of the class-2 seam.
    ##
    ## This library parses object files; it does not own an action identity and
    ## it is not allowed to spawn processes (see
    ## ``scripts/check_ambient_execution.sh`` and
    ## ``reprobuild-specs/Package-Model.md`` §"Executables, Libraries, And
    ## Package Collections"). The identity owner supplies the runner — a build
    ## edge passes one that spawns under the monitor with the tool bound
    ## through ``BuildAction.toolIdentityRefs``; the HAX-M1 gate passes one
    ## backed by ``std/osproc``.

  DwarfToolHost* = object
    ## The injected resolution+execution environment: the search path the
    ## candidates are resolved against, and the runner that executes the
    ## winner. Construct with ``newDwarfToolHost``.
    searchPath*: seq[string]
    run*: DwarfDumpRunner

  TypeLayoutExtraction* = object
    ## Extraction result. The resolution travels WITH the layouts by
    ## construction: there is no entry point that returns layouts alone, so a
    ## caller cannot end up holding type facts whose provenance it never saw.
    layouts*: seq[CompositeTypeLayout]
    resolution*: DwarfToolResolution

  TypeLayoutValidationResult* = object
    isCompatible*: bool
    refusalReason*: string
    diffs*: seq[TypeDiffFact]
    toolResolutions*: seq[DwarfToolResolution]
      ## One per object file compared (baseline first, then candidate). Empty
      ## for ``diffTypeLayouts``, which is pure and resolves nothing.
    toolIdentity*: string
      ## Concatenation of ``dwarfToolIdentity`` over ``toolResolutions``. Fold
      ## this into the action identity of whatever schedules the validation.

# ---------------------------------------------------------------------------
# The DWARF model: one object's DIE tree, as a DWARF dumper printed it.
#
# Two text formats reach this parser. The LLVM one (`llvm-dwarfdump`, and
# `dwarfdump` on macOS, which is the same program) starts a DIE with
# `0x0000004f:   DW_TAG_base_type` and nests by indentation; the GNU one
# (`objdump --dwarf=info`, `readelf --debug-dump=info`) starts it with
# `<1><4f>: Abbrev Number: 4 (DW_TAG_base_type)` and nests by the level in the
# first brackets. They also spell attribute values differently: a reference is
# `(0x0000004f "int")` in one and `<0x4f>` in the other. Nothing below reads a
# name a dumper attached to a reference; types are named from the DIE tree
# itself (`typeText`), so both formats give the same layouts.
# ---------------------------------------------------------------------------

type
  DwarfTag* = enum
    ## The DIE tags layout extraction reads; every other tag is `dtOther`.
    dtOther, dtCompileUnit, dtPartialUnit, dtSkeletonUnit, dtTypeUnit,
    dtBaseType, dtUnspecifiedType, dtStructure, dtClass, dtUnion,
    dtEnumeration, dtTypedef, dtPointer, dtReference, dtRvalueReference,
    dtPtrToMember, dtConst, dtVolatile, dtRestrict, dtAtomic, dtArray,
    dtSubrange, dtSubroutineType, dtMember, dtInheritance, dtNamespace,
    dtSubprogram, dtFormalParameter, dtVariable, dtLexicalBlock,
    dtInlinedSubroutine

  DwarfAttr* = enum
    ## The attributes layout extraction reads; the model keeps no others.
    daName, daLinkageName, daType, daByteSize, daDeclaration,
    daSpecification, daAbstractOrigin, daDataMemberLocation,
    daDataBitOffset, daBitOffset, daBitSize, daAlignment, daUpperBound,
    daCount, daLowPc, daRanges, daLanguage, daProducer, daDwoName,
    daSignature, daVirtuality

  DwarfDie* = object
    offset*: int64
    tag*: DwarfTag
    depth*: int
    parent*: int
      ## Index into `DwarfModel.dies`; -1 for a unit.
    children*: seq[int]
    attrs*: seq[tuple[attr: DwarfAttr, value: string]]
      ## Each value as the dumper printed it, after the attribute's name.

  DwarfModel* = ref object
    dies*: seq[DwarfDie]
    byOffset*: Table[int64, int]
    unitShapes*: seq[string]
      ## What the dump's unit and section headers say this parser cannot
      ## take layouts from: split units, whose types live in a `.dwo`
      ## file, and type units, whose types are reached by signature.
    qualified: seq[string]
    qualifiedDone: seq[bool]
    typedefNames: Table[int, int]
      ## Anonymous composite -> the typedef that names it.

const
  UnitTags = {dtCompileUnit, dtPartialUnit, dtSkeletonUnit, dtTypeUnit}
  CompositeTags = {dtStructure, dtClass, dtUnion}
  QualifierTags = {dtTypedef, dtConst, dtVolatile, dtRestrict, dtAtomic}
  IndirectionTags = {dtPointer, dtReference, dtRvalueReference, dtPtrToMember}
  TypeTags = {dtBaseType, dtUnspecifiedType, dtStructure, dtClass, dtUnion,
              dtEnumeration, dtTypedef, dtPointer, dtReference,
              dtRvalueReference, dtPtrToMember, dtConst, dtVolatile,
              dtRestrict, dtAtomic, dtArray, dtSubroutineType}

proc dwarfTagOf(name: string): DwarfTag =
  case name
  of "DW_TAG_compile_unit": dtCompileUnit
  of "DW_TAG_partial_unit": dtPartialUnit
  of "DW_TAG_skeleton_unit": dtSkeletonUnit
  of "DW_TAG_type_unit": dtTypeUnit
  of "DW_TAG_base_type": dtBaseType
  of "DW_TAG_unspecified_type": dtUnspecifiedType
  of "DW_TAG_structure_type": dtStructure
  of "DW_TAG_class_type": dtClass
  of "DW_TAG_union_type": dtUnion
  of "DW_TAG_enumeration_type": dtEnumeration
  of "DW_TAG_typedef": dtTypedef
  of "DW_TAG_pointer_type": dtPointer
  of "DW_TAG_reference_type": dtReference
  of "DW_TAG_rvalue_reference_type": dtRvalueReference
  of "DW_TAG_ptr_to_member_type": dtPtrToMember
  of "DW_TAG_const_type": dtConst
  of "DW_TAG_volatile_type": dtVolatile
  of "DW_TAG_restrict_type": dtRestrict
  of "DW_TAG_atomic_type": dtAtomic
  of "DW_TAG_array_type": dtArray
  of "DW_TAG_subrange_type": dtSubrange
  of "DW_TAG_subroutine_type": dtSubroutineType
  of "DW_TAG_member": dtMember
  of "DW_TAG_inheritance": dtInheritance
  of "DW_TAG_namespace": dtNamespace
  of "DW_TAG_subprogram": dtSubprogram
  of "DW_TAG_formal_parameter": dtFormalParameter
  of "DW_TAG_variable": dtVariable
  of "DW_TAG_lexical_block": dtLexicalBlock
  of "DW_TAG_inlined_subroutine": dtInlinedSubroutine
  else: dtOther

proc dwarfAttrOf(name: string; attr: var DwarfAttr): bool =
  case name
  of "DW_AT_name": attr = daName
  of "DW_AT_linkage_name", "DW_AT_MIPS_linkage_name": attr = daLinkageName
  of "DW_AT_type": attr = daType
  of "DW_AT_byte_size": attr = daByteSize
  of "DW_AT_declaration": attr = daDeclaration
  of "DW_AT_specification": attr = daSpecification
  of "DW_AT_abstract_origin": attr = daAbstractOrigin
  of "DW_AT_data_member_location": attr = daDataMemberLocation
  of "DW_AT_data_bit_offset": attr = daDataBitOffset
  of "DW_AT_bit_offset": attr = daBitOffset
  of "DW_AT_bit_size": attr = daBitSize
  of "DW_AT_alignment": attr = daAlignment
  of "DW_AT_upper_bound": attr = daUpperBound
  of "DW_AT_count": attr = daCount
  of "DW_AT_low_pc": attr = daLowPc
  of "DW_AT_ranges": attr = daRanges
  of "DW_AT_language": attr = daLanguage
  of "DW_AT_producer": attr = daProducer
  of "DW_AT_GNU_dwo_name", "DW_AT_dwo_name": attr = daDwoName
  of "DW_AT_signature": attr = daSignature
  of "DW_AT_virtuality": attr = daVirtuality
  else: return false
  true

proc parseHexDigits(s: string; first, last: int; value: var uint64): bool =
  ## `s[first .. last]` as hexadecimal digits, at most 16 of them.
  if last < first or last - first + 1 > 16:
    return false
  var v = 0'u64
  for i in first .. last:
    let c = s[i]
    let digit =
      case c
      of '0' .. '9': uint64(ord(c) - ord('0'))
      of 'a' .. 'f': uint64(ord(c) - ord('a') + 10)
      of 'A' .. 'F': uint64(ord(c) - ord('A') + 10)
      else: return false
    v = (v shl 4) or digit
  value = v
  true

proc stripWrapping(s: string): string =
  result = s.strip()
  if result.len >= 2 and result[0] == '(' and result[^1] == ')':
    result = result[1 .. ^2].strip()
  if result.len >= 2 and result[0] == '<' and result[^1] == '>':
    result = result[1 .. ^2].strip()

proc parseNumberToken(token: string; value: var int64): bool =
  ## A decimal number, or a `0x` hexadecimal one of up to 16 digits read as
  ## the two's-complement 64-bit value (so `0xffffffffffffffff` is -1).
  var t = token.strip()
  while t.len > 0 and t[^1] in {',', ')', ':', ';', '>'}:
    t.setLen(t.len - 1)
  while t.len > 0 and t[0] in {'(', '<'}:
    t = t[1 .. ^1]
  if t.len == 0:
    return false
  if t.len > 2 and t[0] == '0' and t[1] in {'x', 'X'}:
    var v: uint64
    if not parseHexDigits(t, 2, t.len - 1, v):
      return false
    value = cast[int64](v)
    return true
  if t[0] == '-' or t[0] in Digits:
    try:
      value = parseBiggestInt(t)
      return true
    except ValueError:
      return false
  false

proc parseDwarfInt(s: string): int64 =
  ## The constant an attribute value holds, 0 when it holds none: a bare or
  ## parenthesized number, or the operand of a `DW_OP_plus_uconst` /
  ## `DW_OP_constu` location expression in either dumper's spelling
  ## (`(DW_OP_plus_uconst 0x8)`, `2 byte block: 23 8 (DW_OP_plus_uconst: 8)`).
  for op in ["DW_OP_plus_uconst", "DW_OP_constu"]:
    let at = s.find(op)
    if at >= 0:
      let tokens = s[at + op.len .. ^1].strip(chars = {' ', '\t', ':'}).
        splitWhitespace()
      var v: int64
      if tokens.len > 0 and parseNumberToken(tokens[0], v):
        return v
      return 0
  let tokens = stripWrapping(s).splitWhitespace()
  var v: int64
  if tokens.len > 0 and parseNumberToken(tokens[0], v):
    return v
  0

const
  NoDieRef = -1'i64
  UnresolvableDieRef = -2'i64

proc parseDieRef(value: string): int64 =
  ## The section offset a reference attribute names: the LEADING
  ## hexadecimal token of the value, whatever the dumper printed after it.
  ## LLVM prints a typedef's target as `(0x0000002e "structure ")`, and the
  ## whole of that text is no number. A type-unit reference has no offset in
  ## this dump: GNU prints it `signature: 0x…`, LLVM as a bare 64-bit
  ## signature that resolves to no DIE.
  if "signature" in value:
    return UnresolvableDieRef
  let at = value.find("0x")
  if at < 0:
    return NoDieRef
  var stop = at + 2
  while stop < value.len and value[stop] in HexDigits:
    inc stop
  var v: uint64
  if not parseHexDigits(value, at + 2, stop - 1, v):
    return NoDieRef
  if v > uint64(high(int64)):
    return UnresolvableDieRef
  int64(v)

proc unquote(s: string): string =
  var clean = s.strip()
  # GNU dumpers prefix resolved strings with their storage/index annotation.
  # Strip that annotation, not colons that belong to a C++ qualified name.
  if clean.startsWith("(indexed string:") or
      clean.startsWith("(indirect string, offset:") or
      clean.startsWith("(indirect line string, offset:"):
    let annotationEnd = clean.find("):")
    if annotationEnd >= 0:
      clean = clean[annotationEnd + 2 .. ^1].strip()
  let q1 = clean.find('"')
  if q1 >= 0:
    let q2 = clean.find('"', q1 + 1)
    if q2 > q1:
      return clean[q1 + 1 ..< q2]
  if clean.startsWith("(") and clean.endsWith(")"):
    clean = clean[1 .. ^2].strip()
  return clean

proc attr*(die: DwarfDie; attr: DwarfAttr): string =
  ## The attribute's value as printed, or "".
  for entry in die.attrs:
    if entry.attr == attr:
      return entry.value
  ""

proc has*(die: DwarfDie; attr: DwarfAttr): bool =
  for entry in die.attrs:
    if entry.attr == attr:
      return true
  false

proc flag(die: DwarfDie; attr: DwarfAttr): bool =
  let v = stripWrapping(die.attr(attr)).toLowerAscii()
  v == "true" or v == "1" or v == "yes"

proc addDie(m: DwarfModel; offset: int64; tag: DwarfTag; depth: int;
            lastAtDepth: var seq[int]): int =
  result = m.dies.len
  var parent = -1
  if depth > 0 and depth - 1 < lastAtDepth.len:
    parent = lastAtDepth[depth - 1]
  m.dies.add DwarfDie(offset: offset, tag: tag, depth: depth, parent: parent)
  if parent >= 0:
    m.dies[parent].children.add result
  lastAtDepth.setLen(depth + 1)
  lastAtDepth[depth] = result
  m.byOffset[offset] = result

proc noteHeaderShape(m: DwarfModel; line: string) =
  ## Unit and section headers that announce a shape the layouts cannot be
  ## read from.
  if not (line.startsWith("Contents of") or "Unit:" in line or
          "Unit Type:" in line or "unit_type =" in line or
          "separate debug" in line):
    return
  var shape = ""
  if "DW_UT_skeleton" in line or "DW_UT_split_compile" in line or
      ".dwo" in line or "separate debug" in line:
    shape = "a split-DWARF unit (its types are described in a .dwo file)"
  elif "DW_UT_type" in line or "DW_UT_split_type" in line or
      "Type Unit:" in line or ".debug_types" in line:
    shape = "type units (-fdebug-types-section), reached by signature"
  if shape.len > 0 and shape notin m.unitShapes:
    m.unitShapes.add shape

proc parseDwarfModel*(dwarfOutput: string): DwarfModel =
  ## Parse a dumper's `.debug_info` listing into the DIE tree.
  result = DwarfModel()
  var lastAtDepth: seq[int] = @[]
  var current = -1
  var unitColumn = 0
  for line in dwarfOutput.splitLines():
    if line.len == 0:
      continue
    # LLVM: `0x00000033:   DW_TAG_structure_type`, `0x0000004e:     NULL`,
    # and unit headers `0x00000000: Compile Unit: length = …`.
    if line.startsWith("0x") or line.startsWith("0X"):
      let colon = line.find(':')
      var offset: uint64
      if colon > 2 and parseHexDigits(line, 2, colon - 1, offset):
        let tagAt = line.find("DW_TAG_", colon + 1)
        if tagAt >= 0:
          var stop = tagAt
          while stop < line.len and (line[stop].isAlphaNumeric or
                                     line[stop] == '_'):
            inc stop
          let tag = dwarfTagOf(line[tagAt ..< stop])
          var depth = 0
          if tag in UnitTags:
            unitColumn = tagAt
          else:
            depth = max(1, (tagAt - unitColumn) div 2)
          current = result.addDie(int64(offset), tag, depth, lastAtDepth)
        else:
          result.noteHeaderShape(line)
          current = -1
        continue
    # GNU: `<1><33>: Abbrev Number: 3 (DW_TAG_structure_type)`, and
    # `<2><4e>: Abbrev Number: 0` for the end of a sibling list.
    let trimmed = line.strip(trailing = false)
    if trimmed.len > 0 and trimmed[0] == '<':
      let close1 = trimmed.find('>')
      if close1 > 1 and close1 + 1 < trimmed.len and
          trimmed[close1 + 1] == '<':
        let close2 = trimmed.find('>', close1 + 2)
        var offset: uint64
        if close2 > close1 + 2 and close2 + 1 < trimmed.len and
            trimmed[close2 + 1] == ':' and
            parseHexDigits(trimmed, close1 + 2, close2 - 1, offset):
          var depth = -1
          try:
            depth = parseInt(trimmed[1 ..< close1])
          except ValueError:
            depth = -1
          if depth >= 0:
            let tagAt = trimmed.find("DW_TAG_", close2)
            if tagAt >= 0:
              var stop = tagAt
              while stop < trimmed.len and (trimmed[stop].isAlphaNumeric or
                                            trimmed[stop] == '_'):
                inc stop
              current = result.addDie(int64(offset),
                dwarfTagOf(trimmed[tagAt ..< stop]), depth, lastAtDepth)
            else:
              current = -1
            continue
    let attrAt = line.find("DW_AT_")
    if attrAt >= 0 and current >= 0:
      var stop = attrAt + "DW_AT_".len
      while stop < line.len and (line[stop].isAlphaNumeric or line[stop] == '_'):
        inc stop
      var attr: DwarfAttr
      if dwarfAttrOf(line[attrAt ..< stop], attr):
        var rest = line[stop .. ^1].strip()
        if rest.startsWith(":"):
          rest = rest[1 .. ^1].strip()
        result.dies[current].attrs.add((attr, rest))
      continue
    result.noteHeaderShape(line)

  result.qualified = newSeq[string](result.dies.len)
  result.qualifiedDone = newSeq[bool](result.dies.len)
  for i in 0 ..< result.dies.len:
    let die = result.dies[i]
    if die.tag != dtTypedef or not die.has(daName):
      continue
    let off = parseDieRef(die.attr(daType))
    let target = if off >= 0: result.byOffset.getOrDefault(off, -1) else: -1
    if target >= 0 and result.dies[target].tag in CompositeTags + {dtEnumeration} and
        not result.dies[target].has(daName) and
        not result.dies[target].has(daSpecification) and
        target notin result.typedefNames:
      result.typedefNames[target] = i

proc target*(m: DwarfModel; i: int; attr: DwarfAttr): int =
  ## The DIE a reference attribute of DIE `i` names; -1 when the attribute
  ## is absent or names no DIE in this dump.
  let die = m.dies[i]
  if not die.has(attr):
    return -1
  let off = parseDieRef(die.attr(attr))
  if off < 0:
    return -1
  m.byOffset.getOrDefault(off, -1)

proc hasUnits*(m: DwarfModel): bool =
  ## Whether the dump held any unit at all: an object built without debug
  ## information dumps as headers only, with exit status 0.
  for die in m.dies:
    if die.tag in UnitTags:
      return true
  false

proc describesTypes*(m: DwarfModel): bool =
  ## Whether the dump describes any type. An object built with `-g1` has
  ## units and functions and no types at all.
  for die in m.dies:
    if die.tag in TypeTags:
      return true
  false

proc unitOf*(m: DwarfModel; i: int): int =
  result = i
  while result >= 0 and m.dies[result].parent >= 0:
    result = m.dies[result].parent

proc ownName(m: DwarfModel; i: int; depth = 0): string =
  let die = m.dies[i]
  if die.has(daName):
    return unquote(die.attr(daName))
  if depth < 8:
    for attr in [daSpecification, daAbstractOrigin]:
      let t = m.target(i, attr)
      if t >= 0:
        return m.ownName(t, depth + 1)
  ""

proc qualifiedName*(m: DwarfModel; i: int): string =
  ## A type's or function's name with every enclosing namespace, class and
  ## function, `::`-separated as C++ spells it: `MyApp::Entity`,
  ## `(anonymous namespace)::Node`, `get_b::Local` for a type local to a
  ## function. A definition made out of line (`DW_AT_specification`) is named
  ## where its declaration is. An anonymous composite is named by the typedef
  ## that names it (`typedef struct {…} S;` is `S`), and is otherwise "".
  if i < 0 or i >= m.dies.len:
    return ""
  if m.qualifiedDone[i]:
    return m.qualified[i]
  m.qualifiedDone[i] = true   # a cycle reads "" instead of recursing
  let die = m.dies[i]
  for attr in [daSpecification, daAbstractOrigin]:
    let t = m.target(i, attr)
    if t >= 0:
      m.qualified[i] = m.qualifiedName(t)
      return m.qualified[i]
  if not die.has(daName):
    if i in m.typedefNames:
      m.qualified[i] = m.qualifiedName(m.typedefNames[i])
    return m.qualified[i]
  var parts = @[unquote(die.attr(daName))]
  var p = die.parent
  while p >= 0:
    let scope = m.dies[p]
    case scope.tag
    of dtNamespace:
      parts.add(if scope.has(daName): unquote(scope.attr(daName))
                else: "(anonymous namespace)")
    of dtStructure, dtClass, dtUnion, dtEnumeration, dtSubprogram:
      let outer = m.qualifiedName(p)
      parts.add(if outer.len > 0: outer else: "(anonymous)")
      break
    of UnitTags:
      break
    else:
      discard
    p = scope.parent
  parts.reverse()
  m.qualified[i] = parts.join("::")
  m.qualified[i]

proc kindWord(tag: DwarfTag): string =
  case tag
  of dtStructure: "struct"
  of dtClass: "class"
  of dtUnion: "union"
  of dtEnumeration: "enum"
  else: "type"

proc danglingTypeText(value: string): string =
  ## A type reference that names no DIE in this dump: the name LLVM printed
  ## beside it, if any. A whole dump with such references is not measured
  ## (`unmeasuredShapes`); this keeps a fragment of one readable.
  if '"' in value: unquote(value) else: "<unresolved>"

proc typeText*(m: DwarfModel; i: int; depth = 0): string =
  ## A type's spelling, built from the DIE tree: typedefs resolved to what
  ## they name (so renaming one is not a change and retargeting one is),
  ## qualifiers, pointers, references and array bounds spelled out, composites
  ## by their qualified names. It is the same for both dumpers and does not
  ## depend on DIE offsets, which shift whenever anything before them changes.
  if i < 0:
    return "void"
  if depth > 24:
    return "..."
  let die = m.dies[i]
  let next = m.target(i, daType)
  let inner =
    if die.has(daType) and next < 0: danglingTypeText(die.attr(daType))
    elif die.tag in QualifierTags + IndirectionTags + {dtArray}:
      m.typeText(next, depth + 1)
    else: ""
  case die.tag
  of dtBaseType, dtUnspecifiedType:
    let name = m.ownName(i)
    if name.len > 0: name else: "<unnamed base type>"
  of dtStructure, dtClass, dtUnion, dtEnumeration:
    let name = m.qualifiedName(i)
    if name.len > 0: name else: kindWord(die.tag) & " (anonymous)"
  of dtTypedef: inner
  of dtPointer: inner & " *"
  of dtReference: inner & " &"
  of dtRvalueReference: inner & " &&"
  of dtPtrToMember: inner & " (member pointer)"
  of dtConst: "const " & inner
  of dtVolatile: "volatile " & inner
  of dtRestrict: "restrict " & inner
  of dtAtomic: "_Atomic " & inner
  of dtArray:
    var dims = ""
    for c in die.children:
      let sub = m.dies[c]
      if sub.tag != dtSubrange:
        continue
      if sub.has(daCount):
        dims.add "[" & $parseDwarfInt(sub.attr(daCount)) & "]"
      elif sub.has(daUpperBound):
        dims.add "[" & $(parseDwarfInt(sub.attr(daUpperBound)) + 1) & "]"
      else:
        dims.add "[]"
    inner & dims
  of dtSubroutineType:
    var params: seq[string] = @[]
    for c in die.children:
      if m.dies[c].tag == dtFormalParameter:
        params.add m.typeText(m.target(c, daType), depth + 1)
    let ret = if die.has(daType) and next < 0: danglingTypeText(die.attr(daType))
              else: m.typeText(next, depth + 1)
    "fn(" & params.join(", ") & ") -> " & ret
  else:
    "<" & $die.tag & ">"

proc isCompleteComposite*(m: DwarfModel; i: int): bool =
  let die = m.dies[i]
  die.tag in CompositeTags and die.has(daByteSize) and
    not die.flag(daDeclaration)

proc isDeclarationOnly*(m: DwarfModel; i: int): bool =
  ## A struct, class or union the dump only declares: no size, no members.
  let die = m.dies[i]
  die.tag in CompositeTags and not die.has(daByteSize) and
    die.flag(daDeclaration)

proc peelToComposite(m: DwarfModel; i: int; throughArrays: bool): int =
  ## Through typedefs and qualifiers (and arrays, when asked) to what they
  ## name.
  result = i
  var guard = 0
  while result >= 0 and guard < 32:
    let tag = m.dies[result].tag
    if tag in QualifierTags or (throughArrays and tag == dtArray):
      result = m.target(result, daType)
      inc guard
    else:
      break

proc memberOffset(die: DwarfDie): tuple[bytes, bits: int64] =
  if die.has(daDataBitOffset):
    let total = parseDwarfInt(die.attr(daDataBitOffset))
    (total div 8, total mod 8)
  elif die.has(daBitOffset):
    ((if die.has(daDataMemberLocation):
        parseDwarfInt(die.attr(daDataMemberLocation)) else: 0'i64),
     parseDwarfInt(die.attr(daBitOffset)))
  elif die.has(daDataMemberLocation):
    (parseDwarfInt(die.attr(daDataMemberLocation)), 0'i64)
  else:
    (0'i64, 0'i64)

proc collectMembers(m: DwarfModel; i: int; prefix: string; base: int64;
                    into: var seq[TypeMemberFact]; depth: int) =
  ## The data members and base classes of composite `i`, at offsets from the
  ## outermost type. A member of an anonymous struct or union type is
  ## flattened into its parent (`u.i`, or just `i` for a C11 anonymous
  ## member), so a change inside it is a change of the parent's layout.
  if depth > 16:
    return
  var unnamed = 0
  for c in m.dies[i].children:
    let member = m.dies[c]
    case member.tag
    of dtMember:
      if member.flag(daDeclaration) and not member.has(daDataMemberLocation):
        continue   # a static data member: not part of the layout
      let typeRef = m.target(c, daType)
      let (bytes, bits) = memberOffset(member)
      let offset = base + bytes
      let inner = m.peelToComposite(typeRef, throughArrays = true)
      let anonymous = inner >= 0 and m.dies[inner].tag in CompositeTags and
        m.qualifiedName(inner).len == 0
      let throughArray = anonymous and
        m.peelToComposite(typeRef, throughArrays = false) != inner
      var name = if member.has(daName): unquote(member.attr(daName)) else: ""
      if name.len == 0 and anonymous and not throughArray:
        m.collectMembers(inner, prefix, offset, into, depth + 1)
        continue
      if name.len == 0:
        inc unnamed
        name = "(unnamed " & $unnamed & ")"
      into.add TypeMemberFact(
        name: prefix & name,
        typeName:
          (if member.has(daType) and typeRef < 0:
             danglingTypeText(member.attr(daType))
           else: m.typeText(typeRef)),
        offsetBytes: offset,
        bitSize:
          (if member.has(daBitSize): parseDwarfInt(member.attr(daBitSize))
           else: 0'i64),
        bitOffset: bits)
      if anonymous:
        m.collectMembers(inner,
          prefix & name & (if throughArray: "[0]." else: "."), offset, into,
          depth + 1)
    of dtInheritance:
      let typeRef = m.target(c, daType)
      let (bytes, _) = memberOffset(member)
      let baseName = m.typeText(typeRef)
      into.add TypeMemberFact(
        name: prefix & "(base " & baseName &
          (if member.has(daVirtuality): " virtual" else: "") & ")",
        typeName: baseName,
        offsetBytes: base + bytes)
    else:
      discard

proc typeLayouts*(m: DwarfModel): seq[CompositeTypeLayout] =
  ## Every complete struct, class and union with a name, once per qualified
  ## name. Anonymous ones are measured inside the types that hold them.
  var seen = initHashSet[string]()
  for i in 0 ..< m.dies.len:
    if not m.isCompleteComposite(i):
      continue
    let name = m.qualifiedName(i)
    if name.len == 0 or name in seen:
      continue
    seen.incl name
    let die = m.dies[i]
    var members: seq[TypeMemberFact] = @[]
    m.collectMembers(i, "", 0, members, 0)
    result.add CompositeTypeLayout(
      name: name,
      kind: (case die.tag
             of dtUnion: ctkUnion
             of dtClass: ctkClass
             else: ctkStruct),
      byteSize: parseDwarfInt(die.attr(daByteSize)),
      alignment:
        (if die.has(daAlignment): parseDwarfInt(die.attr(daAlignment))
         else: 0'i64),
      members: members,
      # Every named type is one the running program can hold instances of,
      # a type in an anonymous namespace included: its instances are the
      # translation unit's own.
      isExported: true)

proc extractTypeLayoutsFromDwarf*(dwarfOutput: string): seq[CompositeTypeLayout] =
  parseDwarfModel(dwarfOutput).typeLayouts()

proc unmeasuredShapes*(m: DwarfModel): seq[string] =
  ## What in this dump keeps the layouts it describes from being the
  ## object's: split units (the types are in a `.dwo` file, which the
  ## dumper may read from wherever the skeleton points, whatever it now
  ## holds), type units, and references to DIEs the dump does not contain.
  result = m.unitShapes
  var dangling = 0
  for i in 0 ..< m.dies.len:
    let die = m.dies[i]
    var shape = ""
    if die.tag == dtSkeletonUnit or die.has(daDwoName):
      shape = "a split-DWARF unit (its types are described in a .dwo file)"
    elif die.tag == dtTypeUnit or die.has(daSignature):
      shape = "type units (-fdebug-types-section), reached by signature"
    if shape.len > 0 and shape notin result:
      result.add shape
    for attr in [daType, daSpecification, daAbstractOrigin]:
      if die.has(attr) and m.target(i, attr) < 0:
        inc dangling
  if dangling > 0:
    result.add $dangling & " reference(s) to DIEs the dump does not contain"

proc isCxxUnit*(m: DwarfModel; unit: int): bool =
  if unit < 0:
    return false
  let language = m.dies[unit].attr(daLanguage)
  "C_plus_plus" in language or "C++" in language

proc declarationMayStandForDefinition*(m: DwarfModel; unit: int): bool =
  ## Whether a declaration-only composite in this unit may be a type the
  ## translation unit DID define and use, its description left to another
  ## object. In C++ it may: GCC describes a dynamic class only where its
  ## vtable is emitted (unless `-femit-class-debug-always`), Clang also for
  ## explicitly instantiated templates and more (unless `-fstandalone-debug`).
  ## In C a declaration-only struct is incomplete in that translation unit,
  ## so its code cannot depend on the layout, unless GCC was told to describe
  ## structs only partially (`-femit-struct-debug-reduced`/`-baseonly`).
  if m.isCxxUnit(unit):
    return true
  let producer = if unit >= 0: m.dies[unit].attr(daProducer) else: ""
  "-femit-struct-debug-reduced" in producer or
    "-femit-struct-debug-baseonly" in producer

proc subprogramNames(m: DwarfModel; i: int): seq[string] =
  var cur = i
  var guard = 0
  while cur >= 0 and guard < 8:
    let die = m.dies[cur]
    if die.has(daLinkageName):
      result.add unquote(die.attr(daLinkageName))
    if die.has(daName):
      result.add unquote(die.attr(daName))
    var next = m.target(cur, daSpecification)
    if next < 0:
      next = m.target(cur, daAbstractOrigin)
    cur = next
    inc guard

proc definedFunctions*(m: DwarfModel; symbols: openArray[string]): seq[int] =
  ## The subprogram DIEs with code that define one of `symbols` (by linkage
  ## name or name; a compiler clone such as `f.part.0` by `f`). When no
  ## symbol is given, or none is found, every function with code in the
  ## object: what the patched code may use is then bounded by the object.
  var all: seq[int] = @[]
  for i in 0 ..< m.dies.len:
    let die = m.dies[i]
    if die.tag == dtSubprogram and (die.has(daLowPc) or die.has(daRanges)):
      all.add i
  var wanted: seq[string] = @[]
  for symbol in symbols:
    if symbol.len == 0:
      continue
    wanted.add symbol
    let dot = symbol.find('.')
    if dot > 0:
      wanted.add symbol[0 ..< dot]
  if wanted.len > 0:
    for i in all:
      for name in m.subprogramNames(i):
        if name in wanted:
          result.add i
          break
  if result.len == 0:
    result = all

proc functionTypeClosure*(m: DwarfModel; functions: openArray[int]): seq[int] =
  ## The structs, classes and unions the code of `functions` can depend on
  ## the layout of: every one its return value, parameters and locals
  ## (inlined callees' included) hold or point to, and every one those hold
  ## by value or inherit from. A composite reached only through a pointer
  ## MEMBER is not followed: the closure would otherwise be most of the
  ## program, and reaching into it takes a complete type the object would
  ## then describe.
  var roots: seq[int] = @[]
  for f in functions:
    var walk = @[f]
    while walk.len > 0:
      let x = walk.pop()
      var cur = x
      var guard = 0
      while cur >= 0 and guard < 8:
        if m.dies[cur].has(daType):
          let t = m.target(cur, daType)
          if t >= 0:
            roots.add t
          break
        var next = m.target(cur, daAbstractOrigin)
        if next < 0:
          next = m.target(cur, daSpecification)
        cur = next
        inc guard
      for c in m.dies[x].children:
        walk.add c
  var seen = initHashSet[int]()
  var visited = initHashSet[(int, bool)]()
  var stack: seq[(int, bool)] = @[]
  for r in roots:
    stack.add((r, true))
  while stack.len > 0:
    var (t, throughPointers) = stack.pop()
    if (t, throughPointers) in visited:
      continue
    visited.incl((t, throughPointers))
    var guard = 0
    while t >= 0 and guard < 32:
      let tag = m.dies[t].tag
      if tag in QualifierTags or tag == dtArray or
          (throughPointers and tag in IndirectionTags):
        t = m.target(t, daType)
        inc guard
      else:
        break
    if t < 0 or m.dies[t].tag notin CompositeTags or t in seen:
      continue
    seen.incl t
    result.add t
    if m.isCompleteComposite(t):
      for c in m.dies[t].children:
        let member = m.dies[c]
        if member.tag == dtInheritance or (member.tag == dtMember and
            not (member.flag(daDeclaration) and
                 not member.has(daDataMemberLocation))):
          let mt = m.target(c, daType)
          if mt >= 0:
            stack.add((mt, false))

type DwarfToolCandidate* = tuple[binName: string, args: seq[string]]

proc dwarfDumpCandidates*(objectPath: string): seq[DwarfToolCandidate] =
  ## The configured probe plan, in priority order. Exported so the identity
  ## owner can see the plan without running it, and so the order is pinnable
  ## by a test rather than only observable through a successful dump.
  @[
    ("dwarfdump", @["--debug-info", objectPath]),
    ("llvm-dwarfdump", @["--debug-info", objectPath]),
    ("objdump", @["--dwarf=info", objectPath]),
    ("readelf", @["--debug-dump=info", objectPath])
  ]

proc splitSearchPath*(pathValue: string): seq[string] =
  ## Split a ``PATH``-shaped value into its directories, preserving order and
  ## dropping empty entries.
  for part in pathValue.split(PathSep):
    if part.len > 0:
      result.add(part)

proc ambientSearchPath*(): seq[string] =
  ## The host's ``PATH``, split. Reading the environment is not itself the
  ## hazard the ambient-execution rule targets — resolving and executing a
  ## binary while recording nothing is. Callers pass the result into
  ## ``newDwarfToolHost``, where it is recorded on every resolution.
  splitSearchPath(getEnv("PATH"))

proc newDwarfToolHost*(run: DwarfDumpRunner;
                       searchPath: openArray[string]): DwarfToolHost =
  ## Bind an execution runner to the search path its candidates are resolved
  ## against. Both halves are the caller's, and both are recorded.
  if run == nil:
    raise newException(ValueError,
      "newDwarfToolHost: a DwarfDumpRunner is required — this library does " &
      "not spawn processes; the owner of the action identity supplies the " &
      "runner and receives the recorded resolution back")
  DwarfToolHost(searchPath: @searchPath, run: run)

proc expandExecutableSymlink(path: string): string =
  ## Mirror ``os.findExe``'s ``followSymlinks = true`` behaviour so the
  ## recorded ``resolvedExecutablePath`` names the real file rather than a
  ## dispatcher symlink. Bounded so a symlink cycle cannot hang a build.
  result = path
  when not defined(windows):
    var guard = 0
    while guard < 64:
      try:
        if not symlinkExists(result):
          break
        let target = expandSymlink(result)
        result =
          if target.isAbsolute: target
          else: result.parentDir / target
      except OSError:
        break
      inc guard

proc resolveOnSearchPath*(binName: string;
                          searchPath: openArray[string]): string =
  ## Walk ``searchPath`` for ``binName`` and return the resolved executable
  ## path, or ``""``.
  ##
  ## This replaces ``os.findExe``: not as a way to dodge the linter's grep, but
  ## because ``findExe`` reads the ambient ``PATH`` itself and therefore cannot
  ## tell the caller which directories it walked. Taking the search path as an
  ## argument is what makes ``DwarfToolResolution.searchPath`` a fact rather
  ## than a guess, and it is what lets a test drive the resolution over a
  ## controlled directory.
  if binName.len == 0:
    return ""
  when defined(windows):
    const exeExts = ["exe", "cmd", "bat", ""]
  else:
    const exeExts = [""]

  proc withExt(name, ext: string): string =
    if ext.len == 0: name else: addFileExt(name, ext)

  proc probeDir(dir, name: string): string =
    for ext in exeExts:
      let candidate =
        if dir.len == 0: withExt(name, ext)
        else: dir / withExt(name, ext)
      if fileExists(candidate):
        return expandExecutableSymlink(candidate)
    ""

  # ``findExe`` checks the current directory first on Windows, and on POSIX
  # only when the name already carries a path separator. Preserved verbatim.
  when defined(windows):
    let here = probeDir("", binName)
    if here.len > 0:
      return here
  else:
    if '/' in binName:
      let here = probeDir("", binName)
      if here.len > 0:
        return here

  for dir in searchPath:
    if dir.len == 0:
      continue
    let hit = probeDir(dir, binName)
    if hit.len > 0:
      return hit
  ""

proc dwarfToolIdentity*(resolution: DwarfToolResolution): string =
  ## Deterministic, line-oriented rendering of the class-2 record, shaped like
  ## the engine's own ``reprobuild.profileBuildAction.v1`` action key (one
  ## ``argv:<elem>`` line per element). Fold this into the action identity of
  ## whatever schedules a type-layout validation: it is what makes a host with
  ## ``llvm-dwarfdump`` and a host with only ``readelf`` land on DIFFERENT
  ## cache keys instead of sharing one.
  var lines: seq[string] = @["dwarf-tool-resolution.v1"]
  for dir in resolution.searchPath:
    lines.add("search-path:" & dir)
  for probe in resolution.probes:
    lines.add("probe:" & probe.binName &
              ":args=" & probe.args.join(" ") &
              ":resolved=" & (if probe.resolvedPath.len > 0: probe.resolvedPath else: "-") &
              ":attempted=" & $probe.attempted &
              ":exit=" & $probe.exitCode &
              ":bytes=" & $probe.outputBytes &
              ":accepted=" & $probe.accepted)
  lines.add("tool:" & (if resolution.toolName.len > 0: resolution.toolName else: "-"))
  lines.add("resolved:" &
            (if resolution.resolvedExecutablePath.len > 0:
               resolution.resolvedExecutablePath
             else: "-"))
  for arg in resolution.argv:
    lines.add("argv:" & arg)
  lines.join("\n")

proc runDwarfDump*(objectPath: string; host: DwarfToolHost;
                   resolution: var DwarfToolResolution): string =
  ## Resolve a DWARF dumper over ``host.searchPath``, run it through
  ## ``host.run``, and record the whole resolution into ``resolution``.
  ##
  ## Behaviour is the pre-existing loop, unchanged: the candidate order is
  ## ``dwarfdump`` → ``llvm-dwarfdump`` → ``objdump`` → ``readelf``; a
  ## candidate missing from the search path is skipped silently; a candidate
  ## that exits non-zero or emits nothing falls through to the next one; and
  ## exhausting the list raises ``IOError`` with the same ``Attempts: …`` list.
  ## What is new is that every one of those decisions is now written down.
  if not fileExists(objectPath):
    raise newException(IOError, "Object file does not exist: " & objectPath)
  if host.run == nil:
    raise newException(ValueError,
      "runDwarfDump: DwarfToolHost carries no runner — build it with " &
      "newDwarfToolHost")

  resolution = DwarfToolResolution(
    searchPath: host.searchPath,
    probes: @[],
    toolName: "",
    resolvedExecutablePath: "",
    argv: @[])

  var errors: seq[string] = @[]
  var dumped = ""
  var found = false

  for (binName, args) in dwarfDumpCandidates(objectPath):
    var probe = DwarfToolProbe(
      binName: binName,
      args: args,
      resolvedPath: "",
      attempted: false,
      exitCode: 0,
      outputBytes: 0,
      accepted: false,
      diagnostic: "")

    if found:
      # Later candidates are not probed once one has won — recording them as
      # "not attempted" keeps the plan visible without claiming a probe that
      # never happened.
      resolution.probes.add(probe)
      continue

    let exePath = resolveOnSearchPath(binName, host.searchPath)
    probe.resolvedPath = exePath
    if exePath.len == 0:
      probe.diagnostic = binName & " not found on the recorded search path"
      resolution.probes.add(probe)
      continue

    probe.attempted = true
    try:
      let res = host.run(exePath, args)
      probe.exitCode = res.exitCode
      probe.outputBytes = res.output.len
      if res.exitCode == 0 and res.output.len > 0:
        probe.accepted = true
        resolution.toolName = binName
        resolution.resolvedExecutablePath = exePath
        resolution.argv = @[exePath] & args
        dumped = res.output
        found = true
      else:
        probe.diagnostic = binName & " exited with code " & $res.exitCode
        errors.add(binName & " exited with code " & $res.exitCode)
    except CatchableError as e:
      probe.exitCode = -1
      probe.diagnostic = binName & " error: " & e.msg
      errors.add(binName & " error: " & e.msg)

    resolution.probes.add(probe)

  if found:
    return dumped

  raise newException(IOError, "Failed to dump DWARF debug info from '" & objectPath & "'. Attempts: " & errors.join("; "))

proc extractTypeLayoutsFromObject*(objectPath: string;
                                   host: DwarfToolHost): TypeLayoutExtraction =
  ## Extract composite type layouts from ``objectPath``, returning the layouts
  ## together with the class-2 resolution that produced them.
  var resolution: DwarfToolResolution
  let output = runDwarfDump(objectPath, host, resolution)
  TypeLayoutExtraction(
    layouts: extractTypeLayoutsFromDwarf(output),
    resolution: resolution)

proc diffTypeLayouts*(baseline: seq[CompositeTypeLayout],
                      candidate: seq[CompositeTypeLayout],
                      ignoreOffsetShift: bool = false): TypeLayoutValidationResult =
  var diffs: seq[TypeDiffFact] = @[]
  var baseMap = initTable[string, CompositeTypeLayout]()
  var candMap = initTable[string, CompositeTypeLayout]()

  for b in baseline:
    if b.name.len > 0:
      baseMap[b.name] = b
  for c in candidate:
    if c.name.len > 0:
      candMap[c.name] = c

  for name, b in baseMap:
    if name notin candMap:
      continue

    let c = candMap[name]
    var structDiffs: seq[TypeDiffFact] = @[]

    # Check kind change
    if b.kind != c.kind:
      let diff = TypeDiffFact(
        structName: b.name,
        mutationKind: tmkIncompatibleMemberType,
        memberName: "",
        expectedOffset: 0,
        observedOffset: 0,
        expectedSize: b.byteSize,
        observedSize: c.byteSize,
        isRefusal: b.isExported,
        reason: "type-layout-incompatible: struct '" & b.name & "' kind changed from " & $b.kind & " to " & $c.kind
      )
      structDiffs.add(diff)

    # Check byte size change
    if b.byteSize != c.byteSize:
      let isRef = b.isExported
      let diff = TypeDiffFact(
        structName: b.name,
        mutationKind: (if b.isExported: tmkIncompatibleSize else: tmkCompatibleInternal),
        memberName: "",
        expectedOffset: 0,
        observedOffset: 0,
        expectedSize: b.byteSize,
        observedSize: c.byteSize,
        isRefusal: isRef,
        reason: (if b.isExported:
                   "type-layout-incompatible: struct '" & b.name & "' size changed from " & $b.byteSize & " to " & $c.byteSize
                 else:
                   "internal type struct '" & b.name & "' size changed from " & $b.byteSize & " to " & $c.byteSize)
      )
      structDiffs.add(diff)

    # Check alignment: an explicitly aligned type (`alignas`,
    # `__attribute__((aligned))`) can change alignment without changing its
    # size, and code built for the new one may use instructions that fault on
    # instances placed for the old one.
    if b.alignment != c.alignment:
      structDiffs.add(TypeDiffFact(
        structName: b.name,
        mutationKind: (if b.isExported: tmkIncompatibleAlignment else: tmkCompatibleInternal),
        memberName: "",
        expectedOffset: 0,
        observedOffset: 0,
        expectedSize: b.byteSize,
        observedSize: c.byteSize,
        isRefusal: b.isExported,
        reason: "type-layout-incompatible: struct '" & b.name & "' alignment changed from " & $b.alignment & " to " & $c.alignment
      ))

    # Check field order
    var bMemberNames: seq[string] = @[]
    for m in b.members: bMemberNames.add(m.name)
    var cMemberNames: seq[string] = @[]
    for m in c.members: cMemberNames.add(m.name)

    let commonInBase = bMemberNames.filter(proc(n: string): bool = n in cMemberNames)
    let commonInCand = cMemberNames.filter(proc(n: string): bool = n in bMemberNames)
    if commonInBase != commonInCand:
      let isRef = b.isExported and not ignoreOffsetShift
      let diff = TypeDiffFact(
        structName: b.name,
        mutationKind: (if b.isExported: tmkIncompatibleFieldOrder else: tmkCompatibleInternal),
        memberName: "",
        expectedOffset: 0,
        observedOffset: 0,
        expectedSize: b.byteSize,
        observedSize: c.byteSize,
        isRefusal: isRef,
        reason: "type-layout-incompatible: struct '" & b.name & "' field order reordered"
      )
      structDiffs.add(diff)

    # Member comparison maps
    var bMembers = initTable[string, TypeMemberFact]()
    for m in b.members: bMembers[m.name] = m
    var cMembers = initTable[string, TypeMemberFact]()
    for m in c.members: cMembers[m.name] = m

    # Removed members
    for m in b.members:
      if m.name notin cMembers:
        let isRef = b.isExported
        let diff = TypeDiffFact(
          structName: b.name,
          mutationKind: (if b.isExported: tmkIncompatibleMemberRemoved else: tmkCompatibleInternal),
          memberName: m.name,
          expectedOffset: m.offsetBytes,
          observedOffset: -1,
          expectedSize: b.byteSize,
          observedSize: c.byteSize,
          isRefusal: isRef,
          reason: "type-layout-incompatible: struct '" & b.name & "' member '" & m.name & "' was removed"
        )
        structDiffs.add(diff)

    # Added members
    for m in c.members:
      if m.name notin bMembers:
        let isRef = b.isExported
        let diff = TypeDiffFact(
          structName: b.name,
          mutationKind: (if b.isExported: tmkIncompatibleMemberAdded else: tmkCompatibleInternal),
          memberName: m.name,
          expectedOffset: -1,
          observedOffset: m.offsetBytes,
          expectedSize: b.byteSize,
          observedSize: c.byteSize,
          isRefusal: isRef,
          reason: "type-layout-incompatible: struct '" & b.name & "' member '" & m.name & "' was added"
        )
        structDiffs.add(diff)

    # Common members
    for mBase in b.members:
      if mBase.name in cMembers:
        let mCand = cMembers[mBase.name]

        # Offset shift
        if mBase.offsetBytes != mCand.offsetBytes or mBase.bitOffset != mCand.bitOffset:
          let isRef = b.isExported and not ignoreOffsetShift
          let diff = TypeDiffFact(
            structName: b.name,
            mutationKind: (if b.isExported: tmkIncompatibleMemberOffset else: tmkCompatibleInternal),
            memberName: mBase.name,
            expectedOffset: mBase.offsetBytes,
            observedOffset: mCand.offsetBytes,
            expectedSize: b.byteSize,
            observedSize: c.byteSize,
            isRefusal: isRef,
            reason: "type-layout-incompatible: struct '" & b.name & "' member '" & mBase.name &
                    "' offset shifted from " & $mBase.offsetBytes & " to " & $mCand.offsetBytes &
                    " (expected offset: " & $mBase.offsetBytes & ", observed offset: " & $mCand.offsetBytes & ")"
          )
          structDiffs.add(diff)

        # Bit size change
        if mBase.bitSize != mCand.bitSize:
          let isRef = b.isExported and not ignoreOffsetShift
          let diff = TypeDiffFact(
            structName: b.name,
            mutationKind: (if b.isExported: tmkIncompatibleMemberOffset else: tmkCompatibleInternal),
            memberName: mBase.name,
            expectedOffset: mBase.offsetBytes,
            observedOffset: mCand.offsetBytes,
            expectedSize: b.byteSize,
            observedSize: c.byteSize,
            isRefusal: isRef,
            reason: "type-layout-incompatible: struct '" & b.name & "' bitfield '" & mBase.name &
                    "' bit size changed from " & $mBase.bitSize & " to " & $mCand.bitSize
          )
          structDiffs.add(diff)

        # Type change
        if mBase.typeName.len > 0 and mCand.typeName.len > 0 and mBase.typeName != mCand.typeName:
          let isRef = b.isExported
          let diff = TypeDiffFact(
            structName: b.name,
            mutationKind: (if b.isExported: tmkIncompatibleMemberType else: tmkCompatibleInternal),
            memberName: mBase.name,
            expectedOffset: mBase.offsetBytes,
            observedOffset: mCand.offsetBytes,
            expectedSize: b.byteSize,
            observedSize: c.byteSize,
            isRefusal: isRef,
            reason: "type-layout-incompatible: struct '" & b.name & "' member '" & mBase.name &
                    "' type changed from '" & mBase.typeName & "' to '" & mCand.typeName & "'"
          )
          structDiffs.add(diff)

    if structDiffs.len == 0:
      diffs.add(TypeDiffFact(
        structName: b.name,
        mutationKind: tmkCompatibleUnchanged,
        memberName: "",
        expectedOffset: 0,
        observedOffset: 0,
        expectedSize: b.byteSize,
        observedSize: c.byteSize,
        isRefusal: false,
        reason: "struct '" & b.name & "' layout unchanged"
      ))
    else:
      for d in structDiffs:
        diffs.add(d)

  var isCompatible = true
  var refusalReasons: seq[string] = @[]
  for d in diffs:
    if d.isRefusal:
      isCompatible = false
      refusalReasons.add(d.reason)

  let refusalReason = if refusalReasons.len > 0: refusalReasons.join("; ") else: ""

  return TypeLayoutValidationResult(
    isCompatible: isCompatible,
    refusalReason: refusalReason,
    diffs: diffs
  )

proc validatePatchTypeCompatibility*(baselineObjectPath, candidateObjectPath: string,
                                     host: DwarfToolHost,
                                     ignoreOffsetShift: bool = false): TypeLayoutValidationResult =
  ## Phase C of the patch-loading lifecycle
  ## (``reprobuild-specs/HCR/Patch-Loading-Lifecycle.md`` §"Phase C: Type
  ## Layout Validation").
  ##
  ## The returned result carries ``toolResolutions`` / ``toolIdentity``: the
  ## refusal or acceptance below is only as reproducible as the dumper that
  ## produced the layouts, so the coordinator that schedules this validation
  ## must fold ``toolIdentity`` into the identity it caches the verdict under.
  let baseline = extractTypeLayoutsFromObject(baselineObjectPath, host)
  let candidate = extractTypeLayoutsFromObject(candidateObjectPath, host)
  result = diffTypeLayouts(baseline.layouts, candidate.layouts, ignoreOffsetShift)
  result.toolResolutions = @[baseline.resolution, candidate.resolution]
  var keys: seq[string] = @[]
  for resolution in result.toolResolutions:
    keys.add(dwarfToolIdentity(resolution))
  result.toolIdentity = keys.join("\n--\n")
