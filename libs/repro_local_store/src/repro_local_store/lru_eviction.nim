## ReproOS-Generations-And-Foreign-Packages A4 P4 — LRU eviction.
##
## A thin policy layer on top of ``store.nim``'s CAS directory: tracks
## per-blob size + last use, and evicts the least recently used unpinned
## blobs when the on-disk footprint exceeds a configurable soft cap.
##
## ## On-disk model
##
## ``cas/blake3/<aa>/<full-hash>`` records each blob as a file. A blob's
## last use is the later of its recorded use (the store index's ``cas_use``
## table, ``touchCasBlob``) and the time it was written (the file's mtime),
## so a blob nobody has recorded a use of counts as used when it was
## written. File times alone cannot carry a use: a blob ingested by hardlink
## shares its inode with a build output, whose times must not move, and
## atime is off or unreliable on much of the fleet. The eviction policy
## walks the CAS directory and reads the use table once per call, and evicts
## in last-use order, oldest first, until the size cap is met.
##
## ## Pinned entries
##
## Pinned entries are listed in ``recipes/cache/pinned-entries.txt`` —
## one entry-key hex per line, ``#`` comments tolerated. The orchestrator
## passes the resolved pin set to ``evictToSoftCap``; pins are never
## evicted even if they are the least recently used.
##
## Pins are keyed on the **payload BLAKE3 digest** (i.e. the CAS blob
## hex), not the binary-cache entry-key. Each binary-cache pin produces
## one or more CAS pins via the manifest's payload list; the operator
## tooling under ``recipes/cache/`` is responsible for materialising
## the entry-key → payload-digest mapping into the resolved pin set
## passed here. The hex format matches what ``casPath`` produces.
##
## ## Soft vs hard cap
##
##  * Soft cap: enforced post-publish. When ``storeCasBlob`` has
##    increased the footprint past the soft cap, the policy evicts
##    the least recently used unpinned blobs until size is back under cap.
##  * Hard cap: enforced pre-publish. ``willExceedHardCap`` returns
##    true if the projected post-publish size would exceed the hard
##    cap; the caller should reject the publish.

import std/[algorithm, os, sets, strutils, tables, times]

import ./store

const
  DefaultSoftCapBytes* = 50'i64 * 1024 * 1024 * 1024     ## 50 GiB
  DefaultHardCapBytes* = 100'i64 * 1024 * 1024 * 1024    ## 100 GiB

type
  LruEvictionPolicy* = object
    softCapBytes*: int64
    hardCapBytes*: int64
    pins*: HashSet[string]
      ## Set of CAS payload-digest hex strings (64 lowercase chars
      ## each). Members are NEVER evicted.

  LruBlobEntry* = object
    relPath*: string        ## ``cas/blake3/<aa>/<hex>``
    fullPath*: string
    sizeBytes*: int64
    mtimeUnix*: int64       ## when the blob was written
    lastUsedUnix*: int64
      ## The later of the recorded use and ``mtimeUnix``: the eviction order.
    digestHex*: string

  LruEvictionReport* = object
    bytesBefore*: int64
    bytesAfter*: int64
    evictedCount*: int
    evictedBytes*: int64
    evictedKeys*: seq[string]
    skippedPinned*: int

# ---------------------------------------------------------------------------
# Pin parsing.
# ---------------------------------------------------------------------------

proc parsePinList*(text: string): HashSet[string] =
  ## Parses ``recipes/cache/pinned-entries.txt``. Tolerates
  ## ``#``-comments + leading/trailing whitespace + blank lines.
  ## Each non-blank, non-comment line is treated as a single
  ## entry-key OR payload-digest hex; both lengths (64 hex chars)
  ## are accepted as-is. The caller is responsible for resolving
  ## entry-keys to their payload-digest equivalents before passing
  ## the set to ``evictToSoftCap``.
  result = initHashSet[string]()
  for line in text.splitLines:
    let stripped = line.strip()
    if stripped.len == 0 or stripped[0] == '#':
      continue
    # Tolerate "key  # inline comment" by taking up to the first space.
    var cut = stripped
    for i, ch in cut:
      if ch in {' ', '\t', '#'}:
        cut.setLen(i)
        break
    if cut.len == 0:
      continue
    result.incl(cut.toLowerAscii())

proc loadPinList*(path: string): HashSet[string] =
  if not fileExists(path):
    return initHashSet[string]()
  let body =
    try: readFile(path)
    except IOError: return initHashSet[string]()
  result = parsePinList(body)

# ---------------------------------------------------------------------------
# Policy constructors.
# ---------------------------------------------------------------------------

proc newLruEvictionPolicy*(softCapBytes = DefaultSoftCapBytes;
                            hardCapBytes = DefaultHardCapBytes;
                            pins: HashSet[string] = initHashSet[string]()):
                              LruEvictionPolicy =
  LruEvictionPolicy(
    softCapBytes: softCapBytes,
    hardCapBytes: hardCapBytes,
    pins: pins)

# ---------------------------------------------------------------------------
# Footprint scanning.
# ---------------------------------------------------------------------------

proc scanCasBlobs*(store: Store): seq[LruBlobEntry] =
  ## Walks ``<root>/cas/blake3/<aa>/`` and returns every blob with its
  ## size, mtime + last use. The result is unordered; sorting happens in
  ## the eviction proc so callers reusing the scan don't pay for a sort
  ## they don't need.
  result = @[]
  let casRoot = store.root / "cas" / "blake3"
  if not dirExists(casRoot):
    return
  # Without the use table the write times still order the blobs; a sweep that
  # raised instead would leave the cache over its cap.
  let uses =
    try: store.casLastUseTable()
    except CatchableError as err:
      stderr.writeLine("repro: the CAS use records of " & store.root &
        " cannot be read (" & err.msg & "); blobs are ordered by when they " &
        "were written")
      initTable[string, int64]()
  for shard in walkDir(casRoot):
    if shard.kind != pcDir:
      continue
    for blob in walkDir(shard.path):
      if blob.kind != pcFile:
        continue
      let info =
        try: getFileInfo(blob.path)
        except OSError: continue
      let hex = extractFilename(blob.path).toLowerAscii()
      let written = toUnix(info.lastWriteTime)
      result.add(LruBlobEntry(
        relPath: relativePath(blob.path, store.root),
        fullPath: blob.path,
        sizeBytes: info.size,
        mtimeUnix: written,
        lastUsedUnix: max(written, uses.getOrDefault(hex, 0)),
        digestHex: hex))

proc currentFootprintBytes*(store: Store): int64 =
  ## Sum of every CAS blob's byte size. O(N) but only when the caller
  ## actually wants to assert/log it; the eviction path uses the cached
  ## value from ``scanCasBlobs`` instead.
  let blobs = scanCasBlobs(store)
  for b in blobs:
    result += b.sizeBytes

# ---------------------------------------------------------------------------
# Hard-cap projection.
# ---------------------------------------------------------------------------

proc willExceedHardCap*(policy: LruEvictionPolicy;
                       currentBytes, incomingBytes: int64): bool =
  ## Returns true if ingesting ``incomingBytes`` would push the
  ## current footprint past the hard cap. The publish endpoint queries
  ## this BEFORE writing the blob; a true result means publish should
  ## be rejected with a structured error.
  return policy.hardCapBytes > 0 and
         currentBytes + incomingBytes > policy.hardCapBytes

# ---------------------------------------------------------------------------
# Eviction.
# ---------------------------------------------------------------------------

proc cmpByLastUseAsc(a, b: LruBlobEntry): int =
  if a.lastUsedUnix < b.lastUsedUnix: -1
  elif a.lastUsedUnix > b.lastUsedUnix: 1
  else: cmp(a.digestHex, b.digestHex)

proc evictBlob(b: LruBlobEntry): bool =
  ## Best-effort unlink. Returns true on success so the caller can
  ## update its bookkeeping. A locked or already-deleted blob is a
  ## non-fatal warning.
  try:
    removeFile(b.fullPath)
    return true
  except OSError:
    return false

proc evictToSoftCap*(policy: LruEvictionPolicy;
                    store: Store): LruEvictionReport =
  ## Walks the CAS directory + drops the least recently used unpinned
  ## blobs, and their use records, until the on-disk footprint is below the
  ## soft cap. Returns a structured report (count + bytes evicted +
  ## skipped-pin count). Safe to call when the footprint is already under
  ## the cap (returns a zero report).
  let blobs = scanCasBlobs(store)
  result = LruEvictionReport(
    bytesBefore: 0,
    bytesAfter: 0,
    evictedCount: 0,
    evictedBytes: 0,
    evictedKeys: @[],
    skippedPinned: 0)
  for b in blobs:
    result.bytesBefore += b.sizeBytes
  result.bytesAfter = result.bytesBefore
  if result.bytesBefore <= policy.softCapBytes:
    return
  var sorted = blobs
  sorted.sort(cmpByLastUseAsc)
  var forgotten: seq[PrefixIdBytes]
  for b in sorted:
    if result.bytesAfter <= policy.softCapBytes:
      break
    if b.digestHex in policy.pins:
      inc result.skippedPinned
      continue
    if evictBlob(b):
      result.bytesAfter -= b.sizeBytes
      result.evictedBytes += b.sizeBytes
      inc result.evictedCount
      result.evictedKeys.add(b.digestHex)
      var digest: PrefixIdBytes
      if parseDigestHex(b.digestHex, digest):
        forgotten.add(digest)
  store.forgetCasUses(forgotten)
