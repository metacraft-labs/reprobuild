## The reader trusts no object source (``repro_nimble_index/reader``): the
## bound it asks a source for, the size and package count the root records
## for a shard and the shard bits the root reads names at are all checked by
## the reader itself, whatever the source and the bytes' hash say. The
## sources it ships keep their own promises: a bound is a maximum, an index
## directory entry is read only when it is a regular file, and a cache is
## filled only with objects that hash to their names, ignores one that does
## not, and opens the source behind it only on a miss.

import std/[options, os, tables, tempfiles, unittest]

import repro_nimble_index

import ./index_fixtures

proc refusal(body: proc ()): string =
  try:
    body()
    "no refusal"
  except NimbleIndexError as e:
    $e.reason

proc toStr(b: seq[byte]): string =
  result = newString(b.len)
  for i, x in b: result[i] = char(x)

proc withRoot(built: BuiltIndex; root: NimbleIndexRoot):
    (IndexObjectId, Table[IndexObjectId, seq[byte]]) =
  ## ``built``'s objects plus ``root`` as another root object over them.
  var objects = objectTable(built)
  let bytes = encodeRoot(root)
  let id = indexObjectId(bytes)
  objects[id] = bytes
  (id, objects)

proc unreachable(): IndexObjectSource =
  IndexObjectSource(description: "a source that must not be read",
    fetch: proc (id: IndexObjectId; maxBytes: int): seq[byte] =
    refuse(nrMissingObject, "object " & $id & " was asked of " &
      "a source that must not be read"))

proc fixtureIndex(): BuiltIndex =
  buildIndex(buildInput(syntheticPackages(40), shardBits = 2))

suite "the reader checks what an object source returns":

  test "a source that returns more than the bound it was asked for is refused, though the bytes hash to the id":
    let built = fixtureIndex()
    let honest = memorySource(objectTable(built))
    let careless = IndexObjectSource(description: "careless",
      fetch: proc (id: IndexObjectId; maxBytes: int): seq[byte] =
      honest.fetch(id, high(int)))
    check refusal(proc () =
      discard readVerified(careless, built.rootId, -1, 16, "root")) ==
      $nrOversize
    check readVerified(careless, built.rootId, -1, built.rootBytes.len,
      "root") == built.rootBytes

  test "a shard is refused when its size is not the one its root entry records, though it hashes to the entry's id":
    let built = fixtureIndex()
    var root = built.root
    root.shards[0].size += 1
    let (rootId, objects) = withRoot(built, root)
    var idx = openIndex(memorySource(objects), rootId)
    check refusal(proc () = discard loadShard(idx, root.shards[0].bucket)) ==
      $nrSizeMismatch

  test "a shard is refused when it holds another number of packages than its root entry records":
    let built = fixtureIndex()
    var root = built.root
    root.shards[0].packages += 1
    root.packageCount += 1 # the root itself stays self-consistent
    let (rootId, objects) = withRoot(built, root)
    var idx = openIndex(memorySource(objects), rootId)
    check refusal(proc () = discard loadShard(idx, root.shards[0].bucket)) ==
      $nrInconsistent

  test "a shard written at other shard bits than its root's is refused, though its bucket matches":
    let narrow = buildIndex(buildInput(syntheticPackages(40), shardBits = 1))
    var root = narrow.root
    root.shardBits = 2
    let (rootId, objects) = withRoot(narrow, root)
    var idx = openIndex(memorySource(objects), rootId)
    check refusal(proc () = discard loadShard(idx, root.shards[0].bucket)) ==
      $nrWrongShard

  test "a shard is fetched and decoded once, however many of its names are looked up":
    let built = fixtureIndex()
    let log = FetchLog()
    var idx = openIndex(countingSource(memorySource(objectTable(built)), log),
      built.rootId)
    check loadedShardCount(idx) == 0
    check lookupPackage(idx, "alpha").found
    check lookupPackage(idx, "ALPHA").found
    check loadShard(idx, shardBucket(nameKey("alpha"), 2)).isSome
    check log.kinds("shard").len == 1
    check loadedShardCount(idx) == 1

suite "the object sources keep their own promises":

  test "an object exactly as large as the bound is read, from memory and from a directory":
    let built = fixtureIndex()
    let n = built.rootBytes.len
    let mem = memorySource(objectTable(built))
    check mem.fetch(built.rootId, n) == built.rootBytes
    check refusal(proc () = discard mem.fetch(built.rootId, n - 1)) ==
      $nrOversize
    let dir = createTempDir("nimble-index-bound-", "")
    defer: removeDir(dir)
    writeIndexDir(built, dir)
    let disk = directorySource(dir)
    check disk.fetch(built.rootId, n) == built.rootBytes
    check refusal(proc () = discard disk.fetch(built.rootId, n - 1)) ==
      $nrOversize

  test "an index directory entry that is not a regular file is not read":
    let built = fixtureIndex()
    let dir = createTempDir("nimble-index-link-", "")
    defer: removeDir(dir)
    writeIndexDir(built, dir)
    let elsewhere = dir / "elsewhere"
    moveFile(objectPath(dir, built.rootId), elsewhere)
    createSymlink(elsewhere, objectPath(dir, built.rootId))
    check refusal(proc () =
      discard directorySource(dir).fetch(built.rootId, MaxRootBytes)) ==
      $nrMissingObject

  test "a cache opens the source behind it once, on the first miss, and files what it read":
    let built = fixtureIndex()
    let cache = createTempDir("nimble-index-cache-", "")
    defer: removeDir(cache)
    let behind = memorySource(objectTable(built))
    var opened = 0
    var idx = openIndex(cachingSource(cache, proc (): IndexObjectSource =
      inc opened
      behind), built.rootId)
    for name in ["alpha", "beta", "gamma", "filler0007"]:
      check lookupPackage(idx, name).found
    check opened == 1
    check readFile(objectPath(cache, built.rootId)) == toStr(built.rootBytes)
    # A cache holding every object a read needs never opens the source.
    var again = openIndex(cachingSource(cache, unreachable), built.rootId)
    for name in ["alpha", "beta", "gamma", "filler0007"]:
      check lookupPackage(again, name).found

  test "a cached file that does not hash to its name is ignored and replaced from the source":
    let built = fixtureIndex()
    let cache = createTempDir("nimble-index-stale-", "")
    defer: removeDir(cache)
    let shard = built.root.shards[0]
    let otherShard = built.root.shards[1]
    let table = objectTable(built)
    cacheIndexObject(cache, built.rootId, built.rootBytes)
    createDir(cache / IndexObjectsDir)
    writeFile(objectPath(cache, shard.id), toStr(table[otherShard.id]))
    var idx = openIndex(cachingSource(cache, proc (): IndexObjectSource =
      memorySource(table)), built.rootId)
    check loadShard(idx, shard.bucket).isSome
    check readFile(objectPath(cache, shard.id)) == toStr(table[shard.id])

  test "bytes that do not hash to the id are not filed in the cache":
    let built = fixtureIndex()
    let cache = createTempDir("nimble-index-file-", "")
    defer: removeDir(cache)
    cacheIndexObject(cache, built.rootId, @[1'u8, 2, 3])
    check not fileExists(objectPath(cache, built.rootId))
    cacheIndexObject(cache, built.rootId, built.rootBytes)
    check readFile(objectPath(cache, built.rootId)) == toStr(built.rootBytes)

  test "a root file larger than a root may be is refused before it is read":
    let dir = createTempDir("nimble-index-bigroot-", "")
    defer: removeDir(dir)
    writeFile(dir / IndexRootFile, newString(MaxRootBytes + 1))
    check refusal(proc () = discard indexDirRootId(dir)) == $nrOversize

  test "an empty object file is refused as truncated before it is mapped":
    let dir = createTempDir("nimble-index-empty-", "")
    defer: removeDir(dir)
    createDir(dir / IndexObjectsDir)
    let id = indexObjectId(newSeq[byte]())
    writeFile(objectPath(dir, id), "")
    check refusal(proc () =
      discard mapIndexObject(dir, id, MaxShardBytes)) == $nrTruncated

  test "a mapped object that does not hash to its name is refused":
    let built = fixtureIndex()
    let dir = createTempDir("nimble-index-mapped-", "")
    defer: removeDir(dir)
    writeIndexDir(built, dir)
    let a = built.root.shards[0].id
    let b = built.root.shards[1].id
    writeFile(objectPath(dir, a), readFile(objectPath(dir, b)))
    check refusal(proc () =
      discard mapIndexObject(dir, a, MaxShardBytes)) == $nrHashMismatch
