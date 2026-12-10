# Mutation register — `libs/repro_hash` (hash policy and hex rendering)

**What is under test.** The public surface of `libs/repro_hash`:
`casDigest`, `casFileDigest`, `blake3DomainDigest`, `localHash`,
`localHashSelection` (`repro_hash/policy`, re-exported by
`repro_hash/blake3_policy` and `repro_hash/fast_local`), and the two `toHex`
overloads in `repro_hash/text`. The promises measured are the module README's
("CAS and cross-machine identities use BLAKE3-256. Local invalidation uses
GxHash only when a real implementation is available; otherwise it selects the
real XXH3 fallback and reports that decision") and the ones the source states
in its own doc comments: the frame layout is the fingerprint, the
local-invalidation domain is refused by every BLAKE3 entry point, and the file
digest refuses a file that does not have the size it declared.

**Suites.**

| short name | test source | added |
|---|---|---|
| `FRAME` | `tests/unit/t_hash_policy_frame_bytes.nim` | before this pass |
| `CONTRACT` | `tests/unit/t_repro_hash_public_contract.nim` | by this pass |

`FRAME` pins the BYTES of 177 digests against an external witness. It never
looks at anything else a caller receives, which is where every non-equivalent
survivor below lived. `CONTRACT` covers that remainder: the `algorithm` and
`domain` a digest reports, the default domain, the local-invalidation refusal
of `casFileDigest`, the declared-size check, the local-hash selection report,
and `toHex`.

**Measured** on 2026-12-10 against `agents` at `2075be954` (production code
unchanged by this pass), Nim 2.3.1 from the Reprobuild dev shell, each test
binary built with `nim c --hints:off --warnings:off` and run under
`timeout 60`; each compile under `timeout 300`.

## Result

| | mutants | killed | survived | equivalent | kill rate (all) | kill rate (non-equivalent) |
|---|---|---|---|---|---|---|
| before (`FRAME` only) | 67 | 40 | 27 | 8 | 59.7% | 40 / 59 = 67.8% |
| after (`FRAME` + `CONTRACT`) | 67 | 59 | 8 | 8 | 88.1% | 59 / 59 = 100% |

No survivor exposed a defect in the module: every one that was not
equivalent was a promise no test held the code to.

## How to re-measure one leg

From the repository root, inside the dev shell. Each leg below is one
`(id, file, replace, with)` entry of the catalogue at the end of this file;
`replace` must occur EXACTLY ONCE in the target (the harness refuses the leg
otherwise), and the replacement is a plain string replace, not a regex.

```
cp <target> /tmp/leg.bak && sha256sum <target>          # record first
# apply the replacement (python3 str.replace)
nim c --hints:off --warnings:off --out:/tmp/frame tests/unit/t_hash_policy_frame_bytes.nim && timeout 60 /tmp/frame
nim c --hints:off --warnings:off --out:/tmp/contract tests/unit/t_repro_hash_public_contract.nim && timeout 60 /tmp/contract
cp /tmp/leg.bak <target> && sha256sum <target>          # must match the first hash
```

A leg is **killed** when either binary exits non-zero (a `[FAILED]` case, a
`doAssert`, or the `timeout`), **survived** when both pass. A leg that does
not compile is reported as `compile-error` and counted in neither; no leg in
this register is one. Restoration is by file copy against the hash recorded first;
the harness asserts the hash after every leg, and every leg in this register
restored byte-identical. The harness itself is reproduced at the end of this
file.

## Survivors before this pass, and their disposition

| id | mutation | disposition |
|---|---|---|
| M33 | `casFileDigest` refuses only a file LONGER than declared (`!=` → `>`) | killed by `CONTRACT` `a file shorter than its declared size is refused, not digested` |
| M34 | refuses only a file SHORTER than declared (`!=` → `<`) | killed by `CONTRACT` `a file longer than its declared size is refused, not digested` |
| M35 | the size check raises nothing | killed by both size cases above |
| M40 | `casDigest` reports `haXxh3_64` | killed by `casDigest is BLAKE3-256 and carries the domain it was asked for` and `blake3DomainDigest is BLAKE3-256 and carries its domain` |
| M41 | `casDigest` reports `hdCasContent` whatever domain it hashed | killed by the same two cases |
| M42 | `casDigest`'s default domain is `hdActionFingerprint` | killed by `casDigest without a domain is the CAS-content digest`, `a file of exactly its declared size is digested` |
| M43 | `casFileDigest` accepts `hdLocalInvalidation` | killed by `casFileDigest refuses the local-invalidation domain` |
| M44 | `casFileDigest` reports `haXxh3_64` | killed by `casFileDigest is BLAKE3-256, carries its domain, and defaults to CAS content` |
| M45 | `casFileDigest` reports `hdCasContent` whatever domain it hashed | killed by the same case |
| M46 | `casFileDigest`'s default domain is `hdActionFingerprint` | killed by the same case and `a file of exactly its declared size is digested` |
| M51 | the selection names implementation `gxhash` while selecting XXH3 | killed by `the selection names its algorithm, implementation and reason` |
| M52 | the selection gives no reason for the fallback | killed by the same case |
| M54 | `localHash` reports `haGxHash64` for an XXH3 value | killed by `localHash carries the selected algorithm and the local domain` |
| M55 | `localHash` reports `hdCasContent` | killed by the same case |
| M60 | `toHex(bytes)` renders one digit per byte | killed by `bytes render as two lowercase digits each, in order`, `a digest renders the same through repro_hash and blake3` |
| M61 | `toHex(bytes)` renders upper case | killed by the same two cases |
| M62 | `toHex(uint64)` pads to 8 digits | killed by `a uint64 renders as sixteen lowercase, zero-padded digits` |
| M63 | `toHex(uint64)` renders upper case | killed by the same case |
| M65 | `toHex(bytes)` drops the last byte | killed by the two byte-rendering cases |
| M11 | `putU64Le` writes byte 6 of the length again where byte 7 belongs | **equivalent**: byte 7 of the payload length is non-zero only for a payload of 2^56 bytes or more, which no caller can build |
| M13 | `putString` skips a 1-byte string | **equivalent**: its only callers pass `FrameMagic` and a domain tag, all 11 bytes or longer |
| M18 | the `doAssert pos == result.len` backstop is removed | **equivalent**: with the `put*` helpers unmutated, `pos` reaches `result.len` for every input, so the assert never fires (the short-write legs M09, M14, M66, M67 are killed in both passes; whether they are killed WITHOUT the assert was not measured here) |
| M37 | the file is read in 1 KiB chunks instead of 1 MiB | **equivalent**: BLAKE3 absorbs update boundaries by construction; `FRAME`'s 1 MiB + 1 file crosses a chunk edge either way |
| M48 | `blake3DomainDigest`'s own local-invalidation guard is disabled | **equivalent**: it then calls `casDigest`, which raises the same `ValueError` for the same domain |
| M58 | the `haGxHash64` arm of `localHash` returns a value instead of raising | **equivalent**: unreachable — `gxhash.isAvailable()` is the constant `false`, so the selection never names GxHash |
| M59 | the `haBlake3_256` arm of `localHash` returns a value instead of raising | **equivalent**: unreachable — the selection only ever names GxHash or XXH3 |
| M64 | `toHex(bytes)` pre-sizes its string to 0 | **equivalent**: capacity only; the rendered text is the same |

M58 and M59 were first written as `discard`, which does not compile (a
`case` arm of an expression must yield a value); they were rewritten as the
value-returning legs above and re-measured against `FRAME` alone before the
`after` pass, so the `before` row counts them as survivors, not as killed by
the compiler.

M11 is the defect the source comment above `putU16Le` describes ("a field
that writes its full width with the WRONG VALUE … leaves every pinned digest
unchanged"). It is recorded here as equivalent because no test can construct
its input, not because it is harmless: the `doAssert` does not see it either.

## All legs

`before` is `FRAME` alone; `after` is `FRAME` + `CONTRACT`. Long texts are
shortened here (`⏎` is a newline); the exact strings are in the catalogue
below.

| id | file | replace | with | before | after |
|---|---|---|---|---|---|
| M01 | policy.nim | `"cas-content"` | `"cas-contents"` | killed | killed |
| M02 | policy.nim | `"action-fingerprint"` | `"action_fingerprint"` | killed | killed |
| M03 | policy.nim | `of hdLocalInvalidation: "local-invalidation"` | `of hdLocalInvalidation: "local-invalidatio"` | killed | killed |
| M04 | policy.nim | `"metadata-envelope"` | `"metadata-envelop"` | killed | killed |
| M05 | policy.nim | `const FrameMagic = "reprobuild.hash.v1\0"` | `const FrameMagic = "reprobuild.hash.v1"` | killed | killed |
| M06 | policy.nim | `const FrameMagic = "reprobuild.hash.v1\0"` | `const FrameMagic = "reprobuild.hash.v2\0"` | killed | killed |
| M07 | policy.nim | `  for shift in [0, 8]:⏎    dest[pos]` | `  for shift in [8, 0]:⏎    dest[pos]` | killed | killed |
| M08 | policy.nim | `  for shift in [0, 8]:⏎    dest[pos]` | `  for shift in [0, 0]:⏎    dest[pos]` | killed | killed |
| M09 | policy.nim | `  for shift in [0, 8, 16, 24, 32, 40, 48, 56]:⏎    dest[pos]` | `  for shift in [0, 8, 16, 24, 32, 40, 48]:⏎    dest[pos]` | killed | killed |
| M10 | policy.nim | `  for shift in [0, 8, 16, 24, 32, 40, 48, 56]:⏎    dest[pos]` | `  for shift in [8, 0, 16, 24, 32, 40, 48, 56]:⏎    dest[pos]` | killed | killed |
| M11 | policy.nim | `  for shift in [0, 8, 16, 24, 32, 40, 48, 56]:⏎    dest[pos]` | `  for shift in [0, 8, 16, 24, 32, 40, 48, 48]:⏎    dest[pos]` | survived | survived |
| M12 | policy.nim | `    dest[pos] = byte((value shr shift) and 0xff'u64)` | `    dest[pos] = byte((value shr shift) and 0x7f'u64)` | killed | killed |
| M13 | policy.nim | `proc putString(dest: var seq[byte]; pos: var int; value: string) =⏎  if value.len > 0:` | `proc putString(dest: var seq[byte]; pos: var int; value: string) =⏎  if value.len > 1:` | survived | survived |
| M14 | policy.nim | `proc putBytes(dest: var seq[byte]; pos: var int; value: openArray[byte]) =⏎  if value.l…` | `proc putBytes(dest: var seq[byte]; pos: var int; value: openArray[byte]) =⏎  if value.l…` | killed | killed |
| M15 | policy.nim | `  result.putU16Le(pos, uint16(tag.len))` | `  result.putU16Le(pos, uint16(tag.len + 1))` | killed | killed |
| M16 | policy.nim | `  result.putU64Le(pos, uint64(payload.len))` | `  result.putU64Le(pos, uint64(payload.len + 1))` | killed | killed |
| M17 | policy.nim | `  result.putString(pos, tag)⏎` | `  result.putString(pos, "cas-content"[0 ..< tag.len])⏎` | killed | killed |
| M18 | policy.nim | `  doAssert pos == result.len, "framed payload is short: " & $pos & " of " &⏎    $result…` | `  discard` | survived | survived |
| M19 | policy.nim | `  bytes[1] = byte((value shr 8) and 0xff'u16)` | `  bytes[1] = byte(value and 0xff'u16)` | killed | killed |
| M20 | policy.nim | `  bytes[0] = byte(value and 0xff'u16)` | `  bytes[0] = byte((value shr 8) and 0xff'u16)` | killed | killed |
| M21 | policy.nim | `    bytes[shift div 8] = byte((value shr shift) and 0xff'u64)` | `    bytes[7 - shift div 8] = byte((value shr shift) and 0xff'u64)` | killed | killed |
| M22 | policy.nim | `    bytes[shift div 8] = byte((value shr shift) and 0xff'u64)` | `    bytes[shift div 8] = byte((value shr shift) and 0x7f'u64)` | killed | killed |
| M23 | policy.nim | `  hasher.update(FrameMagic)⏎  hasher.updateU16Le(uint16(tag.len))⏎  hasher.update(tag)⏎…` | `  hasher.updateU16Le(uint16(tag.len))⏎  hasher.update(tag)⏎  hasher.updateU64Le(uint64(…` | killed | killed |
| M24 | policy.nim | `  hasher.updateU16Le(uint16(tag.len))⏎  hasher.update(tag)⏎  hasher.updateU64Le(uint64(…` | `  hasher.update(tag)⏎  hasher.updateU64Le(uint64(payload.len))` | killed | killed |
| M25 | policy.nim | `  hasher.update(tag)⏎  hasher.updateU64Le(uint64(payload.len))` | `  hasher.updateU64Le(uint64(payload.len))` | killed | killed |
| M26 | policy.nim | `  hasher.updateU64Le(uint64(payload.len))⏎  hasher.update(payload)` | `  hasher.update(payload)` | killed | killed |
| M27 | policy.nim | `  hasher.updateU64Le(uint64(payload.len))⏎  hasher.update(payload)` | `  hasher.updateU64Le(uint64(payload.len) + 1)⏎  hasher.update(payload)` | killed | killed |
| M28 | policy.nim | `  hasher.updateU64Le(uint64(payload.len))⏎  hasher.update(payload)` | `  hasher.updateU64Le(uint64(payload.len))` | killed | killed |
| M29 | policy.nim | `  hasher.update(FrameMagic)⏎  hasher.updateU16Le(uint16(tag.len))⏎  hasher.update(tag)⏎…` | `  hasher.updateU16Le(uint16(tag.len))⏎  hasher.update(tag)⏎  hasher.updateU64Le(sizeBytes)` | killed | killed |
| M30 | policy.nim | `  hasher.update(tag)⏎  hasher.updateU64Le(sizeBytes)` | `  hasher.updateU64Le(sizeBytes)` | killed | killed |
| M31 | policy.nim | `  hasher.updateU64Le(sizeBytes)` | `  hasher.updateU64Le(sizeBytes + 1)` | killed | killed |
| M32 | policy.nim | `    if n <= 0:⏎      break` | `    if n < 0:⏎      break` | killed | killed |
| M33 | policy.nim | `  if total != sizeBytes:` | `  if total > sizeBytes:` | survived | killed |
| M34 | policy.nim | `  if total != sizeBytes:` | `  if total < sizeBytes:` | survived | killed |
| M35 | policy.nim | `  if total != sizeBytes:⏎    raise newException(IOError, "file changed while hashing: "…` | `  if total != sizeBytes:⏎    discard` | survived | killed |
| M36 | policy.nim | `    total += uint64(n)⏎` | `    total = uint64(n)⏎` | killed | killed |
| M37 | policy.nim | `  const ChunkSize = 1024 * 1024` | `  const ChunkSize = 1024` | survived | survived |
| M38 | policy.nim | `    hasher.update(addr buffer[0], n)` | `    hasher.update(addr buffer[0], max(n - 1, 0))` | killed | killed |
| M39 | policy.nim | `                domain: HashDomain = hdCasContent): ContentDigest =⏎  if domain == hdLo…` | `                domain: HashDomain = hdCasContent): ContentDigest =⏎  if domain == hdLo…` | killed | killed |
| M40 | policy.nim | `    algorithm: haBlake3_256,⏎    domain: domain,⏎    bytes: framedDigest(` | `    algorithm: haXxh3_64,⏎    domain: domain,⏎    bytes: framedDigest(` | survived | killed |
| M41 | policy.nim | `    algorithm: haBlake3_256,⏎    domain: domain,⏎    bytes: framedDigest(` | `    algorithm: haBlake3_256,⏎    domain: hdCasContent,⏎    bytes: framedDigest(` | survived | killed |
| M42 | policy.nim | `proc casDigest*(payload: openArray[byte];⏎                domain: HashDomain = hdCasCon…` | `proc casDigest*(payload: openArray[byte];⏎                domain: HashDomain = hdAction…` | survived | killed |
| M43 | policy.nim | `                    domain: HashDomain = hdCasContent): ContentDigest =⏎  if domain == …` | `                    domain: HashDomain = hdCasContent): ContentDigest =⏎  if domain == …` | survived | killed |
| M44 | policy.nim | `    algorithm: haBlake3_256,⏎    domain: domain,⏎    bytes: framedFileDigest(` | `    algorithm: haXxh3_64,⏎    domain: domain,⏎    bytes: framedFileDigest(` | survived | killed |
| M45 | policy.nim | `    algorithm: haBlake3_256,⏎    domain: domain,⏎    bytes: framedFileDigest(` | `    algorithm: haBlake3_256,⏎    domain: hdCasContent,⏎    bytes: framedFileDigest(` | survived | killed |
| M46 | policy.nim | `proc casFileDigest*(path: string; sizeBytes: uint64;⏎                    domain: HashDo…` | `proc casFileDigest*(path: string; sizeBytes: uint64;⏎                    domain: HashDo…` | survived | killed |
| M47 | policy.nim | `    bytes: framedFileDigest(path, sizeBytes, domain))` | `    bytes: framedFileDigest(path, sizeBytes, hdCasContent))` | killed | killed |
| M48 | policy.nim | `  if domain == hdLocalInvalidation:⏎    raise newException(ValueError, "local invalidat…` | `  if false:⏎    raise newException(ValueError, "local invalidation is selected through …` | survived | survived |
| M49 | policy.nim | `  casDigest(payload, domain)` | `  casDigest(payload)` | killed | killed |
| M50 | policy.nim | `  if gxhash.isAvailable():` | `  if not gxhash.isAvailable():` | killed | killed |
| M51 | policy.nim | `      implementation: "xxh3",` | `      implementation: "gxhash",` | survived | killed |
| M52 | policy.nim | `      reason: "GxHash unavailable: " & gxhash.unavailableReason())` | `      reason: "")` | survived | killed |
| M53 | policy.nim | `      algorithm: haXxh3_64,⏎      implementation: "xxh3",` | `      algorithm: haGxHash64,⏎      implementation: "xxh3",` | killed | killed |
| M54 | policy.nim | `    LocalInvalidationHash(⏎      algorithm: haXxh3_64,` | `    LocalInvalidationHash(⏎      algorithm: haGxHash64,` | survived | killed |
| M55 | policy.nim | `      domain: hdLocalInvalidation,⏎      value:` | `      domain: hdCasContent,⏎      value:` | survived | killed |
| M56 | policy.nim | `      value: xxh3.value(xxh3.digest64(framed)))` | `      value: xxh3.value(xxh3.digest64(payload)))` | killed | killed |
| M57 | policy.nim | `  let framed = framedPayload(hdLocalInvalidation, payload)` | `  let framed = framedPayload(hdCasContent, payload)` | killed | killed |
| M58 | policy.nim | `    raise newException(ValueError, "GxHash selected but no implementation is linked")` | `    LocalInvalidationHash(algorithm: haGxHash64, domain: hdLocalInvalidation, value: 0)` | survived | survived |
| M59 | policy.nim | `  of haBlake3_256:⏎    raise newException(ValueError, "BLAKE3 is not a local invalidati…` | `  of haBlake3_256:⏎    LocalInvalidationHash(algorithm: haBlake3_256, domain: hdLocalIn…` | survived | survived |
| M60 | text.nim | `    result.add(toHex(int(b), 2).toLowerAscii())` | `    result.add(toHex(int(b), 1).toLowerAscii())` | survived | killed |
| M61 | text.nim | `    result.add(toHex(int(b), 2).toLowerAscii())` | `    result.add(toHex(int(b), 2))` | survived | killed |
| M62 | text.nim | `  toHex(value, 16).toLowerAscii()` | `  toHex(value, 8).toLowerAscii()` | survived | killed |
| M63 | text.nim | `  toHex(value, 16).toLowerAscii()` | `  toHex(value, 16)` | survived | killed |
| M64 | text.nim | `  result = newStringOfCap(bytes.len * 2)` | `  result = newStringOfCap(0)` | survived | survived |
| M65 | text.nim | `  for b in bytes:⏎    result.add` | `  for b in bytes[0 ..< max(bytes.len - 1, 0)]:⏎    result.add` | survived | killed |
| M66 | policy.nim | `  result = newSeq[byte](FrameMagic.len + 2 + tag.len + 8 + payload.len)` | `  result = newSeq[byte](FrameMagic.len + 2 + tag.len + 8 + payload.len + 1)` | killed | killed |
| M67 | policy.nim | `    pos += value.len⏎⏎proc putBytes` | `    pos += value.len - 1⏎⏎proc putBytes` | killed | killed |

## Catalogue (exact replacement strings)

```python
# (id, file, old, new): `old` must occur exactly once in `file`
P = "libs/repro_hash/src/repro_hash/policy.nim"
T = "libs/repro_hash/src/repro_hash/text.nim"
M = [
 ("M01", P, '"cas-content"', '"cas-contents"'),
 ("M02", P, '"action-fingerprint"', '"action_fingerprint"'),
 ("M03", P, 'of hdLocalInvalidation: "local-invalidation"', 'of hdLocalInvalidation: "local-invalidatio"'),
 ("M04", P, '"metadata-envelope"', '"metadata-envelop"'),
 ("M05", P, 'const FrameMagic = "reprobuild.hash.v1\\0"', 'const FrameMagic = "reprobuild.hash.v1"'),
 ("M06", P, 'const FrameMagic = "reprobuild.hash.v1\\0"', 'const FrameMagic = "reprobuild.hash.v2\\0"'),
 ("M07", P, '  for shift in [0, 8]:\n    dest[pos]', '  for shift in [8, 0]:\n    dest[pos]'),
 ("M08", P, '  for shift in [0, 8]:\n    dest[pos]', '  for shift in [0, 0]:\n    dest[pos]'),
 ("M09", P, '  for shift in [0, 8, 16, 24, 32, 40, 48, 56]:\n    dest[pos]', '  for shift in [0, 8, 16, 24, 32, 40, 48]:\n    dest[pos]'),
 ("M10", P, '  for shift in [0, 8, 16, 24, 32, 40, 48, 56]:\n    dest[pos]', '  for shift in [8, 0, 16, 24, 32, 40, 48, 56]:\n    dest[pos]'),
 ("M11", P, '  for shift in [0, 8, 16, 24, 32, 40, 48, 56]:\n    dest[pos]', '  for shift in [0, 8, 16, 24, 32, 40, 48, 48]:\n    dest[pos]'),
 ("M12", P, '    dest[pos] = byte((value shr shift) and 0xff\'u64)', '    dest[pos] = byte((value shr shift) and 0x7f\'u64)'),
 ("M13", P, 'proc putString(dest: var seq[byte]; pos: var int; value: string) =\n  if value.len > 0:', 'proc putString(dest: var seq[byte]; pos: var int; value: string) =\n  if value.len > 1:'),
 ("M14", P, 'proc putBytes(dest: var seq[byte]; pos: var int; value: openArray[byte]) =\n  if value.len > 0:', 'proc putBytes(dest: var seq[byte]; pos: var int; value: openArray[byte]) =\n  if value.len > 1:'),
 ("M15", P, '  result.putU16Le(pos, uint16(tag.len))', '  result.putU16Le(pos, uint16(tag.len + 1))'),
 ("M16", P, '  result.putU64Le(pos, uint64(payload.len))', '  result.putU64Le(pos, uint64(payload.len + 1))'),
 ("M17", P, '  result.putString(pos, tag)\n', '  result.putString(pos, "cas-content"[0 ..< tag.len])\n'),
 ("M18", P, '  doAssert pos == result.len, "framed payload is short: " & $pos & " of " &\n    $result.len', '  discard'),
 ("M19", P, '  bytes[1] = byte((value shr 8) and 0xff\'u16)', '  bytes[1] = byte(value and 0xff\'u16)'),
 ("M20", P, '  bytes[0] = byte(value and 0xff\'u16)', '  bytes[0] = byte((value shr 8) and 0xff\'u16)'),
 ("M21", P, '    bytes[shift div 8] = byte((value shr shift) and 0xff\'u64)', '    bytes[7 - shift div 8] = byte((value shr shift) and 0xff\'u64)'),
 ("M22", P, '    bytes[shift div 8] = byte((value shr shift) and 0xff\'u64)', '    bytes[shift div 8] = byte((value shr shift) and 0x7f\'u64)'),
 ("M23", P, '  hasher.update(FrameMagic)\n  hasher.updateU16Le(uint16(tag.len))\n  hasher.update(tag)\n  hasher.updateU64Le(uint64(payload.len))', '  hasher.updateU16Le(uint16(tag.len))\n  hasher.update(tag)\n  hasher.updateU64Le(uint64(payload.len))'),
 ("M24", P, '  hasher.updateU16Le(uint16(tag.len))\n  hasher.update(tag)\n  hasher.updateU64Le(uint64(payload.len))', '  hasher.update(tag)\n  hasher.updateU64Le(uint64(payload.len))'),
 ("M25", P, '  hasher.update(tag)\n  hasher.updateU64Le(uint64(payload.len))', '  hasher.updateU64Le(uint64(payload.len))'),
 ("M26", P, '  hasher.updateU64Le(uint64(payload.len))\n  hasher.update(payload)', '  hasher.update(payload)'),
 ("M27", P, '  hasher.updateU64Le(uint64(payload.len))\n  hasher.update(payload)', '  hasher.updateU64Le(uint64(payload.len) + 1)\n  hasher.update(payload)'),
 ("M28", P, '  hasher.updateU64Le(uint64(payload.len))\n  hasher.update(payload)', '  hasher.updateU64Le(uint64(payload.len))'),
 ("M29", P, '  hasher.update(FrameMagic)\n  hasher.updateU16Le(uint16(tag.len))\n  hasher.update(tag)\n  hasher.updateU64Le(sizeBytes)', '  hasher.updateU16Le(uint16(tag.len))\n  hasher.update(tag)\n  hasher.updateU64Le(sizeBytes)'),
 ("M30", P, '  hasher.update(tag)\n  hasher.updateU64Le(sizeBytes)', '  hasher.updateU64Le(sizeBytes)'),
 ("M31", P, '  hasher.updateU64Le(sizeBytes)', '  hasher.updateU64Le(sizeBytes + 1)'),
 ("M32", P, '    if n <= 0:\n      break', '    if n < 0:\n      break'),
 ("M33", P, '  if total != sizeBytes:', '  if total > sizeBytes:'),
 ("M34", P, '  if total != sizeBytes:', '  if total < sizeBytes:'),
 ("M35", P, '  if total != sizeBytes:\n    raise newException(IOError, "file changed while hashing: " & path)', '  if total != sizeBytes:\n    discard'),
 ("M36", P, '    total += uint64(n)\n', '    total = uint64(n)\n'),
 ("M37", P, '  const ChunkSize = 1024 * 1024', '  const ChunkSize = 1024'),
 ("M38", P, '    hasher.update(addr buffer[0], n)', '    hasher.update(addr buffer[0], max(n - 1, 0))'),
 ("M39", P, '                domain: HashDomain = hdCasContent): ContentDigest =\n  if domain == hdLocalInvalidation:\n    raise newException(ValueError, "local invalidation domain is not a CAS digest")\n  ContentDigest(\n    algorithm: haBlake3_256,\n    domain: domain,\n    bytes: framedDigest', '                domain: HashDomain = hdCasContent): ContentDigest =\n  if domain == hdLocalInvalidation:\n    discard\n  ContentDigest(\n    algorithm: haBlake3_256,\n    domain: domain,\n    bytes: framedDigest'),
 ("M40", P, '    algorithm: haBlake3_256,\n    domain: domain,\n    bytes: framedDigest(', '    algorithm: haXxh3_64,\n    domain: domain,\n    bytes: framedDigest('),
 ("M41", P, '    algorithm: haBlake3_256,\n    domain: domain,\n    bytes: framedDigest(', '    algorithm: haBlake3_256,\n    domain: hdCasContent,\n    bytes: framedDigest('),
 ("M42", P, 'proc casDigest*(payload: openArray[byte];\n                domain: HashDomain = hdCasContent)', 'proc casDigest*(payload: openArray[byte];\n                domain: HashDomain = hdActionFingerprint)'),
 ("M43", P, '                    domain: HashDomain = hdCasContent): ContentDigest =\n  if domain == hdLocalInvalidation:\n    raise newException(ValueError, "local invalidation domain is not a CAS digest")', '                    domain: HashDomain = hdCasContent): ContentDigest =\n  if domain == hdLocalInvalidation:\n    discard'),
 ("M44", P, '    algorithm: haBlake3_256,\n    domain: domain,\n    bytes: framedFileDigest(', '    algorithm: haXxh3_64,\n    domain: domain,\n    bytes: framedFileDigest('),
 ("M45", P, '    algorithm: haBlake3_256,\n    domain: domain,\n    bytes: framedFileDigest(', '    algorithm: haBlake3_256,\n    domain: hdCasContent,\n    bytes: framedFileDigest('),
 ("M46", P, 'proc casFileDigest*(path: string; sizeBytes: uint64;\n                    domain: HashDomain = hdCasContent)', 'proc casFileDigest*(path: string; sizeBytes: uint64;\n                    domain: HashDomain = hdActionFingerprint)'),
 ("M47", P, '    bytes: framedFileDigest(path, sizeBytes, domain))', '    bytes: framedFileDigest(path, sizeBytes, hdCasContent))'),
 ("M48", P, '  if domain == hdLocalInvalidation:\n    raise newException(ValueError, "local invalidation is selected through localHash")', '  if false:\n    raise newException(ValueError, "local invalidation is selected through localHash")'),
 ("M49", P, '  casDigest(payload, domain)', '  casDigest(payload)'),
 ("M50", P, '  if gxhash.isAvailable():', '  if not gxhash.isAvailable():'),
 ("M51", P, '      implementation: "xxh3",', '      implementation: "gxhash",'),
 ("M52", P, '      reason: "GxHash unavailable: " & gxhash.unavailableReason())', '      reason: "")'),
 ("M53", P, '      algorithm: haXxh3_64,\n      implementation: "xxh3",', '      algorithm: haGxHash64,\n      implementation: "xxh3",'),
 ("M54", P, '    LocalInvalidationHash(\n      algorithm: haXxh3_64,', '    LocalInvalidationHash(\n      algorithm: haGxHash64,'),
 ("M55", P, '      domain: hdLocalInvalidation,\n      value:', '      domain: hdCasContent,\n      value:'),
 ("M56", P, '      value: xxh3.value(xxh3.digest64(framed)))', '      value: xxh3.value(xxh3.digest64(payload)))'),
 ("M57", P, '  let framed = framedPayload(hdLocalInvalidation, payload)', '  let framed = framedPayload(hdCasContent, payload)'),
 ("M58", P, '    raise newException(ValueError, "GxHash selected but no implementation is linked")', '    LocalInvalidationHash(algorithm: haGxHash64, domain: hdLocalInvalidation, value: 0)'),
 ("M59", P, '  of haBlake3_256:\n    raise newException(ValueError, "BLAKE3 is not a local invalidation hash")', '  of haBlake3_256:\n    LocalInvalidationHash(algorithm: haBlake3_256, domain: hdLocalInvalidation, value: 0)'),
 ("M60", T, '    result.add(toHex(int(b), 2).toLowerAscii())', '    result.add(toHex(int(b), 1).toLowerAscii())'),
 ("M61", T, '    result.add(toHex(int(b), 2).toLowerAscii())', '    result.add(toHex(int(b), 2))'),
 ("M62", T, '  toHex(value, 16).toLowerAscii()', '  toHex(value, 8).toLowerAscii()'),
 ("M63", T, '  toHex(value, 16).toLowerAscii()', '  toHex(value, 16)'),
 ("M64", T, '  result = newStringOfCap(bytes.len * 2)', '  result = newStringOfCap(0)'),
 ("M65", T, '  for b in bytes:\n    result.add', '  for b in bytes[0 ..< max(bytes.len - 1, 0)]:\n    result.add'),
 ("M66", P, '  result = newSeq[byte](FrameMagic.len + 2 + tag.len + 8 + payload.len)', '  result = newSeq[byte](FrameMagic.len + 2 + tag.len + 8 + payload.len + 1)'),
 ("M67", P, '    pos += value.len\n\nproc putBytes', '    pos += value.len - 1\n\nproc putBytes'),
]
```

## Harness

It assumes the checkout at `/home/user/reprobuild` and writes binaries and backups under `/tmp/mut` (create it first); change `REPO` for another checkout. Run inside the dev shell as
`python3 run.py <test sources, comma-separated> [<ids, comma-separated>] [<result.json>]`,
with the catalogue above saved beside it as `mutants.py`. It refuses to start
unless the unmutated tree is green.

```python
import hashlib, os, shutil, subprocess, sys, time, json
sys.path.insert(0, os.path.dirname(__file__))
from mutants import M
REPO = "/home/user/reprobuild"
tests = sys.argv[1].split(",")          # test sources
only = sys.argv[2].split(",") if len(sys.argv) > 2 and sys.argv[2] else None
out = []
def sha(p): return hashlib.sha256(open(p,"rb").read()).hexdigest()
def run_tests(tag):
    for t in tests:
        b = f"/tmp/mut/bin_{os.path.basename(t)[:-4]}"
        c = subprocess.run(["timeout","300","nim","c","--hints:off","--warnings:off",f"--out:{b}",t],cwd=REPO,capture_output=True,text=True)
        if c.returncode != 0:
            errs = [l for l in (c.stdout + c.stderr).splitlines() if "Error:" in l]
            return ("compile-error", f"{os.path.basename(t)}: " + (errs[-1] if errs else "unknown"))
        r = subprocess.run(["timeout","60",b],cwd=REPO,capture_output=True,text=True)
        if r.returncode != 0:
            fails = [l.strip() for l in r.stdout.splitlines() if "[FAILED]" in l]
            why = "timeout" if r.returncode == 124 else (", ".join(fails) or f"exit {r.returncode}")
            return ("killed", f"{os.path.basename(t)}: {why}")
    return ("survived", "")
st, why = run_tests("baseline")
assert st == "survived", f"baseline not green: {why}"
for mid, path, old, new in M:
    if only and mid not in only: continue
    fp = os.path.join(REPO, path)
    h0 = sha(fp); bak = f"/tmp/mut/{mid}.bak"; shutil.copy(fp, bak)
    src = open(fp).read()
    n = src.count(old)
    if n != 1:
        out.append((mid, "INVALID", f"old text occurs {n} times")); print(mid, "INVALID", n, flush=True); continue
    open(fp,"w").write(src.replace(old, new))
    t0 = time.time()
    try:
        st, why = run_tests(mid)
    finally:
        shutil.copy(bak, fp)
        assert sha(fp) == h0, f"{mid}: restore hash mismatch"
    out.append((mid, st, why)); print(mid, st, f"{time.time()-t0:.1f}s", why[:200], flush=True)
json.dump(out, open(sys.argv[3] if len(sys.argv) > 3 else "/tmp/mut/result.json","w"), indent=1)
k = sum(1 for o in out if o[1]=="killed"); s = sum(1 for o in out if o[1]=="survived"); ce = sum(1 for o in out if o[1]=="compile-error")
print(f"TOTAL {len(out)} killed {k} survived {s} compile-error {ce} invalid {len(out)-k-s-ce}")
```
