## Edge cases of three content-holding stores of the peer cache:
##
## * `DiskStore`: eviction makes room for the NEW blob
##   (the store never ends above `maxBytes`), evicts the least-recently-used
##   blob first, a `load` refreshes a blob's recency, and re-storing a blob
##   already present reports `false`. Recency is set explicitly with
##   `setLastModificationTime` to distinct past times, never by sleeping.
## * `SnapshotStore`: `putBlob` refuses bytes that
##   do not hash to the claimed digest, `sweepSnapshotStore` deletes a blob
##   whose last publication is exactly `retentionSeconds` old (and not one a
##   second younger), and `fetchSnapshotBlobs` refuses a served blob whose
##   BLAKE3 is not the requested digest.
## * `SecretKey`: constructing one zeroes the
##   caller's scalar buffer, and `wipe` zeroes the still-mapped page.
##   (Wipe-on-fork is not exercised here: it needs a forked child.)
##
## No mocks: real files in a fresh temp dir, explicit clocks (`nowS`) for
## the snapshot retention boundary, an in-process fetcher closure.

import std/[asyncdispatch, options, os, strutils, tables, tempfiles, times,
            unittest]

import blake3
import repro_peer_cache/types
import repro_peer_cache/disk_store
import repro_peer_cache/snapshot_blobs
import repro_peer_cache/key_types
import repro_peer_cache/secret_key
import repro_workspace_snapshot/manifest
from repro_workspace_snapshot/git_tree import gitBlobOid

proc digestN(seed: byte): BlobDigest =
  var raw: array[32, byte]
  for i in 0 ..< 32:
    raw[i] = byte((int(seed) * 29 + i * 5 + 3) and 0xff)
  blobDigestFromBytes(raw)

proc payloadN(seed: byte; size: int): seq[byte] =
  result = newSeq[byte](size)
  for i in 0 ..< size:
    result[i] = byte((int(seed) * 11 + i) and 0xff)

proc blobFile(ds: DiskStore; d: BlobDigest): string =
  ## The documented layout: a two-hex-character shard directory, then the
  ## remaining 62 hex characters as the file name.
  let hex = $d
  ds.rootDir / hex[0 ..< 2] / hex[2 .. ^1]

proc lastUsed(ds: DiskStore; d: BlobDigest; secondsAgo: int) =
  let path = blobFile(ds, d)
  doAssert fileExists(path), "no blob file at " & path
  setLastModificationTime(path, getTime() - initDuration(seconds = secondsAgo))

proc manifestNaming(payload: seq[byte]): WorkspaceSnapshotManifest =
  WorkspaceSnapshotManifest(schema: ManifestSchema,
    primaryRepo: RepoSnapshot(repoId: "blob-edges",
      baseCommitSha: repeat('a', 40), gitTreeSha1: repeat('b', 40),
      modified: @[ModifiedFileEntry(relPath: "edited.txt", mode: ModeRegular,
        gitOid: gitBlobOid(payload), blake3Digest: blake3.digest(payload),
        size: uint64(payload.len))]))

proc fetcherServing(served: seq[byte]): SnapshotFetcher =
  ## A fetcher that answers every digest with `served`.
  result = proc(d: array[32, byte]):
      Future[Option[seq[byte]]] {.gcsafe, closure.} =
    let fut = newFuture[Option[seq[byte]]]("blob-edges fetcher")
    fut.complete(some(served))
    fut

suite "peer-cache DiskStore eviction edges":

  test "eviction for a new blob leaves room for it under maxBytes":
    let root = createTempDir("disk-edges-room-", "")
    defer: removeDir(root)
    let ds = newDiskStore(root, maxBytes = 1000'u64)
    let a = digestN(1)
    let b = digestN(2)
    let c = digestN(3)
    check ds.store(a, payloadN(1, 600))
    ds.lastUsed(a, 300)
    check ds.store(b, payloadN(2, 300))
    ds.lastUsed(b, 200)
    check ds.currentBytes == 900'u64
    # 900 + 300 > 1000: the oldest blob goes so the new one fits.
    check ds.store(c, payloadN(3, 300))
    check ds.currentBytes <= ds.maxBytes
    check ds.currentBytes == 600'u64
    check ds.evictionCount == 1'u64
    check not ds.has(a)
    check ds.has(b)
    check ds.has(c)

  test "DiskStore evicts the least-recently-used blob first":
    let root = createTempDir("disk-edges-lru-", "")
    defer: removeDir(root)
    let ds = newDiskStore(root, maxBytes = 1000'u64)
    let older = digestN(4)
    let newer = digestN(5)
    let incoming = digestN(6)
    check ds.store(older, payloadN(4, 400))
    check ds.store(newer, payloadN(5, 400))
    ds.lastUsed(older, 300)
    ds.lastUsed(newer, 200)
    check ds.store(incoming, payloadN(6, 400))
    check not ds.has(older)
    check ds.has(newer)
    check ds.has(incoming)
    check ds.evictionCount == 1'u64
    check ds.currentBytes == 800'u64

  test "loading a blob refreshes its recency so it outlives an unread one":
    let root = createTempDir("disk-edges-touch-", "")
    defer: removeDir(root)
    let ds = newDiskStore(root, maxBytes = 1000'u64)
    let read = digestN(7)
    let unread = digestN(8)
    let incoming = digestN(9)
    check ds.store(read, payloadN(7, 400))
    check ds.store(unread, payloadN(8, 400))
    ds.lastUsed(read, 300) # the older of the two by mtime...
    ds.lastUsed(unread, 200)
    let loaded = ds.load(read) # ...until it is read
    check loaded.isSome
    check loaded.get() == payloadN(7, 400)
    check ds.store(incoming, payloadN(9, 400))
    check ds.has(read)
    check not ds.has(unread)
    check ds.has(incoming)

  test "storing a blob that is already present returns false":
    let root = createTempDir("disk-edges-dup-", "")
    defer: removeDir(root)
    let ds = newDiskStore(root, maxBytes = 0'u64)
    let d = digestN(10)
    check ds.store(d, payloadN(10, 128))
    check not ds.store(d, payloadN(10, 128))
    check ds.currentBytes == 128'u64
    check ds.load(d).get() == payloadN(10, 128)

suite "peer-cache snapshot blob edges":

  test "putBlob refuses bytes whose digest does not match":
    let root = createTempDir("snap-edges-put-", "")
    defer: removeDir(root)
    let snaps = openSnapshotStore(root / "store")
    defer: snaps.close()
    let payload = @[byte 1, 2, 3, 4, 5]
    let claimed = blake3.digest(@[byte 9, 9, 9])
    expect ValueError:
      snaps.putBlob(claimed, payload)
    check not snaps.hasBlob(claimed)
    check not snaps.hasBlob(blake3.digest(payload))
    # Positive control: under its own digest the same bytes are stored.
    snaps.putBlob(blake3.digest(payload), payload)
    check snaps.hasBlob(blake3.digest(payload))

  test "a snapshot blob exactly retentionSeconds after publication is swept":
    let root = createTempDir("snap-edges-sweep-", "")
    defer: removeDir(root)
    let snaps = openSnapshotStore(root / "store")
    defer: snaps.close()
    let payload = @[byte 0x41, 0x42, 0x43]
    snaps.putBlob(blake3.digest(payload), payload)
    let m = manifestNaming(payload)
    require validateManifest(m) == ""
    let publishedAt = 1_800_000_000'i64
    let pub = snaps.publishSnapshot(m, nowS = publishedAt)
    let manifestDigest = bytes(pub.manifestDigest)
    require snaps.hasBlob(manifestDigest)
    # One second short of the retention: nothing goes.
    check snaps.sweepSnapshotStore(retentionSeconds = 100,
      nowS = publishedAt + 99) == 0
    check snaps.hasBlob(manifestDigest)
    check snaps.hasBlob(blake3.digest(payload))
    # Exactly the retention: the manifest and the blob it names go.
    check snaps.sweepSnapshotStore(retentionSeconds = 100,
      nowS = publishedAt + 100) == 2
    check not snaps.hasBlob(manifestDigest)
    check not snaps.hasBlob(blake3.digest(payload))

  test "fetchSnapshotBlobs refuses a served blob that does not hash to its digest":
    let payload = @[byte 7, 7, 7, 1]
    let m = manifestNaming(payload)
    require validateManifest(m) == ""
    let honest = waitFor fetchSnapshotBlobs(m, fetcherServing(payload))
    check honest.ok
    check honest.fetched == 1
    check honest.blobs.getOrDefault(blake3.digest(payload)) == payload
    var tampered = payload
    tampered[0] = 8
    let lied = waitFor fetchSnapshotBlobs(m, fetcherServing(tampered))
    check not lied.ok
    check "does not hash" in lied.reason
    check lied.blobs.len == 0
    check lied.fetched == 0

suite "peer-cache secret key buffer zeroing":

  test "constructing a SecretKey zeroes the caller's scalar buffer":
    var priv: PrivateKeyBytes
    for i in 0 ..< P256PrivLen:
      priv[i] = byte(i * 7 + 1)
    let original = priv
    var pub: PublicKeyBytes
    pub[0] = 0x04
    pub[1] = 0x5a
    let k = newSecretKey(priv, pub)
    check priv == default(PrivateKeyBytes)
    check k.available
    check k.publicKey == pub
    withKeypair(k, kp):
      check kp.privateKey == original
    # The keypair overload zeroes the keypair's scalar the same way.
    var kp2 = PeerKeypair(publicKey: pub, privateKey: original)
    let k2 = newSecretKey(kp2)
    check kp2.privateKey == default(PrivateKeyBytes)
    check kp2.publicKey == pub
    check k2.available

  test "wipe zeroes the key's page while it stays mapped":
    var priv: PrivateKeyBytes
    for i in 0 ..< P256PrivLen:
      priv[i] = byte(0xff - i)
    var pub: PublicKeyBytes
    pub[0] = 0x04
    let k = newSecretKey(priv, pub)
    let page = cast[ptr UncheckedArray[byte]](keyAddress(k))
    check page[0] == 0xff'u8 # the scalar is in the page before the wipe
    k.wipe()
    check not k.available
    var nonZero = 0
    for i in 0 ..< P256PrivLen:
      if page[i] != 0'u8:
        inc nonZero
    check nonZero == 0
    expect SecretKeyError:
      discard keyAddress(k)
