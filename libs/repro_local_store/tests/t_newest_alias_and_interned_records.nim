## Action-Cache-Per-Edge-Store.md §5.5 — C1 (the newest candidate must be
## addressable) and C4 (intern paths within a record).
##
## MOCK POLICY — NO MOCKS ARE USED IN THIS FILE, AND NONE MAY BE ADDED.
## Every case drives the production `ActionCache` over a real `Store` on a
## real temporary directory, records through the production
## `recordActionResult`, and reads through the production `readHotRecord` /
## `loadPerEdgeRecords`. The properties under test are properties of the
## FILES on disk and of the work performed to read them, so a substituted
## store would make the file vacuous: it would count a fake's reads.
##
## WHY THE COUNTER AND NOT A STOPWATCH
##
## C1's normative property is "the cost of a consultation MUST be
## proportional to the candidates it evaluates, not to the candidates the
## edge has". On a shared machine the same warm no-op measured 351 ms and
## 108 ms an hour apart, so elapsed time cannot demonstrate that at all.
## `actionRecordDecodeStats()` can: it counts decoded record frames, their
## bytes, and the container and sidecar files read to get them. The cases
## below assert on counts.
##
## WHY THE COUNTS ARE NOT VACUOUS
##
## A counter that never moved would satisfy "decodes one record" trivially.
## Every C1 case therefore has a paired control in the same test body: the
## alias is removed, or invalidated, and the SAME read is required to decode
## every container in the directory. A counter stuck at zero — or one that
## stopped counting — fails the control before it can pass the claim.

import std/[algorithm, monotimes, options, os, sequtils, strutils, tempfiles,
            times, unittest]
import repro_test_support/reasoned_skip

import repro_core
import repro_hash
import repro_local_store

proc weakOf(name: string): ContentDigest =
  ## The same construction `repro_build_engine.weakFingerprintFromText` uses,
  ## written out rather than imported: a `repro_local_store` test must not
  ## depend on the layer above it, and only the domain and the bytes matter.
  var bytes = newSeq[byte](name.len)
  for i, ch in name:
    bytes[i] = byte(ord(ch))
  blake3DomainDigest(bytes, hdActionFingerprint)

type Fixture = object
  root: string
  workRoot: string
  cache: ActionCache
  store: Store

proc openFixture(tag: string): Fixture =
  let root = createTempDir("repro-newest-alias-" & tag & "-", "")
  let workRoot = root / "work"
  createDir(workRoot)
  Fixture(
    root: root,
    workRoot: workRoot,
    cache: openActionCache(root / "action-cache", attachShm = false),
    store: openStore(root / "store"))

proc closeFixture(f: var Fixture) =
  f.cache.closeShmTier()
  close(f.store)
  try: removeDir(f.root)
  except OSError: discard

proc edgeDir(f: Fixture; weak: ContentDigest): string =
  f.cache.hotRecordsRoot / perEdgeRecordFileName(weak)

proc recNames(f: Fixture; weak: ContentDigest): seq[string] =
  for kind, path in walkDir(f.edgeDir(weak)):
    if kind == pcFile and path.endsWith(".rec"):
      result.add(path.extractFilename)
  result.sort()

proc aliasPath(f: Fixture; weak: ContentDigest): string =
  ## The C1 accelerator's fixed, distinguished name. Spelled out here rather
  ## than exported from the store: a test that took the name from the
  ## implementation could not notice the implementation renaming it, and the
  ## name is part of the on-disk contract §5.5 "Compatibility" constrains.
  f.edgeDir(weak) / "newest.rbal"

proc recordVariant(f: var Fixture; weak: ContentDigest; variant: int):
    ActionResultRecord =
  ## Record one PATH-SET for `weak`. Each variant observes a different set of
  ## input files, so each gets a distinct strong fingerprint and lands in its
  ## own `<strongHex>.rec` — which is what makes the edge directory hold
  ## several candidates, the situation C1 is about.
  var inputs: seq[string] = @[]
  for i in 0 .. variant:
    let p = f.workRoot / ("src" & $i & ".c")
    if not fileExists(p):
      writeFile(p, "int v" & $i & "(void){return " & $i & ";}\n")
    inputs.add(p)
  let outputPath = f.workRoot / "out.o"
  writeFile(outputPath, "object-bytes-" & $variant & "\n")
  f.cache.recordActionResult(f.store, weak, ffpTimestamp,
    inputs, [outputPath], outputRoot = "", storeOutputBlobs = true)

proc shmFixture(tag: string): Fixture =
  ## `openFixture` with the Tier-2 index ATTACHED. Top level rather than
  ## inside one suite because three suites below need it: the arm §8 puts in
  ## front of the alias is only reachable on a cache opened this way, and
  ## every case that opens a cache the other way is silent about it.
  let root = createTempDir("repro-index-c1-" & tag & "-", "")
  let workRoot = root / "work"
  createDir(workRoot)
  Fixture(
    root: root,
    workRoot: workRoot,
    cache: openActionCache(root / "action-cache", attachShm = true),
    store: openStore(root / "store"))

proc completeTheIndex(f: var Fixture; weak: ContentDigest) =
  ## Drive the edge into the state §8 step 5 leaves behind: the index holds
  ## a reference per container AND the `edge-complete` element, which is
  ## the only state in which the index arm is allowed to answer. A publish
  ## alone does not produce it — `writePerEdgeRecord` inserts references
  ## and nothing else — so the union read has to run once, which is what
  ## removing the alias forces.
  removeFile(f.aliasPath(weak))
  discard f.cache.readHotRecord(weak)

const ShmIndexDisableEnv = "REPRO_ACTION_CACHE_SHM"
  ## The store's own opt-out switch, spelled out here for the same reason
  ## `aliasPath` spells out the alias name rather than importing it: a test
  ## that took the name from the implementation could not notice the
  ## implementation renaming it.

proc indexArmDisabledByEnv(): bool =
  ## `repro_local_store.shmTierEnabledByEnv`, inverted. Kept in step with it
  ## by value, not by import, for the reason above; the default is ON, so
  ## only an explicitly falsey setting counts as an opt-out.
  getEnv(ShmIndexDisableEnv, "1").toLowerAscii() in ["0", "off", "false", "no"]

template onTheIndexArm(f: untyped; body: untyped) =
  ## Run `body` against the Tier-2 index arm, or say — by name, in the
  ## result document — why the arm went unexercised.
  ##
  ## WHY THIS IS NOT `if not attached: skip()`, WHICH IT WAS.
  ##
  ## The entire reason this suite exists is that the suite above it opens
  ## its fixture with `attachShm = false`, so the arm answering every warm
  ## build was exercised by nothing while the file reported green. A bare
  ## `skip()` here reproduces that same defect one level up: on any host
  ## where the attach fails, these cases report SKIPPED with no reason, the
  ## run is still green, and nobody is told that the arm this suite was
  ## written to cover was not run. A coverage hole that announces itself as
  ## a pass is the exact failure being closed.
  ##
  ## So `attached == false` is not one condition. It is three, and they do
  ## not deserve the same answer:
  ##
  ## * The platform has no chain management at all — `actionIndexSupported`
  ##   is false on Windows and on anything that is neither Linux nor macOS,
  ##   because the arm is built on `link(2)` and `flock(2)`. The arm does
  ##   not exist here, so there is nothing to run and nothing is wrong.
  ##   SKIP, with that as the reason.
  ## * The operator turned it off — `REPRO_ACTION_CACHE_SHM` falsey. The arm
  ##   exists and was deliberately not attached. SKIP, naming the variable,
  ##   so a run that skipped these cases can be traced back to the switch
  ##   that caused it.
  ## * The platform supports it, nobody opted out, and the attach STILL
  ##   failed. That is an environment regression — a lost mapping, a sandbox
  ##   refusing `MAP_SHARED`, a broken anchor — and turning it into a green
  ##   run is how a suite comes to depend on its host for its coverage.
  ##   FAIL, and name what was expected.
  ##
  ## The third branch is the load-bearing one, and it is why this is not
  ## simply `skip("shm index not attached")`: that reason would be true in
  ## all three cases and actionable in none of them.
  if f.cache.actionIndexCounters().attached:
    body
  elif not actionIndexSupported:
    skip("the Tier-2 action index is compiled out on this platform: it " &
         "needs POSIX chain management (link(2), flock(2)), so " &
         "readHotRecord here is Tier-1 only and there is no index arm to " &
         "exercise")
  elif indexArmDisabledByEnv():
    skip(ShmIndexDisableEnv & " is set falsey, which forces the Tier-2 " &
         "index off, so the arm under test was deliberately not attached; " &
         "unset it to run this case")
  else:
    checkpoint(ShmIndexDisableEnv & " is not disabled and this build has " &
      "actionIndexSupported = true, so the Tier-2 index was expected to " &
      "attach and did not. These cases cover the arm that answers every " &
      "warm build; reporting them as skipped would record a lost " &
      "accelerator as a green run.")
    fail()

suite "C1 — the newest candidate is addressable":

  test "a consultation decodes ONE record, not every record the edge has":
    var f = openFixture("one-of-n")
    defer: closeFixture(f)
    let weak = weakOf("alias.one-of-n")
    for variant in 0 ..< 6:
      discard f.recordVariant(weak, variant)
    # The premise: the edge really does hold several candidates. Without
    # this, "decoded one record" would be a statement about an edge that
    # only ever had one.
    check f.recNames(weak).len == 6
    check fileExists(f.aliasPath(weak))

    resetOutputStateCheckStats()
    let hot = f.cache.readHotRecord(weak)
    check hot.found
    let viaAlias = actionRecordDecodeStats()
    check viaAlias.records == 1
    check viaAlias.containerReads == 1

    # THE CONTROL. Remove the accelerator and nothing else, then repeat the
    # SAME read. It must still answer, and it must now pay for all six —
    # which is what makes the 1 above a measurement rather than a counter
    # that cannot move.
    removeFile(f.aliasPath(weak))
    resetOutputStateCheckStats()
    let unaccelerated = f.cache.readHotRecord(weak)
    check unaccelerated.found
    let viaUnion = actionRecordDecodeStats()
    check viaUnion.records == 6
    check viaUnion.containerReads == 6
    check viaUnion.bytes > viaAlias.bytes

    # And the two reads must agree on the ANSWER. A fast path that returns a
    # different record from the union read is a correctness bug wearing an
    # optimization's clothes.
    check hot.record.inputs == unaccelerated.record.inputs
    check hot.record.outputs == unaccelerated.record.outputs

  test "the union fallback warms the alias, so an old cache gains it":
    ## §8 step 5 warms the shared-memory index after a union fallback for the
    ## same reason: a cache written before the accelerator existed publishes
    ## nothing on a warm no-op, so without this it would pay the union read
    ## forever.
    var f = openFixture("warm")
    defer: closeFixture(f)
    let weak = weakOf("alias.warm")
    for variant in 0 ..< 3:
      discard f.recordVariant(weak, variant)
    removeFile(f.aliasPath(weak))
    check not fileExists(f.aliasPath(weak))

    resetOutputStateCheckStats()
    discard f.cache.readHotRecord(weak)
    check actionRecordDecodeStats().records == 3
    check fileExists(f.aliasPath(weak))

    resetOutputStateCheckStats()
    discard f.cache.readHotRecord(weak)
    check actionRecordDecodeStats().records == 1

  test "an alias whose directory has moved under it is refused":
    ## The staleness case that a binary predating the alias creates: it
    ## publishes a `.rec` and cannot know to update the alias. The reader
    ## must notice and fall back — and must return the record that publish
    ## added, not the one the alias still names.
    var f = openFixture("stale-members")
    defer: closeFixture(f)
    let weak = weakOf("alias.stale-members")
    discard f.recordVariant(weak, 0)
    let aliasBefore = readFile(f.aliasPath(weak))
    let newest = f.recordVariant(weak, 1)
    # Put the alias back exactly as the first publish left it: an alias that
    # names the OLD newest and attests to a one-file directory.
    writeFile(f.aliasPath(weak), aliasBefore)
    check f.recNames(weak).len == 2

    resetOutputStateCheckStats()
    let hot = f.cache.readHotRecord(weak)
    check hot.found
    # Refused: it read both containers, which is the union read.
    check actionRecordDecodeStats().records == 2
    # And it answered with the TRUE newest. This is the assertion that fails
    # if the reader trusts a stale alias — the failure mode C1 must not
    # have, since §5.3's newest-wins is normative.
    check hot.record.inputs.len == newest.inputs.len
    check hot.record.inputs.len == 2

  test "an alias whose container was rewritten in place is refused":
    ## The other staleness case, and the one a member-set comparison alone
    ## cannot see: a CONVERGENT rewrite keeps the same strong fingerprint and
    ## therefore the same file name, so the directory looks identical. Only
    ## the durable write sequence moves — which is why the alias records it.
    var f = openFixture("stale-seq")
    defer: closeFixture(f)
    let weak = weakOf("alias.stale-seq")
    discard f.recordVariant(weak, 0)
    let names = f.recNames(weak)
    check names.len == 1
    let aliasBefore = readFile(f.aliasPath(weak))

    # Re-record the SAME path-set. Same strong fingerprint, same file name,
    # fresh write sequence.
    discard f.recordVariant(weak, 0)
    check f.recNames(weak) == names
    check readFile(f.aliasPath(weak)) != aliasBefore

    writeFile(f.aliasPath(weak), aliasBefore)
    resetOutputStateCheckStats()
    let hot = f.cache.readHotRecord(weak)
    check hot.found
    # It refused the alias and re-read through the union path, which for a
    # one-container edge is one container — so the observable proof is that
    # the alias got REWRITTEN by the warm, not left as the stale bytes.
    check readFile(f.aliasPath(weak)) != aliasBefore

  test "a truncated or garbage alias is a miss, never an error":
    var f = openFixture("garbage")
    defer: closeFixture(f)
    let weak = weakOf("alias.garbage")
    for variant in 0 ..< 2:
      discard f.recordVariant(weak, variant)
    for garbage in ["", "x", "RBNA", "RBNAnot-a-record-at-all",
        "\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0"]:
      writeFile(f.aliasPath(weak), garbage)
      let hot = f.cache.readHotRecord(weak)
      check hot.found
      check hot.record.inputs.len == 2

  test "an alias naming a container that is gone is refused":
    var f = openFixture("dangling")
    defer: closeFixture(f)
    let weak = weakOf("alias.dangling")
    discard f.recordVariant(weak, 0)
    discard f.recordVariant(weak, 1)
    let alias = readFile(f.aliasPath(weak))
    let names = f.recNames(weak)
    # Delete the container the alias names, leaving the alias behind — what a
    # GC that does not know about the alias would do.
    removeFile(f.edgeDir(weak) / names[^1])
    removeFile(f.edgeDir(weak) / names[0])
    discard f.recordVariant(weak, 2)
    writeFile(f.aliasPath(weak), alias)
    let hot = f.cache.readHotRecord(weak)
    check hot.found
    check hot.record.inputs.len == 3

  test "the alias file is invisible to every pre-existing reader":
    ## §5.5 "Compatibility": "an implementation MUST choose an alias name
    ## that existing readers either ignore or handle as a duplicate of a
    ## container they already read". Every reader that predates it filters on
    ## one of three suffixes; this pins that the chosen name matches none of
    ## them, so a binary built before this change sees the directory it
    ## always saw.
    var f = openFixture("invisible")
    defer: closeFixture(f)
    let weak = weakOf("alias.invisible")
    discard f.recordVariant(weak, 0)
    let name = f.aliasPath(weak).extractFilename
    check fileExists(f.aliasPath(weak))
    check not name.endsWith(".rec")
    check not name.endsWith(".octime")
    check not name.endsWith(DeterminismFileExt)
    # And the union read, which is the pre-existing reader, does not mistake
    # it for a record.
    check f.cache.loadPerEdgeRecords(weak).len == 1

  test "retention still evicts the oldest, and the alias survives it":
    ## `capRecFiles` now publishes the alias, so a cap that fires must leave
    ## a CURRENT one — otherwise the edge that hits the cap, which is the
    ## edge consulted most, is the one that loses the accelerator.
    var f = openFixture("cap")
    defer: closeFixture(f)
    let weak = weakOf("alias.cap")
    for variant in 0 ..< 11:
      discard f.recordVariant(weak, variant)
    check f.recNames(weak).len == 8

    resetOutputStateCheckStats()
    let hot = f.cache.readHotRecord(weak)
    check hot.found
    check actionRecordDecodeStats().records == 1
    # The survivor is the newest path-set, the 11-input one.
    check hot.record.inputs.len == 11

suite "C1 — and through the Tier-2 index arm, which runs FIRST":
  ## Every case above opens its cache with `attachShm = false`, so the arm
  ## §8 puts in FRONT of the alias is not exercised by any of them. That gap
  ## is not academic: on a host where the index is attached and complete —
  ## which is every warm developer build — `readHotRecord` never reaches the
  ## alias at all, so C1's cost property has to hold on the index path or it
  ## does not hold anywhere. Measured before these cases existed, a warm
  ## zlib CMake no-op decoded 103 containers across 37 edges (4.36 MB) and
  ## used 37 of them (427 KB).
  ##
  ## Same counter-not-stopwatch discipline as the suite above, and the same
  ## controls: each claim is paired with a state in which the SAME read must
  ## pay for every container.

  test "a consultation decodes ONE record, not every container the index names":
    var f = shmFixture("one-of-n")
    defer: closeFixture(f)
    onTheIndexArm f:
      let weak = weakOf("index.one-of-n")
      for variant in 0 ..< 6:
        discard f.recordVariant(weak, variant)
      check f.recNames(weak).len == 6

      # THE CONTROL, and it runs first because it is also what completes the
      # index: the union read must pay for all six. A counter that cannot
      # move would satisfy the claim below vacuously.
      resetOutputStateCheckStats()
      f.completeTheIndex(weak)
      check actionRecordDecodeStats().records == 6
      check actionIndexStats().unionFallbacks == 1

      resetOutputStateCheckStats()
      let hot = f.cache.readHotRecord(weak)
      check hot.found
      # The index arm answered — not the alias, not the union read.
      check actionIndexStats().resolvedHits == 1
      check actionIndexStats().unionFallbacks == 0
      # C1: one record decoded, out of six the edge has.
      check actionRecordDecodeStats().records == 1
      # And the six containers are still READ: the ordering key is a trailer
      # and a file name, so they are read and not interpreted. This pins the
      # claim to "decodes one", which is what it is, rather than to "opens
      # one", which it is not.
      check actionRecordDecodeStats().containerReads == 6
      # The sidecar of the one container that was decoded, and no other.
      check actionRecordDecodeStats().sidecarReads <= 2

      # The answer must be the union read's answer. A fast path that returns
      # a different record is a correctness bug wearing an optimization's
      # clothes. The newest path-set is the six-input one.
      check hot.record.inputs.len == 6

  test "the index arm and the union read agree on every edge shape":
    ## The decision, not the cost. `readHotRecord` through the index arm has
    ## to return exactly what a Tier-1-only reader returns, for an edge with
    ## one container and for an edge that has hit the retention cap.
    for containerCount in [1, 2, 8, 11]:
      var f = shmFixture("agree-" & $containerCount)
      defer: closeFixture(f)
      onTheIndexArm f:
        let weak = weakOf("index.agree." & $containerCount)
        for variant in 0 ..< containerCount:
          discard f.recordVariant(weak, variant)
        f.completeTheIndex(weak)

        resetOutputStateCheckStats()
        let viaIndex = f.cache.readHotRecord(weak)
        check actionIndexStats().resolvedHits == 1
        check viaIndex.found

        # Tier 1 alone, over the same directory.
        var tier1 = openActionCache(f.root / "action-cache", attachShm = false)
        defer: tier1.closeShmTier()
        let viaTier1 = tier1.readHotRecord(weak)
        check viaTier1.found
        check viaIndex.record.inputs == viaTier1.record.inputs
        check viaIndex.record.outputs == viaTier1.record.outputs
        check viaIndex.record.policy == viaTier1.record.policy
        check viaIndex.record.weakFingerprint == viaTier1.record.weakFingerprint
        check viaIndex.record.determinism == viaTier1.record.determinism

  test "a container the index names but cannot be read is still a miss":
    ## The pre-existing degradation, re-checked against the lazy walk: the
    ## reads all happen in the enumeration, so a dangling reference must
    ## still send the caller to the union read rather than being silently
    ## skipped because the walk stopped before reaching it.
    var f = shmFixture("dangling")
    defer: closeFixture(f)
    onTheIndexArm f:
      let weak = weakOf("index.dangling")
      let oldest = f.recordVariant(weak, 0)
      for variant in 1 ..< 3:
        discard f.recordVariant(weak, variant)
      f.completeTheIndex(weak)
      # Delete the OLDEST container — named for the FIRST path-set recorded,
      # and therefore the one a newest-first walk would never have reached.
      removeFile(f.edgeDir(weak) /
        (digestHex(oldest.strongFingerprint) & ".rec"))

      resetOutputStateCheckStats()
      let hot = f.cache.readHotRecord(weak)
      check hot.found
      check actionIndexStats().unresolvedReferences == 1
      check actionIndexStats().unionFallbacks == 1
      check hot.record.inputs.len == 3

suite "C4 — paths are interned within a record":

  test "a record round-trips every path shape byte-for-byte":
    ## Interning splits each path at its last separator and reassembles it on
    ## read. A codec that NORMALISED instead would turn a recorded input into
    ## a path that never matches what the monitor observed, i.e. a permanent
    ## miss. These are the shapes that break naive splitting.
    var record = ActionResultRecord(
      weakFingerprint: weakOf("c4.shapes"),
      policy: ffpTimestamp,
      outputPayloadKind: opkMetadataOnly)
    let shapes = ["", "/", "a", "/a", "a/", "/a/", "rel/x", "./x", "../x",
      "/very/long/checkout/prefix/that/repeats/src/one.c",
      "/very/long/checkout/prefix/that/repeats/src/two.c",
      "//double//separators//x", "trailing/", "no-separator-at-all"]
    for shape in shapes:
      record.inputs.add(FileFingerprint(path: shape, policy: ffpTimestamp,
        metadata: FileMetadata(kind: ffkRegular, sizeBytes: 1, mtimeNs: 2)))
    for shape in shapes:
      record.outputs.add(OutputBlob(path: shape,
        metadata: FileMetadata(kind: ffkRegular, sizeBytes: 3, mtimeNs: 4)))
    record.strongFingerprint = computeStrongFingerprint(
      record.weakFingerprint, record.inputs)
    let decoded = decodeActionResultRecord(encodeActionResultRecord(record))
    check decoded.inputs.mapIt(it.path) == @shapes
    check decoded.outputs.mapIt(it.path) == @shapes
    check decoded.strongFingerprint == record.strongFingerprint

  test "shared directory prefixes are stored once":
    ## The saving §5.5 C4 is after: "a record carrying 78 inputs at p50 and
    ## 10,018 at p90 is dominated by long shared directory prefixes from one
    ## checkout".
    ##
    ## The control is the SECOND record below, whose paths share no prefix at
    ## all. It must NOT shrink — if both shrank, the encoding would be
    ## getting smaller for some reason other than the repetition, and this
    ## case would not be measuring interning.
    const Prefix = "/some/quite/long/checkout/root/that/repeats/src/"
    proc build(paths: openArray[string]): seq[byte] =
      var record = ActionResultRecord(
        weakFingerprint: weakOf("c4.prefix"),
        policy: ffpTimestamp,
        outputPayloadKind: opkMetadataOnly)
      for p in paths:
        record.inputs.add(FileFingerprint(path: p, policy: ffpTimestamp,
          metadata: FileMetadata(kind: ffkRegular, sizeBytes: 1, mtimeNs: 2)))
      encodeActionResultRecord(record)

    var shared: seq[string] = @[]
    var distinctDirs: seq[string] = @[]
    for i in 0 ..< 200:
      shared.add(Prefix & "unit" & $i & ".c")
      distinctDirs.add("/d" & $i & Prefix & "unit" & $i & ".c")

    let sharedBytes = build(shared).len
    let distinctBytes = build(distinctDirs).len
    var rawShared = 0
    for p in shared:
      rawShared += p.len
    var rawDistinct = 0
    for p in distinctDirs:
      rawDistinct += p.len

    # The claim, stated as a property rather than as a ratio: the whole
    # encoded record is SMALLER than the raw bytes of the paths it carries.
    # No encoder that writes each path out in full can satisfy that, whatever
    # else it does, so this fails the moment interning stops happening.
    check sharedBytes < rawShared

    # THE CONTROL, in the same body. The same 200 paths with no shared
    # prefix must NOT shrink: the table dedups nothing and costs an index
    # word per path, so the record is larger than its raw path bytes. If
    # both arms shrank, the encoding would be getting smaller for some
    # reason other than the repetition and this case would be measuring
    # something else.
    check distinctBytes > rawDistinct
    check sharedBytes * 2 < distinctBytes

  test "the STRONG fingerprint did not move":
    ## The trap this change had to avoid, pinned to a value produced by the
    ## binary that predates it. `strongIdentityPayload` computes the cache
    ## KEY; `encodeRecord` computes the STORAGE bytes. Interning inside the
    ## former would have shifted every strong fingerprint in every existing
    ## cache on every machine — a silent global invalidation that looks
    ## exactly like a working build, one full rebuild later.
    ##
    ## The two hex values below were produced by a build of the parent commit
    ## and are pasted, not computed, so this case fails if the key payload is
    ## ever touched again.
    let weak = weakOf("legacy-fixture-edge")
    var inputs = @[
      FileFingerprint(path: "/work/checkout/src/alpha.c",
        policy: ffpTimestamp,
        metadata: FileMetadata(kind: ffkRegular, sizeBytes: 11, mtimeNs: 22)),
      FileFingerprint(path: "/work/checkout/src/beta.c",
        policy: ffpTimestamp,
        metadata: FileMetadata(kind: ffkRegular, sizeBytes: 33, mtimeNs: 44)),
      FileFingerprint(path: "relative.h", policy: ffpTimestamp,
        metadata: FileMetadata(kind: ffkRegular, sizeBytes: 55, mtimeNs: 66))]
    check digestHex(computeStrongFingerprint(weak, inputs)) ==
      "28c642b92be7b7deafe4cc2394d8a4f0c99d9e0e1c3a8e6de09ee44d7ddb3a51"
    check digestHex(computeStrongFingerprint(weak, inputs, [
        EnvFingerprint(name: "SOURCE_DATE_EPOCH", present: true, value: "17"),
        EnvFingerprint(name: "CFLAGS", present: false, value: "")])) ==
      "5b03cfce4f66a4cc78d246c58ebfa898eb4767db766c584e1ba1eec2b98a6e07"

proc unhex(hex: string): seq[byte] =
  var i = 0
  while i + 1 < hex.len:
    result.add(byte(parseHexInt(hex[i .. i + 1])))
    i += 2

# Byte-for-byte output of a build of the PARENT COMMIT: `V3Hex` and `V4Hex`
# are what its `encodeActionResultRecord` produced for a record with and
# without observed environment inputs; `V2ContainerHex` is a whole `.rec`
# container its `writePerEdgeRecords` wrote, trailer and all. They are pasted
# from that binary's output rather than re-derived here, because a fixture a
# test computes for itself only proves that two functions in one repository
# agree with each other.
const
  V3Hex =
    "5242415203000001ff0a7492dcea8b2d164fa295cd71a82be0f776350af9943e" &
    "11b1557feb1f72ef00030000001a0000002f776f726b2f636865636b6f75742f" &
    "7372632f616c7068612e6300010b000000000000001600000000000000001900" &
    "00002f776f726b2f636865636b6f75742f7372632f626574612e630001210000" &
    "00000000002c00000000000000000a00000072656c61746976652e6800013700" &
    "000000000000420000000000000000000128c642b92be7b7deafe4cc2394d8a4" &
    "f0c99d9e0e1c3a8e6de09ee44d7ddb3a5100010000000b0000006f75742f616c" &
    "7068612e6f014d000000000000005800000000000000060000010bfb98276058" &
    "9878c1fb3d6995bef2709347eefd76ef57674b7cae2b545fd0d74d0000000000" &
    "0000"
  V4Hex =
    "5242415204000001ff0a7492dcea8b2d164fa295cd71a82be0f776350af9943e" &
    "11b1557feb1f72ef00030000001a0000002f776f726b2f636865636b6f75742f" &
    "7372632f616c7068612e6300010b000000000000001600000000000000001900" &
    "00002f776f726b2f636865636b6f75742f7372632f626574612e630001210000" &
    "00000000002c00000000000000000a00000072656c61746976652e6800013700" &
    "0000000000004200000000000000000200000011000000534f555243455f4441" &
    "54455f45504f4348010200000031370600000043464c41475300000000000001" &
    "5b03cfce4f66a4cc78d246c58ebfa898eb4767db766c584e1ba1eec2b98a6e07" &
    "00010000000b0000006f75742f616c7068612e6f014d00000000000000580000" &
    "0000000000060000010bfb982760589878c1fb3d6995bef2709347eefd76ef57" &
    "674b7cae2b545fd0d74d00000000000000"
  V2ContainerHex =
    "52425045020001000000220100005242415203000001ff0a7492dcea8b2d164f" &
    "a295cd71a82be0f776350af9943e11b1557feb1f72ef00030000001a0000002f" &
    "776f726b2f636865636b6f75742f7372632f616c7068612e6300010b00000000" &
    "000000160000000000000000190000002f776f726b2f636865636b6f75742f73" &
    "72632f626574612e63000121000000000000002c00000000000000000a000000" &
    "72656c61746976652e6800013700000000000000420000000000000000000128" &
    "c642b92be7b7deafe4cc2394d8a4f0c99d9e0e1c3a8e6de09ee44d7ddb3a5100" &
    "010000000b0000006f75742f616c7068612e6f014d0000000000000058000000" &
    "00000000060000010bfb982760589878c1fb3d6995bef2709347eefd76ef5767" &
    "4b7cae2b545fd0d74d00000000000000394e85670100000000000000"
  LegacyContainerName =
    "28c642b92be7b7deafe4cc2394d8a4f0c99d9e0e1c3a8e6de09ee44d7ddb3a51.rec"
  LegacyStrongHex =
    "28c642b92be7b7deafe4cc2394d8a4f0c99d9e0e1c3a8e6de09ee44d7ddb3a51"

suite "the duration rows beside the counts":
  ## `actionRecordDecodeNanoStats` is a STOPWATCH, and the header of this file
  ## explains at length why C1 and C4 are asserted with counts instead. The
  ## duration rows do not restate C1 or C4; they answer a question the counts
  ## cannot — "what share of a consultation is the record read and decode?" —
  ## and that is the question a milestone budget is written against. MAC-3 was
  ## budgeted at ~8 ms against a term since measured at ~0.4 ms, and these
  ## rows rendered a literal `0.0` throughout, which reads as "measured, and
  ## free" when it meant "never measured".
  ##
  ## So the cases below do not assert a DURATION, and no check here can go red
  ## because the machine is busy. They assert the three things a duration row
  ## can be wrong about without anyone noticing: that it is wired at all, that
  ## it is reset with its count, and that the read and the decode are priced
  ## into DIFFERENT rows rather than both into each.

  proc manyInputRecord(tag: string; inputs: int): ActionResultRecord =
    result = ActionResultRecord(
      weakFingerprint: weakOf(tag),
      policy: ffpTimestamp,
      outputPayloadKind: opkMetadataOnly)
    for i in 0 ..< inputs:
      result.inputs.add(FileFingerprint(
        path: "/a/long/shared/checkout/prefix/src/unit" & $i & ".c",
        policy: ffpTimestamp,
        metadata: FileMetadata(kind: ffkRegular, sizeBytes: uint64(i),
          mtimeNs: 2)))
    result.strongFingerprint = computeStrongFingerprint(
      result.weakFingerprint, result.inputs)

  test "the decode row is wired, is reset with its count, and tracks the work":
    let small = encodeActionResultRecord(manyInputRecord("nanos.small", 1))
    let large = encodeActionResultRecord(manyInputRecord("nanos.large", 2000))

    resetOutputStateCheckStats()
    # Before any decode. If `resetOutputStateCheckStats` stopped clearing the
    # accumulator this is where it shows: the suites above have already run
    # thousands of decodes in this process, so a surviving value is large and
    # this check is nowhere near a boundary.
    check actionRecordDecodeNanoStats().decode == 0

    for _ in 0 ..< 50:
      discard decodeActionResultRecord(small)
    let smallNanos = actionRecordDecodeNanoStats().decode
    check actionRecordDecodeStats().records == 50
    # Wired at all. A monotonic clock cannot report zero across 50 decodes of
    # even a one-input record, so this is the accumulator's existence and not
    # a statement about how fast decoding is.
    check smallNanos > 0

    resetOutputStateCheckStats()
    check actionRecordDecodeNanoStats().decode == 0
    for _ in 0 ..< 50:
      discard decodeActionResultRecord(large)
    let largeNanos = actionRecordDecodeNanoStats().decode
    check actionRecordDecodeStats().records == 50

    # NOT VACUOUS. 2,000 inputs against 1, the same number of decodes, the
    # same process. A row that accumulated a CONSTANT — a fixed overhead, or
    # the timer's own cost — passes `> 0` and fails here. The bound is 10x for
    # 2,000x the inputs, so it says the row moves with the work; it is not a
    # performance assertion and ambient load cannot redden it.
    check largeNanos > smallNanos * 10

  test "the read and the decode are priced into different rows":
    ## The hazard this closes is a one-line edit: widening the container timer
    ## in `readRecContainer` to span `decodePerEdgeFileWithSeq` as well as the
    ## `readFile`. Nothing about the resulting numbers looks wrong — both rows
    ## stay positive and both stay plausible — and the container row silently
    ## starts reporting the decode as I/O, which is the error that sends a
    ## milestone after the wrong half of a term.
    ##
    ## The check is arithmetic, not a threshold: `container` and `decode` are
    ## timed over sub-intervals of the single `readHotRecord` call below, and
    ## disjoint sub-intervals of an interval cannot sum to more than it. It
    ## therefore cannot go red on a slow machine — only on an overlap.
    ##
    ## The record carries 2,000 inputs so the decode is a large share of the
    ## read; if it were a small one, double-counting it would still fit inside
    ## the elapsed time and this would pass while the rows were wrong. The
    ## margin is real but not large, and it is written down rather than
    ## assumed: measured here at container≈65-80us, decode≈415us, elapsed
    ## ≈850-890us, and the widened-timer mutation was RUN and pushed the sum
    ## to 1,102us against an elapsed of 917us.
    var f = openFixture("nanos-split")
    defer: closeFixture(f)
    let weak = weakOf("nanos.split")
    var inputs: seq[string] = @[]
    for i in 0 ..< 2000:
      let p = f.workRoot / ("wide" & $i & ".c")
      writeFile(p, "int w" & $i & "(void){return " & $i & ";}\n")
      inputs.add(p)
    let outputPath = f.workRoot / "wide.o"
    writeFile(outputPath, "object-bytes\n")
    discard f.cache.recordActionResult(f.store, weak, ffpTimestamp,
      inputs, [outputPath], outputRoot = "", storeOutputBlobs = true)

    resetOutputStateCheckStats()
    let started = getMonoTime()
    let hot = f.cache.readHotRecord(weak)
    let elapsed = (getMonoTime() - started).inNanoseconds
    check hot.found
    check hot.record.inputs.len == 2000

    let nanos = actionRecordDecodeNanoStats()
    # The premise: this read really did open a container, really did decode
    # one, and really did read a sidecar. Without all three, the sum below is
    # trivially satisfied.
    check actionRecordDecodeStats().containerReads == 1
    check actionRecordDecodeStats().records == 1
    check actionRecordDecodeStats().sidecarReads == 1
    check nanos.container > 0
    check nanos.decode > 0
    # The SIDECAR row is the third of the three that used to print a literal
    # `0.0`, and it was the one with nothing behind it: deleting both sidecar
    # timers in `readRecContainer` outright left every case in this suite
    # green. A row that silently stopped accumulating would report 0.0 —
    # which is the exact "measured, and free" reading this milestone exists
    # to stop — so it gets the same wired-at-all check as the other two.
    check nanos.sidecar > 0

    # Same disjointness argument as before, now over three sub-intervals
    # instead of two, so it still cannot go red on a slow machine. Including
    # the sidecar term also WIDENS the margin against the widened-container
    # mutation rather than narrowing it: measured here at container≈65-72us,
    # decode≈407-440us, sidecar≈21-25us against an elapsed of ≈850-912us.
    check nanos.container + nanos.decode + nanos.sidecar <= elapsed

suite "records written before the trust epoch are refused":
  ## INVERTED, DELIBERATELY. This suite used to be called "records written
  ## before the format change still read" and asserted that a v3/v4 record and
  ## a legacy container kept working, on the §5.5 "Compatibility" reasoning
  ## that "a cache full of records this binary's predecessor wrote must keep
  ## working, or upgrading reprobuild silently discards every warm build on
  ## the machine".
  ##
  ## That reasoning was correct for a FORMAT bump and is wrong for a TRUST
  ## one. Every record version that existed before
  ## `ActionRecordVersionEvidenceEpoch` — 2, 3, 4 and 5 — was written by a
  ## binary whose no-evidence publish guard was dead, so those records are
  ## internally consistent but were never validated against anything, and no
  ## predicate can pick the bad ones out (see the constant's own comment).
  ## Discarding every warm build on the machine is not a regrettable side
  ## effect here; it is the remediation. The fixtures are kept exactly as they
  ## were so that what changed is visibly the VERDICT and not the input.

  test "a v3 record produced by an older binary is refused, not decoded":
    ## Refused rather than misread: the decoder raises on the version word
    ## before it interprets a single byte of the body, so there is no path on
    ## which these bytes are parsed under the wrong schema.
    expect EnvelopeError:
      discard decodeActionResultRecord(unhex(V3Hex))

  test "a v4 record produced by an older binary is refused, env included":
    expect EnvelopeError:
      discard decodeActionResultRecord(unhex(V4Hex))

  test "a container written by an older binary reads as EMPTY, not as an error":
    ## End to end, not just the codec, and this is the case that matters most:
    ## the drain is only safe if a pre-epoch container degrades to a cache
    ## MISS. If it escaped as an exception it would take down builds that
    ## merely happen to have a warm cache directory.
    ##
    ## The `.rec` file dropped here is the exact byte sequence an older
    ## `writePerEdgeRecords` produced — the state of every edge directory in
    ## every cache on every machine right now.
    var f = openFixture("legacy-container")
    defer: closeFixture(f)
    let weak = weakOf("legacy-fixture-edge")
    let dir = f.edgeDir(weak)
    createDir(dir)
    var raw = ""
    for b in unhex(V2ContainerHex):
      raw.add(char(b))
    writeFile(dir / LegacyContainerName, raw)

    # No raise, and nothing servable comes out of it.
    let union = f.cache.loadPerEdgeRecords(weak)
    check union.len == 0

    resetOutputStateCheckStats()
    let hot = f.cache.readHotRecord(weak)
    check not hot.found

    # The file is left ALONE rather than deleted. Draining is a read-side
    # refusal; reaching in and unlinking a user's cache entries would be a
    # second, much larger decision, and `repro store gc` already owns it.
    check fileExists(dir / LegacyContainerName)

  test "the record this binary writes is at the epoch, and only that decodes":
    ## The boundary from the other side. A bump that left the version word
    ## alone would be the dangerous case: an old reader would parse new bytes
    ## as if they were old ones.
    var record = ActionResultRecord(
      weakFingerprint: weakOf("boundary"),
      policy: ffpTimestamp,
      outputPayloadKind: opkMetadataOnly)
    record.inputs = @[FileFingerprint(path: "/a/b.c", policy: ffpTimestamp,
      metadata: FileMetadata(kind: ffkRegular, sizeBytes: 1, mtimeNs: 2))]
    let encoded = encodeActionResultRecord(record)
    let version = uint16(encoded[4]) or (uint16(encoded[5]) shl 8)
    # version-literal-ok: a deliberate PIN on the version an env-free
    # record is stamped with, and the counterpart to the DERIVED refusal
    # loop below. The pin is supposed to redden on a bump; the loop is
    # supposed not to. Moved 6 -> 8 by the shared identity function's trust
    # epoch (`ActionRecordVersionIdentityEpoch`: earlier records state no
    # executable bit and no special file).
    check version == 8'u16
    check decodeActionResultRecord(encoded).inputs.len == 1

    # Every untrusted version is refused on bytes that are otherwise a valid
    # frame — 5 included. 5 is the one worth naming: it is what a binary
    # built from mainline writes today, and accepting it would drain the old
    # records while leaving the recent ones, which is the failure mode this
    # whole change exists to avoid.
    #
    # DERIVED, not hand-listed. This file carried a second copy of the
    # `[2, 3, 4, 5]` list -- the same list, with the same prose, in
    # `test_m10_observed_env_cache_key` and `t_dark_window_...` too. All
    # three were written when the epoch was 6 and all three survived the
    # move to 7 green while silently ceasing to cover 6. The pin above
    # (`check version == 6'u16`) is the assertion that is SUPPOSED to
    # redden on a bump; this is the probe that must not.
    let refused = actionRecordVersionsThisBuildRefuses()
    check refused.len > 0
    # version-literal-ok: the shared identity function's epoch
    # (`ActionRecordVersionIdentityEpoch`) makes 6 and 7 untrusted -- they
    # state no executable bit and no special file. A pin, because the derived
    # loop below would not notice them being trusted again.
    check 6'u16 in refused
    check 7'u16 in refused
    for stale in refused:
      var patched = encoded
      patched[4] = byte(stale and 0xff'u16)
      patched[5] = byte((stale shr 8) and 0xff'u16)
      expect EnvelopeError:
        discard decodeActionResultRecord(patched)

    # And an unknown FUTURE version is refused rather than guessed at, which
    # is the same rule applied in the same direction.
    var future = encoded
    let unknown = firstUnknownActionRecordVersion()
    future[4] = byte(unknown and 0xff'u16)
    future[5] = byte((unknown shr 8) and 0xff'u16)
    expect EnvelopeError:
      discard decodeActionResultRecord(future)

suite "C1 — the index arm's two premises are CHECKED, not assumed":
  ## The lazy walk stops at the first weak match going newest→oldest, and it
  ## is the union read's answer only because of two facts about the directory
  ## it is walking:
  ##
  ##   * a container holds records carrying the strong fingerprint it is
  ##     NAMED for, so two containers in one edge directory contribute
  ##     disjoint strong fingerprints and the union read's cross-container
  ##     dedup can never drop a NEWER record on account of an older one; and
  ##   * the sequence the walk ordered on — read out of the trailer without
  ##     decoding anything — is the sequence a full decode reports.
  ##
  ## Neither is this reader's to guarantee. A cache root is shared with other
  ## binaries and with older and newer builds of this one, so both are
  ## checked at runtime and a failed check returns to the alias and then to
  ## the union read. These two cases are that check firing.
  ##
  ## BOTH ARE BUILT SO THE GUARD CHANGES THE ANSWER, not merely the cost. A
  ## case in which deleting the guard only changed which arm replied would
  ## stay green with the guard deleted, which is the failure this whole
  ## campaign keeps finding; each case below therefore pins the RECORD, and
  ## pins it against a Tier-1-only reader over the same directory rather
  ## than against a number typed into the test.

  proc perEdgeHeader(count: uint32): string =
    ## `encodePerEdgeFile`'s 10-byte header, written out here rather than
    ## exported: these cases forge containers the production writer will not
    ## write, so they cannot obtain the bytes from it.
    result = "RBPE"
    result.add(char(2))    # PerEdgeFileVersion — the sequence-trailer format
    result.add(char(0))
    for i in 0 ..< 4:
      result.add(char((count shr (8 * uint32(i))) and 0xff'u32))

  proc seqTrailer(value: uint64): string =
    for i in 0 ..< 8:
      result.add(char((value shr (8 * uint64(i))) and 0xff'u64))

  proc frameOf(container: string): string =
    ## The single RBAR frame — length word, payload and tail checksum — out
    ## of a one-record container, so a forged container can be assembled
    ## from frames a real writer produced and every checksum in it is real.
    container[10 ..< container.len - 8]

  test "a MISFILED container is refused, and the union read's answer stands":
    var f = shmFixture("misfiled")
    defer: closeFixture(f)
    onTheIndexArm f:
      let weak = weakOf("index.misfiled")
      # The OLDER container, legitimately named: one input, strong S.
      let small = f.recordVariant(weak, 0)
      let sName = digestHex(small.strongFingerprint) & ".rec"
      let sBytes = readFile(f.edgeDir(weak) / sName)
      # The NEWER container, legitimately named: seven inputs, strong X.
      let wide = f.recordVariant(weak, 6)
      let xName = digestHex(wide.strongFingerprint) & ".rec"
      f.completeTheIndex(weak)
      check f.recNames(weak).len == 2

      # Forge a container holding the SEVEN-input record while carrying the
      # ONE-input record's strong fingerprint — written by the production
      # writer, so the frame and its checksum are real — and then move it
      # under the WRONG name. The two containers now share a strong
      # fingerprint, which is exactly the premise being broken.
      var mislabelled = wide
      mislabelled.strongFingerprint = small.strongFingerprint
      f.cache.writePerEdgeRecords(weak, [mislabelled])
      let forged = readFile(f.edgeDir(weak) / sName)
      writeFile(f.edgeDir(weak) / sName, sBytes)
      writeFile(f.edgeDir(weak) / xName, forged)

      resetOutputStateCheckStats()
      let hot = f.cache.readHotRecord(weak)
      check hot.found
      # The guard fired. The arm counted its resolved hit and then declined,
      # so the consultation finished on the union read — the documented
      # degradation, and the one an unresolvable reference already takes.
      check actionIndexStats().resolvedHits == 1
      check actionIndexStats().unionFallbacks == 1

      # THE ASSERTION THE GUARD EXISTS FOR, and it is not a typed-in number:
      # a Tier-1-only reader over the same directory is asked what the union
      # read makes of it. The older container is ordered first and
      # contributes the strong fingerprint, so the newer container's record
      # is deduped away and the ONE-input record survives. A walk that
      # trusted the file name would have stopped at the newest container and
      # answered with the SEVEN-input record instead.
      var tier1 = openActionCache(f.root / "action-cache", attachShm = false)
      defer: tier1.closeShmTier()
      let union = tier1.loadPerEdgeRecords(weak)
      check union.len == 1
      check union[^1].inputs.len == 1
      check hot.record.inputs.len == union[^1].inputs.len

  test "a container whose scanned order the DECODE disputes is refused":
    var f = shmFixture("seq-dispute")
    defer: closeFixture(f)
    onTheIndexArm f:
      let weak = weakOf("index.seq-dispute")
      # Oldest: five inputs. Newest: one input, and the container this case
      # forges over.
      discard f.recordVariant(weak, 4)
      let small = f.recordVariant(weak, 0)
      let sName = digestHex(small.strongFingerprint) & ".rec"
      let sBytes = readFile(f.edgeDir(weak) / sName)
      f.completeTheIndex(weak)
      check f.recNames(weak).len == 2

      # A container the ORDERING scan walks to the end and a full decode
      # stops halfway through. Frame 0 is this binary's own record; frame 1
      # is the pre-epoch record above — checksum-valid, and REFUSED by
      # `decodeRecord` rather than decoded; frame 2 is frame 0 again, there
      # only so the decoder's `break` leaves bytes between where it stopped
      # and the trailer. `decodePerEdgeFileWithSeq` therefore reports
      # sequence 0 where `scanPerEdgeFileWriteSequence` reports 4242 — the
      # shape the scan's own docstring names, and what a record written by a
      # NEWER reprobuild sharing this cache root looks like.
      var legacy = ""
      for b in unhex(V2ContainerHex):
        legacy.add(char(b))
      let good = frameOf(sBytes)
      let stale = frameOf(legacy)
      writeFile(f.edgeDir(weak) / sName,
        perEdgeHeader(3) & good & stale & good & seqTrailer(4242'u64))

      resetOutputStateCheckStats()
      let hot = f.cache.readHotRecord(weak)
      check hot.found
      check actionIndexStats().resolvedHits == 1
      check actionIndexStats().unionFallbacks == 1

      # Same shape of assertion as above. The forged container decodes to
      # sequence 0, so a Tier-1 reader orders it OLDEST and answers with the
      # five-input record; a walk that trusted the scanned 4242 would have
      # stopped at it and answered with the one-input record.
      var tier1 = openActionCache(f.root / "action-cache", attachShm = false)
      defer: tier1.closeShmTier()
      let union = tier1.loadPerEdgeRecords(weak)
      check union.len == 2
      check union[^1].inputs.len == 5
      check hot.record.inputs.len == union[^1].inputs.len
