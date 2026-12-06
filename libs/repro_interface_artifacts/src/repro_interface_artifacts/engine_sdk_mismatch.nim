## Naming the mismatch between the engine that GENERATES an interface
## extraction runner and the reprobuild SDK that runner is compiled against.
##
## Interface extraction (`extractInterfaceFromModuleBody`) writes a small
## main module, `extract_runner_<digest>.nim`, that imports the recipe and
## calls SDK procs (`artifactFromRegisteredDsl`,
## `writeInterfaceArtifactRecipeRelative`, …). The runner's TEXT is the
## engine's; the procs it calls come from the reprobuild tree the recipe
## compiles against (`recipeSdkRoot`). When that tree is older (or newer)
## than the engine, a proc the runner calls may not exist there, and the
## runner fails to compile with `undeclared identifier`. Nothing in the
## recipe is at fault, so the pre-push gate must not say "make the recipe
## readable" (Unified-Locking-And-Hooks.md §13.5, "An engine the recipe's
## SDK does not match", amended 2026-11-29).
##
## This module is that rule's one implementation of the format, so the
## writer (the extraction, which runs in a child process) and the reader
## (the gate and `repro lock refresh`, which only see the child's text)
## cannot drift:
##
## * `runnerImportLines` / `locateRunnerError` decide, from the compiler's
##   output, whether the FIRST compile error is located in the runner itself
##   on a line other than the recipe's or resource module's import. That is
##   the spec's recognition rule: an error the recipe causes is reported at
##   the recipe's path, and a recipe that cannot be opened is reported at its
##   import line.
## * `engineSdkMismatchMessage` writes the human sentence and ends it with
##   one machine-readable record line (`EngineSdkMismatchRecordPrefix`, hex
##   payload, so no path can end it early).
## * `parseEngineSdkMismatch` reads that record back. Callers never re-parse
##   the compiler's wording.
##
## Pure string code (std/strutils only), so it can be unit-tested without a
## compiler and imported by both sides.

import std/strutils

const
  EngineSdkMismatchRecordPrefix* = "[engine-sdk-mismatch v1 "
    ## Opens the record line `engineSdkMismatchMessage` appends; the line ends
    ## with `]`. The payload between them is hex.
  NimErrorMarker = " Error: "
    ## What separates a Nim diagnostic's location from its message
    ## (`<file>(<line>, <col>) Error: <message>`).
  UnknownIdentity = "unknown"

type
  EngineSdkMismatch* = object
    ## An extraction runner the engine generated that did not compile against
    ## the recipe's SDK.
    engineVersion*: string   ## the engine's `ReprobuildVersion`
    engineRevision*: string  ## the engine's `ReprobuildSourceRevision`, or ""
    enginePath*: string      ## the engine image (`publicCliImagePath`), or ""
    sdkRoot*: string         ## the reprobuild tree the runner compiled against
    sdkVersion*: string      ## the version that tree states, or ""
    sdkRevision*: string     ## that tree's checked-out HEAD, or ""
    missing*: string         ## the undeclared symbol, when the error names one
    firstError*: string      ## the runner's first compile error, verbatim

  RunnerError* = object
    ## The first compile error of a runner compile, when it is located in
    ## the runner file.
    found*: bool
    line*: int         ## 1-based line in the runner
    column*: int
    message*: string   ## the text after `Error: `
    text*: string      ## the whole diagnostic line, stripped

proc runnerImportLines*(runnerSource: string;
                        importedPaths: openArray[string]): seq[int] =
  ## The 1-based lines of `runnerSource` that import one of `importedPaths`
  ## (the recipe and, when declared, its resource module) by quoted path,
  ## as the extraction writes them: `import "<path>"`. An error at one of
  ## these lines is the RECIPE's (it cannot be opened, or a module it
  ## imports fails at the import), so it is never a mismatch.
  var lineNo = 0
  for raw in runnerSource.splitLines():
    inc lineNo
    let line = raw.strip()
    for path in importedPaths:
      if path.len > 0 and line == "import \"" & path & "\"":
        result.add(lineNo)
        break

proc locationNamesRunner(location, runnerName: string): bool =
  ## Whether a diagnostic location's file part is the runner: the bare name
  ## (Nim prints paths relative to the project under `--listFullPaths:off`)
  ## or any path ending in `/<runnerName>` or `\<runnerName>`.
  if runnerName.len == 0 or not location.endsWith(runnerName):
    return false
  if location.len == runnerName.len:
    return true
  location[location.len - runnerName.len - 1] in {'/', '\\'}

proc parseLineColumn(text: string): tuple[ok: bool; line, column: int] =
  ## `<line>, <col>` (Nim's diagnostic position), or `<line>` alone.
  let parts = text.split(',')
  if parts.len notin 1 .. 2:
    return
  try:
    result.line = parseInt(parts[0].strip())
    if parts.len == 2:
      result.column = parseInt(parts[1].strip())
  except ValueError:
    return
  result.ok = result.line > 0

proc locateRunnerError*(compilerOutput, runnerName: string;
                        excludedLines: openArray[int]): RunnerError =
  ## The runner compile's FIRST `Error:` diagnostic, reported only when it is
  ## located in the runner file `runnerName` and not on one of
  ## `excludedLines` (`runnerImportLines`). Any other first error -- in the
  ## recipe, in an SDK module, at an import line, or one without a location
  ## -- is not a mismatch, and `found` stays false.
  ##
  ## Only the first error is considered: if the recipe fails first, a later
  ## error in the runner is a consequence, and blaming the engine for it
  ## would hide the recipe's own fault.
  for raw in compilerOutput.splitLines():
    let line = raw.strip()
    let marker = line.find(NimErrorMarker)
    if marker < 0:
      continue
    # The first error decides, whatever it turns out to be.
    let location = line[0 ..< marker]
    if not location.endsWith(")"):
      return
    let open = location.rfind('(')
    if open <= 0:
      return
    let file = location[0 ..< open]
    if not locationNamesRunner(file, runnerName):
      return
    let pos = parseLineColumn(location[open + 1 ..< location.len - 1])
    if not pos.ok or pos.line in excludedLines:
      return
    return RunnerError(found: true, line: pos.line, column: pos.column,
      message: line[marker + NimErrorMarker.len .. ^1].strip(), text: line)

proc missingSymbolOf*(errorMessage: string): string =
  ## The symbol an undeclared-identifier error names
  ## (`undeclared identifier: 'X'`, `attempting to call undeclared routine:
  ## 'X'`), or "" for any other error.
  for head in ["undeclared identifier: '",
               "attempting to call undeclared routine: '"]:
    let at = errorMessage.find(head)
    if at < 0:
      continue
    let start = at + head.len
    let close = errorMessage.find('\'', start)
    if close > start:
      return errorMessage[start ..< close]

proc orUnknown(s: string): string =
  if s.len > 0: s else: UnknownIdentity

proc recordFields(m: EngineSdkMismatch): seq[(string, string)] =
  @[("engine-version", m.engineVersion),
    ("engine-revision", m.engineRevision),
    ("engine-path", m.enginePath),
    ("sdk-root", m.sdkRoot),
    ("sdk-version", m.sdkVersion),
    ("sdk-revision", m.sdkRevision),
    ("missing", m.missing),
    ("first-error", m.firstError)]

proc engineSdkMismatchSentence*(m: EngineSdkMismatch): string =
  ## What happened, naming the engine, the SDK tree and the runner's error.
  ## Both the extraction's error and the gate's evidence lead with it.
  result = "the interface extraction runner this engine generates " &
    "(reprobuild " & orUnknown(m.engineVersion) & ", revision " &
    orUnknown(m.engineRevision) & ", " & orUnknown(m.enginePath) &
    ") does not compile against the reprobuild SDK the recipe compiles " &
    "against (" & orUnknown(m.sdkRoot) & ", reprobuild " &
    orUnknown(m.sdkVersion) & ", HEAD " & orUnknown(m.sdkRevision) & "): "
  if m.missing.len > 0:
    result.add("that SDK has no '" & m.missing & "', which the runner calls")
  else:
    result.add("the runner's first error is `" & m.firstError & "`")
  result.add(". The engine and the SDK do not match; the recipe itself is " &
    "not at fault")

proc engineSdkMismatchMessage*(m: EngineSdkMismatch): string =
  ## The sentence followed by the record line `parseEngineSdkMismatch` reads.
  ## The caller prepends this to the compiler's own output, which it keeps.
  result = engineSdkMismatchSentence(m) & ".\n"
  var payload = ""
  for (key, value) in m.recordFields():
    # A value never spans lines in the payload: the first error is one
    # diagnostic line, and a path or revision carries no newline.
    payload.add(key & "=" & value.replace("\n", " ") & "\n")
  result.add(EngineSdkMismatchRecordPrefix & toHex(payload) & "]")

proc parseEngineSdkMismatch*(text: string):
    tuple[found: bool; mismatch: EngineSdkMismatch] =
  ## The mismatch a failed extraction's output reports, read from the record
  ## line `engineSdkMismatchMessage` wrote. `found` is false when the text
  ## carries none (the failure had another cause) or the record is damaged.
  let start = text.find(EngineSdkMismatchRecordPrefix)
  if start < 0:
    return
  let payloadStart = start + EngineSdkMismatchRecordPrefix.len
  let close = text.find(']', payloadStart)
  if close < 0:
    return
  var payload: string
  try:
    payload = parseHexStr(text[payloadStart ..< close])
  except ValueError:
    return
  for line in payload.splitLines():
    let eq = line.find('=')
    if eq <= 0:
      continue
    let value = line[eq + 1 .. ^1]
    case line[0 ..< eq]
    of "engine-version": result.mismatch.engineVersion = value
    of "engine-revision": result.mismatch.engineRevision = value
    of "engine-path": result.mismatch.enginePath = value
    of "sdk-root": result.mismatch.sdkRoot = value
    of "sdk-version": result.mismatch.sdkVersion = value
    of "sdk-revision": result.mismatch.sdkRevision = value
    of "missing": result.mismatch.missing = value
    of "first-error": result.mismatch.firstError = value
    else: discard
  # A record always carries the runner's error; one without it was not
  # written by `engineSdkMismatchMessage`.
  result.found = result.mismatch.firstError.len > 0
