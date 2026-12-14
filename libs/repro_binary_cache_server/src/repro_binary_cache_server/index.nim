## ReproOS-Generations-And-Foreign-Packages A2 — server-side index.
##
## Thin adapter that connects ``BinaryCacheManifest`` ingestion to:
##
##   * the existing ``libs/repro_local_store/`` content store (for the
##     CAS payload bytes), and
##   * a per-entry on-disk SSZ-style file under
##     ``<server-root>/manifests/<ab>/<full-key-hex>.manifest``,
##
## so the HTTP layer can serve ``GET /manifests/<hex>`` in O(1) and
## ``GET /payloads/<hex>`` by streaming the CAS blob.
##
## This module DOES NOT introduce a second store backend — payload
## blobs ride on the local-store CAS via ``storeCasBlob`` /
## ``readCasBlob``. The on-disk manifest file is a thin sidecar; the
## payload bytes are content-addressed in the CAS shared with the
## rest of reprobuild.
##
## ## Layout under ``<server-root>/``
##
##   manifests/<ab>/<full-key-hex>.manifest        ## SSZ envelope
##   store/<cas-shards-managed-by-local-store>/    ## payload bytes
##   index/cache-info.bin                          ## CacheInfoRecord
##   trust/server-ecdsa-p256.{key,cert}            ## producer key
##
## The trust-anchor directory ``trust/anchors/`` is reserved for the
## set of accepted PRODUCER pubkeys (the cache server only signs with
## its own key in v1; the directory is forward-compat for federated
## publishing).

import std/[os, sets, strutils, tempfiles]
when defined(windows):
  import std/winlean
else:
  import std/posix

import blake3
import repro_local_store
import repro_local_store/prefix_paths    # casBlobRelative
import ../../../repro_peer_cache/src/repro_peer_cache/auth as peerAuth

import ./types
import ./key
import ./manifest_codec

const
  ManifestExt* = ".manifest"
  CacheInfoFile* = "index/cache-info.bin"
  ServerKeyFile* = "trust/server-ecdsa-p256.key"
  ServerCertFile* = "trust/server-ecdsa-p256.cert"
  TrustAnchorsDir* = "trust/anchors"
  ManifestsSubdir* = "manifests"
  PayloadCasSubdir* = "store"

type
  IndexError* = object of CatchableError
    ## Raised on filesystem or content-addressing failures the HTTP
    ## layer wants to map to a structured response.

  BinaryCacheServerState* = ref object
    ## Mutable runtime state held by the HTTP handler. The local-store
    ## handle is wrapped in a ``ref`` because the server's
    ## ``asynchttpserver`` callback closure holds a single instance
    ## across many concurrent requests.
    root*: string
      ## ``/var/lib/repro-binary-cache`` on the deployed
      ## ``repro-cache`` distro; per-instance temp dirs in tests.
    store*: Store
      ## Open handle into ``<root>/store`` — the same content store
      ## the rest of reprobuild uses. Payload bytes ride on
      ## ``storeCasBlob`` / ``readCasBlob``.
    payloadFootprintBytes*: int64
      ## Cached sum of payload bytes in the CAS. Reconciled from disk once
      ## when the daemon starts, then updated after each newly stored blob so
      ## hard-cap checks do not rescan the complete cache on every publish.
    info*: CacheInfoRecord
      ## Cached ``CacheInfoRecord`` returned from ``GET /cache-info``.
      ## Updated when the producer key rotates.
    producerKeypair*: PeerKeypair
      ## The on-disk ECDSA-P256 producer key. Re-generated on first
      ## boot if missing; loaded thereafter. The publish handler
      ## verifies the EMBEDDED ``producerPubKey`` in each manifest
      ## against this keypair OR against a trust anchor for
      ## federated publishers.
    evictionPolicy*: LruEvictionPolicy
      ## A4 P4 LRU eviction caps. The hard cap is enforced
      ## synchronously by the publish handler (Debt 2): an incoming
      ## payload that would push the on-disk footprint past
      ## ``hardCapBytes`` is rejected with HTTP 507. Soft-cap
      ## eviction runs asynchronously after each successful
      ## publish. Both caps are zero-disabled when
      ## ``softCapBytes`` / ``hardCapBytes`` is 0 (test harnesses
      ## that don't want cap behaviour).
    pinListPath*: string
      ## Optional on-disk pin-list path. When non-empty, the
      ## eviction policy reloads pins from this path before each
      ## hard-cap projection so an operator can refresh the pin set
      ## without restarting the daemon. Empty string disables
      ## reload (the in-memory ``evictionPolicy.pins`` is used
      ## verbatim).
    allowedSigners*: peerAuth.TrustAnchors
      ## Windows-Runner-Binary-Cache-Deploy M6 — publish-authorization
      ## allowlist. When this anchor set is **non-empty**, ``handlePublish``
      ## ENFORCES that the manifest's embedded ``producerPubKey`` is a
      ## member: a publish signed by any other key (even with a valid
      ## signature) is REJECTED with ``BinaryCacheSignatureError`` and
      ## NOTHING is written to the store. When it is nil / empty the
      ## server is permissive (any validly-signed manifest is accepted) —
      ## the v1 single-tenant default, preserved so the existing
      ## plain-HTTP tests are unaffected. The daemon loads it from
      ## ``<root>/trust/allowed-signers`` (or ``REPRO_BINARY_CACHE_ALLOWED_SIGNERS``)
      ## at boot and always self-adds the server's own producer key so a
      ## server can publish to itself.
    payloadIntegrityFailures*: int
      ## Payloads not served whole because their bytes did not hash to their
      ## digest (or were truncated while served); each is also logged (SEC-812).
    sentinelToken*: string
      ## The bearer token that ``POST`` and ``DELETE /sentinel/<key>``
      ## must present (``sentinel.loadSentinelTokenFile``). Empty means
      ## no token is configured, and the server refuses every sentinel
      ## write with 403. ``GET /sentinel/<key>`` needs no token, and the
      ## release a publish makes is as strong as publish authorization: with an
      ## allowed-signers list only a listed key can make it.

# ---------------------------------------------------------------------------
# Filesystem helpers.
# ---------------------------------------------------------------------------

proc manifestsRoot*(s: BinaryCacheServerState): string =
  s.root / ManifestsSubdir

proc payloadStoreRoot*(s: BinaryCacheServerState): string =
  s.root / PayloadCasSubdir

type BinaryCachePathError* = object of CatchableError
  ## A shard directory under the cache root that is a symlink.

proc containedKeyPath*(subroot, entryKeyHex, ext: string): string =
  ## ``<subroot>/<ab>/<key><ext>`` for a key that ``isEntryKeyHex`` accepts
  ## (``BinaryCacheKeyError`` otherwise), so the key can only name a file
  ## in its shard. The server creates every shard directory itself and never
  ## as a symlink: a shard that is one raises ``BinaryCachePathError``
  ## instead of being followed. (A plain directory directly under
  ## ``subroot`` cannot resolve anywhere else, so that is the whole check;
  ## ``subroot`` itself may be a symlink an operator placed.) The leaf is left
  ## to the caller: a write renames over it (replacing a symlink there), and a
  ## read uses ``isPlainFile`` so it never follows one.
  requireEntryKeyHex(entryKeyHex)
  let shard = subroot / entryKeyHex[0 .. 1]
  result = shard / (entryKeyHex & ext)
  if symlinkExists(shard):
    raise newException(BinaryCachePathError,
      "binary-cache shard directory is a symlink: " & shard)

proc isPlainFile*(path: string): bool =
  ## A regular file that is not a symlink: what a read under the cache root
  ## may open.
  fileExists(path) and not symlinkExists(path)

type
  PayloadOpen* = enum
    ## What ``openPayloadBeneath`` found for a payload digest.
    poOpened        ## a regular file, opened
    poMissing       ## no such blob
    poShardRefused  ## a directory on the way to it is a symlink (or not a directory)
    poNotRegular    ## the blob itself is a symlink or not a regular file
    poError         ## any other failure (descriptors, I/O, permissions): not a miss

when defined(posix):
  var O_NOFOLLOW_BC {.importc: "O_NOFOLLOW", header: "<fcntl.h>".}: cint
  var O_DIRECTORY_BC {.importc: "O_DIRECTORY", header: "<fcntl.h>".}: cint
  var O_NOCTTY_BC {.importc: "O_NOCTTY", header: "<fcntl.h>".}: cint
  proc openatBC(dirfd: cint; path: cstring; flags: cint): cint {.
    importc: "openat", header: "<fcntl.h>", varargs.}

  proc openPayloadBeneath*(s: BinaryCacheServerState; digest: PrefixIdBytes;
                           fd: var cint; size: var int64; err: var cint): PayloadOpen =
    ## Opens the payload blob ``digest`` names beneath the store root,
    ## one component at a time with ``O_NOFOLLOW``, so no symlink at any
    ## component under the root is followed (SEC-812). The root itself is
    ## the operator's and is opened as configured. On ``poOpened`` ``fd`` is
    ## the blob's descriptor (the caller closes it) and ``size`` its length
    ## from ``fstat``.
    ## ``err`` is the errno behind a ``poError``.
    fd = -1
    err = 0
    var dirfd = posix.open(s.store.root.cstring, O_RDONLY or O_DIRECTORY_BC or O_CLOEXEC)
    if dirfd < 0:
      err = errno                        # a missing store root is a misconfiguration, not a miss
      return poError
    let parts = casBlobRelative(digest).split('/')   # cas, blake3, <ab>, <hex>
    for i, part in parts:
      let last = i == parts.high
      let flags = if last: O_RDONLY or O_NOFOLLOW_BC or O_NONBLOCK or O_NOCTTY_BC or O_CLOEXEC
                  else: O_RDONLY or O_DIRECTORY_BC or O_NOFOLLOW_BC or O_CLOEXEC
      let next = openatBC(dirfd, part.cstring, flags)
      let e = errno
      discard posix.close(dirfd)
      if next < 0:
        if e == ENOENT: return poMissing
        if e == ELOOP or e == ENOTDIR:                  # a symlink, or not a directory
          return (if last: poNotRegular else: poShardRefused)
        err = e
        return poError
      dirfd = next
    var st: Stat
    if fstat(dirfd, st) != 0:
      err = errno
      discard posix.close(dirfd)
      return poError
    if not S_ISREG(st.st_mode):
      discard posix.close(dirfd)
      return poNotRegular
    # A regular file: back to blocking reads (O_NONBLOCK only kept the open
    # from waiting on a FIFO).
    let fl = fcntl(dirfd, F_GETFL)
    if fl < 0 or fcntl(dirfd, F_SETFL, fl and not O_NONBLOCK) < 0:
      err = errno
      discard posix.close(dirfd)
      return poError
    fd = dirfd
    size = int64(st.st_size)
    poOpened

proc manifestPathFor*(s: BinaryCacheServerState; entryKeyHex: string): string =
  containedKeyPath(s.manifestsRoot, entryKeyHex, ManifestExt)

proc payloadCasPathFor*(s: BinaryCacheServerState; payload: PayloadObject): string =
  ## Path the local-store CAS uses for a payload blob.
  let rel = casBlobRelative(payload.digest)
  result = s.payloadStoreRoot / rel

# ---------------------------------------------------------------------------
# Producer key bootstrap.
# ---------------------------------------------------------------------------

proc ensureProducerKey*(s: BinaryCacheServerState) =
  ## On first boot, generates a fresh ECDSA-P256 keypair via
  ## ``repro_peer_cache.auth.generateKeypair`` and persists it under
  ## ``<root>/trust/``. On subsequent boots, the on-disk key is loaded
  ## verbatim. Idempotent: calling twice does not regenerate.
  let keyPath = s.root / ServerKeyFile
  let certPath = s.root / ServerCertFile
  createDir(parentDir(keyPath))
  s.producerKeypair = peerAuth.loadOrGenerateKeypair(certPath, keyPath)
  s.info.publicSigners = @[s.producerKeypair.publicKey]

# ---------------------------------------------------------------------------
# Cache-info read/write.
# ---------------------------------------------------------------------------

proc encodeCacheInfo*(info: CacheInfoRecord): seq[byte] =
  ## Tiny hand-rolled envelope — separate from the manifest codec
  ## because cache-info is small enough that a single round-trip is
  ## easier to audit at byte granularity.
  result = newSeqOfCap[byte](256)
  # Magic: "RCI1" so a curl GET piped through xxd shows the right
  # header before any structured field.
  for ch in "RCI1":
    result.add(byte(ch))
  # Format version.
  result.add(byte(info.formatVersion and 0xff'u16))
  result.add(byte((info.formatVersion shr 8) and 0xff'u16))
  # storeDir length + bytes.
  let storeBytes = info.storeDir
  for shift in countup(0, 24, 8):
    result.add(byte((uint32(storeBytes.len) shr uint32(shift)) and 0xff'u32))
  for ch in storeBytes:
    result.add(byte(ch))
  # priority (i32).
  let p = cast[uint32](info.priority)
  for shift in countup(0, 24, 8):
    result.add(byte((p shr uint32(shift)) and 0xff'u32))
  # wantMassQuery (u8).
  result.add(if info.wantMassQuery: 1'u8 else: 0'u8)
  # publicSigners count + each.
  let n = uint32(info.publicSigners.len)
  for shift in countup(0, 24, 8):
    result.add(byte((n shr uint32(shift)) and 0xff'u32))
  for pub in info.publicSigners:
    for b in pub:
      result.add(b)

proc writeCacheInfo*(s: BinaryCacheServerState) =
  let path = s.root / CacheInfoFile
  createDir(parentDir(path))
  let bytes = encodeCacheInfo(s.info)
  writeFile(path, cast[string](bytes))

# ---------------------------------------------------------------------------
# Init.
# ---------------------------------------------------------------------------

proc openBinaryCacheServer*(root: string;
                            storeDir = "";
                            softCapBytes: int64 = DefaultSoftCapBytes;
                            hardCapBytes: int64 = DefaultHardCapBytes;
                            pinListPath: string = ""): BinaryCacheServerState =
  ## Opens (or creates) a binary-cache server rooted at ``root``.
  ## Idempotent: rerunning against a populated ``root`` reloads the
  ## existing producer key + manifests; nothing is overwritten.
  ##
  ## ``softCapBytes`` / ``hardCapBytes`` configure the LRU eviction
  ## caps (A4 P4 + Debt 2). Pass ``0`` to disable the corresponding
  ## cap entirely — useful for the integration-test harness that
  ## doesn't want post-publish eviction.
  ##
  ## ``pinListPath`` is the on-disk path to ``pinned-entries.txt``
  ## (typically ``recipes/cache/pinned-entries.txt`` in production,
  ## or a per-test file). When non-empty the file is parsed once at
  ## startup AND re-read by the hard-cap projection so the operator
  ## can refresh pins without restarting the daemon. Pass empty to
  ## disable file-based reload (in-memory pin set still respected).
  createDir(root)
  createDir(root / ManifestsSubdir)
  # A `storeManifest` interrupted between writing its temporary file and
  # renaming it leaves `.manifest-*.tmp` beside the manifests. Nothing reads
  # them; sweep them when the server opens, so a crash leaves no residue.
  for entry in walkDirRec(root / ManifestsSubdir, yieldFilter = {pcFile}):
    let name = extractFilename(entry)
    if name.startsWith(".manifest-") and name.endsWith(".tmp"):
      try: removeFile(entry)
      except OSError: discard
  createDir(root / PayloadCasSubdir)
  createDir(root / "index")
  createDir(root / "trust")
  createDir(root / TrustAnchorsDir)

  let advertisedStoreDir =
    if storeDir.len > 0: storeDir
    else: root / PayloadCasSubdir

  let initialPins =
    if pinListPath.len > 0: loadPinList(pinListPath)
    else: initHashSet[string]()

  let payloadStore = openStore(root / PayloadCasSubdir)

  result = BinaryCacheServerState(
    root: root,
    store: payloadStore,
    payloadFootprintBytes: currentFootprintBytes(payloadStore),
    info: newCacheInfoRecord(advertisedStoreDir),
    producerKeypair: PeerKeypair(),
    evictionPolicy: newLruEvictionPolicy(
      softCapBytes = softCapBytes,
      hardCapBytes = hardCapBytes,
      pins = initialPins),
    pinListPath: pinListPath,
    allowedSigners: peerAuth.newTrustAnchors())
  ensureProducerKey(result)
  writeCacheInfo(result)

proc publishAllowlistEnforced*(s: BinaryCacheServerState): bool =
  ## True when the publish-authorization allowlist is CONFIGURED — i.e.
  ## ``handlePublish`` will REJECT a producer pubkey that is not a member.
  ## When false (nil / empty allowlist) the server is permissive (v1
  ## single-tenant default). See ``BinaryCacheServerState.allowedSigners``.
  (not s.allowedSigners.isNil) and s.allowedSigners.publicKeys.len > 0

proc addAllowedSigner*(s: BinaryCacheServerState;
                       pub: peerAuth.PublicKeyBytes) =
  ## Registers a single producer pubkey in the publish allowlist. The
  ## server's own producer key is always added so it can publish to
  ## itself. Adding the first anchor flips the server into ENFORCED mode.
  if s.allowedSigners.isNil:
    s.allowedSigners = peerAuth.newTrustAnchors()
  peerAuth.addAnchor(s.allowedSigners, pub)

proc loadAllowedSignersFile*(s: BinaryCacheServerState; path: string) =
  ## Loads a trust-anchor file (one 130-char hex ECDSA-P256 pubkey per
  ## non-blank / non-``#`` line — the same format ``auth.loadTrustAnchors``
  ## and the M5 deploy-agent use) into the publish allowlist. The
  ## server's own producer key is re-added afterwards so a populated
  ## allowlist never locks the server out of publishing to itself.
  ## Missing file is tolerated (leaves the allowlist untouched, i.e.
  ## permissive) so an unconfigured deployment keeps the v1 default.
  if path.len == 0 or not fileExists(path):
    return
  let loaded = peerAuth.loadTrustAnchors(path)
  if s.allowedSigners.isNil:
    s.allowedSigners = peerAuth.newTrustAnchors()
  for pub in loaded.publicKeys:
    peerAuth.addAnchor(s.allowedSigners, pub)
  # Always keep the server's own key allowed.
  peerAuth.addAnchor(s.allowedSigners, s.producerKeypair.publicKey)

proc close*(s: BinaryCacheServerState) =
  if s.isNil:
    return
  close(s.store)

# ---------------------------------------------------------------------------
# Manifest CRUD.
# ---------------------------------------------------------------------------

const ManifestFileMode* = {fpUserRead, fpUserWrite, fpGroupRead, fpOthersRead}
  ## 0644: what a stored manifest is readable as (see ``storeManifest``).

proc syncManifestFile(f: File; path: string) =
  ## Push the temporary manifest's bytes to the disk before it is renamed
  ## into place. On macOS ``F_FULLFSYNC`` also flushes the drive's cache
  ## (https://developer.apple.com/library/archive/documentation/System/Conceptual/ManPages_iPhoneOS/man2/fsync.2.html),
  ## falling back to ``fsync`` where the filesystem refuses it.
  when defined(windows):
    if flushFileBuffers(Handle(getOsFileHandle(f))) == 0:
      raiseOSError(osLastError(), "FlushFileBuffers " & path)
  else:
    let fd = getFileHandle(f)
    when defined(macosx):
      const FFullFsync = cint(51)
      if posix.fcntl(fd, FFullFsync) == 0: return
    if posix.fsync(fd) != 0:
      raiseOSError(osLastError(), "fsync " & path)

proc syncManifestDir(dir: string) =
  ## Make the rename durable: on POSIX a rename is a change to the
  ## directory, persisted only once the directory is synced. Windows has no
  ## directory sync; NTFS journals the rename itself.
  when not defined(windows):
    let fd = posix.open(dir.cstring, O_RDONLY or O_CLOEXEC)
    if fd < 0:
      raiseOSError(osLastError(), "open directory " & dir)
    try:
      # EINVAL: a filesystem that cannot sync a directory still renamed
      # atomically, which is all it can offer.
      if posix.fsync(fd) != 0 and osLastError() != OSErrorCode(EINVAL):
        raiseOSError(osLastError(), "fsync directory " & dir)
    finally:
      discard posix.close(fd)

proc storeManifest*(s: BinaryCacheServerState;
                    m: BinaryCacheManifest): string =
  ## Writes the encoded manifest envelope under
  ## ``manifests/<ab>/<key-hex>.manifest`` and returns the resolved
  ## absolute path. Caller has already verified ``m.signature``.
  let hex = cacheEntryKeyHex(m.entryKey)
  let path = manifestPathFor(s, hex)
  createDir(parentDir(path))
  let bytes = encodeManifest(m)
  # Explicit byte-by-byte copy into a fresh string instead of
  # ``cast[string](bytes)``. The cast is layout-compatible in
  # Nim 2.2 ARC, but observed to lose accuracy of the length
  # field under specific GC pressure (footprint-scan in
  # ``handlePublish``) — the file gains a stray trailing byte and
  # the next decode reports "manifest envelope has trailing bytes".
  # Bisected to this exact site 2026-06-14 in the Phase A
  # debt-closure work.
  var content = newString(bytes.len)
  for i in 0 ..< bytes.len:
    content[i] = char(bytes[i])
  # Written to a temporary file in the same directory and renamed over the
  # final path: a concurrent reader (`loadManifest`, a substituting client)
  # sees the old manifest or the new one, never a partial write, and a
  # republish replaces whatever sat at the path -- a planted symlink
  # included -- instead of writing through it. `createTempFile` creates the
  # file 0600; a manifest is public, signed data that every reader of the
  # cache directory (a static file server, another account's client) must
  # be able to read, so it gets 0644 as `writeFile` gave it before the
  # rename was introduced (A12 round-2 review of 0fff46bb1a). The file is
  # synced before the rename and the directory after it, so a power cut
  # leaves the old manifest or the whole new one, never an empty file under
  # the final name (a rename can reach the disk before the data does).
  let (tmpFile, tmpPath) = createTempFile(".manifest-", ".tmp", parentDir(path))
  try:
    tmpFile.write(content)
    tmpFile.flushFile()
    syncManifestFile(tmpFile, tmpPath)
    tmpFile.close()
    setFilePermissions(tmpPath, ManifestFileMode)
    moveFile(tmpPath, path)
    syncManifestDir(parentDir(path))
  except CatchableError:
    try: tmpFile.close()
    except CatchableError: discard
    if fileExists(tmpPath):
      try: removeFile(tmpPath)
      except CatchableError: discard
    raise
  return path

proc loadManifest*(s: BinaryCacheServerState;
                   entryKeyHex: string): BinaryCacheManifest =
  let path = manifestPathFor(s, entryKeyHex)
  if not isPlainFile(path):
    raise newException(IndexError,
      "manifest not found for entry-key " & entryKeyHex)
  let content = readFile(path)
  result = decodeManifest(cast[seq[byte]](content))

proc manifestRawBytes*(s: BinaryCacheServerState;
                       entryKeyHex: string): seq[byte] =
  ## Streams the raw envelope bytes verbatim — used by the HTTP layer
  ## so the client gets the exact bytes the producer signed (no
  ## re-encode round-trip).
  let path = manifestPathFor(s, entryKeyHex)
  if not isPlainFile(path):
    raise newException(IndexError,
      "manifest not found for entry-key " & entryKeyHex)
  let content = readFile(path)
  result = cast[seq[byte]](content)

proc manifestExists*(s: BinaryCacheServerState;
                     entryKeyHex: string): bool =
  isPlainFile(manifestPathFor(s, entryKeyHex))

proc listManifestKeys*(s: BinaryCacheServerState): seq[string] =
  ## Walks the manifests subdir and returns every ``<key-hex>``
  ## without the trailing extension. Used by the integration tests
  ## and the admin CLI.
  result = @[]
  for shard in walkDir(s.manifestsRoot):
    if shard.kind != pcDir:
      continue
    for entry in walkDir(shard.path):
      if entry.kind != pcFile:
        continue
      if not entry.path.endsWith(ManifestExt):
        continue
      let leaf = extractFilename(entry.path)
      result.add(leaf[0 ..< leaf.len - ManifestExt.len])

# ---------------------------------------------------------------------------
# Payload CRUD.
# ---------------------------------------------------------------------------

proc storePayload*(s: BinaryCacheServerState;
                   payload: openArray[byte]): PrefixIdBytes =
  ## Inserts a raw payload blob into the underlying local-store CAS.
  ## Returns the BLAKE3-256 digest the caller should compare against
  ## the manifest-declared ``PayloadObject.digest``.
  result = storeCasBlob(s.store, payload)

proc readPayload*(s: BinaryCacheServerState;
                  digest: PrefixIdBytes): seq[byte] =
  result = readCasBlob(s.store, digest)

proc payloadDigestFromHex*(hex: string): PrefixIdBytes =
  let d = hexToDigest(hex)
  for i in 0 ..< 32:
    result[i] = d[i]
