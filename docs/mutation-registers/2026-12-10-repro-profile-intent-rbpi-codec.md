# Mutation register — `libs/repro_profile_intent` (the `RBPI` envelope and its CBOR body)

**What is under test.** The library's public surface, as its doc comments
state it: `wrapEnvelope` / `readEnvelope` / `encodeRbpiHeader` /
`readRbpiHeader` (a strict reader that refuses a bad magic, any schema version
but this build's, a body length that disagrees with the input size, and a
checksum mismatch, each at the field it names), `encodeProfileIntentToBytes` /
`decodeProfileIntentFromBytes` (every `ProfileIntent` field round-trips; an
optional key is on the wire only when set and still decodes when absent;
`buildActions` is always present; a body no encoder writes is refused as
`ERbpiCorrupt(field: "body")`), the `encodeRbpi` / `decodeRbpi` wrappers, and
`raiseRbpiCorrupt`.

**Why this file exists.** A kill rate is a claim about what the suite can
detect. Every leg below can be re-measured from this file alone: the target,
the exact text replaced, the replacement, and the case that must go red.

**How the pass was run.** A script applied **one** mutation at a time
(a Python string replace whose old text occurs exactly once in the target),
compiled each test source below, ran it under `timeout 120`, recorded
*killed* (a test binary exited non-zero) or *survived*, and restored the
target **by file copy against a SHA-256 recorded first**, refusing to go on
if the restored file differed. No mutant failed to compile.

To re-measure one leg, from the repository root inside the dev shell:

```
cp <target> /tmp/leg.bak && sha256sum <target>          # record first
# apply the replacement below (python3 string replace, not a regex)
nim c --threads:on --hints:off --warnings:off --out:/tmp/leg-bin <test source>
/tmp/leg-bin                                            # the named case must FAIL
cp /tmp/leg.bak <target> && sha256sum <target>          # must match the first hash
```

| short name | test source |
|---|---|
| `SMOKE` | `libs/repro_profile_intent/tests/t_smoke_repro_profile_intent.nim` (35 cases) |
| `WIRE` | `libs/repro_profile_intent/tests/t_rbpi_wire_contract.nim` (30 cases, added with this register) |

Targets: `E` = `src/repro_profile_intent/envelope.nim`, `R` =
`src/repro_profile_intent/errors.nim`, `C` = `src/repro_profile_intent/codec.nim`
(all under `libs/repro_profile_intent/`).

Measured on **2026-12-10** against `agents` at `2075be954a78`. The *before*
pass ran every mutant against `SMOKE`; the *after* pass ran every mutant
against `WIRE`. `SMOKE` is unchanged by this work, so a mutant is killed
*after* when either binary kills it.

## Summary

| | mutants | killed | survived | of which equivalent | kill rate |
|---|---|---|---|---|---|
| before (`SMOKE`) | 107 | 25 | 82 | 8 | 23.4% (25 of 99 non-equivalent: 25.3%) |
| after (`SMOKE` + `WIRE`) | 107 | 99 | 8 | 8 | 92.5% (99 of 99 non-equivalent: 100%) |

No surviving mutant revealed a defect in the module. One gap that no mutant
can reach is recorded at the end.

## Legs

`change` is the exact text replaced → its replacement (leading indentation
omitted; each old text occurs exactly once in its target). The last column
names one case that goes red; the commit adding `WIRE` lists every mutant
each of its cases kills.

| id | target | mutation | change | result |
|---|---|---|---|---|
| E01 | E | readRbpiHeader: header-length boundary < -> <= (a bare 10-byte header refused) | `if bytes.len < RbpiHeaderSize:` → `if bytes.len <= RbpiHeaderSize:` | **killed after** by `WIRE`: a bare 10-byte header is parsed, not refused as too short |
| E02 | E | readRbpiHeader: short-input check dropped | `if bytes.len < RbpiHeaderSize:` → `if false:` | **killed after** by `WIRE`: readRbpiHeader refuses input shorter than a header as envelope |
| E03 | E | readRbpiHeader: short-input field tag envelope -> header | multi-line, see [below](#e03) | **killed after** by `WIRE`: readRbpiHeader refuses input shorter than a header as envelope |
| E04 | E | readRbpiHeader: magic loop skips the 4th byte | `for i in 0 ..< 4:` → `for i in 0 ..< 3:` | **killed after** by `WIRE`: a magic that differs only in its last byte is refused as magic |
| E05 | E | readRbpiHeader: magic check dropped | `if bytes[i] != byte(ord(RbpiMagic[i])):` → `if false and bytes[i] != byte(ord(RbpiMagic[i])):` | killed before by `SMOKE`: bad magic raises ERbpiCorrupt(field: magic) |
| E06 | E | readRbpiHeader: version != -> > (an OLDER schema version accepted) | `if version != RbpiSchemaVersion:` → `if version > RbpiSchemaVersion:` | **killed after** by `WIRE`: an OLDER schema version is refused, not only a newer one |
| E07 | E | readRbpiHeader: version != -> < (a NEWER schema version accepted) | `if version != RbpiSchemaVersion:` → `if version < RbpiSchemaVersion:` | killed before by `SMOKE`: unsupported version raises ERbpiCorrupt(field: schemaVersion) |
| E08 | E | readRbpiHeader: returns the constant instead of the read version | `(version: version, bodyLen: bodyLen)` → `(version: RbpiSchemaVersion, bodyLen: bodyLen)` | **equivalent**: `readRbpiHeader` has already refused every version other than `RbpiSchemaVersion`, so the value it returns is that constant either way. |
| E09 | E | readRbpiHeader: returned bodyLen off by one | `(version: version, bodyLen: bodyLen)` → `(version: version, bodyLen: bodyLen + 1)` | killed before by `SMOKE`: round-trips a small body |
| E10 | E | encodeRbpiHeader: writes bodyLen + 1 | `result.writeU32Le(bodyLen)` → `result.writeU32Le(bodyLen + 1)` | killed before by `SMOKE`: encodeRbpiHeader output matches the wrap prefix |
| E11 | E | wrapEnvelope: writes bodyLen + 1 | `result.writeU32Le(uint32(body.len))` → `result.writeU32Le(uint32(body.len + 1))` | killed before by `SMOKE`: round-trips a small body |
| E12 | E | wrapEnvelope: checksum over the body only | `let checksum = blake3.digest(result)` → `let checksum = blake3.digest(body)` | killed before by `SMOKE`: round-trips a small body |
| E13 | E | readEnvelope: minimum-size boundary < -> <= | `if bytes.len < RbpiHeaderSize + RbpiTrailerSize:` → `if bytes.len <= RbpiHeaderSize + RbpiTrailerSize:` | killed before by `SMOKE`: empty body round-trips |
| E14 | E | readEnvelope: size check != -> > (trailing bytes accepted) | `if bodyEnd + RbpiTrailerSize != bytes.len:` → `if bodyEnd + RbpiTrailerSize > bytes.len:` | **killed after** by `WIRE`: a byte appended after the checksum is refused as bodyLength |
| E15 | E | readEnvelope: size check != -> < (truncation reaches the checksum loop) | `if bodyEnd + RbpiTrailerSize != bytes.len:` → `if bodyEnd + RbpiTrailerSize < bytes.len:` | killed before by `SMOKE`: truncated body raises ERbpiCorrupt(field: bodyLength) |
| E16 | E | readEnvelope: bodyLength field tag -> envelope | `raiseRbpiCorrupt("bodyLength",` → `raiseRbpiCorrupt("envelope",` | killed before by `SMOKE`: truncated body raises ERbpiCorrupt(field: bodyLength) |
| E17 | E | readEnvelope: checksum recomputed over the header only | `for i in 0 ..< bodyEnd:` → `for i in 0 ..< RbpiHeaderSize:` | killed before by `SMOKE`: round-trips a small body |
| E18 | E | readEnvelope: first checksum byte not compared | `for i in 0 ..< 32:` → `for i in 1 ..< 32:` | **killed after** by `WIRE`: a wrong FIRST checksum byte is refused as checksum |
| E19 | E | readEnvelope: last checksum byte not compared | `for i in 0 ..< 32:` → `for i in 0 ..< 31:` | killed before by `SMOKE`: bad checksum raises ERbpiCorrupt(field: checksum) |
| E20 | E | readEnvelope: checksum comparison dropped | `if bytes[bodyEnd + i] != expected[i]:` → `if false and bytes[bodyEnd + i] != expected[i]:` | killed before by `SMOKE`: bad checksum raises ERbpiCorrupt(field: checksum) |
| E21 | E | readEnvelope: returned body drops its first byte | `for i in 0 ..< bodyLen:` → `for i in 1 ..< bodyLen:` | killed before by `SMOKE`: round-trips a small body |
| R01 | R | raiseRbpiCorrupt: field set to detail | `e.field = field` → `e.field = detail` | killed before by `SMOKE`: bad magic raises ERbpiCorrupt(field: magic) |
| R02 | R | raiseRbpiCorrupt: detail dropped | `e.detail = detail` → `e.detail = ""` | killed before by `SMOKE`: raiseRbpiCorrupt tags the field |
| R03 | R | raiseRbpiCorrupt: message omits the detail | `corrupt RBPI envelope (" & field & "): " & detail)` → `corrupt RBPI envelope (" & field & "): ")` | **killed after** by `WIRE`: the refusal's message names the field and carries the diagnostic |
| R04 | R | raiseRbpiCorrupt: message omits the field | `corrupt RBPI envelope (" & field & "): " & detail)` → `corrupt RBPI envelope (): " & detail)` | **killed after** by `WIRE`: the refusal's message names the field and carries the diagnostic |
| C01 | C | bytesToI64: != 8 -> < 8 (a 9-byte int accepted) | `if bytes.len != 8:` → `if bytes.len < 8:` | **killed after** by `WIRE`: a signed int that is not exactly 8 bytes is refused as body |
| C02 | C | bytesToI64: length check dropped | `if bytes.len != 8:` → `if false:` | **killed after** by `WIRE`: a signed int that is not exactly 8 bytes is refused as body |
| C03 | C | i64ToBytes: wrong shift | `result[i] = byte((raw shr (i * 8)) and 0xff'u64)` → `result[i] = byte((raw shr (i * 7)) and 0xff'u64)` | killed before by `SMOKE`: FieldValue variants — int (positive and negative, including low(int)) |
| C04 | C | package ref: version never encoded | `if e.pkgVersion.len > 0:` → `if false:` | **killed after** by `WIRE`: a package ref keeps its version pin and its binary names |
| C05 | C | package ref: empty version key emitted | `if e.pkgVersion.len > 0:` → `if e.pkgVersion.len >= 0:` | **killed after** by `WIRE`: elements without their optional values carry none of their keys |
| C06 | C | package ref: binaries never encoded | `if e.pkgBinaries.len > 0:` → `if false:` | **killed after** by `WIRE`: a package ref keeps its version pin and its binary names |
| C07 | C | package ref: version not decoded | `version = expectText(verVal, KeyVersion)` → `discard expectText(verVal, KeyVersion)` | **killed after** by `WIRE`: a package ref keeps its version pin and its binary names |
| C08 | C | package ref: binaries not decoded | `binaries.add expectText(it, KeyBinaries)` → `discard expectText(it, KeyBinaries)` | **killed after** by `WIRE`: a package ref keeps its version pin and its binary names |
| C09 | C | when-guard: predicate dropped on encode | `entry(KeyPredicate, cborText(e.predicate.expr))` → `entry(KeyPredicate, cborText(""))` | killed before by `SMOKE`: WhenGuard activity element round-trips (with nested body) |
| C10 | C | config override: guard never encoded | `if c.guard.expr.len > 0:` → `if false:` | **killed after** by `WIRE`: a config override keeps its package, key and guard |
| C11 | C | decodeGuard: guard not decoded (config overrides and resources) | `result.expr = expectText(v, KeyGuard)` → `discard expectText(v, KeyGuard)` | **killed after** by `WIRE`: a config override keeps its package, key and guard |
| C12 | C | resource: guard never encoded | `if r.guard.expr.len > 0:` → `if false:` | **killed after** by `WIRE`: a resource keeps its guard and its activity |
| C13 | C | resource: activity never encoded | `if r.activity.len > 0:` → `if false:` | **killed after** by `WIRE`: a resource keeps its guard and its activity |
| C14 | C | resource: activity not decoded | `result.activity = expectText(activity, KeyActivity)` → `discard expectText(activity, KeyActivity)` | **killed after** by `WIRE`: a resource keeps its guard and its activity |
| C15 | C | resource: explicit fields sort removed | `fieldEntries.sort(proc(a, b: DynamicMapEntry): int = cmp(a.key, b.key))` → `discard` | **equivalent**: the cbor encoder sorts every map's entries itself (`canonicalEntries` in `libs/cbor/src/cbor/encode.nim`), so the bytes are identical; the in-memory tree is never exposed. |
| C16 | C | resource: dependsOn dropped on encode | `deps.add encodeResourceAddress(d)` → `discard encodeResourceAddress(d)` | killed before by `SMOKE`: ResourceIntent dependsOn round-trips |
| C17 | C | encodeHosts: explicit sort removed | multi-line, see [below](#c17) | **equivalent**: same as C15: the encoder canonicalises map order, so the bytes are identical. |
| C18 | C | adapterPreference: chain dropped on encode | `adapters.add cborText(a)` → `discard cborText(a)` | **killed after** by `WIRE`: the per-OS adapter chains keep their adapters in order |
| C19 | C | adapterPreference: not decoded | `result[e.key] = chain` → `discard chain` | **killed after** by `WIRE`: the per-OS adapter chains keep their adapters in order |
| C20 | C | adapterPreference: optional key made required | multi-line, see [below](#c20) | **killed after** by `WIRE`: a body without buildActions or adapterPreference decodes with both empty |
| C21 | C | buildActions: key omitted when empty (documented: always present) | multi-line, see [below](#c21) | **killed after** by `WIRE`: an empty profile carries exactly the required keys, buildActions included |
| C22 | C | buildActions: optional key made required | multi-line, see [below](#c22) | **killed after** by `WIRE`: a body without buildActions or adapterPreference decodes with both empty |
| C23 | C | buildAction: argv not decoded | `ba.argv.add expectText(it, KeyArgv)` → `discard expectText(it, KeyArgv)` | **killed after** by `WIRE`: a build action keeps every field the envelope carries |
| C24 | C | buildAction: deps not decoded | `ba.deps.add expectText(it, KeyDeps)` → `discard expectText(it, KeyDeps)` | **killed after** by `WIRE`: a build action keeps every field the envelope carries |
| C25 | C | buildAction: inputs not decoded | `ba.inputs.add expectText(it, KeyInputs)` → `discard expectText(it, KeyInputs)` | **killed after** by `WIRE`: a build action keeps every field the envelope carries |
| C26 | C | buildAction: outputs not decoded | `ba.outputs.add expectText(it, KeyOutputs)` → `discard expectText(it, KeyOutputs)` | **killed after** by `WIRE`: a build action keeps every field the envelope carries |
| C27 | C | buildAction: toolIdentityRefs not decoded | `ba.toolIdentityRefs.add expectText(it, KeyToolIdentityRefs)` → `discard expectText(it, KeyToolIdentityRefs)` | **killed after** by `WIRE`: a build action keeps every field the envelope carries |
| C28 | C | buildAction: cwd dropped on encode | `entry(KeyCwd, cborText(b.cwd)),` → `entry(KeyCwd, cborText("")),` | **killed after** by `WIRE`: a build action keeps every field the envelope carries |
| C29 | C | buildAction: commandStatsId replaced by id | `entry(KeyCommandStatsId, cborText(b.commandStatsId)),` → `entry(KeyCommandStatsId, cborText(b.id)),` | **killed after** by `WIRE`: a build action keeps every field the envelope carries |
| C30 | C | buildAction: requiresElevation always false | `entry(KeyRequiresElevation, cborBool(b.requiresElevation)),` → `entry(KeyRequiresElevation, cborBool(false)),` | **killed after** by `WIRE`: a build action keeps every field the envelope carries |
| C31 | C | buildAction: cacheable always true | `entry(KeyCacheable, cborBool(b.cacheable)),` → `entry(KeyCacheable, cborBool(true)),` | **killed after** by `WIRE`: a build action keeps every field the envelope carries |
| C32 | C | buildAction: substituteOnly not decoded | `ba.substituteOnly = expectBool(soNode, KeySubstituteOnly)` → `discard expectBool(soNode, KeySubstituteOnly)` | **killed after** by `WIRE`: a build action keeps every field the envelope carries |
| C33 | C | buildAction: expectedOutputDigest not decoded | `ba.expectedOutputDigest = expectText(eodNode, KeyExpectedOutputDigest)` → `discard expectText(eodNode, KeyExpectedOutputDigest)` | **killed after** by `WIRE`: a build action keeps every field the envelope carries |
| C34 | C | buildAction: activity never encoded | `if b.activity.len > 0:` → `if false:` | **killed after** by `WIRE`: a build action keeps every field the envelope carries |
| C35 | C | buildAction: empty activity key emitted | `if b.activity.len > 0:` → `if b.activity.len >= 0:` | **killed after** by `WIRE`: elements without their optional values carry none of their keys |
| C36 | C | buildAction: timeoutSeconds never encoded | `if b.timeoutSeconds > 0:` → `if false:` | **killed after** by `WIRE`: a build action keeps every field the envelope carries |
| C37 | C | buildAction: timeoutSeconds 0 emitted | `if b.timeoutSeconds > 0:` → `if b.timeoutSeconds >= 0:` | **killed after** by `WIRE`: a build action keeps every field the envelope carries |
| C38 | C | buildAction decode: timeoutSeconds 0 accepted | `if toNode.kind != dvUInt or toNode.uintValue == 0 or` → `if toNode.kind != dvUInt or` | **killed after** by `WIRE`: a build action's timeoutSeconds must be a positive int32 count |
| C39 | C | buildAction decode: timeout upper bound > -> >= | `toNode.uintValue > uint64(high(int32)):` → `toNode.uintValue >= uint64(high(int32)):` | **killed after** by `WIRE`: a build action keeps every field the envelope carries |
| C40 | C | buildAction decode: timeout upper bound widened to int64 | `toNode.uintValue > uint64(high(int32)):` → `toNode.uintValue > uint64(high(int64)):` | **killed after** by `WIRE`: a build action's timeoutSeconds must be a positive int32 count |
| C41 | C | buildAction decode: timeout kind check dropped | `if toNode.kind != dvUInt or toNode.uintValue == 0 or` → `if toNode.uintValue == 0 or` | **killed after** by `WIRE`: a build action's timeoutSeconds must be a positive int32 count |
| C42 | C | buildAction decode: substituteOnly made required | multi-line, see [below](#c42) | **killed after** by `WIRE`: a build action without substituteOnly or a digest is an ordinary edge |
| C43 | C | dataFiles: never encoded | `entries.add entry(KeyDataFiles, encodeStringArray(p.dataFiles))` → `discard` | killed before by `SMOKE`: GM4: data-file references round-trip and are absent when empty |
| C44 | C | dataFiles: empty key emitted | `if p.dataFiles.len > 0:` → `if p.dataFiles.len >= 0:` | **killed after** by `WIRE`: an empty profile carries exactly the required keys, buildActions included |
| C45 | C | catalogImports: never encoded | `if p.catalogImports.len > 0:` → `if false:` | **killed after** by `WIRE`: catalog imports round-trip in order |
| C46 | C | catalogImports: empty key emitted | `if p.catalogImports.len > 0:` → `if p.catalogImports.len >= 0:` | **killed after** by `WIRE`: an empty profile carries exactly the required keys, buildActions included |
| C47 | C | catalogImports: not decoded | `result.catalogImports.add expectText(it, KeyCatalogImports)` → `discard expectText(it, KeyCatalogImports)` | **killed after** by `WIRE`: catalog imports round-trip in order |
| C48 | C | addOn: never encoded | `if p.addOn.declared:` → `if false:` | **killed after** by `WIRE`: an addOn: section round-trips, with and without confirmTimeout |
| C49 | C | addOn: declared not set on decode | `result.addOn.declared = true` → `discard` | **killed after** by `WIRE`: an addOn: section round-trips, with and without confirmTimeout |
| C50 | C | addOn: managedEtcPrefixes not decoded | `result.addOn.managedEtcPrefixes.add expectText(it, KeyManagedEtcPrefixes)` → `discard expectText(it, KeyManagedEtcPrefixes)` | **killed after** by `WIRE`: an addOn: section round-trips, with and without confirmTimeout |
| C51 | C | addOn: confirmTimeout 0 emitted | `if p.addOn.confirmTimeoutSec > 0:` → `if p.addOn.confirmTimeoutSec >= 0:` | **killed after** by `WIRE`: an addOn: section round-trips, with and without confirmTimeout |
| C52 | C | addOn: confirmTimeout never encoded | `if p.addOn.confirmTimeoutSec > 0:` → `if false:` | **killed after** by `WIRE`: an addOn: section round-trips, with and without confirmTimeout |
| C53 | C | addOn decode: confirmTimeout bound > -> >= | `ct.uintValue > 86400'u64` → `ct.uintValue >= 86400'u64` | **killed after** by `WIRE`: an addOn: section round-trips, with and without confirmTimeout |
| C54 | C | addOn decode: confirmTimeout bound widened | `ct.uintValue > 86400'u64` → `ct.uintValue > 864000'u64` | **killed after** by `WIRE`: addOn.confirmTimeout must be between 1 and 86400 seconds |
| C55 | C | addOn decode: confirmTimeout 0 accepted | `if ct.kind != dvUInt or ct.uintValue == 0 or` → `if ct.kind != dvUInt or` | **killed after** by `WIRE`: addOn.confirmTimeout must be between 1 and 86400 seconds |
| C56 | C | baseOs: never encoded | `if p.baseOs.declared:` → `if false:` | **killed after** by `WIRE`: a baseOs: section round-trips |
| C57 | C | baseOs decode: malformed section dropped silently | `raiseRbpiCorrupt("body", "baseOs: " & e.msg)` → `discard e` | **killed after** by `WIRE`: a malformed baseOs: section is refused, not dropped |
| C58 | C | hostApplies: not decoded | `result.hostApplies = decodeHosts(haNode)` → `discard decodeHosts(haNode)` | killed before by `SMOKE`: hostApplies round-trips, and is absent from the wire when empty |
| C59 | C | hostSystems decode: unknown mode read as full | multi-line, see [below](#c59) | **killed after** by `WIRE`: a hostSystems entry with an unknown or missing mode is refused |
| C60 | C | hostSystems decode: addOn read as full | `of $hsmAddOn: decl.mode = hsmAddOn` → `of $hsmAddOn: decl.mode = hsmFull` | killed before by `SMOKE`: hostSystems round-trips (RBPI and JSON), absent when empty |
| C61 | C | hostSystems decode: missing-mode check dropped | `if not modeFound:` → `if false:` | **equivalent**: without the check, `lookupOpt` returns the default `DynamicValue` (`dvNull`) and `expectText` refuses it as `ERbpiCorrupt(field: "body")` naming `mode`; only the wording of the detail differs. |
| C62 | C | hostSystems decode: impossible declaration accepted | `if problem.len > 0:` → `if false:` | killed before by `SMOKE`: hostSystems round-trips (RBPI and JSON), absent when empty |
| C63 | C | hostSystems: empty managedBy emitted | `if decl.managedBy.len > 0:` → `if decl.managedBy.len >= 0:` | **killed after** by `WIRE`: elements without their optional values carry none of their keys |
| C64 | C | hostSystems: activities never encoded | `if decl.activities.len > 0:` → `if false:` | killed before by `SMOKE`: hostSystems round-trips (RBPI and JSON), absent when empty |
| C65 | C | stowScopes: empty guard emitted | `if s.guard.expr.len > 0:` → `if s.guard.expr.len >= 0:` | **killed after** by `WIRE`: elements without their optional values carry none of their keys |
| C66 | C | hostSystems: explicit sort removed | multi-line, see [below](#c66) | **equivalent**: same as C15: the encoder canonicalises map order, so the bytes are identical. |
| C67 | C | FieldValue decode: unknown tag read as empty string | multi-line, see [below](#c67) | **killed after** by `WIRE`: an unknown variant tag is refused, not read as some default |
| C68 | C | ConfigValue decode: unknown tag read as empty string | multi-line, see [below](#c68) | **killed after** by `WIRE`: an unknown variant tag is refused, not read as some default |
| C69 | C | ActivityElement decode: unknown tag read as empty package ref | multi-line, see [below](#c69) | **killed after** by `WIRE`: an unknown variant tag is refused, not read as some default |
| C70 | C | decode: malformed CBOR escapes as CborError | `raiseRbpiCorrupt("body", "malformed CBOR: " & e.msg)` → `raise e` | **killed after** by `WIRE`: bytes that are not CBOR are refused as body |
| C71 | C | expectMap: kind check dropped | `if v.kind != dvMap:` → `if false:` | **killed after** by `WIRE`: a body whose root is not a map is refused as body |
| C72 | C | expectArray: kind check dropped | `if v.kind != dvArray:` → `if false:` | **killed after** by `WIRE`: a value of the wrong CBOR kind is refused as body |
| C73 | C | expectText: kind check dropped | `if v.kind != dvText:` → `if false:` | **killed after** by `WIRE`: a value of the wrong CBOR kind is refused as body |
| C74 | C | expectBool: kind check dropped | `if v.kind != dvBool:` → `if false:` | **killed after** by `WIRE`: a value of the wrong CBOR kind is refused as body |
| C75 | C | expectBytes: kind check dropped | `if v.kind != dvBytes:` → `if false:` | **killed after** by `WIRE`: a value of the wrong CBOR kind is refused as body |
| C76 | C | lookup: missing required key returns null instead of raising | multi-line, see [below](#c76) | **equivalent**: `lookup`'s result always goes through an `expect*`/`decode*` helper, and every one of them refuses the default `dvNull` as `ERbpiCorrupt(field: "body")`; only the wording of the detail differs. |
| C77 | C | lookupOpt: found=false reset removed | multi-line, see [below](#c77) | **equivalent**: every caller declares its `found` flag `false` before calling `lookupOpt`. |
| C78 | C | config override decode: pkg read from the key field | `pkg: expectText(lookup(entries, KeyPkg, "ConfigOverride"), KeyPkg),` → `pkg: expectText(lookup(entries, KeyKey, "ConfigOverride"), KeyPkg),` | **killed after** by `WIRE`: a config override keeps its package, key and guard |
| C79 | C | config override encode: pkg written as key | `var fields = @[entry(KeyPkg, cborText(c.pkg)),` → `var fields = @[entry(KeyPkg, cborText(c.key)),` | **killed after** by `WIRE`: a config override keeps its package, key and guard |
| C80 | C | adapterPreference: explicit empty-table init on absence removed | multi-line, see [below](#c80) | **equivalent**: `result.adapterPreference` is a default-initialised (empty) `OrderedTable` already. |
| C81 | C | hosts: not decoded | `result.hosts = decodeHosts(` → `discard decodeHosts(` | killed before by `SMOKE`: ProfileIntent with one activity + one resource + one host round-trips |
| C82 | C | package ref decode: name corrupted | multi-line, see [below](#c82) | killed before by `SMOKE`: ProfileIntent with one activity + one resource + one host round-trips |

## Multi-line legs

### E03

replace

```
    raiseRbpiCorrupt("envelope",
      "input is " & $bytes.len & " bytes; need at least " &
      $RbpiHeaderSize & " for the header")
```

with

```
    raiseRbpiCorrupt("header",
      "input is " & $bytes.len & " bytes; need at least " &
      $RbpiHeaderSize & " for the header")
```

### C17

replace

```
  hostEntries.sort(proc(a, b: DynamicMapEntry): int = cmp(a.key, b.key))
  cborMap(hostEntries)
```

with

```
  cborMap(hostEntries)
```

### C20

replace

```
  let apNode = lookupOpt(entries, KeyAdapterPreference, apFound)
```

with

```
  let apNode = lookup(entries, KeyAdapterPreference, "ProfileIntent")
  apFound = true
```

### C21

replace

```
            entry(KeyBuildActions, cborArray(bas)),
```

with

```
(nothing)
```

replace

```
  if p.dataFiles.len > 0:
```

with

```
  if bas.len > 0:
    entries.add entry(KeyBuildActions, cborArray(bas))
  if p.dataFiles.len > 0:
```

### C22

replace

```
  let baNode = lookupOpt(entries, KeyBuildActions, baFound)
```

with

```
  let baNode = lookup(entries, KeyBuildActions, "ProfileIntent")
  baFound = true
```

### C42

replace

```
  let soNode = lookupOpt(bEntries, KeySubstituteOnly, soFound)
```

with

```
  let soNode = lookup(bEntries, KeySubstituteOnly, "ProfileBuildAction")
      soFound = true
```

### C59

replace

```
        raiseRbpiCorrupt("body", KeyHostSystems & "." & e.key &
          " has an unknown mode `" & modeText & "`")
```

with

```
        decl.mode = hsmFull
```

### C66

replace

```
    hostEntries.sort(proc(a, b: DynamicMapEntry): int = cmp(a.key, b.key))
    entries.add
```

with

```
    entries.add
```

### C67

replace

```
    raiseRbpiCorrupt("body",
      "unknown FieldValue kind tag '" & kind & "'")
```

with

```
    strField("")
```

### C68

replace

```
    raiseRbpiCorrupt("body",
      "unknown ConfigValue kind tag '" & kind & "'")
```

with

```
    strValue("")
```

### C69

replace

```
    raiseRbpiCorrupt("body",
      "unknown ActivityElement kind tag '" & kind & "'")
```

with

```
    ActivityElement(kind: aekPackageRef)
```

### C76

replace

```
  raiseRbpiCorrupt("body",
    "missing required key '" & key & "' in '" & parent & "'")
```

with

```
  discard
```

### C77

replace

```
      return e.value
  found = false
```

with

```
      return e.value
```

### C80

replace

```
    result.adapterPreference = initOrderedTable[string, seq[string]]()
  # GM4
```

with

```
    discard
  # GM4
```

### C82

replace

```
    ActivityElement(kind: aekPackageRef,
      pkgName:
```

with

```
    ActivityElement(kind: aekPackageRef,
      pkgName: "x" & 
```

## A gap no mutant reaches: `rebootRequired` has no key on the wire

`ProfileBuildAction.rebootRequired` (`libs/repro_profile/src/repro_profile/types.nim`)
is not encoded by `encodeBuildAction` nor decoded in
`decodeProfileIntentFromBytes`, so every action edge comes out of
`decodeRbpi` with `rebootRequired = false`. `repro infra apply` reads its
action edges from exactly that decode (`libs/repro_cli_support/src/repro_cli_support/infra.nim`,
`decodeRbpi(artifact.rbpiBytes)` and then `intent.buildActions`), while the
reboot notice it should produce is read from `action.rebootRequired`
(`libs/repro_profile_compile/src/repro_profile_compile/apply_build_actions.nim`).
The tests that cover the notice build `ProfileBuildAction` values directly and
never cross the envelope. No mutation can remove code that does not exist, so
this register does not count it; `WIRE`'s round-trip case leaves the field at
its default so that it stays green until the codec carries it (which needs a
schema-version bump).
