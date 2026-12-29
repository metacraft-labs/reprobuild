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
##   server.lock                                   ## held by the running server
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
import repro_core/file_lock
import repro_local_store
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
  ServerLockFile* = "server.lock"

type
  CacheRootInUseError* = object of CatchableError
    ## Raised by ``openBinaryCacheServer`` when another server has the root.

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
      ## eviction (``server.enforceSoftCap``) runs at the end of each
      ## successful publish, before the next request is served, and before
      ## a publish is refused for the hard cap; it evicts the least
      ## recently used payloads first. Both caps are
      ## zero-disabled when ``softCapBytes`` / ``hardCapBytes`` is 0 (test
      ## harnesses that don't want cap behaviour).
    pinListPath*: string
      ## Optional pin source: a file, or a directory whose regular files
      ## are each a pin list (``loadPinSource``). When non-empty, the
      ## soft-cap sweep (``enforceSoftCap``) re-reads it before it evicts,
      ## so an operator refreshes the pin set by replacing the file (or a
      ## file in the directory) with a rename, without restarting the
      ## daemon. Empty string disables reload (the in-memory
      ## ``evictionPolicy.pins`` is used verbatim). Either way the pins
      ## are resolved by ``resolvePins`` before the sweep: an entry key
      ## protects every payload its manifest names.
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
      ## server can publish to itself. It is not read again: a key added to
      ## or taken off the file counts from the next start.
    rootLock: ReproFileLock
      ## Held from ``openBinaryCacheServer`` to ``close``.

# ---------------------------------------------------------------------------
# Filesystem helpers.
# ---------------------------------------------------------------------------

proc manifestsRoot*(s: BinaryCacheServerState): string =
  s.root / ManifestsSubdir

proc payloadStoreRoot*(s: BinaryCacheServerState): string =
  s.root / PayloadCasSubdir

proc manifestPathFor*(s: BinaryCacheServerState; entryKeyHex: string): string =
  if entryKeyHex.len != 64:
    raise newException(IndexError,
      "binary-cache entry-key hex must be 64 chars, got " &
      $entryKeyHex.len)
  let lower = entryKeyHex.toLowerAscii()
  result = s.manifestsRoot / lower[0 .. 1] / (lower & ManifestExt)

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
# Pin source.
# ---------------------------------------------------------------------------

type
  PinSource* = object
    ok*: bool
      ## Every pin list the source names was read. When false, ``pins``
      ## is incomplete and the soft-cap sweep must not trust it.
    pins*: HashSet[string]
      ## Lower-case hex lines (``parsePinList``): entry keys, payload
      ## digests, or both.
    error*: string

proc loadPinSource*(path: string): PinSource =
  ## Reads the pin source at ``path``: a pin-list file, or a directory in
  ## which every regular file whose name does not start with ``.`` is one
  ## (so a generator can keep one file per committed lock or retained
  ## generation, and replace each by a rename; a writer's ``.``-prefixed
  ## temporary file is never read half-written). ``ok`` is false when the
  ## path does not exist or a list cannot be read: a sweep that went on
  ## with what it did read would evict a copy whose pin it missed.
  result.pins = initHashSet[string]()
  try:
    if dirExists(path):
      for kind, entry in walkDir(path):
        if kind notin {pcFile, pcLinkToFile} or
            extractFilename(entry).startsWith("."):
          continue
        for pin in parsePinList(readFile(entry)):
          result.pins.incl(pin)
    elif fileExists(path):
      result.pins = parsePinList(readFile(path))
    else:
      result.error = "pin list " & path & " does not exist"
      return
    result.ok = true
  except CatchableError as e:
    result.error = "pin list " & path & ": " & e.msg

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
  ## or a per-test file), or a directory of such files. When non-empty
  ## it is parsed once at startup AND re-read by every soft-cap sweep
  ## so the operator can refresh pins without restarting the daemon.
  ## Pass empty to disable file-based reload (in-memory pin set still
  ## respected).
  ##
  ## One server at a time has a root: it decides about a publish and stores
  ## the result without looking for another writer, and it counts the payload
  ## bytes itself. The root's lock is taken before anything in it is touched,
  ## and ``CacheRootInUseError`` raised when another server holds it. It is
  ## held until ``close``, or until the process ends in any way.
  createDir(root)
  var rootLock: ReproFileLock
  if not tryAcquireExclusiveFileLock(root / ServerLockFile, rootLock):
    raise newException(CacheRootInUseError,
      "another binary-cache server is running on " & root & " (it holds " &
      root / ServerLockFile & "); stop it first, or use another root")
  var opened = false
  defer:
    if not opened: releaseExclusiveFileLock(rootLock)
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
    if pinListPath.len > 0: loadPinSource(pinListPath).pins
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
    allowedSigners: peerAuth.newTrustAnchors(),
    rootLock: rootLock)
  ensureProducerKey(result)
  writeCacheInfo(result)
  opened = true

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
  releaseExclusiveFileLock(s.rootLock)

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
  # replacement replaces whatever sat at the path -- a planted symlink
  # included -- instead of writing through it. Whether a publish may
  # replace an existing manifest at all is `handlePublish`'s decision. `createTempFile` creates the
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
  if not fileExists(path):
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
  if not fileExists(path):
    raise newException(IndexError,
      "manifest not found for entry-key " & entryKeyHex)
  let content = readFile(path)
  result = cast[seq[byte]](content)

proc manifestExists*(s: BinaryCacheServerState;
                     entryKeyHex: string): bool =
  fileExists(manifestPathFor(s, entryKeyHex))

# ---------------------------------------------------------------------------
# An existing entry is never replaced by another producer.
# ---------------------------------------------------------------------------

const ReplacedSubdir* = "replaced"
  ## ``replaced/<ab>/<key-hex>.<blake3 of the old envelope>.manifest``: the
  ## envelope a producer's explicit replacement of its own entry displaced,
  ## kept so a replacement leaves a trace (``retainReplacedManifest``).

proc manifestEnvelopeDigestHex*(envelope: openArray[byte]): string =
  ## Lower-case BLAKE3 hex of a stored manifest envelope, the bytes
  ## ``GET /manifests/<key>`` serves. A replacement names the envelope it
  ## replaces by this digest.
  blake3.digest(envelope).toHex()

proc sameSignedContent*(a, b: BinaryCacheManifest): bool =
  ## True when ``a`` and ``b`` sign the same entry: every field is equal
  ## except the signing time and the signature, which a producer's second
  ## publish of the same bytes changes.
  var x = a
  var y = b
  x.createdAtUnix = 0
  y.createdAtUnix = 0
  x.signature = default(typeof(x.signature))
  y.signature = default(typeof(y.signature))
  encodeManifest(x) == encodeManifest(y)

proc replacedManifestPathFor*(s: BinaryCacheServerState; entryKeyHex,
                              envelopeDigestHex: string): string =
  discard manifestPathFor(s, entryKeyHex)  # validates the key's shape
  let lower = entryKeyHex.toLowerAscii()
  s.root / ReplacedSubdir / lower[0 .. 1] /
    (lower & "." & envelopeDigestHex.toLowerAscii() & ManifestExt)

proc retainReplacedManifest*(s: BinaryCacheServerState; entryKeyHex: string;
                             envelope: openArray[byte]): string =
  ## Copies the envelope a replacement is about to displace under
  ## ``replaced/``, before the replacement is stored, and returns its path.
  ## The store otherwise keeps only the current manifest of an entry.
  let path = replacedManifestPathFor(s, entryKeyHex,
    manifestEnvelopeDigestHex(envelope))
  createDir(parentDir(path))
  var content = newString(envelope.len)
  for i in 0 ..< envelope.len:
    content[i] = char(envelope[i])
  writeFile(path, content)
  setFilePermissions(path, ManifestFileMode)
  path

const IndexMutation {.strdefine: "reproAddonMutation".} = ""
  ## ``bcache-pins-skip-deps`` (``-d:reproAddonMutation`` builds only;
  ## registered in ``repro_addon/mutations``): ``resolvePins`` stops at an
  ## entry's own payloads and never follows ``depReferences``.

proc resolvePins*(s: BinaryCacheServerState;
                  pins: HashSet[string]): HashSet[string] =
  ## The CAS payload digests ``pins`` protect, the form
  ## ``evictToSoftCap`` compares (``LruEvictionPolicy.pins``). A pin is
  ## kept as given, so a payload digest pins its blob directly. A pin that
  ## names a manifest this cache holds (an entry key) pins the entry's
  ## closure (``recipes/cache/EVICTION-POLICY.md``, "Pin protection"):
  ## every payload its manifest lists and, transitively, every entry its
  ## ``depReferences`` name that this cache holds. Resolved at each sweep,
  ## so an entry key pinned before its entry is published protects it once
  ## it is.
  result = initHashSet[string]()
  var visited = initHashSet[string]()
  var queue: seq[string]
  for raw in pins:
    let pin = raw.toLowerAscii()
    result.incl(pin)
    queue.add(pin)
  while queue.len > 0:
    let key = queue.pop()
    if key in visited or key.len != 64 or not key.allCharsInSet(HexDigits):
      continue
    visited.incl(key)
    if not fileExists(manifestPathFor(s, key)):
      continue
    try:
      let m = loadManifest(s, key)
      for payload in m.payloads:
        result.incl(payloadDigestHex(payload))
      when IndexMutation != "bcache-pins-skip-deps":
        for dep in m.depReferences:
          queue.add(digestToHex(dep))
    except CatchableError as e:
      # A manifest that cannot be read protects nothing it names; say so
      # rather than let its payloads go unnoticed.
      stderr.writeLine("repro-binary-cache: pinned entry " & key &
        ": its manifest cannot be read (" & e.msg & "); its payloads " &
        "are not pinned")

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

proc payloadExists*(s: BinaryCacheServerState;
                    digest: PrefixIdBytes): bool =
  ## Cheap presence check — used by ``GET /payloads/<hex>`` to map a
  ## missing payload to ``Http404``.
  result = fileExists(s.store.casPath(digest))

proc entryEvicted*(s: BinaryCacheServerState;
                   m: BinaryCacheManifest): bool =
  ## True when a payload ``m`` names is gone, which is how the soft-cap sweep
  ## leaves an entry: it cannot be served whole, so the cache answers for it
  ## as for an entry it does not hold (``recipes/cache/EVICTION-POLICY.md``).
  ## A payload file lost in any other way reads the same.
  ##
  ## The manifest file itself stays. It is the only record of which producer
  ## owns the entry key, and an entry that lost it could be published by any
  ## other allowed key -- which could bring that about by filling the cache.
  ## Asked at each request rather than recorded by the sweep, so it needs no
  ## map from payloads to the manifests naming them, holds for a payload
  ## several entries share and for entries evicted before this rule existed,
  ## and ends by itself when a publish restores the payload.
  for payload in m.payloads:
    if not fileExists(payloadCasPathFor(s, payload)):
      return true
  false

proc payloadDigestFromHex*(hex: string): PrefixIdBytes =
  let d = hexToDigest(hex)
  for i in 0 ..< 32:
    result[i] = d[i]
