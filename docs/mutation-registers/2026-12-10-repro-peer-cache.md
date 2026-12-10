# Mutation register — `libs/repro_peer_cache`, tests only

**What is under test.** The peer-cache library's public behaviour: the wire
codec, the peer registry, the cuckoo filter, the CIDR allowlist, tier-2
ordering and the tier-2 cache, the memo store and `$WORKSPACE` path
rebasing, the disk store and snapshot blobs, the secret-key page, evidence
records, Prometheus metrics, memo attestations, the SWIM state machine and
the two-phase publish/lookup. No production code was changed; this pass only
measures and extends the tests.

**Base.** `agents` at `2075be9a`, measured on 2026-12-10, Linux x86-64,
inside the `reprobuild-slim` dev shell, with the sibling checkouts at the
revisions `flake.lock` pins.

## How the pass was run

One mutant at a time. For each: record the target's sha256, apply the
replacement below (Python `str.replace(old, new, 1)`; `old` occurs exactly
once in the file), compile ONE binary that imports the test modules listed
below, run it, record the result, then restore the target **by copying the
saved original back and checking the sha256 recorded first** — never by
re-editing. A mutant that does not compile is *stillborn* and is not counted
as killed.

The binary imports, in this order (paths relative to the repository root):

1. the existing tests of this library — every `libs/repro_peer_cache/tests/t_*.nim`
   module, minus the exclusions below, `t_snapshot_index_lock_fails_closed` first
   (it re-executes its own binary with a probe flag, so its top-level check
   has to run before any other module's suites);
2. a module that prints `=== NEW TESTS BEGIN ===`;
3. the six test modules this change adds:
   `t_peer_cache_codec_and_registry_edges`, `t_peer_cache_cuckoo_and_cidr_edges`,
   `t_peer_cache_memo_store_edges`, `t_peer_cache_disk_and_snapshot_blob_edges`,
   `t_peer_cache_evidence_and_metrics_edges`,
   `t_peer_cache_attestation_swim_two_phase_edges`;
4. a module that prints `=== NEW TESTS END ===`;
5. `t_peer_cache_multicast_cidr_allowlist_drops_off_network` and
   `t_peer_cache_metrics_prometheus_format`, LAST: the metrics test leaves an
   `asynchttpserver` future on the global dispatcher whose socket it has
   closed, and every later test that polls the dispatcher in the same process
   then fails with `Bad file descriptor`. In their own binaries (as the suite
   runs them) neither is affected.

A failure (or a crash) in sections 1 or 5 means the mutant is killed by the
**existing** tests (*before*); a failure in section 3 alone means it is
killed only by the **new** tests (*after*). One compile per mutant measures
both, so the before and after columns below are the same mutated tree.

Excluded from the binary, and why — a mutant counted as surviving *before*
could in principle be killed by one of these:

* the seven tests the suite marks `requiresReproBinary` and
  `t_evidence_sink_append_only_and_liveness` (needs `build/bin/repro-evidence-sink`):
  they exercise binaries built from the tree, which a per-mutant `nim c` of the
  test does not rebuild, so they would measure the unmutated library;
* `t_peer_cache_cli_lan_tls_query` (a 9-minute compile through `repro_cli_support`);
* `t_peer_cache_bearssl_200_peer_tls_convergence` and
  `t_peer_cache_bearssl_tls_partition_recovery` (about 36 s each of run time).

To re-measure one leg, build the same binary from a file holding those
imports, apply the leg's replacement, `nim c` it, run it, and restore by copy.

## Summary

| | mutants | killed | survived | stillborn | kill rate |
|---|---:|---:|---:|---:|---:|
| before (existing tests) | 83 | 30 | 53 | 0 | 30/83 = 36.1% |
| after (with the new tests) | 83 | 81 | 2 | 0 | 81/83 = 97.6% |

### Notes on the measurement

* **swim-02 was re-measured on its own.** In the full pass it survived both
  columns; the test that kills it (`a Suspected member is confirmed once
  swimSuspectTimeoutMs has passed`) was written afterwards and the leg was
  run again, alone, against the same binary with that test added: killed by
  it, before still survived. Every other row comes from the one full pass.
* **Classification was re-derived from the saved output.** The runner first
  filed a failure in the new-test section as an existing-test kill whenever
  the run went on to finish the tail section (unittest's exit status is 1
  in both cases). Every row was re-derived from that mutant's full output by
  section, which is what the table records; the runner was fixed before the
  swim-02 re-measure.
* **The excluded tests.** `evid-05` (a heartbeat record refused) is, by its
  shape, the kind of mutant `t_evidence_sink_append_only_and_liveness` would
  catch through the sink binary, and the codec/TLS rows may also be caught
  by the two BearSSL convergence tests. Neither was in the binary, so the
  *before* rate is a measurement of the tests that were, not of the whole
  suite.
* **Not in the pass.** A mutant of `owner_only_file.nim` was drafted and
  dropped: its code is inside `when defined(windows)`, so on Linux it is not
  compiled and cannot be measured.
* **Restoration.** After every leg the target was copied back from the
  saved original and its sha256 compared to the one recorded before the
  edit; the pass ended with `git status` clean under `src/`.

## Survivors after this change

| mutant | disposition | reason |
|---|---|---|
| `types-02` | not killed (open question) | changes the default `DefaultSwimIndirectProbeCount` from 3 to 2. The README does not state the default K; a test that compares the constant to the literal 3 would only detect a change to it, so none was added. Whether K=3 is a promised default is a question for the owner. |
| `key-03` | not killed (needs fork) | drops `MADV_WIPEONFORK` on the key page. Not equivalent: a forked child would still read the key. It is observable only in a forked child process, and a fork test was out of scope for this pass. |

## Every leg

*before* / *after*: killed or survived; the case named is the first that
went red. Mutant IDs are those the commit bodies cite.

### `libs/repro_peer_cache/src/repro_peer_cache/codec.nim`

**codec-01** — decodeFrame accepts frames with a version LOWER than expected (e.g. version 0, or v1 for mkAdvertiseV2)
* replace `  if version != expectedVersion:`
* with `  if version > expectedVersion:`
* before **killed** — version=0 frame is rejected; after **killed**

**codec-02** — decodeHello always reports capTier2=false, so a tier-2 peer's Hello capability bit is lost
* replace
  ```nim
    # `capTier2 = false` so legacy peers keep handshaking cleanly.
    if pos < data.len:
      result.capTier2 = readBool(data, pos)
  ```
* with
  ```nim
    # `capTier2 = false` so legacy peers keep handshaking cleanly.
    if pos < data.len:
      result.capTier2 = readBool(data, pos) and false
  ```
* before survived; after **killed** — edge: Hello with capTier2 = true round-trips

**codec-03** — decodeAdvertise rejects valid amDelta (tag 1) v1 advertisements
* replace
  ```nim
    if modeRaw > uint8(ord(high(AdvertiseMode))):
      raise newException(PeerCacheCodecError,
        "Advertise mode tag out of range
  ```
* with
  ```nim
    if modeRaw >= uint8(ord(high(AdvertiseMode))):
      raise newException(PeerCacheCodecError,
        "Advertise mode tag out of range
  ```
* before **killed** — Advertise round-trips with randomised added/removed lengths; after **killed**

**codec-04** — decodeAdvertiseV2 zeroes the signature bytes, so a genuinely signed v2 advertisement fails verification
* replace `      result.signature[i] = data[pos + i]`
* with `      result.signature[i] = 0'u8`
* before **killed** — valid sig accepted; tampered sig rejected; counter de-duped; after **killed**

**codec-05** — decodeGetActionRecordResponse accepts found=false with exactly 1 entry byte (only rejects >=2)
* replace `  if not result.found and entryLen != 0:`
* with `  if not result.found and entryLen > 1:`
* before **killed** — malformed memo payloads are rejected; after **killed**

**codec-06** — decodeGetSelectorsResponse no longer enforces the 4096-selector cap when the payload is large enough
* replace `  if count > MaxSelectorsPerResponse:`
* with `  if false and count > MaxSelectorsPerResponse:`
* before survived; after **killed** — edge: selector list one above MaxSelectorsPerResponse is refused

**codec-07** — decodeRefused rejects a 512-byte reason, which encodeRefused produces when it truncates a long reason
* replace `  if n > MaxRefusalReasonBytes:`
* with `  if n >= MaxRefusalReasonBytes:`
* before survived; after **killed** — edge: an over-long refusal reason is truncated to the cap and decodes

**codec-08** — bool fields (truncated, found, capTier2) accept tag byte 2 as true instead of raising PeerCacheCodecError
* replace `  if raw notin {0'u8, 1'u8}:`
* with `  if raw notin {0'u8, 1'u8, 2'u8}:`
* before survived; after **killed** — edge: Hello with a capTier2 tag byte of 2 is refused | edge: FetchResponse with a truncated tag byte of 2 is refused

### `libs/repro_peer_cache/src/repro_peer_cache/registry.nim`

**registry-01** — v1 applyAdvertise accepts a stale/replayed delta (sequence <= last) instead of flagging the peer suspect
* replace
  ```nim
      if entry.hasAdvertiseSequence and ad.sequence != expected:
        entry.suspect = true
        reg.entries[peerId] = entry
        return
      if entry.advertised.isNil:
  ```
* with
  ```nim
      if entry.hasAdvertiseSequence and ad.sequence > expected:
        entry.suspect = true
        reg.entries[peerId] = entry
        return
      if entry.advertised.isNil:
  ```
* before survived; after **killed** — edge: a v1 delta replaying an old sequence is refused and needs a snapshot | edge: a v1 delta older than the last sequence needs a snapshot

**registry-02** — applyAdvertiseV2 delta: in-order deltas mark the peer suspect and gapped deltas are applied
* replace
  ```nim
      if entry.hasAdvertiseSequence and ad.sequence != expected:
        entry.suspect = true
        reg.entries[peerId] = entry
        return
      # v2 delta carries
  ```
* with
  ```nim
      if entry.hasAdvertiseSequence and ad.sequence == expected:
        entry.suspect = true
        reg.entries[peerId] = entry
        return
      # v2 delta carries
  ```
* before survived; after **killed** — edge: v2 in-order delta is applied and a gapped v2 delta needs a snapshot

**registry-03** — a v1 snapshot no longer clears the suspect flag, so needsSnapshot stays true and the peer stays hidden
* replace
  ```nim
      entry.suspect = false
    of amDelta:
      let expected =
  ```
* with
  ```nim
      discard entry.suspect
    of amDelta:
      let expected =
  ```
* before **killed** — snapshot replaces the known set; delta applies; gap surfaces; after **killed**

**registry-04** — v1 snapshot ignores its removed list: digests in both added and removed are still advertised
* replace `      removedSet.incl(d)`
* with `      discard d`
* before survived; after **killed** — edge: a v1 snapshot does not advertise digests on its removed list

**registry-05** — findPeersWithBlob returns candidates in descending instead of ascending peerId byte order
* replace
  ```nim
        if aa[i] < bb[i]: return -1
        if aa[i] > bb[i]: return 1
  ```
* with
  ```nim
        if aa[i] < bb[i]: return 1
        if aa[i] > bb[i]: return -1
  ```
* before **killed** — A detects C's corruption, marks suspect, and falls through to B; after **killed**

**registry-06** — setPeerTier2 never records the tier-2 bit, so isPeerTier2 is always false and tier-2 peers are not preferred
* replace `    entry.isTier2 = isTier2`
* with `    entry.isTier2 = false`
* before **killed** — blob in rack A's tier-2 store routes through inter-rack bridge to rack B; after **killed**

**registry-07** — needsSnapshot reports true for an unknown peer instead of false
* replace
  ```nim
    if not reg.entries.hasKey(peerId):
      return false
    reg.entries[peerId].suspect
  ```
* with
  ```nim
    if not reg.entries.hasKey(peerId):
      return true
    reg.entries[peerId].suspect
  ```
* before survived; after **killed** — edge: needsSnapshot is false for an unknown peer

### `libs/repro_peer_cache/src/repro_peer_cache/cuckoo.nim`

**cuckoo-01** — delete cannot remove an item stored in its alternate bucket; it returns false and the item stays present
* replace `  if cf.removeOne(i1, fp) or cf.removeOne(i2, fp):`
* with `  if cf.removeOne(i1, fp) or (i2 == i1 and cf.removeOne(i2, fp)):`
* before survived; after **killed** — edge: cuckoo delete removes an item stored in its alternate bucket

**cuckoo-02** — query requires the fingerprint in both candidate buckets: inserted items query false (false negatives)
* replace `  cf.bucketContains(i1, fp) or cf.bucketContains(i2, fp)`
* with `  cf.bucketContains(i1, fp) and cf.bucketContains(i2, fp)`
* before **killed** — two reads: first fetches from peer C, second hits local cache; after **killed**

**cuckoo-03** — delete no longer decrements count, so count/serialized count and AdvertiseV2.filterCount overstate the set
* replace `    if cf.count > 0: dec cf.count`
* with `    if cf.count > 0: discard cf.count`
* before survived; after **killed** — edge: cuckoo delete removes an item stored in its alternate bucket | edge: cuckoo delete lowers count

**cuckoo-04** — deserialize accepts a header with zero buckets instead of raising CuckooFilterError (later query/insert crash)
* replace `  if nb == 0:`
* with `  if nb == 0 and false:`
* before survived; after **killed** — edge: cuckoo deserialize refuses zero buckets

**cuckoo-05** — items whose fingerprint hashes to 0 are stored as the empty sentinel: they match any empty slot (false positives) and survive delete
* replace
  ```nim
    if fp == 0:
      fp = (NonZeroFingerprintNudge and mask)
  ```
* with
  ```nim
    if fp == 0 and false:
      fp = (NonZeroFingerprintNudge and mask)
  ```
* before survived; after **killed** — edge: an empty cuckoo filter reports no key present | edge: insert then delete leaves a cuckoo filter reporting the key absent

### `libs/repro_peer_cache/src/repro_peer_cache/types.nim`

**types-01** — Endpoint equality ignores the port: two endpoints on the same host with different ports compare equal
* replace `  a.host == b.host and a.port == b.port`
* with `  a.host == b.host`
* before **killed** — tmTls fleet keeps tenants in disjoint membership views; after **killed**

**types-02** — defaultSwimConfig() uses K=2 indirect probers instead of the spec's 3
* replace `  DefaultSwimIndirectProbeCount* = 3`
* with `  DefaultSwimIndirectProbeCount* = 2`
* before survived; after survived — not killed (open question): changes the default `DefaultSwimIndirectProbeCount` from 3 to 2. The README does not state the default K; a test that compares the constant to the literal 3 would only detect a change to it, so none was added. Whether K=3 is a promised default is a question for the owner.

### `libs/repro_peer_cache/src/repro_peer_cache/tier2.nim`

**tier2-01** — lookup no longer counts upstream misses: upstreamMisses stays 0 after an upstream miss
* replace `    inc tier.upstreamMisses`
* with `    discard tier.upstreamMisses`
* before survived; after **killed** — edge: tier-2 lookup counts an upstream miss

**tier2-02** — a blob fetched from upstream is cached on disk but not added to the self-advertised set (absent from snapshotFor)
* replace
  ```nim
    tier.registry.selfAddBlob(digest)
    inc tier.upstreamHits
  ```
* with
  ```nim
    discard digest
    inc tier.upstreamHits
  ```
* before **killed** — missing blob is fetched from upstream, cached, served from disk next time; after **killed**

**tier2-03** — newTier2Cache does not seed the self-advertised set from the warm disk store, so snapshots omit pre-existing blobs
* replace
  ```nim
      registry.selfAddBlob(digest)
  
  proc currentStoreBytes
  ```
* with
  ```nim
      discard digest
  
  proc currentStoreBytes
  ```
* before **killed** — blob in rack A's tier-2 store routes through inter-rack bridge to rack B; after **killed**

### `libs/repro_peer_cache/src/repro_peer_cache/memo_store.nim`

**memo-01** — canonicalPathSet no longer de-duplicates, so a path set with a repeated path encodes (and digests) differently
* replace `    if result[i] == result[i - 1]:`
* with `    if false and result[i] == result[i - 1]:`
* before **killed** — the PathSet blob is canonical, so its digest ignores input order; after **killed**

**memo-02** — strong fingerprint loses per-identity length framing: ["ab","c"] and ["a","bc"] collide
* replace `    payload.putU32(uint32(id.len))`
* with `    discard id.len`
* before **killed** — the strong fingerprint moves with any identity and only then; after **killed**

**memo-03** — strong fingerprint ignores the PathSet digest
* replace
  ```nim
    payload.putDigest(pathSetDigest)
    payload.putU32(uint32(identities.len))
  ```
* with
  ```nim
    discard pathSetDigest
    payload.putU32(uint32(identities.len))
  ```
* before **killed** — the strong fingerprint moves with any identity and only then; after **killed**

**memo-04** — decodePeerPathSet accepts a path-set blob with trailing garbage bytes
* replace
  ```nim
    if pos != data.len:
      raise newException(PeerMemoStoreError, "trailing bytes after path set")
  ```
* with
  ```nim
    if pos > data.len:
      raise newException(PeerMemoStoreError, "trailing bytes after path set")
  ```
* before survived; after **killed** — a PathSet blob with trailing bytes is refused

**memo-05** — memoEntryIsNewerFormat reports this build's own version as a newer format (malformed current entry becomes a plain miss)
* replace `  (version > MemoEntryVersion, version)`
* with `  (version >= MemoEntryVersion, version)`
* before survived; after **killed** — this build's own entry version is not reported as a newer format

**memo-06** — decodeMemoEntry rejects an entry whose issuer signature is exactly 128 bytes (boundary)
* replace `    if sigLen > 128:`
* with `    if sigLen >= 128:`
* before survived; after **killed** — an issuer signature of exactly 128 bytes decodes and 129 does not

**memo-07** — v3 entries (stated level, no source) no longer read their evidence-level byte: decode fails or mis-parses
* replace `  if header.version >= 3'u16:`
* with `  if header.version > 3'u16:`
* before survived; after **killed** — a v3 memo entry with a stated level and no source round-trips | a current-format memo entry is usable across hosts and a version-3 one is refused naming its version

**memo-08** — writeMemoEntry overwrites an existing selector (first-writer-wins broken) and replace=true becomes a no-op
* replace `  if fileExists(path) and not replace:`
* with `  if fileExists(path) and replace:`
* before **killed** — selectors under one weak fingerprint coexist and never clobber; after **killed**

**memo-09** — readMemoEntryBytes serves a file whose strong fingerprint disagrees with its name
* replace `    if header.weak != weak or header.strong != strong:`
* with `    if header.weak != weak and header.strong != strong:`
* before **killed** — an entry whose content disagrees with its file name is not served; after **killed**

**memo-10** — memoAdvertKey loses its domain prefix: the advert key of a weak fingerprint is the plain BLAKE3 of its bytes and can collide with a CAS blob digest
* replace `  for ch in MemoAdvertDomain:`
* with `  for ch in "":`
* before survived; after **killed** — the advertisement key is domain-separated from the bare digest

**memo-11** — advertisedKeys no longer advertises PathSet digests
* replace `          result.add(entry.pathSetDigest)`
* with `          discard entry.pathSetDigest`
* before **killed** — advertised keys carry the memo key and every content blob; after **killed**

**memo-12** — version-1 memo entries no longer decode (documented as still decoding)
* replace `  if version notin [1'u16, 2'u16, 3'u16, MemoEntryVersion]:`
* with `  if version notin [2'u16, 3'u16, MemoEntryVersion]:`
* before survived; after **killed** — a version-1 memo entry without an attestation still decodes

### `libs/repro_peer_cache/src/repro_peer_cache/workspace_paths.nim`

**ws-01** — rebaseWorkspacePath accepts $WORKSPACE/../x and escapes the consumer's root
* replace `    if part == "..":`
* with `    if part == "...":`
* before **killed** — escaping or root-less markers are refused; after **killed**

**ws-02** — normalizeWorkspacePath marks a sibling directory sharing the root's string prefix (/ws-sibling) as inside the workspace
* replace `    let prefix = if root.endsWith("/"): root else: root & "/"`
* with `    let prefix = root`
* before **killed** — paths inside the workspace become $WORKSPACE markers and rebase; after **killed**

**ws-03** — rootSpellings tries the shorter spelling first, so a path under the longer (nested) spelling is normalized against the wrong root
* replace `  if result.len == 2 and result[1].len > result[0].len:`
* with `  if result.len == 2 and result[1].len < result[0].len:`
* before survived; after **killed** — a path under the longer of two nested root spellings uses that spelling

**ws-04** — isWorkspaceAncestor treats the workspace root itself as a proper ancestor
* replace
  ```nim
      if target == root:
        return false
  ```
* with
  ```nim
      if target == root:
        return true
  ```
* before **killed** — isWorkspaceAncestor recognises proper ancestors only; after **killed**

**ws-05** — isWorkspaceMarked accepts $WORKSPACEX/... so rebase rewrites a non-marker path
* replace `  path == WorkspaceMarker or path.startsWith(WorkspaceMarker & "/")`
* with `  path.startsWith(WorkspaceMarker)`
* before **killed** — paths inside the workspace become $WORKSPACE markers and rebase; after **killed**

### `libs/repro_peer_cache/src/repro_peer_cache/disk_store.nim`

**disk-01** — store evicts only down to maxBytes (no room for the new blob), so currentBytes exceeds the cap
* replace `      else: ds.maxBytes - needed`
* with `      else: ds.maxBytes`
* before **killed** — 1024-cap store evicts oldest to keep currentBytes <= maxBytes; after **killed**

**disk-02** — evictLru evicts newest-first instead of oldest-first (comparator reversed)
* replace
  ```nim
      if a.mtime < b.mtime: -1
      elif a.mtime > b.mtime: 1
  ```
* with
  ```nim
      if a.mtime < b.mtime: 1
      elif a.mtime > b.mtime: -1
  ```
* before survived; after **killed** — eviction for a new blob leaves room for it under maxBytes | DiskStore evicts the least-recently-used blob first | loading a blob refreshes its recency so it outlives an unread one

**disk-03** — load no longer refreshes mtime, so a recently read blob is not kept warm in the LRU
* replace
  ```nim
  
    try:
      setLastModificationTime(path, getTime())
  ```
* with
  ```nim
  
    try:
      discard path
  ```
* before survived; after **killed** — loading a blob refreshes its recency so it outlives an unread one

**disk-04** — store reports a duplicate (already present) blob as a fresh write
* replace
  ```nim
        discard
      return false
    if not dirExists(dir):
  ```
* with
  ```nim
        discard
      return true
    if not dirExists(dir):
  ```
* before survived; after **killed** — storing a blob that is already present returns false

### `libs/repro_peer_cache/src/repro_peer_cache/snapshot_blobs.nim`

**snap-01** — sweepSnapshotStore keeps a blob exactly retentionSeconds old (retention=0 sweeps nothing published this second)
* replace `        if now - at < retentionSeconds:`
* with `        if now - at <= retentionSeconds:`
* before **killed** — failed lock-file open cannot enter publication or sweep mutations; after **killed**

**snap-02** — putBlob accepts bytes that do not hash to the claimed digest instead of raising
* replace `  if blake3.digest(bytes) != digest:`
* with `  if false and blake3.digest(bytes) != digest:`
* before survived; after **killed** — putBlob refuses bytes whose digest does not match

**snap-03** — fetchSnapshotBlobs accepts a served blob whose BLAKE3 does not match the requested digest
* replace `    if blake3.digest(got.get()) != d:`
* with `    if false and blake3.digest(got.get()) != d:`
* before survived; after **killed** — fetchSnapshotBlobs refuses a served blob that does not hash to its digest

### `libs/repro_peer_cache/src/repro_peer_cache/secret_key.nim`

**key-01** — newSecretKey leaves the caller's private scalar in place instead of zeroing it
* replace
  ```nim
    copyMem(page, addr priv[0], P256PrivLen)
    secureZeroVar(priv)
  ```
* with
  ```nim
    copyMem(page, addr priv[0], P256PrivLen)
    discard priv
  ```
* before survived; after **killed** — constructing a SecretKey zeroes the caller's scalar buffer

**key-02** — wipe marks the key wiped but leaves the scalar bytes in the page
* replace
  ```nim
    if k.usable:
      secureZero(k.page, P256PrivLen)
  ```
* with
  ```nim
    if k.usable:
      discard P256PrivLen
  ```
* before survived; after **killed** — wipe zeroes the key's page while it stays mapped

**key-03** — non-inheritable keys are not MADV_WIPEONFORK: a forked build worker inherits the private key (Linux)
* replace `      if not inheritable and c_madvise(p, csize_t(len), MADV_WIPEONFORK) != 0:`
* with `      if not inheritable and false:`
* before survived; after survived — not killed (needs fork): drops `MADV_WIPEONFORK` on the key page. Not equivalent: a forked child would still read the key. It is observable only in a forked child process, and a fork test was out of scope for this pass.

### `libs/repro_peer_cache/src/repro_peer_cache/evidence_record.nim`

**evid-01** — redact keeps every field (env, source, ...) instead of only allow-listed names
* replace `if allowed and result.fields.len < MaxFields:`
* with `if (allowed or k.len > 0) and result.fields.len < MaxFields:`
* before survived; after **killed** — redact drops a field whose name is not allow-listed and keeps an allow-listed one

**evid-02** — redact captures payloads for non-metadata triggers (blob-digest-mismatch) and drops them for frame-refused/memo triggers
* replace `if record.trigger in PayloadCaptureTriggers:`
* with `if record.trigger notin PayloadCaptureTriggers:`
* before survived; after **killed** — redact keeps no payload byte for a blob-digest-mismatch, only its digest and size | redact keeps the payload of a frame-refused trigger, which is protocol metadata | a captured payload over the cap is truncated to MaxCapturedPayloadBytes and still decodes

**evid-03** — redact no longer truncates a captured payload over 64 KiB, so the encoded record fails decode ('payload too large') at the sink
* replace `result.payload = record.payload[0 ..< MaxCapturedPayloadBytes]`
* with `result.payload = record.payload`
* before survived; after **killed** — a captured payload over the cap is truncated to MaxCapturedPayloadBytes and still decodes

**evid-04** — decodeEvidenceRecord accepts trailing bytes after a record
* replace `if pos != data.len:`
* with `if pos > data.len:`
* before survived; after **killed** — decodeEvidenceRecord refuses trailing bytes after a record

**evid-05** — decodeEvidenceRecord rejects heartbeat-category records as 'bad evidence category'
* replace `cat > ord(high(EvidenceCategory))`
* with `cat >= ord(high(EvidenceCategory))`
* before survived; after **killed** — a heartbeat-category evidence record round-trips through the codec

### `libs/repro_peer_cache/src/repro_peer_cache/metrics.nim`

**met-01** — an observation exactly on a bucket cap (e.g. 250 ms) is counted in the next bucket (le=0.500 instead of le=0.250)
* replace `if ms <= FetchLatencyBucketsMs[i]:`
* with `if ms < FetchLatencyBucketsMs[i]:`
* before survived; after **killed** — a latency exactly on a bucket bound lands in that bucket

**met-02** — the +Inf histogram bucket omits observations above 1000 ms, so +Inf != _count
* replace
  ```nim
    cumulative += m.fetchLatencyBuckets[7]
  
  ```
* with
  ```nim
    discard m.fetchLatencyBuckets[7]
  
  ```
* before **killed** — GET /metrics serves the required text-format response; after **killed**

**met-03** — setPoolGauges reports the active count as repro_peer_cache_pool_conns_idle
* replace `m.poolConnsIdle = idle`
* with `m.poolConnsIdle = active`
* before survived; after **killed** — pool_conns_idle renders the idle count and pool_conns_active the active count

**met-04** — repro_peer_cache_fetch_latency_seconds_sum renders the observation count instead of the latency sum
* replace `let sumSec = float(m.fetchLatencySumMs) / 1000.0`
* with `let sumSec = float(m.fetchLatencyCount) / 1000.0`
* before survived; after **killed** — the _sum line is the latency sum in seconds

### `libs/repro_peer_cache/src/repro_peer_cache/memo_attestation.nim`

**att-01** — an attestation dated up to an hour in the future (inside its leaf's window) is accepted instead of refused as 'dated in the future'
* replace `if entry.issuedAtUnix > at + LeafClockSkewSeconds:`
* with `if entry.issuedAtUnix > at + LeafClockSkewSeconds + MaxLeafTtlSeconds:`
* before survived; after **killed** — an attestation dated beyond the clock skew is refused even inside its leaf's window

**att-02** — verifyAttestation accepts entries from a revoked issuer
* replace `if leaf.hostId in revoked:`
* with `if leaf.hostId in revoked and false:`
* before survived; after **killed** — an attestation by a revoked issuer is refused

**att-03** — an execution-lease leaf may attest memo entries and its attestations verify
* replace `PublishingRoles* = {lrDaemon, lrBuildWorker}`
* with `PublishingRoles* = {lrDaemon, lrBuildWorker, lrLease}`
* before survived; after **killed** — a lease-role leaf may not attest a memo entry, and its signature does not verify

**att-04** — any refused issuer leaf (e.g. untrusted CA) is reported as merely 'expired' (no suspicion of the serving peer) instead of 'issuer leaf refused'
* replace `if atIssue.ok and at > atIssue.notAfter:`
* with `if atIssue.ok or at > atIssue.notAfter:`
* before survived; after **killed** — a leaf from an untrusted CA is refused as an issuer, never reported as expired

### `libs/repro_peer_cache/src/repro_peer_cache/swim.nim`

**swim-01** — a peer suspected at its current incarnation does not refute (no incarnation bump)
* replace
  ```nim
      if member.status == smsSuspected and
         member.incarnation >= engine.selfIncarnation:
  ```
* with
  ```nim
      if member.status == smsSuspected and
         member.incarnation > engine.selfIncarnation:
  ```
* before **killed** — P self-refutes on receiving suspect, Q sees refuted Alive; after **killed**

**swim-02** — Suspected -> Confirmed transition waits 20x swimSuspectTimeoutMs
* replace `if elapsed >= suspectMs:`
* with `if elapsed >= suspectMs * 20:`
* before survived; after **killed** — a Suspected member is confirmed once swimSuspectTimeoutMs has passed

**swim-03** — Confirmed members are never removed from the registry after swimConfirmTimeoutMs
* replace `        toRemove.add(peerId)`
* with `        discard peerId`
* before survived; after **killed** — a Confirmed member is removed once swimConfirmTimeoutMs has passed

**swim-04** — a Suspect/Confirmed gossip update no longer supersedes a pending same-incarnation Alive entry (and Alive overwrites Suspect) in the dissemination buffer
* replace `ord(member.status) > ord(existing.status)`
* with `ord(member.status) < ord(existing.status)`
* before **killed** — 200-peer fleet, 20 killed, survivors recover; after **killed**

**swim-05** — stale same-incarnation Alive gossip clears a suspicion without a refutation; a Confirmed peer is no longer revived by Alive
* replace `(isSameIncarnation and entry.swimStatus == smsConfirmed and`
* with `(isSameIncarnation and entry.swimStatus == smsSuspected and`
* before survived; after **killed** — same-incarnation Alive gossip leaves a suspicion standing and revives a Confirmed member

### `libs/repro_peer_cache/src/repro_peer_cache/two_phase.nim`

**two-01** — a memo entry whose record disagrees with its PathSet is a silent declared-set miss instead of a reported selector-validation-failed rejection with suspicion
* replace `if withoutRoles(ownPathSet) != withoutRoles(pathSet):`
* with `if withoutRoles(ownPathSet) != withoutRoles(ownPathSet):`
* before survived; after **killed** — fetchTwoPhase reports an expired attestation without suspicion and rejects a record that disagrees with its PathSet

**two-02** — an entry with an expired attestation marks the serving peer suspect (memo-issuer-unbound) instead of report-only memo-attestation-expired
* replace `if verdict.expired:`
* with `if verdict.expired and false:`
* before survived; after **killed** — fetchTwoPhase reports an expired attestation without suspicion and rejects a record that disagrees with its PathSet

**two-03** — current-format (v4) memo entries are refused across hosts as a publication-rule miss
* replace `entry.formatVersion < FirstPublishedTraceEntryVersion:`
* with `entry.formatVersion <= FirstPublishedTraceEntryVersion:`
* before **killed** — selector and entry requests are served; memo keys are not content; after **killed**

**two-04** — publishTwoPhase publishes even when an input changed since execution (old outputs paired with new content)
* replace `  if not still.ok:`
* with `  if false and not still.ok:`
* before survived; after **killed** — publishTwoPhase refuses a record whose input changed since execution

**two-05** — decodeTwoPhaseBundle accepts trailing bytes after the bundle
* replace
  ```nim
    if pos != data.len:
      raise newException(ValueError, "trailing bytes after two-phase bundle")
  ```
* with
  ```nim
    if pos > data.len:
      raise newException(ValueError, "trailing bytes after two-phase bundle")
  ```
* before survived; after **killed** — decodeTwoPhaseBundle refuses trailing bytes after the bundle

### `libs/repro_peer_cache/src/repro_peer_cache/server.nim`

**cidr-01** — a /33 prefix is accepted instead of refused
* replace `  if prefix < 0 or prefix > 32:`
* with `  if prefix < 0 or prefix > 33:`
* before survived; after **killed** — edge: a /33 CIDR is refused

**cidr-02** — octet 256 accepted in a CIDR
* replace
  ```nim
      if value < 0 or value > 255:
        raise newException(PeerCacheServerError,
          "CIDR octet out of range: " & cidr)
  ```
* with
  ```nim
      if value < 0 or value > 256:
        raise newException(PeerCacheServerError,
          "CIDR octet out of range: " & cidr)
  ```
* before survived; after **killed** — edge: a CIDR octet of 256 is refused

**cidr-03** — /0 no longer matches every address
* replace `    if prefix == 0: 0'u32`
* with `    if prefix == 0: 0xFFFFFFFF'u32`
* before survived; after **killed** — edge: a /0 CIDR matches every IPv4 address

**cidr-04** — membership test wrong
* replace `  (asU32 and cidr.mask) == cidr.base`
* with `  (asU32 or cidr.mask) == cidr.base`
* before **killed** — two reads: first fetches from peer C, second hits local cache; after **killed**

**cidr-05** — IPv6 addresses pass the allowlist
* replace
  ```nim
    if address.contains(':'):
      return false
  ```
* with
  ```nim
    if address.contains(':'):
      return true
  ```
* before survived; after **killed** — edge: an IPv6 address is never in an IPv4 allowlist

**cidr-06** — empty allowlist admits everyone
* replace
  ```nim
      # `peer_cache.cidr`.
      return false
  ```
* with
  ```nim
      # `peer_cache.cidr`.
      return true
  ```
* before **killed** — explicit inAllowlist behaviour; after **killed**

**cidr-07** — address octet 256 wraps into range
* replace
  ```nim
      if value < 0 or value > 255:
        raise newException(PeerCacheServerError,
          "IPv4 octet out of range: " & address)
  ```
* with
  ```nim
      if value < 0 or value > 256:
        raise newException(PeerCacheServerError,
          "IPv4 octet out of range: " & address)
  ```
* before survived; after **killed** — edge: an address octet of 256 is not a CIDR member

### `libs/repro_peer_cache/src/repro_peer_cache/client.nim`

**tier2o-01** — ordinary peers first
* replace
  ```nim
      if registry.isPeerTier2(p):
        result.add(p)
  ```
* with
  ```nim
      if not registry.isPeerTier2(p):
        result.add(p)
  ```
* before **killed** — tier-2 candidate is first in the sorted findPeersWithBlob list; after **killed**
