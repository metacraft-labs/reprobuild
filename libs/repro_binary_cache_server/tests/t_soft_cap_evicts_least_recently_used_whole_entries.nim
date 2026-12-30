## The binary cache's soft-cap sweep evicts what was USED least recently, and
## an entry it evicted from is absent.
##
## The rules are in ``recipes/cache/EVICTION-POLICY.md``. Before them the
## sweep ordered payloads by the time they were first written, so the most
## read payload was evicted as soon as it was the oldest one written, and a
## publish of an entry the cache already held could evict that very entry in
## the same request. The sweep also left an evicted entry's manifest served:
## ``GET /manifests/<key>`` answered 200 for a payload that answered 404, and
## a client took an entry evicted by policy for a damaged one.
##
## Cases:
##   * a payload a client read, or a producer published again, outlives one
##     written after it; the negative control reads nothing and loses it;
##   * the sweep a publish runs never evicts the entry just published, even
##     when it is the least recently used one, and even when it alone is
##     larger than the soft cap;
##   * an entry whose payload was evicted answers 404 for its manifest and
##     its payload, and ``substituteInProcess`` reports it absent; so does
##     every entry naming a shared evicted payload, and an entry of several
##     payloads that lost one; publishing it again restores it;
##   * a dependent of an evicted entry stays served: its own bytes are there;
##   * what may be published over an evicted entry: its producer's same
##     content, its producer's other content only by naming the old manifest,
##     whose digest the 404 carries, and never another producer's;
##   * the producer's name for an evicted entry is refused once the entry is
##     served again, whichever publish restored it, and ``publish --replace``
##     then replaces nothing;
##   * an entry evicted between a client's two requests is absent to it;
##   * an entry left over the soft cap is swept before a publish is refused
##     for the hard cap, so it cannot block every later publish;
##   * a manifest that cannot be decoded is still served as it is, so damage
##     is not reported as an absence.
##
## Falsifiers: order the sweep by ``mtimeUnix``, or drop the use record of
## ``GET /payloads`` or of a repeated publish, and the "outlives" cases turn
## red; sweep without the published entry's digests and the "never evicts the
## entry just published" cases do; serve a manifest without asking
## ``entryEvicted`` and the absence cases do; refuse a publish for the hard
## cap before sweeping and the "oversize entry does not block" case does;
## leave the stored manifest's digest off the 404 and the "by the name the
## 404 gives" and ``publish --replace`` cases do; accept an ``evicted:`` name
## without asking ``entryEvicted``, or send the bare digest from
## ``publish --replace``, and the "restored" cases do; drop
## ``raiseIfEvicted`` and the "after its manifest was served" case does.
##
## No mocks: the real server on loopback ports (one thread per server) and
## the real publishing and substituting client, in two cases through a relay
## that forwards everything and only fixes the moment an entry is evicted or
## restored. File times are set by hand, so the order does not depend on how
## fast the host is.

import std/[exitprocs, httpclient, httpcore, os, random, strutils, tempfiles,
            times, unittest]
from std/asyncdispatch import waitFor, runForever

import ../src/repro_binary_cache_server/types
import ../src/repro_binary_cache_server/key
import ../src/repro_binary_cache_server/manifest_codec
import ../src/repro_binary_cache_server/index
import ../src/repro_binary_cache_server/server
import ../../repro_peer_cache/src/repro_peer_cache/auth as peerAuth
import ../../repro_binary_cache_client/src/repro_binary_cache_client/cache_key
import ../../repro_binary_cache_client/src/repro_binary_cache_client/cli_dispatch
import ../../repro_binary_cache_client/src/repro_binary_cache_client/compat_check
import ../../repro_binary_cache_client/src/repro_binary_cache_client/in_process
import ../../repro_binary_cache_client/src/repro_binary_cache_client/types as clientTypes
import ../../blake3/src/blake3
import repro_test_support/cache_relay
import repro_test_support/next_second

const
  EntryBytes = 64 * 1024
  SoftCap = int64(2 * EntryBytes + EntryBytes div 2)
    ## Room for two entries, never for three.

proc suiteRoot(prefix: string): string =
  ## A directory for one suite's servers, removed when the process exits:
  ## they run until then. Best effort, since Windows keeps files that are
  ## still open.
  let root = createTempDir(prefix, "")
  addExitProc(proc () =
    try: removeDir(root)
    except OSError: discard)
  root

# ---------------------------------------------------------------------------
# Servers. Each runs until the process exits.
# ---------------------------------------------------------------------------

var
  confRoot, confPins: string
  confHardCap: int64
  serverReady: Channel[int]
  serverThreads: array[24, Thread[void]]
  serverCount = 0

proc serve() {.thread.} =
  {.gcsafe.}:
    let state = openBinaryCacheServer(confRoot, softCapBytes = SoftCap,
      hardCapBytes = confHardCap, pinListPath = confPins)
    let srv = newBinaryCacheHttpServer(state)
    waitFor srv.start("127.0.0.1:0")
    serverReady.send(int(srv.listenPort))
    runForever()

type Cache = object
  root, url: string

proc startCache(root: string; pins = ""; hardCap = 0'i64): Cache =
  confRoot = root
  confHardCap = hardCap
  confPins = pins
  createThread(serverThreads[serverCount], serve)
  inc serverCount
  Cache(root: root, url: "http://127.0.0.1:" & $serverReady.recv())

proc view(c: Cache): BinaryCacheServerState =
  ## For the path helpers only: what is on the server's disk.
  BinaryCacheServerState(root: c.root)

proc status(c: Cache; path: string): HttpCode =
  let client = newHttpClient(timeout = 30_000)
  defer: client.close()
  client.get(c.url & path).code

# ---------------------------------------------------------------------------
# Entries.
# ---------------------------------------------------------------------------

type Entry = object
  key: string            ## entry-key hex
  payload: string        ## digest hex of its one payload
  casPath: string        ## where the server keeps that payload

proc identity(name: string; deps: seq[string] = @[]): CacheEntryIdentity =
  let local = detectLocalPlatform("")
  result = newCacheEntryIdentity(name, "1",
    PlatformTriple(cpu: local.cpu, os: local.os, abi: local.abi,
                   libcVariant: local.libcVariant),
    publicInterfaceToolchain("soft-cap-probe"), "r")
  result.depClosure = deps

proc stageContent(dir: string; content: int; bytes = EntryBytes) =
  ## Incompressible bytes, the same for the same ``content``.
  var r = initRand(content + 1)
  var data = newString(bytes)
  for i in 0 ..< bytes: data[i] = char(r.rand(255))
  writeFile(dir / "content.bin", data)

proc tryPublish(c: Cache; kp: PeerKeypair; name: string; content: int;
                replace = ""; deps: seq[string] = @[];
                bytes = EntryBytes): PublishInProcessResult =
  let stage = createTempDir("soft-cap-stage-", "")
  defer: removeDir(stage)
  stageContent(stage, content, bytes)
  if replace.len > 0: waitForNextSecond()
  let idy = identity(name, deps)
  publishInProcess(PublishInProcessRequest(
    entryKeyHex: deriveCacheEntryKeyHex(idy), prefixDir: stage,
    identity: idy, endpoint: c.url, keypair: kp,
    replaceManifestDigestHex: replace))

proc storedEntry(c: Cache; key: string): Entry =
  let payload = loadManifest(c.view, key).payloads[0]
  Entry(key: key, payload: payloadDigestHex(payload),
        casPath: payloadCasPathFor(c.view, payload))

proc publish(c: Cache; kp: PeerKeypair; name: string; content: int;
             deps: seq[string] = @[]; bytes = EntryBytes): Entry =
  let res = c.tryPublish(kp, name, content, deps = deps, bytes = bytes)
  doAssert res.ok, name & ": " & res.error
  c.storedEntry(deriveCacheEntryKeyHex(identity(name, deps)))

proc writtenAgo(e: Entry; seconds: int) =
  ## Dates the payload's file; negative is ahead of the clock.
  setLastModificationTime(e.casPath,
    fromUnix(getTime().toUnix - int64(seconds)))

proc substitute(c: Cache; key: string): InProcessOutcome =
  let store = createTempDir("soft-cap-client-", "")
  defer: removeDir(store)
  substituteInProcess(key, store, @[SubstituteEndpoint(baseUrl: c.url)])

template checkServed(c: Cache; e: Entry) =
  check c.status("/manifests/" & e.key) == Http200
  check c.status("/payloads/" & e.payload) == Http200

template checkAbsent(c: Cache; e: Entry) =
  check c.status("/manifests/" & e.key) == Http404
  check c.status("/payloads/" & e.payload) == Http404

proc evictFirst(c: Cache; kp: PeerKeypair; name: string;
                content: int): Entry =
  ## Publishes an entry and has the sweep evict it, by publishing two more.
  result = c.publish(kp, name, content)
  result.writtenAgo(7200)
  discard c.publish(kp, name & "-filler-1", content + 5001)
  discard c.publish(kp, name & "-filler-2", content + 5002)
  doAssert not fileExists(result.casPath), "the sweep did not evict " & name

proc envelopeDigest(c: Cache; key: string): string =
  manifestEnvelopeDigestHex(manifestRawBytes(c.view, key))

proc evictedHeader(c: Cache; key: string): string =
  ## The digest the server's answer for ``key``'s manifest names, or "".
  let client = newHttpClient(timeout = 30_000)
  defer: client.close()
  client.get(c.url & "/manifests/" & key).headers.getOrDefault(
    "X-Repro-Evicted-Manifest")

proc postMultipart(c: Cache; manifest: BinaryCacheManifest;
                   payloads: seq[seq[byte]]): HttpCode =
  ## A publish of several payloads, which the client never sends.
  const Boundary = "----RBC-soft-cap-probe"
  var body = ""
  proc part(name: string; bytes: seq[byte]) =
    body.add("--" & Boundary & "\r\nContent-Disposition: form-data; name=\"" &
      name & "\"\r\n\r\n")
    for b in bytes: body.add(char(b))
    body.add("\r\n")
  part("manifest", encodeManifest(manifest))
  for p in payloads: part("payload", p)
  body.add("--" & Boundary & "--\r\n")
  let client = newHttpClient(timeout = 30_000, headers = newHttpHeaders(
    {"Content-Type": "multipart/form-data; boundary=" & Boundary}))
  defer: client.close()
  client.request(c.url & "/publish", HttpPost, body).code

suite "the soft-cap sweep evicts the least recently used":
  let root = suiteRoot("soft-cap-lru-")
  serverReady.open()
  let kp = peerAuth.generateKeypair()

  test "negative control: unread, the payload written first is evicted":
    let c = startCache(root / "unread")
    let first = c.publish(kp, "first", 1)
    let second = c.publish(kp, "second", 2)
    first.writtenAgo(7200)
    second.writtenAgo(3600)
    let third = c.publish(kp, "third", 3)
    check not fileExists(first.casPath)
    c.checkServed(second)
    c.checkServed(third)

  test "a payload a client reads outlives one written after it":
    let c = startCache(root / "read")
    let first = c.publish(kp, "first", 1)
    let second = c.publish(kp, "second", 2)
    first.writtenAgo(7200)
    second.writtenAgo(3600)
    check c.substitute(first.key).ok
    let third = c.publish(kp, "third", 3)
    c.checkServed(first)
    c.checkServed(third)
    check not fileExists(second.casPath)

  test "a payload published again outlives one written after it":
    let c = startCache(root / "republished")
    let first = c.publish(kp, "first", 1)
    let second = c.publish(kp, "second", 2)
    first.writtenAgo(7200)
    second.writtenAgo(3600)
    let again = c.tryPublish(kp, "first", 1)
    check again.ok
    check again.outcome == "unchanged"
    let third = c.publish(kp, "third", 3)
    c.checkServed(first)
    c.checkServed(third)
    check not fileExists(second.casPath)

  test "a repeated publish never evicts the entry it published":
    # The unreadable pin list holds the sweep back while the cache fills, so
    # the repeated publish is the request that sweeps. Every file is dated
    # ahead of the clock: the repeated publish then has no older use to
    # replace, and its payload stays the least recently used one.
    let pins = root / "late-pins.txt"
    let c = startCache(root / "self-evict", pins)
    let first = c.publish(kp, "first", 1)
    let second = c.publish(kp, "second", 2)
    let third = c.publish(kp, "third", 3)
    for e in [first, second, third]:
      check fileExists(e.casPath)     # anti-vacuity: no sweep yet
    first.writtenAgo(-1000)
    second.writtenAgo(-2000)
    third.writtenAgo(-3000)
    writeFile(pins, "# nothing is pinned\n")
    let again = c.tryPublish(kp, "first", 1)
    check again.ok
    check again.outcome == "unchanged"
    c.checkServed(first)
    check not fileExists(second.casPath)   # anti-vacuity: it did sweep
    c.checkServed(third)

  test "an entry larger than the soft cap is served until the next publish":
    let c = startCache(root / "oversize")
    let small = c.publish(kp, "small", 1)
    small.writtenAgo(3600)
    let big = c.publish(kp, "big", 2, bytes = 3 * EntryBytes)
    check getFileSize(big.casPath) > SoftCap
    check not fileExists(small.casPath)
    c.checkServed(big)
    big.writtenAgo(3600)
    let next = c.publish(kp, "next", 3)
    c.checkServed(next)
    c.checkAbsent(big)

  test "an oversize entry does not block later publishes at the hard cap":
    let c = startCache(root / "close-caps", hardCap = int64(4 * EntryBytes))
    let big = c.publish(kp, "big", 1, bytes = 3 * EntryBytes)
    big.writtenAgo(3600)
    # Over the hard cap together, under it once the sweep has run.
    let next = c.tryPublish(kp, "next", 2, bytes = 2 * EntryBytes)
    checkpoint next.error
    check next.ok
    c.checkAbsent(big)
    # The hard cap still refuses what no sweep makes room for.
    check c.tryPublish(kp, "huge", 3, bytes = 5 * EntryBytes).statusCode == 507

  test "an evicted entry is absent, not unreadable":
    let c = startCache(root / "absent")
    let gone = c.evictFirst(kp, "gone", 1)
    c.checkAbsent(gone)
    let res = c.substitute(gone.key)
    checkpoint res.reason
    check not res.ok
    check res.rootAbsent
    # The manifest stays on the server's disk: it is what says who may
    # publish the entry again.
    check fileExists(manifestPathFor(c.view, gone.key))
    # Published again by its producer, it is back.
    let again = c.tryPublish(kp, "gone", 1)
    check again.outcome == "unchanged"
    c.checkServed(gone)
    check c.substitute(gone.key).ok

  test "an entry evicted after its manifest was served is absent":
    # The sweep of another host's publish runs between the two requests of a
    # substitution.
    let c = startCache(root / "window")
    let e = c.publish(kp, "window", 1)
    let relay = startCacheRelay(c.url, rmAfterFirstManifest,
      @[(source: e.casPath, dest: root / "window-evicted")])
    let res = Cache(root: c.root, url: relay.url).substitute(e.key)
    checkpoint res.reason
    check relay.fired                     # anti-vacuity: it was served first
    check not res.ok
    check res.rootAbsent

  test "every entry naming an evicted payload is absent":
    let c = startCache(root / "shared")
    let one = c.publish(kp, "one", 1)
    let two = c.publish(kp, "two", 1)
    check one.key != two.key
    check one.payload == two.payload     # anti-vacuity: one shared blob
    c.checkServed(one)
    c.checkServed(two)
    one.writtenAgo(7200)
    # The reads above may have been recorded; a filler dated ahead of them
    # leaves the shared payload the least recently used one.
    c.publish(kp, "filler-1", 2).writtenAgo(-2000)
    discard c.publish(kp, "filler-2", 3)
    check not fileExists(one.casPath)
    c.checkAbsent(one)
    c.checkAbsent(two)
    check c.tryPublish(kp, "two", 1).ok
    c.checkServed(one)
    c.checkServed(two)

  test "an entry that lost one of its payloads is absent":
    let c = startCache(root / "partial")
    var payloads: seq[seq[byte]]
    var m = BinaryCacheManifest(formatVersion: BinaryCacheFormatVersion,
      entryKey: CacheEntryKey(packageName: "two-payloads",
        packageVersion: "1", providerRevision: "r"),
      relocationPolicy: rpOptional, createdAtUnix: 1)
    for n in 0 .. 1:
      var r = initRand(700 + n)
      var bytes = newSeq[byte](EntryBytes)
      for i in 0 ..< bytes.len: bytes[i] = byte(r.rand(255))
      var digest: Blake3Hash
      for i, b in blake3.digest(bytes): digest[i] = b
      m.payloads.add(PayloadObject(kind: pkPrefixArchive, compression: ckNone,
        declaredSize: uint64(bytes.len), uncompressedSize: uint64(bytes.len),
        digest: digest, name: "part-" & $n))
      m.realizedPrefixDigest = digest
      payloads.add(bytes)
    signManifest(kp, m)
    check c.postMultipart(m, payloads) == Http200
    let key = cacheEntryKeyHex(m.entryKey)
    check c.status("/manifests/" & key) == Http200
    setLastModificationTime(payloadCasPathFor(c.view, m.payloads[0]),
      fromUnix(getTime().toUnix - 7200))
    discard c.publish(kp, "filler", 1)
    check c.status("/payloads/" & payloadDigestHex(m.payloads[0])) == Http404
    check c.status("/payloads/" & payloadDigestHex(m.payloads[1])) == Http200
    check c.status("/manifests/" & key) == Http404

  test "a dependent of an evicted entry stays served":
    let c = startCache(root / "dependent")
    let dep = c.publish(kp, "dep", 1)
    dep.writtenAgo(7200)
    let top = c.publish(kp, "top", 2, deps = @[dep.key])
    check c.substitute(top.key).ok
    dep.writtenAgo(7200)
    # The substitution above read both; a payload dated ahead of that use
    # is the more recently used one.
    top.writtenAgo(-2000)
    discard c.publish(kp, "filler", 3)
    c.checkAbsent(dep)
    c.checkServed(top)
    # Its closure is broken, which is not an absence of the entry asked for.
    let res = c.substitute(top.key)
    check not res.ok
    check not res.rootAbsent

  test "a manifest that cannot be decoded is served as it is":
    let c = startCache(root / "damaged")
    let e = c.publish(kp, "damaged", 1)
    writeFile(manifestPathFor(c.view, e.key), "not a manifest")
    let client = newHttpClient(timeout = 30_000)
    defer: client.close()
    let resp = client.get(c.url & "/manifests/" & e.key)
    check resp.code == Http200
    check resp.body == "not a manifest"
    check not c.substitute(e.key).rootAbsent

suite "what may be published over an evicted entry":
  let root = suiteRoot("soft-cap-republish-")
  let kp = peerAuth.generateKeypair()
  let other = peerAuth.generateKeypair()

  test "another producer is refused, whatever it publishes":
    let c = startCache(root / "other-producer")
    let gone = c.evictFirst(kp, "taken", 1)
    let before = readFile(manifestPathFor(c.view, gone.key))
    for content in [1, 2]:
      let res = c.tryPublish(other, "taken", content)
      check not res.ok
      check res.statusCode == 409
      let named = c.tryPublish(other, "taken", content,
        replace = c.envelopeDigest(gone.key))
      check named.statusCode == 409
    check readFile(manifestPathFor(c.view, gone.key)) == before
    c.checkAbsent(gone)

  test "its producer replaces it only by the name the 404 gives":
    let c = startCache(root / "same-producer")
    let gone = c.evictFirst(kp, "moved", 1)
    let before = readFile(manifestPathFor(c.view, gone.key))
    # A host that still holds older content publishes without a name: it is
    # refused, as over an entry that is served.
    check c.tryPublish(kp, "moved", 2).statusCode == 409
    check readFile(manifestPathFor(c.view, gone.key)) == before
    let named = c.evictedHeader(gone.key)
    check named == c.envelopeDigest(gone.key)
    let res = c.tryPublish(kp, "moved", 2, replace = "evicted:" & named)
    checkpoint res.error
    check res.ok
    check res.outcome == "replaced"
    let now = c.storedEntry(gone.key)
    check now.payload != gone.payload
    c.checkServed(now)
    check fileExists(replacedManifestPathFor(c.view, gone.key, named))
    # Only an evicted entry is named this way: not one that is served, and
    # not a key nothing was published under.
    check c.evictedHeader(gone.key) == ""
    let never = deriveCacheEntryKeyHex(identity("never-published"))
    check c.status("/manifests/" & never) == Http404
    check c.evictedHeader(never) == ""

  test "a manifest named to be replaced must still be the one there":
    let c = startCache(root / "named")
    let gone = c.evictFirst(kp, "named", 1)
    check c.tryPublish(kp, "named", 2,
      replace = repeat('0', 64)).statusCode == 409
    c.checkAbsent(gone)
    let res = c.tryPublish(kp, "named", 2,
      replace = c.envelopeDigest(gone.key))
    check res.ok
    check res.outcome == "replaced"
    c.checkServed(c.storedEntry(gone.key))

  test "a name for an evicted entry is refused once it is served again":
    # Two hosts share a producer key. One learns the digest from the 404; the
    # other restores the entry and is told the cache holds it. The first must
    # not replace it: it never saw what it would replace.
    let c = startCache(root / "restored")
    let gone = c.evictFirst(kp, "restored", 1)
    let named = c.evictedHeader(gone.key)
    check named.len == 64
    check c.tryPublish(kp, "restored", 1).outcome == "unchanged"
    let res = c.tryPublish(kp, "restored", 2, replace = "evicted:" & named)
    check res.statusCode == 409
    c.checkServed(gone)
    # The same digest names the entry as served: a deliberate replacement.
    check c.tryPublish(kp, "restored", 2, replace = named).outcome ==
      "replaced"

  test "an entry another entry's publish restored is not replaced either":
    let c = startCache(root / "restored-shared")
    let gone = c.evictFirst(kp, "mine", 1)
    let named = c.evictedHeader(gone.key)
    check named.len == 64
    # Same bytes under another key: the shared payload is back.
    check c.publish(kp, "twin", 1).payload == gone.payload
    c.checkServed(gone)
    check c.tryPublish(kp, "mine", 2,
      replace = "evicted:" & named).statusCode == 409
    c.checkServed(gone)

  proc publishReplace(url, certPath, keyPath: string; gone: Entry;
                      name: string; content: int): int =
    ## ``repro cache publish --replace`` against the cache at ``url``.
    putEnv("REPRO_BINARY_CACHE_URL", url)
    putEnv("REPRO_BINARY_CACHE_CERT_PATH", certPath)
    putEnv("REPRO_BINARY_CACHE_KEY_PATH", keyPath)
    defer:
      delEnv("REPRO_BINARY_CACHE_URL")
      delEnv("REPRO_BINARY_CACHE_CERT_PATH")
      delEnv("REPRO_BINARY_CACHE_KEY_PATH")
    let stage = createTempDir("soft-cap-cli-", "")
    defer: removeDir(stage)
    stageContent(stage, content)
    waitForNextSecond()
    let idy = identity(name)
    cachePublish(gone.key, stage, CacheIdentityValues(
      packageName: idy.packageName, packageVersion: idy.packageVersion,
      platformCpu: idy.platform.cpu, platformOs: idy.platform.os,
      platformAbi: idy.platform.abi, platformLibc: idy.platform.libcVariant,
      toolchainName: idy.toolchain.name,
      providerRevision: idy.providerRevision), replace = true)

  test "publish --replace replaces an evicted entry":
    let c = startCache(root / "cli")
    let certPath = root / "producer.cert"
    let keyPath = root / "producer.key"
    let mine = peerAuth.loadOrGenerateKeypair(certPath, keyPath)
    let gone = c.evictFirst(mine, "cli", 1)
    check publishReplace(c.url, certPath, keyPath, gone, "cli", 2) == 0
    let now = c.storedEntry(gone.key)
    check now.payload != gone.payload
    c.checkServed(now)

  test "publish --replace refuses an entry restored since it was read":
    let c = startCache(root / "cli-restored")
    let certPath = root / "second.cert"
    let keyPath = root / "second.key"
    let mine = peerAuth.loadOrGenerateKeypair(certPath, keyPath)
    let e = c.publish(mine, "cli-restored", 1)
    let kept = root / "cli-restored-payload"
    moveFile(e.casPath, kept)              # evicted
    let relay = startCacheRelay(c.url, rmBeforeFirstReplacement,
      @[(source: kept, dest: e.casPath)])
    check publishReplace(relay.url, certPath, keyPath, e, "cli-restored",
                         2) == 1
    check relay.fired
    c.checkServed(e)
    check c.storedEntry(e.key).payload == e.payload
