## Campaign M19, `t_publishers_bind_path_nix_store_roots_by_nar_hash`
## (Edge-Derived-Identities.md §3.2 item 1 and §10 decision 13 C6): a
## `/nix/store` path is input-addressed, so a key that names a tool's store
## root by its path alone matches other bytes under that path on another
## host. `t_publishers_refuse_unbound_nix_store_records` shows such a record
## is kept on its host. This gate shows the other half: when this host's
## store holds a NAR hash for the root, both cross-host keys bind the root
## by that hash, and the record is shared again.
##
## What is asserted:
##   * a `PATH` tool under the store (the action executes the shell, and its
##     `PATH` names the shell's store root) is published by both caches;
##   * a consumer whose store holds the same NAR hash for the root is served
##     from the peer cache, and derives the same binary-cache entry key;
##   * a consumer whose store holds other bytes under the same path (another
##     NAR hash) derives another peer key and another entry key: the peer
##     cache misses and the action runs;
##   * a root this store has not registered stays unbound, and the record is
##     refused as before; so is an absence under a root the key does not
##     bind, while the same absence under a root a declared receipt binds by
##     this store's hash is published;
##   * a receipt-bound root is in the binary-cache identity by its hash too,
##     since that identity has no input check that reads the receipt;
##   * the binding is sorted and without repeats, each root's hash changes
##     the key, and an answer about another name or not in SRI form binds
##     nothing.
## The falsifier: binding the root without its NAR hash serves the consumer
## whose store holds other bytes.
##
## MOCK POLICY. The build engine, the CLI's `newPeerCacheEngineHooks`
## (publisher and installer), the on-disk CAS, action cache and memo store,
## the attestations and the producer's Nix store queries are real. Four seams
## are justified:
##   * the consumer whose store holds OTHER bytes under the path is a
##     resolver that answers another NAR hash for that one root and asks the
##     real store for everything else. One host's store cannot hold two NAR
##     hashes under one path, which is exactly the situation the binding
##     exists for, so it can only be stated;
##   * the peer is an in-process reader over the producer's memo store and
##     CAS, as in `t_m5_peer_cache_build_wiring`: the question is which key
##     the consumer asks under, not the wire, which
##     `t_peer_cache_two_phase_lan_roundtrip` covers;
##   * the binary-cache publisher is a recording closure, as in
##     `t_publishers_refuse_level1_records`: the question is whether the
##     engine calls it, and with which identity;
##   * the monitor capture is a prewired `monitorDepfile` in io-mon's own
##     encoding, as in `t_publishers_refuse_unbound_nix_store_records`, so
##     every record's evidence is complete and no other publication rule
##     could explain a refusal.
## Every case needs a real store root with its NAR hash (the shell's own),
## so each is skipped on a host whose shell is not in `/nix/store`.

import std/[options, os, strutils, tables, unittest]

from repro_test_support import testCaseScratchSlug

import repro_binary_cache_client/cache_key
import repro_build_engine
import repro_cas_store
import repro_core/nix_store_identity
import repro_core/paths
import repro_hash
import repro_local_store
import repro_local_store/nix_store_binding
import repro_local_store/nix_store_resolver
import repro_peer_cache
import repro_cli_support/peer_cache_wiring
import repro_test_support/reasoned_skip
import io_mon/[capabilities, types, writer]

import ./m7_test_pki

let TmpDir = absolutePath("build/test-tmp/m19bind-" & testCaseScratchSlug())

const
  ActionId = "m19-bind-nix-store-root"
  UnregisteredRoot =
    "/nix/store/0123456789abcdfghijklmnpqrsvwxyz-unregistered-tool"
  OtherHash = "sha256-BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB="
    ## A well-formed SRI hash no store holds for the shell's root.
  NoStoreReason = "[host N/A] the shell is not in /nix/store here"

let Weak = weakFingerprintFromText("t-m19-bind-nix-store-root")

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
# A second real store root, another package's (`ls`, coreutils on NixOS),
# or "" when this host has none apart from the shell's.
let OtherRoot = block:
  let root = storeRootOf(expandFilename(findExe("ls")))
  if root == RealRoot: "" else: root
const NoSecondRootReason =
  "[host N/A] `ls` is not under a second /nix/store root here"

proc hostResolver(): NixStoreResolver =
  ## This host's store, as every build is wired with it
  ## (`wirePortableCache`).
  let resolution = hostNixStoreResolution()
  require resolution.binds
  resolution.resolver

proc otherBytesResolver(): NixStoreResolver =
  ## A store holding other bytes under `RealRoot`: another NAR hash for that
  ## root, the real answer for every other name.
  let host = hostResolver()
  let basename = RealRoot.extractFilename
  result = proc(name: string): NixStoreBinding {.gcsafe, raises: [].} =
    if name == basename:
      NixStoreBinding(kind: nsbBound, basename: name, narHash: OtherHash)
    else:
      host(name)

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

type
  Shape = object
    pathEntry: string   ## the `PATH` the action declares
    absentRead: string  ## a path the capture reads and does not find
    receipt: string     ## the text of a declared receipt, "" for none

proc theAction(ws: string; shape: Shape): BuildAction =
  ## The shell, run from the store, with `PATH` naming a store root: a
  ## PATH-mode tool. A public-interface entry, so a consumer derives its
  ## binary-cache key from the action (`deriveActionCacheKeyHex`).
  let output = ws / "out" / "result.txt"
  var inputs = @[ws / "src" / "main.c"]
  if shape.receipt.len > 0:
    let path = ws / "store" / "provisioning" / "receipts" / "tool.receipt"
    createDir(path.parentDir)
    writeFile(path, shape.receipt)
    inputs.add(path)
  result = action(ActionId, @[RealShell, "-c",
      "printf 'from the producer\\n' > out/result.txt"], cwd = ws,
    inputs = inputs, outputs = [output], cacheable = true,
    weakFingerprint = Weak, actionCachePolicy = ffpChecksum,
    env = @["PATH=" & shape.pathEntry],
    # A closed environment, which a record needs to cross hosts at all
    # (§3.4 item 5): no other publication rule may explain the outcome.
    isolateHostEnvironment = true,
    governingLockIdentity = lockIdentityOutsideSolvedGraph())
  result.publishToBinaryCache = true
  # The network rule (Sandbox-And-Monitoring SRE-M3) is not in play: this
  # engine has no monitor driver to confine the step, so its network would
  # be unenforced, which publication refuses. The escape hatch takes the
  # step out of that rule.
  result.networkEscapeHatch =
    "the test's engine has no monitor driver to confine the step"
  result.cacheEntryIdentity = some(publicInterfaceIdentity(
    packageName = "m19-bind", packageVersion = "1",
    toolchainName = "sh", providerRevision = "r1"))
  var reads = @[ws / "src" / "main.c"]
  if shape.absentRead.len > 0:
    reads.add(shape.absentRead)
  let capture = ws.parentDir / "capture.iomon"
  writeCapture(capture, reads)
  result.monitorDepfile = capture

proc newWorkspace(name: string): string =
  result = TmpDir / name / "ws"
  createDir(result / "src")
  createDir(result / "out")
  writeFile(result / "src" / "main.c", "int main;\n")

type
  Built = object
    action: BuildAction
    status: ActionStatus
    trace: string
    binaryIdentities: seq[CacheEntryIdentity]
    peerPublishes: int
    peerKeysAsked: seq[array[32, byte]]
    memoEntries: int

proc inProcessPeer(memo: PeerMemoStore; casRoot: string):
    PeerCacheActionFetcher =
  ## A peer holding what the producer published: the selectors under the
  ## key the consumer asks for, the PathSet and output blobs from the
  ## producer's CAS, and the identities the consumer observes for the
  ## PathSet on its own files.
  result = proc (query: PeerCacheActionQuery): Option[seq[byte]]
      {.gcsafe, closure.} =
    {.cast(gcsafe).}:
      let weak = blobDigestFromBytes(query.peerKey)
      let ctx = twoPhaseContextOf(query)
      var cas = openCasStore(casRoot)
      defer: cas.close()
      for selector in memo.listSelectors(weak):
        let raw = memo.readMemoEntryBytes(weak, selector.strongFingerprint)
        if raw.isNone:
          continue
        let entry = decodeMemoEntry(raw.get())
        let pathSetBytes = cas.casGet(toContentHash(
          bytes(selector.pathSetDigest)))
        var blobs: seq[seq[byte]] = @[]
        for digest in entry.outputDigests:
          blobs.add(cas.casGet(toContentHash(bytes(digest))))
        return some(encodeTwoPhaseBundle(TwoPhaseBundle(
          entryBytes: raw.get(), pathSetBytes: pathSetBytes,
          identities: identitiesFor(decodePeerPathSet(pathSetBytes), ctx),
          blobs: blobs)))
      none(seq[byte])

proc build(ws, cacheRoot: string; shape: Shape; nixStore: NixStoreResolver;
           peer: PeerCacheActionFetcher = nil): Built =
  ## Builds the action once against a fresh local cache at `cacheRoot`, with
  ## this store answered by `nixStore`, the real peer-cache hooks over a
  ## memo store under `cacheRoot`, and a recording binary-cache publisher.
  ## `peer`, when given, is the peer asked on a local miss.
  let storage = openPeerCacheStorage(cacheRoot)
  let hooks = newPeerCacheEngineHooks(nil, storage, nil, attestor())
  var config = defaultBuildEngineConfig(cacheRoot)
  config.maxParallelism = 1'u32
  # A process action runs directly, as in the M5 wiring test.
  config.bypassRunQuota = true
  wireEngineConfig(config, hooks, ws)
  config.portableNixStore = nixStore
  var peerPublishes: ref int
  new(peerPublishes)
  var asked: ref seq[array[32, byte]]
  new(asked)
  var identities: ref seq[CacheEntryIdentity]
  new(identities)
  let realPublisher = config.peerCacheActionPublisher
  config.peerCacheActionPublisher = proc (query: PeerCacheActionQuery;
      record: ActionResultRecord; cas: var CasStore) {.gcsafe, closure.} =
    {.cast(gcsafe).}:
      inc peerPublishes[]
      realPublisher(query, record, cas)
  let fetcher = if peer.isNil: config.peerCacheActionFetcher else: peer
  config.peerCacheActionFetcher = proc (query: PeerCacheActionQuery):
      Option[seq[byte]] {.gcsafe, closure.} =
    {.cast(gcsafe).}:
      asked[].add(query.peerKey)
      fetcher(query)
  config.binaryCachePublisher = proc (req: BinaryCachePublishRequest):
      BinaryCachePublishResult {.gcsafe, closure.} =
    {.cast(gcsafe).}:
      identities[].add(req.identity)
    BinaryCachePublishResult(ok: true, statusCode: 200)
  let action = theAction(ws, shape)
  let run = runBuild(graph(@[action], newSeq[BuildPool]()), config)
  require run.results.len == 1
  if run.results[0].status notin {asSucceeded, asCacheHit}:
    # `require` quits without printing checkpoints: say why first.
    echo "action failed: ", run.results[0].reason, "\n", run.results[0].stderr
  require run.results[0].status in {asSucceeded, asCacheHit}
  var trace = ""
  for event in run.trace:
    trace.add(event.event & ": " & event.detail & "\n")
  checkpoint(trace)
  Built(action: action, status: run.results[0].status, trace: trace,
    binaryIdentities: identities[], peerPublishes: peerPublishes[],
    peerKeysAsked: asked[], memoEntries: storage.memo.weakFingerprints().len)

proc events(trace, event: string): seq[string] =
  for line in trace.splitLines():
    if line.startsWith(event & ": "):
      result.add(line)

proc checkPublished(built: Built) =
  ## Both publishers were offered the record, and nothing was refused.
  check built.binaryIdentities.len == 1
  check built.peerPublishes == 1
  check built.memoEntries == 1
  check built.peerKeysAsked.len == 1
  for event in ["binary-cache-publish-refused", "peer-cache-publish-refused",
                "peer-cache-fetch-refused"]:
    check events(built.trace, event).len == 0

proc entryKeyOf(built: Built): string =
  ## The binary-cache entry key the producer published under.
  if built.binaryIdentities.len == 1:
    deriveCacheEntryKeyHex(built.binaryIdentities[0])
  else:
    ""

proc produce(name: string; shape: Shape): tuple[ws, cacheRoot: string;
                                                 built: Built] =
  let ws = newWorkspace(name)
  let cacheRoot = TmpDir / name / "producer"
  (ws, cacheRoot, build(ws, cacheRoot, shape, hostResolver()))

proc consume(produced: tuple[ws, cacheRoot: string; built: Built];
             name: string; nixStore: NixStoreResolver): Built =
  ## The same action in the same workspace, against a fresh local cache and
  ## the peer that holds what the producer published.
  removeFile(produced.ws / "out" / "result.txt")
  let storage = openPeerCacheStorage(produced.cacheRoot)
  build(produced.ws, TmpDir / name / "consumer", Shape(
    pathEntry: RealRoot & "/bin"), nixStore,
    inProcessPeer(storage.memo, produced.cacheRoot))

suite "a PATH tool's /nix/store root is bound by its NAR hash":

  setup:
    if dirExists(TmpDir):
      removeDir(extendedPath(TmpDir))
    createDir(TmpDir)
    let identity = loadOrCreateHostIdentity(TmpDir / "id" / "host-ca.crt",
      TmpDir / "id" / "host-ca.key")
    producerLeaf = mintLeaf(identity, lrDaemon)

  test "a PATH tool under the store is published by both caches":
    if RealRoot.len == 0:
      skip(NoStoreReason)
    else:
      let produced = produce("publish", Shape(pathEntry: RealRoot & "/bin"))
      checkPublished(produced.built)
      # The keys bind the root by its NAR hash: the same action keyed with
      # the other store's hash gets another entry key, and the producer's
      # key is the one a consumer with this store derives.
      let entry = entryKeyOf(produced.built)
      check entry.len == 64
      check entry == deriveActionCacheKeyHex(produced.built.action,
        hostResolver())
      check entry != deriveActionCacheKeyHex(produced.built.action,
        otherBytesResolver())
      # The peer key is the key peers agreed on before, re-hashed with the
      # root and the NAR hash this store holds for it, and no other key: the
      # binding is in the cross-host keys only, and the local weak
      # fingerprint it starts from is the action's own, unchanged.
      let action = produced.built.action
      let bindings = nixStoreRootBindings(action, nixStore = hostResolver())
      check bindings.unbound.len == 0
      check bindings.bound.len == 1
      check bindings.bound.len == 1 and bindings.bound[0].root == RealRoot and
        isSha256Sri(bindings.bound[0].narHash)
      # The engine keys the action with its network escape hatch folded in
      # (`withNetworkEscapeHatchIdentity`), before any cache route.
      let unboundKey = passthroughValuesPeerKey(
        withNetworkEscapeHatchIdentity(action), false).bytes
      check produced.built.peerKeysAsked.len == 1
      check produced.built.peerKeysAsked.len == 1 and
        produced.built.peerKeysAsked[0] ==
          bindNixStoreRootsInPeerKey(unboundKey, bindings.bound)
      check produced.built.peerKeysAsked.len == 1 and
        produced.built.peerKeysAsked[0] != unboundKey
      # Without a store to ask, the same root stays unbound.
      check unboundNixStoreRoots(action) == @[RealRoot]

  test "a consumer whose store holds the same NAR hash is served":
    if RealRoot.len == 0:
      skip(NoStoreReason)
    else:
      let produced = produce("same", Shape(pathEntry: RealRoot & "/bin"))
      checkPublished(produced.built)
      let consumer = consume(produced, "same", hostResolver())
      check consumer.peerKeysAsked == produced.built.peerKeysAsked
      check events(consumer.trace, "peer-cache-hit").len == 1
      check consumer.status == asCacheHit
      check readFile(produced.ws / "out" / "result.txt") ==
        "from the producer\n"

  test "a consumer whose store holds other bytes under the path misses":
    if RealRoot.len == 0:
      skip(NoStoreReason)
    else:
      let produced = produce("other", Shape(pathEntry: RealRoot & "/bin"))
      checkPublished(produced.built)
      let consumer = consume(produced, "other", otherBytesResolver())
      # It asks under another key, finds nothing, and runs the action.
      check consumer.peerKeysAsked.len == 1
      check consumer.peerKeysAsked != produced.built.peerKeysAsked
      check events(consumer.trace, "peer-cache-hit").len == 0
      check consumer.status == asSucceeded
      # The entry key it would substitute under is another one too.
      check deriveActionCacheKeyHex(consumer.action, otherBytesResolver()) !=
        entryKeyOf(produced.built)

  test "an unregistered root is still refused":
    if RealRoot.len == 0:
      skip(NoStoreReason)
    else:
      let built = produce("unregistered", Shape(
        pathEntry: RealRoot & "/bin:" & UnregisteredRoot & "/bin")).built
      check built.binaryIdentities.len == 0
      check built.peerPublishes == 0
      check built.memoEntries == 0
      check built.peerKeysAsked.len == 0
      for event in ["binary-cache-publish-refused",
                    "peer-cache-publish-refused",
                    "peer-cache-fetch-refused"]:
        checkpoint event
        let refused = events(built.trace, event)
        check refused.len == 1
        check refused.len == 1 and UnregisteredRoot in refused[0] and
          "NAR hash" in refused[0]
      # No entry key can be derived for it on this store.
      check deriveActionCacheKeyHex(built.action, hostResolver()) == ""

  test "a receipt-bound root is in the entry's identity, and binds an absence":
    if RealRoot.len == 0:
      skip(NoStoreReason)
    elif OtherRoot.len == 0:
      skip(NoSecondRootReason)
    else:
      let answer = hostResolver()(OtherRoot.extractFilename)
      require answer.kind == nsbBound
      let absent = OtherRoot & "/include/absent.h"
      # The absence alone, under a root the key does not bind: it reaches
      # the record (the root is not a tool root, so the read is not elided),
      # and both publishers refuse it, naming the root.
      let alone = produce("absent-alone", Shape(
        pathEntry: RealRoot & "/bin", absentRead: absent)).built
      check alone.binaryIdentities.len == 0
      check alone.peerPublishes == 0
      for event in ["binary-cache-publish-refused",
                    "peer-cache-publish-refused"]:
        checkpoint event
        let refused = events(alone.trace, event)
        check refused.len == 1 and OtherRoot in refused[0]
      # The same absence, with a declared receipt binding its root by the
      # hash this store holds: the same bytes hold the same absence, so it
      # is published.
      let built = produce("absent-receipt", Shape(
        pathEntry: RealRoot & "/bin", absentRead: absent,
        receipt: OtherRoot & " nar:" & answer.narHash)).built
      checkPublished(built)
      # The receipt's root is in the cross-host keys by its hash, beside the
      # tool's: a binary-cache identity has no input check that would read
      # the receipt's bytes.
      let bindings = nixStoreRootBindings(built.action,
        ids = newNixStoreIdentities(), nixStore = hostResolver())
      check bindings.unbound.len == 0
      var roots: seq[string] = @[]
      for binding in bindings.bound:
        roots.add(binding.root)
        if binding.root == OtherRoot:
          check binding.narHash == answer.narHash
      check OtherRoot in roots and RealRoot in roots
      check built.binaryIdentities.len == 1 and
        built.binaryIdentities[0].selectedOptions.hasKey(
          NixStoreRootsOptionKey)
      check entryKeyOf(built) ==
        deriveActionCacheKeyHex(built.action, hostResolver())

  test "the binding is canonical, and takes only a well-formed answer":
    if RealRoot.len == 0:
      skip(NoStoreReason)
    elif OtherRoot.len == 0:
      skip(NoSecondRootReason)
    else:
      let ws = newWorkspace("canonical")
      # Two roots, one named twice, in an order that is not sorted.
      let action = theAction(ws, Shape(pathEntry: RealRoot & "/bin:" &
        OtherRoot & "/bin:" & RealRoot & "/bin"))
      let bindings = nixStoreRootBindings(action, nixStore = hostResolver())
      check bindings.unbound.len == 0
      check bindings.bound.len == 2
      check bindings.bound.len == 2 and
        bindings.bound[0].root < bindings.bound[1].root
      # Either root under another hash is another peer key.
      let base = passthroughValuesPeerKey(action, false).bytes
      for which in 0 .. 1:
        if bindings.bound.len == 2:
          var changed = bindings.bound
          changed[which].narHash = OtherHash
          check bindNixStoreRootsInPeerKey(base, changed) !=
            bindNixStoreRootsInPeerKey(base, bindings.bound)
      # An answer about another name, or a hash not in SRI form, binds
      # nothing: the root stays unbound and there is no entry key.
      let host = hostResolver()
      let otherName: NixStoreResolver = proc(name: string): NixStoreBinding
          {.gcsafe, raises: [].} =
        var answer = host(name)
        answer.basename = "0000000000000000000000000000000-elsewhere"
        answer
      let notSri: NixStoreResolver = proc(name: string): NixStoreBinding
          {.gcsafe, raises: [].} =
        NixStoreBinding(kind: nsbBound, basename: name,
          narHash: "sha256:0000000000000000000000000000000000000000000000000000")
      for resolver in [otherName, notSri]:
        check nixStoreRootBindings(action, nixStore = resolver).bound.len == 0
        check deriveActionCacheKeyHex(action, resolver) == ""

  test "an absence under a root the key does not bind is refused":
    if RealRoot.len == 0:
      skip(NoStoreReason)
    else:
      # Under a root the key does not bind: refused by both publishers,
      # naming that root. Peers were asked: the absence is in the record
      # only.
      let built = produce("absent-unbound", Shape(
        pathEntry: RealRoot & "/bin",
        absentRead: UnregisteredRoot & "/include/absent.h")).built
      check built.binaryIdentities.len == 0
      check built.peerPublishes == 0
      check built.peerKeysAsked.len == 1
      for event in ["binary-cache-publish-refused",
                    "peer-cache-publish-refused"]:
        checkpoint event
        let refused = events(built.trace, event)
        check refused.len == 1 and UnregisteredRoot in refused[0]
