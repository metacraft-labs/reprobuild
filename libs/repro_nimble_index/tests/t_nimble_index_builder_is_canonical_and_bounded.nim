## The index writer (``repro_nimble_index/builder``): the default shard bits
## are the fewest that keep the average shard at or below
## ``TargetPackagesPerShard`` packages, and never more than ``MaxShardBits``;
## the bytes are a function of the input values alone, whatever order
## modules, submodules, aliases, observed tags and events come in; the root
## counts what it names; the root edge refuses shards that do not belong to
## one generation; an alias candidate is kept under its canonical spelling;
## and writing a generation over an older one leaves exactly its objects.

import std/[algorithm, os, sequtils, tables, tempfiles, unittest]

import repro_nimble_index

import ./index_fixtures

proc refusal(body: proc ()): string =
  try:
    body()
    "no refusal"
  except NimbleIndexError as e:
    $e.reason

proc namesInBucket(bucket: uint32; bits, count: int): seq[string] =
  ## ``count`` package names whose name key falls in ``bucket``.
  var i = 0
  while result.len < count:
    let n = "pkg" & $i
    if shardBucket(nameKey(n), bits) == bucket: result.add n
    inc i

proc inOrder[T](s: seq[T]; reverse: bool): seq[T] =
  result = s
  if reverse: result.reverse()

proc orderedInput(reverse: bool): IndexBuildInput =
  ## One generation whose lists are given in canonical or reversed order.
  template maybe(s: untyped): untyped = inOrder(s, reverse)
  var v = record("aaa", "1.0.0")
  v.layout.modules = maybe(@["aaa", "aaa_core", "aaa_util"])
  v.flags = {flGitlinks}
  v.submodules = maybe(@[
    RecordSubmodule(path: "vendor/a", url: "https://example.invalid/a",
      commit: commitOf("a")),
    RecordSubmodule(path: "vendor/b", url: "https://example.invalid/b",
      commit: commitOf("b"))])
  result = buildInput(@[package("aaa", @[v])],
    maybe(@[PackageAlias(alias: "aaa_old", target: "aaa"),
            PackageAlias(alias: "aaa_older", target: "aaa")]),
    shardBits = 0)
  result.observations = @[PackageObservation(name: "aaa",
    origin: PackageOrigin(url: "https://example.invalid/nim/aaa", vcs: ovGit),
    state: osAnswering,
    tags: maybe(@[ObservedTag(name: "v1.0.0", commit: commitOf("t1")),
                  ObservedTag(name: "v1.1.0", commit: commitOf("t2"))]))]
  result.events = maybe(@[
    OriginEvent(kind: oeRepointed, package: "aaa",
      before: "https://a.invalid/x", after: "https://b.invalid/x",
      observedAt: 7),
    OriginEvent(kind: oeTagMoved, package: "aaa", version: "v1.0",
      before: commitOf("a"), after: commitOf("b"), observedAt: 8)])

suite "the index writer":

  test "the default shard bits are the fewest that keep the average shard at or below the target":
    check TargetPackagesPerShard == 16
    check defaultShardBits(0) == 0
    check defaultShardBits(16) == 0
    check defaultShardBits(17) == 1
    check defaultShardBits(32) == 1
    check defaultShardBits(33) == 2
    check defaultShardBits(3009) == 8
    check defaultShardBits(16 shl MaxShardBits) == MaxShardBits

  test "the default shard bits never exceed the format's maximum":
    check defaultShardBits(16 shl (MaxShardBits + 4)) == MaxShardBits

  test "the bytes do not depend on the order of modules, submodules, aliases, observed tags or events":
    let a = buildIndex(orderedInput(reverse = false))
    let b = buildIndex(orderedInput(reverse = true))
    check b.rootId == a.rootId
    check b.objects == a.objects

  test "the root counts the packages, versions and events it names":
    let built = buildIndex(orderedInput(reverse = false))
    check built.root.packageCount == 1
    check built.root.versionCount == 1
    check built.root.eventCount == 2
    let events = decodeEvents(objectTable(built)[built.root.events.id])
    check events.events.len == 2

  test "explicit zero shard bits put every package in one shard":
    let built = buildIndex(buildInput(syntheticPackages(40), shardBits = 0))
    check built.root.shardBits == 0
    check built.root.shards.len == 1
    check built.root.shards[0].packages == 40

  test "shard bits beyond the format's maximum are refused":
    check refusal(proc () = discard buildIndex(buildInput(
      syntheticPackages(3), shardBits = MaxShardBits + 1))) == $nrBound

  test "the root edge refuses a shard written at other shard bits":
    let names = namesInBucket(0, 1, 1)
    let shard = buildShard(1, 0, @[package(names[0],
      @[record(names[0], "1.0.0")])], @[])
    check refusal(proc () = discard buildRootFromShards(
      buildInput(@[]), 2, @[shard])) == $nrInconsistent

  test "the root edge refuses two shards of one bucket":
    let names = namesInBucket(0, 1, 2)
    let one = buildShard(1, 0, @[package(names[0],
      @[record(names[0], "1.0.0")])], @[])
    let two = buildShard(1, 0, @[package(names[1],
      @[record(names[1], "1.0.0")])], @[])
    check refusal(proc () = discard buildRootFromShards(
      buildInput(@[]), 1, @[one, two])) == $nrDuplicate

  test "an alias whose target is not the canonical spelling of a package is refused":
    let ps = @[package("canonical", @[record("canonical", "1.0.0")])]
    let bad = @[PackageAlias(alias: "old", target: "Canon_ical")]
    check refusal(proc () =
      discard buildIndex(buildInput(ps, bad))) == $nrInconsistent
    # The root edge, given the shards alone, refuses it too.
    let shard = buildShard(0, 0, ps, bad)
    check refusal(proc () = discard buildRootFromShards(
      buildInput(@[]), 0, @[shard])) == $nrInconsistent

  test "an alias candidate is recorded under its canonical spelling, and only when the index holds it":
    var input = buildInput(@[
      package("oldtarget", @[record("oldtarget", "1.0.0")]),
      package("newtarget", @[record("newtarget", "1.0.0")])],
      @[PackageAlias(alias: "moved", target: "oldtarget"),
        PackageAlias(alias: "lost", target: "oldtarget")])
    input.aliasCandidates[nameKey("moved")] = "NEW_Target"
    input.aliasCandidates[nameKey("lost")] = "absent"
    let built = buildIndex(input)
    var idx = openIndex(memorySource(objectTable(built)), built.rootId)
    let entries = loadNameMap(idx).entries
    check entries.filterIt(it.name == "moved")[0].candidate == "newtarget"
    check entries.filterIt(it.name == "lost")[0].candidate == ""

  test "writing a generation over an older one leaves exactly the newer generation's objects":
    let dir = createTempDir("nimble-index-generations-", "")
    defer: removeDir(dir)
    let older = buildIndex(buildInput(syntheticPackages(30)))
    var newerPackages = syntheticPackages(30)
    newerPackages[0].versions.add record("alpha", "v2.0.0")
    let newer = buildIndex(buildInput(newerPackages))
    writeIndexDir(older, dir)
    writeIndexDir(newer, dir)
    var onDisk: seq[string]
    for kind, path in walkDir(dir / IndexObjectsDir):
      onDisk.add extractFilename(path)
    onDisk.sort()
    check onDisk == newer.objects.mapIt($it[0]).sorted
    check indexDirRootId(dir) == newer.rootId
