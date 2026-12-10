# Mutation register — `libs/repro_local_store`, 2026-12-10

**What is under test.** The module's own test suite (`libs/repro_local_store/tests/`), measured by hand-applied one-line mutants of the module's source: a negated condition, a shifted boundary, swapped operands, a dropped call or early return, a changed constant. Every mutant targets a behaviour a doc comment in the module states.

**Result.** Before: 59 mutants, **28 killed**, 31 survived, 0 did not compile (47%). After the tests added with this register: **58 killed**, 1 survived, of which 1 is an unspecified boundary the docs leave open (98%; 100% of the mutants that change a documented behaviour).

Measured at base `2075be954a` (the before pass) and with the tests of `4cec26a197` over that base's sources (the after pass, which re-ran every survivor: a mutant the old suite killed is killed by the new one too, since no existing case was changed or removed). Unmutated, the module's binaries pass at both.

## How to re-measure one mutant

From the repository root, inside the dev shell. The target is restored by COPY against a hash recorded first, never by re-editing:

```
cp <target> /tmp/leg.bak && sha256sum <target>          # record first
# apply the replacement below (python3 str.replace, count must be 1)
nim c --nimcache:/tmp/nc-<bin> --out:/tmp/<bin> <bin source>
/tmp/<bin>                                              # the named case must FAIL
cp /tmp/leg.bak <target> && sha256sum <target>          # must match the first hash
```

Binaries:

| short name | source | note |
|---|---|---|
| `agg` | a generated module that `import`s every file of `libs/repro_local_store/tests/` except the five below | one binary, so a mutant costs one compile |
| `nsr` | `tests/t_nix_store_resolver.nim` | run with every case name except *a prefetch answers the later questions without asking again* (see the toolchain note) |
| `durable` | `tests/t_store_publish_is_durable_and_recover_verifies_prefix_contents.nim` | re-executes itself, so it cannot share a binary |
| `wseq` | `tests/t_write_sequence_never_falls_behind_a_surviving_record.nim` | re-executes itself |
| `macos-id` | `tests/t_macos_host_system_identity_reader.nim` | re-executes itself |
| `macos-reads` | `tests/t_macos_system_reads_bound_by_os_build_identity.nim` | re-executes itself |

A mutant rebuilds and runs only the binaries whose compile includes the mutated module. It is **killed** when any case fails or a binary exits non-zero.

**Two facts about the host the passes ran on**, stated so a re-measurement elsewhere is not surprised:

* The three Linux durability cases of `t_store_publish_is_durable_and_recover_verifies_prefix_contents` parse `strace -f -o` output assuming a pid of at least five digits: below 10000, strace pads the pid column with a second space and the parsed syscall name carries it, so no `rename` is found. A fresh container hands out four-digit pids. The passes set `/proc/sys/kernel/ns_last_pid` to 10000 before each binary; the test itself is unchanged.
* *a prefetch answers the later questions without asking again* (`t_nix_store_resolver`) crashes with SIGSEGV at base under the Nim compiler these passes used: the prefetch closure's captured `NixStoreIdentities` reference is nil (a read at offset 0x38 inside `withLock`). `flake.nix` records that the pinned Nim fork carries the fix for a closure environment moved while still live (upstream #26256), which the compiler used here predates. The case was excluded from both passes, so a mutant is never counted as killed by that crash.

## Survivors and what kills them now

| mutant | target | before | after | killed by (new case) |
|---|---|---|---|---|
| S01 | `repro_local_store/store.nim:291` | survived | killed | an empty explicit root falls back to the environment |
| S03 | `repro_local_store/store.nim:573` | survived | killed | an index whose structure quick_check rejects raises EStoreIndexCorrupt |
| S04 | `repro_local_store/store.nim:657` | survived | survived | unspecified boundary |
| S08 | `repro_local_store/store.nim:1838` | survived | killed | of two indexed prefixes on a path, the deepest owns it |
| S12 | `repro_local_store/store.nim:3104` | survived | killed | a TTL elapses at exactly created_at + ttl, not a second later |
| S13 | `repro_local_store/store.nim:3407` | survived | killed | a single referrer makes a named collection refuse, naming it |
| S14 | `repro_local_store/store.nim:3545` | survived | killed | one gc run collects a referrer and then what only it referenced |
| M01 | `repro_local_store.nim:3403` | survived | killed | a host-bound entry made here is served to a host-bound use |
| M02 | `repro_local_store.nim:3382` | survived | killed | the use takes the stricter of the entry's class and the reader's |
| M04 | `repro_local_store.nim:3844` | survived | killed | a record missing one of the action's declared outputs is refused |
| M05 | `repro_local_store.nim:3958` | survived | killed | the same size and the old modification time still mismatch |
| M06 | `repro_local_store.nim:3911` | survived | killed | a container is checked for existence only; an ordinary directory by its tree |
| M07 | `repro_local_store.nim:4109` | survived | killed | a relative output is written below the output root, not the process cwd |
| M09 | `repro_local_store.nim:5856` | survived | killed | unset at record time, empty now, is a change |
| M10 | `repro_local_store.nim:4488` | survived | killed | the first unknown version is newer, and reports its version |
| M12 | `repro_local_store.nim:3747` | survived | killed | a symlink below recipe-compiles makes the directory no record's to delete |
| M13 | `repro_local_store.nim:2044` | survived | killed | with and without a trailing slash |
| P01 | `repro_local_store/realization_hash.nim:44` | survived | killed | changing any one input changes the id |
| P02 | `repro_local_store/receipt_codec.nim:158` | survived | killed | the sibling table's fill order and capacity do not change the bytes |
| P03 | `repro_local_store/input_identity.nim:239` | survived | killed | the unresolved reason is part of the read's identity |
| P05 | `repro_local_store/portable_fingerprint.nim:1094` | survived | killed | a directory that cannot be listed has no membership, not an empty one |
| P07 | `repro_local_store/portable_fingerprint.nim:317` | survived | killed | a root matches only at a path-component boundary |
| P10 | `repro_local_store/portable_memo.nim:582` | survived | killed | an output with the record's bytes but another executable bit is not the record's |
| P13 | `repro_local_store/key_explanation.nim:675` | survived | killed | the same key is not substitutable when either side is ineligible |
| P14 | `repro_local_store/key_explanation.nim:560` | survived | killed | the same static fields in another order are a change of order |
| X00 | `repro_local_store/content_table.nim:179` | survived | killed | a modification time within the window before the hash started is not trusted |
| X01 | `repro_local_store/content_table.nim:192` | survived | killed | a change time within the window before the hash started is not trusted |
| X03 | `repro_local_store/budget_gc.nim:286` | survived | killed | a referenced prefix is a candidate only once its last referrer has gone |
| X06 | `repro_local_store/prefix_paths.nim:84` | survived | killed | the output named out uses the plain package directory |
| X11 | `repro_local_store/store_copy.nim:254` | survived | killed | the same closure in any order lands under the same root |
| X13 | `repro_local_store/store_bundle.nim:1464` | survived | killed | the same version from another source revision is refused |

## Prefix store (`store.nim`)

### S01 — resolveStoreRoot: an empty explicit override falls back to REPRO_STORE_ROOT / default

* **target** `libs/repro_local_store/src/repro_local_store/store.nim` (line 291 at base)
* **replace**

```nim
  if explicit.len > 0:
    return explicit
```

* **with**

```nim
  if explicit.len >= 0:
    return explicit
```

* **binaries** `agg`, `durable`, `wseq`
* **before** survived
* **after** killed by *an empty explicit root falls back to the environment* (and 1 more case(s))

### S02 — storeTreeDigest leaves the prefix's own .repro-receipt out of the tree digest

* **target** `libs/repro_local_store/src/repro_local_store/store.nim` (line 324 at base)
* **replace** `if e.rel != ReceiptFileName: entries.add(e)`
* **with** `if true: entries.add(e)`
* **binaries** `agg`, `durable`, `wseq`
* **before** killed by *a 16-hex name an older build gave to another id is left to that id*

### S03 — openStore: an index failing quick_check raises EStoreIndexCorrupt

* **target** `libs/repro_local_store/src/repro_local_store/store.nim` (line 573 at base)
* **replace**

```nim
      let check = result.db.quickCheck()
      if check.len > 0 and check != "ok":
```

* **with**

```nim
      let check = result.db.quickCheck()
      if check.len < 0 and check != "ok":
```

* **binaries** `agg`, `durable`, `wseq`
* **before** survived
* **after** killed by *an index whose structure quick_check rejects raises EStoreIndexCorrupt*

### S04 — touchPrefix: a record exactly LastUseResolutionSeconds old is stale and moves

* **target** `libs/repro_local_store/src/repro_local_store/store.nim` (line 657 at base)
* **replace** `stale = q.columnInt(0) <= t - LastUseResolutionSeconds`
* **with** `stale = q.columnInt(0) < t - LastUseResolutionSeconds`
* **binaries** `agg`, `durable`, `wseq`
* **before** survived
* **after** survived: unspecified boundary: `touchPrefix` documents a move when the record is "older than" `LastUseResolutionSeconds`, and the constant promises "at most once per object per this interval"; both the shipped `<=` and the mutant's `<` keep both promises at an age of exactly one interval. Not pinned by a test.

### S05 — recover re-inserts an intact unindexed prefix with its verified tree digest recorded

* **target** `libs/repro_local_store/src/repro_local_store/store.nim` (line 3772 at base)
* **replace** `if s.insertPrefixOrIgnore(prow) and content == rcIntact:`
* **with** `if s.insertPrefixOrIgnore(prow) and content == rcDamaged:`
* **binaries** `agg`, `durable`, `wseq`
* **before** killed by *an unindexed prefix whose file lost its data is not re-inserted*

### S06 — readCasBlob: bytes whose digest does not match raise ECasDigestMismatch

* **target** `libs/repro_local_store/src/repro_local_store/store.nim` (line 1753 at base)
* **replace**

```nim
      " (bytes hash to " & hexOf(actual) & ")")
    raise e
```

* **with**

```nim
      " (bytes hash to " & hexOf(actual) & ")")
    discard e
```

* **binaries** `agg`, `durable`, `wseq`
* **before** killed by *a squatted digest path is replaced by the next write and reads back*

### S07 — storeCasBlobWithStatus: a squatted CAS entry is replaced and reported as repaired

* **target** `libs/repro_local_store/src/repro_local_store/store.nim` (line 1268 at base)
* **replace**

```nim
  writeFile(extendedPath(stagePath), textOf(payload))
  if existing == ceMismatch:
```

* **with**

```nim
  writeFile(extendedPath(stagePath), textOf(payload))
  if existing == ceMatches:
```

* **binaries** `agg`, `durable`, `wseq`
* **before** killed by *a squatted digest path is replaced by the next write and reads back*

### S08 — prefixOwningPath: the owner is the deepest indexed prefix

* **target** `libs/repro_local_store/src/repro_local_store/store.nim` (line 1838 at base)
* **replace** `for n in countdown(parts.len, 1):`
* **with** `for n in countup(1, parts.len):`
* **binaries** `agg`, `durable`, `wseq`
* **before** survived
* **after** killed by *of two indexed prefixes on a path, the deepest owns it*

### S09 — insertPrefixOrIgnore returns false when the row was already present

* **target** `libs/repro_local_store/src/repro_local_store/store.nim` (line 1860 at base)
* **replace**

```nim
  discard stmt.step()
  s.db.changes() > 0
```

* **with**

```nim
  discard stmt.step()
  s.db.changes() >= 0
```

* **binaries** `agg`, `durable`, `wseq`
* **before** killed by *a 16-hex name an older build gave to another id is left to that id*

### S10 — verifyRealizedPrefix: a symlink planted at the prefix path is pvMismatch

* **target** `libs/repro_local_store/src/repro_local_store/store.nim` (line 2540 at base)
* **replace** `if rootKind != pcDir:`
* **with** `if rootKind == pcFile:`
* **binaries** `agg`, `durable`, `wseq`
* **before** killed by *a prefix path redirected by a symlink is replaced by a real directory*

### S11 — realizePrefix never adopts a planted directory with no index row

* **target** `libs/repro_local_store/src/repro_local_store/store.nim` (line 2773 at base)
* **replace**

```nim
    if check.outcome in {pvVerified, pvCached, pvRecordedFirst,
                         pvUnrecorded}:
      if dirExists(extendedPath(stage)):
```

* **with**

```nim
    if check.outcome in {pvVerified, pvCached, pvRecordedFirst,
                         pvUnrecorded, pvUnindexed}:
      if dirExists(extendedPath(stage)):
```

* **binaries** `agg`, `durable`, `wseq`
* **before** killed by *a planted directory with a forged receipt is displaced, not adopted*

### S12 — expireRoots: a root expires when created_at + ttl_seconds <= now

* **target** `libs/repro_local_store/src/repro_local_store/store.nim` (line 3104 at base)
* **replace** `"WHERE ttl_seconds IS NOT NULL AND created_at + ttl_seconds <= ? "`
* **with** `"WHERE ttl_seconds IS NOT NULL AND created_at + ttl_seconds < ? "`
* **binaries** `agg`, `durable`, `wseq`
* **before** survived
* **after** killed by *a TTL elapses at exactly created_at + ttl, not a second later*

### S13 — gcPrefix refuses when a single indexed prefix references the target

* **target** `libs/repro_local_store/src/repro_local_store/store.nim` (line 3407 at base)
* **replace** `if holders.len > 0 or referrers.len > 0:`
* **with** `if holders.len > 0 or referrers.len > 1:`
* **binaries** `agg`, `durable`, `wseq`
* **before** survived
* **after** killed by *a single referrer makes a named collection refuse, naming it*

### S14 — gc re-reads the dead set so a target freed by collecting its referrer is collected in the same run

* **target** `libs/repro_local_store/src/repro_local_store/store.nim` (line 3545 at base)
* **replace**

```nim
      if s.collectUnreachable(row, result):
        progressed = true
```

* **with**

```nim
      if s.collectUnreachable(row, result):
        discard
```

* **binaries** `agg`, `durable`, `wseq`
* **before** survived
* **after** killed by *one gc run collects a referrer and then what only it referenced*

## Action cache and outputs (`repro_local_store.nim`)

### M01 — servableOnThisHost: a host-bound/volatile use is served only an entry recording THIS host's fingerprint

* **target** `libs/repro_local_store/src/repro_local_store.nim` (line 3403 at base)
* **replace** `record.determinism.hostFingerprint == hostFingerprint()`
* **with** `record.determinism.hostFingerprint != hostFingerprint()`
* **binaries** `agg`, `wseq`
* **before** survived
* **after** killed by *a host-bound entry made here is served to a host-bound use* (and 2 more case(s))

### M02 — hostBoundUse: class of a use is the STRICTER of the recorded class and the using edge's class

* **target** `libs/repro_local_store/src/repro_local_store.nim` (line 3382 at base)
* **replace** `strictest(recorded, usingClass)`
* **with** `recorded`
* **binaries** `agg`, `wseq`
* **before** survived
* **after** killed by *the use takes the stricter of the entry's class and the reader's* (and 2 more case(s))

### M03 — decodeInputAccesses: a sidecar naming a different record decodes to none

* **target** `libs/repro_local_store/src/repro_local_store.nim` (line 3299 at base)
* **replace**

```nim
    if readString(raw, pos) != strongHex:
      return none(InputAccesses)
```

* **with**

```nim
    if readString(raw, pos) != strongHex:
      discard
```

* **binaries** `agg`, `wseq`
* **before** killed by *a sidecar for another record, version or shape is refused*

### M04 — recordOutputsNotOwnedBy: a record missing one of the action's declared outputs is not served

* **target** `libs/repro_local_store/src/repro_local_store.nim` (line 3844 at base)
* **replace** `if key notin recorded:`
* **with** `if key notin owned:`
* **binaries** `agg`, `wseq`
* **before** survived
* **after** killed by *a record missing one of the action's declared outputs is refused*

### M05 — outputStateMismatch: an output whose change time moved fails closed

* **target** `libs/repro_local_store/src/repro_local_store.nim` (line 3958 at base)
* **replace** `if liveCtime != 0'u64 and liveCtime != output.changeTimeNs:`
* **with** `if liveCtime != 0'u64 and liveCtime < output.changeTimeNs:`
* **binaries** `agg`, `wseq`
* **before** survived
* **after** killed by *the same size and the old modification time still mismatch*

### M06 — outputStateMismatch: only container directory outputs skip the tree digest

* **target** `libs/repro_local_store/src/repro_local_store.nim` (line 3911 at base)
* **replace** `ownedOutputKey(outputRoot, output.path) in containers:`
* **with** `ownedOutputKey(outputRoot, output.path) notin containers:`
* **binaries** `agg`, `wseq`
* **before** survived
* **after** killed by *a container is checked for existence only; an ordinary directory by its tree*

### M07 — restoreOutputs: relative outputs are materialized against outputRoot

* **target** `libs/repro_local_store/src/repro_local_store.nim` (line 4109 at base)
* **replace** `let destination = materialPath(outputRoot, output.path)`
* **with** `let destination = materialPath("", output.path)`
* **binaries** `agg`, `wseq`
* **before** survived
* **after** killed by *a relative output is written below the output root, not the process cwd*

### M08 — computeStrongFingerprint: env section appended only when there is one

* **target** `libs/repro_local_store/src/repro_local_store.nim` (line 4182 at base)
* **replace** `if envInputs.len > 0:`
* **with** `if envInputs.len >= 0:`
* **binaries** `agg`, `wseq`
* **before** killed by *the STRONG fingerprint did not move*

### M09 — envInputChanged: unset vs set-to-empty are different states

* **target** `libs/repro_local_store/src/repro_local_store.nim` (line 5856 at base)
* **replace** `if current.present != env.present or current.value != env.value:`
* **with** `if current.value != env.value:`
* **binaries** `agg`, `wseq`
* **before** survived
* **after** killed by *unset at record time, empty now, is a change* (and 1 more case(s))

### M10 — actionRecordIsNewerFormat: a version at or above firstUnknown is a newer-writer frame

* **target** `libs/repro_local_store/src/repro_local_store.nim` (line 4488 at base)
* **replace** `(version >= firstUnknownActionRecordVersion(), version)`
* **with** `(version > firstUnknownActionRecordVersion(), version)`
* **binaries** `agg`, `wseq`
* **before** survived
* **after** killed by *the first unknown version is newer, and reports its version*

### M11 — runRetentionGc size pass evicts oldest-mtime-first

* **target** `libs/repro_local_store/src/repro_local_store.nim` (line 7854 at base)
* **replace** `result = cmp(a.mtimeUnix, b.mtimeUnix)`
* **with** `result = cmp(b.mtimeUnix, a.mtimeUnix)`
* **binaries** `agg`, `wseq`
* **before** killed by *the size pass never runs while an expired entry is still on disk*

### M12 — ownedComputationDir: a symlink under recipe-compiles makes the dir not owned

* **target** `libs/repro_local_store/src/repro_local_store.nim` (line 3747 at base)
* **replace**

```nim
    if symlinkExists(extendedPath(walk)):
      return ""
```

* **with**

```nim
    if symlinkExists(extendedPath(walk)):
      discard
```

* **binaries** `agg`, `wseq`
* **before** survived
* **after** killed by *a symlink below recipe-compiles makes the directory no record's to delete*

### M13 — isImmutablePackageStoreRoot: '/nix/store/' with trailing slash is the exempt root

* **target** `libs/repro_local_store/src/repro_local_store.nim` (line 2044 at base)
* **replace** `trailing = true, chars = {'/'})`
* **with** `trailing = false, chars = {'/'})`
* **binaries** `agg`, `wseq`
* **before** survived
* **after** killed by *with and without a trailing slash*

### M14 — readBlob: bytes whose digest does not match the ref raise CacheIntegrityError

* **target** `libs/repro_local_store/src/repro_local_store.nim` (line 2840 at base)
* **replace** `let actual = casDigest(result)`
* **with** `let actual = blob.digest`
* **binaries** `agg`, `wseq`
* **before** killed by *a lost or corrupt blob makes the output unknown*

## Portable identities, receipts and key explanations

### P01 — computeRealizationHash covers provenanceChecksum

* **target** `libs/repro_local_store/src/repro_local_store/realization_hash.nim` (line 44 at base)
* **replace** `buf.writeString(provenanceChecksum)`
* **with** `discard provenanceChecksum`
* **binaries** `agg`, `durable`
* **before** survived
* **after** killed by *changing any one input changes the id*

### P02 — encodeReceipt writes sibling outputPrefixes in sorted key order

* **target** `libs/repro_local_store/src/repro_local_store/receipt_codec.nim` (line 158 at base)
* **replace** `siblingKeys.sort()`
* **with** `discard siblingKeys`
* **binaries** `agg`, `durable`
* **before** survived
* **after** killed by *the sibling table's fill order and capacity do not change the bytes*

### P03 — an unresolved link read carries its unresolvedReason

* **target** `libs/repro_local_store/src/repro_local_store/input_identity.nim` (line 239 at base)
* **replace** `result.add(IdUnresolvedPrefix & facts.unresolvedReason)`
* **with** `result.add(IdUnresolvedPrefix & "absent")`
* **binaries** `agg`, `durable`, `wseq`
* **before** survived
* **after** killed by *the unresolved reason is part of the read's identity*

### P04 — treeDigestOf tags an executable file apart from a plain one

* **target** `libs/repro_local_store/src/repro_local_store/portable_fingerprint.nim` (line 1949 at base)
* **replace** `(if entry.executable: "x" else: "f")`
* **with** `(if entry.executable: "f" else: "f")`
* **binaries** `agg`, `macos-reads`, `durable`, `wseq`
* **before** killed by *an exec-bit-only difference yields a distinct output prefix*

### P05 — membershipHex returns "" for a directory that cannot be listed

* **target** `libs/repro_local_store/src/repro_local_store/portable_fingerprint.nim` (line 1094 at base)
* **replace**

```nim
if not ok:
    return ""
```

* **with**

```nim
if not ok:
    discard ""
```

* **binaries** `agg`, `macos-reads`, `durable`, `wseq`
* **before** survived
* **after** killed by *a directory that cannot be listed has no membership, not an empty one*

### P06 — portableStrongFingerprint frames each input with its role

* **target** `libs/repro_local_store/src/repro_local_store/portable_fingerprint.nim` (line 1408 at base)
* **replace** `payload.add(frame($input.role))`
* **with** `discard frame($input.role)`
* **binaries** `agg`, `macos-reads`, `durable`, `wseq`
* **before** killed by *separation: declared inputs stay apart from observed inputs*

### P07 — toLogicalPath matches a root only at a component boundary

* **target** `libs/repro_local_store/src/repro_local_store/portable_fingerprint.nim` (line 317 at base)
* **replace** `if target == base or target.startsWith(base & "/"):`
* **with** `if target == base or target.startsWith(base):`
* **binaries** `agg`, `macos-reads`, `durable`, `wseq`
* **before** survived
* **after** killed by *a root matches only at a path-component boundary*

### P08 — memoPublished is true only for this content of the record

* **target** `libs/repro_local_store/src/repro_local_store/portable_memo.nim` (line 674 at base)
* **replace** `if held.len != 2 or held[1] != memoContentHex(record):`
* **with** `if held.len != 2:`
* **binaries** `agg`
* **before** killed by *a record is published again when its content changes under one key*

### P09 — lookupMemo never returns a record whose inputs do not compute its strong key

* **target** `libs/repro_local_store/src/repro_local_store/portable_memo.nim` (line 728 at base)
* **replace** `recordConsistencyReason(record.get()).len == 0 and`
* **with** `true and`
* **binaries** `agg`
* **before** killed by *tamper: every new field is in the signed bytes; altered identities are inconsistent*

### P10 — outputsOnDiskReason refuses a file output whose exec bit differs

* **target** `libs/repro_local_store/src/repro_local_store/portable_memo.nim` (line 582 at base)
* **replace** `if not output.directory and executableBit(p) != output.executable:`
* **with** `if false and not output.directory and executableBit(p) != output.executable:`
* **binaries** `agg`
* **before** survived
* **after** killed by *an output with the record's bytes but another executable bit is not the record's*

### P11 — restorePortableOutputs removes an altered blob

* **target** `libs/repro_local_store/src/repro_local_store/portable_output_store.nim` (line 214 at base)
* **replace** `removeQuietly(blob)`
* **with** `discard blob`
* **binaries** `agg`, `wseq`
* **before** killed by *an altered blob is refused, removed, and the destination is left as it was*

### P12 — a directory-output manifest entry with '..' is refused

* **target** `libs/repro_local_store/src/repro_local_store/portable_output_store.nim` (line 239 at base)
* **replace** `part == ".."`
* **with** `part == "..."`
* **binaries** `agg`, `wseq`
* **before** killed by *a directory manifest that would write outside its tree writes nothing*

### P13 — explainKeyDifference substitutable only when both actions are eligible

* **target** `libs/repro_local_store/src/repro_local_store/key_explanation.nim` (line 675 at base)
* **replace**

```nim
a.eligible and
    b.eligible
```

* **with**

```nim
a.eligible and
    a.eligible
```

* **binaries** `agg`
* **before** survived
* **after** killed by *the same key is not substitutable when either side is ineligible*

### P14 — different weak keys with equal declared inputs explained as order cause

* **target** `libs/repro_local_store/src/repro_local_store/key_explanation.nim` (line 560 at base)
* **replace** `if causes.len == 0 and a.description.declaredInputs ==`
* **with** `if causes.len == 0 and a.description.declaredInputs !=`
* **binaries** `agg`
* **before** survived
* **after** killed by *the same static fields in another order are a change of order*

## Smaller modules

### X00 — lookupContentHash refuses a memo whose mtime is within the racy window of the hash start

* **target** `libs/repro_local_store/src/repro_local_store/content_table.nim` (line 179 at base)
* **replace** `v.mtimeUnixNs >= hashStartedNs - RacyWindowNs`
* **with** `v.mtimeUnixNs >= hashStartedNs + RacyWindowNs`
* **binaries** `agg`, `wseq`
* **before** survived
* **after** killed by *a modification time within the window before the hash started is not trusted*

### X01 — lookupContentHash refuses a memo whose change-time version is within the racy window

* **target** `libs/repro_local_store/src/repro_local_store/content_table.nim` (line 192 at base)
* **replace**

```nim
      if int64(v.version) <= 0 or
          int64(v.version) >= hashStartedNs - RacyWindowNs:
        return ""
```

* **with**

```nim
      if false:
        return ""
```

* **binaries** `agg`, `wseq`
* **before** survived
* **after** killed by *a change time within the window before the hash started is not trusted*

### X02 — evictToSoftCap never evicts pinned blobs

* **target** `libs/repro_local_store/src/repro_local_store/lru_eviction.nim` (line 214 at base)
* **replace**

```nim
      inc result.skippedPinned
      continue
```

* **with**

```nim
      inc result.skippedPinned
      discard
```

* **binaries** `agg`
* **before** killed by *pinned blob survives eviction*

### X03 — budgetGc: a referenced prefix is a candidate only after its last referrer is evicted

* **target** `libs/repro_local_store/src/repro_local_store/budget_gc.nim` (line 286 at base)
* **replace** `if not p.held and p.referrers == 0:`
* **with** `if not p.held:`
* **binaries** `agg`
* **before** survived
* **after** killed by *a referenced prefix is a candidate only once its last referrer has gone*

### X04 — publicationRuleRefusal refuses a record that names no observed input

* **target** `libs/repro_local_store/src/repro_local_store/publication_rule.nim` (line 177 at base)
* **replace** `if observations <= 0:`
* **with** `if observations < 0:`
* **binaries** `agg`
* **before** killed by *evidence source: carried, and the publication rule refuses an unstated one*

### X05 — resolvePrefixRelativePath returns the legacy path only for lpoThisId

* **target** `libs/repro_local_store/src/repro_local_store/prefix_location.nim` (line 109 at base)
* **replace** `legacyPrefixOccupant(storeRoot, legacy, prefixId) == lpoThisId:`
* **with** `legacyPrefixOccupant(storeRoot, legacy, prefixId) != lpoAbsent:`
* **binaries** `agg`, `durable`
* **before** killed by *an id sharing 64 bits with a legacy prefix is realized apart from it*

### X06 — prefixRelativePath: output name out uses the plain layout

* **target** `libs/repro_local_store/src/repro_local_store/prefix_paths.nim` (line 84 at base)
* **replace** `if outputName.len == 0 or outputName == "out":`
* **with** `if outputName.len == 0:`
* **binaries** `agg`, `durable`, `wseq`
* **before** survived
* **after** killed by *the output named out uses the plain package directory*

### X07 — globComponentMatches: ? matches one byte or more (a UTF-8 character)

* **target** `libs/repro_local_store/src/repro_local_store/pattern_scoped_enumeration.nim` (line 110 at base)
* **replace**

```nim
        any = any or reach[j - 1]
        next[j] = any
```

* **with**

```nim
        any = any or reach[j - 1]
        next[j] = reach[j - 1]
```

* **binaries** `agg`, `wseq`
* **before** killed by *the matcher errs toward more names where glob depends on context*

### X08 — admit: a hard link's target must be an earlier regular-file member

* **target** `libs/repro_local_store/src/repro_local_store/tar_members.nim` (line 262 at base)
* **replace** `if s.kinds.getOrDefault(m.linkTarget, '\0') != '-':`
* **with** `if s.kinds.getOrDefault(m.linkTarget, '\0') == 'd':`
* **binaries** `agg`
* **before** killed by *a hard link names an earlier regular-file member*

### X09 — planDedup keeps the lexicographically first path as canonical

* **target** `libs/repro_local_store/src/repro_local_store/optimise.nim` (line 83 at base)
* **replace** `sorted.sort()`
* **with** `discard`
* **binaries** `agg`
* **before** killed by *planDedup links only byte-identical files, keeping a stable canonical*

### X10 — composeSandboxManifest sorts binds deterministically

* **target** `libs/repro_local_store/src/repro_local_store/sandbox_manifest.nim` (line 309 at base)
* **replace** `binds.sort(cmpBindMount)`
* **with** `discard`
* **binaries** `agg`
* **before** killed by *composeSandboxManifest: emits bind set in sorted order*

### X11 — closureRootId hashes the sorted prefix ids

* **target** `libs/repro_local_store/src/repro_local_store/store_copy.nim` (line 254 at base)
* **replace** `hexes.sort()`
* **with** `discard`
* **binaries** `agg`, `durable`
* **before** survived
* **after** killed by *the same closure in any order lands under the same root*

### X12 — isWithin: a sibling /a/bc is not within /a/b

* **target** `libs/repro_local_store/src/repro_local_store/store_bundle.nim` (line 247 at base)
* **replace** `root.len > 0 and (path == root or path.startsWith(root & "/"))`
* **with** `root.len > 0 and (path == root or path.startsWith(root))`
* **binaries** `agg`
* **before** killed by *a path is in the selection by its deepest root, exclude or include*

### X13 — checkProducer refuses a bundle from the same version but another revision

* **target** `libs/repro_local_store/src/repro_local_store/store_bundle.nim` (line 1464 at base)
* **replace** `if bundle.version != local.version or bundle.revision != local.revision:`
* **with** `if bundle.version != local.version:`
* **binaries** `agg`
* **before** survived
* **after** killed by *the same version from another source revision is refused*

### X14 — encodeElement sets the tombstone flag

* **target** `libs/repro_local_store/src/repro_local_store/action_index.nim` (line 232 at base)
* **replace** `result[AcOffFlags] = (if tombstone: AcFlagTombstone else: 0'u8)`
* **with** `result[AcOffFlags] = 0'u8`
* **binaries** `agg`, `wseq`
* **before** killed by *the index arm and the union read agree on every edge shape*

### X15 — preferredMechanisms with allowSharedInode=false drops the hardlink arm

* **target** `libs/repro_local_store/src/repro_local_store/link_capability.nim` (line 1367 at base)
* **replace** `if cap.hardlink and allowSharedInode:`
* **with** `if cap.hardlink:`
* **binaries** `agg`, `durable`, `wseq`
* **before** killed by *THE SILENT HAZARD: the shared-inode arm off is a copy, and it is named*

### X16 — nixStoreBindingOf refuses a non-SRI NAR hash

* **target** `libs/repro_local_store/src/repro_local_store/nix_store_resolver.nim` (line 56 at base)
* **replace** `if not isSriSha256(query.narHash):`
* **with** `if query.narHash.len == 0:`
* **binaries** `agg`, `nsr`
* **before** killed by *a bound answer without an SRI hash is refused, not bound*
