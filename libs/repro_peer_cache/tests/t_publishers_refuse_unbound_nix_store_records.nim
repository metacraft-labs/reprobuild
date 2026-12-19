## Campaign M19, `t_publishers_refuse_unbound_nix_store_records`
## (Edge-Derived-Identities.md §3.2 item 1 and §10 decision 13 C6): a
## `/nix/store` path is input-addressed, so a record whose key binds a store
## root by its PATH alone, with no NAR hash, may not cross hosts. Another host
## can hold other bytes under the same path, and the key would match them.
##
## What is asserted, at every place such a record could leave or enter this
## host:
##   * the binary-cache publisher is not called, and the refusal names the
##     root;
##   * the peer-cache publisher hook is not called, nothing reaches the memo
##     store, and peers are not asked (`peer-cache-fetch-refused`);
##   * `publishTwoPhase` refuses it before writing anything;
##   * `installTwoPhaseBundle` refuses a record a peer serves for such a key
##     and installs nothing;
##   * the CLI wiring hands the root from the query to both ends.
##
## What binds a root by path, each driven here:
##   * the image a process action executes (a `contentAddressedRoot` tool:
##     the shell, resolved into the store);
##   * a `PATH` entry under the store (a PATH-mode tool), declared in the
##     action's environment, so its key binds it;
##   * a declared Nix provisioning receipt that names an output without its
##     NAR hash, or with a hash this store does not hold;
##   * an input the record notes as absent under a store root.
## What binds one by NAR hash, and so is published: a declared receipt
## naming a root with the hash this store holds for it. That case is the
## control that keeps the refusals honest, and shows that a tool
## provisioned through Nix stays publishable.
##
## MOCK POLICY. The build engine, the CLI's `newPeerCacheEngineHooks`, the
## on-disk CAS, action cache and memo store, the attestations and the Nix
## store queries are real. Three seams are justified:
##   * the binary-cache publisher is a recording closure, as in
##     `t_publishers_refuse_level1_records`: the question is whether the
##     engine calls it at all;
##   * the monitor capture is a prewired `monitorDepfile` in io-mon's own
##     encoding, as in `t_tool_cache_reader_never_leaves_its_host`, so every
##     record's evidence is complete and no other publication rule could
##     explain a refusal;
##   * the consumer's bundle is built the way a lookup hands one to the
##     installer, as in `t_peer_cache_refuses_timestamp_records_across_hosts`.
## The cases that need a real store path with its NAR hash (the shell's own
## store path) are skipped on a host whose shell is not in `/nix/store`.

import std/[options, os, strutils, unittest]

from repro_test_support import testCaseScratchSlug

import repro_build_engine
import repro_cas_store
import repro_core/nix_store_identity
import repro_core/paths
import repro_hash
import repro_local_store
import repro_peer_cache
import repro_cli_support/peer_cache_wiring
import repro_test_support/reasoned_skip
import io_mon/[capabilities, types, writer]

import ./m7_test_pki

let TmpDir = absolutePath("build/test-tmp/m19nix-" & testCaseScratchSlug())

const
  ActionId = "m19-unbound-nix-store"
  FakeRoot = "/nix/store/0123456789abcdfghijklmnpqrsvwxyz-unbound-tool"
  OutputText = "from the producer\n"
  ForgedHash = "sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
  NoStoreReason = "[host N/A] the shell is not in /nix/store here"

let Weak = weakFingerprintFromText("t-m19-unbound-nix-store")

proc storeRootOf(path: string): string =
  ## `/nix/store/<hash>-<name>` of a path under the store, or "".
  const prefix = "/nix/store/"
  if not path.startsWith(prefix):
    return ""
  let rest = path.substr(prefix.len)
  let slash = rest.find('/')
  if slash < 0: path else: prefix & rest[0 ..< slash]

let RealShell = expandFilename(findExe("sh"))
  ## The shell this host runs, resolved: under `/nix/store` on NixOS.
let RealRoot = storeRootOf(RealShell)

proc realNarHash(): string =
  ## The NAR hash this store holds for `RealRoot`, asked of Nix.
  let answer = newNixStoreIdentities().identityOf(RealRoot.extractFilename)
  if answer.kind == nsqBound: answer.narHash else: ""

var producerLeaf: LeafCredential

proc attestor(): LeafProvider =
  result = proc(): LeafCredential {.gcsafe, closure.} =
    {.cast(gcsafe).}:
      producerLeaf

proc writeCapture(path: string; reads: openArray[string]) =
  ## Complete monitor evidence: io-mon's backend profile records, then one
  ## read per path.
  var records = profileRecords(defaultHooksMonitorProfile())
  for read in reads:
    records.add(MonitorRecord(kind: mrFileRead, observationKind: moFileRead,
      osPid: 4242, threadId: 4242, path: read, detail: ""))
  let raw = encodeCanonical(records)
  var text = newString(raw.len)
  if raw.len > 0:
    copyMem(addr text[0], unsafeAddr raw[0], raw.len)
  writeFile(path, text)

proc newWorkspace(name: string): string =
  result = TmpDir / name / "ws"
  createDir(result / "src")
  createDir(result / "out")
  writeFile(result / "src" / "main.c", "int main;\n")

type
  Shape = object
    ## One action shape. `argv` empty: a builtin.
    argv: seq[string]
    pathEntry: string      ## a `PATH` entry declared in the environment
    receipt: string        ## the text of a declared receipt, "" for none
    absentRead: string     ## a path the capture reads and does not find

proc theAction(ws: string; shape: Shape): BuildAction =
  var inputs = @[ws / "src" / "main.c"]
  if shape.receipt.len > 0:
    let path = ws / "store" / "provisioning" / "receipts" / "tool.receipt"
    createDir(path.parentDir)
    writeFile(path, shape.receipt)
    inputs.add(path)
  let output = ws / "out" / "result.txt"
  if shape.argv.len == 0:
    result = builtinAction(bakWriteText, ActionId, cwd = ws,
      inputs = inputs, outputs = [output], cacheable = true,
      weakFingerprint = Weak, actionCachePolicy = ffpChecksum,
      text = OutputText,
      governingLockIdentity = lockIdentityOutsideSolvedGraph())
  else:
    var env: seq[string] = @[]
    if shape.pathEntry.len > 0:
      env.add("PATH=" & shape.pathEntry)
    result = action(ActionId, shape.argv & @["-c",
        "printf 'from the producer\\n' > out/result.txt"], cwd = ws,
      inputs = inputs, outputs = [output], cacheable = true,
      weakFingerprint = Weak, actionCachePolicy = ffpChecksum, env = env,
      # A closed environment, which a record needs to cross hosts at all
      # (§3.4 item 5): no other publication rule may explain a refusal.
      isolateHostEnvironment = true,
      governingLockIdentity = lockIdentityOutsideSolvedGraph())
    # Nor may the network rule (Sandbox-And-Monitoring SRE-M3): this engine
    # has no monitor driver to confine the step, so its network would be
    # unenforced, which publication refuses. The escape hatch takes the step
    # out of that rule, so the Nix-store rule is the only one in play.
    result.networkEscapeHatch =
      "the test's engine has no monitor driver to confine the step"
  var reads = @[ws / "src" / "main.c"]
  if shape.absentRead.len > 0:
    reads.add(shape.absentRead)
  let capture = ws.parentDir / "capture.iomon"
  writeCapture(capture, reads)
  result.monitorDepfile = capture

type
  Built = object
    action: BuildAction
    trace: string
    binaryPublishes: int
    peerPublishes: int
    fetches: int
    memoEntries: int

proc build(name: string; shape: Shape): Built =
  ## Builds the action once, with both publishers wired: the real peer-cache
  ## hooks over a fresh store, and a recording binary-cache publisher.
  let ws = newWorkspace(name)
  let cacheRoot = TmpDir / name / "cache"
  let storage = openPeerCacheStorage(cacheRoot)
  let hooks = newPeerCacheEngineHooks(nil, storage, nil, attestor())
  var config = defaultBuildEngineConfig(cacheRoot)
  config.maxParallelism = 1'u32
  # A process action runs directly, as in the M5 wiring test.
  config.bypassRunQuota = true
  wireEngineConfig(config, hooks, ws)
  var peerPublishes, fetches, binaryPublishes: ref int
  new(peerPublishes)
  new(fetches)
  new(binaryPublishes)
  let realPublisher = config.peerCacheActionPublisher
  config.peerCacheActionPublisher = proc (query: PeerCacheActionQuery;
      record: ActionResultRecord; cas: var CasStore) {.gcsafe, closure.} =
    {.cast(gcsafe).}:
      inc peerPublishes[]
      realPublisher(query, record, cas)
  let realFetcher = config.peerCacheActionFetcher
  config.peerCacheActionFetcher = proc (query: PeerCacheActionQuery):
      Option[seq[byte]] {.gcsafe, closure.} =
    {.cast(gcsafe).}:
      inc fetches[]
      realFetcher(query)
  config.binaryCacheIntermediateScope = true
  config.binaryCachePublisher = proc (req: BinaryCachePublishRequest):
      BinaryCachePublishResult {.gcsafe, closure.} =
    {.cast(gcsafe).}:
      inc binaryPublishes[]
    BinaryCachePublishResult(ok: true, statusCode: 200)
  let action = theAction(ws, shape)
  let run = runBuild(graph(@[action], newSeq[BuildPool]()), config)
  require run.results.len == 1
  if run.results[0].status != asSucceeded:
    # `require` quits without printing checkpoints: say why first.
    echo "action failed: ", run.results[0].reason, "\n", run.results[0].stderr
  require run.results[0].status == asSucceeded
  var trace = ""
  for event in run.trace:
    trace.add(event.event & ": " & event.detail & "\n")
  checkpoint(trace)
  Built(action: action, trace: trace,
    binaryPublishes: binaryPublishes[], peerPublishes: peerPublishes[],
    fetches: fetches[], memoEntries: storage.memo.weakFingerprints().len)

proc events(trace, event: string): seq[string] =
  for line in trace.splitLines():
    if line.startsWith(event & ": "):
      result.add(line)

proc checkRefused(built: Built; root: string; fetchRefused = true) =
  ## Neither publisher was offered the record, and each refusal names
  ## `root`. `fetchRefused`: the root is in the action's key, so peers were
  ## not asked either (an absence is in the record only).
  check built.binaryPublishes == 0
  check built.peerPublishes == 0
  check built.memoEntries == 0
  var refusals = @["binary-cache-publish-refused",
                   "peer-cache-publish-refused"]
  if fetchRefused:
    check built.fetches == 0
    refusals.add("peer-cache-fetch-refused")
  for event in refusals:
    checkpoint event
    let refused = events(built.trace, event)
    check refused.len == 1
    check refused.len == 1 and root in refused[0] and
      "NAR hash" in refused[0]

proc checkPublished(built: Built) =
  check built.binaryPublishes == 1
  check built.peerPublishes == 1
  check built.memoEntries == 1
  check built.fetches == 1
  for event in ["binary-cache-publish-refused", "peer-cache-publish-refused",
                "peer-cache-fetch-refused"]:
    check events(built.trace, event).len == 0

proc readRecordFile(path: string): ActionResultRecord =
  let raw = readFile(path)
  var bytes = newSeq[byte](raw.len)
  if raw.len > 0:
    copyMem(addr bytes[0], unsafeAddr raw[0], raw.len)
  decodeActionResultRecord(bytes)

proc producerRecord(ws, cacheRoot: string): ActionResultRecord =
  ## The producer's local record of one execution, its output blob in the
  ## CAS, published nowhere.
  var config = defaultBuildEngineConfig(cacheRoot)
  config.maxParallelism = 1'u32
  # A process action runs directly, as in the M5 wiring test.
  config.bypassRunQuota = true
  let run = runBuild(graph(@[theAction(ws, Shape())], newSeq[BuildPool]()),
    config)
  require run.results.len == 1
  require run.results[0].status == asSucceeded
  readRecordFile(dependencyEvidencePath(cacheRoot, ActionId))

proc contextFor(ws: string; unboundRoot = ""): TwoPhaseContext =
  TwoPhaseContext(peerKey: blobDigestFromBytes(Weak.bytes), cwd: ws,
    workspaceRoot: ws, portable: false, unboundNixStoreRoot: unboundRoot)

proc bundleFor(record: ActionResultRecord; producerCacheRoot: string;
               ctx: TwoPhaseContext): seq[byte] =
  ## What a lookup hands the installer for `record`: a conforming Level-0
  ## entry, its PathSet, the identities observed on this host's files and
  ## the output blobs.
  let normalized = normalizeRecord(record, ctx)
  let pathSet = pathSetOf(normalized, ctx)
  let pathSetBytes = encodePeerPathSet(pathSet)
  let pathSetDigest = digestOf(pathSetBytes)
  let identities = identitiesFor(pathSet, ctx)
  var cas = openCasStore(producerCacheRoot)
  defer: cas.close()
  var outputDigests: seq[BlobDigest] = @[]
  var blobs: seq[seq[byte]] = @[]
  for output in record.outputs:
    outputDigests.add(blobDigestFromBytes(output.blob.digest.bytes))
    blobs.add(cas.casGet(toContentHash(output.blob.digest.bytes)))
  let entry = MemoEntry(weakFingerprint: ctx.peerKey,
    pathSetDigest: pathSetDigest,
    strongFingerprint: twoPhaseStrongFingerprint(ctx.peerKey, pathSetDigest,
      identities),
    recordBytes: encodeActionResultRecord(normalized),
    outputDigests: outputDigests,
    evidenceLevel: elComplete, evidenceSource: builtinEvidence("write-text"))
  encodeTwoPhaseBundle(TwoPhaseBundle(entryBytes: encodeMemoEntry(entry),
    pathSetBytes: pathSetBytes, identities: identities, blobs: blobs))

suite "publishers refuse a record keyed on an unbound Nix store path":

  setup:
    if dirExists(TmpDir):
      removeDir(extendedPath(TmpDir))
    createDir(TmpDir)
    let identity = loadOrCreateHostIdentity(TmpDir / "id" / "host-ca.crt",
      TmpDir / "id" / "host-ca.key")
    producerLeaf = mintLeaf(identity, lrDaemon)

  test "a PATH entry under the store, in the action's key, keeps it off":
    let built = build("on-path",
      Shape(argv: @["/bin/sh"], pathEntry: FakeRoot & "/bin"))
    checkRefused(built, FakeRoot)
    check unboundNixStoreRoots(built.action) == @[FakeRoot]
    # The wiring hands a query's root to both ends.
    check twoPhaseContextOf(PeerCacheActionQuery(
      unboundNixStoreRoot: FakeRoot)).unboundNixStoreRoot == FakeRoot

  test "the executed image under the store keeps it off":
    if RealRoot.len == 0:
      skip(NoStoreReason)
    else:
      let built = build("image", Shape(argv: @[RealShell]))
      checkRefused(built, RealRoot)

  test "a receipt naming the root without a hash this store holds keeps it off":
    # By path only.
    let byPath = build("receipt-unbound", Shape(receipt: FakeRoot))
    checkRefused(byPath, FakeRoot)
    check unboundNixStoreRoots(byPath.action) == @[FakeRoot]
    # With a hash this store does not hold for it (the path is not in the
    # store at all): a receipt-shaped file is no proof by where it is.
    checkRefused(build("receipt-forged",
      Shape(receipt: FakeRoot & " nar:" & ForgedHash)), FakeRoot)
    if RealRoot.len > 0:
      # A real store path with another path's hash.
      checkRefused(build("receipt-wrong-hash",
        Shape(receipt: RealRoot & " nar:" & ForgedHash)), RealRoot)

  test "an absence the record notes under a store root keeps it off":
    let absent = FakeRoot & "/include/absent.h"
    let built = build("absent", Shape(absentRead: absent))
    # The absence is in the record, not in the action's key: peers are
    # still asked, but neither publisher is offered it.
    checkRefused(built, FakeRoot, fetchRefused = false)
    check built.fetches == 1
    check unboundNixStoreRoots(built.action).len == 0

  test "a receipt binding the root by the hash this store holds is published":
    # The control: both publishers and the fetch are reached, so the
    # refusals above are the rule's doing, not the harness's.
    checkPublished(build("plain", Shape()))
    if RealRoot.len == 0:
      skip(NoStoreReason)
    else:
      let nar = realNarHash()
      require nar.len > 0
      let built = build("receipt-bound", Shape(argv: @[RealShell],
        receipt: RealRoot & " nar:" & nar))
      checkPublished(built)

  test "publishTwoPhase refuses before writing anything":
    let ws = newWorkspace("library")
    let cacheRoot = TmpDir / "library" / "cache"
    let record = producerRecord(ws, cacheRoot)
    let store = openPeerMemoStore(TmpDir / "library" / "memo")
    var cas = openCasStore(cacheRoot)
    defer: cas.close()
    let refused = publishTwoPhase(store, cas, record,
      contextFor(ws, FakeRoot), attestor(), elComplete,
      builtinEvidence("write-text"))
    checkpoint(refused.reason)
    check not refused.published
    check FakeRoot in refused.reason
    check store.weakFingerprints().len == 0
    let pathSetBlob = digestOf(encodePeerPathSet(
      pathSetOf(normalizeRecord(record, contextFor(ws)), contextFor(ws))))
    check not cas.casExists(toContentHash(bytes(pathSetBlob)))
    # Control: the same record, under a key that binds no store root.
    let published = publishTwoPhase(store, cas, record, contextFor(ws),
      attestor(), elComplete, builtinEvidence("write-text"))
    checkpoint(published.reason)
    check published.published

  test "installTwoPhaseBundle refuses a record served for such a key":
    let ws = newWorkspace("install")
    let producerCache = TmpDir / "install" / "producer"
    let record = producerRecord(ws, producerCache)
    let consumerCache = TmpDir / "install" / "consumer"
    var cas = openCasStore(consumerCache)
    defer: cas.close()
    var cache = openActionCache(consumerCache / "action-cache",
      attachShm = false)
    let refusedCtx = contextFor(ws, FakeRoot)
    let installed = installTwoPhaseBundle(cas, cache,
      decodeTwoPhaseBundle(bundleFor(record, producerCache, refusedCtx)),
      Weak, ffpChecksum, refusedCtx)
    checkpoint(installed.reason)
    check not installed.ok
    check FakeRoot in installed.reason
    # Nothing was materialised from it.
    check not cas.casExists(toContentHash(record.outputs[0].blob.digest.bytes))
    let lookup = cache.lookupActionResult(cas.inner, Weak, ffpChecksum,
      outputRoot = ws)
    check lookup.status notin {aclHit, aclHybridCutoff}
    # Control: the same bundle for a key that binds no store root installs.
    let ctx = contextFor(ws)
    let control = installTwoPhaseBundle(cas, cache,
      decodeTwoPhaseBundle(bundleFor(record, producerCache, ctx)),
      Weak, ffpChecksum, ctx)
    checkpoint(control.reason)
    check control.ok
