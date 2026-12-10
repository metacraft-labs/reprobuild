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
## type layouts the running program holds (`HcrTypeBaseline`: those of the
## object it was built from, until a patch is applied) with those of the
## rebuilt object, through the DWARF model in `repro_hcr_linkgraph/type_layout`.
##
## A comparison that cannot be made refuses the patch
## (`HcrTypeLayoutUnmeasured`) instead of passing it. A layout nobody
## measured is not a compatible one, and an empty `changedTypes` sent on that
## basis is exactly the hole this closes. It cannot be made when:
##
## - no DWARF dumper reads both objects (the same dumper reads both);
## - an object carries no debug information, or describes no types (`-g1`);
## - an object's types are not in it: split DWARF (`-gsplit-dwarf`) or type
##   units (`-fdebug-types-section`);
## - the patch object describes a type the baseline does not describe
##   completely, so there is nothing to compare it with;
## - the patched function uses a C++ class the patch object only declares,
##   because the compiler left its description to another object.

import std/[algorithm, json, sets, strutils, tables, times]
import repro_core/ambient_execution
import repro_hcr_agent/protocol
import repro_hcr_linkgraph/type_layout

when defined(posix):
  import std/[osproc, posix]
  from std/os import sleep
  import repro_core/process_close

type
  HcrTypeLayoutUnmeasured* = object of ValueError
    ## The type layouts of a patch's objects could not be compared. The
    ## patch is not sent.
    dwarfToolIdentity*: string
      ## The dumpers' resolution records, when the objects were dumped.

  HcrDwarfDumpLimitExceeded* = object of CatchableError
    ## A DWARF dumper ran past the time or output bound of a measurement.

  HcrObjectTypes* = object
    ## What one object's DWARF says about its types, as a measurement keeps
    ## it: small, so a baseline can be kept from patch to patch.
    objectPath*: string
    tool*: string
    resolution*: DwarfToolResolution
    layouts*: seq[CompositeTypeLayout]
    describesTypes*: bool
    shapes*: seq[string]
      ## Why the layouts in the dump are not the object's (split units,
      ## type units); `unmeasuredShapes`.
    elidedInPatchedCode*: seq[string]
      ## Patch side only: composites the patched function uses that the
      ## object only declares, where the declaration may stand for a
      ## definition described elsewhere.

  HcrTypeBaseline* = object
    ## The type layouts the running program holds, for one patchable object:
    ## those of the object it was built from, until a patch is applied
    ## (`adoptHcrTypeBaseline`). Kept from patch to patch, so the object is
    ## dumped once per dumper rather than once per patch.
    objectPath*: string
    types: HcrObjectTypes
    measured: bool
    failedTools: seq[string]

  HcrTypeLayoutMeasurement* = object
    ## What comparing the baseline's type layouts with the rebuilt object's
    ## found, before a patch is sent.
    changedTypes*: seq[HcrTypeLayoutChange]
      ## One entry per type whose layout changed incompatibly, sorted by
      ## name: the comparator's refusals, with the type's size in each object.
    reasons*: seq[string]
      ## The comparator's reason for every incompatible difference, sorted.
    toolIdentity*: string
      ## `dwarfToolIdentity` of the dumper run over each object, baseline
      ## first: which tool produced the layouts, found on which search path.
    baselineObject*: string
    patchObject*: string
    patchTypes: HcrObjectTypes
    patchFailedTools: seq[string]

const
  HcrDwarfDumpTimeoutMs* = 120_000
    ## How long one DWARF dump may run.
  HcrDwarfDumpMaxOutputBytes* = 512 * 1024 * 1024
    ## How much one DWARF dump may print.

proc boundedDwarfDumpRunner(timeoutMs, maxOutputBytes: int): DwarfDumpRunner =
  ## Runs a dumper without a shell, stderr with stdout as the comparator's own
  ## gate captures it (the parser reads DIE lines and skips the rest), and
  ## raises `HcrDwarfDumpLimitExceeded` once it runs longer or prints more
  ## than the bounds allow, killing it.
  when defined(posix):
    result = proc (executablePath: string; args: seq[string]):
        tuple[output: string, exitCode: int] {.closure.} =
      var p = uncontrolledStartProcess(executablePath, args = args,
        options = {poStdErrToStdOut})
      try:
        p.inputStream.close()
        let deadline = epochTime() + timeoutMs.float / 1000.0
        let fd = p.outputHandle.cint
        var buf = newString(65536)
        var output = ""
        var eof = false
        var code = -1
        while true:
          code = p.peekExitCode()
          if eof and code != -1:
            break
          let left = deadline - epochTime()
          if left <= 0:
            p.kill()
            discard p.waitForExit()
            let bound =
              if timeoutMs mod 1000 == 0: $(timeoutMs div 1000) & " s"
              else: $timeoutMs & " ms"
            raise newException(HcrDwarfDumpLimitExceeded, executablePath &
              " did not finish within " & bound)
          if eof:
            sleep(10)
            continue
          var pfd = TPollfd(fd: fd, events: POLLIN)
          let wait =
            if code != -1: cint(0)
            else: cint(max(1, min(200, int(left * 1000))))
          let ready = poll(addr pfd, 1, wait)
          if ready == 0:
            if code != -1:
              break
            continue
          if ready < 0:
            if errno == EINTR:
              continue
            eof = true
            continue
          let got = posix.read(fd, addr buf[0], buf.len)
          if got > 0:
            if output.len + got > maxOutputBytes:
              p.kill()
              discard p.waitForExit()
              raise newException(HcrDwarfDumpLimitExceeded, executablePath &
                " printed more than " & $maxOutputBytes & " bytes")
            let start = output.len
            output.setLen(start + got)
            copyMem(addr output[start], addr buf[0], got)
          elif got == 0 or errno notin [EINTR, EAGAIN]:
            eof = true
        (output, code)
      finally:
        closeProcessOnce(p)
  else:
    result = proc (executablePath: string; args: seq[string]):
        tuple[output: string, exitCode: int] {.closure.} =
      uncontrolledExecArgvEx(@[executablePath] & args)

proc hcrDwarfToolHost*(searchPath: seq[string] = ambientSearchPath();
                       timeoutMs = HcrDwarfDumpTimeoutMs;
                       maxOutputBytes = HcrDwarfDumpMaxOutputBytes):
    DwarfToolHost =
  ## The DWARF dumpers the patch paths compare layouts with: the
  ## comparator's candidates resolved on PATH, run without a shell and within
  ## the time and output bounds.
  newDwarfToolHost(boundedDwarfDumpRunner(timeoutMs, maxOutputBytes),
    searchPath)

proc initHcrTypeBaseline*(objectPath: string): HcrTypeBaseline =
  ## The baseline of a program built from `objectPath`.
  HcrTypeBaseline(objectPath: objectPath)

const
  UnmeasuredAdvice = " A layout change cannot be ruled out, so the " &
    "patch is not sent: build the patchable object with debug information " &
    "(-g) and put one of dwarfdump, llvm-dwarfdump, objdump or readelf on PATH."
  RestartAdvice = " A layout change cannot be ruled out, so the patch is " &
    "not sent: restart the program to load this change."

proc isStandardLibraryName(name: string): bool =
  ## Types of the C++ standard library's own namespaces. The library is not
  ## rebuilt under a running program, so their layouts cannot change between
  ## a baseline and a patch; GCC describes several (`std::basic_ostream`) only
  ## where the library's vtables are emitted, which is never in the program.
  for prefix in ["std::", "__gnu_cxx::", "__cxxabiv1::", "__gnu_debug::"]:
    if name.startsWith(prefix):
      return true
  false

proc summarizeObjectTypes(objectPath, tool: string; model: DwarfModel;
                          patchedSymbols: openArray[string];
                          patchSide: bool): HcrObjectTypes =
  result.objectPath = objectPath
  result.tool = tool
  result.layouts = model.typeLayouts()
  result.describesTypes = model.describesTypes()
  result.shapes = model.unmeasuredShapes()
  if not patchSide:
    return
  var complete = initHashSet[string]()
  for layout in result.layouts:
    complete.incl layout.name
  var elided = initHashSet[string]()
  for t in model.functionTypeClosure(model.definedFunctions(patchedSymbols)):
    if not model.isDeclarationOnly(t) or
        not model.declarationMayStandForDefinition(model.unitOf(t)):
      continue
    let name = model.qualifiedName(t)
    if name.len == 0 or name in complete or isStandardLibraryName(name):
      continue
    elided.incl name
  for name in elided:
    result.elidedInPatchedCode.add name
  result.elidedInPatchedCode.sort()

type DumpAttempt = object
  ok: bool
  output: string
  probe: DwarfToolProbe

proc runCandidate(host: DwarfToolHost; binName: string; args: seq[string];
                  executablePath: string): DumpAttempt =
  result.probe = DwarfToolProbe(binName: binName, args: args,
    resolvedPath: executablePath)
  if executablePath.len == 0:
    result.probe.diagnostic = binName & " not found on the recorded search path"
    return
  result.probe.attempted = true
  try:
    let run = host.run(executablePath, args)
    result.probe.exitCode = run.exitCode
    result.probe.outputBytes = run.output.len
    if run.exitCode == 0 and run.output.len > 0:
      result.ok = true
      result.output = run.output
    else:
      result.probe.diagnostic = binName & " exited with code " & $run.exitCode
  except HcrDwarfDumpLimitExceeded:
    raise
  except CatchableError as e:
    result.probe.exitCode = -1
    result.probe.diagnostic = binName & " error: " & e.msg

proc accept(resolution: var DwarfToolResolution; probe: DwarfToolProbe) =
  var accepted = probe
  accepted.accepted = true
  resolution.probes.add accepted
  resolution.toolName = probe.binName
  resolution.resolvedExecutablePath = probe.resolvedPath
  resolution.argv = @[probe.resolvedPath] & probe.args

proc unmeasured(message, identity: string): ref HcrTypeLayoutUnmeasured =
  result = newException(HcrTypeLayoutUnmeasured, message)
  result.dwarfToolIdentity = identity

proc dumpBothUnbounded(baseline: var HcrTypeBaseline; newObject: string;
                       patchedSymbols: openArray[string]; host: DwarfToolHost;
                       patchTypes: var HcrObjectTypes;
                       patchFailedTools: var seq[string]) =
  ## Dump the baseline and the patch object with the SAME dumper: the first
  ## candidate that reads both. Dumpers do not print the same text, and one
  ## may fail on an object another reads (llvm-dwarfdump 18 refuses objects
  ## built with `-g3`), so letting each side fall back on its own compared
  ## two different tools' readings of one type.
  let oldCandidates = dwarfDumpCandidates(baseline.objectPath)
  let newCandidates = dwarfDumpCandidates(newObject)
  var oldResolution = DwarfToolResolution(searchPath: host.searchPath)
  var newResolution = DwarfToolResolution(searchPath: host.searchPath)
  var baselineRead = false
  var attempts: seq[string] = @[]
  var undescribed = ""
  var found = false
  for k in 0 ..< oldCandidates.len:
    let binName = oldCandidates[k].binName
    if found:
      oldResolution.probes.add DwarfToolProbe(binName: binName,
        args: oldCandidates[k].args)
      newResolution.probes.add DwarfToolProbe(binName: binName,
        args: newCandidates[k].args)
      continue
    let executable = resolveOnSearchPath(binName, host.searchPath)
    var oldTypes: HcrObjectTypes
    if baseline.measured and baseline.types.tool == binName:
      oldTypes = baseline.types
      for probe in baseline.types.resolution.probes:
        if probe.accepted:
          oldResolution.accept(probe)
      baselineRead = true
    elif binName in baseline.failedTools:
      oldResolution.probes.add DwarfToolProbe(binName: binName,
        args: oldCandidates[k].args, resolvedPath: executable,
        diagnostic: binName & " did not read this object earlier")
      newResolution.probes.add DwarfToolProbe(binName: binName,
        args: newCandidates[k].args)
      continue
    else:
      let attempt = runCandidate(host, binName, oldCandidates[k].args,
        executable)
      if not attempt.ok:
        oldResolution.probes.add attempt.probe
        newResolution.probes.add DwarfToolProbe(binName: binName,
          args: newCandidates[k].args)
        attempts.add "baseline: " & attempt.probe.diagnostic
        if executable.len > 0:
          baseline.failedTools.add binName
        continue
      let model = parseDwarfModel(attempt.output)
      if not model.hasUnits():
        oldResolution.probes.add attempt.probe
        newResolution.probes.add DwarfToolProbe(binName: binName,
          args: newCandidates[k].args)
        if undescribed.len == 0:
          undescribed = "the baseline object " & baseline.objectPath &
            " carries no debug information (" & binName &
            " found no compile unit in it)"
        baseline.failedTools.add binName
        continue
      oldResolution.accept(attempt.probe)
      oldTypes = summarizeObjectTypes(baseline.objectPath, binName, model,
        newSeq[string](), patchSide = false)
      oldTypes.resolution = oldResolution
      baseline.types = oldTypes
      baseline.measured = true
      baselineRead = true
    let attempt = runCandidate(host, binName, newCandidates[k].args,
      executable)
    if not attempt.ok:
      newResolution.probes.add attempt.probe
      attempts.add "patch: " & attempt.probe.diagnostic
      patchFailedTools.add binName
      continue
    let model = parseDwarfModel(attempt.output)
    if not model.hasUnits():
      newResolution.probes.add attempt.probe
      if undescribed.len == 0:
        undescribed = "the patch object " & newObject &
          " carries no debug information (" & binName &
          " found no compile unit in it)"
      patchFailedTools.add binName
      continue
    newResolution.accept(attempt.probe)
    patchTypes = summarizeObjectTypes(newObject, binName, model,
      patchedSymbols, patchSide = true)
    found = true
  patchTypes.resolution = newResolution
  if not found:
    let identity = dwarfToolIdentity(oldResolution) & "\n--\n" &
      dwarfToolIdentity(newResolution)
    if undescribed.len > 0:
      raise unmeasured("hcr patch refused: " & undescribed &
        ", so its type layouts cannot be compared." & UnmeasuredAdvice,
        identity)
    let role = if baselineRead: "patch" else: "baseline"
    let path = if baselineRead: newObject else: baseline.objectPath
    raise unmeasured("hcr patch refused: the type layouts of the " & role &
      " object " & path & " could not be read: no DWARF dumper read both " &
      "objects. Attempts: " & attempts.join("; ") & "." & UnmeasuredAdvice,
      identity)

proc dumpBoth(baseline: var HcrTypeBaseline; newObject: string;
              patchedSymbols: openArray[string]; host: DwarfToolHost;
              patchTypes: var HcrObjectTypes;
              patchFailedTools: var seq[string]) =
  try:
    dumpBothUnbounded(baseline, newObject, patchedSymbols, host, patchTypes,
      patchFailedTools)
  except HcrDwarfDumpLimitExceeded as e:
    raise unmeasured("hcr patch refused: dumping the DWARF of " &
      baseline.objectPath & " and " & newObject & " was stopped: " & e.msg &
      ", so their type layouts cannot be compared." & UnmeasuredAdvice, "")

proc layoutSize(size: int64): uint32 =
  if size <= 0: 0'u32
  elif size >= int64(high(uint32)): high(uint32)
  else: uint32(size)

proc measureHcrTypeLayoutChanges*(baseline: var HcrTypeBaseline;
                                  newObject: string;
                                  host = hcrDwarfToolHost();
                                  patchedSymbols: openArray[string] = []):
    HcrTypeLayoutMeasurement =
  ## Compares the type layouts the running program holds (`baseline`) with
  ## those of `newObject` (what the patch is cut from) and returns every type
  ## the comparator refuses as `changedTypes`, the set the agent's acceptance
  ## rule runs on. `patchedSymbols` names the patched function (symbol and
  ## source name); the C++ declaration check runs over the types its code
  ## uses, or over every function in the object when it is not found.
  ## Raises `HcrTypeLayoutUnmeasured` when the comparison cannot be made.
  var patchTypes: HcrObjectTypes
  var patchFailedTools: seq[string] = @[]
  dumpBoth(baseline, newObject, patchedSymbols, host, patchTypes,
    patchFailedTools)
  let oldTypes = baseline.types
  let identity = dwarfToolIdentity(oldTypes.resolution) & "\n--\n" &
    dwarfToolIdentity(patchTypes.resolution)
  for (role, types) in [("baseline", oldTypes), ("patch", patchTypes)]:
    if types.shapes.len > 0:
      raise unmeasured("hcr patch refused: the " & role & " object " &
        types.objectPath & " does not hold its own type layouts: it has " &
        types.shapes.join("; ") & ". Build the patchable object without " &
        "-gsplit-dwarf and -fdebug-types-section." & UnmeasuredAdvice,
        identity)
    if not types.describesTypes:
      raise unmeasured("hcr patch refused: the " & role & " object " &
        types.objectPath & " describes no types (built with -g1, or its " &
        "type information was stripped), so its type layouts cannot be " &
        "compared." & UnmeasuredAdvice, identity)
  var baselineNames = initHashSet[string]()
  for layout in oldTypes.layouts:
    baselineNames.incl layout.name
  var undescribed: seq[string] = @[]
  for layout in patchTypes.layouts:
    if layout.name notin baselineNames and
        not isStandardLibraryName(layout.name):
      undescribed.add layout.name
  if undescribed.len > 0:
    undescribed.sort()
    raise unmeasured("hcr patch refused: the patch object " & newObject &
      " describes " & undescribed.join(", ") & ", which the baseline " &
      "object " & oldTypes.objectPath & " does not describe completely, " &
      "so the layout the running program holds cannot be compared with " &
      "it." & RestartAdvice, identity)
  if patchTypes.elidedInPatchedCode.len > 0:
    raise unmeasured("hcr patch refused: the patched code uses " &
      patchTypes.elidedInPatchedCode.join(", ") & ", which the patch " &
      "object " & newObject & " only declares: the compiler described the " &
      "definition in another object, so its layout cannot be compared. " &
      "Build with -femit-class-debug-always (GCC) or -fstandalone-debug " &
      "(Clang) so the object describes it." & RestartAdvice, identity)
  let verdict = diffTypeLayouts(oldTypes.layouts, patchTypes.layouts)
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
  var names: seq[string] = @[]
  for name in changed.keys:
    names.add name
  names.sort()
  for name in names:
    result.changedTypes.add changed[name]
  result.reasons.sort()
  result.toolIdentity = identity
  result.baselineObject = oldTypes.objectPath
  result.patchObject = newObject
  result.patchTypes = patchTypes
  result.patchFailedTools = patchFailedTools

proc measureHcrTypeLayoutChanges*(oldObject, newObject: string;
                                  host = hcrDwarfToolHost();
                                  patchedSymbols: openArray[string] = []):
    HcrTypeLayoutMeasurement =
  ## One measurement against a program built from `oldObject`.
  var baseline = initHcrTypeBaseline(oldObject)
  measureHcrTypeLayoutChanges(baseline, newObject, host, patchedSymbols)

proc adoptHcrTypeBaseline*(baseline: var HcrTypeBaseline;
                           measurement: HcrTypeLayoutMeasurement) =
  ## The patch `measurement` was measured for has been APPLIED: the program
  ## now holds the patch object's layouts (a changed type was accepted only
  ## because it is managed, and its instances were migrated). The next patch
  ## is compared with those, not with the ones the program was built with,
  ## which would report the same change again with the old size. A type the
  ## patch object does not describe keeps its earlier layout.
  var merged = measurement.patchTypes
  var described = initHashSet[string]()
  for layout in merged.layouts:
    described.incl layout.name
  for layout in baseline.types.layouts:
    if layout.name notin described:
      merged.layouts.add layout
  merged.elidedInPatchedCode = @[]
  baseline.objectPath = measurement.patchObject
  baseline.types = merged
  baseline.measured = true
  baseline.failedTools = measurement.patchFailedTools

proc mergeHcrTypeLayoutChanges*(declared,
                                measured: openArray[HcrTypeLayoutChange]):
    seq[HcrTypeLayoutChange] =
  ## The `changedTypes` a patch carries: what its caller declared (a watch
  ## metadata document may), then every measured type the caller did not
  ## name. A declared type that was also measured carries the measured
  ## sizes: the objects, not the document, say what the sizes are.
  for change in declared:
    var entry = change
    for measuredChange in measured:
      if measuredChange.typeName == change.typeName:
        entry = measuredChange
        break
    result.add entry
  for change in measured:
    var named = false
    for entry in result:
      if entry.typeName == change.typeName:
        named = true
        break
    if not named:
      result.add change

proc hcrTypeLayoutJson*(measurement: HcrTypeLayoutMeasurement): JsonNode =
  ## The measurement as `patch-bundle-metadata.json` and
  ## `hcr-type-layout.json` record it.
  var changed = newJArray()
  for change in measurement.changedTypes:
    changed.add %*{
      "typeName": change.typeName,
      "oldSize": change.oldSize,
      "newSize": change.newSize
    }
  %*{
    "outcome": "measured",
    "baselineObject": measurement.baselineObject,
    "patchObject": measurement.patchObject,
    "changedTypes": changed,
    "reasons": measurement.reasons,
    "dwarfToolIdentity": measurement.toolIdentity
  }

proc hcrTypeLayoutRefusalJson*(baselineObject, patchObject: string;
                               refusal: ref HcrTypeLayoutUnmeasured):
    JsonNode =
  ## A measurement that could not be made, as `hcr-type-layout.json`
  ## records it: the patch was not sent, and this is the only record of why.
  %*{
    "outcome": "unmeasured",
    "baselineObject": baselineObject,
    "patchObject": patchObject,
    "refusal": refusal.msg,
    "dwarfToolIdentity": refusal.dwarfToolIdentity
  }
