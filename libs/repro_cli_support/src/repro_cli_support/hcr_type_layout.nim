## The coordinator's half of the HCR layout-change check, shared by
## `repro watch --hcr` and `repro hcr coordinate`.
##
## A running program holds instances of its types laid out by the headers it
## was built with. Code cut from an object rebuilt against a header that
## changes a type's layout reads those instances at the new offsets. So the
## in-process agent refuses a patch that names a layout-changed type the
## program has not registered as managed, with `IncompatibleChange` listing
## them, and accepts one whose changed types are all managed (their instances
## are migrated by the program's reload callbacks). Which types are managed
## only the agent knows. Which types changed is the coordinator's to say, in
## the request's `changedTypes`, and this module measures it: it compares the
## type layouts of the baseline object (what the running program was built
## from) with the rebuilt object's, through the DWARF comparator in
## `repro_hcr_linkgraph/type_layout`.
##
## A comparison that cannot be made refuses the patch
## (`HcrTypeLayoutUnmeasured`) instead of passing it. A layout nobody
## measured is not a compatible one, and an empty `changedTypes` sent on that
## basis is exactly the hole this closes.

import std/[algorithm, json, sequtils, strutils, tables]
import repro_core/ambient_execution
import repro_hcr_agent/protocol
import repro_hcr_linkgraph/type_layout

type
  HcrTypeLayoutUnmeasured* = object of ValueError
    ## The type layouts of a patch's objects could not be compared: no DWARF
    ## dumper produced a dump, or an object carries no debug information to
    ## describe its types. The patch is not sent.

  HcrTypeLayoutMeasurement* = object
    ## What comparing the baseline object's type layouts with the rebuilt
    ## object's found, before a patch is sent.
    changedTypes*: seq[HcrTypeLayoutChange]
      ## One entry per type whose layout changed incompatibly, sorted by
      ## name: the comparator's refusals, with the type's size in each object.
    reasons*: seq[string]
      ## The comparator's reason for every incompatible difference, sorted.
    toolIdentity*: string
      ## `dwarfToolIdentity` of the dumper run over each object, baseline
      ## first: which tool produced the layouts, found on which search path.

proc hcrDwarfToolHost*(): DwarfToolHost =
  ## The DWARF dumper the patch paths compare layouts with: the comparator's
  ## candidates resolved on PATH and run without a shell. Stderr is captured
  ## with stdout, as the comparator's own gate captures it; the parser reads
  ## DIE lines and skips the rest.
  newDwarfToolHost(
    proc (executablePath: string; args: seq[string]):
        tuple[output: string, exitCode: int] {.closure.} =
      uncontrolledExecArgvEx(@[executablePath] & args),
    ambientSearchPath())

const UnmeasuredAdvice = " A layout change cannot be ruled out, so the " &
  "patch is not sent: build the patchable object with debug information " &
  "(-g) and put one of dwarfdump, llvm-dwarfdump, objdump or readelf on PATH."

proc dumpObjectDwarf(objectPath, role: string; host: DwarfToolHost;
                     resolution: var DwarfToolResolution): string =
  ## One side's DWARF, or `HcrTypeLayoutUnmeasured`.
  ##
  ## The compile-unit check is not a formality. For an object built without
  ## debug information, llvm-dwarfdump and objdump print their headers and
  ## exit 0, the comparator accepts that dump, and it parses to no types at
  ## all: read as "nothing changed", it would pass any layout change.
  try:
    result = runDwarfDump(objectPath, host, resolution)
  except CatchableError as e:
    raise newException(HcrTypeLayoutUnmeasured,
      "hcr patch refused: the type layouts of the " & role & " object " &
        objectPath & " could not be read: " & e.msg & "." & UnmeasuredAdvice)
  if "DW_TAG_compile_unit" notin result:
    raise newException(HcrTypeLayoutUnmeasured,
      "hcr patch refused: the " & role & " object " & objectPath &
        " carries no debug information (" & resolution.toolName &
        " found no compile unit in it), so its type layouts cannot be " &
        "compared." & UnmeasuredAdvice)

proc layoutSize(size: int64): uint32 =
  if size <= 0: 0'u32
  elif size >= int64(high(uint32)): high(uint32)
  else: uint32(size)

proc measureHcrTypeLayoutChanges*(oldObject, newObject: string;
                                  host = hcrDwarfToolHost()):
    HcrTypeLayoutMeasurement =
  ## Compares the type layouts of `oldObject` (what the running program was
  ## built from) with those of `newObject` (what the patch is cut from) and
  ## returns every type the comparator refuses as `changedTypes`, the set the
  ## agent's acceptance rule runs on. Raises `HcrTypeLayoutUnmeasured` when
  ## either side cannot be read.
  ##
  ## The comparator's limits are this measurement's limits: a type present in
  ## only one of the two objects is not compared, and neither is a type the
  ## object only declares.
  var oldResolution, newResolution: DwarfToolResolution
  let oldDump = dumpObjectDwarf(oldObject, "baseline", host, oldResolution)
  let newDump = dumpObjectDwarf(newObject, "patch", host, newResolution)
  let verdict = diffTypeLayouts(extractTypeLayoutsFromDwarf(oldDump),
                                extractTypeLayoutsFromDwarf(newDump))
  var changed = initTable[string, HcrTypeLayoutChange]()
  for fact in verdict.diffs:
    if not fact.isRefusal:
      continue
    result.reasons.add fact.reason
    if fact.structName notin changed:
      changed[fact.structName] = HcrTypeLayoutChange(
        typeName: fact.structName,
        oldSize: layoutSize(fact.expectedSize),
        newSize: layoutSize(fact.observedSize))
  var names = toSeq(changed.keys)
  names.sort()
  for name in names:
    result.changedTypes.add changed[name]
  result.reasons.sort()
  result.toolIdentity = dwarfToolIdentity(oldResolution) & "\n--\n" &
    dwarfToolIdentity(newResolution)

proc mergeHcrTypeLayoutChanges*(declared,
                                measured: openArray[HcrTypeLayoutChange]):
    seq[HcrTypeLayoutChange] =
  ## The `changedTypes` a patch carries: what its caller declared (a watch
  ## metadata document may), then every measured type the caller did not
  ## name. A declared entry is kept as declared.
  result = @declared
  for change in measured:
    if not result.anyIt(it.typeName == change.typeName):
      result.add change

proc hcrTypeLayoutJson*(measurement: HcrTypeLayoutMeasurement): JsonNode =
  ## The measurement as `patch-bundle-metadata.json` records it.
  var changed = newJArray()
  for change in measurement.changedTypes:
    changed.add %*{
      "typeName": change.typeName,
      "oldSize": change.oldSize,
      "newSize": change.newSize
    }
  %*{
    "changedTypes": changed,
    "reasons": measurement.reasons,
    "dwarfToolIdentity": measurement.toolIdentity
  }
