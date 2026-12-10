# Mutation register — `libs/repro_multihash`

**What is under test.** `libs/repro_multihash/src/repro_multihash.nim`: the
self-describing `<alg>:<digest>` integrity grammar (`formatMultihash`,
`parseMultihash`, `isWellFormedMultihash`, `registeredMultihashAlgs`), the
BLAKE3 own-file-hash (`blake3Hex`, `blake3Multihash`), the NAR-style
canonical tree serialization and hash (`narStyleTreeSerialization`,
`narStyleTreeMultihash`, `narTreeMagicV1`), the typed canonical tree
(`canonicalFrames`, `canonicalTreeSerialization`, `canonicalTreeMultihash`,
the frame suffixes), and the git object-id integrity
(`gitObjectFormatToAlg`, `gitObjectMultihash`). The promises measured are the
ones the module's own documentation states.

**Why the pass was needed.** The module had no tests of its own. The suites
that reached it did so through a consumer: the tree-digest case of
`repro_nimble_fetch` and the lock-identity case of `repro_lock`. Before this
change those killed 20 of 71 mutants. Most of the grammar, all of the
serialization layout, and all of the git mapping were unguarded.

**How to re-measure one leg.** From the repository root, in the dev shell:

```
cp libs/repro_multihash/src/repro_multihash.nim /tmp/leg.bak
sha256sum libs/repro_multihash/src/repro_multihash.nim        # record first
# apply the replacement below (python3 str.replace, exactly one occurrence)
nim c -d:ssl --out:/tmp/leg-bin <test source>
/tmp/leg-bin                                    # must FAIL where "after" says killed
cp /tmp/leg.bak libs/repro_multihash/src/repro_multihash.nim
sha256sum libs/repro_multihash/src/repro_multihash.nim        # must match the first hash
```

Restore **by file copy against a hash recorded first**, never by re-editing.

Binaries (each compiled alone, with `-d:ssl`):

| short name | test source |
|---|---|
| `GRAMMAR` | `libs/repro_multihash/tests/t_multihash_grammar_and_validation.nim` |
| `TREE` | `libs/repro_multihash/tests/t_multihash_blake3_and_tree_hash.nim` |
| `TYPED` | `libs/repro_multihash/tests/t_multihash_typed_tree_frames.nim` |
| `GIT` | `libs/repro_multihash/tests/t_multihash_git_object_ids.nim` |
| `M5` | `libs/repro_nimble_fetch/tests/test_npc_m5_tree_digest_covers_links_and_mode.nim` (existing) |
| `LID` | `libs/repro_lock/tests/t_lock_identity_two_names_one_content.nim` (existing) |

**Procedure.** One mutant at a time. Each binary is built and run in the order
of the table, and the first red binary is recorded as the killer. The
**before** pass ran `M5` and `LID` at `2075be954`, the `agents` tip when the
work began. The commit this change sits on, `721b015a1`, changes neither the
module nor those two tests. The **after**
pass ran all six at `aed600c8d`, the commit that adds the
last test file. A mutant that no binary compiles would be *unviable*. None
was. The expected digests in `TREE` and `TYPED` were computed with the
reference `b3sum` over bytes built from the documented layout, not with this
module. Kill rates are given over all mutants and over the non-equivalent
ones; the equivalents are listed with their reasons below. All legs were
measured on 2026-12-10, and after every leg the source was restored to the
recorded hash.

## Summary

| pass | commit | mutants | killed | survived | equivalent (of the survivors) | kill rate (all) | kill rate (non-equivalent) |
|---|---|---|---|---|---|---|---|
| before | `2075be954` | 71 | 20 | 51 | 6 | 28.2% | 30.8% |
| after | `aed600c8d` | 71 | 65 | 6 | 6 | 91.5% | 100.0% |

Every mutant that survived the before pass and is not equivalent is killed by
a new case. Per binary, run alone against the 51 before-survivors: `GRAMMAR`
kills 16, `TREE` 15, `TYPED` 20 (14 of them shared with `TREE` through the
common serialization), `GIT` 9 (one, M29, shared with `GRAMMAR`). No survivor
exposed a defect in the module.

## Equivalent mutants

* **M11** — `isHexDigest` is private and its only caller, `isWellFormedMultihash`, has already returned `false` when the digest would be empty (`idx >= s.high`), so the empty-string branch is unreachable.
* **M18** — With `idx == 0` the algorithm is the empty string, which is not a registered code, so the next check returns `false` anyway.
* **M19** — With `idx == s.high` the digest is the empty string, which `isHexDigest` refuses, so the result is `false` anyway.
* **M20** — M18 and M19 together; each half of the removed guard is caught by a later check (unregistered empty algorithm, empty digest).
* **M24** — No registered code contains `:`, and `:` is not a hex digit. With more than one colon, a first-colon split leaves a colon in the digest and a last-colon split leaves one in the algorithm, so both are refused. With exactly one colon the two splits agree.
* **M34** — `newStringOfCap` is only a capacity hint; the string's content is the same.

## Legs

### M01 — `formatMultihash`: drop the ':' separator

* **replace**
```
  alg & ":" & digest
```
* **with**
```
  alg & digest
```
* **before** killed by `M5` — [FAILED] a retargeted link or a flipped mode is another tree, and a lock refuses it
* **after** killed by `GRAMMAR` — [FAILED] formatMultihash renders the algorithm, a colon, then the digest; [FAILED] a parsed multihash renders back to the string it came from

### M02 — `formatMultihash`: swap alg and digest

* **replace**
```
  alg & ":" & digest
```
* **with**
```
  digest & ":" & alg
```
* **before** killed by `M5` — [FAILED] a retargeted link or a flipped mode is another tree, and a lock refuses it
* **after** killed by `GRAMMAR` — [FAILED] formatMultihash renders the algorithm, a colon, then the digest; [FAILED] a parsed multihash renders back to the string it came from

### M03 — ``$``: render digest:alg

* **replace**
```
  formatMultihash(m.alg, m.digest)
```
* **with**
```
  formatMultihash(m.digest, m.alg)
```
* **before** survived
* **after** killed by `GRAMMAR` — [FAILED] a parsed multihash renders back to the string it came from

### M04 — `parseMultihash`: boundary idx <= 0 -> idx < 0 (accept empty alg)

* **replace**
```
  if idx <= 0 or idx >= s.high:
    raise
```
* **with**
```
  if idx < 0 or idx >= s.high:
    raise
```
* **before** survived
* **after** killed by `GRAMMAR` — [FAILED] parseMultihash refuses a string without both halves

### M05 — `parseMultihash`: boundary idx >= s.high -> idx > s.high (accept empty digest)

* **replace**
```
  if idx <= 0 or idx >= s.high:
    raise
```
* **with**
```
  if idx <= 0 or idx > s.high:
    raise
```
* **before** survived
* **after** killed by `GRAMMAR` — [FAILED] parseMultihash refuses a string without both halves

### M06 — `parseMultihash`: never raise

* **replace**
```
  if idx <= 0 or idx >= s.high:
    raise
```
* **with**
```
  if false:
    raise
```
* **before** survived
* **after** killed by `GRAMMAR` — [FAILED] parseMultihash refuses a string without both halves

### M07 — `parseMultihash`: alg slice includes the separator

* **replace**
```
Multihash(alg: s[0 ..< idx], digest:
```
* **with**
```
Multihash(alg: s[0 .. idx], digest:
```
* **before** survived
* **after** killed by `GRAMMAR` — [FAILED] a parsed multihash renders back to the string it came from; [FAILED] parseMultihash splits at the separator into algorithm and digest; [FAILED] the leading token is the algorithm: the split is at the FIRST colon

### M08 — `parseMultihash`: digest slice includes the separator

* **replace**
```
digest: s[idx + 1 .. ^1])
```
* **with**
```
digest: s[idx .. ^1])
```
* **before** survived
* **after** killed by `GRAMMAR` — [FAILED] a parsed multihash renders back to the string it came from; [FAILED] parseMultihash splits at the separator into algorithm and digest; [FAILED] the leading token is the algorithm: the split is at the FIRST colon

### M09 — `parseMultihash`: split on the last ':' (rfind) instead of the first

* **replace**
```
  let idx = s.find(':')
  if idx <= 0 or idx >= s.high:
    raise
```
* **with**
```
  let idx = s.rfind(':')
  if idx <= 0 or idx >= s.high:
    raise
```
* **before** survived
* **after** killed by `GRAMMAR` — [FAILED] the leading token is the algorithm: the split is at the FIRST colon

### M10 — `parseMultihash`: swap alg and digest fields

* **replace**
```
Multihash(alg: s[0 ..< idx], digest: s[idx + 1 .. ^1])
```
* **with**
```
Multihash(digest: s[0 ..< idx], alg: s[idx + 1 .. ^1])
```
* **before** survived
* **after** killed by `GRAMMAR` — [FAILED] a parsed multihash renders back to the string it came from; [FAILED] parseMultihash splits at the separator into algorithm and digest; [FAILED] the leading token is the algorithm: the split is at the FIRST colon

### M11 — `isHexDigest`: empty digest counts as hex

* **replace**
```
  if s.len == 0: return false
```
* **with**
```
  if s.len == 0: return true
```
* **before** survived
* **after** survived
* **disposition** **equivalent.** `isHexDigest` is private and its only caller, `isWellFormedMultihash`, has already returned `false` when the digest would be empty (`idx >= s.high`), so the empty-string branch is unreachable.

### M12 — `isHexDigest`: accept uppercase hex

* **replace**
```
if c notin {'0'..'9', 'a'..'f'}:
```
* **with**
```
if c notin {'0'..'9', 'a'..'f', 'A'..'F'}:
```
* **before** survived
* **after** killed by `GRAMMAR` — [FAILED] an uppercase digest is refused: the digest is LOWERCASE hex

### M13 — `isHexDigest`: accept any lowercase letter

* **replace**
```
if c notin {'0'..'9', 'a'..'f'}:
```
* **with**
```
if c notin {'0'..'9', 'a'..'z'}:
```
* **before** survived
* **after** killed by `GRAMMAR` — [FAILED] a digest holding a non-hex character is refused

### M14 — `isHexDigest`: boundary: 'f' not accepted

* **replace**
```
if c notin {'0'..'9', 'a'..'f'}:
```
* **with**
```
if c notin {'0'..'9', 'a'..'e'}:
```
* **before** killed by `M5` — [FAILED] a retargeted link or a flipped mode is another tree, and a lock refuses it
* **after** killed by `GRAMMAR` — [FAILED] every registered algorithm with a lowercase-hex digest is accepted; [FAILED] every lowercase hex digit is accepted on its own

### M15 — `isHexDigest`: boundary: '0' not accepted

* **replace**
```
if c notin {'0'..'9', 'a'..'f'}:
```
* **with**
```
if c notin {'1'..'9', 'a'..'f'}:
```
* **before** killed by `M5` — [FAILED] a retargeted link or a flipped mode is another tree, and a lock refuses it
* **after** killed by `GRAMMAR` — [FAILED] every registered algorithm with a lowercase-hex digest is accepted; [FAILED] every lowercase hex digit is accepted on its own

### M16 — `isHexDigest`: no character check (drop early return)

* **replace**
```
if c notin {'0'..'9', 'a'..'f'}:
      return false
```
* **with**
```
if c notin {'0'..'9', 'a'..'f'}:
      discard
```
* **before** survived
* **after** killed by `GRAMMAR` — [FAILED] an uppercase digest is refused: the digest is LOWERCASE hex; [FAILED] a digest holding a non-hex character is refused

### M17 — `isHexDigest`: return false after a clean scan

* **replace**
```
      return false
  true

```
* **with**
```
      return false
  false

```
* **before** killed by `M5` — [FAILED] a retargeted link or a flipped mode is another tree, and a lock refuses it
* **after** killed by `GRAMMAR` — [FAILED] every registered algorithm with a lowercase-hex digest is accepted; [FAILED] every lowercase hex digit is accepted on its own

### M18 — `isWellFormedMultihash`: boundary idx <= 0 -> idx < 0

* **replace**
```
  if idx <= 0 or idx >= s.high:
    return false
```
* **with**
```
  if idx < 0 or idx >= s.high:
    return false
```
* **before** survived
* **after** survived
* **disposition** **equivalent.** With `idx == 0` the algorithm is the empty string, which is not a registered code, so the next check returns `false` anyway.

### M19 — `isWellFormedMultihash`: boundary idx >= s.high -> idx > s.high

* **replace**
```
  if idx <= 0 or idx >= s.high:
    return false
```
* **with**
```
  if idx <= 0 or idx > s.high:
    return false
```
* **before** survived
* **after** survived
* **disposition** **equivalent.** With `idx == s.high` the digest is the empty string, which `isHexDigest` refuses, so the result is `false` anyway.

### M20 — `isWellFormedMultihash`: drop the separator guard

* **replace**
```
  if idx <= 0 or idx >= s.high:
    return false
```
* **with**
```
  if idx < 0:
    return false
```
* **before** survived
* **after** survived
* **disposition** **equivalent.** M18 and M19 together; each half of the removed guard is caught by a later check (unregistered empty algorithm, empty digest).

### M21 — `isWellFormedMultihash`: drop the registered-algorithm check

* **replace**
```
  if alg notin registeredMultihashAlgs:
    return false
```
* **with**
```
  if false:
    return false
```
* **before** survived
* **after** killed by `GRAMMAR` — [FAILED] an unregistered algorithm is refused, however well-formed the digest

### M22 — `isWellFormedMultihash`: negate the registered-algorithm check

* **replace**
```
  if alg notin registeredMultihashAlgs:
```
* **with**
```
  if alg in registeredMultihashAlgs:
```
* **before** killed by `M5` — [FAILED] a retargeted link or a flipped mode is another tree, and a lock refuses it
* **after** killed by `GRAMMAR` — [FAILED] every registered algorithm with a lowercase-hex digest is accepted; [FAILED] every lowercase hex digit is accepted on its own; [FAILED] an unregistered algorithm is refused, however well-formed the digest

### M23 — `isWellFormedMultihash`: skip the digest check

* **replace**
```
    return false
  isHexDigest(digest)
```
* **with**
```
    return false
  true
```
* **before** survived
* **after** killed by `GRAMMAR` — [FAILED] an uppercase digest is refused: the digest is LOWERCASE hex; [FAILED] a digest holding a non-hex character is refused

### M24 — `isWellFormedMultihash`: split on the last ':' (rfind)

* **replace**
```
  let idx = s.find(':')
  if idx <= 0 or idx >= s.high:
    return false
```
* **with**
```
  let idx = s.rfind(':')
  if idx <= 0 or idx >= s.high:
    return false
```
* **before** survived
* **after** survived
* **disposition** **equivalent.** No registered code contains `:`, and `:` is not a hex digit. With more than one colon, a first-colon split leaves a colon in the digest and a last-colon split leaves one in the algorithm, so both are refused. With exactly one colon the two splits agree.

### M25 — `isWellFormedMultihash`: check the whole string as the digest

* **replace**
```
  isHexDigest(digest)

```
* **with**
```
  isHexDigest(s)

```
* **before** killed by `M5` — [FAILED] a retargeted link or a flipped mode is another tree, and a lock refuses it
* **after** killed by `GRAMMAR` — [FAILED] every registered algorithm with a lowercase-hex digest is accepted; [FAILED] every lowercase hex digit is accepted on its own

### M26 — `registeredMultihashAlgs`: drop fnv1a64

* **replace**
```
"git-sha1", "git-sha256", "blake3", "fnv1a64"]
```
* **with**
```
"git-sha1", "git-sha256", "blake3"]
```
* **before** survived
* **after** killed by `GRAMMAR` — [FAILED] every registered algorithm with a lowercase-hex digest is accepted

### M27 — `registeredMultihashAlgs`: drop git-sha256

* **replace**
```
"git-sha1", "git-sha256", "blake3", "fnv1a64"]
```
* **with**
```
"git-sha1", "blake3", "fnv1a64"]
```
* **before** survived
* **after** killed by `GRAMMAR` — [FAILED] every registered algorithm with a lowercase-hex digest is accepted

### M28 — `registeredMultihashAlgs`: rename blake3 -> blake2

* **replace**
```
"git-sha1", "git-sha256", "blake3", "fnv1a64"]
```
* **with**
```
"git-sha1", "git-sha256", "blake2", "fnv1a64"]
```
* **before** killed by `M5` — [FAILED] a retargeted link or a flipped mode is another tree, and a lock refuses it
* **after** killed by `GRAMMAR` — [FAILED] every registered algorithm with a lowercase-hex digest is accepted; [FAILED] every lowercase hex digit is accepted on its own; [FAILED] an unregistered algorithm is refused, however well-formed the digest

### M29 — `registeredMultihashAlgs`: rename git-sha1 -> sha1

* **replace**
```
"git-sha1", "git-sha256", "blake3", "fnv1a64"]
```
* **with**
```
"sha1", "git-sha256", "blake3", "fnv1a64"]
```
* **before** survived
* **after** killed by `GRAMMAR` — [FAILED] every registered algorithm with a lowercase-hex digest is accepted; [FAILED] an unregistered algorithm is refused, however well-formed the digest

### M30 — `toHexLower`: uppercase digit table

* **replace**
```
const digits = "0123456789abcdef"
```
* **with**
```
const digits = "0123456789ABCDEF"
```
* **before** killed by `M5` — [FAILED] a retargeted link or a flipped mode is another tree, and a lock refuses it
* **after** killed by `TREE` — [FAILED] blake3Hex is the lowercase hex BLAKE3-256 digest (reference vectors); [FAILED] blake3Multihash tags the digest as blake3 and is well-formed; [FAILED] the tree digest of a fixed tree is stable

### M31 — `toHexLower`: high nibble shift 4 -> 3

* **replace**
```
digits[int(b shr 4) and 0xF]
```
* **with**
```
digits[int(b shr 3) and 0xF]
```
* **before** survived
* **after** killed by `TREE` — [FAILED] blake3Hex is the lowercase hex BLAKE3-256 digest (reference vectors); [FAILED] blake3Multihash tags the digest as blake3 and is well-formed; [FAILED] the tree digest of a fixed tree is stable

### M32 — `toHexLower`: low nibble mask 0xF -> 0x7

* **replace**
```
digits[int(b) and 0xF]
```
* **with**
```
digits[int(b) and 0x7]
```
* **before** survived
* **after** killed by `TREE` — [FAILED] blake3Hex is the lowercase hex BLAKE3-256 digest (reference vectors); [FAILED] blake3Multihash tags the digest as blake3 and is well-formed; [FAILED] the tree digest of a fixed tree is stable

### M33 — `toHexLower`: emit low nibble before high nibble

* **replace**
```
    result.add(digits[int(b shr 4) and 0xF])
    result.add(digits[int(b) and 0xF])
```
* **with**
```
    result.add(digits[int(b) and 0xF])
    result.add(digits[int(b shr 4) and 0xF])
```
* **before** survived
* **after** killed by `TREE` — [FAILED] blake3Hex is the lowercase hex BLAKE3-256 digest (reference vectors); [FAILED] blake3Multihash tags the digest as blake3 and is well-formed; [FAILED] the tree digest of a fixed tree is stable

### M34 — `toHexLower`: capacity hint 0

* **replace**
```
newStringOfCap(bytes.len * 2)
```
* **with**
```
newStringOfCap(0)
```
* **before** survived
* **after** survived
* **disposition** **equivalent.** `newStringOfCap` is only a capacity hint; the string's content is the same.

### M35 — `blake3Hex`: hash nothing instead of the payload

* **replace**
```
toHexLower(blake3.digest(@payload))
```
* **with**
```
toHexLower(blake3.digest(newSeq[byte]()))
```
* **before** killed by `M5` — [FAILED] a retargeted link or a flipped mode is another tree, and a lock refuses it; [FAILED] a tree of plain files hashes as the lock's plain tree hash did
* **after** killed by `TREE` — [FAILED] blake3Hex is the lowercase hex BLAKE3-256 digest (reference vectors); [FAILED] blake3Multihash tags the digest as blake3 and is well-formed; [FAILED] the tree digest of a fixed tree is stable; [FAILED] changing any file's content or any path changes the digest; …

### M36 — `blake3Multihash`: tag the digest with a wrong algorithm

* **replace**
```
formatMultihash("blake3", blake3Hex(payload))
```
* **with**
```
formatMultihash("blake3-256", blake3Hex(payload))
```
* **before** killed by `M5` — [FAILED] a retargeted link or a flipped mode is another tree, and a lock refuses it
* **after** killed by `TREE` — [FAILED] blake3Multihash tags the digest as blake3 and is well-formed; [FAILED] the tree digest of a fixed tree is stable

### M37 — `addLenPrefixed`: drop the length prefix

* **replace**
```
    buf.add(byte((n shr uint64(shift)) and 0xff'u64))
```
* **with**
```
    discard shift
```
* **before** survived
* **after** killed by `TREE` — [FAILED] the serialization is the documented layout, entries in path order; [FAILED] the tree digest of a fixed tree is stable; [FAILED] length framing: moving bytes between path and content is another tree

### M38 — `addLenPrefixed`: 4-byte length prefix

* **replace**
```
  let n = uint64(s.len)
  for shift in [0, 8, 16, 24, 32, 40, 48, 56]:
```
* **with**
```
  let n = uint64(s.len)
  for shift in [0, 8, 16, 24]:
```
* **before** survived
* **after** killed by `TREE` — [FAILED] the serialization is the documented layout, entries in path order; [FAILED] the tree digest of a fixed tree is stable

### M39 — `addLenPrefixed`: length byte mask 0xff -> 0x7f

* **replace**
```
    buf.add(byte((n shr uint64(shift)) and 0xff'u64))
```
* **with**
```
    buf.add(byte((n shr uint64(shift)) and 0x7f'u64))
```
* **before** survived
* **after** killed by `TREE` — [FAILED] the serialization is the documented layout, entries in path order; [FAILED] the tree digest of a fixed tree is stable

### M40 — `addLenPrefixed`: big-endian length

* **replace**
```
  let n = uint64(s.len)
  for shift in [0, 8, 16, 24, 32, 40, 48, 56]:
```
* **with**
```
  let n = uint64(s.len)
  for shift in [56, 48, 40, 32, 24, 16, 8, 0]:
```
* **before** survived
* **after** killed by `TREE` — [FAILED] the serialization is the documented layout, entries in path order; [FAILED] the tree digest of a fixed tree is stable

### M41 — `addLenPrefixed`: drop the payload bytes

* **replace**
```
  for ch in s:
    buf.add(byte(ch))
```
* **with**
```
  for ch in s:
    discard ch
```
* **before** killed by `LID` — [FAILED] the CONTROL: two genuinely different locks do NOT collapse
* **after** killed by `TREE` — [FAILED] the serialization is the documented layout, entries in path order; [FAILED] the tree digest of a fixed tree is stable; [FAILED] changing any file's content or any path changes the digest; [FAILED] length framing: moving bytes between path and content is another tree

### M42 — `narStyleTreeSerialization`: do not sort

* **replace**
```
  sorted.sort(proc(a, b: tuple[path, content: string]): int = cmp(a.path, b.path))
```
* **with**
```
  discard
```
* **before** survived
* **after** killed by `TREE` — [FAILED] the serialization is the documented layout, entries in path order; [FAILED] the tree digest of a fixed tree is stable; [FAILED] the digest does not depend on the order entries are given in

### M43 — `narStyleTreeSerialization`: sort descending

* **replace**
```
int = cmp(a.path, b.path))
```
* **with**
```
int = cmp(b.path, a.path))
```
* **before** survived
* **after** killed by `TREE` — [FAILED] the serialization is the documented layout, entries in path order; [FAILED] the tree digest of a fixed tree is stable

### M44 — `narStyleTreeSerialization`: sort by content

* **replace**
```
int = cmp(a.path, b.path))
```
* **with**
```
int = cmp(a.content, b.content))
```
* **before** survived
* **after** killed by `TREE` — [FAILED] the serialization is the documented layout, entries in path order

### M45 — `narStyleTreeSerialization`: omit the domain magic

* **replace**
```
  for ch in narTreeMagicV1:
    result.add(byte(ch))
```
* **with**
```
  discard
```
* **before** survived
* **after** killed by `TREE` — [FAILED] the serialization is the documented layout, entries in path order; [FAILED] an empty tree is the domain tag and a zero count; [FAILED] the tree digest of a fixed tree is stable; [FAILED] a tree digest never equals the raw BLAKE3 hash of the same bytes

### M46 — `narTreeMagicV1`: change the domain magic

* **replace**
```
narTreeMagicV1* = "reprobuild-nar-tree-v1"
```
* **with**
```
narTreeMagicV1* = "reprobuild-nar-tree-v2"
```
* **before** survived
* **after** killed by `TREE` — [FAILED] the serialization is the documented layout, entries in path order; [FAILED] an empty tree is the domain tag and a zero count; [FAILED] the tree digest of a fixed tree is stable

### M47 — `narStyleTreeSerialization`: omit the entry count

* **replace**
```
    result.add(byte((count shr uint64(shift)) and 0xff'u64))
```
* **with**
```
    discard shift
```
* **before** survived
* **after** killed by `TREE` — [FAILED] the serialization is the documented layout, entries in path order; [FAILED] an empty tree is the domain tag and a zero count; [FAILED] the tree digest of a fixed tree is stable

### M48 — `narStyleTreeSerialization`: entry count off by one

* **replace**
```
  let count = uint64(sorted.len)
```
* **with**
```
  let count = uint64(sorted.len + 1)
```
* **before** survived
* **after** killed by `TREE` — [FAILED] the serialization is the documented layout, entries in path order; [FAILED] an empty tree is the domain tag and a zero count; [FAILED] the tree digest of a fixed tree is stable

### M49 — `narStyleTreeSerialization`: omit each path

* **replace**
```
    addLenPrefixed(result, e.path)

```
* **with**
(nothing: the text is deleted)
* **before** killed by `M5` — [FAILED] a retargeted link or a flipped mode is another tree, and a lock refuses it; [FAILED] a tree of plain files hashes as the lock's plain tree hash did
* **after** killed by `TREE` — [FAILED] the serialization is the documented layout, entries in path order; [FAILED] the tree digest of a fixed tree is stable; [FAILED] changing any file's content or any path changes the digest

### M50 — `narStyleTreeSerialization`: omit each content

* **replace**
```
    addLenPrefixed(result, e.content)

```
* **with**
(nothing: the text is deleted)
* **before** killed by `M5` — [FAILED] a retargeted link or a flipped mode is another tree, and a lock refuses it
* **after** killed by `TREE` — [FAILED] the serialization is the documented layout, entries in path order; [FAILED] the tree digest of a fixed tree is stable; [FAILED] changing any file's content or any path changes the digest

### M51 — `narStyleTreeSerialization`: content before path

* **replace**
```
    addLenPrefixed(result, e.path)
    addLenPrefixed(result, e.content)
```
* **with**
```
    addLenPrefixed(result, e.content)
    addLenPrefixed(result, e.path)
```
* **before** survived
* **after** killed by `TREE` — [FAILED] the serialization is the documented layout, entries in path order; [FAILED] the tree digest of a fixed tree is stable

### M52 — `narStyleTreeSerialization`: only the first entry

* **replace**
```
  for e in sorted:

```
* **with**
```
  for e in sorted[0 ..< min(1, sorted.len)]:

```
* **before** killed by `M5` — [FAILED] a retargeted link or a flipped mode is another tree, and a lock refuses it
* **after** killed by `TREE` — [FAILED] the serialization is the documented layout, entries in path order; [FAILED] the tree digest of a fixed tree is stable; [FAILED] changing any file's content or any path changes the digest

### M53 — `narStyleTreeMultihash`: hash the empty tree

* **replace**
```
  blake3Multihash(narStyleTreeSerialization(entries))
```
* **with**
```
  blake3Multihash(narStyleTreeSerialization(@[]))
```
* **before** killed by `M5` — [FAILED] a tree of plain files hashes as the lock's plain tree hash did
* **after** killed by `TREE` — [FAILED] the tree digest of a fixed tree is stable; [FAILED] changing any file's content or any path changes the digest; [FAILED] length framing: moving bytes between path and content is another tree

### M54 — `canonicalFrames`: accept NUL in a path

* **replace**
```
    if '\0' in e.path:
```
* **with**
```
    if false:
```
* **before** survived
* **after** killed by `TYPED` — [FAILED] a path holding NUL is refused

### M55 — `canonicalFrames`: executable framed as regular

* **replace**
```
    of cekExecutable: e.path & ExecutableFrameSuffix
```
* **with**
```
    of cekExecutable: e.path
```
* **before** killed by `M5` — [FAILED] a retargeted link or a flipped mode is another tree, and a lock refuses it; [FAILED] a tree of plain files hashes as the lock's plain tree hash did
* **after** killed by `TYPED` — [FAILED] frames: a regular file is its path, an executable and a link are tagged; [FAILED] the digest of a fixed typed tree is stable; [FAILED] regular, executable and link with the same path and bytes are three trees

### M56 — `canonicalFrames`: symlink framed as regular

* **replace**
```
    of cekSymlink: e.path & SymlinkFrameSuffix
```
* **with**
```
    of cekSymlink: e.path
```
* **before** survived
* **after** killed by `TYPED` — [FAILED] frames: a regular file is its path, an executable and a link are tagged; [FAILED] the digest of a fixed typed tree is stable; [FAILED] regular, executable and link with the same path and bytes are three trees

### M57 — `canonicalFrames`: symlink framed as executable

* **replace**
```
    of cekSymlink: e.path & SymlinkFrameSuffix
```
* **with**
```
    of cekSymlink: e.path & ExecutableFrameSuffix
```
* **before** survived
* **after** killed by `TYPED` — [FAILED] frames: a regular file is its path, an executable and a link are tagged; [FAILED] the digest of a fixed typed tree is stable; [FAILED] regular, executable and link with the same path and bytes are three trees

### M58 — `canonicalFrames`: regular file gets a suffix

* **replace**
```
    of cekRegular: e.path

```
* **with**
```
    of cekRegular: e.path & "\0r"

```
* **before** killed by `M5` — [FAILED] a tree of plain files hashes as the lock's plain tree hash did
* **after** killed by `TYPED` — [FAILED] frames: a regular file is its path, an executable and a link are tagged; [FAILED] the digest of a fixed typed tree is stable; [FAILED] a tree of plain regular files hashes as the plain tree hash; [FAILED] file CONTENT may hold NUL: binary files hash like any other

### M59 — `canonicalFrames`: content dropped from the frame

* **replace**
```
    result.add((path: framed, content: e.content))
```
* **with**
```
    result.add((path: framed, content: ""))
```
* **before** killed by `M5` — [FAILED] a retargeted link or a flipped mode is another tree, and a lock refuses it; [FAILED] a tree of plain files hashes as the lock's plain tree hash did
* **after** killed by `TYPED` — [FAILED] frames: a regular file is its path, an executable and a link are tagged; [FAILED] the digest of a fixed typed tree is stable; [FAILED] a tree of plain regular files hashes as the plain tree hash; [FAILED] retargeting a link, or changing a file's bytes, changes the digest; …

### M60 — `ExecutableFrameSuffix`: suffix without NUL

* **replace**
```
ExecutableFrameSuffix* = "\0x"
```
* **with**
```
ExecutableFrameSuffix* = "x"
```
* **before** survived
* **after** killed by `TYPED` — [FAILED] frames: a regular file is its path, an executable and a link are tagged; [FAILED] the digest of a fixed typed tree is stable; [FAILED] an executable file never collides with a regular file named after its frame

### M61 — `SymlinkFrameSuffix`: same suffix as executable

* **replace**
```
SymlinkFrameSuffix* = "\0l"
```
* **with**
```
SymlinkFrameSuffix* = "\0x"
```
* **before** survived
* **after** killed by `TYPED` — [FAILED] frames: a regular file is its path, an executable and a link are tagged; [FAILED] the digest of a fixed typed tree is stable; [FAILED] regular, executable and link with the same path and bytes are three trees

### M62 — `canonicalFrames`: NUL check reads the content instead of the path

* **replace**
```
    if '\0' in e.path:
```
* **with**
```
    if '\0' in e.content:
```
* **before** survived
* **after** killed by `TYPED` — [FAILED] a path holding NUL is refused; [FAILED] file CONTENT may hold NUL: binary files hash like any other

### M63 — `canonicalTreeMultihash`: hash nothing

* **replace**
```
  blake3Multihash(canonicalTreeSerialization(entries))
```
* **with**
```
  blake3Multihash(canonicalTreeSerialization(@[]))
```
* **before** killed by `M5` — [FAILED] a retargeted link or a flipped mode is another tree, and a lock refuses it; [FAILED] a tree of plain files hashes as the lock's plain tree hash did
* **after** killed by `TYPED` — [FAILED] the digest of a fixed typed tree is stable; [FAILED] a tree of plain regular files hashes as the plain tree hash; [FAILED] regular, executable and link with the same path and bytes are three trees; …

### M64 — `gitObjectFormatToAlg`: no strip of the object format

* **replace**
```
if objectFormat.strip().toLowerAscii() == "sha256"
```
* **with**
```
if objectFormat.toLowerAscii() == "sha256"
```
* **before** survived
* **after** killed by `GIT` — [FAILED] git's raw output is accepted: surrounding whitespace and case; [FAILED] an object id is re-tagged with the repository's algorithm

### M65 — `gitObjectFormatToAlg`: case-sensitive object format

* **replace**
```
if objectFormat.strip().toLowerAscii() == "sha256"
```
* **with**
```
if objectFormat.strip() == "sha256"
```
* **before** survived
* **after** killed by `GIT` — [FAILED] git's raw output is accepted: surrounding whitespace and case

### M66 — `gitObjectFormatToAlg`: sha256 maps to git-sha1

* **replace**
```
== "sha256": "git-sha256"
```
* **with**
```
== "sha256": "git-sha1"
```
* **before** survived
* **after** killed by `GIT` — [FAILED] sha256 repositories map to git-sha256; [FAILED] git's raw output is accepted: surrounding whitespace and case; [FAILED] an object id is re-tagged with the repository's algorithm

### M67 — `gitObjectFormatToAlg`: default maps to git-sha256

* **replace**
```
  else: "git-sha1"
```
* **with**
```
  else: "git-sha256"
```
* **before** survived
* **after** killed by `GIT` — [FAILED] sha1, and anything that is not sha256, map to git's default git-sha1; [FAILED] git's raw output is accepted: surrounding whitespace and case; [FAILED] an object id is re-tagged with the repository's algorithm; [FAILED] the object id is normalized: trailing newline stripped, lowercased

### M68 — `gitObjectFormatToAlg`: negated comparison

* **replace**
```
objectFormat.strip().toLowerAscii() == "sha256"
```
* **with**
```
objectFormat.strip().toLowerAscii() != "sha256"
```
* **before** survived
* **after** killed by `GIT` — [FAILED] sha256 repositories map to git-sha256; [FAILED] sha1, and anything that is not sha256, map to git's default git-sha1; [FAILED] git's raw output is accepted: surrounding whitespace and case; [FAILED] an object id is re-tagged with the repository's algorithm; …

### M69 — `gitObjectMultihash`: object id not stripped

* **replace**
```
objectId.strip().toLowerAscii())
```
* **with**
```
objectId.toLowerAscii())
```
* **before** survived
* **after** killed by `GIT` — [FAILED] the object id is normalized: trailing newline stripped, lowercased

### M70 — `gitObjectMultihash`: object id not lower-cased

* **replace**
```
objectId.strip().toLowerAscii())
```
* **with**
```
objectId.strip())
```
* **before** survived
* **after** killed by `GIT` — [FAILED] the object id is normalized: trailing newline stripped, lowercased

### M71 — `gitObjectMultihash`: object id dropped

* **replace**
```
formatMultihash(gitObjectFormatToAlg(objectFormat), objectId.strip().toLowerAscii())
```
* **with**
```
formatMultihash(gitObjectFormatToAlg(objectFormat), "")
```
* **before** survived
* **after** killed by `GIT` — [FAILED] an object id is re-tagged with the repository's algorithm; [FAILED] the object id is normalized: trailing newline stripped, lowercased
