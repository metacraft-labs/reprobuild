## `linux.gsettings` driver — Phase B.
##
## Reads / writes / resets GNOME's dconf database via the
## `gsettings` command-line tool. The `when defined(linux)` branch
## shells out; on every other platform the apply / destroy / observe
## entry points raise `ENotImplementedPlatform` (fail-closed, NOT a
## silent no-op).
##
## Per the spec ("`linux.gsettings`"):
##   - get:   `gsettings get <schema>[:<path>] <key>`
##   - set:   `gsettings set <schema>[:<path>] <key> <gvariant-literal>`
##   - reset: `gsettings reset <schema>[:<path>] <key>`
##   - range: `gsettings range <schema>[:<path>] <key>` -- the key's type
##     in its schema, which the planner spells a declared value for
##     (`gsettingsKeyRange`).
##
## Relocatable schemas (per-keybinding dconf paths) take an optional
## `path` argument that produces the `<schema>:<path>` form.
##
## ## How `gsettings` is run
##
## Every call runs `gsettings` from argv (no shell) under `LC_ALL=C.UTF-8`
## and reads its stdout and stderr apart (`runGsettings`):
##
##   - Stdout carries the value. GLib writes its warnings to stderr (a dconf
##     commit that failed, a backend module it cannot find), so they never
##     become part of an observed value.
##   - GLib prints a string's non-ASCII characters as `?` under the C
##     locale, so without a UTF-8 locale a non-ASCII value would read back
##     differently from what was written.
##
## A write is read back: `gsettings set` exits 0 even when the backend
## did not keep the value (dconf with no D-Bus session bus to commit
## through warns and exits 0), so `applyGsettings` fails unless the key
## then prints the value it was given. GSettings' in-memory backend keeps
## nothing past the process, so it is refused outright
## (`gsettingsBackendProblem`): the one it uses when `GSETTINGS_BACKEND`
## is `memory`, or when GLib announces it fell back to it.
##
## ## Pure logic isolated for off-Linux unit testing
##
## `gsettingsSchemaSpec`, the GVariant ENCODER (`GVariantValue` +
## `encodeGVariant`), the GVariant PARSER (`parseGVariant`),
## `parseGsettingsRange` and `gsettingsBackendProblem` are pure functions:
## they never invoke `gsettings`, so the smoke suite exercises them on
## Windows. `observeGsettingsWith` and `applyGsettingsWith` take the
## runner, so the read-back is exercised there too. Only the shell-out is
## platform-bound.

import std/[os, osproc, strtabs, strutils]

from repro_core/ambient_execution import uncontrolledStartProcess
from repro_core/process_env import inheritedEnvTable
from repro_core/process_streams import drainStream
when compileOption("threads"):
  from repro_core/process_streams import drainStdoutAndStderr

import ./../errors
import ./../manifest_record
import ./../types

type
  GVariantKind* = enum
    ## The common GVariant value shapes the `linux.gsettings`
    ## driver supports (per the spec: bool, int, string, double,
    ## string-array).
    gvkString = "string"
    gvkBool = "bool"
    gvkInt32 = "int32"
    gvkDouble = "double"
    gvkStringArray = "stringArray"

  GVariantValue* = object
    ## A typed GVariant value. The driver encodes this into the
    ## textual GVariant literal `gsettings set` expects, and the
    ## parser turns a `gsettings get` line back into one of these.
    case kind*: GVariantKind
    of gvkString:
      strVal*: string
    of gvkBool:
      boolVal*: bool
    of gvkInt32:
      intVal*: int32
    of gvkDouble:
      dblVal*: float
    of gvkStringArray:
      arrVal*: seq[string]

# ---------------------------------------------------------------------------
# Schema-spec helper (pure).
# ---------------------------------------------------------------------------

proc gsettingsSchemaSpec*(schema, path: string): string =
  ## Produce the `<schema>` or `<schema>:<path>` argument. A
  ## non-empty `path` selects a relocatable-schema instance.
  if path.len == 0: schema
  else: schema & ":" & path

# ---------------------------------------------------------------------------
# GVariant string escaping (pure).
# ---------------------------------------------------------------------------

proc escapeGVariantString*(s: string): string =
  ## Escape a string for a single-quoted GVariant literal. GVariant
  ## string literals escape backslash and the surrounding quote.
  result = ""
  for ch in s:
    case ch
    of '\\': result.add("\\\\")
    of '\'': result.add("\\'")
    else: result.add(ch)

proc unescapeGVariantString*(s: string): string =
  ## Inverse of `escapeGVariantString`: decode the body of a
  ## single-quoted GVariant string literal.
  result = ""
  var i = 0
  while i < s.len:
    if s[i] == '\\' and i + 1 < s.len:
      result.add(s[i + 1])
      i += 2
    else:
      result.add(s[i])
      inc i

# ---------------------------------------------------------------------------
# GVariant ENCODER (pure).
# ---------------------------------------------------------------------------

proc encodeGVariant*(v: GVariantValue): string =
  ## Encode a typed value into the GVariant textual literal that
  ## `gsettings set` accepts:
  ##   - string        -> `'...'`
  ##   - bool          -> `true` / `false`
  ##   - int32         -> the decimal integer
  ##   - double        -> the decimal float (always with a `.`)
  ##   - string-array  -> `['a', 'b']`
  case v.kind
  of gvkString:
    return "'" & escapeGVariantString(v.strVal) & "'"
  of gvkBool:
    return (if v.boolVal: "true" else: "false")
  of gvkInt32:
    return $v.intVal
  of gvkDouble:
    var s = $v.dblVal
    # gsettings double literals are unambiguous when they carry a
    # decimal point; `$` already does for non-integral floats, but
    # an integral float (`1.0`) renders as `1.0` in Nim — keep it.
    if '.' notin s and 'e' notin s and 'E' notin s:
      s.add(".0")
    return s
  of gvkStringArray:
    var parts: seq[string] = @[]
    for item in v.arrVal:
      parts.add("'" & escapeGVariantString(item) & "'")
    return "[" & parts.join(", ") & "]"

# ---------------------------------------------------------------------------
# GVariant PARSER (pure).
# ---------------------------------------------------------------------------

proc parseGVariant*(literal: string): GVariantValue =
  ## Parse the textual GVariant literal a `gsettings get` call emits
  ## back into a typed value. Recognizes the same five shapes the
  ## encoder produces. Unrecognized literals fall back to a string
  ## value carrying the raw text so drift comparison still works
  ## byte-for-byte (the digest is over the raw bytes regardless).
  let s = literal.strip()
  if s.len == 0:
    return GVariantValue(kind: gvkString, strVal: "")
  # Single-quoted string.
  if s.len >= 2 and s[0] == '\'' and s[^1] == '\'':
    return GVariantValue(kind: gvkString,
      strVal: unescapeGVariantString(s[1 ..< s.len - 1]))
  # Boolean.
  if s == "true":
    return GVariantValue(kind: gvkBool, boolVal: true)
  if s == "false":
    return GVariantValue(kind: gvkBool, boolVal: false)
  # String array `['a', 'b']`.
  if s.len >= 2 and s[0] == '[' and s[^1] == ']':
    var items: seq[string] = @[]
    let body = s[1 ..< s.len - 1].strip()
    if body.len > 0:
      var i = 0
      while i < body.len:
        # Skip whitespace and commas between elements.
        while i < body.len and (body[i] == ' ' or body[i] == ','):
          inc i
        if i >= body.len:
          break
        if body[i] != '\'':
          # Malformed array element — treat the whole literal as a
          # raw string fallback.
          return GVariantValue(kind: gvkString, strVal: s)
        inc i  # skip opening quote
        var elem = ""
        while i < body.len:
          if body[i] == '\\' and i + 1 < body.len:
            elem.add(body[i + 1])
            i += 2
          elif body[i] == '\'':
            inc i
            break
          else:
            elem.add(body[i])
            inc i
        items.add(elem)
    return GVariantValue(kind: gvkStringArray, arrVal: items)
  # Integer.
  block tryInt:
    try:
      let n = parseInt(s)
      if n >= int(low(int32)) and n <= int(high(int32)):
        return GVariantValue(kind: gvkInt32, intVal: int32(n))
    except ValueError:
      break tryInt
  # Double.
  block tryFloat:
    try:
      let f = parseFloat(s)
      return GVariantValue(kind: gvkDouble, dblVal: f)
    except ValueError:
      break tryFloat
  # Fallback: keep the raw text as a string value.
  return GVariantValue(kind: gvkString, strVal: s)

# ---------------------------------------------------------------------------
# `gsettings range` (pure parse).
# ---------------------------------------------------------------------------

type
  GsettingsKeyRange* = object
    ## What `gsettings range <schema>[:<path>] <key>` reports for a key.
    typeString*: string
      ## The key's GVariant type: `s`, `b`, `i`, `u`, `d`, `as`, `(ii)`...
      ## An enum key is an `s` key, a flags key an `as` key.
    choices*: seq[string]
      ## The values of an enum or flags key, printed as GLib prints a
      ## string (`'dark'`); empty for any other key.
    minimum*, maximum*: string
      ## The bounds of a key with a `<range>`, printed as GLib prints a
      ## number (`0`, `0.5`); empty when the key has none.

proc parseGsettingsRange*(printed: string): GsettingsKeyRange =
  ## Parse what `gsettings range` prints: `type <t>`, `enum` or `flags`
  ## followed by one value per line, or `range <t> <min> <max>`. An empty
  ## or unknown printout leaves `typeString` empty.
  let lines = printed.strip().splitLines()
  if lines.len == 0:
    return
  let head = lines[0].strip()
  if head.startsWith("type "):
    result.typeString = head["type ".len .. ^1].strip()
  elif head == "enum" or head == "flags":
    result.typeString = if head == "enum": "s" else: "as"
    for line in lines[1 .. ^1]:
      if line.strip().len > 0:
        result.choices.add line.strip()
  elif head.startsWith("range "):
    let words = head.splitWhitespace()
    if words.len == 4:
      result.typeString = words[1]
      result.minimum = words[2]
      result.maximum = words[3]

# ---------------------------------------------------------------------------
# Backends that keep nothing (pure).
# ---------------------------------------------------------------------------

const MemoryBackendNotice* = "Using the 'memory' GSettings backend"
  ## What GLib prints when it falls back to its in-memory backend.

proc gsettingsBackendProblem*(backendVar, gsettingsStderr: string): string =
  ## Why nothing `gsettings set` writes on this host would be kept, or ""
  ## when nothing says so. `backendVar` is `$GSETTINGS_BACKEND`;
  ## `gsettingsStderr` what a `gsettings` call printed to stderr.
  if backendVar == "memory" or MemoryBackendNotice in gsettingsStderr:
    return "GSettings is using its in-memory backend here, which keeps " &
      "nothing past the process that wrote it, so no value would be " &
      "kept. Install the dconf GSettings backend (dconf's GIO module; on " &
      "NixOS `programs.dconf.enable = true`), or set GSETTINGS_BACKEND to " &
      "a backend that stores its values (dconf, keyfile)"
  ""

# ---------------------------------------------------------------------------
# Running `gsettings` (platform-bound shell-out).
# ---------------------------------------------------------------------------

type
  GsettingsRun* = tuple[exitCode: int; stdout, stderr: string]
    ## One `gsettings` call: its exit status and its two streams, apart.
  GsettingsRunner* = proc (args: seq[string]): GsettingsRun {.closure.}
    ## Runs `gsettings <args>`. `runGsettings` is the real one.

proc runGsettings*(args: seq[string]): GsettingsRun =
  ## Run `gsettings <args>` from argv (no shell) under `LC_ALL=C.UTF-8`,
  ## stdout and stderr each read to its end, apart (see the module header).
  ## A `gsettings` that cannot be started reports exit status 127.
  var env = inheritedEnvTable()
  env["LC_ALL"] = "C.UTF-8"
  var p: Process
  try:
    # GLib's own `gsettings`, found on PATH: the tool that reads and
    # writes the user's GSettings, not one Reprobuild provisions.
    p = uncontrolledStartProcess("gsettings", args = args, env = env,
      options = {poUsePath})
  except OSError as e:
    return (127, "", "cannot run gsettings: " & e.msg)
  try:
    when compileOption("threads"):
      let captured = drainStdoutAndStderr(p)
      result.stdout = captured.output
      result.stderr = captured.errorOutput
    else:
      # One stream after the other: `gsettings` writes a line or two to
      # each, far less than a pipe holds, so neither write can block.
      result.stdout = drainStream(p.outputStream)
      result.stderr = drainStream(p.errorStream)
    result.exitCode = p.waitForExit()
  finally:
    p.close()

proc gsettingsAddress(spec, key: string): string =
  "gsettings:" & spec & ":" & key

proc refuseBackendThatKeepsNothing(spec, key, operation,
                                   gsettingsStderr: string) =
  let problem = gsettingsBackendProblem(getEnv("GSETTINGS_BACKEND"),
    gsettingsStderr)
  if problem.len > 0:
    raiseResourceDriver(gsettingsAddress(spec, key), "linux.gsettings",
      operation, problem)

proc gsettingsKeyRangeWith*(run: GsettingsRunner; schema, path, key: string):
    tuple[found: bool; keyRange: GsettingsKeyRange; problem: string] =
  ## `gsettings range <schema>[:<path>] <key>`. `found` is false when the
  ## host has no such schema or key, or no `gsettings`; `problem` then says
  ## which, in `gsettings`' own words.
  let r = run(@["range", gsettingsSchemaSpec(schema, path), key])
  if r.exitCode != 0:
    let said = r.stderr.strip()
    return (false, GsettingsKeyRange(),
      if said.len > 0: said else: "`gsettings range` exited " & $r.exitCode)
  (true, parseGsettingsRange(r.stdout), "")

proc gsettingsKeyRange*(schema, path, key: string):
    tuple[found: bool; keyRange: GsettingsKeyRange; problem: string] =
  ## The key's type in its schema on this host (`gsettingsKeyRangeWith`).
  when defined(linux):
    gsettingsKeyRangeWith(runGsettings, schema, path, key)
  else:
    raiseNotImplementedPlatform("linux.gsettings", "linux")

# ---------------------------------------------------------------------------
# Driver entry points (platform-bound shell-out).
# ---------------------------------------------------------------------------

proc toBytes(s: string): seq[byte] =
  result = newSeq[byte](s.len)
  for i, ch in s:
    result[i] = byte(ord(ch))

proc observeGsettingsWith*(run: GsettingsRunner; schema, path, key: string):
    ObservedState =
  ## `gsettings get <schema>[:<path>] <key>`. Its stdout (a GVariant
  ## literal) is the canonical bytes the digest covers. Refuses a backend
  ## that keeps nothing: what it reads is no evidence of what was written.
  let spec = gsettingsSchemaSpec(schema, path)
  let r = run(@["get", spec, key])
  refuseBackendThatKeepsNothing(spec, key, "gsettings get", r.stderr)
  if r.exitCode != 0:
    result.present = false
    result.digest = zeroDigest()
    return
  let raw = toBytes(r.stdout.strip())
  result.present = true
  result.rawBytes = raw
  result.digest = digestOfBytes(raw)

proc observeGsettings*(schema, path, key: string): ObservedState =
  ## `observeGsettingsWith` the real `gsettings`.
  when defined(linux):
    observeGsettingsWith(runGsettings, schema, path, key)
  else:
    raiseNotImplementedPlatform("linux.gsettings", "linux")

proc applyGsettingsWith*(run: GsettingsRunner;
                         schema, path, key, valueLiteral: string): seq[byte] =
  ## `gsettings set <schema>[:<path>] <key> <gvariant-literal>`, then
  ## `gsettings get` to read it back. The recorded payload bytes are the
  ## literal itself, so the write fails unless the key now prints exactly
  ## that literal: `gsettings set` exits 0 even when the backend did not
  ## keep the value (a dconf commit with no session bus).
  let spec = gsettingsSchemaSpec(schema, path)
  let address = gsettingsAddress(spec, key)
  refuseBackendThatKeepsNothing(spec, key, "gsettings set", "")
  # `valueLiteral` is a GVariant literal that LEGITIMATELY carries
  # spaces, quotes and brackets; it reaches `gsettings set` as exactly one
  # argv element (no shell).
  let wrote = run(@["set", spec, key, valueLiteral])
  if wrote.exitCode != 0:
    raiseResourceDriver(address, "linux.gsettings", "gsettings set",
      "exit " & $wrote.exitCode & ": " & wrote.stderr.strip())
  refuseBackendThatKeepsNothing(spec, key, "gsettings set", wrote.stderr)
  let readBack = run(@["get", spec, key])
  let now = readBack.stdout.strip()
  if readBack.exitCode != 0 or now != valueLiteral:
    var msg = "`gsettings set` exited 0, but the key then reads back " &
      (if readBack.exitCode != 0:
         "nothing (`gsettings get` exited " & $readBack.exitCode & ": " &
           readBack.stderr.strip() & ")"
       else: now) &
      " instead of " & valueLiteral & ", so the write was not kept"
    let said = wrote.stderr.strip()
    if said.len > 0:
      msg.add " (`gsettings set` said: " & said & ")"
    msg.add ". A dconf backend writes through the user's D-Bus session " &
      "bus, so `gsettings` needs that session"
    raiseResourceDriver(address, "linux.gsettings", "gsettings set", msg)
  toBytes(valueLiteral)

proc applyGsettings*(schema, path, key, valueLiteral: string): seq[byte] =
  ## `applyGsettingsWith` the real `gsettings`.
  when defined(linux):
    applyGsettingsWith(runGsettings, schema, path, key, valueLiteral)
  else:
    raiseNotImplementedPlatform("linux.gsettings", "linux")

proc destroyGsettings*(schema, path, key: string) =
  ## `gsettings reset <schema>[:<path>] <key>` — restore the schema
  ## default.
  when defined(linux):
    discard runGsettings(@["reset", gsettingsSchemaSpec(schema, path), key])
  else:
    raiseNotImplementedPlatform("linux.gsettings", "linux")
