## M75 — deactivation-aware rollback manifest.
##
## When ``repro dev-env export <shell> --project-root <P>`` runs, it
## now ALSO writes ``<artifact-path>.rollback.json`` alongside the
## RBDE artifact. The manifest captures, for every var the activation
## touches:
##
## * ``op`` — the operation kind (set / unset / prepend / append /
##   marker).
## * ``name`` / ``value`` / ``segment`` — the activation-side payload.
## * ``previous`` — the pre-activation value of the var, snapshotted
##   from the calling shell's env (passed via ``--pre-activation-env``).
## * ``was_set`` — distinguishes "unset" from "set to the empty
##   string"; the deactivation emitter uses this to decide between
##   ``unset NAME`` and ``export NAME=''``.
##
## A SEPARATE ``repro dev-env deactivate <manifest>`` arm reads the
## manifest, walks its ``vars`` array in REVERSE order, and emits the
## per-shell script that restores the pre-activation env.
##
## Tamper detection: the activation hash (``activation_script_hash``)
## is sealed inside the manifest at write time. The deactivation
## emitter re-derives the activation script from the same RBDE
## artifact and compares the new hash against the manifest's seal.
## If they differ the user has presumably edited their env manually;
## the deactivation arm emits a no-op script + a stderr diagnostic
## and exits with code 3.
##
## Exit codes (matching ``runDevEnvDeactivateCommand``):
##
## * 0 — success (deactivation script emitted, env restorable)
## * 1 — engine error (manifest missing, artifact missing, JSON
##   broken, ...)
## * 2 — usage error (unknown shell, bad flag)
## * 3 — tamper detected (activation hash mismatch)
##
## The pre-activation env file format is documented in
## ``readPreActivationEnv``: a sequence of NUL-terminated
## ``NAME=VALUE`` records. NUL is illegal inside an env var on every
## platform we ship to, so it is a safe record separator that
## preserves embedded newlines / spaces / `=` after the first one in
## the value. The file MAY be empty (no records).

import std/[json, os, strutils, tables]

import repro_core/process_env
import repro_hash
import dev_env_shell_export

# ---------------------------------------------------------------------
# Pre-activation env snapshot
# ---------------------------------------------------------------------

type
  PreActivationEnv* = object
    ## A captured snapshot of the calling shell's environment at the
    ## instant ``repro dev-env export`` was invoked. Membership ==
    ## "was_set"; the empty string is a legal set-value distinct from
    ## absent.
    table*: Table[string, string]

proc initPreActivationEnv*(): PreActivationEnv =
  result.table = initTable[string, string]()

proc snapshotProcessEnv*(): PreActivationEnv =
  ## Graceful-degradation source when ``--pre-activation-env`` is not
  ## passed: snapshot the export command's own process environment.
  ## M76's shell hook will always pass the flag so the manifest
  ## reflects the SHELL's env rather than the spawned child's env;
  ## without the hook the two are effectively the same.
  result = initPreActivationEnv()
  for k, v in envPairs():
    result.table[k] = v

proc readPreActivationEnv*(path: string): PreActivationEnv =
  ## Parse a pre-activation env file written by the shell hook.
  ##
  ## File format (binary-safe):
  ##
  ##   NAME1=VALUE1\0NAME2=VALUE2\0...
  ##
  ## Each record is a NUL-terminated ``NAME=VALUE`` string. The first
  ## ``=`` in the record separates name from value. NULs are illegal
  ## inside env-var contents on POSIX (string terminator) and on
  ## Windows (treated similarly), so NUL is a safe record separator
  ## that preserves embedded newlines, spaces, tabs, and additional
  ## ``=`` characters in the value.
  ##
  ## A trailing NUL (no final empty record after it) is allowed. An
  ## empty file means "no captured vars" — which the manifest will
  ## render as ``previous: null, was_set: false`` for every set/unset
  ## op.
  result = initPreActivationEnv()
  if path.len == 0:
    return
  if not fileExists(path):
    raise newException(IOError,
      "pre-activation env file not found: " & path)
  let blob = readFile(path)
  var i = 0
  while i < blob.len:
    var j = i
    while j < blob.len and blob[j] != '\0':
      inc j
    if j > i:
      let record = blob[i ..< j]
      let eq = record.find('=')
      if eq < 0:
        raise newException(ValueError,
          "pre-activation env record missing '=': " & record)
      let name = record[0 ..< eq]
      let value = record[(eq + 1) .. ^1]
      result.table[name] = value
    i = j + 1

# ---------------------------------------------------------------------
# Rollback manifest schema (JSON-on-disk + in-memory)
# ---------------------------------------------------------------------

type
  RollbackOpKind* = enum
    rokSet = "set"
    rokUnset = "unset"
    rokPrepend = "prepend"
    rokAppend = "append"
    rokMarker = "marker"

  RollbackVar* = object
    name*: string
    op*: RollbackOpKind
    value*: string             ## populated for rokSet / rokMarker
    segment*: string           ## populated for rokPrepend / rokAppend
    separator*: string         ## populated for rokPrepend / rokAppend
    previous*: string          ## pre-activation value of ``name``
    wasSet*: bool              ## true iff ``name`` was set pre-activation

  RollbackManifest* = object
    artifact*: string                ## RBDE artifact fingerprint
    activationScriptHash*: string    ## seal over the activation script
    activationShell*: ShellKind      ## shell that produced the script
    vars*: seq[RollbackVar]
    hasToolOpCount*: bool           ## absent in legacy manifests
    toolOpCount*: int               ## captured provisioning prefix in vars

  RollbackManifestError* = object of CatchableError

proc raiseManifest(msg: string) {.noreturn.} =
  raise newException(RollbackManifestError, msg)

# ---------------------------------------------------------------------
# Activation-script hash (tamper-detection seal)
# ---------------------------------------------------------------------

proc computeActivationScriptHash*(script: string): string =
  ## Hash scheme: blake3-256 over the script bytes framed with the
  ## ``hdMetadataEnvelope`` domain, truncated to 16 hex chars (8
  ## bytes). The spec sketches sha256-truncated-to-16-hex; we use
  ## blake3 because it is already linked via ``repro_hash`` and the
  ## tamper-detection use case is integrity-only (no collision-
  ## resistance attack surface), so any 64-bit cryptographic digest
  ## suffices. The hash is a deterministic function of the script
  ## bytes alone — no salt, no timestamp.
  var bytes = newSeq[byte](script.len)
  for idx, ch in script:
    bytes[idx] = byte(ord(ch))
  let digest = blake3DomainDigest(bytes, hdMetadataEnvelope)
  result = newStringOfCap(16)
  for i in 0 ..< 8:
    result.add(toHex(int(digest.bytes[i]), 2).toLowerAscii())

# ---------------------------------------------------------------------
# Build the rollback manifest from an ExportPlan + pre-activation env
# ---------------------------------------------------------------------

proc previousValue*(preEnv: PreActivationEnv; name: string;
                    caseInsensitive = HostEnvNamesAreCaseInsensitive):
    tuple[wasSet: bool; value: string] =
  ## The pre-activation value of ``name``. An entry spelled exactly ``name``
  ## wins. Otherwise, with Windows name semantics, an entry whose name differs
  ## only in case is the same variable: the activation's ``PATH`` op restores
  ## the inherited ``Path``, which a case-sensitive lookup would record as
  ## unset, and deactivation would then delete the shell's search path. Among
  ## several such spellings (only possible in a capture made by a POSIX-style
  ## shell) the lexicographically smallest is taken, so the manifest does not
  ## depend on the table's iteration order.
  if name in preEnv.table:
    return (wasSet: true, value: preEnv.table[name])
  if caseInsensitive:
    var chosen = ""
    var found = false
    for key in preEnv.table.keys:
      if sameEnvName(key, name, caseInsensitive) and
          (not found or key < chosen):
        chosen = key
        found = true
    if found:
      return (wasSet: true, value: preEnv.table[chosen])
  (wasSet: false, value: "")

proc buildRollbackVars*(plan: ExportPlan;
                       preEnv: PreActivationEnv;
                       caseInsensitive = HostEnvNamesAreCaseInsensitive):
    seq[RollbackVar] =
  ## Each ExportOp produces ONE RollbackVar capturing the
  ## activation-side payload + the pre-activation snapshot for the
  ## affected name. Marker ops are emitted as ``rokMarker`` so the
  ## deactivation pass can unset them regardless of pre-state (the
  ## spec mandates ``__REPRO_*`` markers are NOT rolled back to a
  ## prior value — they are simply unset on deactivation).
  ##
  ## ``caseInsensitive`` selects the variable-name semantics of the shell's
  ## environment (``previousValue``); it defaults to the host's.
  result = @[]
  for op in plan:
    var entry = RollbackVar()
    case op.kind
    of opSet:
      entry.name = op.name
      entry.op = rokSet
      entry.value = op.value
    of opUnset:
      entry.name = op.unsetName
      entry.op = rokUnset
    of opPrependPath:
      entry.name = op.pathName
      entry.op = rokPrepend
      entry.segment = op.segment
      entry.separator = op.separator
    of opAppendPath:
      entry.name = op.pathName
      entry.op = rokAppend
      entry.segment = op.segment
      entry.separator = op.separator
    of opMarker:
      entry.name = op.markerName
      entry.op = rokMarker
      entry.value = op.markerValue
    let previous = preEnv.previousValue(entry.name, caseInsensitive)
    entry.previous = previous.value
    entry.wasSet = previous.wasSet
    result.add(entry)

proc buildRollbackManifest*(plan: ExportPlan;
                            preEnv: PreActivationEnv;
                            artifactFingerprint: string;
                            activationScript: string;
                            activationShell: ShellKind;
                            caseInsensitive = HostEnvNamesAreCaseInsensitive):
    RollbackManifest =
  result.artifact = artifactFingerprint
  result.activationScriptHash =
    computeActivationScriptHash(activationScript)
  result.activationShell = activationShell
  result.vars = buildRollbackVars(plan, preEnv, caseInsensitive)

# ---------------------------------------------------------------------
# JSON serialisation
# ---------------------------------------------------------------------

proc shellKindToWire(k: ShellKind): string =
  case k
  of skBash: "bash"
  of skZsh: "zsh"
  of skFish: "fish"
  of skNushell: "nushell"
  of skPwsh: "pwsh"

proc wireToShellKind(s: string): ShellKind =
  case s
  of "bash": skBash
  of "zsh": skZsh
  of "fish": skFish
  of "nushell": skNushell
  of "pwsh": skPwsh
  else: raiseManifest("unknown activation_shell: " & s)

proc toJson*(m: RollbackManifest): JsonNode =
  result = newJObject()
  result["artifact"] = newJString(m.artifact)
  result["activation_script_hash"] =
    newJString(m.activationScriptHash)
  result["activation_shell"] =
    newJString(shellKindToWire(m.activationShell))
  if m.hasToolOpCount:
    result["tool_op_count"] = newJInt(m.toolOpCount)
  var arr = newJArray()
  for v in m.vars:
    var node = newJObject()
    node["name"] = newJString(v.name)
    node["op"] = newJString($v.op)
    case v.op
    of rokSet, rokMarker:
      node["value"] = newJString(v.value)
    of rokPrepend, rokAppend:
      node["segment"] = newJString(v.segment)
      node["separator"] = newJString(v.separator)
    of rokUnset:
      discard
    if v.wasSet:
      node["previous"] = newJString(v.previous)
    else:
      node["previous"] = newJNull()
    node["was_set"] = newJBool(v.wasSet)
    arr.add(node)
  result["vars"] = arr

proc fromJson*(node: JsonNode): RollbackManifest =
  if node.kind != JObject:
    raiseManifest("rollback manifest root must be a JSON object")
  if not node.hasKey("artifact"):
    raiseManifest("rollback manifest missing 'artifact'")
  if not node.hasKey("activation_script_hash"):
    raiseManifest("rollback manifest missing 'activation_script_hash'")
  if not node.hasKey("vars"):
    raiseManifest("rollback manifest missing 'vars'")
  result.artifact = node["artifact"].getStr()
  result.activationScriptHash = node["activation_script_hash"].getStr()
  if node.hasKey("activation_shell"):
    result.activationShell =
      wireToShellKind(node["activation_shell"].getStr())
  else:
    result.activationShell = skBash
  let varsNode = node["vars"]
  if varsNode.kind != JArray:
    raiseManifest("rollback manifest 'vars' must be an array")
  for entry in varsNode.elems:
    if entry.kind != JObject:
      raiseManifest("rollback manifest var entries must be objects")
    var v = RollbackVar()
    v.name = entry["name"].getStr()
    let opStr = entry["op"].getStr()
    case opStr
    of "set": v.op = rokSet
    of "unset": v.op = rokUnset
    of "prepend": v.op = rokPrepend
    of "append": v.op = rokAppend
    of "marker": v.op = rokMarker
    else:
      raiseManifest("rollback manifest unknown op: " & opStr)
    case v.op
    of rokSet, rokMarker:
      v.value = entry{"value"}.getStr("")
    of rokPrepend, rokAppend:
      v.segment = entry{"segment"}.getStr("")
      v.separator = entry{"separator"}.getStr("")
    of rokUnset:
      discard
    if entry.hasKey("was_set"):
      v.wasSet = entry["was_set"].getBool()
    else:
      v.wasSet = false
    let prev = entry{"previous"}
    if prev != nil and prev.kind == JString:
      v.previous = prev.getStr()
    else:
      v.previous = ""
    result.vars.add(v)
  if node.hasKey("tool_op_count"):
    if node["tool_op_count"].kind != JInt:
      raiseManifest("rollback manifest tool_op_count must be an integer")
    result.hasToolOpCount = true
    result.toolOpCount = node["tool_op_count"].getInt()
    if result.toolOpCount < 0 or result.toolOpCount > result.vars.len:
      raiseManifest("rollback manifest tool_op_count is out of bounds")

proc capturedToolExportPlan*(m: RollbackManifest): ExportPlan =
  ## Provisioning is activation-time I/O. Replaying its recorded prefix keeps
  ## deactivation independent of daemon availability and the current PATH.
  if not m.hasToolOpCount or m.toolOpCount < 0 or
      m.toolOpCount > m.vars.len:
    raiseManifest("rollback manifest has no valid captured tool prefix")
  for i in 0 ..< m.toolOpCount:
    let v = m.vars[i]
    case v.op
    of rokSet:
      result.add(ExportOp(kind: opSet, name: v.name, value: v.value))
    of rokUnset:
      result.add(ExportOp(kind: opUnset, unsetName: v.name))
    of rokPrepend, rokAppend:
      let kind = if v.op == rokPrepend: opPrependPath else: opAppendPath
      if kind == opPrependPath:
        result.add(ExportOp(kind: opPrependPath, pathName: v.name,
          segment: v.segment, separator: v.separator))
      else:
        result.add(ExportOp(kind: opAppendPath, pathName: v.name,
          segment: v.segment, separator: v.separator))
    of rokMarker:
      result.add(ExportOp(kind: opMarker, markerName: v.name,
        markerValue: v.value))

proc rollbackManifestPath*(artifactPath: string): string =
  artifactPath & ".rollback.json"

proc writeRollbackManifest*(path: string; manifest: RollbackManifest) =
  ## Atomic write: serialize to ``<path>.tmp`` then rename. This
  ## matches the ``writeDevEnvArtifact`` pattern used elsewhere in
  ## the dev-env edge so a half-written manifest can never poison
  ## a deactivation.
  let tmpPath = path & ".tmp"
  let blob = pretty(manifest.toJson()) & "\n"
  createDir(parentDir(path))
  writeFile(tmpPath, blob)
  moveFile(tmpPath, path)

proc readRollbackManifest*(path: string): RollbackManifest =
  if not fileExists(path):
    raise newException(IOError,
      "rollback manifest not found: " & path)
  let blob = readFile(path)
  let node = parseJson(blob)
  result = fromJson(node)

# ---------------------------------------------------------------------
# Deactivation emitter — per-shell formatters
# ---------------------------------------------------------------------

proc bashQuoteValue(value: string): string =
  ## Local copy of the bash single-quote rule. Kept identical to the
  ## ``bashQuote`` in ``dev_env_shell_export.nim`` so the deactivation
  ## script honours the same byte-identical contract.
  result = "'"
  for ch in value:
    if ch == '\'':
      result.add("'\\''")
    else:
      result.add(ch)
  result.add("'")

proc fishQuoteValue(value: string): string =
  result = "'"
  for ch in value:
    case ch
    of '\'': result.add("\\'")
    of '\\': result.add("\\\\")
    else: result.add(ch)
  result.add("'")

proc pwshQuoteValue(value: string): string =
  "'" & value.replace("'", "''") & "'"

proc formatDeactivateBash*(manifest: RollbackManifest): string =
  ## Walk ``vars`` in REVERSE order — last activation op rolls back
  ## first so PATH-style ops compose cleanly with the set-then-unset
  ## ordering the activation used.
  result = ""
  for i in countdown(manifest.vars.high, 0):
    let v = manifest.vars[i]
    case v.op
    of rokSet:
      if v.wasSet:
        result.add("export " & v.name & "=" & bashQuoteValue(v.previous) & "\n")
      else:
        result.add("unset " & v.name & "\n")
    of rokUnset:
      if v.wasSet:
        result.add("export " & v.name & "=" & bashQuoteValue(v.previous) & "\n")
      else:
        result.add("unset " & v.name & "\n")
    of rokPrepend, rokAppend:
      if v.wasSet:
        result.add("export " & v.name & "=" & bashQuoteValue(v.previous) & "\n")
      else:
        result.add("unset " & v.name & "\n")
    of rokMarker:
      # Markers (__REPRO_*) are reprobuild-internal — always unset.
      result.add("unset " & v.name & "\n")

proc formatDeactivateFish*(manifest: RollbackManifest): string =
  result = ""
  for i in countdown(manifest.vars.high, 0):
    let v = manifest.vars[i]
    case v.op
    of rokSet, rokUnset, rokPrepend, rokAppend:
      if v.wasSet:
        result.add("set -gx " & v.name & " " & fishQuoteValue(v.previous) & "\n")
      else:
        result.add("set -e " & v.name & "\n")
    of rokMarker:
      result.add("set -e " & v.name & "\n")

proc formatDeactivatePwsh*(manifest: RollbackManifest): string =
  result = ""
  for i in countdown(manifest.vars.high, 0):
    let v = manifest.vars[i]
    case v.op
    of rokSet, rokUnset, rokPrepend, rokAppend:
      if v.wasSet:
        result.add("$env:" & v.name & " = " & pwshQuoteValue(v.previous) & "\n")
      else:
        result.add("Remove-Item Env:" & v.name &
          " -ErrorAction SilentlyContinue\n")
    of rokMarker:
      result.add("Remove-Item Env:" & v.name &
        " -ErrorAction SilentlyContinue\n")

proc formatDeactivateNushell*(manifest: RollbackManifest): string =
  ## Nushell's reverse-walk, in the same NUON operation-list form the
  ## activation uses (see ``formatNushell``): a ``set`` record restores a
  ## variable that was set before activation, an ``unset`` record removes
  ## one that was not.
  var records: seq[string] = @[]
  for i in countdown(manifest.vars.high, 0):
    let v = manifest.vars[i]
    case v.op
    of rokSet, rokUnset, rokPrepend, rokAppend:
      if v.wasSet:
        records.add(nuonRecord({"op": "set", "name": v.name,
          "value": v.previous}))
      else:
        records.add(nuonRecord({"op": "unset", "name": v.name}))
    of rokMarker:
      records.add(nuonRecord({"op": "unset", "name": v.name}))
  nuonList(records)

# ---------------------------------------------------------------------
# Variables the shell changed after the activation
# ---------------------------------------------------------------------

type ActivatedValue* = tuple[isSet: bool; value: string]

proc activatedValues*(manifest: RollbackManifest):
    OrderedTable[string, ActivatedValue] =
  ## The value each variable the activation touched had right after it ran:
  ## the pre-activation value the manifest recorded, with the activation's
  ## operations replayed in order the way the bash and zsh activation script
  ## applies them (``formatBash``: a prepend or append onto an empty or unset
  ## variable leaves the segment alone). Markers are left out: they are
  ## reprobuild's own and deactivation always unsets them.
  for v in manifest.vars:
    if v.op == rokMarker:
      continue
    var current: ActivatedValue =
      if v.name in result: result[v.name]
      else: (isSet: v.wasSet, value: v.previous)
    case v.op
    of rokSet:
      current = (isSet: true, value: v.value)
    of rokUnset:
      current = (isSet: false, value: "")
    of rokPrepend:
      current = (isSet: true, value:
        if current.isSet and current.value.len > 0:
          v.segment & v.separator & current.value
        else: v.segment)
    of rokAppend:
      current = (isSet: true, value:
        if current.isSet and current.value.len > 0:
          current.value & v.separator & v.segment
        else: v.segment)
    of rokMarker:
      discard
    result[v.name] = current

proc varsChangedSinceActivation*(manifest: RollbackManifest;
    current: proc (name: string): ActivatedValue): seq[string] =
  ## The variables whose value now (``current``) is not the one the
  ## activation left (``activatedValues``), in the order the activation
  ## first touched them: the ones the user changed afterwards. Meaningful
  ## only when ``current`` reads the activated shell's own environment.
  for name, activated in activatedValues(manifest):
    if current(name) != activated:
      result.add(name)

proc formatDeactivate*(manifest: RollbackManifest;
                      shell: ShellKind): string =
  case shell
  of skBash, skZsh: formatDeactivateBash(manifest)
  of skFish: formatDeactivateFish(manifest)
  of skNushell: formatDeactivateNushell(manifest)
  of skPwsh: formatDeactivatePwsh(manifest)

# ---------------------------------------------------------------------
# Public emitter helper used by the dispatch arm
# ---------------------------------------------------------------------

proc emitNoOpScript*(shell: ShellKind): string =
  ## Used by the tamper-detection path: emit a syntactically valid
  ## script that does nothing. The shell hook's caller will still
  ## ``eval`` the output even when we exit with code 3, so the script
  ## must parse cleanly under each shell.
  case shell
  of skBash, skZsh: ": # repro dev-env deactivate: tamper detected, env left as-is\n"
  of skFish: "# repro dev-env deactivate: tamper detected, env left as-is\n"
  of skNushell: "[]\n"  # an empty NUON operation list
  of skPwsh: "# repro dev-env deactivate: tamper detected, env left as-is\n"
