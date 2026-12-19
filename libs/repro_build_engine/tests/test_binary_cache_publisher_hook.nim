## M9.L.4-refactor Step A — engine-side binary-cache publisher hook.
##
## Verifies that the engine's new ``BinaryCachePublisher`` closure
## seam fires exactly when the action carries
## ``publishToBinaryCache = true`` AND
## ``cacheEntryIdentity.isSome`` AND the engine is configured with a
## non-nil ``binaryCachePublisher`` AND the action completes
## successfully. All other combinations leave the publisher
## un-invoked.
##
## The test fakes the publisher closure with a mutable capture so the
## assertions can inspect every recorded invocation byte-for-byte.
## No network, no HTTP server, no disk-IO beyond the engine's own
## CAS / action-cache for the one ``bakWriteText`` action under test.
##
## See ``libs/repro_build_engine/src/repro_build_engine.nim``
## §publishBinaryCacheBundle + ``BuildAction.publishToBinaryCache`` /
## ``BuildAction.cacheEntryIdentity`` / ``BuildEngineConfig.
## binaryCachePublisher`` for the seam under test.

import std/[options, os, strutils, unittest]

from repro_test_support import testCaseScratchSlug

import repro_binary_cache_client/cache_key
import repro_binary_cache_server/types as bcsTypes
import repro_build_engine
import repro_hash
import repro_local_store

# Every case here calls ``resetTmp`` (removeDir + createDir), and under the
# binary-runner protocol the cases of one binary run as CONCURRENT PROCESSES
# — ``<binary> --run "<suite>::<case>"``, one process each. A fixed path is
# therefore shared mutable state between them: one case's reset deletes the
# cache root another case has an open sqlite store on, which surfaces as
# ``disk I/O error`` on ``PRAGMA journal_mode = WAL`` or as a missing output
# file, never as an assertion failure. ``testCaseScratchSlug`` makes the tree
# private to the process running ONE case; whole-binary execution (one
# process, cases strictly sequential) keeps the single directory it had.
let TmpDir = "build/test-tmp/test_binary_cache_publisher_hook-" &
  testCaseScratchSlug()

proc resetTmp() =
  if dirExists(TmpDir):
    removeDir(TmpDir)
  createDir(TmpDir)

# ---------------------------------------------------------------------------
# Fixtures.
# ---------------------------------------------------------------------------

type
  Recorder = ref object
    ## Mutable capture for the mock publisher closure. ``invocations``
    ## holds every request the engine handed off; ``returnOk`` controls
    ## the synthetic response so we can exercise the soft-fail branch.
    invocations: seq[BinaryCachePublishRequest]
    returnOk: bool
    statusCode: int
    error: string
    bytesUploaded: int

proc newRecorder(returnOk: bool = true; statusCode = 200; bytesUploaded = 1024;
                 error = ""): Recorder =
  result = Recorder(
    invocations: @[],
    returnOk: returnOk,
    statusCode: statusCode,
    error: error,
    bytesUploaded: bytesUploaded)

proc makePublisher(recorder: Recorder): BinaryCachePublisher =
  result = proc(req: BinaryCachePublishRequest):
      BinaryCachePublishResult {.gcsafe, closure.} =
    recorder.invocations.add(req)
    BinaryCachePublishResult(
      ok: recorder.returnOk,
      statusCode: recorder.statusCode,
      error: recorder.error,
      bytesUploaded: recorder.bytesUploaded)

proc stubIdentity(packageName, packageVersion, providerRevision: string):
    CacheEntryIdentity =
  result = newCacheEntryIdentity(
    packageName = packageName,
    packageVersion = packageVersion,
    platform = bcsTypes.PlatformTriple(
      cpu: "x86_64", os: "linux", abi: "gnu", libcVariant: "glibc"),
    toolchain = bcsTypes.ToolchainIdentity(
      name: "stub", version: "1", hostLdSoAbi: "", extraFingerprint: ""),
    providerRevision = providerRevision)

proc fingerprintForPayload(payload: string): ContentDigest =
  casDigest(payload.toOpenArrayByte(0, payload.high),
            domain = hdActionFingerprint)

proc oneAction(outputPath, payload: string;
               publish: bool;
               identity: Option[CacheEntryIdentity];
               fingerprintToken = "default";
               publishPrefix = ""): BuildGraph =
  let action = BuildAction(
    governingLockIdentity: lockIdentityOutsideSolvedGraph(),
    kind: bakWriteText,
    id: "t-bcp-write",
    deps: @[],
    inputs: @[],
    outputs: @[outputPath],
    cacheable: true,
    actionCachePolicy: ffpTimestamp,
    weakFingerprint: fingerprintForPayload(payload & "|" & fingerprintToken),
    builtinText: payload,
    publishToBinaryCache: publish,
    cacheEntryIdentity: identity,
    declaredOutputs:
      if publishPrefix.len > 0: @[publishPrefix] else: @[])
  graph(@[action], newSeq[BuildPool]())

proc producerCfg(cacheRoot: string; recorder: Recorder): BuildEngineConfig =
  result = defaultBuildEngineConfig(cacheRoot)
  result.maxParallelism = 1
  result.deferLocalOutputBlobs = false
  result.binaryCachePublisher = makePublisher(recorder)

# ---------------------------------------------------------------------------
# Tests.
# ---------------------------------------------------------------------------

suite "M9.L.4-refactor Step A — engine binary-cache publisher hook":

  test "an incomplete package identity preserves local builds but never publishes":
    resetTmp()
    let cacheRoot = TmpDir / "cache-incomplete-identity"
    let outputPath = absolutePath(TmpDir / "incomplete-identity" / "hello.txt")
    createDir(parentDir(outputPath))
    var identity = stubIdentity("pending", "1", "entry-only-revision")
    identity.addOption("repro.identity.pending", "source package identity")
    let recorder = newRecorder()
    let g = oneAction(outputPath, "local payload\n", true, some(identity))
    var config = producerCfg(cacheRoot, recorder)
    config.publishCachedResults = true
    # A tagged but incomplete package must not fall through to the
    # intermediate publisher either, on a cold build or a warm backfill.
    config.binaryCacheIntermediateScope = true
    for warm in [false, true]:
      let built = runBuild(g, config)
      require built.results.len == 1
      check built.results[0].status in {asSucceeded, asUpToDate, asCacheHit}
      check built.results[0].launched == not warm
      check readFile(outputPath) == "local payload\n"
      check recorder.invocations.len == 0
      var refused = false
      for event in built.trace:
        if event.event == "binary-cache-identity-incomplete":
          refused = true
      check refused

  test "explicit materialized publication refuses an incomplete identity":
    resetTmp()
    let outputPath = absolutePath(TmpDir / "pending-prefix" / "hello.txt")
    createDir(parentDir(outputPath))
    writeFile(outputPath, "existing payload\n")
    var identity = stubIdentity("pending", "1", "entry-only-revision")
    identity.addOption("repro.identity.pending", "source package identity")
    let recorder = newRecorder()
    let g = oneAction(outputPath, "not run\n", true, some(identity))
    let published = publishMaterializedBinaryCacheEntries(g,
      makePublisher(recorder))
    require published.results.len == 1
    check published.results[0].status == asFailed
    check not published.results[0].launched
    check "incomplete binary-cache identity" in published.results[0].stderr
    check recorder.invocations.len == 0
    check readFile(outputPath) == "existing payload\n"

  test "publisher fires on success when flag + identity + closure are all set":
    resetTmp()
    let cacheRoot = TmpDir / "cache-fires"
    let outputPath = absolutePath(TmpDir / "outputs-fires" / "hello.txt")
    createDir(cacheRoot)
    createDir(splitPath(outputPath).head)

    let recorder = newRecorder()
    let identity = stubIdentity("test-pkg", "1.0.0", "rev-fires")
    let payload = "binary-cache fires\n"

    let g = oneAction(
      outputPath, payload,
      publish = true,
      identity = some(identity),
      fingerprintToken = "fires",
      publishPrefix = absolutePath(TmpDir / "outputs-fires"))
    let res = runBuild(g, producerCfg(cacheRoot, recorder))
    check res.results.len == 1
    check res.results[0].status == asSucceeded
    check fileExists(outputPath)
    check recorder.invocations.len == 1
    let req = recorder.invocations[0]
    check req.actionId == "t-bcp-write"
    check req.identity.packageName == "test-pkg"
    check req.identity.packageVersion == "1.0.0"
    check req.identity.providerRevision == "rev-fires"
    check req.publishPrefix == absolutePath(TmpDir / "outputs-fires")
    check req.declaredOutputs == @[outputPath]
    check req.recordOutputs.len == 1
    check req.recordOutputs[0] == outputPath
    var sawPublished = false
    for event in res.trace:
      if event.actionId == "t-bcp-write" and
          event.event == "binary-cache-published":
        sawPublished = true
        check event.detail == "status=200 bytes=1024"
    check sawPublished

  test "cache hits are not published by default":
    resetTmp()
    let cacheRoot = TmpDir / "cache-hit-default"
    let outputPath = absolutePath(TmpDir / "outputs-hit-default" / "hit.txt")
    createDir(cacheRoot)
    createDir(splitPath(outputPath).head)
    let identity = stubIdentity("test-pkg", "1.0.0", "rev-hit-default")
    let g = oneAction(outputPath, "cached payload\n", publish = true,
      identity = some(identity), fingerprintToken = "hit-default")

    let initialRecorder = newRecorder()
    discard runBuild(g, producerCfg(cacheRoot, initialRecorder))
    check initialRecorder.invocations.len == 1

    let hitRecorder = newRecorder()
    let hit = runBuild(g, producerCfg(cacheRoot, hitRecorder))
    check hit.results.len == 1
    check hit.results[0].status == asCacheHit
    check hitRecorder.invocations.len == 0

  test "opt-in publishes a validated metadata-only cache hit":
    resetTmp()
    let cacheRoot = TmpDir / "cache-hit-backfill"
    let outputPath = absolutePath(TmpDir / "outputs-hit-backfill" / "hit.txt")
    createDir(cacheRoot)
    createDir(splitPath(outputPath).head)
    let identity = stubIdentity("test-pkg", "1.0.0", "rev-hit-backfill")
    let g = oneAction(outputPath, "backfill payload\n", publish = true,
      identity = some(identity), fingerprintToken = "hit-backfill")

    var initialCfg = defaultBuildEngineConfig(cacheRoot)
    initialCfg.maxParallelism = 1
    initialCfg.deferLocalOutputBlobs = true
    initialCfg.rebuildMissingOutputsOnCacheHit = true
    let initial = runBuild(g, initialCfg)
    check initial.results.len == 1
    check initial.results[0].status == asSucceeded

    let recorder = newRecorder()
    var backfillCfg = defaultBuildEngineConfig(cacheRoot)
    backfillCfg.maxParallelism = 1
    backfillCfg.deferLocalOutputBlobs = true
    backfillCfg.rebuildMissingOutputsOnCacheHit = true
    backfillCfg.binaryCachePublisher = makePublisher(recorder)
    backfillCfg.publishCachedResults = true
    let backfill = runBuild(g, backfillCfg)
    check backfill.results.len == 1
    check backfill.results[0].status == asUpToDate
    check recorder.invocations.len == 1
    check recorder.invocations[0].declaredOutputs == @[outputPath]

  test "materialized backfill publishes without launching the action":
    resetTmp()
    let prefix = absolutePath(TmpDir / "materialized-prefix")
    let outputPath = prefix / "artifact.txt"
    createDir(prefix)
    writeFile(outputPath, "already built\n")
    let recorder = newRecorder()
    let identity = stubIdentity("materialized-pkg", "2.0", "materialized-rev")
    let g = oneAction(
      outputPath, "would overwrite this\n",
      publish = true,
      identity = some(identity),
      fingerprintToken = "materialized",
      publishPrefix = prefix)

    let backfill = publishMaterializedBinaryCacheEntries(
      g, makePublisher(recorder))
    check backfill.results.len == 1
    check backfill.results[0].status == asUpToDate
    check not backfill.results[0].launched
    check backfill.results[0].reason ==
      "materialized-binary-cache-published key=" &
        deriveActionCacheKeyHex(g.actions[0])
    check readFile(outputPath) == "already built\n"
    check recorder.invocations.len == 1
    check recorder.invocations[0].publishPrefix == prefix
    check recorder.invocations[0].identity.packageName == "materialized-pkg"

  test "materialized backfill refuses a netDenied process with no known level":
    # SRE-M3 (Sandbox-And-Monitoring.md, "Where M3-b and M3-w1 apply",
    # reading (b)): a backfilled tree has no execution record, so a
    # `netDenied` process action the rule covers fails closed. The escape
    # hatch takes it out of the rule, and it publishes (the control).
    # Falsifying mutation: removing the gate from
    # `publishMaterializedBinaryCacheEntries` (the refused case publishes).
    for hatched in [false, true]:
      checkpoint "hatched=" & $hatched
      resetTmp()
      let prefix = absolutePath(TmpDir / "materialized-net")
      let outputPath = prefix / "artifact.txt"
      createDir(prefix)
      writeFile(outputPath, "already built\n")
      let recorder = newRecorder()
      var g = oneAction(outputPath, "unused\n", publish = true,
        identity = some(stubIdentity("net-pkg", "1.0", "net-rev")),
        fingerprintToken = "materialized-net", publishPrefix = prefix)
      g.actions[0].kind = bakProcess
      g.actions[0].argv = @["/bin/true"]
      g.actions[0].networkMode = netDenied
      if hatched:
        g.actions[0].networkEscapeHatch =
          "the test's fixture server is the edge's subject"
      let backfill = publishMaterializedBinaryCacheEntries(
        g, makePublisher(recorder))
      require backfill.results.len == 1
      if hatched:
        check recorder.invocations.len == 1
      else:
        check recorder.invocations.len == 0
        check backfill.results[0].reason ==
          "materialized-binary-cache-publish-refused"
        check "states no network confinement level" in
          backfill.results[0].stderr or
          "observed" in backfill.results[0].stderr

  test "materialized backfill rejects a prefix without action outputs":
    resetTmp()
    let prefix = absolutePath(TmpDir / "incomplete-materialized-prefix")
    let outputPath = prefix / "completion.stamp"
    createDir(prefix)
    let recorder = newRecorder()
    let identity = stubIdentity(
      "incomplete-materialized-pkg", "2.0", "incomplete-materialized-rev")
    let g = oneAction(
      outputPath, "would complete the prefix\n",
      publish = true,
      identity = some(identity),
      fingerprintToken = "incomplete-materialized",
      publishPrefix = prefix)

    let backfill = publishMaterializedBinaryCacheEntries(
      g, makePublisher(recorder))
    check backfill.results.len == 1
    check backfill.results[0].status == asFailed
    check backfill.results[0].stderr.startsWith(
      "materialized binary-cache action outputs are incomplete:")
    check outputPath in backfill.results[0].stderr
    check recorder.invocations.len == 0

  test "materialized backfill fails when the graph has no tagged entries":
    resetTmp()
    let outputPath = absolutePath(TmpDir / "untagged" / "artifact.txt")
    let recorder = newRecorder()
    let identity = stubIdentity("untagged-pkg", "1.0", "untagged-rev")
    let g = oneAction(
      outputPath, "not published\n",
      publish = false,
      identity = some(identity),
      fingerprintToken = "untagged")

    let backfill = publishMaterializedBinaryCacheEntries(
      g, makePublisher(recorder))
    check backfill.results.len == 1
    check backfill.results[0].status == asFailed
    check backfill.results[0].reason ==
      "materialized-binary-cache-no-entries"
    check recorder.invocations.len == 0

  test "publisher is NOT invoked when publishToBinaryCache = false":
    resetTmp()
    let cacheRoot = TmpDir / "cache-noflag"
    let outputPath = absolutePath(TmpDir / "outputs-noflag" / "noflag.txt")
    createDir(cacheRoot)
    createDir(splitPath(outputPath).head)
    let recorder = newRecorder()
    let identity = stubIdentity("test-pkg", "1.0.0", "rev-noflag")
    let g = oneAction(
      outputPath, "no-flag payload\n",
      publish = false,
      identity = some(identity),
      fingerprintToken = "noflag")
    let res = runBuild(g, producerCfg(cacheRoot, recorder))
    check res.results.len == 1
    check res.results[0].status == asSucceeded
    check recorder.invocations.len == 0

  test "publisher is NOT invoked when cacheEntryIdentity is None":
    resetTmp()
    let cacheRoot = TmpDir / "cache-noid"
    let outputPath = absolutePath(TmpDir / "outputs-noid" / "noid.txt")
    createDir(cacheRoot)
    createDir(splitPath(outputPath).head)
    let recorder = newRecorder()
    let g = oneAction(
      outputPath, "no-identity payload\n",
      publish = true,
      identity = none(CacheEntryIdentity),
      fingerprintToken = "noid")
    let res = runBuild(g, producerCfg(cacheRoot, recorder))
    check res.results.len == 1
    check res.results[0].status == asSucceeded
    check recorder.invocations.len == 0

  test "publisher is NOT invoked when closure field is nil":
    resetTmp()
    let cacheRoot = TmpDir / "cache-noclosure"
    let outputPath = absolutePath(TmpDir / "outputs-noclosure" / "noclosure.txt")
    createDir(cacheRoot)
    createDir(splitPath(outputPath).head)
    let identity = stubIdentity("test-pkg", "1.0.0", "rev-noclosure")
    let g = oneAction(
      outputPath, "no-closure payload\n",
      publish = true,
      identity = some(identity),
      fingerprintToken = "noclosure")
    var cfg = defaultBuildEngineConfig(cacheRoot)
    cfg.maxParallelism = 1
    cfg.deferLocalOutputBlobs = false
    # binaryCachePublisher intentionally left nil — engine MUST not
    # crash and MUST not attempt to invoke a nil closure.
    let res = runBuild(g, cfg)
    check res.results.len == 1
    check res.results[0].status == asSucceeded
    # No recorder to check — the test asserts no crash + successful
    # build with the publisher disabled.

  test "publisher soft-fail leaves the build succeeded":
    ## When the publisher closure returns ok=false (or raises), the
    ## engine logs into stats but the action's status MUST remain
    ## ``asSucceeded`` — publish failures NEVER abort the build.
    resetTmp()
    let cacheRoot = TmpDir / "cache-softfail"
    let outputPath = absolutePath(TmpDir / "outputs-softfail" / "softfail.txt")
    createDir(cacheRoot)
    createDir(splitPath(outputPath).head)
    let recorder = newRecorder(
      returnOk = false, statusCode = 500,
      error = "synthetic server error",
      bytesUploaded = 0)
    let identity = stubIdentity("test-pkg", "1.0.0", "rev-softfail")
    let g = oneAction(
      outputPath, "soft-fail payload\n",
      publish = true,
      identity = some(identity),
      fingerprintToken = "softfail")
    let res = runBuild(g, producerCfg(cacheRoot, recorder))
    check res.results.len == 1
    check res.results[0].status == asSucceeded
    check recorder.invocations.len == 1
    # The action's result must NOT carry the publish error as a build
    # failure. The trace retains the diagnostic for reports.
    check res.results[0].stderr == ""
    var sawFailure = false
    for event in res.trace:
      if event.actionId == "t-bcp-write" and
          event.event == "binary-cache-publish-failed":
        sawFailure = true
        check event.detail == "status=500 error=synthetic server error"
    check sawFailure
