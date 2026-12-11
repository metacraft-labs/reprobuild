## Cache-Scope P3.3 — the remote memoization plane, against a live binary
## cache server.
##
## The properties: a record the ENGINE publishes from one checkout is found
## from a checkout at a different absolute path and its outputs restored there
## with nothing executed; an untagged action publishes its record (metadata,
## for resolving downstream inputs) but not its bytes; a content change misses;
## outputs whose bytes are not the ones their record names are refused, and a
## host will not publish them; and
## several candidate path sets for one weak fingerprint are all discoverable,
## with a republish reusing its slot. A cache that cannot be reached is
## reported, naming it, in each edge's trace (`portable-lookup-failed`) and
## once for the build, never taken for a cache without the record
## (Binary-Caches.md §"Preferred Consumption Model"); the edges still run.
##
## Campaign M17 (Edge-Derived-Identities.md §3.3a): only checksum- and
## hybrid-policy records are published, so every action here is recorded
## under `ffpChecksum` (they were `ffpTimestamp` until then, whose records
## the publisher now refuses), and "a timestamp-policy record is not
## published" pins the refusal against this live server.
##
## STAND-INS: "a remote lookup asks the store about a record's store paths in
## one batch" gives the lookup a table-backed Nix store resolver and a
## recording prefetch. What it pins is the ORDER and COUNT of the lookup's
## calls into them; querying a real store is the resolver's own job and is
## tested with it. Everything else here is real.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[algorithm, net, options, os, osproc, strutils, times, unittest]

import cbor

import repro_build_engine
import repro_core/edge_determinism
import repro_core/paths
import repro_hash
import repro_local_store

import ../src/repro_binary_cache_client
import ../src/repro_binary_cache_client/portable_memo_cache
import ../../repro_peer_cache/src/repro_peer_cache/auth as peerAuth

const ServerBinary = "build/test-bin" / addFileExt("repro_binary_cache", ExeExt)

let TmpDir = absolutePath("build/test-tmp/t_portable_memo_cache-" &
  $getCurrentProcessId())

proc pickPort(): int =
  var sock = newSocket()
  sock.bindAddr(Port(0), "127.0.0.1")
  let local = sock.getLocalAddr()
  sock.close()
  int(local[1])

proc waitForListener(srvProc: Process; port: int): bool =
  for _ in 0 ..< 2400:
    if not srvProc.running():
      checkpoint("server exited before listening; exit=" &
        $srvProc.peekExitCode())
      return false
    var sock: Socket
    try:
      sock = newSocket()
      sock.connect("127.0.0.1", Port(port))
      return true
    except CatchableError:
      sleep(50)
    finally:
      if not sock.isNil:
        try: sock.close() except CatchableError: discard
  false

proc stopServer(p: Process) =
  try:
    if p.peekExitCode() == -1:
      try: p.terminate() except CatchableError: discard
      let deadline = epochTime() + 5.0
      while p.peekExitCode() == -1 and epochTime() < deadline:
        sleep(20)
      if p.peekExitCode() == -1:
        try: p.kill() except CatchableError: discard
    discard p.waitForExit()
  finally:
    try: p.close() except CatchableError: discard

proc project(parent, source: string): string =
  result = TmpDir / parent / "proj"
  createDir(result / "src")
  writeFile(result / "src" / "main.c", source)

proc rootsOf(project: string): seq[LogicalRoot] =
  @[LogicalRoot(label: "project", path: project, kind: lrkTracked)]

proc fingerprintForPayload(payload: string): ContentDigest =
  casDigest(payload.toOpenArrayByte(0, payload.high),
            domain = hdActionFingerprint)

proc buildIn(projectRoot: string; publisher: PortableMemoPublisher;
             tagged = true; policy = ffpChecksum):
    tuple[result: ActionResult, trace: string] =
  let action = BuildAction(
    governingLockIdentity: lockIdentityOutsideSolvedGraph(),
    kind: bakWriteText,
    id: "t-pmc-write",
    deps: @[],
    inputs: @[projectRoot / "src" / "main.c"],
    outputs: @[projectRoot / "out" / "result.txt"],
    cwd: projectRoot,
    cacheable: true,
    publishToBinaryCache: tagged,
    actionCachePolicy: policy,
    weakFingerprint: fingerprintForPayload("t-pmc-write"),
    builtinText: "built from " & readFile(projectRoot / "src" / "main.c"))
  createDir(projectRoot / "out")
  var config = defaultBuildEngineConfig(projectRoot.parentDir / "cache")
  config.maxParallelism = 1
  config.portableRoots = rootsOf(projectRoot)
  config.portableMemoPublisher = publisher
  let run = runBuild(graph(@[action], newSeq[BuildPool]()), config)
  require run.results.len == 1
  require run.results[0].status == asSucceeded
  var trace = ""
  for event in run.trace:
    trace.add($event & "\n")
  (run.results[0], trace)

proc recordFor(project, weakHex: string; output: string;
               reads: seq[string] = @[]; probes: seq[string] = @[]):
    PortableMemoRecord =
  ## A record whose strong fingerprint is what `lookupRemoteMemo` will
  ## compute on `project` as it stands now.
  let roots = rootsOf(project)
  var inputs: seq[PortableInput] = @[]
  for r in reads:
    inputs.add(PortableInput(kind: pikRead, path: "project:" & r,
      digest: readIdentity(project / r)))
  for p in probes:
    inputs.add(PortableInput(kind: pikProbe, path: "project:" & p,
      digest: probeIdentity(project / p)))
  let pathSet = pathSetOf(inputs)
  let strong = strongForPathSet(roots, weakHex, pathSet).get()
  let outs = portableOutputs(roots, [project / output])
  doAssert outs.portable
  # A checksum record of a monitored Level-0 execution: what a conforming
  # producer publishes (`rbpm-v2`, campaign M17 chunk 2).
  newPortableMemoRecord(weakHex, inputs, strong, outs.outputs, ffpChecksum,
    elComplete, MonitoredEvidence)

var srvProc: Process
var baseUrl = ""
let kp = peerAuth.generateKeypair()

proc remote(label: string): MemoRemote =
  MemoRemote(
    endpoints: @[SubstituteEndpoint(baseUrl: baseUrl,
      trustedSigners: @[kp.publicKey], priority: 30)],
    publishEndpoint: baseUrl, keypair: kp, canPublish: true,
    scratchRoot: TmpDir / ("scratch-" & label))

proc publisherFor(target: MemoRemote): PortableMemoPublisher =
  ## The engine hook as the CLI wires it.
  result = proc (roots: seq[LogicalRoot]; record: PortableMemoRecord;
                 withOutputs: bool): string =
    {.cast(gcsafe).}:
      let attempt = publishMemo(target, roots, record, withOutputs)
      result = if attempt.ok: "" else: attempt.reason

proc lookupFor(target: MemoRemote): PortableMemoLookup =
  result = proc (roots: seq[LogicalRoot]; weakHex: string;
                 resolve: IdentityResolver; nixStore: NixStoreResolver;
                 nixStorePrefetch: NixStorePrefetch):
                 PortableMemoLookupResult =
    {.cast(gcsafe).}:
      let found = lookupRemoteMemo(target, roots, weakHex, resolve,
        nixStore, nixStorePrefetch)
      result = PortableMemoLookupResult(hit: found.hit,
        failure: found.failure)

proc restorerFor(target: MemoRemote): PortableMemoRestorer =
  result = proc (roots: seq[LogicalRoot]; record: PortableMemoRecord):
      string =
    {.cast(gcsafe).}:
      result = restoreMemoOutputs(target, record, roots)

proc failingRestorer(): PortableMemoRestorer =
  result = proc (roots: seq[LogicalRoot]; record: PortableMemoRecord):
      string =
    "restore refused by the test"

proc ensureServer() =
  if baseUrl.len > 0:
    return
  if dirExists(TmpDir):
    removeDir(extendedPath(TmpDir))
  createDir(TmpDir)
  let port = pickPort()
  srvProc = startProcess(absolutePath(ServerBinary),
    args = @["--root=" & TmpDir / "server",
             "--listen=127.0.0.1:" & $port],
    options = {poStdErrToStdOut})
  doAssert waitForListener(srvProc, port), "binary cache server did not start"
  baseUrl = "http://127.0.0.1:" & $port

proc startOtherServer(): tuple[process: Process, url: string] =
  ## A second cache server with a root of its own, for the cases where a
  ## producer trusts more than one cache.
  ensureServer()
  let port = pickPort()
  result.process = startProcess(absolutePath(ServerBinary),
    args = @["--root=" & TmpDir / ("other-server-" & $port),
             "--listen=127.0.0.1:" & $port],
    options = {poStdErrToStdOut})
  if not waitForListener(result.process, port):
    stopServer(result.process)
    doAssert false, "second binary cache server did not start"
  result.url = "http://127.0.0.1:" & $port

type ChainRun = object
  compile, link: ActionResult
  trace: string
  run: BuildRunResult

proc buildChain(projectRoot: string; publisher: PortableMemoPublisher = nil;
                lookup: PortableMemoLookup = nil;
                restorer: PortableMemoRestorer = nil): ChainRun =
  ## compile (untagged: its record is published, its bytes are not) ->
  ## link (tagged: record and bytes).
  let compile = BuildAction(
    governingLockIdentity: lockIdentityOutsideSolvedGraph(),
    kind: bakWriteText, id: "t-pmc-compile", deps: @[],
    inputs: @[projectRoot / "src" / "main.c"],
    outputs: @[projectRoot / "obj" / "main.o"],
    cwd: projectRoot, cacheable: true, publishToBinaryCache: false,
    actionCachePolicy: ffpChecksum,
    weakFingerprint: fingerprintForPayload("t-pmc-compile"),
    builtinText: "object of " & readFile(projectRoot / "src" / "main.c"))
  let link = BuildAction(
    governingLockIdentity: lockIdentityOutsideSolvedGraph(),
    kind: bakWriteText, id: "t-pmc-link", deps: @["t-pmc-compile"],
    inputs: @[projectRoot / "obj" / "main.o"],
    outputs: @[projectRoot / "bin" / "app"],
    cwd: projectRoot, cacheable: true, publishToBinaryCache: true,
    actionCachePolicy: ffpChecksum,
    weakFingerprint: fingerprintForPayload("t-pmc-link"),
    builtinText: "linked app\n")
  createDir(projectRoot / "obj")
  createDir(projectRoot / "bin")
  var config = defaultBuildEngineConfig(projectRoot.parentDir / "cache")
  config.maxParallelism = 1
  config.portableRoots = rootsOf(projectRoot)
  config.portableMemoPublisher = publisher
  config.portableLookup = lookup != nil
  config.portableMemoLookup = lookup
  config.portableMemoRestorer = restorer
  let run = runBuild(graph(@[compile, link], newSeq[BuildPool]()), config)
  require run.results.len == 2
  for r in run.results:
    require r.status in {asSucceeded, asCacheHit, asUpToDate}
    if r.id == "t-pmc-compile": result.compile = r
    else: result.link = r
  for event in run.trace:
    result.trace.add($event & "\n")
  result.run = run

proc traceLines(trace, event: string): seq[string] =
  for line in trace.splitLines():
    if event in line:
      result.add(line)

suite "Cache-Scope P3.3 — remote memoization plane":

  setup:
    ensureServer()

  test "the engine publishes; another checkout finds and restores it":
    let a = project("host-a", "int main;\n")
    let built = buildIn(a, publisherFor(remote("a")))
    require built.result.portable
    checkpoint(built.trace)
    check "portable-memo-published" in built.trace

    # Host B: a different checkout path, nothing built, no local cache.
    let b = project("host-b/at/another/depth", "int main;\n")
    check not fileExists(b / "out" / "result.txt")
    let found = lookupRemoteMemo(remote("b"), rootsOf(b),
      built.result.portableWeakHex)
    checkpoint(found.reason)
    require found.hit.isSome
    let record = found.hit.get()
    check record.strongHex == built.result.portableStrongHex
    check record.outputs == built.result.portableOutputs
    # The lookup placed nothing; restoring does.
    check not fileExists(b / "out" / "result.txt")
    check restoreMemoOutputs(remote("b"), record, rootsOf(b)) == ""
    check readFile(b / "out" / "result.txt") ==
      readFile(a / "out" / "result.txt")

  test "a timestamp-policy record is not published":
    ## Campaign M17 (Edge-Derived-Identities.md §3.3a): the case above,
    ## recorded under `ffpTimestamp`. The portable record is still computed
    ## (it serves this host), but nothing reaches the server, and the trace
    ## names the policy.
    let a = project("ts-a", "int timestamp;\n")
    let built = buildIn(a, publisherFor(remote("ts-a")),
      policy = ffpTimestamp)
    checkpoint(built.trace)
    require built.result.portable
    check "portable-memo-published" notin built.trace
    check "portable-memo-publish-refused" in built.trace
    check "ffpTimestamp input-check policy" in built.trace
    let b = project("ts-b/elsewhere", "int timestamp;\n")
    let found = lookupRemoteMemo(remote("ts-b"), rootsOf(b),
      built.result.portableWeakHex)
    check found.hit.isNone

  test "an untagged action publishes its record but not its bytes":
    let a = project("meta-a", "int meta;\n")
    let built = buildIn(a, publisherFor(remote("meta-a")), tagged = false)
    require built.result.portable
    check "portable-memo-published" in built.trace
    let b = project("meta-b", "int meta;\n")
    let found = lookupRemoteMemo(remote("meta-b"), rootsOf(b),
      built.result.portableWeakHex)
    require found.hit.isSome
    # The record is enough to resolve a downstream action's inputs...
    check found.hit.get().outputs == built.result.portableOutputs
    # ...but there are no bytes to restore.
    check "no outputs published" in
      restoreMemoOutputs(remote("meta-b"), found.hit.get(), rootsOf(b))
    check not fileExists(b / "out" / "result.txt")

  test "a checkout whose input differs misses":
    let a = project("miss-a", "int main;\n")
    let built = buildIn(a, publisherFor(remote("miss-a")))
    require built.result.portable
    let c = project("miss-c", "int changed;\n")
    let found = lookupRemoteMemo(remote("miss-c"), rootsOf(c),
      built.result.portableWeakHex)
    check found.hit.isNone
    check found.reason.len > 0

  test "outputs whose bytes are not the ones their record names are refused":
    let a = project("tamper", "int main;\n")
    createDir(a / "out")
    writeFile(a / "out" / "x.txt", "good")
    let weak = repeat('a', 64)
    let record = recordFor(a, weak, "out/x.txt", reads = @["src/main.c"])
    let r = remote("tamper")
    # This host will not publish a record its outputs do not match.
    writeFile(a / "out" / "x.txt", "changed after recording")
    let refused = publishMemo(r, rootsOf(a), record)
    check not refused.ok
    check "refusing to publish" in refused.reason
    writeFile(a / "out" / "x.txt", "good")
    # A dishonest producer publishes an honest record, and outputs staged
    # properly with the bytes swapped afterwards.
    check publishMemo(r, rootsOf(a), record, withOutputs = false).ok
    let stage = TmpDir / "tamper-stage"
    check stageMemoOutputs(record, rootsOf(a), stage) == ""
    writeFile(stage / StagedOutputsDir / "0", "evil")
    let outputsId = memoOutputsIdentity(r, weak,
      pathSetHash(record.pathSet), record.strongHex)
    check publishInProcess(PublishInProcessRequest(
      entryKeyHex: deriveCacheEntryKeyHex(outputsId), prefixDir: stage,
      identity: outputsId, endpoint: baseUrl, keypair: kp)).ok
    # The consumer finds the record, and refuses the bytes.
    let c = project("tamper-consumer", "int main;\n")
    let found = lookupRemoteMemo(remote("tamper-c"), rootsOf(c), weak)
    require found.hit.isSome
    let restored = restoreMemoOutputs(remote("tamper-c"), found.hit.get(),
      rootsOf(c))
    checkpoint(restored)
    check "not the content its record names" in restored
    check not fileExists(c / "out" / "x.txt")

  test "rbpm-v2: a record altered in any new field, re-signed by an untrusted key, is refused":
    # Campaign M17 chunk 2 (Edge-Derived-Identities.md §3.1: "the trace is
    # part of the signed manifest"). The record's policy, evidence level and
    # source, fixed-output flag and every input's kind and executable bit
    # are in the bytes the producer signs. None of them is in the entry's KEY,
    # so a forger can publish an altered record under the honest key -- but
    # only signed with a key the consumer does not trust, and it is refused.
    # Falsifier: a consumer that skips the signer-trust checks (the closure
    # walk's `isTrustedSigner` AND `checkCompat`'s trusted-signer list) takes
    # the altered policy and fixed-output flag; the other alterations are
    # refused even then, by the publication rule (source, level) or the
    # record's self-consistency (role).
    let a = project("forged", "int main;\n")
    createDir(a / "out")
    writeFile(a / "out" / "x.txt", "good")
    let weak = repeat('f', 64)
    let honest = recordFor(a, weak, "out/x.txt", reads = @["src/main.c"])
    let r = remote("forged")
    require publishMemo(r, rootsOf(a), honest, withOutputs = false).ok
    let consumer = project("forged-consumer", "int main;\n")
    check lookupRemoteMemo(remote("forged-c0"), rootsOf(consumer),
      weak).hit.isSome
    var forger = remote("forger")
    forger.keypair = peerAuth.generateKeypair()
    var variants: seq[(string, PortableMemoRecord)] = @[]
    var v = honest
    v.evidenceSource = UnstatedEvidence
    variants.add(("evidence source stripped", v))
    v = honest
    v.evidenceLevel = elKnownScopeLoss
    variants.add(("evidence level", v))
    v = honest
    v.policy = ffpHybrid
    variants.add(("policy", v))
    v = honest
    v.fixedOutput = true
    variants.add(("fixed-output flag", v))
    v = honest
    v.declared = honest.observed
    v.observed = honest.declared
    for input in v.declared.mitems: input.role = irDeclared
    for input in v.observed.mitems: input.role = irObserved
    variants.add(("role", v))
    for i, (label, altered) in variants:
      checkpoint(label)
      let stage = TmpDir / ("forged-stage-" & $i)
      stageMemoRecord(altered, stage)
      let id = memoRecordIdentity(r, weak, pathSetHash(honest.pathSet),
        honest.strongHex)
      check publishInProcess(PublishInProcessRequest(
        entryKeyHex: deriveCacheEntryKeyHex(id), prefixDir: stage,
        identity: id, endpoint: baseUrl, keypair: forger.keypair)).ok
      let found = lookupRemoteMemo(remote("forged-c" & $(i + 1)),
        rootsOf(consumer), weak)
      checkpoint(found.reason)
      check found.hit.isNone
    # Control: the honest record, republished by its producer, is used again.
    let id = memoRecordIdentity(r, weak, pathSetHash(honest.pathSet),
      honest.strongHex)
    let stage = TmpDir / "forged-stage-honest"
    stageMemoRecord(honest, stage)
    check publishInProcess(PublishInProcessRequest(
      entryKeyHex: deriveCacheEntryKeyHex(id), prefixDir: stage,
      identity: id, endpoint: baseUrl, keypair: kp)).ok
    let again = lookupRemoteMemo(remote("forged-c-honest"), rootsOf(consumer),
      weak)
    checkpoint(again.reason)
    check again.hit.isSome

  test "rbpm-v2: an rbpm-v1 record, and records the rule refuses, are a miss naming why":
    # A producer that publishes an `rbpm-v1` record under a current key (a
    # non-conforming one: a conforming publisher's keys moved with the
    # format), or a record that may not cross hosts, signed by a TRUSTED key:
    # the consumer refuses either, as a miss, and says why.
    let a = project("legacy", "int main;\n")
    createDir(a / "out")
    writeFile(a / "out" / "x.txt", "good")
    let weak = repeat('9', 64)
    let honest = recordFor(a, weak, "out/x.txt", reads = @["src/main.c"])
    let r = remote("legacy")
    require publishMemo(r, rootsOf(a), honest, withOutputs = false).ok
    let consumer = project("legacy-consumer", "int main;\n")
    let id = memoRecordIdentity(r, weak, pathSetHash(honest.pathSet),
      honest.strongHex)
    proc publishStaged(stage: string) =
      check publishInProcess(PublishInProcessRequest(
        entryKeyHex: deriveCacheEntryKeyHex(id), prefixDir: stage,
        identity: id, endpoint: baseUrl, keypair: kp)).ok
    # rbpm-v1, the pre-M17 layout: [tag, weak, pathSet, strong, outputs].
    let v1Stage = TmpDir / "legacy-stage-v1"
    createDir(v1Stage)
    writeFile(v1Stage / StagedMemoName, encodeDeterministic(cArray([
      cText(LegacyMemoTag), cText(weak), cArray([]), cText(honest.strongHex),
      cArray([])])))
    publishStaged(v1Stage)
    let v1 = lookupRemoteMemo(remote("legacy-c1"), rootsOf(consumer), weak)
    checkpoint(v1.reason)
    check v1.hit.isNone
    check LegacyMemoTag in v1.reason
    # The same record, signed by its trusted producer, made under the
    # timestamp policy: the consumer applies the publication rule itself.
    var timestamp = honest
    timestamp.policy = ffpTimestamp
    let tsStage = TmpDir / "legacy-stage-ts"
    stageMemoRecord(timestamp, tsStage)
    publishStaged(tsStage)
    let ts = lookupRemoteMemo(remote("legacy-c2"), rootsOf(consumer), weak)
    checkpoint(ts.reason)
    check ts.hit.isNone
    check "ffpTimestamp" in ts.reason
    # And one stating no evidence source.
    var unsourced = honest
    unsourced.evidenceSource = UnstatedEvidence
    let srcStage = TmpDir / "legacy-stage-src"
    stageMemoRecord(unsourced, srcStage)
    publishStaged(srcStage)
    let src = lookupRemoteMemo(remote("legacy-c3"), rootsOf(consumer), weak)
    checkpoint(src.reason)
    check src.hit.isNone
    check "evidence source" in src.reason
    # And one whose evidence is a depfile, not the monitor or a builtin
    # (owner decision 2026-10-29, "builtins yes, depfiles no"): refused by
    # the consumer whatever its signer. Falsifier: a rule that passes
    # `format:` sources takes it.
    var depfile = honest
    depfile.evidenceSource = formatEvidence("make-depfile")
    let depStage = TmpDir / "legacy-stage-depfile"
    stageMemoRecord(depfile, depStage)
    publishStaged(depStage)
    let dep = lookupRemoteMemo(remote("legacy-c5"), rootsOf(consumer), weak)
    checkpoint(dep.reason)
    check dep.hit.isNone
    check "make-depfile" in dep.reason
    # Control: the honest (monitored) record, republished, is used.
    let honestStage = TmpDir / "legacy-stage-honest"
    stageMemoRecord(honest, honestStage)
    publishStaged(honestStage)
    check lookupRemoteMemo(remote("legacy-c6"), rootsOf(consumer),
      weak).hit.isSome
    # An rbps-v1 path set in a slot is refused, naming the format.
    let legacyWeak = repeat('8', 64)
    let slotStage = TmpDir / "legacy-stage-slot"
    createDir(slotStage)
    writeFile(slotStage / StagedPathSetName, encodeDeterministic(cArray([
      cText(LegacyPathSetTag), cArray([])])))
    let slotId = pathSetSlotIdentity(r, legacyWeak, 0)
    check publishInProcess(PublishInProcessRequest(
      entryKeyHex: deriveCacheEntryKeyHex(slotId), prefixDir: slotStage,
      identity: slotId, endpoint: baseUrl, keypair: kp)).ok
    let slot = lookupRemoteMemo(remote("legacy-c4"), rootsOf(consumer),
      legacyWeak)
    checkpoint(slot.reason)
    check slot.hit.isNone
    check LegacyPathSetTag in slot.reason

  test "a record whose path set is EMPTY is discoverable":
    ## A fixed-output fetch with no declared inputs is keyed by its
    ## description alone. Its empty path set once doubled as the marker for
    ## an unreadable slot: published, confirmed by its publisher, and then
    ## never offered to a lookup.
    let weak = repeat('e', 64)
    let r = remote("empty-pathset")
    let record = newPortableMemoRecord(weak, newSeq[PortableInput](),
      portableStrongFingerprint(weak, @[]), newSeq[PortableOutput](),
      ffpChecksum, elComplete, MonitoredEvidence, fixedOutput = true)
    let published = publishMemo(r, @[], record, withOutputs = false)
    checkpoint(published.reason)
    require published.ok
    check remoteCandidatePathSets(r, weak).len == 1
    let found = lookupRemoteMemo(remote("empty-pathset-consumer"), @[], weak)
    checkpoint(found.reason)
    check found.hit.isSome
    # And republishing finds its slot rather than taking another.
    check publishMemo(r, @[], record, withOutputs = false).slot ==
      published.slot

  test "a remote lookup asks the store about a record's store paths in one batch":
    # Each store-path input is resolved by asking the store, which costs a
    # process start per query. The remote lookup tells the resolver every
    # basename its candidates name first, once, so it can ask in one batch.
    let weak = repeat('f', 64)
    let glibc = "0123456789abcdfghijklmnpqrsvwxyz-glibc-2.40"
    let gcc = "zyxwvsrqpnmlkjihgfdcba9876543210-gcc-lib-14"
    let inputs = @[
      PortableInput(kind: pikRead, path: "nix-store:" & glibc,
        digest: nixStoreRootIdentity("sha256-glibc"), role: irObserved),
      PortableInput(kind: pikRead, path: "nix-store:" & gcc,
        digest: nixStoreRootIdentity("sha256-gcc"), role: irObserved)]
    let record = newPortableMemoRecord(weak, inputs,
      portableStrongFingerprint(weak, inputs), newSeq[PortableOutput](),
      ffpChecksum, elComplete, MonitoredEvidence)
    let published = publishMemo(remote("prefetch"), @[], record,
      withOutputs = false)
    checkpoint(published.reason)
    require published.ok
    var events: ref seq[string]
    new(events)
    let resolver = proc(basename: string): NixStoreBinding {.gcsafe,
        raises: [].} =
      {.cast(gcsafe).}:
        events[].add("ask " & basename)
      NixStoreBinding(kind: nsbBound, basename: basename,
        narHash: if basename == glibc: "sha256-glibc" else: "sha256-gcc")
    let prefetch = proc(basenames: seq[string]) {.gcsafe, raises: [].} =
      {.cast(gcsafe).}:
        var sorted = basenames
        sorted.sort()
        events[].add("prefetch " & sorted.join(","))
    let found = lookupRemoteMemo(remote("prefetch-consumer"), @[], weak,
      nixStore = resolver, nixStorePrefetch = prefetch)
    checkpoint(found.reason)
    checkpoint(events[].join("\n"))
    check found.hit.isSome
    require events[].len >= 1
    var both = @[glibc, gcc]
    both.sort()
    check events[][0] == "prefetch " & both.join(",")
    var prefetches = 0
    for e in events[]:
      if e.startsWith("prefetch "): inc prefetches
    check prefetches == 1

  test "several path sets for one weak fingerprint are all discoverable":
    let p = project("multi", "int main;\n")
    createDir(p / "out")
    writeFile(p / "out" / "o.txt", "first")
    let weak = repeat('b', 64)
    let r = remote("multi")
    # Execution 1 looked for a header and found none — an include search.
    let first = recordFor(p, weak, "out/o.txt", reads = @["src/main.c"],
      probes = @["src/main.h"])
    let pub1 = publishMemo(r, rootsOf(p), first)
    checkpoint(pub1.reason)
    check pub1.ok
    check pub1.slot == 0
    # Execution 2 found it, read it, and wrote other bytes.
    writeFile(p / "src" / "main.h", "")
    writeFile(p / "out" / "o.txt", "second")
    let second = recordFor(p, weak, "out/o.txt",
      reads = @["src/main.c", "src/main.h"])
    let pub2 = publishMemo(r, rootsOf(p), second)
    check pub2.ok
    check pub2.slot == 1
    check remoteCandidatePathSets(r, weak).len == 2
    # Republishing reuses the slot instead of taking a third.
    check publishMemo(r, rootsOf(p), second).slot == 1
    check remoteCandidatePathSets(r, weak).len == 2
    # With the header present only execution 2 matches...
    let withHeader = lookupRemoteMemo(remote("multi-c1"), rootsOf(p), weak)
    require withHeader.hit.isSome
    check withHeader.hit.get().strongHex == second.strongHex
    # ...and without it, execution 1 does.
    removeFile(p / "src" / "main.h")
    let without = lookupRemoteMemo(remote("multi-c2"), rootsOf(p), weak)
    require without.hit.isSome
    check without.hit.get().strongHex == first.strongHex

  test "a slot on another trusted cache does not make a record discoverable on the one it was published to":
    # A producer publishes to one cache and trusts a second one, which
    # already holds this record's path-set slot (another producer put it
    # there). The record is discoverable on the cache it was published to
    # only if that cache holds a slot naming it, so a consumer that trusts
    # only that cache finds it.
    let other = startOtherServer()
    defer: stopServer(other.process)
    let p = project("two-caches", "int main;\n")
    createDir(p / "out")
    writeFile(p / "out" / "o.txt", "built")
    let weak = repeat('d', 64)
    let record = recordFor(p, weak, "out/o.txt", reads = @["src/main.c"])
    var onOther = remote("two-caches-other")
    onOther.endpoints = @[SubstituteEndpoint(baseUrl: other.url,
      trustedSigners: @[kp.publicKey], priority: 30)]
    onOther.publishEndpoint = other.url
    let seeded = publishMemo(onOther, rootsOf(p), record)
    checkpoint(seeded.reason)
    require seeded.ok
    # The producer: publishes to the suite's server, and trusts the other
    # cache first.
    var producer = remote("two-caches-producer")
    producer.endpoints = @[SubstituteEndpoint(baseUrl: other.url,
      trustedSigners: @[kp.publicKey], priority: 10)] & producer.endpoints
    let published = publishMemo(producer, rootsOf(p), record)
    checkpoint(published.reason)
    check published.ok
    check remoteCandidatePathSets(remote("two-caches-own"), weak).len == 1
    let found = lookupRemoteMemo(remote("two-caches-consumer"), rootsOf(p),
      weak)
    checkpoint(found.reason)
    require found.hit.isSome
    check found.hit.get().strongHex == record.strongHex

  test "a slot the cache will not serve is not taken for a free one":
    # The producer's own entry for its cache trusts only another key, so
    # every occupied slot it reads back is refused on trust. Slot 0 is
    # free (the cache says so), so the producer writes it; reading its own
    # write back is refused, which is not "someone else took it".
    let p = project("untrusted-own", "int main;\n")
    createDir(p / "out")
    writeFile(p / "out" / "o.txt", "built")
    let weak = repeat('1', 64)
    let record = recordFor(p, weak, "out/o.txt", reads = @["src/main.c"])
    var producer = remote("untrusted-own-producer")
    producer.endpoints[0].trustedSigners = @[peerAuth.generateKeypair().publicKey]
    producer.endpoints[0].enforceTrust = true
    let published = publishMemo(producer, rootsOf(p), record)
    checkpoint(published.reason)
    check not published.ok
    check published.slot == -1
    check "path-set slot 0" in published.reason
    check "cannot be read" in published.reason
    check "not trusted" in published.reason
    check "written but not confirmed" in published.reason
    check "hold other path sets" notin published.reason
    # Only slot 0 was written: a consumer that trusts the key finds its
    # one path set, where every one of the sixteen slots used to be filled.
    check remoteCandidatePathSets(remote("untrusted-own-check"), weak).len == 1

  test "an occupied slot that cannot be read is not written over":
    # Slot 0 holds one producer's path set. A second producer, whose
    # entry for the cache trusts only its own key, cannot read it and must
    # neither publish over it nor skip past it.
    let p = project("occupied", "int main;\n")
    createDir(p / "out")
    writeFile(p / "out" / "o.txt", "first")
    let weak = repeat('2', 64)
    let first = recordFor(p, weak, "out/o.txt", reads = @["src/main.c"])
    let seeded = publishMemo(remote("occupied-first"), rootsOf(p), first)
    checkpoint(seeded.reason)
    require seeded.ok
    require seeded.slot == 0
    writeFile(p / "src" / "main.h", "")
    writeFile(p / "out" / "o.txt", "second")
    let second = recordFor(p, weak, "out/o.txt",
      reads = @["src/main.c", "src/main.h"])
    let otherKp = peerAuth.generateKeypair()
    var producer = remote("occupied-second")
    producer.keypair = otherKp
    producer.endpoints[0].trustedSigners = @[otherKp.publicKey]
    producer.endpoints[0].enforceTrust = true
    let published = publishMemo(producer, rootsOf(p), second)
    checkpoint(published.reason)
    check not published.ok
    check "path-set slot 0" in published.reason
    check "cannot be read" in published.reason
    # Slot 0 still holds the first path set, and no second one was added.
    let held = remoteCandidatePathSets(remote("occupied-check"), weak)
    check held.len == 1
    if held.len == 1:
      check pathSetHash(held[0]) == pathSetHash(first.pathSet)

  test "a lookup that cannot read a slot misses naming why, not as unpublished":
    let p = project("unreadable-lookup", "int main;\n")
    createDir(p / "out")
    writeFile(p / "out" / "o.txt", "built")
    let weak = repeat('3', 64)
    let record = recordFor(p, weak, "out/o.txt", reads = @["src/main.c"])
    require publishMemo(remote("unreadable-lookup-pub"), rootsOf(p),
      record).ok
    var consumer = remote("unreadable-lookup-consumer")
    consumer.endpoints[0].trustedSigners =
      @[peerAuth.generateKeypair().publicKey]
    consumer.endpoints[0].enforceTrust = true
    let refused = lookupRemoteMemo(consumer, rootsOf(p), weak)
    checkpoint(refused.reason)
    check refused.hit.isNone
    check "path-set slot 0" in refused.reason
    check "cannot be read" in refused.reason
    check "path-set slot 0" in refused.failure
    # A cache that is not there is not a cache without the slot either.
    let gone = startOtherServer()
    stopServer(gone.process)
    var offline = remote("unreadable-lookup-offline")
    offline.endpoints[0].baseUrl = gone.url
    let unreachable = lookupRemoteMemo(offline, rootsOf(p), weak)
    checkpoint(unreachable.reason)
    check unreachable.hit.isNone
    check "cannot be read" in unreachable.reason
    # And it is reported as a cache that could not be asked, naming it.
    checkpoint(unreachable.failure)
    check gone.url in unreachable.failure
    # Free means every cache said so: one that answers "no such key" does
    # not make the slot free while another cannot be reached.
    var mixed = remote("unreadable-lookup-mixed")
    mixed.endpoints = @[SubstituteEndpoint(baseUrl: gone.url,
      trustedSigners: @[kp.publicKey], priority: 10)] & mixed.endpoints
    let half = lookupRemoteMemo(mixed, rootsOf(p), repeat('7', 64))
    checkpoint(half.reason)
    check half.hit.isNone
    check "cannot be read" in half.reason
    # The failure names the cache that could not be reached, not the one
    # that answered "no such key" after it.
    checkpoint(half.failure)
    check gone.url in half.failure
    check ("endpoint " & baseUrl & ":") notin half.failure
    # The control: a weak fingerprint nothing was published for is free.
    let free = lookupRemoteMemo(remote("unreadable-lookup-free"), rootsOf(p),
      repeat('4', 64))
    checkpoint(free.reason)
    check free.hit.isNone
    check "cannot be read" notin free.reason
    check free.failure == ""

suite "Cache-Scope P3.4 — lookup without materialization":

  setup:
    ensureServer()

  test "another checkout gets the result without running or fetching the rest":
    let a = project("chain-a", "int main;\n")
    let built = buildChain(a, publisher = publisherFor(remote("chain-a")))
    require built.compile.portable
    require built.link.portable
    check built.compile.launched
    check built.link.launched

    # Host B, elsewhere, with no local caches: nothing executes. The compile
    # is resolved from its RECORD alone — its object file is never fetched,
    # because the link that consumes it is served as well — and the link's
    # output is restored.
    let b = project("chain-b/at/another/depth", "int main;\n")
    let served = buildChain(b, lookup = lookupFor(remote("chain-b")),
      restorer = restorerFor(remote("chain-b")))
    checkpoint(served.trace)
    check not served.compile.launched
    check not served.link.launched
    check served.compile.status == asCacheHit
    check served.compile.reason == "portable-resolved"
    check served.link.status == asCacheHit
    check served.link.reason == "portable-restored"
    check not fileExists(b / "obj" / "main.o")
    check readFile(b / "bin" / "app") == readFile(a / "bin" / "app")
    check served.link.portableStrongHex == built.link.portableStrongHex

  test "a source change executes the chain; nothing stale is served":
    let a = project("chg-a", "int main;\n")
    discard buildChain(a, publisher = publisherFor(remote("chg-a")))
    let c = project("chg-c", "int different;\n")
    # A stale object file from some earlier build must not key a hit either.
    createDir(c / "obj")
    writeFile(c / "obj" / "main.o", "object of int main;\n")
    let run = buildChain(c, lookup = lookupFor(remote("chg-c")),
      restorer = restorerFor(remote("chg-c")))
    checkpoint(run.trace)
    check run.compile.launched
    check run.link.launched
    check readFile(c / "obj" / "main.o") == "object of int different;\n"

  test "a fixed-output fetch resolves without running; a plain one runs before its reader is looked up":
    ## A fetch reaches the network, so it is never locally cacheable. A
    ## FIXED-OUTPUT one (its content verified against declared hashes) is
    ## still resolvable by its record, so nothing downstream has to wait for
    ## it — and it never runs when nothing needs its bytes.
    ##
    ## A PLAIN fetch is never served from a record, so the walk before the
    ## build resolves nothing below it. Its reader is looked up at dispatch,
    ## once the fetch has run here (`latePortableLookup`), against the bytes
    ## the fetch produced: they are the publisher's, so the reader is served.
    ## That it runs when the fetch gets other bytes is pinned by "adversarial:
    ## a plain fetch that gets other bytes makes its reader run".
    proc fetchGraph(p: string; fixed: bool): seq[BuildAction] =
      createDir(p / "upstream" / "pkg")
      writeFile(p / "upstream" / "pkg" / "index.js", "module.exports=1\n")
      # The fetch's stand-in is a `write-text` builtin, a kind whose record
      # may cross hosts. It was a `preserve-tree` until owner decision
      # 2026-10-31 refused that kind (it copies its sources' mode bits and
      # reads its previous manifest; Edge-Derived-Identities.md §10 decision
      # 23 rider), which would keep this record local whatever its
      # fixed-output status.
      let fetch = BuildAction(
        governingLockIdentity: lockIdentityOutsideSolvedGraph(),
        kind: bakWriteText, id: "t-pmc-fetch", deps: @[],
        inputs: @[p / "upstream" / "pkg" / "index.js"],
        outputs: @[p / "fetched" / "pkg" / "index.js"],
        cwd: p, cacheable: false, fixedOutput: fixed,
        publishToBinaryCache: false, actionCachePolicy: ffpChecksum,
        weakFingerprint: fingerprintForPayload("t-pmc-fetch"),
        builtinText: "module.exports=1\n")
      let build = BuildAction(
        governingLockIdentity: lockIdentityOutsideSolvedGraph(),
        kind: bakWriteText, id: "t-pmc-bundle", deps: @["t-pmc-fetch"],
        inputs: @[p / "fetched" / "pkg" / "index.js"],
        outputs: @[p / "bin" / "bundle.js"],
        cwd: p, cacheable: true, publishToBinaryCache: true,
        actionCachePolicy: ffpChecksum,
        weakFingerprint: fingerprintForPayload("t-pmc-bundle"),
        builtinText: "bundled\n")
      createDir(p / "bin")
      @[fetch, build]
    proc run(p: string; fixed: bool; publisher: PortableMemoPublisher = nil;
             lookup: PortableMemoLookup = nil;
             restorer: PortableMemoRestorer = nil):
        tuple[results: seq[ActionResult], trace: string] =
      var config = defaultBuildEngineConfig(p.parentDir / "cache")
      config.maxParallelism = 1
      config.portableRoots = rootsOf(p)
      config.portableMemoPublisher = publisher
      config.portableLookup = lookup != nil
      config.portableMemoLookup = lookup
      config.portableMemoRestorer = restorer
      let built = runBuild(graph(fetchGraph(p, fixed), newSeq[BuildPool]()),
        config)
      for event in built.trace:
        result.trace.add($event & "\n")
      result.results = built.results

    for fixed in [true, false]:
      let tag = if fixed: "fixed" else: "plain"
      let a = project("fetch-a-" & tag, "int main;\n")
      let first = run(a, fixed, publisher = publisherFor(remote("fa" & tag)))
      for r in first.results:
        require r.status == asSucceeded
      let b = project("fetch-b-" & tag & "/elsewhere", "int main;\n")
      let served = run(b, fixed, lookup = lookupFor(remote("fb" & tag)),
        restorer = restorerFor(remote("fb" & tag)))
      checkpoint(tag & "\n" & served.trace)
      for r in served.results:
        if fixed or r.id == "t-pmc-bundle":
          check not r.launched
          check r.status == asCacheHit
        else:
          check r.launched
          check r.status == asSucceeded
      if not fixed:
        # Not resolved before the build; looked up only after the fetch ran.
        let fetched = served.trace.find(
          "\"t-pmc-fetch\", event: \"asSucceeded\"")
        let resolved = served.trace.find(
          "\"t-pmc-bundle\", event: \"portable-resolved\"")
        check fetched >= 0
        check resolved > fetched
        check readFile(b / "fetched" / "pkg" / "index.js") ==
          "module.exports=1\n"
      check readFile(b / "bin" / "bundle.js") == "bundled\n"
      # Nothing downstream needed the fetched bytes, so they never came.
      check dirExists(b / "fetched") == not fixed

  test "a host-bound action is never offered to another host":
    let a = project("hostbound", "int main;\n")
    var action = BuildAction(
      governingLockIdentity: lockIdentityOutsideSolvedGraph(),
      kind: bakWriteText, id: "t-pmc-hostbound", deps: @[],
      inputs: @[a / "src" / "main.c"], outputs: @[a / "out" / "hb.txt"],
      cwd: a, cacheable: true, publishToBinaryCache: true,
      actionCachePolicy: ffpChecksum,
      weakFingerprint: fingerprintForPayload("t-pmc-hostbound"),
      builtinText: "host specific\n", determinism: some(edHostBound))
    createDir(a / "out")
    var config = defaultBuildEngineConfig(a.parentDir / "cache")
    config.maxParallelism = 1
    config.portableRoots = rootsOf(a)
    config.portableMemoPublisher = publisherFor(remote("hostbound"))
    let run = runBuild(graph(@[action], newSeq[BuildPool]()), config)
    var trace = ""
    for event in run.trace:
      trace.add($event & "\n")
    check "portable-memo-host-bound" in trace
    check "portable-memo-published" notin trace

  test "a preserve-tree producer is not published, so a consumer runs it before its reader is looked up":
    # Owner decision 2026-10-31 (Edge-Derived-Identities.md §10 decision 23
    # rider): a builtin publishes only when its kind reads exactly its
    # declared inputs. `preserve-tree` copies its sources' mode bits and
    # reads its previous manifest, so its record stays on its host. This
    # case used to assert that the reader of the produced tree was served on
    # another checkout through the producer's published manifest; with the
    # producer refused, the reader's input under `tree/` has no published
    # identity, so the walk before the build resolves neither, and the
    # producer runs. (The manifest-resolution path itself needs a
    # publishable directory producer, which no allowed builtin kind is.)
    # The reader is then looked up at dispatch (`latePortableLookup`), its
    # input identified from the tree the producer just wrote here; that tree
    # has the publisher's bytes, so the reader is served. That it runs when
    # the tree differs is pinned by "adversarial: a preserve-tree producer
    # that copies other bytes makes its reader run".
    proc treeGraph(p: string): seq[BuildAction] =
      # The source tree the builtin copies from, identical on both hosts.
      createDir(p / "tree-src" / "sub")
      writeFile(p / "tree-src" / "a.txt", "A\n")
      writeFile(p / "tree-src" / "sub" / "b.txt", "B\n")
      # Produces a directory; its only FILE output is its manifest, so a
      # read under `tree/` can only be identified through the directory's
      # listing in the record.
      let tree = BuildAction(
        governingLockIdentity: lockIdentityOutsideSolvedGraph(),
        kind: bakPreserveTree, id: "t-pmc-tree", deps: @[],
        inputs: @[p / "tree-src" / "a.txt", p / "tree-src" / "sub" / "b.txt"],
        outputs: @[p / ".repro" / "preserve-tree" / "t-pmc-tree.manifest"],
        declaredOutputs: @[p / "tree"],
        cwd: p, cacheable: true, publishToBinaryCache: false,
        actionCachePolicy: ffpChecksum,
        weakFingerprint: fingerprintForPayload("t-pmc-tree"),
        builtinText: "tree-src\ntree",
        builtinEntries: @["a.txt", "sub/b.txt"])
      let use = BuildAction(
        governingLockIdentity: lockIdentityOutsideSolvedGraph(),
        kind: bakWriteText, id: "t-pmc-use", deps: @["t-pmc-tree"],
        inputs: @[p / "tree" / "a.txt", p / "tree" / "sub" / "b.txt"],
        outputs: @[p / "bin" / "use"],
        cwd: p, cacheable: true, publishToBinaryCache: true,
        actionCachePolicy: ffpChecksum,
        weakFingerprint: fingerprintForPayload("t-pmc-use"),
        builtinText: "used the tree\n")
      createDir(p / "bin")
      @[tree, use]
    proc run(p: string; publisher: PortableMemoPublisher = nil;
             lookup: PortableMemoLookup = nil;
             restorer: PortableMemoRestorer = nil):
        tuple[results: seq[ActionResult], trace: string] =
      var config = defaultBuildEngineConfig(p.parentDir / "cache")
      config.maxParallelism = 1
      config.portableRoots = rootsOf(p)
      config.portableMemoPublisher = publisher
      config.portableLookup = lookup != nil
      config.portableMemoLookup = lookup
      config.portableMemoRestorer = restorer
      let built = runBuild(graph(treeGraph(p), newSeq[BuildPool]()), config)
      for event in built.trace:
        result.trace.add($event & "\n")
      result.results = built.results

    let a = project("tree-a", "int main;\n")
    let first = run(a, publisher = publisherFor(remote("tree-a")))
    checkpoint(first.trace)
    for r in first.results:
      require r.status == asSucceeded
    # (`$event` quotes the detail, so the kind is matched without its quotes.)
    check "portable-memo-publish-refused" in first.trace
    check "preserve-tree" in first.trace and "builtin" in first.trace
    let b = project("tree-b/elsewhere", "int main;\n")
    let served = run(b, lookup = lookupFor(remote("tree-b")),
      restorer = restorerFor(remote("tree-b")))
    checkpoint(served.trace)
    for r in served.results:
      if r.id == "t-pmc-tree":
        check r.launched
        check r.status == asSucceeded
      else:
        check not r.launched
        check r.status == asCacheHit
    # Not resolved before the build; looked up only after the producer ran.
    let produced = served.trace.find("\"t-pmc-tree\", event: \"asSucceeded\"")
    let resolved = served.trace.find(
      "\"t-pmc-use\", event: \"portable-resolved\"")
    check produced >= 0
    check resolved > produced
    check dirExists(b / "tree")
    check readFile(b / "bin" / "use") == "used the tree\n"

  test "a cache that cannot be reached is reported, not taken for a miss":
    ## Binary-Caches.md §"Preferred Consumption Model": a lookup that could
    ## not get a configured cache's answer says so, naming the cache, in
    ## the trace of every edge it failed for and once for the build; the
    ## build still runs the edges. The cache here is a real server that
    ## has been stopped, so every connect to it is refused.
    let gone = startOtherServer()
    stopServer(gone.process)
    var offline = remote("unreachable-chain")
    offline.endpoints[0].baseUrl = gone.url
    let d = project("unreachable-chain", "int main;\n")
    let run = buildChain(d, lookup = lookupFor(offline),
      restorer = restorerFor(offline))
    checkpoint(run.trace)
    check run.compile.launched
    check run.link.launched
    check run.compile.status == asSucceeded
    check run.link.status == asSucceeded
    let failed = traceLines(run.trace, "portable-lookup-failed")
    # Both edges looked up, and both lookups failed.
    check failed.len == 2
    for line in failed:
      check gone.url in line
    # The fallback is still recorded as a miss.
    check traceLines(run.trace, "portable-miss").len == 2
    # Once for the build, though both edges failed: the first failure.
    checkpoint(run.run.portableLookupFailure)
    check gone.url in run.run.portableLookupFailure
    check "cannot be read" in run.run.portableLookupFailure

  test "a cache that answers with nothing published reports no failure":
    # The control: the same chain against a reachable cache that holds
    # nothing for it is an ordinary miss.
    let e = project("reachable-empty-chain", "int empty;\n")
    let run = buildChain(e, lookup = lookupFor(remote("reachable-empty")),
      restorer = restorerFor(remote("reachable-empty")))
    checkpoint(run.trace)
    check run.compile.launched
    check run.link.launched
    check traceLines(run.trace, "portable-miss").len == 2
    check traceLines(run.trace, "portable-lookup-failed").len == 0
    check run.run.portableLookupFailure == ""

  test "an output that cannot be restored falls back to executing":
    let a = project("fail-a", "int main;\n")
    discard buildChain(a, publisher = publisherFor(remote("fail-a")))
    let d = project("fail-d", "int main;\n")
    let run = buildChain(d, lookup = lookupFor(remote("fail-d")),
      restorer = failingRestorer())
    checkpoint(run.trace)
    # The link cannot be put in place, so it executes; that makes the
    # compile's object file needed, which has no published bytes either.
    check "portable-restore-failed" in run.trace
    check run.compile.launched
    check run.link.launched
    check fileExists(d / "obj" / "main.o")
    check fileExists(d / "bin" / "app")

  # ADVERSARIAL: a consumer whose upstream is not served from a record (a
  # plain fetch, a refused preserve-tree producer) must not be served on a
  # checkout where that upstream produces OTHER bytes than the publishing
  # checkout's — not through a stale copy of the publisher's bytes planted
  # on disk before the build (what the pre-pass would see if it read the
  # disk), and not through the dispatch-time lookup after the upstream ran.
  # Each case plants the publisher's bytes on B's disk before the build and
  # has B's upstream write other ones; with the same bytes the consumer is
  # served (the two cases above).
  proc advRun(p: string; actions: seq[BuildAction];
              publisher: PortableMemoPublisher = nil;
              lookup: PortableMemoLookup = nil;
              restorer: PortableMemoRestorer = nil):
      tuple[results: seq[ActionResult], trace: string] =
    var config = defaultBuildEngineConfig(p.parentDir / "cache")
    config.maxParallelism = 1
    config.portableRoots = rootsOf(p)
    config.portableMemoPublisher = publisher
    config.portableLookup = lookup != nil
    config.portableMemoLookup = lookup
    config.portableMemoRestorer = restorer
    let built = runBuild(graph(actions, newSeq[BuildPool]()), config)
    for event in built.trace:
      result.trace.add($event & "\n")
    result.results = built.results

  test "adversarial: a plain fetch that gets other bytes makes its reader run":
    proc fetchGraph(p, fetched: string): seq[BuildAction] =
      createDir(p / "bin")
      let fetch = BuildAction(
        governingLockIdentity: lockIdentityOutsideSolvedGraph(),
        kind: bakWriteText, id: "t-pmc-adv-fetch", deps: @[],
        inputs: @[], outputs: @[p / "fetched" / "pkg" / "index.js"],
        cwd: p, cacheable: false, fixedOutput: false,
        publishToBinaryCache: false, actionCachePolicy: ffpChecksum,
        weakFingerprint: fingerprintForPayload("t-pmc-adv-fetch"),
        builtinText: fetched)
      let bundle = BuildAction(
        governingLockIdentity: lockIdentityOutsideSolvedGraph(),
        kind: bakWriteText, id: "t-pmc-adv-bundle", deps: @["t-pmc-adv-fetch"],
        inputs: @[p / "fetched" / "pkg" / "index.js"],
        outputs: @[p / "bin" / "bundle.js"],
        cwd: p, cacheable: true, publishToBinaryCache: true,
        actionCachePolicy: ffpChecksum,
        weakFingerprint: fingerprintForPayload("t-pmc-adv-bundle"),
        builtinText: "bundled\n")
      @[fetch, bundle]
    let a = project("adv-fetch-a", "int main;\n")
    let first = advRun(a, fetchGraph(a, "module.exports=1\n"),
      publisher = publisherFor(remote("adv-fa")))
    checkpoint(first.trace)
    for r in first.results:
      require r.status == asSucceeded
    require "portable-memo-published" in first.trace
    let b = project("adv-fetch-b/elsewhere", "int main;\n")
    # A stale copy of A's fetched bytes, left from some earlier build.
    createDir(b / "fetched" / "pkg")
    writeFile(b / "fetched" / "pkg" / "index.js", "module.exports=1\n")
    let served = advRun(b, fetchGraph(b, "module.exports=2\n"),
      lookup = lookupFor(remote("adv-fb")),
      restorer = restorerFor(remote("adv-fb")))
    checkpoint(served.trace)
    for r in served.results:
      check r.launched
      check r.status == asSucceeded
    check "t-pmc-adv-bundle\", event: \"asCacheHit" notin served.trace
    check readFile(b / "fetched" / "pkg" / "index.js") == "module.exports=2\n"

  test "adversarial: a preserve-tree producer that copies other bytes makes its reader run":
    proc treeGraph(p, aText: string): seq[BuildAction] =
      createDir(p / "tree-src" / "sub")
      writeFile(p / "tree-src" / "a.txt", aText)
      writeFile(p / "tree-src" / "sub" / "b.txt", "B\n")
      createDir(p / "bin")
      let tree = BuildAction(
        governingLockIdentity: lockIdentityOutsideSolvedGraph(),
        kind: bakPreserveTree, id: "t-pmc-adv-tree", deps: @[],
        inputs: @[p / "tree-src" / "a.txt", p / "tree-src" / "sub" / "b.txt"],
        outputs: @[p / ".repro" / "preserve-tree" / "t-pmc-adv-tree.manifest"],
        declaredOutputs: @[p / "tree"],
        cwd: p, cacheable: true, publishToBinaryCache: false,
        actionCachePolicy: ffpChecksum,
        weakFingerprint: fingerprintForPayload("t-pmc-adv-tree"),
        builtinText: "tree-src\ntree",
        builtinEntries: @["a.txt", "sub/b.txt"])
      let use = BuildAction(
        governingLockIdentity: lockIdentityOutsideSolvedGraph(),
        kind: bakWriteText, id: "t-pmc-adv-use", deps: @["t-pmc-adv-tree"],
        inputs: @[p / "tree" / "a.txt", p / "tree" / "sub" / "b.txt"],
        outputs: @[p / "bin" / "use"],
        cwd: p, cacheable: true, publishToBinaryCache: true,
        actionCachePolicy: ffpChecksum,
        weakFingerprint: fingerprintForPayload("t-pmc-adv-use"),
        builtinText: "used the tree\n")
      @[tree, use]
    let a = project("adv-tree-a", "int main;\n")
    let first = advRun(a, treeGraph(a, "A\n"),
      publisher = publisherFor(remote("adv-ta")))
    checkpoint(first.trace)
    for r in first.results:
      require r.status == asSucceeded
    require "portable-memo-publish-refused" in first.trace
    require "portable-memo-published" in first.trace
    let b = project("adv-tree-b/elsewhere", "int main;\n")
    # A stale copy of A's tree, left from some earlier build.
    createDir(b / "tree" / "sub")
    writeFile(b / "tree" / "a.txt", "A\n")
    writeFile(b / "tree" / "sub" / "b.txt", "B\n")
    let served = advRun(b, treeGraph(b, "A changed\n"),
      lookup = lookupFor(remote("adv-tb")),
      restorer = restorerFor(remote("adv-tb")))
    checkpoint(served.trace)
    for r in served.results:
      check r.launched
      check r.status == asSucceeded
    check "t-pmc-adv-use\", event: \"asCacheHit" notin served.trace
    check readFile(b / "tree" / "a.txt") == "A changed\n"

if baseUrl.len > 0:
  stopServer(srvProc)
  try: removeDir(extendedPath(TmpDir))
  except CatchableError: discard
