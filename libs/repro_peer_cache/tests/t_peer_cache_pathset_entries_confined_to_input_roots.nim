## Distributed-Execution: a two-phase lookup looks only inside the action's
## input roots, and every lookup is bounded.
##
## In a lookup (`fetchTwoPhase`) the SERVING peer chooses the selectors and
## so the PathSets the consumer evaluates: Step 2 looks at every name a
## PathSet lists on THIS host (a file is hashed, a directory enumerated, a
## link read), and Step 4 asks the peer for the record of the selector whose
## strong fingerprint matched what was found. This suite pins the bounds:
##
##   * a PathSet naming anything outside the action's input roots (the
##     workspace, the declared input roots, the declared inputs) once its
##     names are rebased and joined to the working directory -- an absolute
##     path elsewhere, a `..` that leaves the roots, a link inside them that
##     points out -- is a miss and NONE of its names is looked at. The
##     lookup's probe (`ObservationProbe`) sees every location it looks at,
##     and the serving node is never asked for the record of a selector it
##     computed over a file outside the roots;
##   * a PathSet inside the roots still hits (the control), `..` and links
##     that stay inside included;
##   * selectors, PathSets, entries per PathSet and hashed bytes are capped
##     per lookup (`TwoPhaseLookupLimits`);
##   * a lookup has a wall-clock budget, and a peer that offered selectors
##     and then did not serve what they name is marked suspect when the
##     lookup runs out of it.
##
## Two in-process nodes with their own host CAs, real TLS on loopback. The
## serving node's selector, content and entry readers are replaced by the
## test (the server's own seams), so it serves exactly the PathSets under
## test; in the budget case a TCP relay between the nodes stops passing the
## consumer's requests on once the selectors are out.

import std/[asyncdispatch, asyncnet, monotimes, nativesockets, options, os,
            strutils, tables, times, unittest]

import repro_core/evidence_source
import repro_hash
import repro_local_store
import repro_peer_cache
import repro_cli_support/peer_cache_wiring

import ./m7_test_pki

type
  Served = ref object
    ## What the serving node offers and serves, and what it was asked for.
    selectors: seq[MemoSelector]
    blobs: Table[BlobDigest, seq[byte]]
    entries: Table[BlobDigest, seq[byte]]
      ## Encoded memo entries by strong fingerprint.
    blobRequests: seq[BlobDigest]
    entryRequests: seq[BlobDigest]
    onSelectors: proc () {.gcsafe, closure.}

  Nodes = object
    base: string
    consumer: PeerCacheHost
    server: PeerCacheHost
    serverId: PeerId
    leaf: LeafCredential
    served: Served

  StallingRelay = ref object
    ## A TCP relay between the consumer and the serving node. Once `holding`
    ## is set it stops passing the consumer's bytes on, so the node never
    ## sees another request: from the consumer's side, a peer that offered
    ## selectors and then withholds what they name.
    listener: AsyncSocket
    port: Port
    target: Port
    holding: bool
    sockets: seq[AsyncSocket]

proc pump(relay: StallingRelay; src, dst: AsyncSocket;
          fromConsumer: bool) {.async.} =
  try:
    while true:
      let data = await src.recv(64 * 1024)
      if data.len == 0:
        break
      if fromConsumer and relay.holding:
        continue
      await dst.send(data)
  except CatchableError:
    discard

proc serve(relay: StallingRelay) {.async.} =
  while true:
    var conn: AsyncSocket
    try:
      conn = await relay.listener.accept()
    except CatchableError:
      return
    let upstream = newAsyncSocket(buffered = false)
    try:
      await upstream.connect("127.0.0.1", relay.target)
    except CatchableError:
      conn.close()
      continue
    relay.sockets.add(conn)
    relay.sockets.add(upstream)
    asyncCheck relay.pump(conn, upstream, true)
    asyncCheck relay.pump(upstream, conn, false)

proc startRelay(target: Port): StallingRelay =
  # Unbuffered: a buffered `recv` waits for the whole size it is given.
  result = StallingRelay(target: target,
    listener: newAsyncSocket(buffered = false))
  result.listener.setSockOpt(OptReuseAddr, true)
  result.listener.bindAddr(Port(0), "127.0.0.1")
  result.listener.listen()
  result.port = result.listener.getLocalAddr()[1]
  asyncCheck result.serve()

proc stop(relay: StallingRelay) =
  try:
    relay.listener.close()
  except CatchableError:
    discard
  for sock in relay.sockets:
    try:
      sock.close()
    except CatchableError:
      discard

proc startNodes(name: string; relayed = false): (Nodes, StallingRelay) =
  ## The consumer `a` and the serving node `m`, pinning each other, with
  ## `m`'s memo and content readers answering from `Served`. `relayed`
  ## puts a `StallingRelay` between them.
  var nodes = Nodes(base: m7TestBase(name), served: Served())
  let a = newTestNode(nodes.base, "a")
  let m = newTestNode(nodes.base, "m")
  mutualTrust([a, m])
  nodes.serverId = m.identity.hostId
  nodes.leaf = mintNodeCredential(m.identity, lrDaemon,
    identityPolicyOf(tpHardened))
  nodes.server = startPeerCacheHost(tlsConfig(m), m.identity.hostId,
    cacheRoot = nodes.base / "m-cache")
  let served = nodes.served
  nodes.server.server.memoSelectorReader = proc(weak: BlobDigest):
      seq[MemoSelector] {.gcsafe.} =
    {.cast(gcsafe).}:
      if not served.onSelectors.isNil:
        served.onSelectors()
      served.selectors
  nodes.server.server.localStoreReader = proc(digest: BlobDigest):
      Option[seq[byte]] {.gcsafe.} =
    {.cast(gcsafe).}:
      served.blobRequests.add(digest)
      if served.blobs.hasKey(digest): some(served.blobs[digest])
      else: none(seq[byte])
  nodes.server.server.memoEntryReader = proc(weak, strong: BlobDigest):
      Option[seq[byte]] {.gcsafe.} =
    {.cast(gcsafe).}:
      served.entryRequests.add(strong)
      if served.entries.hasKey(strong): some(served.entries[strong])
      else: none(seq[byte])
  var relay: StallingRelay = nil
  var port = nodes.server.actualPort
  if relayed:
    relay = startRelay(port)
    port = relay.port
  nodes.consumer = startPeerCacheHost(tlsConfig(a,
    seeds = @[initEndpoint("127.0.0.1", port)]), a.identity.hostId,
    cacheRoot = nodes.base / "a-cache")
  (nodes, relay)

proc stopNodes(nodes: Nodes; relay: StallingRelay = nil) =
  nodes.consumer.stop()
  nodes.server.stop()
  if not relay.isNil:
    relay.stop()
  removeDir(nodes.base)

proc weakOf(label: string): BlobDigest =
  digestOf(label.toOpenArrayByte(0, label.high))

proc contextIn(ws: string; label: string): TwoPhaseContext =
  ## A portable action running in `<ws>/build/sub`, whose input roots are
  ## the workspace alone.
  TwoPhaseContext(peerKey: weakOf(label), cwd: ws / "build" / "sub",
    workspaceRoot: ws, portable: true)

proc offer(served: Served; ctx: TwoPhaseContext; entries: seq[string];
           strong = none(BlobDigest)): tuple[psd, strong: BlobDigest] =
  ## Serves a PathSet of `entries` and offers ONE selector for it: `strong`,
  ## or else the strong fingerprint THIS host computes over it -- the guess
  ## a peer makes when it wants to learn what is there. Computing it here
  ## looks at the files, which the lookup's probe does not see.
  let bytes = encodePeerPathSet(entries)
  let psd = digestOf(bytes)
  served.blobs[psd] = bytes
  let s =
    if strong.isSome: strong.get()
    else: twoPhaseStrongFingerprint(ctx.peerKey, psd,
      identitiesFor(canonicalPathSet(entries), ctx))
  served.selectors.add(MemoSelector(pathSetDigest: psd,
    strongFingerprint: s))
  (psd, s)

proc otherStrong(seed: int): BlobDigest =
  weakOf("no input on this host gives this strong fingerprint " & $seed)

proc lookedAtOutside(location, outside: string): bool =
  ## Whether looking at `location` (an lstat, a read) touches something
  ## beneath `outside`: its directory as the kernel resolves it, then its
  ## own name.
  var dir = parentDir(location)
  try:
    dir = expandFilename(dir)
  except OSError:
    dir = normalizedPath(dir)
  let resolved = normalizedPath(dir / extractFilename(location))
  resolved == outside or resolved.startsWith(outside & DirSep)

proc writeBytes(path: string; n: int; fill: char) =
  createDir(parentDir(path))
  writeFile(path, repeat(fill, n))

suite "a peer's PathSet is looked at only inside the action's input roots":

  test "names outside the roots are never looked at, and their records never asked for":
    let (nodes, _) = startNodes("pc-confine")
    defer: stopNodes(nodes)
    let ws = nodes.base / "ws"
    createDir(ws / "build" / "sub")
    writeBytes(ws / "src" / "a.h", 16, 'a')
    let outsideDir = nodes.base / "outside"
    createDir(outsideDir / "dir")
    writeFile(outsideDir / "HEAD", "ref: refs/heads/main\n")
    writeFile(outsideDir / "dir" / "one", "1")
    let outside = expandFilename(outsideDir)
    # A link inside the workspace that points out of it.
    createSymlink(outside, ws / "link-out")
    let ctx = contextIn(ws, "confine")
    # One PathSet per way of naming the file outside, each offered with the
    # strong fingerprint this host computes over it: before these bounds,
    # the consumer reproduced it and asked for that record, which told the
    # peer what the file holds.
    discard nodes.served.offer(ctx, @[ReadEntryTag & outside / "HEAD"])
    discard nodes.served.offer(ctx,
      @[ReadEntryTag & "../../../outside/HEAD"])
    discard nodes.served.offer(ctx, @[EnumerationEntryTag & outside / "dir"])
    discard nodes.served.offer(ctx,
      @[ReadEntryTag & "$WORKSPACE/link-out/HEAD"])
    # An in-root name beside an outside one: the PathSet as a whole is out.
    discard nodes.served.offer(ctx, @[ReadEntryTag & "$WORKSPACE/src/a.h",
      ReadEntryTag & outside / "HEAD"])
    var probed: seq[string] = @[]
    let probe = proc (location: string) {.gcsafe, closure.} =
      probed.add(location)
    let outcome = waitFor fetchTwoPhase(nodes.consumer.client, ctx,
      probe = probe)
    checkpoint("outcome: " & outcome.reason)
    checkpoint("looked at: " & probed.join(", "))
    check outcome.selectorsOffered == 5
    check not outcome.hit
    check outcome.confinementMisses == 5
    check outcome.pathSetsEvaluated == 0
    var outsideLooks = 0
    for location in probed:
      if lookedAtOutside(location, outside):
        inc outsideLooks
    check outsideLooks == 0
    # The peer learned nothing: no record was asked for.
    check nodes.served.entryRequests.len == 0
    # A miss, not a suspicion: an honest producer may have read elsewhere.
    check nodes.consumer.client.suspectMarks == 0

  test "an in-root PathSet still hits, with `..` and links that stay inside":
    let (nodes, _) = startNodes("pc-control")
    defer: stopNodes(nodes)
    let ws = nodes.base / "ws"
    createDir(ws / "build" / "sub")
    writeBytes(ws / "src" / "a.h", 16, 'a')
    writeBytes(ws / "src" / "main.c", 32, 'm')
    createSymlink("a.h", ws / "src" / "alias.h")
    let ctx = contextIn(ws, "control")
    let names = @["$WORKSPACE/src/main.c", "../../src/a.h",
                  "$WORKSPACE/src/alias.h"]
    var entries: seq[string] = @[]
    for name in names:
      entries.add(ReadEntryTag & name)
    let (psd, strong) = nodes.served.offer(ctx, entries)
    # The record those names are the inputs of, one output blob, attested
    # by the serving node: what a conforming producer publishes.
    let text = "the output\n"
    var output = newSeq[byte](text.len)
    for i, c in text:
      output[i] = byte(c)
    let outDigest = digestOf(output)
    nodes.served.blobs[outDigest] = output
    var casDigest = ContentDigest(algorithm: haBlake3_256,
      domain: hdCasContent)
    casDigest.bytes = bytes(outDigest)
    var record = ActionResultRecord(policy: ffpChecksum,
      outputPayloadKind: opkCasBlobs,
      outputs: @[OutputBlob(path: "$WORKSPACE/out/hello",
        metadata: FileMetadata(kind: ffkRegular,
          sizeBytes: uint64(output.len)),
        blob: CasBlobRef(digest: casDigest, sizeBytes: uint64(output.len)),
        permissions: {fpUserRead, fpUserWrite})])
    for i, name in names:
      record.inputs.add(FileFingerprint(path: name, policy: ffpChecksum,
        metadata: FileMetadata(kind: ffkRegular, sizeBytes: 16),
        hasLocalHash: true,
        localHash: LocalInvalidationHash(algorithm: haXxh3_64,
          domain: hdLocalInvalidation, value: uint64(i + 1))))
    var entry = MemoEntry(weakFingerprint: ctx.peerKey, pathSetDigest: psd,
      strongFingerprint: strong,
      recordBytes: encodeActionResultRecord(record),
      outputDigests: @[outDigest],
      evidenceLevel: elComplete, evidenceSource: MonitoredEvidence)
    attest(entry, nodes.leaf)
    nodes.served.entries[strong] = encodeMemoEntry(entry)
    let outcome = waitFor fetchTwoPhase(nodes.consumer.client, ctx)
    checkpoint("outcome: " & outcome.reason)
    check outcome.hit
    check outcome.confinementMisses == 0
    check outcome.bundle.blobs == @[output]
    check nodes.consumer.client.suspectMarks == 0

suite "every lookup is bounded":

  test "selectors and PathSets are capped per lookup":
    let (nodes, _) = startNodes("pc-selectors")
    defer: stopNodes(nodes)
    let ws = nodes.base / "ws"
    createDir(ws / "build" / "sub")
    let ctx = contextIn(ws, "selectors")
    for i in 0 ..< 40:
      discard nodes.served.offer(ctx,
        @[ReadEntryTag & "$WORKSPACE/src/f" & $i & ".h"],
        some(otherStrong(i)))
    var limits = DefaultTwoPhaseLookupLimits
    limits.maxSelectors = 8
    limits.maxPathSets = 4
    let outcome = waitFor fetchTwoPhase(nodes.consumer.client, ctx,
      limits = limits)
    checkpoint("outcome: " & outcome.reason)
    check outcome.selectorsOffered == 40
    check not outcome.hit
    check nodes.served.blobRequests.len <= 4
    check outcome.pathSetsEvaluated <= 4
    check outcome.limitReached.len > 0
    # A peer with a long list is not a suspect for it.
    check nodes.consumer.client.suspectMarks == 0

  test "a PathSet naming more entries than the cap is not looked at":
    let (nodes, _) = startNodes("pc-entries")
    defer: stopNodes(nodes)
    let ws = nodes.base / "ws"
    createDir(ws / "build" / "sub")
    let ctx = contextIn(ws, "entries")
    var many: seq[string] = @[]
    for i in 0 ..< 50:
      many.add(ReadEntryTag & "$WORKSPACE/many/f" & $i)
    discard nodes.served.offer(ctx, many)
    var limits = DefaultTwoPhaseLookupLimits
    limits.maxPathSetEntries = 20
    var probed = 0
    let probe = proc (location: string) {.gcsafe, closure.} =
      inc probed
    let outcome = waitFor fetchTwoPhase(nodes.consumer.client, ctx,
      limits = limits, probe = probe)
    checkpoint("outcome: " & outcome.reason)
    check not outcome.hit
    check probed == 0
    check outcome.pathSetsEvaluated == 0
    check outcome.limitReached.len > 0
    check nodes.served.entryRequests.len == 0

  test "hashing stops at the byte cap":
    let (nodes, _) = startNodes("pc-bytes")
    defer: stopNodes(nodes)
    let ws = nodes.base / "ws"
    createDir(ws / "build" / "sub")
    var entries: seq[string] = @[]
    for i in 0 ..< 4:
      writeBytes(ws / "big" / ("f" & $i), 1 shl 20, char(ord('a') + i))
      entries.add(ReadEntryTag & "$WORKSPACE/big/f" & $i)
    let ctx = contextIn(ws, "bytes")
    discard nodes.served.offer(ctx, entries)
    var limits = DefaultTwoPhaseLookupLimits
    limits.maxHashedBytes = (5 shl 20) div 2
    let outcome = waitFor fetchTwoPhase(nodes.consumer.client, ctx,
      limits = limits)
    checkpoint("outcome: " & outcome.reason)
    check not outcome.hit
    check outcome.bytesHashed <= limits.maxHashedBytes
    check outcome.pathSetsEvaluated == 0
    check outcome.limitReached.len > 0
    check nodes.served.entryRequests.len == 0

  test "a lookup that runs out of its budget marks the withholding peer suspect":
    let (nodes, relay) = startNodes("pc-budget", relayed = true)
    defer: stopNodes(nodes, relay)
    require nodes.consumer.client.isConnected(nodes.serverId)
    let ws = nodes.base / "ws"
    createDir(ws / "build" / "sub")
    let ctx = contextIn(ws, "budget")
    for i in 0 ..< 12:
      discard nodes.served.offer(ctx,
        @[ReadEntryTag & "$WORKSPACE/src/w" & $i & ".h"],
        some(otherStrong(i)))
    # The node answers the selector request, then hears nothing more.
    nodes.served.onSelectors = proc () {.gcsafe, closure.} =
      relay.holding = true
    nodes.consumer.client.fetchTimeoutMs = 400
    var limits = DefaultTwoPhaseLookupLimits
    limits.budgetMs = 1_000
    let started = getMonoTime()
    let outcome = waitFor fetchTwoPhase(nodes.consumer.client, ctx,
      limits = limits)
    let elapsedMs = (getMonoTime() - started).inMilliseconds
    checkpoint("outcome after " & $elapsedMs & " ms: " & outcome.reason)
    check outcome.selectorsOffered == 12
    check not outcome.hit
    check nodes.served.blobRequests.len == 0
    # Twelve withheld PathSets at 400 ms each would hold it for 4.8 s.
    check elapsedMs < 3_000
    check "budget" in outcome.limitReached
    check outcome.withholdingPeers == @[nodes.serverId]
    check nodes.consumer.client.suspectMarks == 1
