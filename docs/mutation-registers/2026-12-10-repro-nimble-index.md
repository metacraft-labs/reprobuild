# Mutation register — `libs/repro_nimble_index`

**What is under test.** The Nimble package index library: the reader
(`reader.nim`: object sources, root and shard verification, caching and
memory-mapped objects), the writer (`builder.nim`), the record joiner
(`from_reader.nim`), the effective layout (`layout.nim`), the solver input
(`solver_input.nim`) and its lowering and diagnostics (`resolution.nim`).
The suite measured is every test source in `libs/repro_nimble_index/tests/`.

**How the pass was run.** Hand-rolled (the repository has no mutation tool
for Nim): one mutant at a time, an exact string replacement in one source
file, every test source of the module compiled into ONE binary (a driver
module that `import`s each `libs/repro_nimble_index/tests/t*.nim`, as the
test-binary grouping does), every case run, the binary stopped at the first
`[FAILED]` case. A mutant is **killed** when a case fails or the binary
exits non-zero, **survived** when every case passes, **stillborn** when
the mutated tree does not compile (none was). Each mutant's file was
restored **by copy from a backup taken before the edit, and its SHA-256
checked against the hash recorded first**; the run stops if it differs.

One case is left out of every per-mutant run: `every single-byte mutation
and truncation of a valid shard is a refusal or its own canonical value`
(`test_npc_m3_shard_decoder_is_bounded_and_fail_closed.nim`). It sweeps the
`repro_domain_types` codec (`encodeShard`/`decodeShard`) over a shard it
encodes itself and calls no procedure of this module, so no mutant here can
change its outcome; it takes 50 s of the binary's 60 s.

**How to re-measure one leg.** From the repository root, in the dev shell:

```
cp <target> /tmp/leg.bak && sha256sum <target>          # record first
# apply the replacement below (python3 str.replace, exactly once)
nim c --hints:off --out:/tmp/leg-bin <driver>.nim        # imports every tests/t*.nim
/tmp/leg-bin                                            # the named case must FAIL
cp /tmp/leg.bak <target> && sha256sum <target>          # must match the first hash
```

Targets are relative to `libs/repro_nimble_index/src/repro_nimble_index/`.

## Result

Measured on 2026-12-10. **Before** is the suite at `agents` `2075be954a78`
(15 test sources, 82 cases). **After** is the same tree plus the five test
sources this change adds (20 sources, 140 cases), measured on the working
tree before it was split into commits. Two of the new sources changed after
that pass without changing what they run: the reader cases build their
index inside each case instead of at suite scope (so the source joins the
module's group binary), and one source's helpers were reordered for the
formatter. The reader legs R01-R17 were measured again on the final test
sources, with the same verdicts, and all 140 cases passed there; the
module's test and source files at `8b57f4639d3e` are byte-identical to
those.

| | mutants | killed | survived | of which equivalent | stillborn | kill rate |
|---|---|---|---|---|---|---|
| before | 99 | 19 | 80 | 7 | 0 | 19% |
| after | 99 | 92 | 7 | 7 | 0 | 93% (100% of the non-equivalent) |

## Survivors after this change

| mutant | disposition |
|---|---|
| B08 | equivalent: the root encoder (`encodeRoot`, `repro_domain_types`) refuses a root whose shard list repeats a bucket with the same reason, `duplicate`; the builder's own check only refuses it sooner |
| B10 | equivalent: `buildIndex` ends in `buildRootFromShards`, which refuses the same alias with the same reason, `inconsistent`; the earlier check only refuses it sooner |
| B12 | equivalent: the shard encoder refuses `shardBits` above `MaxShardBits` with the same reason, `bound-exceeded` |
| B17 | equivalent: `buildIndex` ends in `buildRootFromShards`, which refuses the same pair of names with the same reason and message, `duplicate` |
| S14 | equivalent: `chosenNimblePackages` walks `input.packages`, which `solverInput` has already sorted by the same key (`cmp(a.name, b.name)`) |
| I13 | equivalent: a package with any tag record has every snapshot `snapshot-retired` (`snapshotExclusions`), and nothing lifts that exclusion, so the second loop returns -1 as well |
| I23 | equivalent: `exactRange`'s only caller is a feature package's edge to its `nimble:` package, read in the `vsNimble` scheme, where a bare version and `=<version>` admit the same candidates |

## Every mutant

### R01 — readVerified: drop the reader's own size bound on what a source returned

* **target** `reader.nim`
* **replace**
  ```
    result = source.fetch(id, maxBytes)
    if result.len > maxBytes:
  ```
* **with**
  ```
    result = source.fetch(id, maxBytes)
    if false:
  ```
* **before** survived
* **after** killed by `a source that returns more than the bound it was asked for is refused, though the bytes hash to the id` (`t_nimble_index_reader_refuses_what_a_source_gets_wrong.nim`)

### R02 — readVerified: drop the size-against-root check (hash check still runs)

* **target** `reader.nim`
* **replace**
  ```
  if expectedSize >= 0 and result.len != expectedSize:
  ```
* **with**
  ```
  if false and result.len != expectedSize:
  ```
* **before** survived
* **after** killed by `a shard is refused when its size is not the one its root entry records, though it hashes to the entry's id` (`t_nimble_index_reader_refuses_what_a_source_gets_wrong.nim`)

### R03 — readVerified: drop the hash check

* **target** `reader.nim`
* **replace**
  ```
    if actual != id:
  ```
* **with**
  ```
    if false:
  ```
* **before** killed — `a substitute of the recorded size is refused by its hash`
* **after** killed

### R04 — loadShard: never reuse a loaded shard (refetch each time)

* **target** `reader.nim`
* **replace**
  ```
    if bucket in idx.shards:
      return some(idx.shards[bucket])
  ```
* **with**
  ```
    if false:
      return some(idx.shards[bucket])
  ```
* **before** survived
* **after** killed by `a shard is fetched and decoded once, however many of its names are looked up` (`t_nimble_index_reader_refuses_what_a_source_gets_wrong.nim`)

### R05 — loadShard: drop the shardBits consistency check

* **target** `reader.nim`
* **replace**
  ```
  if shard.bucket != bucket or shard.shardBits != idx.root.shardBits:
  ```
* **with**
  ```
  if shard.bucket != bucket:
  ```
* **before** survived
* **after** killed by `a shard written at other shard bits than its root's is refused, though its bucket matches` (`t_nimble_index_reader_refuses_what_a_source_gets_wrong.nim`)

### R06 — loadShard: drop the package-count consistency check

* **target** `reader.nim`
* **replace**
  ```
    if uint32(shard.packages.len) != r.packages:
  ```
* **with**
  ```
    if false:
  ```
* **before** survived
* **after** killed by `a shard is refused when it holds another number of packages than its root entry records` (`t_nimble_index_reader_refuses_what_a_source_gets_wrong.nim`)

### R07 — lookupPackage: do not report the alias a name resolved through

* **target** `reader.nim`
* **replace**
  ```
    result.alias = shard.get.aliases[a].alias
  ```
* **with**
  ```
    discard
  ```
* **before** killed — `an alias resolves to its canonical package, across shards`
* **after** killed

### R08 — memorySource: boundary > -> >= on the size bound

* **target** `reader.nim`
* **replace**
  ```
        if result.len > maxBytes:
          refuse(nrOversize, "object "
  ```
* **with**
  ```
        if result.len >= maxBytes:
          refuse(nrOversize, "object "
  ```
* **before** survived
* **after** killed by `an object exactly as large as the bound is read, from memory and from a directory` (`t_nimble_index_reader_refuses_what_a_source_gets_wrong.nim`)

### R09 — directorySource: accept a non-regular file (symlink) as an object

* **target** `reader.nim`
* **replace**
  ```
        if info.kind != pcFile:
          refuse(nrMissingObject, path & " is not a regular file")
        if info.size > maxBytes:
          refuse(nrOversize, path & " is " & $info.size & " bytes, more than " &
            $maxBytes)
        var s: string
  ```
* **with**
  ```
        if false:
          refuse(nrMissingObject, path & " is not a regular file")
        if info.size > maxBytes:
          refuse(nrOversize, path & " is " & $info.size & " bytes, more than " &
            $maxBytes)
        var s: string
  ```
* **before** survived
* **after** killed by `an index directory entry that is not a regular file is not read` (`t_nimble_index_reader_refuses_what_a_source_gets_wrong.nim`)

### R10 — directorySource: boundary > -> >= on the size bound

* **target** `reader.nim`
* **replace**
  ```
        if info.size > maxBytes:
          refuse(nrOversize, path & " is " & $info.size & " bytes, more than " &
            $maxBytes)
        var s: string
  ```
* **with**
  ```
        if info.size >= maxBytes:
          refuse(nrOversize, path & " is " & $info.size & " bytes, more than " &
            $maxBytes)
        var s: string
  ```
* **before** survived
* **after** killed by `an object exactly as large as the bound is read, from memory and from a directory` (`t_nimble_index_reader_refuses_what_a_source_gets_wrong.nim`)

### R11 — cachingSource: trust a cached file that does not hash to its name

* **target** `reader.nim`
* **replace**
  ```
          hit = indexObjectId(result) == id
  ```
* **with**
  ```
          hit = true
  ```
* **before** survived
* **after** killed by `a cached file that does not hash to its name is ignored and replaced from the source` (`t_nimble_index_reader_refuses_what_a_source_gets_wrong.nim`)

### R12 — cachingSource: never write what the inner source returned to the cache

* **target** `reader.nim`
* **replace**
  ```
        cacheIndexObject(cacheDir, id, result)
  ```
* **with**
  ```
        discard
  ```
* **before** survived
* **after** killed by `a cache opens the source behind it once, on the first miss, and files what it read` (`t_nimble_index_reader_refuses_what_a_source_gets_wrong.nim`)

### R13 — cachingSource: create the inner source on every miss

* **target** `reader.nim`
* **replace**
  ```
        if not opened:
  ```
* **with**
  ```
        if true:
  ```
* **before** survived
* **after** killed by `a cache opens the source behind it once, on the first miss, and files what it read` (`t_nimble_index_reader_refuses_what_a_source_gets_wrong.nim`)

### R14 — cacheIndexObject: file bytes that do not hash to the id

* **target** `reader.nim`
* **replace**
  ```
    if indexObjectId(bytes) != id:
      return
  ```
* **with**
  ```
    if false:
      return
  ```
* **before** survived
* **after** killed by `bytes that do not hash to the id are not filed in the cache` (`t_nimble_index_reader_refuses_what_a_source_gets_wrong.nim`)

### R15 — indexDirRootId: read an oversized root file

* **target** `reader.nim`
* **replace**
  ```
    if getFileSize(path) > MaxRootBytes:
  ```
* **with**
  ```
    if false:
  ```
* **before** survived
* **after** killed by `a root file larger than a root may be is refused before it is read` (`t_nimble_index_reader_refuses_what_a_source_gets_wrong.nim`)

### R16 — mapIndexObject: drop the empty-file refusal

* **target** `reader.nim`
* **replace**
  ```
    if info.size == 0:
      refuse(nrTruncated, path & " is empty")
  ```
* **with**
  ```
    if false:
      refuse(nrTruncated, path & " is empty")
  ```
* **before** survived
* **after** killed by `an empty object file is refused as truncated before it is mapped` (`t_nimble_index_reader_refuses_what_a_source_gets_wrong.nim`)

### R17 — mapIndexObject: drop the hash check

* **target** `reader.nim`
* **replace**
  ```
    if indexObjectId(bytesOf(result.view)) != id:
  ```
* **with**
  ```
    if false:
  ```
* **before** survived
* **after** killed by `a mapped object that does not hash to its name is refused` (`t_nimble_index_reader_refuses_what_a_source_gets_wrong.nim`)

### B01 — defaultShardBits: average > 16 -> >= 16 (boundary)

* **target** `builder.nim`
* **replace**
  ```
          TargetPackagesPerShard:
      inc result
  ```
* **with**
  ```
          TargetPackagesPerShard - 1:
      inc result
  ```
* **before** survived
* **after** killed by `the default shard bits are the fewest that keep the average shard at or below the target` (`t_nimble_index_builder_is_canonical_and_bounded.nim`)

### B02 — defaultShardBits: may exceed MaxShardBits

* **target** `builder.nim`
* **replace**
  ```
    while result < MaxShardBits and
  ```
* **with**
  ```
    while result <= MaxShardBits and
  ```
* **before** survived
* **after** killed by `the default shard bits never exceed the format's maximum` (`t_nimble_index_builder_is_canonical_and_bounded.nim`)

### B03 — canonicalPackage: modules not sorted (input order leaks into bytes)

* **target** `builder.nim`
* **replace**
  ```
      v.layout.modules.sort()
  ```
* **with**
  ```
      discard
  ```
* **before** survived
* **after** killed by `the bytes do not depend on the order of modules, submodules, aliases, observed tags or events` (`t_nimble_index_builder_is_canonical_and_bounded.nim`)

### B04 — canonicalPackage: submodules not sorted

* **target** `builder.nim`
* **replace**
  ```
      v.submodules.sort(proc (a, b: RecordSubmodule): int = cmp(a.path, b.path))
  ```
* **with**
  ```
      discard
  ```
* **before** survived
* **after** killed by `the bytes do not depend on the order of modules, submodules, aliases, observed tags or events` (`t_nimble_index_builder_is_canonical_and_bounded.nim`)

### B05 — buildShard: aliases not sorted

* **target** `builder.nim`
* **replace**
  ```
    s.aliases.sort(proc (a, b: PackageAlias): int =
      cmp(nameKey(a.alias), nameKey(b.alias)))
  ```
* **with**
  ```
    discard
  ```
* **before** survived
* **after** killed by `the bytes do not depend on the order of modules, submodules, aliases, observed tags or events` (`t_nimble_index_builder_is_canonical_and_bounded.nim`)

### B06 — canonicalObservation: tags not sorted

* **target** `builder.nim`
* **replace**
  ```
    result.tags.sort(proc (a, b: ObservedTag): int = cmp(a.name, b.name))
  ```
* **with**
  ```
    discard
  ```
* **before** survived
* **after** killed by `the bytes do not depend on the order of modules, submodules, aliases, observed tags or events` (`t_nimble_index_builder_is_canonical_and_bounded.nim`)

### B07 — buildRootFromShards: accept a shard of other shardBits

* **target** `builder.nim`
* **replace**
  ```
      if int(s.shardBits) != shardBits:
  ```
* **with**
  ```
      if false:
  ```
* **before** survived
* **after** killed by `the root edge refuses a shard written at other shard bits` (`t_nimble_index_builder_is_canonical_and_bounded.nim`)

### B08 — buildRootFromShards: accept two shards of one bucket

* **target** `builder.nim`
* **replace**
  ```
      if i > 0 and decoded[i - 1][0].bucket == s.bucket:
  ```
* **with**
  ```
      if false:
  ```
* **before** survived
* **after** survived — equivalent: the root encoder (`encodeRoot`, `repro_domain_types`) refuses a root whose shard list repeats a bucket with the same reason, `duplicate`; the builder's own check only refuses it sooner

### B09 — buildRootFromShards: accept an alias target not spelled canonically

* **target** `builder.nim`
* **replace**
  ```
    for a in aliases:
      if nameKey(a.target) notin canonical or
          canonical[nameKey(a.target)] != a.target:
  ```
* **with**
  ```
    for a in aliases:
      if nameKey(a.target) notin canonical:
  ```
* **before** survived
* **after** killed by `an alias whose target is not the canonical spelling of a package is refused` (`t_nimble_index_builder_is_canonical_and_bounded.nim`)

### B10 — buildIndex: accept an alias target not spelled canonically

* **target** `builder.nim`
* **replace**
  ```
    for a in input.aliases:
      if nameKey(a.target) notin canonical or
          canonical[nameKey(a.target)] != a.target:
  ```
* **with**
  ```
    for a in input.aliases:
      if nameKey(a.target) notin canonical:
  ```
* **before** survived
* **after** survived — equivalent: `buildIndex` ends in `buildRootFromShards`, which refuses the same alias with the same reason, `inconsistent`; the earlier check only refuses it sooner

### B11 — name map: alias candidate kept as spelled, not canonical

* **target** `builder.nim`
* **replace**
  ```
          canonical[nameKey(candidate)]
  
  ```
* **with**
  ```
          candidate
  
  ```
* **before** survived
* **after** killed by `an alias candidate is recorded under its canonical spelling, and only when the index holds it` (`t_nimble_index_builder_is_canonical_and_bounded.nim`)

### B12 — buildIndex: shardBits bound off by one

* **target** `builder.nim`
* **replace**
  ```
    if bits > MaxShardBits:
  ```
* **with**
  ```
    if bits > MaxShardBits + 1:
  ```
* **before** survived
* **after** survived — equivalent: the shard encoder refuses `shardBits` above `MaxShardBits` with the same reason, `bound-exceeded`

### B13 — buildIndex: explicit shardBits 0 replaced by the default

* **target** `builder.nim`
* **replace**
  ```
      if input.shardBits < 0: defaultShardBits(input.packages.len)
  ```
* **with**
  ```
      if input.shardBits <= 0: defaultShardBits(input.packages.len)
  ```
* **before** survived
* **after** killed by `explicit zero shard bits put every package in one shard` (`t_nimble_index_builder_is_canonical_and_bounded.nim`)

### B14 — writeIndexDir: stale objects of an older generation kept

* **target** `builder.nim`
* **replace**
  ```
        removeFile(path)
  ```
* **with**
  ```
        discard path
  ```
* **before** survived
* **after** killed by `writing a generation over an older one leaves exactly the newer generation's objects` (`t_nimble_index_builder_is_canonical_and_bounded.nim`)

### B15 — root: eventCount not recorded

* **target** `builder.nim`
* **replace**
  ```
  eventCount: uint32(input.events.len)
  ```
* **with**
  ```
  eventCount: 0'u32
  ```
* **before** survived
* **after** killed by `the root counts the packages, versions and events it names` (`t_nimble_index_builder_is_canonical_and_bounded.nim`)

### B16 — events not put in canonical order

* **target** `builder.nim`
* **replace**
  ```
    events.events.sort(proc (a, b: OriginEvent): int =
      cmp(eventSortKey(a), eventSortKey(b)))
  ```
* **with**
  ```
    discard
  ```
* **before** survived
* **after** killed by `the bytes do not depend on the order of modules, submodules, aliases, observed tags or events` (`t_nimble_index_builder_is_canonical_and_bounded.nim`)

### B17 — buildIndex: drop its own duplicate-name refusal

* **target** `builder.nim`
* **replace**
  ```
      if k in canonical:
        refuse(nrDuplicate, "two packages are named " & p.name & " and " &
          canonical[k] & " under the style-insensitive comparison")
      canonical[k] = p.name
    for a in input.aliases:
  ```
* **with**
  ```
      if false:
        refuse(nrDuplicate, "two packages are named " & p.name & " and " &
          canonical[k] & " under the style-insensitive comparison")
      canonical[k] = p.name
    for a in input.aliases:
  ```
* **before** survived
* **after** survived — equivalent: `buildIndex` ends in `buildRootFromShards`, which refuses the same pair of names with the same reason and message, `duplicate`

### L01 — scalar field: append treated as assignment

* **target** `layout.nim`
* **replace**
  ```
        if c.append: target.add c.values[^1]
  ```
* **with**
  ```
        if false: target.add c.values[^1]
  ```
* **before** survived
* **after** killed by `an entry whose condition holds assigns or appends in record order; a false one is not applied` (`t_nimble_record_fields_and_effective_layout.nim`)

### L02 — list field: append treated as assignment

* **target** `layout.nim`
* **replace**
  ```
      if c.append: target.add c.values
  
  ```
* **with**
  ```
      if false: target.add c.values
  
  ```
* **before** survived
* **after** killed by `an entry whose condition holds assigns or appends in record order; a false one is not applied` (`t_nimble_record_fields_and_effective_layout.nim`)

### L03 — namedBin: append treated as assignment

* **target** `layout.nim`
* **replace**
  ```
      if c.append: e.binaries.namedBin.add c.pairs
  ```
* **with**
  ```
      if false: e.binaries.namedBin.add c.pairs
  ```
* **before** survived
* **after** killed by `an entry whose condition holds assigns or appends in record order; a false one is not applied` (`t_nimble_record_fields_and_effective_layout.nim`)

### L04 — an entry whose condition is false is applied

* **target** `layout.nim`
* **replace**
  ```
      of tFalse: discard
  ```
* **with**
  ```
      of tFalse: result.applyEntry(c)
  ```
* **before** survived
* **after** killed by `an entry whose condition holds assigns or appends in record order; a false one is not applied` (`t_nimble_record_fields_and_effective_layout.nim`)

### L05 — a Nim-dependent entry with no Nim is not reported as undecided

* **target** `layout.nim`
* **replace**
  ```
        result.undecided.add (c.field, renderCondition(c.condition))
  ```
* **with**
  ```
        discard
  ```
* **before** survived
* **after** killed by `an entry that depends on the Nim version is decided at the Nim given, and undecided without one` (`t_nimble_record_fields_and_effective_layout.nim`)

### L06 — effective layout keeps the conditional entries

* **target** `layout.nim`
* **replace**
  ```
    result.layout.conditional = @[]
  ```
* **with**
  ```
    discard
  ```
* **before** survived
* **after** killed by `an entry whose condition holds assigns or appends in record order; a false one is not applied` (`t_nimble_record_fields_and_effective_layout.nim`)

### L07 — binDir entry written to backend

* **target** `layout.nim`
* **replace**
  ```
    of rfBinDir: scalar(e.binaries.binDir)
  ```
* **with**
  ```
    of rfBinDir: scalar(e.binaries.backend)
  ```
* **before** survived
* **after** killed by `an entry whose condition holds assigns or appends in record order; a false one is not applied` (`t_nimble_record_fields_and_effective_layout.nim`)

### L08 — undecidedText: field filter negated

* **target** `layout.nim`
* **replace**
  ```
      if u.field in fields: return u.condition
  ```
* **with**
  ```
      if u.field notin fields: return u.condition
  ```
* **before** survived
* **after** killed by `an entry that depends on the Nim version is decided at the Nim given, and undecided without one` (`t_nimble_record_fields_and_effective_layout.nim`)

### L09 — a conditional `version` entry reaches the layout decision

* **target** `layout.nim`
* **replace**
  ```
      if c.field == rfVersion: continue
  ```
* **with**
  ```
      discard
  ```
* **before** survived
* **after** killed by `a conditional `version` assignment is not a layout field: it is neither applied nor undecided` (`t_nimble_record_fields_and_effective_layout.nim`)

### F01 — commit not normalised to lower case

* **target** `from_reader.nim`
* **replace**
  ```
    result.commit = facts.commit.toLowerAscii()
  ```
* **with**
  ```
    result.commit = facts.commit
  ```
* **before** survived
* **after** killed by `the record carries each field the file and the facts state` (`t_nimble_record_fields_and_effective_layout.nim`)

### F02 — unreadable kept although an override supplied the file

* **target** `from_reader.nim`
* **replace**
  ```
    if Flag.flUnreadable in f.flags and flOverrideApplied notin facts.flags and
  ```
* **with**
  ```
    if Flag.flUnreadable in f.flags and
  ```
* **before** survived
* **after** killed by `a file the reader could not read is unreadable unless an override or a probe supplied it` (`t_nimble_record_fields_and_effective_layout.nim`)

### F03 — unreadable kept although a probe supplied the file

* **target** `from_reader.nim`
* **replace**
  ```
        flUsesProbe notin facts.flags:
  ```
* **with**
  ```
        true:
  ```
* **before** survived
* **after** killed by `a file the reader could not read is unreadable unless an override or a probe supplied it` (`t_nimble_record_fields_and_effective_layout.nim`)

### F04 — has_hooks flag dropped

* **target** `from_reader.nim`
* **replace**
  ```
    if Flag.flHasHooks in f.flags: result.flags.incl RecordFlag.flHasHooks
  ```
* **with**
  ```
    discard
  ```
* **before** survived
* **after** killed by `the record carries each field the file and the facts state` (`t_nimble_record_fields_and_effective_layout.nim`)

### F05 — conditionNodes: and/or swapped

* **target** `from_reader.nim`
* **replace**
  ```
      result.add ConditionNode(kind: (if c.kind == ckAnd: cnAnd else: cnOr))
  ```
* **with**
  ```
      result.add ConditionNode(kind: (if c.kind == ckAnd: cnOr else: cnAnd))
  ```
* **before** killed — `conditions survive the record and evaluate as the reader's do`
* **after** killed

### F06 — conditionOf: or read back as and

* **target** `from_reader.nim`
* **replace**
  ```
        Condition(kind: ckOr, left: a, right: walk())
  ```
* **with**
  ```
        Condition(kind: ckAnd, left: a, right: walk())
  ```
* **before** survived
* **after** killed by `an `or` condition is recorded as `or` and still evaluates as one` (`t_nimble_record_fields_and_effective_layout.nim`)

### F07 — URL requirement loses its subdir

* **target** `from_reader.nim`
* **replace**
  ```
      result.subdir = r.target.subdir
  ```
* **with**
  ```
      discard
  ```
* **before** survived
* **after** killed by `the record carries each field the file and the facts state` (`t_nimble_record_fields_and_effective_layout.nim`)

### F08 — feature rootOnly dropped

* **target** `from_reader.nim`
* **replace**
  ```
  rootOnly: feat.rootOnly,
  ```
* **with**
  ```
  rootOnly: false,
  ```
* **before** survived
* **after** killed by `the record carries each field the file and the facts state` (`t_nimble_record_fields_and_effective_layout.nim`)

### F09 — nimbleFile fact dropped

* **target** `from_reader.nim`
* **replace**
  ```
    result.nimbleFile = facts.nimbleFile
  ```
* **with**
  ```
    discard
  ```
* **before** killed — `Error: unhandled exception: inconsistent: shard.packages[2].versions[0]: a record read from no `.nimble` is unreadable u`
* **after** killed

### F10 — a pseudo-version read as a tag

* **target** `from_reader.nim`
* **replace**
  ```
      if facts.pseudo.isSome:
  ```
* **with**
  ```
      if false:
  ```
* **before** survived
* **after** killed by `a branch read as a pseudo-version is recorded as one, not as a tag` (`t_nimble_record_fields_and_effective_layout.nim`)

### F11 — plain namedBin dropped

* **target** `from_reader.nim`
* **replace**
  ```
      result.binaries.namedBin.add NamedBin(key: k, value: v)
  ```
* **with**
  ```
      discard
  ```
* **before** survived
* **after** killed by `the record carries each field the file and the facts state` (`t_nimble_record_fields_and_effective_layout.nim`)

### S01 — isNimbleIdentity: bare `nimble:` counted

* **target** `resolution.nim`
* **replace**
  ```
      name.len > NimbleIdentityPrefix.len
  ```
* **with**
  ```
      name.len >= NimbleIdentityPrefix.len
  ```
* **before** survived
* **after** killed by `a bare `nimble:` prefix is not a package identity` (`t_nimble_resolution_lowering_and_diagnostics.nim`)

### S02 — nimblePlatformOf: id spelled cpu-os

* **target** `resolution.nim`
* **replace**
  ```
    NimblePlatform(id: os & "-" & cpu,
  ```
* **with**
  ```
    NimblePlatform(id: cpu & "-" & os,
  ```
* **before** killed — `the lock's platform id maps to the pair the solve evaluates`
* **after** killed

### S03 — lowerToSolver: not newest-first

* **target** `resolution.nim`
* **replace**
  ```
        preferNewest: true, versionScheme: vsNimble)
  ```
* **with**
  ```
        preferNewest: false, versionScheme: vsNimble)
  ```
* **before** killed — `(a) each version's own requirements decide which versions fit`
* **after** killed

### S04 — lowerToSolver: missing names not declared

* **target** `resolution.nim`
* **replace**
  ```
            missing.add d.name
  ```
* **with**
  ```
            discard
  ```
* **before** killed — `a chosen version naming the feature binds its requirements`
* **after** killed

### S05 — canonicalRequirement: name not canonicalised

* **target** `resolution.nim`
* **replace**
  ```
        result.name = identityOf(input.canonical[k])
  ```
* **with**
  ```
        discard
  ```
* **before** survived
* **after** killed by `a requirement is renamed to the canonical identity the closure resolved` (`t_nimble_resolution_lowering_and_diagnostics.nim`)

### S06 — canonicalRequirement: empty range kept empty

* **target** `resolution.nim`
* **replace**
  ```
        result.range = anyVersionRange(input, nimbleNameOf(result.name))
  ```
* **with**
  ```
        discard
  ```
* **before** killed — `a feature only an unchosen version names does not bind`
* **after** killed

### S07 — chosenNimblePackages: a package may list itself as a dependency

* **target** `resolution.nim`
* **replace**
  ```
                  d.name != pkg.identity and d.name in chosen and
  ```
* **with**
  ```
                  d.name in chosen and
  ```
* **before** killed — `an active feature's requirements are the version's depends`
* **after** killed

### S08 — chosenNimblePackages: depends not sorted

* **target** `resolution.nim`
* **replace**
  ```
          deps.sort()
  ```
* **with**
  ```
          discard
  ```
* **before** survived
* **after** killed by `a chosen package's dependencies are listed sorted` (`t_nimble_resolution_lowering_and_diagnostics.nim`)

### S09 — moduleCollisions: two owners not a collision

* **target** `resolution.nim`
* **replace**
  ```
      if byModule[m].len > 1:
  ```
* **with**
  ```
      if byModule[m].len > 2:
  ```
* **before** killed — `two chosen packages exporting `utils` produce an error naming both`
* **after** killed

### S10 — moduleCollisions: one owner listing a module twice is a collision

* **target** `resolution.nim`
* **replace**
  ```
        if o.who notin byModule[m]: byModule[m].add o.who
  ```
* **with**
  ```
        byModule[m].add o.who
  ```
* **before** survived
* **after** killed by `one owner exporting a module twice is not a collision` (`t_nimble_resolution_lowering_and_diagnostics.nim`)

### S11 — requirementChain: chain not from the project down

* **target** `resolution.nim`
* **replace**
  ```
    steps.reverse()
  ```
* **with**
  ```
    discard
  ```
* **before** survived
* **after** killed by `the requirement chain runs from the project down` (`t_nimble_resolution_lowering_and_diagnostics.nim`)

### S12 — explainNimbleFailure: package with no candidate offered not listed

* **target** `resolution.nim`
* **replace**
  ```
      if excluded.len == 0 and offered > 0:
  ```
* **with**
  ```
      if excluded.len == 0 and offered >= 0:
  ```
* **before** survived
* **after** killed by `the failure report lists a package no candidate of which is offered` (`t_nimble_resolution_lowering_and_diagnostics.nim`)

### S13 — nimbleRootsOf: nimble packages' own deps counted as roots

* **target** `resolution.nim`
* **replace**
  ```
      if p.name.isNimbleIdentity: continue
  ```
* **with**
  ```
      discard
  ```
* **before** survived
* **after** killed by `the roots are the project's own `nimble:` requirements` (`t_nimble_resolution_lowering_and_diagnostics.nim`)

### S14 — chosenNimblePackages: result not sorted

* **target** `resolution.nim`
* **replace**
  ```
    result.sort(proc (a, b: ChosenNimble): int = cmp(a.name, b.name))
  ```
* **with**
  ```
    discard
  ```
* **before** survived
* **after** survived — equivalent: `chosenNimblePackages` walks `input.packages`, which `solverInput` has already sorted by the same key (`cmp(a.name, b.name)`)

### I01 — solverVersion: a non-zero 4th component ignored

* **target** `solver_input.nim`
* **replace**
  ```
    for i in 3 ..< v.components.len:
  ```
* **with**
  ```
    for i in 4 ..< v.components.len:
  ```
* **before** killed — `candidates the solver cannot take are kept with the reason`
* **after** killed

### I02 — solverVersion: one-component tag padded to two

* **target** `solver_input.nim`
* **replace**
  ```
    while c.len < 3: c.add 0
  ```
* **with**
  ```
    while c.len < 2: c.add 0
  ```
* **before** killed — `(d) two tags of one version: one commit offers one, two commits none`
* **after** killed

### I03 — unlistedSourceName: `.git` kept

* **target** `solver_input.nim`
* **replace**
  ```
    if u.endsWith(".git"): u.setLen(u.len - 4)
    u & 
  ```
* **with**
  ```
    u & 
  ```
* **before** killed — `(c) a URL requirement resolves to the unlisted source indexed for it`
* **after** killed

### I04 — isFeatureIdentity: no closing bracket needed

* **target** `solver_input.nim`
* **replace**
  ```
    name.endsWith("]") and '[' in name
  ```
* **with**
  ```
    '[' in name
  ```
* **before** survived
* **after** killed by `only a name ending in a closing bracket is a feature or gate identity` (`t_nimble_solver_input_exclusions_and_origins.nim`)

### I05 — exclude-newer: a record seen exactly at the bound excluded

* **target** `solver_input.nim`
* **replace**
  ```
  int64(r.firstSeen) > options.excludeNewer:
  ```
* **with**
  ```
  int64(r.firstSeen) >= options.excludeNewer:
  ```
* **before** survived
* **after** killed by `a record first seen exactly at the --exclude-newer bound is offered` (`t_nimble_solver_input_exclusions_and_origins.nim`)

### I06 — gitlinks record with a submodules list excluded

* **target** `solver_input.nim`
* **replace**
  ```
    if flGitlinks in r.flags and r.submodules.len == 0:
  ```
* **with**
  ```
    if flGitlinks in r.flags:
  ```
* **before** survived
* **after** killed by `a gitlinks record with its submodules list is offered; without, excluded` (`t_nimble_solver_input_exclusions_and_origins.nim`)

### I07 — candidate: Nim-dependent `nim` ranges dropped

* **target** `solver_input.nim`
* **replace**
  ```
      if t != tFalse:
        var ignored
  ```
* **with**
  ```
      if t == tTrue:
        var ignored
  ```
* **before** killed — `a gated `nim` range is matched in Nimble's order against what the compiler reports`
* **after** killed

### I08 — candidate: nim-version-unknown although nim is declared

* **target** `solver_input.nim`
* **replace**
  ```
    if needsNim.len > 0 and not options.nimDeclared:
  ```
* **with**
  ```
    if needsNim.len > 0:
  ```
* **before** killed — `at Nim 2.2.4 testutils is not in the closure`
* **after** killed

### I09 — equalVersionExclusions: same-commit and different-commit swapped

* **target** `solver_input.nim`
* **replace**
  ```
      if commits.len == 1:
  ```
* **with**
  ```
      if commits.len != 1:
  ```
* **before** killed — `(d) two tags of one version: one commit offers one, two commits none`
* **after** killed

### I10 — equalVersionExclusions: excluded records take part

* **target** `solver_input.nim`
* **replace**
  ```
      if c.offered and c.record.version.kind == rvkTag:
  ```
* **with**
  ```
      if c.record.version.kind == rvkTag:
  ```
* **before** survived
* **after** killed by `an unreadable tag does not hold back a readable tag of the same version` (`t_nimble_solver_input_exclusions_and_origins.nim`)

### I11 — newerSnapshot: commit tie-break reversed

* **target** `solver_input.nim`
* **replace**
  ```
    else: a.commit > b.commit
  ```
* **with**
  ```
    else: a.commit < b.commit
  ```
* **before** survived
* **after** killed by `two snapshots first seen together are ordered by commit` (`t_nimble_solver_input_exclusions_and_origins.nim`)

### I12 — snapshotExclusions: newest snapshot taken from any origin

* **target** `solver_input.nim`
* **replace**
  ```
      if originCount > 1 and int(c.record.origin) != accepted: continue
  ```
* **with**
  ```
      discard
  ```
* **before** survived
* **after** killed by `the offered snapshot is the newest of the accepted origin, not of another` (`t_nimble_solver_input_exclusions_and_origins.nim`)

### I13 — offeredSnapshot: a package with a tag record still offers a snapshot

* **target** `solver_input.nim`
* **replace**
  ```
      if c.record.version.kind == rvkTag: return -1
  ```
* **with**
  ```
      discard
  ```
* **before** survived
* **after** survived — equivalent: a package with any tag record has every snapshot `snapshot-retired` (`snapshotExclusions`), and nothing lifts that exclusion, so the second loop returns -1 as well

### I14 — origin identity: `.git` significant

* **target** `solver_input.nim`
* **replace**
  ```
    if result.endsWith(".git"): result.setLen(result.len - 4)
  ```
* **with**
  ```
    discard
  ```
* **before** survived
* **after** killed by `an origin URL names the same origin with or without `.git`` (`t_nimble_solver_input_exclusions_and_origins.nim`)

### I15 — acceptedOrigin: locked commit ignored among entries sharing a URL

* **target** `solver_input.nim`
* **replace**
  ```
      if result >= 0 and k in options.acceptedCommits:
  ```
* **with**
  ```
      if false:
  ```
* **before** survived
* **after** killed by `of entries sharing the locked URL, the one holding the locked commit is taken` (`t_nimble_solver_input_exclusions_and_origins.nim`)

### I16 — policyTable: revival time omitted

* **target** `solver_input.nim`
* **replace**
  ```
      if revivedAt != 0:
        result.add "\nrevived = "
  ```
* **with**
  ```
      if false:
        result.add "\nrevived = "
  ```
* **before** survived
* **after** killed by `the policy table of a revival entry names its revival time` (`t_nimble_solver_input_exclusions_and_origins.nim`)

### I17 — acceptRemedy: project's catalogs file not named

* **target** `solver_input.nim`
* **replace**
  ```
    let file = if options.catalogsFile.len > 0: options.catalogsFile
  ```
* **with**
  ```
    let file = if false: options.catalogsFile
  ```
* **before** survived
* **after** killed by `a repointed-origin remedy names the project's catalogs file` (`t_nimble_solver_input_exclusions_and_origins.nim`)

### I18 — matchPseudo: `#<tag>` no longer names a tag version

* **target** `solver_input.nim`
* **replace**
  ```
            c.record.version.tag == e.constraint and c.version.len > 0:
          return tagRange(i)
  ```
* **with**
  ```
            false:
          return tagRange(i)
  ```
* **before** survived
* **after** killed by ``#<tag>` names the tag version spelled so` (`t_nimble_solver_input_exclusions_and_origins.nim`)

### I19 — matchPseudo: ambiguous abbreviation of two commits accepted

* **target** `solver_input.nim`
* **replace**
  ```
      if commits.len > 1:
  ```
* **with**
  ```
      if commits.len > 2:
  ```
* **before** survived
* **after** killed by `an abbreviation matching two commits names neither; a longer one names one` (`t_nimble_solver_input_exclusions_and_origins.nim`)

### I20 — matchPseudo: upper-case commit not matched

* **target** `solver_input.nim`
* **replace**
  ```
      let want = e.constraint.toLowerAscii()
  ```
* **with**
  ```
      let want = e.constraint
  ```
* **before** survived
* **after** killed by `a commit requirement matches whatever its case` (`t_nimble_solver_input_exclusions_and_origins.nim`)

### I21 — admitPseudo: pseudo-version exclusion not lifted

* **target** `solver_input.nim`
* **replace**
  ```
        it.kind != exPseudoVersion)
  ```
* **with**
  ```
        true)
  ```
* **before** killed — `(c) #head selects the head record, which no range admits`
* **after** killed

### I22 — solverInput: `nim` requirement followed as a package

* **target** `solver_input.nim`
* **replace**
  ```
        elif nameKey(target) == "nim":
          continue
  ```
* **with**
  ```
        elif false:
          continue
  ```
* **before** survived
* **after** killed by `a requirement on `nim` is not followed as a package` (`t_nimble_solver_input_exclusions_and_origins.nim`)

### I23 — exactRange: tag version without `=`

* **target** `solver_input.nim`
* **replace**
  ```
    if version.startsWith("#"): version else: "=" & version
  ```
* **with**
  ```
    version
  ```
* **before** survived
* **after** survived — equivalent: `exactRange`'s only caller is a feature package's edge to its `nimble:` package, read in the `vsNimble` scheme, where a bare version and `=<version>` admit the same candidates

### I24 — nim gate: an any-version `nim` entry consulted as a range

* **target** `solver_input.nim`
* **replace**
  ```
            input.platform.hostCpu, v) and r.range.len > 0 and
  ```
* **with**
  ```
            input.platform.hostCpu, v) and
  ```
* **before** survived
* **after** killed by `a Nim gate keeps every Nim version when its `nim` entry has no range` (`t_nimble_solver_input_exclusions_and_origins.nim`)

### I25 — nimRangeOverToolchain: always exact spellings

* **target** `solver_input.nim`
* **replace**
  ```
    if same: rangeText
  ```
* **with**
  ```
    if false: rangeText
  ```
* **before** killed — `a record's plain `nim` range admits every spelling by what its compiler reports`
* **after** killed

### I26 — versionReadNotes: platform-limited versions not reported

* **target** `solver_input.nim`
* **replace**
  ```
      elif flPlatformLimited in v.flags:
  ```
* **with**
  ```
      elif false:
  ```
* **before** survived
* **after** killed by `a version read by a probe on one platform only is reported` (`t_nimble_solver_input_exclusions_and_origins.nim`)

### I27 — originLabel: first origin labelled repointed

* **target** `solver_input.nim`
* **replace**
  ```
    elif i > 0: tags.add "repointed"
  ```
* **with**
  ```
    elif i >= 0: tags.add "repointed"
  ```
* **before** survived
* **after** killed by `only an origin after the first is labelled repointed` (`t_nimble_solver_input_exclusions_and_origins.nim`)

### I28 — originCandidateNotes: accepted package still noted

* **target** `solver_input.nim`
* **replace**
  ```
      if input.options.acceptanceOf(pkg.name).isSome: continue
  ```
* **with**
  ```
      discard
  ```
* **before** survived
* **after** killed by `a package whose origin the project accepted gets no origin note` (`t_nimble_solver_input_exclusions_and_origins.nim`)

### I29 — packageOf: unknown name raises instead of -1

* **target** `solver_input.nim`
* **replace**
  ```
    if k notin input.canonical: return -1
  ```
* **with**
  ```
    if false: return -1
  ```
* **before** survived
* **after** killed by `a name the closure did not reach has no package` (`t_nimble_solver_input_exclusions_and_origins.nim`)

### I30 — offeredSnapshot: an excluded snapshot offered

* **target** `solver_input.nim`
* **replace**
  ```
      if c.record.version.kind == rvkSnapshot and c.offered: return i
  ```
* **with**
  ```
      if c.record.version.kind == rvkSnapshot: return i
  ```
* **before** survived
* **after** killed by `a superseded snapshot is not the one any version admits` (`t_nimble_solver_input_exclusions_and_origins.nim`)

### I31 — platform-limited record excluded on its own platform

* **target** `solver_input.nim`
* **replace**
  ```
    if flPlatformLimited in r.flags and r.probePlatform != p.id:
  ```
* **with**
  ```
    if flPlatformLimited in r.flags:
  ```
* **before** killed — `candidates the solver cannot take are kept with the reason`
* **after** killed
