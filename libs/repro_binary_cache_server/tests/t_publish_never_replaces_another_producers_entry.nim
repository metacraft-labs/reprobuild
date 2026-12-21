## A publish never replaces an entry another producer published, and
## replaces its own producer's entry only by naming the manifest it replaces.
##
## Binary-Caches.md §"An entry is not replaced by another producer". Before
## this rule `storeManifest` renamed every validly signed, allowlisted
## publish over whatever manifest the entry key held, so any one allowlisted
## key could rewrite every entry in the cache, other producers' included,
## and the store kept no trace of what it displaced.
##
## Cases:
##   * another producer's publish over an existing entry is refused, the
##     stored manifest is unchanged and its payload is not stored; also with
##     the allowlist enforced (the fleet cache's shape), also when it names
##     the current manifest, and over HTTP (`409`);
##   * the same producer publishing the same content again (re-signed, a
##     later time) succeeds and changes nothing, and restores a payload the
##     soft cap evicted;
##   * the same producer publishing different content is refused unless it
##     names the BLAKE3 of the current envelope; a wrong name is refused; the
##     right one replaces it and keeps the old envelope under `replaced/`;
##   * a publish that names a manifest to replace where the entry has none is
##     refused;
##   * an entry whose stored manifest cannot be decoded is not replaced.
##
## Falsifier: drop the `existingEntryDecision` call from
## `handlePublishWithOutcome` (store every publish, as before) and the
## refusal cases turn red: the other producer's manifest is stored.
##
## Real files, a real server state, real ECDSA-signed manifests and, for the
## HTTP case, the real server on a loopback port; no mocks.

import std/[asyncdispatch, httpclient, httpcore, os, random, strutils,
            tempfiles, unittest]

import ../src/repro_binary_cache_server/types
import ../src/repro_binary_cache_server/key
import ../src/repro_binary_cache_server/manifest_codec
import ../src/repro_binary_cache_server/index
import ../src/repro_binary_cache_server/server
import repro_local_store
import ../../repro_peer_cache/src/repro_peer_cache/auth as peerAuth
import ../../blake3/src/blake3

proc payloadBytes(seed: int): seq[byte] =
  result = newSeq[byte](97)
  for i in 0 ..< result.len:
    result[i] = byte((i * 31 + seed * 7 + 1) and 0xff)

proc signedManifest(kp: PeerKeypair; payload: openArray[byte];
                    createdAt = 1_750_000_000'i64): BinaryCacheManifest =
  ## One fixed entry key (the identity does not depend on the payload), so
  ## every manifest built here names the same entry.
  let d = blake3.digest(payload)
  var digest: Blake3Hash
  for i in 0 ..< 32:
    digest[i] = d[i]
  result = BinaryCacheManifest(
    formatVersion: BinaryCacheFormatVersion,
    entryKey: CacheEntryKey(packageName: "no-replace-probe",
      packageVersion: "1",
      platform: PlatformTriple(cpu: "x86_64", os: "windows", abi: "",
        libcVariant: ""),
      toolchain: ToolchainIdentity(name: "t", version: "1"),
      providerRevision: "r"),
    payloads: @[PayloadObject(kind: pkPrefixArchive, compression: ckNone,
      declaredSize: uint64(payload.len), uncompressedSize: uint64(payload.len),
      digest: digest, name: "prefix.rbcarc")],
    realizedPrefixDigest: digest,
    relocationPolicy: rpOptional,
    createdAtUnix: createdAt)
  signManifest(kp, result)

proc requestFor(m: BinaryCacheManifest; payload: seq[byte];
                replace = ""): PublishRequest =
  PublishRequest(manifestBytes: encodeManifest(m), payloadBlocks: @[payload],
    replaceManifestDigestHex: replace)

proc digestOf(payload: openArray[byte]): PrefixIdBytes =
  let d = blake3.digest(payload)
  for i in 0 ..< 32:
    result[i] = d[i]

proc keyHex(m: BinaryCacheManifest): string = cacheEntryKeyHex(m.entryKey)

proc storedEnvelope(s: BinaryCacheServerState; hex: string): string =
  readFile(manifestPathFor(s, hex))

proc postPublish(base: string; m: BinaryCacheManifest; payload: seq[byte];
                 replace = ""): Future[(HttpCode, string, string)] {.async.} =
  let boundary = "----RBC-no-replace-" & $rand(999_999)
  var body = "--" & boundary & "\r\n" &
    "Content-Disposition: form-data; name=\"manifest\"\r\n\r\n"
  for b in encodeManifest(m): body.add(char(b))
  body.add("\r\n--" & boundary & "\r\n" &
    "Content-Disposition: form-data; name=\"payload\"\r\n\r\n")
  for b in payload: body.add(char(b))
  body.add("\r\n--" & boundary & "--\r\n")
  let client = newAsyncHttpClient()
  defer: client.close()
  client.headers["Content-Type"] = "multipart/form-data; boundary=" & boundary
  if replace.len > 0:
    client.headers["X-Repro-Replace-Manifest"] = replace
  let resp = await client.request(base & "/publish", HttpPost, body)
  let outcome =
    if resp.headers.hasKey("X-Repro-Publish-Outcome"):
      $resp.headers["X-Repro-Publish-Outcome"]
    else: ""
  return (resp.code, await resp.body, outcome)

proc getManifestBytes(base, hex: string): Future[string] {.async.} =
  let client = newAsyncHttpClient()
  defer: client.close()
  return await client.getContent(base & "/manifests/" & hex)

template withServer(body: untyped) =
  let root {.inject.} = createTempDir("rbc-no-replace-", "")
  defer: removeDir(root)
  let s {.inject.} = openBinaryCacheServer(root, softCapBytes = 0,
    hardCapBytes = 0)
  defer: close(s)
  body

suite "a publish never replaces another producer's entry":

  test "another producer's publish is refused and changes nothing":
    withServer:
      let a = peerAuth.generateKeypair()
      let b = peerAuth.generateKeypair()
      let first = payloadBytes(1)
      let theirs = payloadBytes(2)
      let ma = signedManifest(a, first)
      check handlePublishWithOutcome(s, requestFor(ma, first)).outcome ==
        poStored
      let hex = keyHex(ma)
      let before = storedEnvelope(s, hex)
      let mb = signedManifest(b, theirs, createdAt = 1_750_000_100)
      check keyHex(mb) == hex
      expect PublishConflictError:
        discard handlePublish(s, requestFor(mb, theirs))
      check storedEnvelope(s, hex) == before
      check loadManifest(s, hex).producerPubKey == a.publicKey
      # Refused before any payload byte was stored.
      check not payloadExists(s, digestOf(theirs))
      check not dirExists(root / ReplacedSubdir)

  test "refused with the allowlist enforced, as on the fleet cache":
    withServer:
      let a = peerAuth.generateKeypair()
      let b = peerAuth.generateKeypair()
      addAllowedSigner(s, a.publicKey)
      addAllowedSigner(s, b.publicKey)
      check publishAllowlistEnforced(s)
      let first = payloadBytes(3)
      let ma = signedManifest(a, first)
      discard handlePublish(s, requestFor(ma, first))
      let before = storedEnvelope(s, keyHex(ma))
      let theirs = payloadBytes(4)
      expect PublishConflictError:
        discard handlePublish(s, requestFor(signedManifest(b, theirs), theirs))
      check storedEnvelope(s, keyHex(ma)) == before

  test "another producer cannot replace an entry by naming its manifest":
    withServer:
      let a = peerAuth.generateKeypair()
      let b = peerAuth.generateKeypair()
      let first = payloadBytes(5)
      let ma = signedManifest(a, first)
      discard handlePublish(s, requestFor(ma, first))
      let hex = keyHex(ma)
      let before = storedEnvelope(s, hex)
      let named = manifestEnvelopeDigestHex(before.toOpenArrayByte(0,
        before.high))
      let theirs = payloadBytes(6)
      expect PublishConflictError:
        discard handlePublish(s, requestFor(signedManifest(b, theirs), theirs,
          replace = named))
      check storedEnvelope(s, hex) == before

  test "another producer publishing the SAME payload is refused too":
    # The signer is what a consumer trusts, so even identical bytes under
    # another producer's signature would change who vouches for the entry.
    withServer:
      let a = peerAuth.generateKeypair()
      let b = peerAuth.generateKeypair()
      let payload = payloadBytes(7)
      let ma = signedManifest(a, payload)
      discard handlePublish(s, requestFor(ma, payload))
      let before = storedEnvelope(s, keyHex(ma))
      expect PublishConflictError:
        discard handlePublish(s, requestFor(signedManifest(b, payload),
          payload))
      check storedEnvelope(s, keyHex(ma)) == before

  test "the same producer's identical republish succeeds and changes nothing":
    withServer:
      let a = peerAuth.generateKeypair()
      let payload = payloadBytes(8)
      let ma = signedManifest(a, payload)
      discard handlePublish(s, requestFor(ma, payload))
      let hex = keyHex(ma)
      let before = storedEnvelope(s, hex)
      let mtimeBefore = getLastModificationTime(manifestPathFor(s, hex))
      # Re-signed later: only the time and the signature differ.
      let again = signedManifest(a, payload, createdAt = 1_750_009_999)
      check encodeManifest(again) != encodeManifest(ma)
      let r = handlePublishWithOutcome(s, requestFor(again, payload))
      check r.outcome == poUnchanged
      check keyHex(r.manifest) == hex
      check storedEnvelope(s, hex) == before
      check getLastModificationTime(manifestPathFor(s, hex)) == mtimeBefore
      check loadManifest(s, hex).createdAtUnix == 1_750_000_000'i64

  test "an identical republish restores a payload the soft cap evicted":
    withServer:
      let a = peerAuth.generateKeypair()
      let payload = payloadBytes(9)
      let ma = signedManifest(a, payload)
      discard handlePublish(s, requestFor(ma, payload))
      let before = storedEnvelope(s, keyHex(ma))
      removeFile(s.store.casPath(digestOf(payload)))
      check not payloadExists(s, digestOf(payload))
      check handlePublishWithOutcome(s, requestFor(signedManifest(a, payload,
        createdAt = 1_750_000_500), payload)).outcome == poUnchanged
      check payloadExists(s, digestOf(payload))
      check storedEnvelope(s, keyHex(ma)) == before

  test "the same producer's different content is refused unless it names the manifest":
    withServer:
      let a = peerAuth.generateKeypair()
      let first = payloadBytes(10)
      let ma = signedManifest(a, first)
      discard handlePublish(s, requestFor(ma, first))
      let hex = keyHex(ma)
      let before = storedEnvelope(s, hex)
      let next = payloadBytes(11)
      let mNext = signedManifest(a, next, createdAt = 1_750_000_200)
      # Not named: refused, nothing stored.
      expect PublishConflictError:
        discard handlePublish(s, requestFor(mNext, next))
      check storedEnvelope(s, hex) == before
      check not payloadExists(s, digestOf(next))
      # Named wrongly: refused.
      expect PublishConflictError:
        discard handlePublish(s, requestFor(mNext, next,
          replace = repeat('0', 64)))
      check storedEnvelope(s, hex) == before
      # Named rightly (either spelling): replaced, and the old envelope kept.
      let named = "blake3:" & manifestEnvelopeDigestHex(
        before.toOpenArrayByte(0, before.high))
      let r = handlePublishWithOutcome(s, requestFor(mNext, next,
        replace = named))
      check r.outcome == poReplaced
      check loadManifest(s, hex).payloads[0].digest == mNext.payloads[0].digest
      let kept = replacedManifestPathFor(s, hex, named["blake3:".len .. ^1])
      check fileExists(kept)
      check readFile(kept) == before
      check payloadExists(s, digestOf(next))

  test "naming a manifest to replace where the entry has none is refused":
    withServer:
      let a = peerAuth.generateKeypair()
      let payload = payloadBytes(12)
      let ma = signedManifest(a, payload)
      expect PublishConflictError:
        discard handlePublish(s, requestFor(ma, payload,
          replace = repeat('a', 64)))
      check not manifestExists(s, keyHex(ma))
      check not payloadExists(s, digestOf(payload))

  test "an entry whose manifest cannot be decoded is not replaced":
    withServer:
      let a = peerAuth.generateKeypair()
      let payload = payloadBytes(13)
      let ma = signedManifest(a, payload)
      let path = manifestPathFor(s, keyHex(ma))
      createDir(parentDir(path))
      writeFile(path, "not a manifest")
      expect PublishConflictError:
        discard handlePublish(s, requestFor(ma, payload))
      check readFile(path) == "not a manifest"

  test "over HTTP: 409 for another producer, the outcome header otherwise":
    randomize()
    withServer:
      let srv = newBinaryCacheHttpServer(s)
      waitFor srv.start("127.0.0.1:0")
      defer: close(srv)
      let base = "http://127.0.0.1:" & $srv.listenPort.int
      let a = peerAuth.generateKeypair()
      let b = peerAuth.generateKeypair()
      let first = payloadBytes(14)
      let ma = signedManifest(a, first)
      let hex = keyHex(ma)
      let (c1, _, o1) = waitFor postPublish(base, ma, first)
      check c1 == Http200
      check o1 == "stored"
      let before = waitFor getManifestBytes(base, hex)
      let theirs = payloadBytes(15)
      let (c2, msg2, _) = waitFor postPublish(base, signedManifest(b, theirs), theirs)
      check c2 == Http409
      check "another producer" in msg2
      check (waitFor getManifestBytes(base, hex)) == before
      let (c3, _, o3) = waitFor postPublish(base, signedManifest(a, first,
        createdAt = 1_750_000_300), first)
      check c3 == Http200
      check o3 == "unchanged"
      let next = payloadBytes(16)
      let mNext = signedManifest(a, next, createdAt = 1_750_000_400)
      let (c4, _, _) = waitFor postPublish(base, mNext, next)
      check c4 == Http409
      let named = manifestEnvelopeDigestHex(before.toOpenArrayByte(0,
        before.high))
      let (c5, _, o5) = waitFor postPublish(base, mNext, next, replace = named)
      check c5 == Http200
      check o5 == "replaced"
      check (waitFor getManifestBytes(base, hex)) != before
