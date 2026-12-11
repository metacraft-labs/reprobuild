## The `RBPI` envelope and its CBOR body, held to what their doc comments
## promise beyond the plain round trips of `t_smoke_repro_profile_intent`:
##
## 1. The strict reader refuses EVERY malformed envelope, at the field it
##    names -- an older schema version as well as a newer one, a byte
##    appended after the checksum as well as one dropped, a wrong first
##    checksum byte as well as a wrong last one.
## 2. Every field of `ProfileIntent` survives the body codec, including the
##    ones the smoke suite never sets (package pins, guards, activities,
##    adapter chains, action edges, `addOn:`, `baseOs:`, catalog imports).
## 3. The wire carries an optional key only when its value is set, and
##    always carries `buildActions`, so a profile that does not use a
##    feature encodes exactly as it did before the feature existed.
## 4. A body written before an optional key existed still decodes, and a
##    body no encoder could have produced is refused as
##    `ERbpiCorrupt(field: "body")`, never half-read and never let out as a
##    foreign exception type.
##
## The malformed bodies are built by decoding a real encoding into the cbor
## library's generic tree, editing one node, and re-encoding it, so each case
## differs from a valid body in exactly the place it names.

import std/[algorithm, strutils, tables, unittest]

import cbor
import repro_profile
from repro_profile/emit import encodeBaseOs
import repro_profile_intent

# ---------------------------------------------------------------------
# Helpers.
# ---------------------------------------------------------------------

proc tree(p: ProfileIntent): DynamicValue =
  ## The encoded body of `p` as a generic CBOR tree.
  decode(encodeProfileIntentToBytes(p))

proc bodyOf(t: DynamicValue): seq[byte] =
  encode(t)

proc keysOf(v: DynamicValue): seq[string] =
  doAssert v.kind == dvMap
  for e in v.mapValue:
    result.add e.key
  result.sort()

proc sortedKeys(keys: openArray[string]): seq[string] =
  result = @keys
  result.sort()

proc at(v: var DynamicValue; key: string): var DynamicValue =
  doAssert v.kind == dvMap
  var idx = -1
  for i in 0 ..< v.mapValue.len:
    if v.mapValue[i].key == key:
      idx = i
  doAssert idx >= 0, "no key " & key
  v.mapValue[idx].value

proc child(v: DynamicValue; key: string): DynamicValue =
  doAssert v.kind == dvMap
  for e in v.mapValue:
    if e.key == key:
      return e.value
  doAssert false, "no key " & key

proc put(v: var DynamicValue; key: string; value: DynamicValue) =
  doAssert v.kind == dvMap
  for i in 0 ..< v.mapValue.len:
    if v.mapValue[i].key == key:
      v.mapValue[i].value = value
      return
  v.mapValue.add entry(key, value)

proc drop(v: var DynamicValue; key: string) =
  doAssert v.kind == dvMap
  var kept: seq[DynamicMapEntry] = @[]
  for e in v.mapValue:
    if e.key != key:
      kept.add e
  v.mapValue = kept

proc refusal(bytes: openArray[byte]): string =
  ## The field `decodeProfileIntentFromBytes` refuses `bytes` at, "accepted"
  ## when it does not, or "escaped <type>" when something other than
  ## `ERbpiCorrupt` comes out.
  try:
    discard decodeProfileIntentFromBytes(bytes)
    "accepted"
  except ERbpiCorrupt as e:
    e.field
  except CatchableError as e:
    "escaped " & $e.name

proc envelopeRefusal(bytes: openArray[byte]): string =
  ## The field `readEnvelope` refuses `bytes` at, or "accepted".
  try:
    discard readEnvelope(bytes)
    "accepted"
  except ERbpiCorrupt as e:
    e.field

proc headerRefusal(bytes: openArray[byte]): string =
  ## The field `readRbpiHeader` refuses `bytes` at, or "accepted".
  try:
    discard readRbpiHeader(bytes)
    "accepted"
  except ERbpiCorrupt as e:
    e.field

proc withVersion(env: seq[byte]; version: uint16): seq[byte] =
  result = env
  result[4] = byte(version and 0xff'u16)
  result[5] = byte((version shr 8) and 0xff'u16)

proc sampleAction(): ProfileBuildAction =
  ## A build action with every carried field set to a non-default value.
  ProfileBuildAction(
    id: "unpack-tools",
    argv: @["tar", "-xf", "tools.tar.xz"],
    cwd: "C:/work",
    deps: @["fetch-tools"],
    inputs: @["tools.tar.xz"],
    outputs: @["tools/bin", "tools/lib"],
    commandStatsId: "expandArchive.eafTarXz",
    toolIdentityRefs: @["tar", "xz"],
    requiresElevation: true,
    cacheable: false,
    substituteOnly: true,
    expectedOutputDigest: "blake3:" & repeat('a', 64),
    activity: "workstation",
    timeoutSeconds: int(high(int32)))

proc plainAction(): ProfileBuildAction =
  ## A build action with every optional field at its default.
  ProfileBuildAction(id: "plain", argv: @["true"], cacheable: true)

proc cborIntField(bytes: seq[byte]): DynamicValue =
  cborMap(@[entry("kind", cborText("int")), entry("value", cborBytes(bytes))])

proc profileWithIntField(): ProfileIntent =
  result.name = "fv"
  var r = ResourceIntent(kind: "fs.userFile", address: "x")
  r.fields["n"] = intField(7)
  result.resources.add r

proc withFieldValue(v: DynamicValue): seq[byte] =
  ## The body of `profileWithIntField` with its one field value replaced.
  var t = tree(profileWithIntField())
  t.at("resources").arrayValue[0].at("fields").put("n", v)
  bodyOf(t)

# ---------------------------------------------------------------------
# 1. The envelope reader.
# ---------------------------------------------------------------------

suite "RBPI envelope: the strict reader refuses every malformed framing":

  test "a bare 10-byte header is parsed, not refused as too short":
    let header = encodeRbpiHeader(7)
    check header.len == RbpiHeaderSize
    let (version, bodyLen) = readRbpiHeader(header)
    check version == RbpiSchemaVersion
    check bodyLen == 7'u32

  test "readRbpiHeader refuses input shorter than a header as envelope":
    let env = wrapEnvelope(@[1'u8, 2, 3])
    check headerRefusal(env[0 ..< RbpiHeaderSize - 1]) == "envelope"
    check headerRefusal(newSeq[byte]()) == "envelope"

  test "a magic that differs only in its last byte is refused as magic":
    var env = wrapEnvelope(@[1'u8, 2, 3])
    env[3] = byte(ord('X'))
    check envelopeRefusal(env) == "magic"
    check headerRefusal(env) == "magic"

  test "an OLDER schema version is refused, not only a newer one":
    let env = wrapEnvelope(@[1'u8, 2, 3])
    check envelopeRefusal(withVersion(env, RbpiSchemaVersion - 1'u16)) ==
      "schemaVersion"
    check headerRefusal(withVersion(env, 0'u16)) == "schemaVersion"

  test "a byte appended after the checksum is refused as bodyLength":
    var env = wrapEnvelope(@[1'u8, 2, 3])
    env.add 0'u8
    check envelopeRefusal(env) == "bodyLength"

  test "a wrong FIRST checksum byte is refused as checksum":
    let body = @[1'u8, 2, 3]
    var env = wrapEnvelope(body)
    env[RbpiHeaderSize + body.len] = env[RbpiHeaderSize + body.len] xor 0x01'u8
    check envelopeRefusal(env) == "checksum"

  test "a body byte changed in place is refused as checksum":
    var env = wrapEnvelope(@[1'u8, 2, 3])
    env[RbpiHeaderSize] = env[RbpiHeaderSize] xor 0x80'u8
    check envelopeRefusal(env) == "checksum"

  test "the refusal's message names the field and carries the diagnostic":
    var env = wrapEnvelope(@[1'u8, 2, 3])
    env[env.len - 1] = env[env.len - 1] xor 0xff'u8
    try:
      discard readEnvelope(env)
      check false
    except ERbpiCorrupt as e:
      check e.field == "checksum"
      check "(checksum)" in e.msg
      check e.detail.len > 0
      check e.detail in e.msg

# ---------------------------------------------------------------------
# 2. Every ProfileIntent field survives the body codec.
# ---------------------------------------------------------------------

suite "ProfileIntent CBOR body: fields the smoke suite does not round-trip":

  test "a package ref keeps its version pin and its binary names":
    var p = ProfileIntent(name: "pins")
    p.activities.add ActivityIntent(name: "default", body: @[
      ActivityElement(kind: aekPackageRef, pkgName: "ripgrep",
        pkgVersion: "14.1.0", pkgBinaries: @["rg"]),
      ActivityElement(kind: aekPackageRef, pkgName: "jq")])
    let q = decodeRbpi(encodeRbpi(p))
    check q.activities[0].body[0].pkgName == "ripgrep"
    check q.activities[0].body[0].pkgVersion == "14.1.0"
    check q.activities[0].body[0].pkgBinaries == @["rg"]
    check q.activities[0].body[1].pkgVersion == ""
    check q.activities[0].body[1].pkgBinaries.len == 0

  test "a config override keeps its package, key and guard":
    var p = ProfileIntent(name: "co")
    p.configOverrides.add ConfigOverride(pkg: "git", key: "userName",
      value: strValue("x"), guard: PredicateExpr(expr: "windows"))
    p.configOverrides.add ConfigOverride(pkg: "tmux", key: "mouse",
      value: boolValue(true))
    let q = decodeRbpi(encodeRbpi(p))
    check q.configOverrides[0].pkg == "git"
    check q.configOverrides[0].key == "userName"
    check q.configOverrides[0].guard.expr == "windows"
    check q.configOverrides[1].pkg == "tmux"
    check q.configOverrides[1].key == "mouse"
    check q.configOverrides[1].guard.expr == ""

  test "a resource keeps its guard and its activity":
    var p = ProfileIntent(name: "res")
    var scoped = ResourceIntent(kind: "fs.userFile", address: "rc",
      guard: PredicateExpr(expr: "linux"), activity: "desktop")
    scoped.fields["path"] = strField("~/.rc")
    p.resources.add scoped
    p.resources.add ResourceIntent(kind: "fs.userDir", address: "d")
    let q = decodeRbpi(encodeRbpi(p))
    check q.resources[0].guard.expr == "linux"
    check q.resources[0].activity == "desktop"
    check q.resources[1].guard.expr == ""
    check q.resources[1].activity == ""

  test "the per-OS adapter chains keep their adapters in order":
    var p = ProfileIntent(name: "ap")
    p.adapterPreference["windows"] = @["winget", "scoop", "choco"]
    p.adapterPreference["linux"] = @["nix"]
    let q = decodeRbpi(encodeRbpi(p))
    check q.adapterPreference.len == 2
    check q.adapterPreference["windows"] == @["winget", "scoop", "choco"]
    check q.adapterPreference["linux"] == @["nix"]

  test "a build action keeps every field the envelope carries":
    var p = ProfileIntent(name: "edges")
    p.buildActions = @[sampleAction(), plainAction()]
    let q = decodeRbpi(encodeRbpi(p))
    check q.buildActions.len == 2
    check q.buildActions[0] == sampleAction()
    check q.buildActions[1] == plainAction()

  test "catalog imports round-trip in order":
    var p = ProfileIntent(name: "ci")
    p.catalogImports = @["catalogs/fonts", "catalogs/dev"]
    check decodeRbpi(encodeRbpi(p)).catalogImports ==
      @["catalogs/fonts", "catalogs/dev"]

  test "an addOn: section round-trips, with and without confirmTimeout":
    var p = ProfileIntent(name: "ao")
    p.addOn = AddOnIntent(declared: true,
      managedEtcPrefixes: @["/etc/tb/", "/etc/agent/"],
      confirmTimeoutSec: 86400)
    var q = decodeRbpi(encodeRbpi(p))
    check q.addOn == p.addOn
    p.addOn.confirmTimeoutSec = 0
    q = decodeRbpi(encodeRbpi(p))
    check q.addOn == p.addOn
    check not decodeRbpi(encodeRbpi(ProfileIntent(name: "n"))).addOn.declared

  test "a baseOs: section round-trips":
    var p = ProfileIntent(name: "bo")
    p.baseOs = BaseOsIntent(declared: true,
      image: "file:///images/base.img", sha256: repeat('0', 64),
      arch: "arm64", buildBoot: "raspi2b", hostname: "pi",
      bootFiles: @[BaseOsBootFile(name: "config.txt", content: "x=1\n")])
    let q = decodeRbpi(encodeRbpi(p))
    check q.baseOs.declared
    check q.baseOs.image == "file:///images/base.img"
    check q.baseOs.hostname == "pi"
    check encodeBaseOs(q.baseOs) == encodeBaseOs(p.baseOs)
    check not decodeRbpi(encodeRbpi(ProfileIntent(name: "n"))).baseOs.declared

# ---------------------------------------------------------------------
# 3. Optional keys are on the wire only when set.
# ---------------------------------------------------------------------

suite "ProfileIntent CBOR body: an unset optional field adds nothing to the wire":

  test "an empty profile carries exactly the required keys, buildActions included":
    check keysOf(tree(ProfileIntent(name: "e"))) == sortedKeys(["name",
      "activities", "configOverrides", "hosts", "resources", "buildActions",
      "adapterPreference"])

  test "elements without their optional values carry none of their keys":
    var p = ProfileIntent(name: "w")
    p.activities.add ActivityIntent(name: "default", body: @[
      ActivityElement(kind: aekPackageRef, pkgName: "jq")])
    p.configOverrides.add ConfigOverride(pkg: "git", key: "k",
      value: strValue("v"))
    p.resources.add ResourceIntent(kind: "fs.userDir", address: "d")
    p.buildActions.add plainAction()
    p.hosts["h"] = @["default"]
    p.hostSystems["h"] = HostSystemDecl(mode: hsmAddOn)
    p.stowScopes.add StowScope(package: "kitty", activity: "default")
    p.addOn = AddOnIntent(declared: true, managedEtcPrefixes: @["/etc/x/"])
    p.dataFiles = @[]
    p.catalogImports = @[]
    let t = tree(p)
    check keysOf(t) == sortedKeys(["name", "activities", "configOverrides",
      "hosts", "resources", "buildActions", "adapterPreference", "addOn",
      "hostSystems", "stowScopes"])
    check keysOf(t.child("activities").arrayValue[0].child("body").arrayValue[0]) ==
      sortedKeys(["kind", "name"])
    check keysOf(t.child("configOverrides").arrayValue[0]) ==
      sortedKeys(["pkg", "key", "value"])
    check keysOf(t.child("resources").arrayValue[0]) ==
      sortedKeys(["kind", "address", "fields", "dependsOn"])
    check keysOf(t.child("buildActions").arrayValue[0]) == sortedKeys(["id",
      "argv", "cwd", "deps", "inputs", "outputs", "commandStatsId",
      "toolIdentityRefs", "requiresElevation", "cacheable", "substituteOnly",
      "expectedOutputDigest"])
    check keysOf(t.child("hostSystems").child("h")) == @["mode"]
    check keysOf(t.child("stowScopes").arrayValue[0]) ==
      sortedKeys(["package", "activity"])
    check keysOf(t.child("addOn")) == @["managedEtcPrefixes"]

# ---------------------------------------------------------------------
# 4. Older bodies decode; impossible bodies are refused as corrupt.
# ---------------------------------------------------------------------

suite "ProfileIntent CBOR body: optional keys are optional on decode":

  test "a body without buildActions or adapterPreference decodes with both empty":
    var t = tree(ProfileIntent(name: "old"))
    t.drop("buildActions")
    t.drop("adapterPreference")
    let q = decodeProfileIntentFromBytes(bodyOf(t))
    check q.name == "old"
    check q.buildActions.len == 0
    check q.adapterPreference.len == 0

  test "a build action without substituteOnly or a digest is an ordinary edge":
    var p = ProfileIntent(name: "old-edge")
    p.buildActions.add sampleAction()
    var t = tree(p)
    t.at("buildActions").arrayValue[0].drop("substituteOnly")
    t.at("buildActions").arrayValue[0].drop("expectedOutputDigest")
    let q = decodeProfileIntentFromBytes(bodyOf(t))
    check q.buildActions.len == 1
    check not q.buildActions[0].substituteOnly
    check q.buildActions[0].expectedOutputDigest == ""
    check q.buildActions[0].argv == sampleAction().argv

suite "ProfileIntent CBOR body: a body no encoder writes is refused as corrupt":

  test "bytes that are not CBOR are refused as body":
    check refusal(@[0x1c'u8]) == "body"
    check refusal(@[0x61'u8]) == "body"

  test "a body whose root is not a map is refused as body":
    check refusal(bodyOf(cborArray(@[cborText("x")]))) == "body"

  test "a value of the wrong CBOR kind is refused as body":
    var t = tree(ProfileIntent(name: "k"))
    t.put("activities", cborText("default"))
    check refusal(bodyOf(t)) == "body"
    t = tree(ProfileIntent(name: "k"))
    t.put("name", cborUInt(1))
    check refusal(bodyOf(t)) == "body"
    check refusal(withFieldValue(cborMap(@[entry("kind", cborText("bool")),
      entry("value", cborText("yes"))]))) == "body"
    check refusal(withFieldValue(cborMap(@[entry("kind", cborText("int")),
      entry("value", cborText("7"))]))) == "body"

  test "a signed int that is not exactly 8 bytes is refused as body":
    check refusal(withFieldValue(cborIntField(newSeq[byte](9)))) == "body"
    check refusal(withFieldValue(cborIntField(newSeq[byte](7)))) == "body"
    check refusal(withFieldValue(cborIntField(newSeq[byte](8)))) == "accepted"

  test "a required key that is missing is refused as body":
    var t = tree(ProfileIntent(name: "m"))
    t.drop("resources")
    check refusal(bodyOf(t)) == "body"

  test "an unknown variant tag is refused, not read as some default":
    check refusal(withFieldValue(cborMap(@[entry("kind", cborText("float")),
      entry("value", cborText("1.5"))]))) == "body"
    var p = ProfileIntent(name: "tags")
    p.configOverrides.add ConfigOverride(pkg: "git", key: "k",
      value: strValue("v"))
    p.activities.add ActivityIntent(name: "default", body: @[
      ActivityElement(kind: aekPackageRef, pkgName: "jq")])
    var t = tree(p)
    t.at("configOverrides").arrayValue[0].at("value").put("kind",
      cborText("float"))
    check refusal(bodyOf(t)) == "body"
    t = tree(p)
    t.at("activities").arrayValue[0].at("body").arrayValue[0].put("kind",
      cborText("fileRef"))
    check refusal(bodyOf(t)) == "body"

  test "a build action's timeoutSeconds must be a positive int32 count":
    var p = ProfileIntent(name: "to")
    p.buildActions.add sampleAction()
    for bad in [cborUInt(0), cborUInt(uint64(high(int32)) + 1),
                cborText("60")]:
      var t = tree(p)
      t.at("buildActions").arrayValue[0].put("timeoutSeconds", bad)
      check refusal(bodyOf(t)) == "body"

  test "addOn.confirmTimeout must be between 1 and 86400 seconds":
    var p = ProfileIntent(name: "ct")
    p.addOn = AddOnIntent(declared: true, managedEtcPrefixes: @["/etc/x/"],
      confirmTimeoutSec: 30)
    for bad in [cborUInt(0), cborUInt(86401), cborText("30")]:
      var t = tree(p)
      t.at("addOn").put("confirmTimeout", bad)
      check refusal(bodyOf(t)) == "body"

  test "a malformed baseOs: section is refused, not dropped":
    var t = tree(ProfileIntent(name: "bo"))
    t.put("baseOs", cborText("{\"image\":1}"))
    check refusal(bodyOf(t)) == "body"
    t.put("baseOs", cborText("not json"))
    check refusal(bodyOf(t)) == "body"

  test "a hostSystems entry with an unknown or missing mode is refused":
    var p = ProfileIntent(name: "hs")
    p.hosts["h"] = @["default"]
    p.hostSystems["h"] = HostSystemDecl(mode: hsmAddOn)
    var t = tree(p)
    t.at("hostSystems").at("h").put("mode", cborText("here"))
    check refusal(bodyOf(t)) == "body"
    t = tree(p)
    t.at("hostSystems").at("h").drop("mode")
    check refusal(bodyOf(t)) == "body"
