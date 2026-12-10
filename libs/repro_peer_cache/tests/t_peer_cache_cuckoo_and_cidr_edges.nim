## Pins the edge-case behaviour of the cuckoo filter and the IPv4 CIDR
## allowlist:
##
## - Cuckoo filter: no false negatives (every inserted item queries
##   present); an item that had to go to its alternate bucket can still be
##   deleted; delete lowers `count`; an empty filter (or one emptied by
##   insert + delete) reports nothing present, including items whose raw
##   fingerprint is zero (the empty-slot sentinel must never match);
##   `deserialize` refuses a header with zero buckets.
## - CIDR: a prefix above /32 and an octet above 255 are refused by
##   `parseCidrV4`; /0 matches every IPv4 address; membership uses the
##   prefix mask; an out-of-range address octet and an IPv6 address are
##   never members; an empty allowlist admits nobody.
##
## All inputs are deterministic: keys are derived from a counter, and
## every filter that might evict is built with a fixed seed.

import std/unittest

import repro_peer_cache

const EdgeSeed = 0x5eed_c0de'i64

proc cuckooKey(n: int): array[32, byte] =
  ## Deterministic 32-byte key for counter `n`.
  for i in 0 ..< 8:
    result[i] = byte((n shr (8 * i)) and 0xff)
  result[31] = 0xc5'u8

proc homeOf(key: array[32, byte]): tuple[bucket: int, fp: uint16] =
  ## The bucket and fingerprint `key` occupies when inserted alone into
  ## an empty two-bucket filter: an insert into a bucket with free slots
  ## lands in the key's primary bucket.
  let cf = newCuckooFilter(5'u32, seed = EdgeSeed)
  doAssert cf.numBuckets == 2'u32
  doAssert cf.insert(key)
  for b in 0 ..< cf.numBuckets.int:
    for slot in cf.buckets[b]:
      if slot != EmptySlot:
        return (b, slot)
  doAssert false, "inserted key occupies no slot"

proc occupiedSlots(cf: CuckooFilter; bucket: int): int =
  for slot in cf.buckets[bucket]:
    if slot != EmptySlot:
      inc result

suite "peer-cache cuckoo filter edges":
  test "edge: cuckoo filter has no false negatives":
    let cf = newCuckooFilter(1000'u32, seed = EdgeSeed)
    var keys: seq[array[32, byte]] = @[]
    for n in 0 ..< 200:
      let k = cuckooKey(n)
      check cf.insert(k)
      keys.add(k)
    var missing = 0
    for k in keys:
      if not cf.query(k):
        inc missing
    check missing == 0

  test "edge: cuckoo delete removes an item stored in its alternate bucket":
    # Four fillers whose primary bucket is 0, with fingerprints that
    # differ from each other's and from the target's.
    var fillers: seq[array[32, byte]] = @[]
    var fillerFps: seq[uint16] = @[]
    var n = 0
    while fillers.len < 4 and n < 10_000:
      let k = cuckooKey(n)
      inc n
      let home = homeOf(k)
      if home.bucket == 0 and home.fp notin fillerFps:
        fillers.add(k)
        fillerFps.add(home.fp)
    check fillers.len == 4

    # A target whose primary bucket is 0 too: with bucket 0 full of
    # fillers, it must land directly in its alternate bucket 1. Keys
    # whose alternate bucket is also 0 would evict and are skipped.
    var found = false
    var target: array[32, byte]
    var cf: CuckooFilter = nil
    while not found and n < 10_000:
      let k = cuckooKey(n)
      inc n
      let home = homeOf(k)
      if home.bucket != 0 or home.fp in fillerFps:
        continue
      let trial = newCuckooFilter(5'u32, seed = EdgeSeed)
      for f in fillers:
        doAssert trial.insert(f)
      doAssert occupiedSlots(trial, 0) == 4
      doAssert occupiedSlots(trial, 1) == 0
      let bucket0Before = trial.buckets[0]
      if not trial.insert(k):
        continue
      if trial.buckets[0] == bucket0Before and home.fp in trial.buckets[1]:
        found = true
        target = k
        cf = trial
    check found
    if found:
      check cf.query(target)
      check cf.delete(target)
      check not cf.query(target)
      check cf.count == 4'u32
      check occupiedSlots(cf, 1) == 0
      for f in fillers:
        check cf.query(f)

  test "edge: cuckoo delete lowers count":
    let cf = newCuckooFilter(1000'u32, seed = EdgeSeed)
    for n in 0 ..< 10:
      check cf.insert(cuckooKey(n))
    check cf.count == 10'u32
    for n in 0 ..< 3:
      check cf.delete(cuckooKey(n))
    check cf.count == 7'u32
    check deserialize(cf.serialize()).count == 7'u32

  test "edge: an empty cuckoo filter reports no key present":
    # A 0.5 false-positive rate gives the 4-bit floor on fingerprint
    # width, so about one key in sixteen has a raw fingerprint of zero;
    # 4096 keys make it a certainty (blake3 is deterministic).
    let cf = newCuckooFilter(64'u32, falsePositiveRate = 0.5,
                             seed = EdgeSeed)
    var present = 0
    for n in 0 ..< 4096:
      if cf.query(cuckooKey(n)):
        inc present
    check present == 0

  test "edge: insert then delete leaves a cuckoo filter reporting the key absent":
    var stillPresent = 0
    var failedDeletes = 0
    for n in 0 ..< 1024:
      let cf = newCuckooFilter(64'u32, falsePositiveRate = 0.5,
                               seed = EdgeSeed)
      let k = cuckooKey(n)
      doAssert cf.insert(k)
      if not cf.delete(k):
        inc failedDeletes
      if cf.query(k):
        inc stillPresent
    check failedDeletes == 0
    check stillPresent == 0

  test "edge: cuckoo deserialize refuses zero buckets":
    # numBuckets=0, bucketSize=4, fingerprintBits=8, maxKicks=500, count=0.
    let header = @[0'u8, 0'u8, 0'u8, 0'u8,
                   4'u8,
                   8'u8,
                   0xf4'u8, 0x01'u8,
                   0'u8, 0'u8, 0'u8, 0'u8]
    expect CuckooFilterError:
      discard deserialize(header)

suite "peer-cache CIDR allowlist edges":
  test "edge: a /33 CIDR is refused":
    expect PeerCacheServerError:
      discard parseCidrV4("10.0.0.0/33")

  test "edge: a /32 CIDR matches only its own address":
    let c = parseCidrV4("10.0.0.7/32")
    check inCidr("10.0.0.7", c)
    check not inCidr("10.0.0.8", c)

  test "edge: a CIDR octet of 256 is refused":
    expect PeerCacheServerError:
      discard parseCidrV4("10.0.0.256/32")

  test "edge: a CIDR octet of 255 is accepted":
    let c = parseCidrV4("10.0.0.255/32")
    check inCidr("10.0.0.255", c)

  test "edge: a /0 CIDR matches every IPv4 address":
    let c = parseCidrV4("0.0.0.0/0")
    check inCidr("203.0.113.7", c)
    check inCidr("10.1.2.3", c)
    check inCidr("255.255.255.255", c)
    check inCidr("0.0.0.0", c)

  test "edge: CIDR membership follows the prefix mask":
    let c = parseCidrV4("127.0.0.0/8")
    check inCidr("127.0.0.1", c)
    check inCidr("127.255.3.4", c)
    check not inCidr("128.0.0.1", c)
    check not inCidr("10.0.0.1", c)

  test "edge: an address octet of 256 is not a CIDR member":
    # 10.0.0.256 would alias 10.0.1.0 if the octet wrapped.
    check not inCidr("10.0.0.256", parseCidrV4("10.0.1.0/24"))
    check not inCidr("10.0.0.256", parseCidrV4("10.0.0.0/8"))
    check not inAllowlist("10.0.0.256", [parseCidrV4("10.0.0.0/8")])

  test "edge: an IPv6 address is never in an IPv4 allowlist":
    let anyV4 = parseCidrV4("0.0.0.0/0")
    check not inCidr("::1", anyV4)
    check not inCidr("::ffff:127.0.0.1", anyV4)
    check not inAllowlist("::1", [anyV4])

  test "edge: an empty CIDR allowlist admits nobody":
    let empty: seq[CidrV4] = @[]
    check not inAllowlist("127.0.0.1", empty)
    check not inAllowlist("10.0.0.1", empty)
    check inAllowlist("127.0.0.1", [parseCidrV4("127.0.0.0/8")])
