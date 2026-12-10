## A serialised cuckoo filter and an advertisement's digest lists arrive
## from a peer, so they are input to bound before they cost the receiver
## memory or CPU:
##
##   * `deserialize` checks the header against absolute limits — a bucket
##     cap derived from the advertisement frame limit — and checks that the
##     body the header promises is present, BEFORE it allocates the
##     filter's storage;
##   * the eviction bound (`maxKicks`) is the receiver's own; the value in
##     the header is not used;
##   * a digest repeated within one advertisement is inserted once.
##
## How "before it allocates" is observed: `getTotalMem()` is the memory the
## process's allocator has taken from the operating system, and memory the
## allocator took for a header's storage stays counted there after it is
## freed. A `deserialize` that allocated first and found the body short
## only afterwards grows it by more than 100 MiB for the 2^22-bucket probe
## below (measured). The headers with 2^32-1 buckets, and one past the cap,
## are fed only once that probe has been refused without growth: fed to a
## `deserialize` that allocates first, they would attempt allocations of
## up to 64 GiB and end the test process instead of failing a check. The
## probe runs once, when this module starts, before anything else in the
## process has freed memory the allocator could hand back to it.
##
## Only API that predates these bounds is used here, so the file compiles,
## and fails by assertion, against a library without them.

import std/[sequtils, tables, unittest]

import repro_peer_cache

{.used.}

const
  AllocationSlackBytes = 4 * 1024 * 1024
    ## Growth tolerated while a header is refused (its exception and
    ## message). The storage the probe header asks for is 32 MiB or more.
  NarrowestFingerprintBits = 4
    ## `newCuckooFilter` never builds a fingerprint narrower than this.
  ProbeBuckets = 1'u32 shl 22
    ## 2^22 buckets of 4 slots: 32 MiB of storage, a 16 MiB body at
    ## 8-bit fingerprints, and well under the bucket cap.

proc filterHeader(numBuckets: uint32; bucketSize, fingerprintBits: uint8;
                  maxKicks: uint16; count = 0'u32): seq[byte] =
  ## The 12-byte header of a serialised filter (`cuckoo.nim`, "Wire
  ## format"), little-endian.
  for shift in countup(0, 24, 8):
    result.add byte((numBuckets shr uint32(shift)) and 0xff'u32)
  result.add bucketSize
  result.add fingerprintBits
  result.add byte(maxKicks and 0xff'u16)
  result.add byte(maxKicks shr 8)
  for shift in countup(0, 24, 8):
    result.add byte((count shr uint32(shift)) and 0xff'u32)

proc bodyLen(numBuckets: uint32; bucketSize, fingerprintBits: uint8): int =
  int((uint64(numBuckets) * uint64(bucketSize) * uint64(fingerprintBits) +
    7'u64) div 8'u64)

proc withBody(header: seq[byte]; body: int): seq[byte] =
  result = header
  result.setLen(header.len + body)

type Attempt = object
  refused: bool
  message: string
  growth: int

proc attempt(bytes: seq[byte]): Attempt =
  ## Feeds `bytes` to `deserialize` and reports whether it was refused and
  ## how much the allocator took from the system meanwhile.
  let before = getTotalMem()
  try:
    discard deserialize(bytes)
  except CuckooFilterError as err:
    result.refused = true
    result.message = err.msg
  result.growth = getTotalMem() - before

proc refusedWithoutAllocating(a: Attempt): bool =
  a.refused and a.growth < AllocationSlackBytes

let headerProbe = attempt(filterHeader(ProbeBuckets, DefaultBucketSize, 8,
  DefaultMaxKicks))
  ## A 2^22-bucket header with no body at all, fed once, before anything
  ## else in this process allocates: memory a second probe could reuse
  ## would hide a pre-allocation from `getTotalMem()`.

proc bucketCap(): uint32 =
  ## The cap the receiver applies: the bucket count of the largest filter
  ## `newCuckooFilter` builds (4-slot buckets, narrowest fingerprint) whose
  ## body still fits in one advertisement frame.
  let frameLimit = int(Vocabulary[bmAdvertise].maxPayloadBytes)
  uint32(frameLimit * 8 div
    (int(DefaultBucketSize) * NarrowestFingerprintBits))

proc digestN(value: int): BlobDigest =
  var raw: array[32, byte]
  for i in 0 ..< 32:
    raw[i] = byte((value * 131 + i * 7) and 0xff)
  raw[0] = byte(value and 0xff)
  raw[1] = byte((value shr 8) and 0xff)
  blobDigestFromBytes(raw)

proc peerIdN(value: byte): PeerId =
  var raw: array[32, byte]
  for i in 0 ..< 32:
    raw[i] = byte((int(value) + 3 * i + 5) and 0xff)
  peerIdFromBytes(raw)

suite "peer-cache advertised filter bounds":
  test "a filter body shorter than its header promises is refused before storage is allocated":
    let first = headerProbe
    checkpoint "2^22-bucket header, no body: refused=" & $first.refused &
      ", allocator growth " & $first.growth & " bytes (" & first.message & ")"
    check first.refusedWithoutAllocating()
    if first.refusedWithoutAllocating():
      # The largest header the wire can express, carried with a short body
      # in an advertisement a few dozen bytes long.
      let widest = attempt(withBody(
        filterHeader(high(uint32), 16, 16, high(uint16)), 17))
      checkpoint "2^32-1-bucket header: refused=" & $widest.refused &
        ", allocator growth " & $widest.growth & " bytes (" &
        widest.message & ")"
      check widest.refusedWithoutAllocating()
    else:
      checkpoint "not feeding the 2^32-1-bucket header: a deserialize " &
        "that allocates before checking the body would attempt 64 GiB"

  test "a filter header over the bucket cap derived from the advertisement frame limit is refused with its body present":
    let cap = bucketCap()
    check cap == 1'u32 shl 24
    check headerProbe.refusedWithoutAllocating()
    if headerProbe.refusedWithoutAllocating():
      # One bucket over the cap, with its whole body: 1-slot buckets and
      # 1-bit fingerprints keep that body at 2 MiB, so only the cap itself
      # can refuse it.
      let over = attempt(withBody(filterHeader(cap + 1, 1, 1, DefaultMaxKicks),
        bodyLen(cap + 1, 1, 1)))
      checkpoint "cap + 1 buckets: refused=" & $over.refused &
        ", allocator growth " & $over.growth & " bytes (" & over.message & ")"
      check over.refusedWithoutAllocating()
      # A header within the bucket cap whose slot count (buckets times
      # slots per bucket) exceeds what the cap allows at 4-slot buckets.
      let wide = attempt(withBody(filterHeader(cap shr 1, 16, 1,
        DefaultMaxKicks), bodyLen(cap shr 1, 16, 1)))
      checkpoint "cap/2 buckets of 16 slots: refused=" & $wide.refused &
        ", allocator growth " & $wide.growth & " bytes (" & wide.message & ")"
      check wide.refusedWithoutAllocating()
      # At the cap, the same narrow geometry is accepted.
      let atCap = deserialize(withBody(filterHeader(cap, 1, 1,
        DefaultMaxKicks), bodyLen(cap, 1, 1)))
      check atCap.numBuckets == cap
    else:
      checkpoint "not feeding headers at or over the cap: a deserialize " &
        "that allocates before checking would allocate them"

  test "an ordinary serialised filter still round-trips":
    let cf = newCuckooFilter(capacity = 1000'u32, seed = 0x5eed'i64)
    var inserted: seq[array[32, byte]]
    for i in 0 ..< 100:
      let d = bytes(digestN(i))
      if cf.insert(d):
        inserted.add d
    check inserted.len == 100
    let restored = deserialize(cf.serialize())
    check restored.numBuckets == cf.numBuckets
    check restored.bucketSize == cf.bucketSize
    check restored.fingerprintBits == cf.fingerprintBits
    check restored.count == cf.count
    for d in inserted:
      check restored.query(d)

  test "the receiver's maxKicks bounds insertion whatever the filter header says":
    let cf = newCuckooFilter(capacity = 64'u32, seed = 0x6b1c'i64)
    let d = bytes(digestN(7))
    check cf.insert(d)
    var wire = cf.serialize()
    # Bytes 6..7 of the header: the sender's maxKicks.
    wire[6] = 0xff
    wire[7] = 0xff
    let restored = deserialize(wire)
    check restored.maxKicks == DefaultMaxKicks
    check restored.query(d)

  test "a digest repeated within one advertisement is inserted once":
    let registry = newPeerRegistry(peerIdN(0x01),
      initEndpoint("127.0.0.1", Port(1)))
    let peer = peerIdN(0x02)
    registry.addPeer(peer, initEndpoint("127.0.0.1", Port(40002)))
    let d = digestN(0x31)
    let e = digestN(0x32)
    registry.applyAdvertise(peer, Advertise(sequence: 1'u64,
      mode: amSnapshot, added: repeat(d, 2_000), removed: @[]))
    # A snapshot the registry could not apply leaves the peer without a
    # filter.
    let snapshotFilter = registry.entries[peer].advertised
    check not snapshotFilter.isNil
    if not snapshotFilter.isNil:
      check snapshotFilter.count == 1'u32
    registry.applyAdvertise(peer, Advertise(sequence: 2'u64,
      mode: amDelta, added: repeat(e, 2_000), removed: @[]))
    check registry.entries[peer].advertised.count == 2'u32
    check registry.findPeersWithBlob(d) == @[peer]
    check registry.findPeersWithBlob(e) == @[peer]
    check not registry.needsSnapshot(peer)
