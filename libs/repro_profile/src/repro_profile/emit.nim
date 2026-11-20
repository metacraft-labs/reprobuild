## Serialise a `ProfileIntent` to JSON for inspection and golden-file
## testing. Phase A uses JSON as the single output format; Phase B
## introduces the RBPI binary envelope and keeps this JSON form as a
## `--debug` fallback.
##
## The encoder is hand-rolled (not `std/json`) so we can guarantee:
##   - keys are emitted in a deterministic, sorted order
##   - the byte stream is identical given identical input
##   - we control the spacing + escaping
##
## A separate decoder is exposed so the unit tests can round-trip a
## `ProfileIntent` through JSON without depending on std/json's object-
## variant gymnastics.

import std/[algorithm, json, options, strutils, tables]
from std/os import paramCount, paramStr

import ./types
import ./host_system

# ---------------------------------------------------------------------
# Encode.
# ---------------------------------------------------------------------

proc encodeStr(s: string): string =
  result = "\""
  for c in s:
    case c
    of '\\': result.add "\\\\"
    of '"': result.add "\\\""
    of '\n': result.add "\\n"
    of '\r': result.add "\\r"
    of '\t': result.add "\\t"
    of '\b': result.add "\\b"
    of '\f': result.add "\\f"
    else:
      if c.int < 0x20:
        result.add "\\u"
        result.add toHex(c.int, 4).toLowerAscii()
      else:
        result.add c
  result.add "\""

proc encodeFieldValue(v: FieldValue): string =
  case v.kind
  of fvkString:
    result = "{\"kind\":\"string\",\"value\":" & encodeStr(v.s) & "}"
  of fvkInt:
    result = "{\"kind\":\"int\",\"value\":" & $v.i & "}"
  of fvkBool:
    result = "{\"kind\":\"bool\",\"value\":" & (if v.b: "true" else: "false") & "}"
  of fvkList:
    var items = "["
    for i, it in v.items:
      if i > 0:
        items.add ","
      items.add encodeStr(it)
    items.add "]"
    result = "{\"kind\":\"list\",\"value\":" & items & "}"
  of fvkExpr:
    result = "{\"kind\":\"expr\",\"value\":" & encodeStr(v.expr) & "}"

proc encodeConfigValue(v: ConfigValue): string =
  case v.kind
  of cvkString:
    result = "{\"kind\":\"string\",\"value\":" & encodeStr(v.s) & "}"
  of cvkInt:
    result = "{\"kind\":\"int\",\"value\":" & $v.i & "}"
  of cvkBool:
    result = "{\"kind\":\"bool\",\"value\":" & (if v.b: "true" else: "false") & "}"
  of cvkExpr:
    result = "{\"kind\":\"expr\",\"value\":" & encodeStr(v.expr) & "}"

proc encodeAddress(a: ResourceAddress): string =
  result = "{\"kind\":" & encodeStr(a.kind) &
    ",\"name\":" & encodeStr(a.name) & "}"

proc encodeActivityElement(e: ActivityElement): string

proc encodeActivityElementSeq(es: seq[ActivityElement]): string =
  result = "["
  for i, e in es:
    if i > 0:
      result.add ","
    result.add encodeActivityElement(e)
  result.add "]"

proc encodeActivityElement(e: ActivityElement): string =
  case e.kind
  of aekPackageRef:
    result = "{\"kind\":\"packageRef\",\"name\":" & encodeStr(e.pkgName) &
      ",\"version\":" & encodeStr(e.pkgVersion)
    if e.pkgBinaries.len > 0:
      # Only emit the field when non-empty so existing JSON envelopes
      # round-trip unchanged for the common case (package name == binary
      # name).
      result.add ",\"binaries\":["
      for i, b in e.pkgBinaries:
        if i > 0: result.add ","
        result.add encodeStr(b)
      result.add "]"
    result.add "}"
  of aekWhenGuard:
    result = "{\"kind\":\"whenGuard\",\"predicate\":" &
      encodeStr(e.predicate.expr) &
      ",\"body\":" & encodeActivityElementSeq(e.guardedBody) & "}"

proc encodeActivity(a: ActivityIntent): string =
  result = "{\"name\":" & encodeStr(a.name) &
    ",\"body\":" & encodeActivityElementSeq(a.body) & "}"

proc encodeGuard(g: PredicateExpr): string =
  ## A guard is `null` when the element applies on every host, else the
  ## predicate text. Always emitted, so a consumer never mistakes an
  ## absent key for "unconditional".
  if g.expr.len == 0: "null" else: encodeStr(g.expr)

proc encodeConfigOverride(c: ConfigOverride): string =
  result = "{\"pkg\":" & encodeStr(c.pkg) &
    ",\"key\":" & encodeStr(c.key) &
    ",\"value\":" & encodeConfigValue(c.value) &
    ",\"guard\":" & encodeGuard(c.guard) & "}"

proc encodeResource(r: ResourceIntent): string =
  result = "{\"kind\":" & encodeStr(r.kind) &
    ",\"address\":" & encodeStr(r.address) &
    ",\"fields\":{"
  var fieldKeys: seq[string] = @[]
  for k in r.fields.keys:
    fieldKeys.add k
  fieldKeys.sort(cmp[string])
  for i, k in fieldKeys:
    if i > 0:
      result.add ","
    result.add encodeStr(k)
    result.add ":"
    result.add encodeFieldValue(r.fields[k])
  result.add "},\"dependsOn\":["
  for i, dep in r.dependsOn:
    if i > 0:
      result.add ","
    result.add encodeAddress(dep)
  # `activity` (GM9) is always emitted, `null` for a profile-wide resource,
  # for the reason `guard` is: a consumer must never read an absent key as
  # "every host".
  result.add "],\"guard\":" & encodeGuard(r.guard) &
    ",\"activity\":" &
    (if r.activity.len == 0: "null" else: encodeStr(r.activity)) & "}"

proc encodeStringArray(items: seq[string]): string

proc encodeHostSystems(t: Table[string, HostSystemDecl]): string =
  ## `{"<host>": {"mode": "managedElsewhere" | "addOn" | "full", "managedBy":
  ## "<pointer>" | null, "activities": [...]}, ...}`, hosts sorted so the
  ## bytes are stable. Every key is always present (`managedBy` null and
  ## `activities` empty where the mode has none), so a consumer never reads
  ## an absent key as a value.
  var keys: seq[string] = @[]
  for k in t.keys:
    keys.add k
  keys.sort(cmp[string])
  result = "{"
  for i, k in keys:
    if i > 0:
      result.add ","
    result.add encodeStr(k)
    let d = t[k]
    result.add ":{\"mode\":" & encodeStr($d.mode) & ",\"managedBy\":"
    result.add(if d.managedBy.len > 0: encodeStr(d.managedBy) else: "null")
    result.add ",\"activities\":" & encodeStringArray(d.activities) & "}"
  result.add "}"

proc encodeHosts(h: Table[string, seq[string]]): string =
  var keys: seq[string] = @[]
  for k in h.keys:
    keys.add k
  keys.sort(cmp[string])
  result = "{"
  for i, k in keys:
    if i > 0:
      result.add ","
    result.add encodeStr(k)
    result.add ":["
    let acts = h[k]
    for j, a in acts:
      if j > 0:
        result.add ","
      result.add encodeStr(a)
    result.add "]"
  result.add "}"

proc encodeAdapterPreference(ap: OrderedTable[string, seq[string]]): string =
  ## M2.5: serialize the per-OS adapter chain table. Keys are emitted in
  ## sorted order for determinism (the table is already OrderedTable but
  ## we sort defensively so the JSON form is stable across construction
  ## orderings).
  var keys: seq[string] = @[]
  for k in ap.keys:
    keys.add k
  keys.sort(cmp[string])
  result = "{"
  for i, k in keys:
    if i > 0:
      result.add ","
    result.add encodeStr(k)
    result.add ":["
    let chain = ap[k]
    for j, a in chain:
      if j > 0:
        result.add ","
      result.add encodeStr(a)
    result.add "]"
  result.add "}"

proc encodeStringArray(items: seq[string]): string =
  result = "["
  for i, it in items:
    if i > 0:
      result.add ","
    result.add encodeStr(it)
  result.add "]"

proc encodeBuildAction(b: ProfileBuildAction): string =
  ## Windows-System-Resources Phase G: deterministic JSON form for a
  ## profile-side action edge. Field order is fixed; every seq prints
  ## as a JSON array of strings. Used by the JSON debug emitter; the
  ## RBPI binary codec is in the Phase B side-track and is independent
  ## of this surface.
  result = "{"
  result.add "\"id\":" & encodeStr(b.id)
  result.add ",\"argv\":" & encodeStringArray(b.argv)
  result.add ",\"cwd\":" & encodeStr(b.cwd)
  result.add ",\"deps\":" & encodeStringArray(b.deps)
  result.add ",\"inputs\":" & encodeStringArray(b.inputs)
  result.add ",\"outputs\":" & encodeStringArray(b.outputs)
  result.add ",\"commandStatsId\":" & encodeStr(b.commandStatsId)
  result.add ",\"toolIdentityRefs\":" &
    encodeStringArray(b.toolIdentityRefs)
  result.add ",\"requiresElevation\":" &
    (if b.requiresElevation: "true" else: "false")
  result.add ",\"cacheable\":" &
    (if b.cacheable: "true" else: "false")
  result.add ",\"rebootRequired\":" &
    (if b.rebootRequired: "true" else: "false")
  result.add ",\"substituteOnly\":" &
    (if b.substituteOnly: "true" else: "false")
  result.add ",\"expectedOutputDigest\":" & encodeStr(b.expectedOutputDigest)
  # Only when set: a profile-level edge encodes exactly as before.
  if b.activity.len > 0:
    result.add ",\"activity\":" & encodeStr(b.activity)
  # Only when set, for the same reason: an edge without its own deadline
  # encodes exactly as before.
  if b.timeoutSeconds > 0:
    result.add ",\"timeoutSeconds\":" & $b.timeoutSeconds
  result.add "}"

proc encodeDiskLayout*(l: DiskLayout): string
  ## The canonical JSON of a disko layout (defined with the hardware
  ## emitter below; forward-declared for the `baseOs:` section).
proc parseDiskLayout*(n: JsonNode): DiskLayout

proc encodeBaseOs*(b: BaseOsIntent): string =
  ## The `baseOs:` section (ReproOS Add-On Mode §6.5.1) as one JSON object.
  ## Fixed key order; the optional sub-objects only when declared, so the
  ## encoding of a section without them is stable.
  result = "{\"image\":" & encodeStr(b.image) &
    ",\"sha256\":" & encodeStr(b.sha256) &
    ",\"arch\":" & encodeStr(b.arch) &
    ",\"buildBoot\":" & encodeStr(b.buildBoot) &
    ",\"diskSize\":" & encodeStr(b.diskSize) &
    ",\"hostname\":" & encodeStr(b.hostname) &
    ",\"bootMountpoint\":" & encodeStr(b.bootMountpoint) &
    ",\"layout\":" & encodeDiskLayout(b.layout) &
    ",\"bootFiles\":["
  for i, f in b.bootFiles:
    if i > 0: result.add ","
    result.add "{\"name\":" & encodeStr(f.name) & ",\"content\":" &
      encodeStr(f.content) & "}"
  result.add "]"
  if b.cloudInit.declared:
    result.add ",\"cloudInit\":{\"seed\":" & encodeStr(b.cloudInit.seed) &
      ",\"userData\":" & encodeStr(b.cloudInit.userData) &
      ",\"metaData\":" & encodeStr(b.cloudInit.metaData) &
      ",\"networkConfig\":" & encodeStr(b.cloudInit.networkConfig) & "}"
  let bs = b.bootstrap
  result.add ",\"bootstrap\":{\"deploySigners\":" &
    encodeStr(bs.deploySigners) &
    ",\"cachePublishers\":" & encodeStr(bs.cachePublishers) &
    ",\"cacheUrl\":" & encodeStr(bs.cacheUrl) &
    ",\"agentTarget\":" & encodeStr(bs.agentTarget) &
    ",\"agentSources\":" & encodeStringArray(bs.agentSources) &
    ",\"pollInterval\":" & $bs.pollIntervalSec & "}}"

proc parseBaseOs*(n: JsonNode): BaseOsIntent =
  ## The inverse of `encodeBaseOs`. A malformed section is refused, never
  ## dropped: an image built from half a section would not be the declared
  ## one.
  proc str(o: JsonNode; k, ctx: string): string =
    if o.kind != JObject or not o.hasKey(k) or o[k].kind != JString:
      raise newException(ValueError, ctx & "." & k & " must be a string")
    o[k].getStr()
  if n.kind != JObject:
    raise newException(ValueError, "baseOs must be an object")
  result.declared = true
  result.image = str(n, "image", "baseOs")
  result.sha256 = str(n, "sha256", "baseOs")
  result.arch = str(n, "arch", "baseOs")
  result.buildBoot = str(n, "buildBoot", "baseOs")
  result.diskSize = str(n, "diskSize", "baseOs")
  result.hostname = str(n, "hostname", "baseOs")
  result.bootMountpoint = str(n, "bootMountpoint", "baseOs")
  if not n.hasKey("layout") or n["layout"].kind != JObject:
    raise newException(ValueError, "baseOs.layout must be an object")
  result.layout = parseDiskLayout(n["layout"])
  if not n.hasKey("bootFiles") or n["bootFiles"].kind != JArray:
    raise newException(ValueError, "baseOs.bootFiles must be an array")
  for f in n["bootFiles"]:
    result.bootFiles.add BaseOsBootFile(name: str(f, "name", "baseOs.bootFiles"),
      content: str(f, "content", "baseOs.bootFiles"))
  if n.hasKey("cloudInit"):
    let c = n["cloudInit"]
    result.cloudInit = BaseOsCloudInit(declared: true,
      seed: str(c, "seed", "baseOs.cloudInit"),
      userData: str(c, "userData", "baseOs.cloudInit"),
      metaData: str(c, "metaData", "baseOs.cloudInit"),
      networkConfig: str(c, "networkConfig", "baseOs.cloudInit"))
  if not n.hasKey("bootstrap"):
    raise newException(ValueError, "baseOs.bootstrap must be an object")
  let b = n["bootstrap"]
  result.bootstrap.deploySigners = str(b, "deploySigners", "baseOs.bootstrap")
  result.bootstrap.cachePublishers = str(b, "cachePublishers", "baseOs.bootstrap")
  result.bootstrap.cacheUrl = str(b, "cacheUrl", "baseOs.bootstrap")
  result.bootstrap.agentTarget = str(b, "agentTarget", "baseOs.bootstrap")
  if not b.hasKey("agentSources") or b["agentSources"].kind != JArray:
    raise newException(ValueError,
      "baseOs.bootstrap.agentSources must be an array")
  for s in b["agentSources"]:
    if s.kind != JString:
      raise newException(ValueError,
        "baseOs.bootstrap.agentSources must be an array of strings")
    result.bootstrap.agentSources.add s.getStr()
  if not b.hasKey("pollInterval") or b["pollInterval"].kind != JInt or
      b["pollInterval"].getInt() < 0:
    raise newException(ValueError,
      "baseOs.bootstrap.pollInterval must be a non-negative integer")
  result.bootstrap.pollIntervalSec = b["pollInterval"].getInt()

proc emitProfileIntentJson*(p: ProfileIntent): string =
  ## Serialise `p` to a deterministic JSON form. Field order is
  ## fixed (name, activities, configOverrides, hosts, resources,
  ## buildActions). Map keys (host names, resource fields) are emitted
  ## in sorted order. The encoder does NOT pretty-print -- one line,
  ## no spaces.
  ##
  ## Windows-System-Resources Phase G: ``buildActions`` is appended
  ## AFTER ``resources`` so the JSON shape stays backward-compatible
  ## (a pre-Phase-G decoder that doesn't recognise the new key still
  ## decodes the live-state half successfully). The decoder treats
  ## the key as optional for the same reason.
  result = "{"
  result.add "\"name\":" & encodeStr(p.name)
  result.add ",\"activities\":["
  for i, a in p.activities:
    if i > 0:
      result.add ","
    result.add encodeActivity(a)
  result.add "]"
  result.add ",\"configOverrides\":["
  for i, c in p.configOverrides:
    if i > 0:
      result.add ","
    result.add encodeConfigOverride(c)
  result.add "]"
  result.add ",\"hosts\":" & encodeHosts(p.hosts)
  result.add ",\"resources\":["
  for i, r in p.resources:
    if i > 0:
      result.add ","
    result.add encodeResource(r)
  result.add "]"
  result.add ",\"buildActions\":["
  for i, b in p.buildActions:
    if i > 0:
      result.add ","
    result.add encodeBuildAction(b)
  result.add "]"
  result.add ",\"adapterPreference\":" &
    encodeAdapterPreference(p.adapterPreference)
  # GM4: the plan-time data-file references, only when the profile
  # declares any. An expanded intent (what `repro home export` prints) has
  # none: its rows are already merged into `activities`, so a consumer can
  # never expand them twice, and the key set of a profile without a
  # `data:` section is unchanged.
  if p.dataFiles.len > 0:
    result.add ",\"dataFiles\":" & encodeStringArray(p.dataFiles)
  # The contribution catalogs the profile imports, only when it declares
  # any, so the key set of a profile without a `catalogs:` section is
  # unchanged.
  if p.catalogImports.len > 0:
    result.add ",\"catalogImports\":" & encodeStringArray(p.catalogImports)
  # ReproOS add-on mode: the profile-wide `addOn:` section, only when the
  # profile declares it, so the key set of a profile without one is
  # unchanged.
  if p.addOn.declared:
    result.add ",\"addOn\":{\"managedEtcPrefixes\":" &
      encodeStringArray(p.addOn.managedEtcPrefixes)
    # Only when declared, so the envelope of a profile without it is
    # unchanged.
    if p.addOn.confirmTimeoutSec > 0:
      result.add ",\"confirmTimeout\":" & $p.addOn.confirmTimeoutSec
    if p.addOn.omarchyAccount.len > 0:
      result.add ",\"omarchyAccount\":" & escapeJson(p.addOn.omarchyAccount)
    if p.addOn.rootSnapshot.len > 0:
      result.add ",\"rootSnapshot\":" & escapeJson(p.addOn.rootSnapshot)
    if p.addOn.networkGuardDeclared:
      result.add ",\"networkGuard\":{\"timeout\":" &
        $p.addOn.networkGuardTimeoutSec & ",\"keep\":" &
        encodeStringArray(p.addOn.networkGuardKeep) & ",\"outOfBand\":" &
        encodeStringArray(p.addOn.networkGuardOutOfBand) & "}"
    result.add "}"
  # ReproOS add-on mode A16: the `baseOs:` section, only when declared, so
  # the key set of a profile without one is unchanged.
  if p.baseOs.declared:
    result.add ",\"baseOs\":" & encodeBaseOs(p.baseOs)
  # The concerns Reprobuild applies per host (`applies:` in a block-form
  # `hosts:` entry), only when some host declares them, so the key set of a
  # profile without a declaration is unchanged
  # (Gradual-Nix-To-Reprobuild-Migration.md §Concern-scoped apply).
  if p.hostApplies.len > 0:
    result.add ",\"hostApplies\":" & encodeHosts(p.hostApplies)
  # GM10 + add-on mode: the hosts whose `hosts:` entry has a `system:` key,
  # only when some host has one, so the key set of a profile without the
  # attribute is unchanged. Each value is an object carrying `mode`,
  # `managedBy` and `activities` (`encodeHostSystems`).
  if p.hostSystems.len > 0:
    result.add ",\"hostSystems\":" & encodeHostSystems(p.hostSystems)
  # GM11: the activities' stow claims, only when some activity has a
  # `stow:` block, so the key set of a profile without one is unchanged.
  # In declaration order; `guard` always emitted (null: none), as for
  # resources.
  if p.stowScopes.len > 0:
    result.add ",\"stowScopes\":["
    for i, s in p.stowScopes:
      if i > 0:
        result.add ","
      result.add "{\"package\":" & encodeStr(s.package) &
        ",\"activity\":" & encodeStr(s.activity) &
        ",\"guard\":" & encodeGuard(s.guard) & "}"
    result.add "]"
  result.add "}"

# ---------------------------------------------------------------------
# Decode (for tests + future tooling).
# ---------------------------------------------------------------------

proc decodeHostSystemsJson*(node: JsonNode): Table[string, HostSystemDecl] =
  ## The `hostSystems` object `encodeHostSystems` writes (also the export's
  ## `intent.hostSystems`), strictly: every entry must carry `mode`
  ## (`managedElsewhere` / `addOn`), `managedBy` (string or null) and
  ## `activities` (array of strings), and must be a value the `profile`
  ## macro could have produced (`hostSystemDeclProblem`). Anything else
  ## raises `ValueError` naming the host -- a malformed entry is never read
  ## as "managed here".
  if node.kind != JObject:
    raise newException(ValueError, "hostSystems must be an object " &
      "(host -> {mode, managedBy, activities})")
  for host, v in node:
    let shapeError = "hostSystems." & host & " must be an object with " &
      "`mode` (\"managedElsewhere\", \"addOn\" or \"full\"), `managedBy` (a string " &
      "or null) and `activities` (an array of strings)"
    if v.kind != JObject or not v.hasKey("mode") or
        v["mode"].kind != JString or not v.hasKey("managedBy") or
        v["managedBy"].kind notin {JString, JNull} or
        not v.hasKey("activities") or v["activities"].kind != JArray:
      raise newException(ValueError, shapeError)
    var decl: HostSystemDecl
    case v["mode"].getStr()
    of $hsmManagedElsewhere: decl.mode = hsmManagedElsewhere
    of $hsmAddOn: decl.mode = hsmAddOn
    of $hsmFull: decl.mode = hsmFull
    else:
      raise newException(ValueError, "hostSystems." & host &
        ": unknown mode `" & v["mode"].getStr() & "`")
    if v["managedBy"].kind == JString:
      decl.managedBy = v["managedBy"].getStr()
      if decl.managedBy.len == 0:
        raise newException(ValueError, "hostSystems." & host &
          ": `managedBy` is an empty string; an entry that names no " &
          "manager says null")
    for it in v["activities"]:
      if it.kind != JString:
        raise newException(ValueError, shapeError)
      decl.activities.add it.getStr()
    let problem = hostSystemDeclProblem(decl)
    if problem.len > 0:
      raise newException(ValueError, "hostSystems." & host & ": " & problem)
    result[host] = decl

proc parseFieldValue(n: JsonNode): FieldValue =
  let kind = n["kind"].getStr()
  case kind
  of "string": result = strField(n["value"].getStr())
  of "int": result = intField(n["value"].getInt())
  of "bool": result = boolField(n["value"].getBool())
  of "list":
    var items: seq[string] = @[]
    for it in n["value"]:
      items.add it.getStr()
    result = listField(items)
  of "expr": result = exprField(n["value"].getStr())
  else:
    raise newException(ValueError,
      "unknown FieldValue kind: '" & kind & "'")

proc parseConfigValue(n: JsonNode): ConfigValue =
  let kind = n["kind"].getStr()
  case kind
  of "string": result = strValue(n["value"].getStr())
  of "int": result = intValue(n["value"].getInt())
  of "bool": result = boolValue(n["value"].getBool())
  of "expr": result = exprValue(n["value"].getStr())
  else:
    raise newException(ValueError,
      "unknown ConfigValue kind: '" & kind & "'")

proc parseGuard(n: JsonNode): PredicateExpr =
  ## `null` / absent (an intent written before guards existed) -> no guard.
  if n.isNil or n.kind == JNull: PredicateExpr(expr: "")
  else: PredicateExpr(expr: n.getStr())

proc parseAddress(n: JsonNode): ResourceAddress =
  ResourceAddress(kind: n["kind"].getStr(), name: n["name"].getStr())

proc parseActivityElement(n: JsonNode): ActivityElement =
  let kind = n["kind"].getStr()
  case kind
  of "packageRef":
    var binaries: seq[string] = @[]
    if n.hasKey("binaries"):
      for it in n["binaries"]:
        binaries.add it.getStr()
    result = ActivityElement(kind: aekPackageRef,
      pkgName: n["name"].getStr(),
      pkgVersion:
        (if n.hasKey("version"): n["version"].getStr() else: ""),
      pkgBinaries: binaries)
  of "whenGuard":
    var body: seq[ActivityElement] = @[]
    for it in n["body"]:
      body.add parseActivityElement(it)
    result = ActivityElement(kind: aekWhenGuard,
      predicate: PredicateExpr(expr: n["predicate"].getStr()),
      guardedBody: body)
  else:
    raise newException(ValueError,
      "unknown ActivityElement kind: '" & kind & "'")

proc parseProfileIntentJson*(s: string): ProfileIntent =
  ## Decode a JSON-emitted ProfileIntent. Used by the unit tests to
  ## round-trip the encoding. Also expected to be useful in Phase B
  ## as a debug-format reader.
  let root = parseJson(s)
  result.name = root["name"].getStr()
  for a in root["activities"]:
    var act = ActivityIntent(name: a["name"].getStr())
    for be in a["body"]:
      act.body.add parseActivityElement(be)
    result.activities.add act
  for c in root["configOverrides"]:
    result.configOverrides.add ConfigOverride(
      pkg: c["pkg"].getStr(),
      key: c["key"].getStr(),
      value: parseConfigValue(c["value"]),
      guard: parseGuard(c.getOrDefault("guard")))
  for k, v in root["hosts"]:
    var acts: seq[string] = @[]
    for it in v:
      acts.add it.getStr()
    result.hosts[k] = acts
  for r in root["resources"]:
    var ri = ResourceIntent(kind: r["kind"].getStr(),
      address: r["address"].getStr(),
      guard: parseGuard(r.getOrDefault("guard")))
    # GM9: `null` / absent (an intent written before activity-scoped
    # resources) -> profile-wide. Anything but a string or null is refused.
    let activity = r.getOrDefault("activity")
    if not activity.isNil and activity.kind != JNull:
      if activity.kind != JString:
        raise newException(ValueError, "resource `" & ri.address &
          "`: `activity` must be a string or null, got " & $activity.kind)
      ri.activity = activity.getStr()
    for fk, fv in r["fields"]:
      ri.fields[fk] = parseFieldValue(fv)
    for dep in r["dependsOn"]:
      ri.dependsOn.add parseAddress(dep)
    result.resources.add ri
  # Windows-System-Resources Phase G: ``buildActions`` is an optional
  # JSON key. Pre-Phase-G envelopes don't carry it; we decode them as
  # an empty seq so existing fixtures survive without re-serialisation.
  if root.hasKey("buildActions"):
    for b in root["buildActions"]:
      var ba = ProfileBuildAction(
        id: b["id"].getStr(),
        cwd: b["cwd"].getStr(),
        commandStatsId: b["commandStatsId"].getStr(),
        requiresElevation: b["requiresElevation"].getBool(),
        cacheable: b["cacheable"].getBool(),
        # Optional key: an envelope written before this field existed
        # decodes with ``false``, which is the pre-existing behaviour
        # exactly -- no envelope had a reboot to report.
        rebootRequired: (if b.hasKey("rebootRequired"):
                           b["rebootRequired"].getBool() else: false),
        # Optional: absent for a profile-level edge.
        activity: (if b.hasKey("activity"): b["activity"].getStr() else: ""),
        # Optional for the same reason: an envelope written before the
        # substitute-only edge existed has neither, and decodes as an
        # ordinary buildable edge, which is what it was.
        substituteOnly: (if b.hasKey("substituteOnly"):
                           b["substituteOnly"].getBool() else: false),
        expectedOutputDigest: (if b.hasKey("expectedOutputDigest"):
                                 b["expectedOutputDigest"].getStr() else: ""),
        # Optional: absent for an edge that takes the default deadline.
        timeoutSeconds: (if b.hasKey("timeoutSeconds"):
                           b["timeoutSeconds"].getInt() else: 0))
      for it in b["argv"]:
        ba.argv.add it.getStr()
      for it in b["deps"]:
        ba.deps.add it.getStr()
      for it in b["inputs"]:
        ba.inputs.add it.getStr()
      for it in b["outputs"]:
        ba.outputs.add it.getStr()
      for it in b["toolIdentityRefs"]:
        ba.toolIdentityRefs.add it.getStr()
      result.buildActions.add ba
  # M2.5: `adapterPreference` is a JSON object whose values are arrays of
  # adapter-name strings. Backward-compat: the key is optional — a JSON
  # blob emitted by a pre-M2.5 producer simply yields an empty table.
  if root.hasKey("adapterPreference"):
    for osKey, chainNode in root["adapterPreference"]:
      var chain: seq[string] = @[]
      for it in chainNode:
        chain.add it.getStr()
      result.adapterPreference[osKey] = chain
  # GM4: optional; absent when the profile declares no data files.
  if root.hasKey("dataFiles"):
    for it in root["dataFiles"]:
      result.dataFiles.add it.getStr()
  # Optional; absent when the profile imports no contribution catalog.
  if root.hasKey("catalogImports"):
    for it in root["catalogImports"]:
      result.catalogImports.add it.getStr()
  # Optional; absent when the profile has no `addOn:` section. A malformed
  # section is refused, never dropped (dropping it would lift the managed
  # prefixes and let every /etc path through).
  if root.hasKey("addOn"):
    let a = root["addOn"]
    if a.kind != JObject or not a.hasKey("managedEtcPrefixes") or
        a["managedEtcPrefixes"].kind != JArray:
      raise newException(ValueError,
        "addOn must be an object with a `managedEtcPrefixes` array")
    result.addOn.declared = true
    for it in a["managedEtcPrefixes"]:
      if it.kind != JString:
        raise newException(ValueError,
          "addOn.managedEtcPrefixes must be an array of strings")
      result.addOn.managedEtcPrefixes.add it.getStr()
    if a.hasKey("confirmTimeout"):
      if a["confirmTimeout"].kind != JInt or a["confirmTimeout"].getInt() <= 0:
        raise newException(ValueError,
          "addOn.confirmTimeout must be a positive number of seconds")
      result.addOn.confirmTimeoutSec = a["confirmTimeout"].getInt()
    if a.hasKey("omarchyAccount"):
      if a["omarchyAccount"].kind != JString or
          a["omarchyAccount"].getStr().len == 0:
        raise newException(ValueError,
          "addOn.omarchyAccount must be a non-empty string")
      result.addOn.omarchyAccount = a["omarchyAccount"].getStr()
    if a.hasKey("rootSnapshot"):
      if a["rootSnapshot"].kind != JString or
          a["rootSnapshot"].getStr() notin ["required", "ifConfigured", "off"]:
        raise newException(ValueError,
          "addOn.rootSnapshot must be \"required\", \"ifConfigured\" or \"off\"")
      result.addOn.rootSnapshot = a["rootSnapshot"].getStr()
    if a.hasKey("networkGuard"):
      let g = a["networkGuard"]
      if g.kind != JObject or not g.hasKey("timeout") or
          g["timeout"].kind != JInt or not g.hasKey("keep") or
          g["keep"].kind != JArray or not g.hasKey("outOfBand") or
          g["outOfBand"].kind != JArray:
        raise newException(ValueError, "addOn.networkGuard must be an " &
          "object with `timeout`, `keep` and `outOfBand`")
      result.addOn.networkGuardDeclared = true
      result.addOn.networkGuardTimeoutSec = g["timeout"].getInt()
      for it in g["keep"]:
        if it.kind != JString:
          raise newException(ValueError,
            "addOn.networkGuard.keep must be an array of strings")
        result.addOn.networkGuardKeep.add it.getStr()
      for it in g["outOfBand"]:
        if it.kind != JString:
          raise newException(ValueError,
            "addOn.networkGuard.outOfBand must be an array of strings")
        result.addOn.networkGuardOutOfBand.add it.getStr()
  # Optional; absent when the profile has no `baseOs:` section.
  if root.hasKey("baseOs"):
    result.baseOs = parseBaseOs(root["baseOs"])
  # Optional; absent when no host declares the concerns Reprobuild applies.
  if root.hasKey("hostApplies"):
    for k, v in root["hostApplies"]:
      var concerns: seq[string] = @[]
      for it in v:
        concerns.add it.getStr()
      result.hostApplies[k] = concerns
  # GM10 + add-on mode: optional; absent when no host entry has a `system:`
  # key. A malformed entry is refused, never read as "managed here".
  if root.hasKey("hostSystems"):
    result.hostSystems = decodeHostSystemsJson(root["hostSystems"])
  # GM11: optional; absent when no activity claims a stow package. A
  # malformed claim is refused, never dropped (dropping it would put the
  # package on every host).
  if root.hasKey("stowScopes"):
    let ss = root["stowScopes"]
    if ss.kind != JArray:
      raise newException(ValueError,
        "stowScopes must be an array of {package, activity, guard}")
    for i in 0 ..< ss.len:
      let c = ss[i]
      if c.kind != JObject or
          not c.hasKey("package") or c["package"].kind != JString or
          not c.hasKey("activity") or c["activity"].kind != JString or
          not c.hasKey("guard") or c["guard"].kind notin {JString, JNull}:
        raise newException(ValueError, "stowScopes[" & $i &
          "] must be an object with `package` and `activity` (strings) " &
          "and `guard` (a string or null)")
      result.stowScopes.add StowScope(package: c["package"].getStr(),
        activity: c["activity"].getStr(), guard: parseGuard(c["guard"]))

# ---------------------------------------------------------------------
# M9.R.20: SystemIntent encode / decode.
# ---------------------------------------------------------------------

proc encodeStrList(items: seq[string]): string =
  result = "["
  for i, it in items:
    if i > 0: result.add ","
    result.add encodeStr(it)
  result.add "]"

proc encodeSystemConfigEntry(e: SystemConfigEntry): string =
  result = "{\"key\":" & encodeStr(e.key) &
    ",\"typeRepr\":" & encodeStr(e.typeRepr) &
    ",\"defaultExpr\":" & encodeStr(e.defaultExpr) &
    ",\"docComment\":" & encodeStr(e.docComment) &
    ",\"isVariant\":" & (if e.isVariant: "true" else: "false") & "}"

proc encodeSystemUserEntry(u: SystemUserEntry): string =
  result = "{\"name\":" & encodeStr(u.name) &
    ",\"fullName\":" & encodeStr(u.fullName) &
    ",\"groups\":" & encodeStrList(u.groups) &
    ",\"homeIntentImport\":" & encodeStr(u.homeIntentImport) & "}"

proc encodeSystemServices(s: SystemServiceList): string =
  result = "{\"enable\":" & encodeStrList(s.enableList) &
    ",\"disable\":" & encodeStrList(s.disableList) & "}"

proc encodeSystemBootloader(b: SystemBootloaderSpec): string =
  result = "{\"kind\":" & encodeStr(b.kind) &
    ",\"device\":" & encodeStr(b.device) & "}"

proc encodeHardwareFs(f: SystemHardwareFs): string =
  result = "{\"mountPoint\":" & encodeStr(f.mountPoint) &
    ",\"device\":" & encodeStr(f.device) &
    ",\"fsType\":" & encodeStr(f.fsType) &
    ",\"options\":" & encodeStrList(f.options) & "}"

proc emitSystemIntentJson*(p: SystemIntent): string =
  ## Serialise a SystemIntent to deterministic JSON. Field order is
  ## fixed; list elements preserve insertion order. Used by golden-file
  ## tests + by the installer-side round-trip verification.
  result = "{"
  result.add "\"hostname\":" & encodeStr(p.hostname)
  result.add ",\"imports\":" & encodeStrList(p.imports)
  result.add ",\"configs\":["
  for i, c in p.configs:
    if i > 0: result.add ","
    result.add encodeSystemConfigEntry(c)
  result.add "]"
  result.add ",\"users\":["
  for i, u in p.users:
    if i > 0: result.add ","
    result.add encodeSystemUserEntry(u)
  result.add "]"
  result.add ",\"services\":" & encodeSystemServices(p.services)
  result.add ",\"extraPackages\":" & encodeStrList(p.extraPackages)
  result.add ",\"bootloader\":" & encodeSystemBootloader(p.bootloader)
  result.add ",\"validateExprs\":" & encodeStrList(p.validateExprs)
  result.add "}"

# ---------------------------------------------------------------------
# M9.R.22: disko DiskLayout encode/decode.
# ---------------------------------------------------------------------
#
# The recursive ``ContentSpec`` case-object is encoded with an explicit
# ``"kind":`` tag + the union of all-arm fields under their per-arm
# names. This mirrors how `ActivityElement` is encoded above.

proc encodeContentSpec(c: ContentSpec): string

proc encodeContentRef(c: ref ContentSpec): string =
  if c.isNil:
    result = "null"
  else:
    result = encodeContentSpec(c[])

proc encodeEncryption(e: EncryptionSpec): string =
  result = "{\"type\":" & encodeStr(e.`type`) &
    ",\"keyFile\":" & encodeStr(e.keyFile) &
    ",\"cipher\":" & encodeStr(e.cipher) &
    ",\"allowDiscards\":" & (if e.allowDiscards: "true" else: "false") & "}"

proc encodeBtrfsSubvol(s: BtrfsSubvolSpec): string =
  result = "{\"path\":" & encodeStr(s.path) &
    ",\"options\":" & encodeStrList(s.options) & "}"

proc encodeBtrfsSubvolSeq(items: seq[BtrfsSubvolSpec]): string =
  result = "["
  for i, it in items:
    if i > 0: result.add ","
    result.add encodeBtrfsSubvol(it)
  result.add "]"

proc encodeZfsPool(p: ZfsPoolSpec): string =
  result = "{\"name\":" & encodeStr(p.name) &
    ",\"devices\":" & encodeStrList(p.devices) &
    ",\"layout\":" & encodeStr(p.layout) &
    ",\"options\":" & encodeStrList(p.options) & "}"

proc encodeStrStrTable(t: OrderedTable[string, string]): string =
  var keys: seq[string] = @[]
  for k in t.keys: keys.add k
  keys.sort(cmp[string])
  result = "{"
  for i, k in keys:
    if i > 0: result.add ","
    result.add encodeStr(k)
    result.add ":"
    result.add encodeStr(t[k])
  result.add "}"

proc encodeLvmVolume(v: LvmVolumeSpec): string =
  result = "{\"name\":" & encodeStr(v.name) &
    ",\"size\":" & encodeStr(v.size) &
    ",\"content\":" & encodeContentRef(v.content) & "}"

proc encodeLvmVolumeSeq(items: seq[LvmVolumeSpec]): string =
  result = "["
  for i, it in items:
    if i > 0: result.add ","
    result.add encodeLvmVolume(it)
  result.add "]"

proc encodeContentSpec(c: ContentSpec): string =
  case c.kind
  of cfsNone:
    result = "{\"kind\":\"none\"}"
  of cfsFilesystem:
    result = "{\"kind\":\"filesystem\",\"format\":" & encodeStr(c.format) &
      ",\"mountpoint\":" & encodeStr(c.mountpoint) &
      ",\"mountOptions\":" & encodeStrList(c.mountOptions) &
      ",\"label\":" & encodeStr(c.label) &
      ",\"subvols\":" & encodeBtrfsSubvolSeq(c.subvols) & "}"
  of cfsEncrypted:
    result = "{\"kind\":\"encrypted\",\"encryption\":" &
      encodeEncryption(c.encryption) &
      ",\"inner\":" & encodeContentRef(c.inner) & "}"
  of cfsLvm:
    result = "{\"kind\":\"lvm\",\"vg\":" & encodeStr(c.vg) &
      ",\"volumes\":" & encodeLvmVolumeSeq(c.volumes) & "}"
  of cfsZfs:
    result = "{\"kind\":\"zfs\",\"pool\":" & encodeStr(c.pool) &
      ",\"dataset\":" & encodeStr(c.dataset) &
      ",\"mountpoint\":" & encodeStr(c.zfsMountpoint) &
      ",\"properties\":" & encodeStrStrTable(c.zfsProperties) & "}"
  of cfsSwap:
    result = "{\"kind\":\"swap\",\"priority\":" & $c.swapPriority &
      ",\"discardPolicy\":" & encodeStr(c.swapDiscardPolicy) & "}"

proc encodePartitionSpec(p: PartitionSpec): string =
  result = "{\"type\":" & encodeStr(p.`type`) &
    ",\"size\":" & encodeStr(p.size) &
    ",\"content\":" & encodeContentSpec(p.content) &
    ",\"bootable\":" & (if p.bootable: "true" else: "false") & "}"

proc encodeDiskSpec(d: DiskSpec): string =
  result = "{\"device\":" & encodeStr(d.device) &
    ",\"type\":" & encodeStr(d.`type`) &
    ",\"partitions\":{"
  # OrderedTable iteration preserves insertion order; emit in that
  # order so canonical-emit round-trips the user-provided ordering.
  var firstPart = true
  for k, v in d.partitions:
    if not firstPart: result.add ","
    firstPart = false
    result.add encodeStr(k)
    result.add ":"
    result.add encodePartitionSpec(v)
  result.add "}}"

proc encodeDiskLayout*(l: DiskLayout): string =
  result = "{\"disks\":{"
  var firstDisk = true
  for k, v in l.disks:
    if not firstDisk: result.add ","
    firstDisk = false
    result.add encodeStr(k)
    result.add ":"
    result.add encodeDiskSpec(v)
  result.add "},\"pools\":["
  for i, p in l.pools:
    if i > 0: result.add ","
    result.add encodeZfsPool(p)
  result.add "]}"

proc emitSystemHardwareJson*(h: SystemHardwareSpec): string =
  result = "{"
  result.add "\"id\":" & encodeStr(h.id)
  result.add ",\"cpuArch\":" & encodeStr(h.cpuArch)
  result.add ",\"cpuMicrocode\":" & encodeStr(h.cpuMicrocode)
  result.add ",\"kernelModules\":" & encodeStrList(h.kernelModules)
  result.add ",\"loaderDevice\":" & encodeStr(h.loaderDevice)
  result.add ",\"filesystems\":["
  for i, f in h.filesystems:
    if i > 0: result.add ","
    result.add encodeHardwareFs(f)
  result.add "]"
  result.add ",\"graphicsDrivers\":" & encodeStrList(h.graphicsDrivers)
  result.add ",\"audioCards\":" & encodeStrList(h.audioCards)
  if h.disko.isSome:
    result.add ",\"disko\":" & encodeDiskLayout(h.disko.get())
  result.add "}"

proc emitSystemActivityJson*(a: SystemActivitySpec): string =
  result = "{"
  result.add "\"name\":" & encodeStr(a.name)
  result.add ",\"displayName\":" & encodeStr(a.displayName)
  result.add ",\"description\":" & encodeStr(a.description)
  result.add ",\"icon\":" & encodeStr(a.icon)
  result.add ",\"systemPackages\":" & encodeStrList(a.systemPackages)
  result.add ",\"systemServices\":" & encodeStrList(a.systemServices)
  result.add ",\"groups\":" & encodeStrList(a.groups)
  result.add ",\"homeContributions\":" & encodeStrList(a.homeContributions)
  result.add "}"

# Decode side — used by tests + future tooling.

proc parseStrList(n: JsonNode): seq[string] =
  result = @[]
  for it in n:
    result.add it.getStr()

proc parseSystemIntentJson*(s: string): SystemIntent =
  let root = parseJson(s)
  result.hostname = root["hostname"].getStr()
  result.imports = parseStrList(root["imports"])
  for c in root["configs"]:
    result.configs.add SystemConfigEntry(
      key: c["key"].getStr(),
      typeRepr: c["typeRepr"].getStr(),
      defaultExpr: c["defaultExpr"].getStr(),
      docComment: c["docComment"].getStr(),
      isVariant: c["isVariant"].getBool())
  for u in root["users"]:
    result.users.add SystemUserEntry(
      name: u["name"].getStr(),
      fullName: u["fullName"].getStr(),
      groups: parseStrList(u["groups"]),
      homeIntentImport: u["homeIntentImport"].getStr())
  let sNode = root["services"]
  result.services = SystemServiceList(
    enableList: parseStrList(sNode["enable"]),
    disableList: parseStrList(sNode["disable"]))
  result.extraPackages = parseStrList(root["extraPackages"])
  let bNode = root["bootloader"]
  result.bootloader = SystemBootloaderSpec(
    kind: bNode["kind"].getStr(),
    device: bNode["device"].getStr())
  result.validateExprs = parseStrList(root["validateExprs"])

proc parseContentSpec(n: JsonNode): ContentSpec

proc parseContentRef(n: JsonNode): ref ContentSpec =
  if n.isNil or n.kind == JNull:
    return nil
  result = new(ContentSpec)
  result[] = parseContentSpec(n)

proc parseEncryption(n: JsonNode): EncryptionSpec =
  result.`type` = n["type"].getStr()
  result.keyFile = n["keyFile"].getStr()
  result.cipher = n["cipher"].getStr()
  result.allowDiscards = n["allowDiscards"].getBool()

proc parseBtrfsSubvol(n: JsonNode): BtrfsSubvolSpec =
  result.path = n["path"].getStr()
  result.options = parseStrList(n["options"])

proc parseLvmVolume(n: JsonNode): LvmVolumeSpec =
  result.name = n["name"].getStr()
  result.size = n["size"].getStr()
  if n.hasKey("content"):
    result.content = parseContentRef(n["content"])

proc parseZfsPool(n: JsonNode): ZfsPoolSpec =
  result.name = n["name"].getStr()
  result.devices = parseStrList(n["devices"])
  result.layout = n["layout"].getStr()
  result.options = parseStrList(n["options"])

proc parseContentSpec(n: JsonNode): ContentSpec =
  let kind = n["kind"].getStr()
  case kind
  of "none":
    result = ContentSpec(kind: cfsNone)
  of "filesystem":
    var subs: seq[BtrfsSubvolSpec] = @[]
    if n.hasKey("subvols"):
      for s in n["subvols"]: subs.add parseBtrfsSubvol(s)
    result = ContentSpec(
      kind: cfsFilesystem,
      format: n["format"].getStr(),
      mountpoint: n["mountpoint"].getStr(),
      mountOptions: parseStrList(n["mountOptions"]),
      label: n["label"].getStr(),
      subvols: subs)
  of "encrypted":
    result = ContentSpec(
      kind: cfsEncrypted,
      encryption: parseEncryption(n["encryption"]),
      inner: parseContentRef(n["inner"]))
  of "lvm":
    var vols: seq[LvmVolumeSpec] = @[]
    for v in n["volumes"]: vols.add parseLvmVolume(v)
    result = ContentSpec(
      kind: cfsLvm,
      vg: n["vg"].getStr(),
      volumes: vols)
  of "zfs":
    var props: OrderedTable[string, string]
    if n.hasKey("properties"):
      for pk, pv in n["properties"]:
        props[pk] = pv.getStr()
    result = ContentSpec(
      kind: cfsZfs,
      pool: n["pool"].getStr(),
      dataset: n["dataset"].getStr(),
      zfsMountpoint: n["mountpoint"].getStr(),
      zfsProperties: props)
  of "swap":
    result = ContentSpec(
      kind: cfsSwap,
      swapPriority: n["priority"].getInt(),
      swapDiscardPolicy: n["discardPolicy"].getStr())
  else:
    raise newException(ValueError,
      "unknown ContentSpec kind: '" & kind & "'")

proc parsePartitionSpec(n: JsonNode): PartitionSpec =
  result.`type` = n["type"].getStr()
  result.size = n["size"].getStr()
  result.content = parseContentSpec(n["content"])
  result.bootable = n["bootable"].getBool()

proc parseDiskSpec(n: JsonNode): DiskSpec =
  result.device = n["device"].getStr()
  result.`type` = n["type"].getStr()
  # JsonNode for objects is order-preserving when constructed via the
  # parser (uses an OrderedTable underneath); iterate in source order
  # so the OrderedTable round-trips byte-identical.
  for pk, pv in n["partitions"]:
    result.partitions[pk] = parsePartitionSpec(pv)

proc parseDiskLayout*(n: JsonNode): DiskLayout =
  for dk, dv in n["disks"]:
    result.disks[dk] = parseDiskSpec(dv)
  if n.hasKey("pools"):
    for p in n["pools"]:
      result.pools.add parseZfsPool(p)

proc parseSystemHardwareJson*(s: string): SystemHardwareSpec =
  let root = parseJson(s)
  result.id = root["id"].getStr()
  result.cpuArch = root["cpuArch"].getStr()
  result.cpuMicrocode = root["cpuMicrocode"].getStr()
  result.kernelModules = parseStrList(root["kernelModules"])
  result.loaderDevice = root["loaderDevice"].getStr()
  for f in root["filesystems"]:
    result.filesystems.add SystemHardwareFs(
      mountPoint: f["mountPoint"].getStr(),
      device: f["device"].getStr(),
      fsType: f["fsType"].getStr(),
      options: parseStrList(f["options"]))
  result.graphicsDrivers = parseStrList(root["graphicsDrivers"])
  result.audioCards = parseStrList(root["audioCards"])
  if root.hasKey("disko"):
    result.disko = some(parseDiskLayout(root["disko"]))

proc parseSystemActivityJson*(s: string): SystemActivitySpec =
  let root = parseJson(s)
  result.name = root["name"].getStr()
  result.displayName = root["displayName"].getStr()
  result.description = root["description"].getStr()
  result.icon = root["icon"].getStr()
  result.systemPackages = parseStrList(root["systemPackages"])
  result.systemServices = parseStrList(root["systemServices"])
  result.groups = parseStrList(root["groups"])
  result.homeContributions = parseStrList(root["homeContributions"])

# ---------------------------------------------------------------------
# Platform probe record.
#
# `repro home export` evaluates a home profile for platforms other than the
# one compiling it by running `nim check --os:<os> --cpu:<cpu>` with
# `-d:reproProfilePlatformProbe`: the `profile` macro then evaluates the
# intent in Nim's compile-time VM and prints it between these markers (see
# `macros.nim` and `repro_profile_compile/platforms.nim`). One definition of
# the markers, here, read by both sides.
# ---------------------------------------------------------------------

const
  ProfilePlatformProbeDefine* = "reproProfilePlatformProbe"
    ## The `-d:` symbol that turns a profile check into a platform probe.
  ProfilePlatformProbeBegin* = "@@repro-profile-platform-probe-begin@@"
  ProfilePlatformProbeEnd* = "@@repro-profile-platform-probe-end@@"

proc platformProbeRecord*(intentJson: string): string =
  ## The line a platform probe prints: the intent JSON between the markers.
  ProfilePlatformProbeBegin & intentJson & ProfilePlatformProbeEnd

proc parsePlatformProbeRecord*(output: string; intentJson: var string): bool =
  ## Extract the intent JSON a probe printed from the checker's combined
  ## output. False when the output carries no complete record (the check
  ## failed before or while evaluating the profile).
  let a = output.find(ProfilePlatformProbeBegin)
  if a < 0:
    return false
  let start = a + ProfilePlatformProbeBegin.len
  let b = output.find(ProfilePlatformProbeEnd, start)
  if b < 0:
    return false
  intentJson = output[start ..< b]
  true

# ---------------------------------------------------------------------
# Entry-point helper.
# ---------------------------------------------------------------------

const ReproIntentOutFlag* = "--repro-intent-out"
  ## THE INTENT-OUTPUT CONTRACT of a compiled profile binary. Invoked with
  ## exactly `--repro-intent-out <path>`, the binary writes the intent
  ## document it would otherwise print on stdout to `<path>`, and changes
  ## nothing else: stdout and stderr stay free for the profile's own
  ## diagnostics.
  ##
  ## WHY IT EXISTS. The profile compile's RUN edge (`__repro_profile_run`,
  ## reprobuild-pm `spec/Profile-Compilation-Model.md` §2) launches the
  ## binary directly -- no `repro` helper, no shell -- and the build engine
  ## caches and restores DECLARED OUTPUT FILES, not a process's stdout. A
  ## helper that captured stdout would put a `repro` process back into the
  ## run edge's process tree, and on Windows that process draws entropy at
  ## start-up (its OpenSSL DLLs seed a stack-protector canary), which the
  ## unblessed run edge cannot carry. So the binary writes the declared
  ## output itself.
  ##
  ## Invoked any other way -- in particular with no arguments -- the binary
  ## prints the document on stdout exactly as Phase A defined, which is how
  ## `repro_profile_compile.compileProfileBinary` and the tests run it.

proc writeIntentDocument*(document: string) =
  ## Deliver a compiled profile's intent document: to the file named by the
  ## intent-output contract (`ReproIntentOutFlag`) when the binary was
  ## invoked with exactly that flag and a path, else to stdout. The file
  ## holds the same bytes `echo` would print (the document and a newline).
  ## A failure to write raises, so the binary exits non-zero and the run
  ## edge fails instead of publishing a missing or partial document.
  if paramCount() == 2 and paramStr(1) == ReproIntentOutFlag:
    writeFile(paramStr(2), document & "\n")
  else:
    echo document

template emitProfileIntent*(p: ProfileIntent): typed =
  ## Convenience: emit the JSON form and quit -- to stdout, or to the file
  ## the intent-output contract names (`writeIntentDocument`). Phase A's
  ## `profile name: body` macro autogenerates a trailing invocation of
  ## this template so the user does not need a `when isMainModule:`
  ## block.
  writeIntentDocument(emitProfileIntentJson(p))
  quit(0)

template emitSystemIntent*(p: SystemIntent): typed =
  ## Convenience: emit the JSON form and quit, to the same destination as
  ## `emitProfileIntent`. The ``system "<hostname>":`` macro autogenerates a
  ## trailing invocation when called as a main module.
  writeIntentDocument(emitSystemIntentJson(p))
  quit(0)
