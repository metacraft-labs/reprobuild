## ReproOS-Generations-And-Foreign-Packages A2 — HTTP server.
##
## REST surface per ``Binary-Caches.md`` + the A2 milestone spec:
##
##   * ``GET /cache-info``       — SSZ-encoded ``CacheInfoRecord``.
##   * ``GET /manifests/<hex>``  — raw manifest envelope; 404 for an
##                                 entry the soft-cap sweep evicted a
##                                 payload of, naming the manifest kept
##                                 (``X-Repro-Evicted-Manifest``).
##   * ``GET /payloads/<hex>``   — raw CAS payload bytes.
##   * ``POST /publish``         — signed multipart: manifest +
##                                 zero or more payload object bytes.
##                                 Server verifies the manifest's
##                                 ECDSA-P256 signature, content-hashes
##                                 every attached payload against the
##                                 declared digest, and rejects on
##                                 mismatch.
##   * ``GET /healthz``          — always 200 "ok" so systemd /
##                                 integration tests can probe liveness.
##
## v1 ships as HTTP (the "promote to HTTPS" item is documented in the
## operator handbook as a follow-up; the threat model is single-tenant
## workstation localhost + WSL/loopback). The HTTP layer is layered on
## top of Nim std/asynchttpserver — the same primitive
## ``libs/repro_peer_cache/src/repro_peer_cache/metrics.nim`` already
## uses for its scrape endpoint.
##
## ## Multipart parsing
##
## ``POST /publish`` uses a minimal multipart parser purpose-built for
## the two-or-three-part shape the v1 publish path needs. The boundary
## is taken from the ``Content-Type`` header; each part starts with a
## ``Content-Disposition: form-data; name="<key>"`` line. Recognised
## keys:
##
##   * ``manifest`` — exactly one; the SSZ envelope bytes.
##   * ``payload`` — zero or more; one per ``PayloadObject`` declared
##                   by the manifest. Order does not matter; the server
##                   re-hashes each part and matches it against the
##                   manifest's declared digests.
##
## Header parsing is RFC 7578-strict on the boundary delimiter only;
## arbitrary header attributes inside the parts are tolerated.

import std/[asyncdispatch, asynchttpserver, asyncnet, httpcore, net, options,
            os, sets, strutils, tables, uri]

import repro_local_store

import ./types
import ./key
import ./manifest_codec
import ./index
import ./sentinel

const
  ManifestContentType* = "application/octet-stream"
  PayloadContentType* = "application/octet-stream"
  CacheInfoContentType* = "application/octet-stream"
  MultipartBoundaryPrefix = "----RBC-"

type
  PublishRequest* = object
    manifestBytes*: seq[byte]
    payloadBlocks*: seq[seq[byte]]
    replaceManifestDigestHex*: string
      ## Set from the ``X-Repro-Replace-Manifest`` header: the BLAKE3 of the
      ## manifest envelope this publish is meant to replace. Empty for an
      ## ordinary publish, which never replaces an entry with different
      ## content (``handlePublish``).

  PublishOutcome* = enum
    poStored      ## the entry had no manifest; this one is stored
    poUnchanged   ## the same producer already published the same content
    poReplaced    ## the same producer replaced its own entry, by name

  PublishConflictError* = object of CatchableError
    ## Raised by ``handlePublish`` when the entry already has a manifest the
    ## publish may not replace: another producer's, or the same producer's
    ## with different content and no matching replacement digest, or not
    ## signed after the stored one. The HTTP layer maps it to ``Http409``.
    ## Nothing is stored.

  PublishError* = object of CatchableError
    ## Raised on malformed multipart, missing manifest, or rejected
    ## signature. The HTTP layer maps each to ``Http400`` /
    ## ``Http403`` / ``Http422``.

  PublishCapacityError* = object of CatchableError
    ## Raised by ``handlePublish`` when ingesting the request's
    ## payloads would push the on-disk footprint past the hard cap
    ## (A4 P4 / Debt 2). The HTTP layer maps this to ``Http507``
    ## (Insufficient Storage). NO bytes are written to the CAS
    ## before this raises — the projection runs against the
    ## sum of ``payloadBlocks.len`` BEFORE any ``storeCasBlob``
    ## call.

  BinaryCacheHttpServer* = ref object
    state*: BinaryCacheServerState
    server*: AsyncHttpServer
    listenHost*: string
    listenPort*: Port
    running*: bool
    tlsCertFile*: string
      ## Windows-Runner-Binary-Cache-Deploy M6 — opt-in HTTPS. When BOTH
      ## ``tlsCertFile`` and ``tlsKeyFile`` are non-empty, ``start`` serves
      ## over TLS (PEM cert + key; self-signed acceptable) via a custom
      ## accept loop that TLS-wraps each accepted socket
      ## (``handshakeAsServer``) and drives the SAME ``handleRequest``
      ## routing as the plain-HTTP path. When either is empty the server
      ## stays plain-HTTP (``std/asynchttpserver``), so the existing tests
      ## and behind-NetBird use are unchanged. Requires the binary to be
      ## compiled with ``-d:ssl``; without it, enabling TLS raises at
      ## ``start`` (plain HTTP still works).
    tlsKeyFile*: string
    tlsListenSock*: AsyncSocket
      ## The listening socket for the TLS accept loop (nil in plain-HTTP
      ## mode). Held so ``close`` can tear it down.
    serveFut*: Future[void]
      ## The in-flight ``AsyncHttpServer.serve`` accept loop. Held so
      ## ``close`` can install a completion handler that swallows the
      ## ``Bad file descriptor`` (``OSError``) that the pending accept
      ## raises once the listening socket is torn down. Without this,
      ## ``asyncCheck`` would reraise that expected shutdown error into
      ## the next ``poll`` and crash an in-process caller that boots and
      ## closes the server inside a single event loop.

# ---------------------------------------------------------------------------
# Multipart parser — tight enough to debug, lax enough to accept
# whitespace variations between RFC 7578 lines.
# ---------------------------------------------------------------------------

proc indexOfBytes(buf: openArray[byte]; needle: openArray[byte];
                  startAt: int): int =
  ## Naive substring search — payloads are bounded by the publish-size
  ## limit (default 1 GiB per the operator handbook) so KMP overkill.
  if needle.len == 0 or buf.len - startAt < needle.len:
    return -1
  var i = startAt
  while i <= buf.len - needle.len:
    var j = 0
    while j < needle.len and buf[i + j] == needle[j]:
      inc j
    if j == needle.len:
      return i
    inc i
  return -1

proc indexOfCharsRange(buf: openArray[byte]; needle: string;
                       startAt: int): int =
  var nb = newSeq[byte](needle.len)
  for i, ch in needle:
    nb[i] = byte(ch)
  indexOfBytes(buf, nb, startAt)

proc parseBoundary*(contentType: string): string =
  ## Extracts ``boundary=...`` from a ``Content-Type: multipart/form-data;
  ## boundary=...`` header value. Strips quotes if present.
  let parts = contentType.split(';')
  for raw in parts:
    let p = raw.strip()
    if p.startsWith("boundary="):
      var b = p[9 .. ^1]
      if b.len >= 2 and b[0] == '"' and b[^1] == '"':
        b = b[1 ..< b.len - 1]
      return b
  raise newException(PublishError,
    "missing boundary= in Content-Type: " & contentType)

proc extractPartName(headers: string): string =
  ## Reads ``name="..."`` from the part's ``Content-Disposition`` line.
  let lower = headers.toLowerAscii()
  let idx = lower.find("content-disposition")
  if idx < 0:
    raise newException(PublishError, "multipart part missing Content-Disposition")
  let lineEnd = lower.find("\r\n", idx)
  let endPos = if lineEnd < 0: lower.len else: lineEnd
  let line = headers[idx ..< endPos]
  let nameIdx = line.toLowerAscii().find("name=")
  if nameIdx < 0:
    raise newException(PublishError, "multipart part missing name= attribute")
  var start = nameIdx + 5
  if start < line.len and line[start] == '"':
    inc start
    let endQ = line.find('"', start)
    if endQ < 0:
      raise newException(PublishError, "unterminated name=\" attribute")
    return line[start ..< endQ]
  else:
    var p = start
    while p < line.len and line[p] notin {';', ' ', '\t', '\r', '\n'}:
      inc p
    return line[start ..< p]

proc parseMultipart*(body: openArray[byte];
                     boundary: string): PublishRequest =
  ## Walks the body splitting on ``--<boundary>``. Tolerant of CRLF /
  ## LF terminators (the integration scripts use curl which always
  ## emits CRLF, but bash test fixtures sometimes use LF). The body
  ## form per RFC 7578:
  ##
  ##   --boundary\r\n
  ##   Content-Disposition: form-data; name="..."\r\n
  ##   \r\n
  ##   <part bytes>\r\n
  ##   --boundary\r\n
  ##   ...
  ##   --boundary--\r\n
  ##
  ## Parts are returned in body order.
  let openMarker = "--" & boundary
  let closeMarker = "--" & boundary & "--"
  var cursor = 0
  let firstBoundary = indexOfCharsRange(body, openMarker, 0)
  if firstBoundary < 0:
    raise newException(PublishError,
      "no boundary marker found in multipart body")
  cursor = firstBoundary + openMarker.len

  while cursor < body.len:
    # Skip CRLF / LF after the boundary marker.
    if cursor < body.len and body[cursor] == byte('\r'):
      inc cursor
    if cursor < body.len and body[cursor] == byte('\n'):
      inc cursor
    # Find the end-of-headers marker (\r\n\r\n) or (\n\n).
    let crlfBlank = indexOfCharsRange(body, "\r\n\r\n", cursor)
    let lfBlank = indexOfCharsRange(body, "\n\n", cursor)
    let blank = (
      if crlfBlank >= 0 and (lfBlank < 0 or crlfBlank <= lfBlank): crlfBlank
      else: lfBlank)
    let blankLen = if blank == crlfBlank: 4 else: 2
    if blank < 0:
      break
    var headers = newString(blank - cursor)
    for i in 0 ..< headers.len:
      headers[i] = char(body[cursor + i])
    let partName = extractPartName(headers)
    let dataStart = blank + blankLen
    # Find next boundary marker.
    let nextBoundary = indexOfCharsRange(body, openMarker, dataStart)
    if nextBoundary < 0:
      raise newException(PublishError,
        "multipart body terminated without final boundary marker")
    # Trim trailing CRLF/LF before the next boundary.
    var dataEnd = nextBoundary
    if dataEnd > dataStart and body[dataEnd - 1] == byte('\n'):
      dec dataEnd
    if dataEnd > dataStart and body[dataEnd - 1] == byte('\r'):
      dec dataEnd
    var partBytes = newSeq[byte](dataEnd - dataStart)
    for i in 0 ..< partBytes.len:
      partBytes[i] = body[dataStart + i]
    case partName
    of "manifest":
      result.manifestBytes = partBytes
    of "payload":
      result.payloadBlocks.add(partBytes)
    else:
      raise newException(PublishError,
        "unknown multipart part name: " & partName)
    # Advance cursor past the next boundary marker for the next pass.
    cursor = nextBoundary + openMarker.len
    # The closing marker is ``--boundary--``; if the next two bytes
    # after the marker are ``--``, we're done.
    if cursor + 1 < body.len and
       body[cursor] == byte('-') and body[cursor + 1] == byte('-'):
      break

# ---------------------------------------------------------------------------
# Soft-cap sweep.
# ---------------------------------------------------------------------------

const BinaryCacheMutation {.strdefine: "reproAddonMutation".} = ""
  ## The falsifying mutations this module carries (``-d:reproAddonMutation``
  ## builds only; registered in ``repro_addon/mutations``):
  ## ``bcache-pins-unresolved`` hands ``evictToSoftCap`` the pin list as
  ## read, so an entry key protects no payload; ``bcache-skips-soft-cap``
  ## never sweeps after a publish.

const PayloadUseResolutionSeconds* = 60'i64
  ## How long after a payload's recorded use another one is recorded. The
  ## store's own ``LastUseResolutionSeconds`` is a day, enough for a budget
  ## GC that keeps days of history; a cache that takes in more than its soft
  ## cap within a day would, at that resolution, record none of the uses that
  ## should tell its payloads apart and evict in the order they were written.
  ## At a minute, a payload read constantly costs one small index write per
  ## minute. The index runs in WAL mode with ``synchronous = NORMAL``, where
  ## only a checkpoint, not every commit, waits for the disk
  ## (https://www.sqlite.org/pragma.html#pragma_synchronous).

proc recordPayloadUse(s: BinaryCacheServerState; digest: PrefixIdBytes) =
  ## A client read the payload, or a producer published it again. Best
  ## effort, as every use record is: a failure is dropped, and a busy index
  ## is never waited for.
  discard s.store.touchCasBlob(digest,
    resolutionSeconds = PayloadUseResolutionSeconds)

proc enforceSoftCap*(s: BinaryCacheServerState;
                     published: seq[PayloadObject] = @[]): LruEvictionReport =
  ## Evicts the least recently used unpinned CAS payloads until the
  ## footprint is back under ``evictionPolicy.softCapBytes``
  ## (``evictToSoftCap``), and reconciles ``payloadFootprintBytes`` with
  ## what is left. A no-op when the soft cap is disabled (``0``) or not
  ## exceeded.
  ##
  ## ``published`` are the payloads of the entry whose publish runs this
  ## sweep. They are kept as if pinned, for this sweep only: the producer is
  ## about to be told the cache holds the entry. Their last use does not
  ## protect them by itself, because an entry published again may have been
  ## used too recently for another use to be recorded and still be the least
  ## recently used. An entry larger than the soft cap therefore leaves the
  ## cache over it until a later publish sweeps.
  ##
  ## The pins are re-read from ``pinListPath`` (when set) and resolved by
  ## ``resolvePins``: the pin list names binary-cache entry keys (a
  ## committed lock's ``.deb`` copies, ``repro-harvest-apt
  ## --print-pin-keys``) as well as payload digests, and the sweep keeps
  ## every payload a pinned entry's manifest lists. When the pin list
  ## cannot be read the sweep does not run: evicting without the pins
  ## would drop exactly the copies they keep.
  ##
  ## Concurrency: the server is one asynchronous event loop and this
  ## procedure does not yield, so no other handler runs during a sweep. A
  ## ``GET /payloads/<hex>`` already streaming holds its blob open
  ## (``handleGetPayload`` opens it before it answers), and on POSIX an
  ## unlinked file stays readable through an open handle, so a sweep never
  ## truncates a payload in flight; on Windows the open handle makes the
  ## unlink fail and the blob is skipped.
  result.bytesBefore = s.payloadFootprintBytes
  result.bytesAfter = s.payloadFootprintBytes
  let softCap = s.evictionPolicy.softCapBytes
  when BinaryCacheMutation == "bcache-skips-soft-cap":
    return
  if softCap <= 0 or s.payloadFootprintBytes <= softCap:
    return
  if s.pinListPath.len > 0:
    let source = loadPinSource(s.pinListPath)
    if not source.ok:
      stderr.writeLine("repro-binary-cache: soft-cap sweep skipped (" &
        source.error & "); the cache stays over its soft cap of " &
        $softCap & " bytes")
      return
    s.evictionPolicy.pins = source.pins
  var policy = s.evictionPolicy
  when BinaryCacheMutation != "bcache-pins-unresolved":
    policy.pins = resolvePins(s, s.evictionPolicy.pins)
  for payload in published:
    policy.pins.incl(payloadDigestHex(payload))
  result = evictToSoftCap(policy, s.store)
  s.payloadFootprintBytes = result.bytesAfter
  if result.evictedCount > 0 or result.bytesAfter > softCap:
    stderr.writeLine("repro-binary-cache: soft-cap sweep evicted " &
      $result.evictedCount & " payloads (" & $result.evictedBytes &
      " bytes), kept " & $result.skippedPinned & " pinned or just " &
      "published; " &
      $result.bytesAfter & " of " & $softCap & " bytes")

# ---------------------------------------------------------------------------
# Publish handler.
# ---------------------------------------------------------------------------

proc pubKeyHex(pub: PublicKeyBytes): string =
  const HexChars = "0123456789abcdef"
  for b in pub:
    result.add(HexChars[int(b shr 4) and 0x0f])
    result.add(HexChars[int(b) and 0x0f])

proc existingEntryDecision(s: BinaryCacheServerState;
                           manifest: BinaryCacheManifest;
                           req: PublishRequest): tuple[outcome: PublishOutcome,
                                                       previous: seq[byte]] =
  ## Whether ``manifest`` may be stored over the entry's current manifest
  ## (Binary-Caches.md §"An entry is not replaced by another producer").
  ## Raises ``PublishConflictError`` when it may not; nothing has been
  ## stored at that point.
  ##
  ## * No manifest: ``poStored`` (a replacement digest names nothing, so a
  ##   publish that carries one is refused).
  ## * Another producer's manifest: refused, whatever the content. One
  ##   allowlisted key must not be able to rewrite every entry the cache
  ##   holds, other producers' included.
  ## * The same producer, the same signed content (only the signing time and
  ##   the signature differ): ``poUnchanged``; the stored manifest stays.
  ## * The same producer, different content: refused unless the publish
  ##   names the BLAKE3 of the current envelope, the way an appliance
  ##   re-pin replaces its own build-action entry, and refused when it was
  ##   not signed after the current manifest; else ``poReplaced``.
  ##
  ## An entry the soft-cap sweep evicted (``entryEvicted``) is decided the
  ## same way: its manifest is still here and still says whose the key is.
  ## Its producer learns the digest to name from the 404 that
  ## ``GET /manifests/<key>`` answers (``EvictedManifestHeader``), and names
  ## it as ``evicted:<digest>`` (``EvictedManifestPrefix``). That name is
  ## refused once the entry is served again. The digest alone would not do:
  ## restoring an entry leaves its manifest as it was, so a publisher that
  ## saw the entry gone could replace what another host was just told the
  ## cache holds.
  ##
  ## The server is one event loop and nothing between this decision and
  ## ``storeManifest`` yields, so no other publish can interleave. Nor can
  ## another server's: ``openBinaryCacheServer`` lets only one have the root.
  let hex = cacheEntryKeyHex(manifest.entryKey)
  var wanted = req.replaceManifestDigestHex.strip().toLowerAscii()
  let onlyWhileEvicted = wanted.startsWith(EvictedManifestPrefix)
  if onlyWhileEvicted:
    wanted = wanted[EvictedManifestPrefix.len .. ^1]
  let named =
    if wanted.startsWith("blake3:"): wanted["blake3:".len .. ^1]
    else: wanted
  if not manifestExists(s, hex):
    if named.len > 0:
      raise newException(PublishConflictError,
        "publish refused: it names manifest blake3:" & named &
        " to replace, but entry " & hex & " has no manifest")
    return (poStored, @[])
  let previous = manifestRawBytes(s, hex)
  let current =
    try:
      decodeManifest(previous)
    except BinaryCacheCodecError as e:
      raise newException(PublishConflictError,
        "publish refused: entry " & hex & " holds a manifest that cannot " &
        "be decoded (" & e.msg & "); it is not replaced")
  if current.producerPubKey != manifest.producerPubKey:
    raise newException(PublishConflictError,
      "publish refused: entry " & hex & " is already published by " &
      "producer " & pubKeyHex(current.producerPubKey) & "; a producer " &
      "never replaces another producer's entry")
  if sameSignedContent(current, manifest):
    return (poUnchanged, previous)
  let currentDigest = manifestEnvelopeDigestHex(previous)
  if named.len == 0:
    raise newException(PublishConflictError,
      "publish refused: entry " & hex & " is already published by this " &
      "producer with different content (current manifest blake3:" &
      currentDigest & "); a replacement must name the manifest it " &
      "replaces (`repro cache publish --replace`)")
  if named != currentDigest:
    raise newException(PublishConflictError,
      "publish refused: it names manifest blake3:" & named &
      " to replace, but entry " & hex & " holds blake3:" & currentDigest)
  if onlyWhileEvicted and not entryEvicted(s, current):
    raise newException(PublishConflictError,
      "publish refused: it names manifest blake3:" & named &
      " as evicted, but entry " & hex & " is served again")
  # A replacement is newer than what it replaces: a producer that wants
  # earlier content back signs it again. Times are whole seconds, so two
  # manifests of one second have no order, and the stored one stays. The same
  # publish repeated never gets here (``poUnchanged`` above).
  if manifest.createdAtUnix <= current.createdAtUnix:
    raise newException(PublishConflictError,
      "publish refused: its manifest was signed at " &
      $manifest.createdAtUnix & ", not after the one entry " & hex &
      " holds (" & $current.createdAtUnix & "); sign it again, in a later " &
      "second, to replace that one. If that is refused too, the publisher's " &
      "clock is behind or the clock that signed the stored one was ahead")
  (poReplaced, previous)

proc handlePublishWithOutcome*(s: BinaryCacheServerState;
                               req: PublishRequest):
    tuple[manifest: BinaryCacheManifest, outcome: PublishOutcome] =
  ## Validates + ingests a publish request. Returns the decoded
  ## manifest so the HTTP layer can echo the entry-key hex back to
  ## the client, and what became of the entry's manifest.
  ##
  ## An entry that already has a manifest is decided by
  ## ``existingEntryDecision`` before any payload byte is stored.
  ##
  ## Debt 2 / A4 P4 — hard-cap rejection: BEFORE any payload bytes
  ## are written to the CAS the handler projects the post-publish
  ## footprint = ``currentFootprintBytes`` + sum(``payloadBlocks``).
  ## If the projection exceeds ``evictionPolicy.hardCapBytes`` the
  ## publish is rejected with a ``PublishCapacityError`` which the
  ## HTTP layer maps to ``Http507``. The projection is conservative:
  ## it double-counts a payload that is already in the CAS under
  ## the same digest. This is intentional — the publisher MUST
  ## still see the over-cap signal even if a deduplicated blob
  ## happens to leave the actual footprint unchanged; otherwise an
  ## attacker could trickle-publish duplicates to keep the daemon
  ## arbitrarily close to its hard cap without triggering the cap
  ## response. We document the conservativeness in
  ## ``EVICTION-POLICY.md`` and leave the dedup-aware variant for
  ## a future milestone.
  ##
  ## Soft cap: once the manifest is stored, ``enforceSoftCap`` evicts the
  ## least recently used payloads, never this entry's or a pinned one,
  ## until the footprint is back under ``evictionPolicy.softCapBytes``. A
  ## publish the hard cap would refuse runs the same sweep first, and is
  ## refused only if it still does not fit.
  if req.manifestBytes.len == 0:
    raise newException(PublishError, "publish missing manifest part")
  let manifest = decodeManifest(req.manifestBytes)
  # Signature check on the embedded producer pubkey.
  if not verifyManifest(manifest):
    raise newException(PublishError,
      "manifest signature failed verification against embedded pubkey")
  # Windows-Runner-Binary-Cache-Deploy M6 — publish AUTHORIZATION.
  # When a ``publicSigners`` allowlist is configured (non-empty), a
  # cryptographically-valid signature is NOT sufficient: the embedded
  # producer pubkey MUST be a member of the allowlist. A non-member is
  # REJECTED here — BEFORE any storeCasBlob / storeManifest call — so a
  # rejected publish leaves the on-disk store completely untouched. The
  # HTTP layer maps ``BinaryCacheSignatureError`` to ``Http403``. When
  # no allowlist is configured the server stays permissive (the v1
  # single-tenant default).
  if publishAllowlistEnforced(s) and
     manifest.producerPubKey notin s.allowedSigners.publicKeys:
    raise newException(BinaryCacheSignatureError,
      "publish rejected: producer pubkey is not in the publicSigners " &
      "allowlist (authorized signature required)")
  let hex = cacheEntryKeyHex(manifest.entryKey)
  let decision =
    try:
      existingEntryDecision(s, manifest, req)
    except PublishConflictError as e:
      # The daemon's only record of a refused overwrite: there is no other
      # audit log, and the store keeps nothing of a refused publish.
      stderr.writeLine("repro-binary-cache: " & e.msg & " (publisher " &
        pubKeyHex(manifest.producerPubKey) & ")")
      raise
  # Hard-cap projection — runs BEFORE any storeCasBlob call so a
  # rejected publish leaves nothing of its own on disk.
  if s.evictionPolicy.hardCapBytes > 0:
    var incoming: int64 = 0
    for blob in req.payloadBlocks:
      incoming += int64(blob.len)
    # An entry larger than the soft cap leaves the cache over it
    # (``enforceSoftCap``) for the next publish to sweep. That sweep comes
    # before the refusal: after it, a cache whose caps are close would
    # refuse every publish, and only a publish sweeps.
    if willExceedHardCap(s.evictionPolicy, s.payloadFootprintBytes, incoming):
      discard enforceSoftCap(s, manifest.payloads)
    let current = s.payloadFootprintBytes
    if willExceedHardCap(s.evictionPolicy, current, incoming):
      raise newException(PublishCapacityError,
        "publish rejected: hard-cap=" & $s.evictionPolicy.hardCapBytes &
        " current=" & $current & " incoming=" & $incoming &
        " (would exceed by " &
        $((current + incoming) - s.evictionPolicy.hardCapBytes) & " bytes)")
  # Verify every declared payload object has a matching attached blob.
  var attachedByDigest = initTable[Blake3Hash, seq[byte]]()
  for blob in req.payloadBlocks:
    let stored = storeCasBlobWithStatus(s.store, blob)
    let prefixDigest = stored.digest
    if stored.inserted:
      s.payloadFootprintBytes += int64(blob.len)
    else:
      s.recordPayloadUse(prefixDigest)
    var hash: Blake3Hash
    for i in 0 ..< 32:
      hash[i] = prefixDigest[i]
    attachedByDigest[hash] = blob
  for payload in manifest.payloads:
    if payload.digest notin attachedByDigest:
      raise newException(PublishError,
        "publish missing payload for declared digest " &
        payloadDigestHex(payload))
    let attached = attachedByDigest[payload.digest]
    if uint64(attached.len) != payload.declaredSize:
      raise newException(PublishError,
        "publish payload byte length mismatch for " &
        payloadDigestHex(payload) & ": declared " &
        $payload.declaredSize & ", got " & $attached.len)
  # All checks pass. Persist the manifest under
  # ``manifests/<ab>/<key>.manifest``, unless the same producer's same
  # content is already there: that manifest stays as it is, and the
  # payloads above have only restored any blob the soft cap had evicted.
  case decision.outcome
  of poUnchanged:
    discard
  of poReplaced:
    let kept = retainReplacedManifest(s, hex, decision.previous)
    discard storeManifest(s, manifest)
    stderr.writeLine("repro-binary-cache: entry " & hex & " replaced by " &
      "its producer " & pubKeyHex(manifest.producerPubKey) &
      "; the previous manifest is kept at " & kept)
  of poStored:
    discard storeManifest(s, manifest)
  # Back under the soft cap before the next request is served. The sweep
  # runs after the manifest is stored, so an entry key pinned before its
  # entry was published already protects the payloads just stored; the
  # entry's own payloads are kept by this sweep in any case.
  discard enforceSoftCap(s, manifest.payloads)
  return (manifest, decision.outcome)

proc handlePublish*(s: BinaryCacheServerState;
                    req: PublishRequest): BinaryCacheManifest =
  ## ``handlePublishWithOutcome`` for a caller that needs only the manifest.
  handlePublishWithOutcome(s, req).manifest

# ---------------------------------------------------------------------------
# HTTP routing.
# ---------------------------------------------------------------------------

const
  MaxPublishBodyBytes* = 1024 * 1024 * 1024
    ## The operator handbook permits payloads up to 1 GiB. Nim's
    ## ``AsyncHttpServer`` defaults to 8 MiB, which rejects ordinary package
    ## prefixes before the publish handler sees them.
  RoutePrefixManifests = "/manifests/"
  RoutePrefixPayloads = "/payloads/"
  RoutePrefixSentinel = "/sentinel/"
  ReplaceManifestHeader* = "x-repro-replace-manifest"
    ## On ``POST /publish``: the BLAKE3 hex of the manifest envelope the
    ## publish replaces (its producer's own, ``existingEntryDecision``);
    ## after ``EvictedManifestPrefix``, only while the entry is evicted.
  PublishOutcomeHeader* = "X-Repro-Publish-Outcome"
    ## On a ``200`` from ``POST /publish``: ``stored``, ``unchanged`` or
    ## ``replaced``.
  SentinelProducerHeader = "x-repro-producer"
  SentinelTtlHeader = "x-repro-sentinel-ttl"

proc readWholeBody(req: Request): Future[string] {.async.} =
  ## Nim's ``asynchttpserver.Request.body`` already holds the full
  ## body for ``POST`` requests with a ``Content-Length`` header that
  ## the framework read up-front. The wrapper exists so any future
  ## chunked-transfer support has one place to extend.
  result = req.body

proc handleCacheInfo(s: BinaryCacheServerState;
                     req: Request): Future[void] {.async.} =
  let bytes = encodeCacheInfo(s.info)
  var headers = newHttpHeaders()
  headers["Content-Type"] = CacheInfoContentType
  await req.respond(Http200, cast[string](bytes), headers)

proc handleGetManifest(s: BinaryCacheServerState;
                       hex: string;
                       req: Request): Future[void] {.async.} =
  if hex.len != 64:
    await req.respond(Http400, "binary-cache entry-key hex must be 64 chars")
    return
  if not manifestExists(s, hex):
    await req.respond(Http404, "manifest not found")
    return
  let bytes = manifestRawBytes(s, hex)
  # An entry whose payload the soft cap evicted is absent, not
  # present-but-unreadable. A manifest that does not decode is served as it
  # is: damage must not read as an absence.
  let evicted =
    try: entryEvicted(s, decodeManifest(bytes))
    except BinaryCacheCodecError: false
  if evicted:
    var headers = newHttpHeaders()
    headers[EvictedManifestHeader] = manifestEnvelopeDigestHex(bytes)
    await req.respond(Http404, "manifest not found: the entry was evicted",
                      headers)
    return
  var headers = newHttpHeaders()
  headers["Content-Type"] = ManifestContentType
  await req.respond(Http200, cast[string](bytes), headers)

proc handleGetPayload(s: BinaryCacheServerState;
                      hex: string;
                      req: Request): Future[void] {.async.} =
  ## Streams the CAS blob's bytes directly from disk into the client
  ## socket, avoiding the A2 baseline's whole-payload RAM buffer (the
  ## gap A2.5 closes for the throughput gate). Per the A2.5 design,
  ## payloads that can reach ~85 MiB (R5 gcc-15.2.0) must NEVER ride
  ## a ``seq[byte]`` of the same size — the substituter pipeline's
  ## headline win lives on the server keeping memory flat too.
  ##
  ## The byte format matches what ``readPayload`` would have returned;
  ## a peer that buffered against this stream sees identical bytes.
  ## Transport framing: HTTP/1.1 ``Content-Length`` (known up front
  ## from ``getFileSize``), no chunked encoding required — the file
  ## size is determined at handler entry, so we can advertise it
  ## verbatim and stream the bytes through ``client.send`` in 256 KiB
  ## frames.
  if hex.len != 64:
    await req.respond(Http400, "binary-cache payload hex must be 64 chars")
    return
  let prefixId =
    try:
      payloadDigestFromHex(hex)
    except ValueError as e:
      await req.respond(Http400, "malformed payload hex: " & e.msg)
      return
  # The blob is opened before anything is sent: a soft-cap sweep that
  # evicts it while this response streams (``enforceSoftCap``) unlinks a
  # file this handle keeps readable, and one that evicted it before is a
  # plain 404, never a 200 whose body cannot follow.
  var f: File
  if not open(f, s.store.casPath(prefixId), fmRead):
    await req.respond(Http404, "payload not found")
    return
  defer: f.close()
  s.recordPayloadUse(prefixId)
  let totalBytes = getFileSize(f)
  # Build the response prefix: status line + headers + blank.
  var prefix = "HTTP/1.1 200 OK\c\L"
  prefix.add("Content-Type: " & PayloadContentType & "\c\L")
  prefix.add("Content-Length: ")
  prefix.add($totalBytes)
  prefix.add("\c\L\c\L")
  await req.client.send(prefix)
  # Stream the body in 256 KiB frames straight from disk. Per the
  # A2.5 spec § Architecture, we want the receive-side pipeline to
  # observe bytes as they cross the wire, not as one big buffer.
  const FrameBytes = 262144
  var buf = newString(FrameBytes)
  var remaining = totalBytes
  while remaining > 0:
    let want = int(min(int64(FrameBytes), remaining))
    let n = f.readBuffer(addr buf[0], want)
    if n <= 0:
      # File truncated under us. The client will see Content-Length
      # mismatch on its end. Abort the body here; there's no clean
      # way to retract the headers.
      break
    await req.client.send(buf[0 ..< n])
    remaining -= int64(n)

proc producerIdFor(req: Request; fallback: string): string

proc handlePublishHttp(s: BinaryCacheServerState;
                       req: Request): Future[void] {.async.} =
  let ct =
    if req.headers.hasKey("content-type"): $req.headers["content-type"]
    else: ""
  if not ct.toLowerAscii().contains("multipart/form-data"):
    await req.respond(Http400,
      "POST /publish requires multipart/form-data, got " & ct)
    return
  let boundary =
    try:
      parseBoundary(ct)
    except PublishError as e:
      await req.respond(Http400, e.msg)
      return
  let body = await readWholeBody(req)
  let bytes = cast[seq[byte]](body)
  var parsed =
    try:
      parseMultipart(bytes, boundary)
    except PublishError as e:
      await req.respond(Http400, e.msg)
      return
  if req.headers.hasKey(ReplaceManifestHeader):
    parsed.replaceManifestDigestHex = $req.headers[ReplaceManifestHeader]
  try:
    let (manifest, outcome) = handlePublishWithOutcome(s, parsed)
    let hex = cacheEntryKeyHex(manifest.entryKey)
    # Auto-release any sentinel the publishing producer was holding
    # for this entry. The producer self-identifies via the same
    # ``X-Repro-Producer`` header the sentinel POST used. Absent
    # header is tolerated — the sentinel will be reaped by the
    # sweeper on TTL expiry.
    let peer =
      try: $getPeerAddr(req.client)[0]
      except CatchableError: "anonymous"
    let producer = producerIdFor(req, peer)
    if producer.len > 0:
      discard releaseSentinelIfHeldBy(s, hex, producer)
    var headers = newHttpHeaders()
    headers["Content-Type"] = "text/plain; charset=utf-8"
    headers[PublishOutcomeHeader] =
      case outcome
      of poStored: "stored"
      of poUnchanged: "unchanged"
      of poReplaced: "replaced"
    await req.respond(Http200, hex & "\n", headers)
  except PublishConflictError as e:
    var headers = newHttpHeaders()
    headers["Content-Type"] = "text/plain; charset=utf-8"
    await req.respond(Http409, e.msg & "\n", headers)
  except PublishCapacityError as e:
    # Map the hard-cap rejection to 507 Insufficient Storage. The
    # producer's retry logic sees a structured signal it can act on
    # (e.g. trim its publishing batch or escalate to the operator).
    var headers = newHttpHeaders()
    headers["Content-Type"] = "text/plain; charset=utf-8"
    await req.respond(Http507, e.msg & "\n", headers)
  except PublishError as e:
    await req.respond(Http422, e.msg)
  except BinaryCacheCodecError as e:
    await req.respond(Http400, "manifest codec error: " & e.msg)
  except BinaryCacheSignatureError as e:
    await req.respond(Http403, e.msg)

# ---------------------------------------------------------------------------
# In-flight sentinel handlers (A4 P1).
# ---------------------------------------------------------------------------

proc parseSentinelKey(path: string): string =
  ## Strips the ``/sentinel/`` prefix + any trailing slash and returns
  ## the entry-key hex. Returns the empty string on a missing key.
  if not path.startsWith(RoutePrefixSentinel):
    return ""
  var k = path[RoutePrefixSentinel.len .. ^1]
  while k.len > 0 and k[^1] == '/':
    k.setLen(k.len - 1)
  return k

proc producerIdFor(req: Request; fallback: string): string =
  ## The A4 sentinel protocol identifies producers via an opaque header
  ## (``X-Repro-Producer``). When absent we fall back to the client's
  ## peer-addr so a misbehaving producer can't squat on an entry by
  ## omitting the header — the next claim from a different peer takes
  ## over once the original's TTL expires.
  if req.headers.hasKey(SentinelProducerHeader):
    return ($req.headers[SentinelProducerHeader]).strip()
  return fallback

proc parseTtlFromHeader(req: Request): uint32 =
  ## Reads the ``X-Repro-Sentinel-TTL`` header. Falls back to the
  ## ``DefaultSentinelTtlSeconds`` when absent / malformed. Caps the
  ## TTL at 86400 (24h) so a misbehaving producer can't pin an entry
  ## indefinitely.
  if req.headers.hasKey(SentinelTtlHeader):
    let raw = ($req.headers[SentinelTtlHeader]).strip()
    if raw.len > 0:
      try:
        let v = parseInt(raw)
        if v <= 0:
          return DefaultSentinelTtlSeconds
        if v > 86400:
          return 86400'u32
        return uint32(v)
      except ValueError:
        discard
  return DefaultSentinelTtlSeconds

proc handleSentinelGet(s: BinaryCacheServerState;
                       hex: string;
                       req: Request): Future[void] {.async.} =
  if hex.len != 64:
    await req.respond(Http400, "sentinel entry-key hex must be 64 chars")
    return
  let now = nowUnix()
  let prior = loadSentinelIfExists(s, hex)
  if not prior.ok:
    await req.respond(Http404, "no sentinel for entry-key")
    return
  if isExpired(prior.rec, now):
    # Lazy sweep: an expired record is observably "absent" — drop it
    # so the next POST starts clean.
    removeSentinel(s, hex)
    await req.respond(Http404, "sentinel expired")
    return
  let remaining = remainingSeconds(prior.rec, now)
  var headers = newHttpHeaders()
  headers["Content-Type"] = "text/plain; charset=utf-8"
  headers["X-Repro-Sentinel-Producer"] = prior.rec.producer
  headers["X-Repro-Sentinel-Ttl-Remaining"] = $remaining
  await req.respond(Http200, $remaining & "\n", headers)

proc handleSentinelPost(s: BinaryCacheServerState;
                        hex: string;
                        req: Request): Future[void] {.async.} =
  if hex.len != 64:
    await req.respond(Http400, "sentinel entry-key hex must be 64 chars")
    return
  let peer =
    try: $getPeerAddr(req.client)[0]
    except CatchableError: "anonymous"
  let producer = producerIdFor(req, peer)
  if producer.len == 0:
    await req.respond(Http400, "sentinel claim missing producer id")
    return
  let ttl = parseTtlFromHeader(req)
  let outcome = claimSentinel(s, hex, producer, ttl)
  case outcome
  of scClaimed:
    var headers = newHttpHeaders()
    headers["Content-Type"] = "text/plain; charset=utf-8"
    await req.respond(Http201, "claimed\n", headers)
  of scRefreshed:
    var headers = newHttpHeaders()
    headers["Content-Type"] = "text/plain; charset=utf-8"
    await req.respond(Http200, "refreshed\n", headers)
  of scAlreadyClaimed:
    await req.respond(Http409, "sentinel already claimed by another producer")

proc handleSentinelDelete(s: BinaryCacheServerState;
                          hex: string;
                          req: Request): Future[void] {.async.} =
  if hex.len != 64:
    await req.respond(Http400, "sentinel entry-key hex must be 64 chars")
    return
  releaseSentinel(s, hex)
  await req.respond(Http200, "released\n")

proc handleRequest*(srv: BinaryCacheHttpServer;
                    req: Request): Future[void] {.async.} =
  if not srv.running:
    return
  let path = req.url.path
  case req.reqMethod
  of HttpGet:
    case path
    of "/cache-info":
      await handleCacheInfo(srv.state, req)
    of "/healthz":
      await req.respond(Http200, "ok")
    else:
      if path.startsWith(RoutePrefixManifests):
        let hex = path[RoutePrefixManifests.len .. ^1]
        await handleGetManifest(srv.state, hex, req)
      elif path.startsWith(RoutePrefixPayloads):
        let hex = path[RoutePrefixPayloads.len .. ^1]
        await handleGetPayload(srv.state, hex, req)
      elif path.startsWith(RoutePrefixSentinel):
        let hex = parseSentinelKey(path)
        await handleSentinelGet(srv.state, hex, req)
      else:
        await req.respond(Http404, "no such route")
  of HttpPost:
    case path
    of "/publish":
      await handlePublishHttp(srv.state, req)
    else:
      if path.startsWith(RoutePrefixSentinel):
        let hex = parseSentinelKey(path)
        await handleSentinelPost(srv.state, hex, req)
      else:
        await req.respond(Http404, "no such route")
  of HttpDelete:
    if path.startsWith(RoutePrefixSentinel):
      let hex = parseSentinelKey(path)
      await handleSentinelDelete(srv.state, hex, req)
    else:
      await req.respond(Http404, "no such route")
  else:
    await req.respond(Http405, "method not allowed")

# ---------------------------------------------------------------------------
# Lifecycle.
# ---------------------------------------------------------------------------

proc newBinaryCacheHttpServer*(state: BinaryCacheServerState): BinaryCacheHttpServer =
  BinaryCacheHttpServer(
    state: state,
    server: newAsyncHttpServer(maxBody = MaxPublishBodyBytes),
    running: false)

proc parseListenAddr*(addrSpec: string): (string, Port) =
  ## Parses ``host:port`` strings — the same convention metrics.nim
  ## uses. Defaults to 0.0.0.0 if host is empty.
  let idx = addrSpec.rfind(':')
  if idx < 0:
    raise newException(ValueError,
      "binary-cache listen addr must be host:port, got " & addrSpec)
  let host = if idx == 0: "0.0.0.0" else: addrSpec[0 ..< idx]
  let port = Port(parseInt(addrSpec[idx + 1 .. ^1]))
  (host, port)

proc sweeperLoop(srv: BinaryCacheHttpServer) {.async.} =
  ## Background sentinel-eviction tick. Wakes every
  ## ``SweepIntervalMs`` and drops every on-disk sentinel whose TTL
  ## has elapsed. The lazy ``GET /sentinel/<key>`` path also evicts on
  ## demand; this loop is the durable safety net for the case where a
  ## producer crashes between claim + publish and no client polls in
  ## the meantime.
  while srv.running:
    await sleepAsync(SweepIntervalMs)
    if not srv.running:
      break
    {.cast(gcsafe).}:
      try:
        discard sweepExpiredSentinels(srv.state)
      except CatchableError as e:
        stderr.writeLine("sentinel sweep failed: " & e.msg)

proc tlsEnabled*(srv: BinaryCacheHttpServer): bool =
  ## True when the server is configured to serve over HTTPS — i.e. both
  ## a TLS cert and key path are set. See ``tlsCertFile``.
  srv.tlsCertFile.len > 0 and srv.tlsKeyFile.len > 0

# ---------------------------------------------------------------------------
# HTTPS transport (Windows-Runner-Binary-Cache-Deploy M6).
#
# ``std/asynchttpserver`` has no TLS support and its accept loop /
# request parser are not injectable (the listening socket + the
# ``processClient`` parser are private). So the HTTPS path runs a small
# purpose-built accept loop: it opens its own ``AsyncSocket``, and for
# each accepted connection TLS-wraps it with ``handshakeAsServer`` and
# then parses one-or-more HTTP/1.1 requests, constructing the SAME
# ``asynchttpserver.Request`` object the plain path uses so 100% of the
# routing + handlers (``handleRequest``) are shared. Only the transport
# differs. Requires ``-d:ssl``.
# ---------------------------------------------------------------------------

when defined(ssl):
  import std/[parseutils, nativesockets]

  proc recvHttpLine(client: AsyncSocket): Future[string] {.async.} =
    ## Reads a single CRLF/LF-terminated line off the (TLS) socket, one
    ## byte at a time. Returns the line WITHOUT the terminator. An empty
    ## string is returned both for a bare blank line and for a peer
    ## close — the caller distinguishes via a separate EOF signal.
    var line = ""
    while true:
      let ch = await client.recv(1)
      if ch.len == 0:
        return line          # peer closed
      if ch == "\n":
        if line.len > 0 and line[^1] == '\r':
          line.setLen(line.len - 1)
        return line
      line.add(ch)
      if line.len > 65536:
        raise newException(ValueError, "HTTP header line exceeds 64 KiB")

  proc serveTlsConnection(srv: BinaryCacheHttpServer;
                          client: AsyncSocket;
                          address: string) {.async.} =
    ## Parses and services HTTP/1.1 requests on an already-TLS-wrapped
    ## socket until the peer closes or a request is non-keep-alive.
    ## Mirrors the essential parts of ``asynchttpserver``'s private
    ## ``processRequest`` (request line, headers, Content-Length body)
    ## and dispatches through the shared ``handleRequest``.
    try:
      while srv.running:
        # Request line: METHOD SP TARGET SP HTTP/x.y
        var reqLine = ""
        # Skip leading blank lines per RFC 7230 §3.5.
        for _ in 0 .. 2:
          reqLine = await recvHttpLine(client)
          if reqLine.len > 0:
            break
        if reqLine.len == 0:
          break            # peer closed / no request
        var req = Request(client: client, hostname: address,
                          headers: newHttpHeaders())
        let parts = reqLine.split(' ')
        if parts.len < 3:
          await req.respond(Http400, "malformed request line")
          break
        case parts[0]
        of "GET": req.reqMethod = HttpGet
        of "POST": req.reqMethod = HttpPost
        of "HEAD": req.reqMethod = HttpHead
        of "PUT": req.reqMethod = HttpPut
        of "DELETE": req.reqMethod = HttpDelete
        of "PATCH": req.reqMethod = HttpPatch
        of "OPTIONS": req.reqMethod = HttpOptions
        else:
          await req.respond(Http400, "unsupported method: " & parts[0])
          break
        try:
          parseUri(parts[1], req.url)
        except ValueError:
          await req.respond(Http400, "malformed request target")
          break
        # Headers.
        var contentLength = 0
        var keepAlive = true    # HTTP/1.1 default
        while true:
          let hline = await recvHttpLine(client)
          if hline.len == 0:
            break               # end of headers
          let colon = hline.find(':')
          if colon < 0:
            continue
          let name = hline[0 ..< colon].strip()
          let value = hline[colon + 1 .. ^1].strip()
          req.headers[name] = value
          let lname = name.toLowerAscii()
          if lname == "content-length":
            discard parseSaturatedNatural(value, contentLength)
          elif lname == "connection":
            if value.toLowerAscii().contains("close"):
              keepAlive = false
        # Body (Content-Length only; the publish path always sends one).
        if contentLength > MaxPublishBodyBytes:
          await req.respond(Http413, "request body exceeds 1 GiB limit")
          break
        if contentLength > 0:
          var body = ""
          while body.len < contentLength:
            let chunk = await client.recv(contentLength - body.len)
            if chunk.len == 0:
              break
            body.add(chunk)
          req.body = body
        # Dispatch through the shared router.
        await handleRequest(srv, req)
        if not keepAlive:
          break
    except CatchableError as e:
      # A client that drops mid-handshake / mid-request is routine on a
      # public HTTPS endpoint — log at debug granularity, never crash the
      # accept loop.
      stderr.writeLine("repro-binary-cache TLS connection error: " & e.msg)
    finally:
      try: client.close() except CatchableError: discard

  proc serveTls(srv: BinaryCacheHttpServer; host: string;
                port: Port) {.async.} =
    ## The HTTPS accept loop. Binds a fresh listening socket, wraps each
    ## accepted connection with the server-side TLS context, and hands it
    ## to ``serveTlsConnection``.
    if not fileExists(srv.tlsCertFile):
      raise newException(IOError,
        "repro-binary-cache TLS cert not found: " & srv.tlsCertFile)
    if not fileExists(srv.tlsKeyFile):
      raise newException(IOError,
        "repro-binary-cache TLS key not found: " & srv.tlsKeyFile)
    let ctx = net.newContext(verifyMode = CVerifyNone,
                             certFile = srv.tlsCertFile,
                             keyFile = srv.tlsKeyFile)
    let listenSock = newAsyncSocket()
    listenSock.setSockOpt(OptReuseAddr, true)
    listenSock.bindAddr(port, host)
    listenSock.listen()
    srv.tlsListenSock = listenSock
    while srv.running:
      var accepted: tuple[address: string, client: AsyncSocket]
      try:
        accepted = await listenSock.acceptAddr()
      except CatchableError:
        # Listening socket torn down by ``close`` — expected on shutdown.
        break
      if not srv.running:
        try: accepted.client.close() except CatchableError: discard
        break
      # TLS-wrap the freshly-accepted socket + do the server handshake,
      # then service it concurrently. A per-connection failure (bad
      # handshake, plaintext probe) must not sink the accept loop.
      try:
        wrapConnectedSocket(ctx, accepted.client, handshakeAsServer)
      except CatchableError as e:
        stderr.writeLine("repro-binary-cache TLS handshake-wrap error: " & e.msg)
        try: accepted.client.close() except CatchableError: discard
        continue
      asyncCheck serveTlsConnection(srv, accepted.client, accepted.address)

proc start*(srv: BinaryCacheHttpServer; listenAddr: string) {.async.} =
  let (host, port) = parseListenAddr(listenAddr)
  srv.listenHost = host
  srv.listenPort = port
  srv.running = true
  # One-shot startup sweep so a stale sentinel from a crashed
  # pre-restart producer doesn't survive across reboots.
  {.cast(gcsafe).}:
    try:
      discard sweepExpiredSentinels(srv.state)
    except CatchableError: discard
  if srv.tlsEnabled():
    when defined(ssl):
      srv.serveFut = serveTls(srv, host, port)
      asyncCheck sweeperLoop(srv)
      return
    else:
      raise newException(ValueError,
        "repro-binary-cache: HTTPS requested (tlsCertFile/tlsKeyFile set) " &
        "but this binary was built without -d:ssl. Rebuild with SSL " &
        "support or unset the TLS cert/key to serve plain HTTP.")
  proc cb(req: Request) {.async, gcsafe.} =
    {.cast(gcsafe).}:
      await handleRequest(srv, req)
  # Bind HERE, synchronously, so a bind failure (the port taken) raises
  # out of ``start`` instead of being stored in the accept loop's future,
  # where nothing reads it and the process would report "listening" on a
  # port it never bound. Port 0 asks the kernel for a free port, which is
  # race-free; ``listenPort`` is then the port actually bound.
  srv.server.listen(port, host)
  srv.listenPort = srv.server.getPort()
  proc acceptLoop() {.async.} =
    # ``std/asynchttpserver.serve`` without its own ``listen``.
    while srv.running:
      if srv.server.shouldAcceptRequest():
        await srv.server.acceptRequest(cb)
      else:
        await sleepAsync(10)
  # Hold the accept loop's future instead of ``asyncCheck``-ing it:
  # ``close`` tears down the listening socket while this accept loop is
  # still pending, which surfaces as a ``Bad file descriptor``
  # ``OSError``. That failure is expected during shutdown, so ``close``
  # installs a handler that consumes it; ``asyncCheck`` would instead
  # reraise it into the next ``poll`` and crash an in-process caller.
  srv.serveFut = acceptLoop()
  asyncCheck sweeperLoop(srv)

proc close*(srv: BinaryCacheHttpServer) =
  if srv.isNil or not srv.running:
    return
  srv.running = false
  # Drain the pending accept loop's expected post-close failure before
  # tearing down the socket, so the event loop never reraises it.
  if not srv.serveFut.isNil and not srv.serveFut.finished:
    # Installing a no-op completion callback marks the future's
    # eventual failure as consumed, so ``asyncCheck``'s default reraise
    # path never runs for the shutdown-induced ``OSError``.
    srv.serveFut.callback = proc () = discard
  # Tear down the TLS listening socket (HTTPS mode) so the accept loop's
  # pending ``acceptAddr`` unblocks and exits.
  if not srv.tlsListenSock.isNil:
    try: srv.tlsListenSock.close() except CatchableError: discard
  try: srv.server.close() except CatchableError: discard
