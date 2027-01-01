## IDE-facing project-scoped event bus, bounded replay ring buffer,
## structured compiler diagnostics, canonical HCR lifecycle events, and
## runnable-discovery schema serialization for ``repro-daemon``.
##
## Every schema here is additive on top of user-daemon protocol 1.2 and gated
## by its individual feature flag (`project-event-subscribe`, `hcr-events`,
## `hcr-watch-routing`, `structured-diagnostics`, `runnables-discovery`).

import std/[algorithm, json, os, strutils, tables, times]

import blake3
import ./protocol

when defined(posix):
  import std/posix except Time

  const
    EventLockExclusive = 2.cint

  proc cFlockEvent(fd: cint; operation: cint): cint
    {.importc: "flock", header: "<sys/file.h>".}

const
  ProjectSnapshotSchemaId* = "reprobuild.daemon.project-snapshot.v1"
  ProjectSnapshotSchemaVersion* = 1
  RunnablesSchemaId* = "reprobuild.daemon.runnables.v1"
  RunnablesSchemaVersion* = 1
  CapabilitiesSchemaId* = "reprobuild.daemon.capabilities.v1"
  CapabilitiesSchemaVersion* = 1
  DefaultProjectEventRingCapacity* = 1024

type
  StructuredDiagnostic* = object
    file*: string
    line*: int
    col*: int
    endLine*: int
    endCol*: int
    severity*: string
    message*: string
    code*: string
    target*: string

  HcrSymbolTableSnapshot* = object
    generation*: int
    symbolCount*: int
    objectDigest*: string
    sourceDigest*: string
    debugInfoMode*: string

  HcrTargetState* = object
    target*: string
    state*: string
    generation*: int
    patchId*: string
    targetPid*: int64
    lastOccurredAtUnixMs*: int64
    symbolTable*: HcrSymbolTableSnapshot

  DaemonRunnableEntry* = object
    name*: string
    kind*: string
      ## One of "build", "run", "test", "watch", or "hcr".
    description*: string
    isDefault*: bool
    hcrCapable*: bool
    activities*: seq[string]

  DaemonRunnablesDocument* = object
    projectRoot*: string
    runnables*: seq[DaemonRunnableEntry]
    incomplete*: bool
      ## Some part of the project could not be read, so entries may be
      ## missing. Not on the wire: such a document answers the request that
      ## asked for it and is not kept for later ones.

proc stripAnsi*(text: string): string =
  ## Remove ANSI CSI/OSC escape sequences so structured diagnostic messages
  ## stay plain and suitable for Problems panels and editor tooltips.
  result = newStringOfCap(text.len)
  var i = 0
  while i < text.len:
    if text[i] == '\x1b':
      inc i
      if i < text.len and text[i] == '[':
        inc i
        while i < text.len and not (text[i] in {'@' .. '~'}):
          inc i
        if i < text.len:
          inc i
      elif i < text.len and text[i] == ']':
        inc i
        while i < text.len:
          if text[i] == '\x07':
            inc i
            break
          if text[i] == '\x1b' and i + 1 < text.len and text[i + 1] == '\\':
            i += 2
            break
          inc i
      elif i < text.len:
        inc i
    else:
      result.add(text[i])
      inc i

proc normalizeDiagnosticFile*(filePath, projectRoot: string): string =
  ## Normalize a diagnostic path against canonical ``projectRoot`` (returning a
  ## clean forward-slash project-relative path when inside ``projectRoot``, or
  ## a normalized absolute path otherwise).
  let trimmed = filePath.strip()
  if trimmed.len == 0:
    return ""
  var resolved = trimmed
  if not resolved.isAbsolute and projectRoot.len > 0:
    resolved = os.normalizedPath(projectRoot / resolved)
  else:
    resolved = os.normalizedPath(resolved)
  if projectRoot.len > 0:
    var rootNorm =
      try:
        canonicalizeProjectRoot(projectRoot)
      except ValueError:
        os.normalizedPath(projectRoot)
    let resolvedCanon =
      try:
        if fileExists(resolved) or dirExists(resolved):
          os.normalizedPath(expandFilename(resolved))
        else:
          resolved
      except OSError:
        resolved
    let prefix =
      if rootNorm.endsWith($DirSep): rootNorm
      else: rootNorm & $DirSep
    if resolvedCanon.startsWith(prefix):
      return resolvedCanon[prefix.len .. ^1].replace('\\', '/')
    if resolved.startsWith(prefix):
      return resolved[prefix.len .. ^1].replace('\\', '/')
  resolved.replace('\\', '/')

proc normalizeSeverity(raw: string): string =
  case raw.strip().toLowerAscii()
  of "error", "fatal error", "fatal": "error"
  of "warning", "warn": "warning"
  of "note", "info", "remark": "info"
  of "hint": "hint"
  else: ""

proc extractTrailingBracketCode(msg: var string): string =
  ## Pull a trailing `[-Wfoo]` or `[CodeName]` diagnostic identifier off `msg`
  ## when present.
  let trimmed = msg.strip()
  if trimmed.len >= 3 and trimmed[^1] == ']':
    let openIdx = trimmed.rfind('[')
    if openIdx > 0 and trimmed[openIdx - 1] == ' ':
      let candidate = trimmed[openIdx + 1 .. ^2].strip()
      if candidate.len > 0 and not candidate.contains(' '):
        msg = trimmed[0 ..< openIdx].strip()
        if candidate.startsWith("-W") and candidate.len > 2:
          return candidate[2 .. ^1]
        return candidate
  ""

proc parsePosInt(s: string; val: var int): bool =
  if s.len == 0:
    return false
  for ch in s:
    if ch notin {'0' .. '9'}:
      return false
  try:
    val = parseInt(s)
    val > 0
  except ValueError:
    false

proc tryParseClangGccLine(line, projectRoot, target: string;
                          diag: var StructuredDiagnostic): bool =
  ## Parse `<file>:<line>[:<col>]: <severity>: <message> [<code>]`.
  # Find ": <severity>:" separator.
  const sevMarkers = [
    ": fatal error: ",
    ": error: ",
    ": warning: ",
    ": note: ",
    ": remark: "
  ]
  var markerIdx = -1
  var markerLen = 0
  var rawSev = ""
  for m in sevMarkers:
    let idx = line.find(m)
    if idx > 0 and (markerIdx < 0 or idx < markerIdx):
      markerIdx = idx
      markerLen = m.len
      rawSev = m[2 ..< m.len - 2]
  if markerIdx < 0:
    return false
  let sev = normalizeSeverity(rawSev)
  if sev.len == 0:
    return false
  let locPart = line[0 ..< markerIdx]
  var message = line[markerIdx + markerLen .. ^1].strip()
  if message.len == 0:
    return false
  let code = extractTrailingBracketCode(message)
  # Parse trailing :<line> or :<line>:<col> from locPart (preserving Windows C:\).
  let lastColon = locPart.rfind(':')
  if lastColon <= 0:
    return false
  var lineNum = 0
  var colNum = 0
  var filePart = ""
  var numA = 0
  if parsePosInt(locPart[lastColon + 1 .. ^1], numA):
    let beforeLast = locPart[0 ..< lastColon]
    let prevColon = beforeLast.rfind(':')
    var numB = 0
    if prevColon > 0 and parsePosInt(beforeLast[prevColon + 1 .. ^1], numB):
      lineNum = numB
      colNum = numA
      filePart = beforeLast[0 ..< prevColon]
    else:
      lineNum = numA
      colNum = 0
      filePart = beforeLast
  else:
    return false
  if filePart.len == 0:
    return false
  diag = StructuredDiagnostic(
    file: normalizeDiagnosticFile(filePart, projectRoot),
    line: lineNum,
    col: colNum,
    severity: sev,
    message: message,
    code: code,
    target: target)
  true

proc tryParseNimLine(line, projectRoot, target: string;
                     diag: var StructuredDiagnostic): bool =
  ## Parse `<file>(<line>, <col>) <Error|Warning|Hint>: <message> [Code]`.
  let closeParen = line.find(") ")
  if closeParen <= 0:
    return false
  let openParen = line.rfind('(', last = closeParen)
  if openParen <= 0:
    return false
  let coords = line[openParen + 1 ..< closeParen].split(',')
  if coords.len != 2:
    return false
  var lineNum = 0
  var colNum = 0
  if not parsePosInt(coords[0].strip(), lineNum):
    return false
  if not parsePosInt(coords[1].strip(), colNum):
    return false
  let rest = line[closeParen + 2 .. ^1]
  let colonIdx = rest.find(':')
  if colonIdx <= 0:
    return false
  let sev = normalizeSeverity(rest[0 ..< colonIdx])
  if sev.len == 0:
    return false
  var message = rest[colonIdx + 1 .. ^1].strip()
  if message.len == 0:
    return false
  let code = extractTrailingBracketCode(message)
  let filePart = line[0 ..< openParen].strip()
  if filePart.len == 0:
    return false
  diag = StructuredDiagnostic(
    file: normalizeDiagnosticFile(filePart, projectRoot),
    line: lineNum,
    col: colNum,
    severity: sev,
    message: message,
    code: code,
    target: target)
  true

proc tryParseMsvcLine(line, projectRoot, target: string;
                      diag: var StructuredDiagnostic): bool =
  ## Parse `<file>(<line>[,<col>]): <error|warning|note> <code>: <message>`.
  let sep = line.find("): ")
  if sep <= 0:
    return false
  let openParen = line.rfind('(', last = sep)
  if openParen <= 0:
    return false
  let coords = line[openParen + 1 ..< sep].split(',')
  if coords.len notin [1, 2]:
    return false
  var lineNum = 0
  var colNum = 0
  if not parsePosInt(coords[0].strip(), lineNum):
    return false
  if coords.len == 2 and not parsePosInt(coords[1].strip(), colNum):
    return false
  let rest = line[sep + 3 .. ^1].strip()
  let colonIdx = rest.find(':')
  if colonIdx <= 0:
    return false
  let headParts = rest[0 ..< colonIdx].strip().splitWhitespace()
  if headParts.len == 0:
    return false
  let sev = normalizeSeverity(headParts[0])
  if sev.len == 0:
    return false
  let code = if headParts.len >= 2: headParts[1] else: ""
  let message = rest[colonIdx + 1 .. ^1].strip()
  if message.len == 0:
    return false
  let filePart = line[0 ..< openParen].strip()
  if filePart.len == 0:
    return false
  diag = StructuredDiagnostic(
    file: normalizeDiagnosticFile(filePart, projectRoot),
    line: lineNum,
    col: colNum,
    severity: sev,
    message: message,
    code: code,
    target: target)
  true

proc parseCompilerDiagnostics*(rawText, projectRoot, target: string):
    seq[StructuredDiagnostic] =
  ## Extract structured compiler diagnostics from raw build/HCR output.
  ## Strips ANSI escape sequences and normalizes file paths against
  ## ``projectRoot``.
  let clean = stripAnsi(rawText)
  for rawLine in clean.splitLines():
    let line = rawLine.strip()
    if line.len == 0:
      continue
    var diag: StructuredDiagnostic
    if tryParseClangGccLine(line, projectRoot, target, diag) or
        tryParseNimLine(line, projectRoot, target, diag) or
        tryParseMsvcLine(line, projectRoot, target, diag):
      result.add(diag)

proc structuredDiagnosticToJson*(d: StructuredDiagnostic): JsonNode =
  result = %*{
    "file": d.file,
    "line": d.line,
    "col": d.col,
    "severity": if d.severity.len > 0: d.severity else: "error",
    "message": stripAnsi(d.message),
    "code": d.code,
    "target": d.target
  }
  if d.endLine > 0:
    result["endLine"] = %d.endLine
  if d.endCol > 0:
    result["endCol"] = %d.endCol

proc structuredDiagnosticPayloadJson*(d: StructuredDiagnostic): string =
  $(%*{"diagnostic": structuredDiagnosticToJson(d)})

proc stringArrayJson(items: openArray[string]): JsonNode =
  result = newJArray()
  for item in items:
    result.add(%item)

proc hcrCompilingPayloadJson*(target: string; changedFiles: openArray[string];
                              cycleId, generation: int): string =
  $(%*{
    "hcrPhase": "hcr_compiling",
    "target": target,
    "changedFiles": stringArrayJson(changedFiles),
    "cycleId": cycleId,
    "generation": generation
  })

proc hcrPatchPlannedPayloadJson*(target, patchId: string; generation: int;
                                 changedSymbols: openArray[string];
                                 objectDigest: string): string =
  $(%*{
    "hcrPhase": "hcr_patch_planned",
    "target": target,
    "patchId": patchId,
    "generation": generation,
    "changedSymbols": stringArrayJson(changedSymbols),
    "objectDigest": objectDigest
  })

proc hcrReloadedPayloadJson*(target, patchId: string; generation: int;
                             changedFiles, changedSymbols: openArray[string];
                             targetPid, occurredAtUnixMs: int64;
                             durationMs: int64 = -1;
                             objectDigest = ""; sourceDigest = "";
                             debugInfoMode = "embedded";
                             symbolCount = 0): string =
  var node = %*{
    "hcrPhase": "hcr_reloaded",
    "target": target,
    "patchId": patchId,
    "generation": generation,
    "changedFiles": stringArrayJson(changedFiles),
    "changedSymbols": stringArrayJson(changedSymbols),
    "targetPid": targetPid,
    "occurredAtUnixMs": occurredAtUnixMs
  }
  if durationMs >= 0:
    node["durationMs"] = %durationMs
  if objectDigest.len > 0:
    node["objectDigest"] = %objectDigest
  if sourceDigest.len > 0:
    node["sourceDigest"] = %sourceDigest
  if debugInfoMode.len > 0:
    node["debugInfoMode"] = %debugInfoMode
  if symbolCount > 0:
    node["symbolCount"] = %symbolCount
  $node

proc hcrFailedPayloadJson*(target, patchId: string; generation: int;
                           reason: string;
                           diagnostics: openArray[StructuredDiagnostic]):
    string =
  var diagArr = newJArray()
  for d in diagnostics:
    diagArr.add(structuredDiagnosticToJson(d))
  $(%*{
    "hcrPhase": "hcr_failed",
    "target": target,
    "patchId": patchId,
    "generation": generation,
    "reason": stripAnsi(reason),
    "diagnostics": diagArr
  })

proc parsePayloadObject(payloadJson: string): JsonNode =
  if payloadJson.len == 0:
    return nil
  try:
    let parsed = parseJson(payloadJson)
    if parsed.kind == JObject:
      return parsed
  except CatchableError:
    discard
  nil

proc buildEventToJson*(event: UserDaemonBuildEvent): JsonNode =
  ## Render a ``UserDaemonBuildEvent`` into its canonical
  ## ``reprobuild.daemon.build-event.v1`` JSON object for SSE ``data:`` frames
  ## and ring-buffer persistence.
  result = %*{
    "schemaId":
      (if event.schemaId.len > 0: event.schemaId else: BuildEventSchemaId),
    "schemaVersion":
      (if event.schemaVersion > 0: int(event.schemaVersion)
       else: int(BuildEventSchemaVersion)),
    "eventId": event.eventId,
    "occurredAtUnixMs": event.occurredAtUnixMs,
    "runId": event.runId,
    "sessionId": event.sessionId,
    "projectRoot": event.projectRoot,
    "command": event.command,
    "kind": $event.kind,
    "severity": event.severity,
    "message": event.message,
    "terminal": event.terminal,
    "exitCode": event.exitCode,
    "payloadJson": event.payloadJson
  }
  let parsed = parsePayloadObject(event.payloadJson)
  if parsed != nil:
    result["payload"] = parsed

proc parseBuildEventFromJson*(node: JsonNode): UserDaemonBuildEvent =
  let kindStr = node{"kind"}.getStr("diagnostic")
  let kind =
    case kindStr
    of "accepted": bekAccepted
    of "diagnostic": bekDiagnostic
    of "unsupported": bekUnsupported
    of "cancelled": bekCancelled
    of "finished": bekFinished
    else: bekDiagnostic
  UserDaemonBuildEvent(
    schemaId: node{"schemaId"}.getStr(BuildEventSchemaId),
    schemaVersion: uint16(node{"schemaVersion"}.getInt(int(BuildEventSchemaVersion))),
    eventId: uint64(max(0'i64, node{"eventId"}.getBiggestInt(0))),
    occurredAtUnixMs: node{"occurredAtUnixMs"}.getBiggestInt(0),
    runId: node{"runId"}.getStr(),
    sessionId: node{"sessionId"}.getStr(),
    projectRoot: node{"projectRoot"}.getStr(),
    command: node{"command"}.getStr(),
    kind: kind,
    severity: node{"severity"}.getStr("info"),
    message: node{"message"}.getStr(),
    terminal: node{"terminal"}.getBool(false),
    exitCode: node{"exitCode"}.getInt(0),
    payloadJson: node{"payloadJson"}.getStr())

proc sseEventNameFor*(event: UserDaemonBuildEvent): string =
  ## Canonical SSE ``event:`` name for a ``reprobuild.daemon.build-event.v1``
  ## envelope: one of ``snapshot``, ``hcr``, ``diagnostic``, ``watch``, or
  ## ``build``.
  let parsed = parsePayloadObject(event.payloadJson)
  if parsed != nil:
    if parsed{"eventType"}.getStr() == "snapshot":
      return "snapshot"
    if parsed.hasKey("hcrPhase"):
      return "hcr"
    if parsed.hasKey("diagnostic") and parsed["diagnostic"].kind == JObject:
      return "diagnostic"
  if event.command == "hcr":
    return "hcr"
  if event.command == "watch":
    return "watch"
  "build"

proc formatSseFrame*(eventId: uint64; eventName, dataJson: string): string =
  ## Format one Server-Sent Events frame with ``id:``, ``event:``, and ``data:``
  ## lines (splitting multi-line data defensively per the SSE specification).
  result = "id: " & $eventId & "\n" & "event: " & eventName & "\n"
  for line in dataJson.splitLines():
    result.add("data: " & line & "\n")
  result.add("\n")

proc runnablesDocumentToJson*(doc: DaemonRunnablesDocument): JsonNode =
  var arr = newJArray()
  for entry in doc.runnables:
    var acts = newJArray()
    for act in entry.activities:
      acts.add(%act)
    arr.add(%*{
      "name": entry.name,
      "kind": entry.kind,
      "description": entry.description,
      "default": entry.isDefault,
      "hcrCapable": entry.hcrCapable,
      "activities": acts
    })
  %*{
    "schemaId": RunnablesSchemaId,
    "schemaVersion": RunnablesSchemaVersion,
    "projectRoot": doc.projectRoot,
    "runnables": arr
  }

# ---------------------------------------------------------------------------
# Cross-process per-project event bus & bounded replay ring buffer
# ---------------------------------------------------------------------------

proc projectEventKey*(canonicalProjectRoot: string): string =
  blake3.digest(canonicalProjectRoot).toHex()[0 ..< 16].toLowerAscii()

proc projectEventDir*(stateDir, canonicalProjectRoot: string): string =
  stateDir / "project-events" / projectEventKey(canonicalProjectRoot)

proc projectEventLogPath*(stateDir, canonicalProjectRoot: string): string =
  projectEventDir(stateDir, canonicalProjectRoot) / "events.jsonl"

proc projectEventLockPath(stateDir, canonicalProjectRoot: string): string =
  projectEventDir(stateDir, canonicalProjectRoot) / "events.lock"

proc projectEventMetaPath(stateDir, canonicalProjectRoot: string): string =
  projectEventDir(stateDir, canonicalProjectRoot) / "meta.json"

type
  ProjectEventFileLock = object
    when defined(posix):
      fd: cint
    else:
      lockPath: string
      held: bool

proc acquireProjectEventLock(lockPath: string): ProjectEventFileLock =
  createDir(parentDir(lockPath))
  when defined(posix):
    let fd = posix.open(lockPath.cstring, O_RDWR or O_CREAT or O_CLOEXEC,
      Mode(0o600))
    if fd >= 0:
      while cFlockEvent(fd, EventLockExclusive) != 0 and errno == EINTR:
        discard
    result.fd = fd
  else:
    result.lockPath = lockPath
    result.held = false

proc releaseProjectEventLock(lk: var ProjectEventFileLock) =
  when defined(posix):
    if lk.fd >= 0:
      discard posix.close(lk.fd)
      lk.fd = -1
  else:
    lk.held = false

type
  ProjectEventMeta = object
    daemonGeneration: string
    latestEventId: uint64
    oldestEventId: uint64
    lastProjectState: string
    hcrByTarget: Table[string, HcrTargetState]

proc defaultProjectEventMeta(generation: string): ProjectEventMeta =
  ProjectEventMeta(
    daemonGeneration: generation,
    latestEventId: 0'u64,
    oldestEventId: 0'u64,
    lastProjectState: "idle",
    hcrByTarget: initTable[string, HcrTargetState]())

proc readProjectEventMetaLocked(path, currentGeneration: string):
    ProjectEventMeta =
  if not fileExists(path):
    return defaultProjectEventMeta(currentGeneration)
  try:
    let node = parseJson(readFile(path))
    let gen = node{"daemonGeneration"}.getStr()
    if currentGeneration.len > 0 and gen != currentGeneration:
      # A new daemon generation started (e.g. `--dev` self-restart): reset
      # per-generation ring buffer metadata so stale `afterEventId` triggers
      # `replayGap: true`.
      return defaultProjectEventMeta(currentGeneration)
    result = ProjectEventMeta(
      daemonGeneration: if gen.len > 0: gen else: currentGeneration,
      latestEventId: uint64(max(0'i64, node{"latestEventId"}.getBiggestInt(0))),
      oldestEventId: uint64(max(0'i64, node{"oldestEventId"}.getBiggestInt(0))),
      lastProjectState: node{"lastProjectState"}.getStr("idle"),
      hcrByTarget: initTable[string, HcrTargetState]())
    let hcrNode = node{"hcr"}
    if hcrNode != nil and hcrNode.kind == JArray:
      for item in hcrNode:
        let target = item{"target"}.getStr()
        if target.len == 0:
          continue
        let sym = item{"symbolTable"}
        var symSnap: HcrSymbolTableSnapshot
        if sym != nil and sym.kind == JObject:
          symSnap = HcrSymbolTableSnapshot(
            generation: sym{"generation"}.getInt(0),
            symbolCount: sym{"symbolCount"}.getInt(0),
            objectDigest: sym{"objectDigest"}.getStr(),
            sourceDigest: sym{"sourceDigest"}.getStr(),
            debugInfoMode: sym{"debugInfoMode"}.getStr("embedded"))
        result.hcrByTarget[target] = HcrTargetState(
          target: target,
          state: item{"state"}.getStr("idle"),
          generation: item{"generation"}.getInt(0),
          patchId: item{"patchId"}.getStr(),
          targetPid: item{"targetPid"}.getBiggestInt(0),
          lastOccurredAtUnixMs: item{"lastOccurredAtUnixMs"}.getBiggestInt(0),
          symbolTable: symSnap)
  except CatchableError:
    result = defaultProjectEventMeta(currentGeneration)

proc hcrTargetStateToJson*(state: HcrTargetState): JsonNode =
  %*{
    "target": state.target,
    "state": state.state,
    "generation": state.generation,
    "patchId": state.patchId,
    "targetPid": state.targetPid,
    "lastOccurredAtUnixMs": state.lastOccurredAtUnixMs,
    "symbolTable": {
      "generation": state.symbolTable.generation,
      "symbolCount": state.symbolTable.symbolCount,
      "objectDigest": state.symbolTable.objectDigest,
      "sourceDigest": state.symbolTable.sourceDigest,
      "debugInfoMode":
        (if state.symbolTable.debugInfoMode.len > 0:
          state.symbolTable.debugInfoMode
        else: "embedded")
    }
  }

proc writeProjectEventMetaLocked(path: string; meta: ProjectEventMeta) =
  var hcrArr = newJArray()
  var targets: seq[string] = @[]
  for target in meta.hcrByTarget.keys:
    targets.add(target)
  targets.sort()
  for target in targets:
    hcrArr.add(hcrTargetStateToJson(meta.hcrByTarget[target]))
  let payload = $(%*{
    "daemonGeneration": meta.daemonGeneration,
    "latestEventId": meta.latestEventId,
    "oldestEventId": meta.oldestEventId,
    "lastProjectState": meta.lastProjectState,
    "hcr": hcrArr
  })
  let tmpPath = path & ".tmp." & $getCurrentProcessId()
  writeFile(tmpPath, payload)
  moveFile(tmpPath, path)

proc foldEventIntoMeta(meta: var ProjectEventMeta; event: UserDaemonBuildEvent) =
  let payload = parsePayloadObject(event.payloadJson)
  if payload != nil and payload.hasKey("hcrPhase"):
    let phase = payload["hcrPhase"].getStr()
    let target = payload{"target"}.getStr()
    if target.len > 0:
      var st = meta.hcrByTarget.getOrDefault(target, HcrTargetState(
        target: target,
        state: "idle",
        symbolTable: HcrSymbolTableSnapshot(debugInfoMode: "embedded")))
      st.lastOccurredAtUnixMs = event.occurredAtUnixMs
      if payload.hasKey("generation"):
        st.generation = payload["generation"].getInt(st.generation)
        st.symbolTable.generation = st.generation
      if payload.hasKey("patchId") and payload["patchId"].getStr().len > 0:
        st.patchId = payload["patchId"].getStr()
      if payload.hasKey("targetPid") and payload["targetPid"].getBiggestInt(0) > 0:
        st.targetPid = payload["targetPid"].getBiggestInt(0)
      if payload.hasKey("objectDigest") and payload["objectDigest"].getStr().len > 0:
        st.symbolTable.objectDigest = payload["objectDigest"].getStr()
      if payload.hasKey("sourceDigest") and payload["sourceDigest"].getStr().len > 0:
        st.symbolTable.sourceDigest = payload["sourceDigest"].getStr()
      if payload.hasKey("debugInfoMode") and payload["debugInfoMode"].getStr().len > 0:
        st.symbolTable.debugInfoMode = payload["debugInfoMode"].getStr()
      if payload.hasKey("symbolCount") and payload["symbolCount"].getInt(0) > 0:
        st.symbolTable.symbolCount = payload["symbolCount"].getInt(0)
      elif payload.hasKey("changedSymbols") and payload["changedSymbols"].kind == JArray and
          payload["changedSymbols"].len > 0 and st.symbolTable.symbolCount == 0:
        st.symbolTable.symbolCount = payload["changedSymbols"].len
      case phase
      of "hcr_compiling", "hcr_patch_planned":
        st.state = "compiling"
        meta.lastProjectState = "compiling"
      of "hcr_reloaded":
        st.state = "reloaded"
        meta.lastProjectState = "reloaded"
      of "hcr_failed":
        st.state = "failed"
        meta.lastProjectState = "failed"
      else:
        discard
      meta.hcrByTarget[target] = st
    return

  # Fold non-HCR build/watch lifecycle transitions into lastProjectState.
  case event.kind
  of bekAccepted:
    if event.command == "build":
      meta.lastProjectState = "compiling"
  of bekFinished:
    if event.exitCode == 0:
      if meta.lastProjectState != "reloaded":
        meta.lastProjectState = "idle"
    else:
      meta.lastProjectState = "failed"
  of bekCancelled:
    meta.lastProjectState = "idle"
  of bekUnsupported:
    discard
  of bekDiagnostic:
    if event.severity == "error" and payload != nil and payload.hasKey("diagnostic"):
      meta.lastProjectState = "failed"

proc readStoredEventsLocked(logPath, expectedGeneration: string):
    seq[UserDaemonBuildEvent] =
  if not fileExists(logPath):
    return @[]
  try:
    for line in readFile(logPath).splitLines():
      if line.len == 0:
        continue
      let node = parseJson(line)
      if expectedGeneration.len > 0:
        let gen = node{"daemonGeneration"}.getStr()
        if gen.len > 0 and gen != expectedGeneration:
          continue
      result.add(parseBuildEventFromJson(node))
  except CatchableError:
    result = @[]

proc encodeStoredEventLine(event: UserDaemonBuildEvent;
                           daemonGeneration: string): string =
  var node = buildEventToJson(event)
  if daemonGeneration.len > 0:
    node["daemonGeneration"] = %daemonGeneration
  $node

proc publishProjectEvent*(stateDir, daemonGeneration: string;
                          event: UserDaemonBuildEvent;
                          ringCapacity = DefaultProjectEventRingCapacity):
    UserDaemonBuildEvent {.discardable.} =
  ## Append ``event`` to the canonical per-project bounded event ring buffer,
  ## assigning a strictly monotonic per-project ``eventId`` under lock and
  ## updating the project's HCR/status summary. Returns the published event
  ## with its assigned ``eventId`` and canonicalized ``projectRoot``.
  result = event
  if stateDir.len == 0 or event.projectRoot.len == 0:
    return
  let canonicalRoot =
    try:
      canonicalizeProjectRoot(event.projectRoot)
    except ValueError:
      return
  result.projectRoot = canonicalRoot
  if result.schemaId.len == 0:
    result.schemaId = BuildEventSchemaId
  if result.schemaVersion == 0:
    result.schemaVersion = BuildEventSchemaVersion
  if result.occurredAtUnixMs == 0:
    let now = getTime()
    result.occurredAtUnixMs = now.toUnix * 1000 + int64(now.nanosecond div 1_000_000)

  let cap = max(1, ringCapacity)
  let logPath = projectEventLogPath(stateDir, canonicalRoot)
  let metaPath = projectEventMetaPath(stateDir, canonicalRoot)
  var lk = acquireProjectEventLock(projectEventLockPath(stateDir, canonicalRoot))
  defer: releaseProjectEventLock(lk)

  var meta = readProjectEventMetaLocked(metaPath, daemonGeneration)
  let generationReset = meta.latestEventId == 0'u64
  if generationReset and fileExists(logPath):
    try: removeFile(logPath)
    except OSError: discard

  meta.latestEventId = meta.latestEventId + 1'u64
  if meta.oldestEventId == 0'u64:
    meta.oldestEventId = meta.latestEventId
  result.eventId = meta.latestEventId
  foldEventIntoMeta(meta, result)

  # Append the new event line.
  createDir(parentDir(logPath))
  block:
    var f = open(logPath, fmAppend)
    defer: f.close()
    f.writeLine(encodeStoredEventLine(result, daemonGeneration))

  # Enforce bounded ring buffer retention: keep at least `cap` most recent
  # events, compacting when the retained count exceeds `cap`.
  let retainedCount = int(meta.latestEventId - meta.oldestEventId + 1'u64)
  if retainedCount > cap:
    let events = readStoredEventsLocked(logPath, daemonGeneration)
    let keepStart = max(0, events.len - cap)
    var buf = ""
    for i in keepStart ..< events.len:
      buf.add(encodeStoredEventLine(events[i], daemonGeneration) & "\n")
    let tmpLog = logPath & ".tmp." & $getCurrentProcessId()
    writeFile(tmpLog, buf)
    moveFile(tmpLog, logPath)
    if keepStart < events.len:
      meta.oldestEventId = events[keepStart].eventId
    else:
      meta.oldestEventId = meta.latestEventId

  writeProjectEventMetaLocked(metaPath, meta)

proc projectEventLogStamp*(stateDir, canonicalProjectRoot: string): string =
  ## Cheap stat-based stamp for idle SSE/IPC fan-out loops.
  let logPath = projectEventLogPath(stateDir, canonicalProjectRoot)
  try:
    let info = getFileInfo(logPath)
    $info.id.device & ":" & $info.id.file & ":" & $info.size & ":" &
      $info.lastWriteTime.toUnix & "." & $info.lastWriteTime.nanosecond
  except OSError:
    ""

proc sessionCommandForMode(mode: string): string =
  case mode
  of "hcr-watch": "hcr"
  of "watch": "watch"
  else: "build"

proc sessionIsActiveState(state: string): bool =
  state in ["accepted", "running", "watching", "idle", "cancelling"]

proc computeProjectState(meta: ProjectEventMeta;
                         activeSessions: openArray[UserDaemonSession]): string =
  for s in activeSessions:
    if s.mode == "build" and s.state in ["accepted", "running"]:
      return "compiling"
  if meta.lastProjectState in ["idle", "compiling", "reloaded", "failed"]:
    return meta.lastProjectState
  "idle"

proc activeSessionToSnapshotJson*(session: UserDaemonSession): JsonNode =
  let target =
    if session.selectedRoots.len > 0: session.selectedRoots[0]
    else: ""
  %*{
    "sessionId": session.sessionId,
    "runId": session.sessionId,
    "command": sessionCommandForMode(session.mode),
    "mode": session.mode,
    "state": session.state,
    "target": target,
    "selectedRoots": stringArrayJson(session.selectedRoots),
    "watchedPaths": stringArrayJson(session.watchedPaths),
    "startedAtUnix": session.startedAtUnix,
    "lastResult": session.lastResult
  }

proc readProjectEventSnapshot*(
    stateDir, daemonGeneration, projectRoot: string;
    afterEventId: uint64;
    allSessions: openArray[UserDaemonSession]):
    tuple[snapshotJson: JsonNode; replayEvents: seq[UserDaemonBuildEvent];
          latestEventId: uint64; replayGap: bool] =
  ## Build the immediate `reprobuild.daemon.project-snapshot.v1` payload and
  ## compute bounded replay events for a passive subscriber.
  let canonicalRoot = canonicalizeProjectRoot(projectRoot)
  let logPath = projectEventLogPath(stateDir, canonicalRoot)
  let metaPath = projectEventMetaPath(stateDir, canonicalRoot)
  var lk = acquireProjectEventLock(projectEventLockPath(stateDir, canonicalRoot))
  defer: releaseProjectEventLock(lk)

  let meta = readProjectEventMetaLocked(metaPath, daemonGeneration)
  let retained = readStoredEventsLocked(logPath, daemonGeneration)

  var oldestRetained = 0'u64
  var latestRetained = meta.latestEventId
  if retained.len > 0:
    oldestRetained = retained[0].eventId
    if retained[^1].eventId > latestRetained:
      latestRetained = retained[^1].eventId

  var replayGap = false
  var replayEvents: seq[UserDaemonBuildEvent] = @[]
  if afterEventId > 0'u64:
    if latestRetained == 0'u64:
      # Daemon has no events in this generation (e.g. fresh start or after
      # `--dev` self-restart), so the client's prior cursor cannot be replayed.
      replayGap = true
    elif afterEventId > latestRetained:
      # Client cursor belongs to a prior generation with higher event IDs.
      replayGap = true
    elif afterEventId == latestRetained:
      # Client is already caught up to the latest event in this generation.
      replayGap = false
    elif oldestRetained > 0'u64 and afterEventId + 1'u64 < oldestRetained:
      # One or more events between afterEventId and oldestRetained were evicted.
      replayGap = true
    else:
      for ev in retained:
        if ev.eventId > afterEventId:
          replayEvents.add(ev)

  var matchingActive: seq[UserDaemonSession] = @[]
  for s in allSessions:
    if not sessionIsActiveState(s.state):
      continue
    let sRoot =
      try: canonicalizeProjectRoot(s.projectRoot)
      except ValueError: ""
    if sRoot == canonicalRoot:
      matchingActive.add(s)

  var activeArr = newJArray()
  for s in matchingActive:
    activeArr.add(activeSessionToSnapshotJson(s))

  var hcrArr = newJArray()
  var targets: seq[string] = @[]
  for t in meta.hcrByTarget.keys:
    targets.add(t)
  targets.sort()
  for t in targets:
    hcrArr.add(hcrTargetStateToJson(meta.hcrByTarget[t]))

  let snapshot = %*{
    "schemaId": ProjectSnapshotSchemaId,
    "schemaVersion": ProjectSnapshotSchemaVersion,
    "eventType": "snapshot",
    "projectRoot": canonicalRoot,
    "daemonGeneration": daemonGeneration,
    "protocolMajor": int(UserDaemonProtocolMajor),
    "protocolMinor": int(UserDaemonProtocolMinor),
    "featureFlags": UserDaemonFeatureFlags,
    "latestEventId": latestRetained,
    "replayGap": replayGap,
    "projectState": computeProjectState(meta, matchingActive),
    "activeSessions": activeArr,
    "hcr": hcrArr
  }
  (snapshotJson: snapshot, replayEvents: replayEvents,
   latestEventId: latestRetained, replayGap: replayGap)

proc readProjectEventsAfter*(stateDir, daemonGeneration, projectRoot: string;
                             afterEventId: uint64):
    seq[UserDaemonBuildEvent] =
  let canonicalRoot = canonicalizeProjectRoot(projectRoot)
  let logPath = projectEventLogPath(stateDir, canonicalRoot)
  if not fileExists(logPath):
    return @[]
  var lk = acquireProjectEventLock(projectEventLockPath(stateDir, canonicalRoot))
  defer: releaseProjectEventLock(lk)
  for ev in readStoredEventsLocked(logPath, daemonGeneration):
    if ev.eventId > afterEventId:
      result.add(ev)
