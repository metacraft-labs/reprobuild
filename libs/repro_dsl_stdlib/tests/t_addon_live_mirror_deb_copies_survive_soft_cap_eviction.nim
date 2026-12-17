## ``addon_live_mirror_deb_copies_survive_soft_cap_eviction`` (ReproOS
## Add-On Mode §8.3 item 1, "A lock against a live mirror is kept obtainable
## by the fleet": "A copy is kept while any committed lock ... names it";
## milestone A18).
##
## A lock against a local test archive with no snapshot service is
## committed. Its pin-list lines come from ``repro-harvest-apt
## --print-pin-keys`` (the CLI's own code, reached with ``{.all.}``) and are
## the pin list of a real ``repro-binary-cache`` server in this process, on
## a loopback port, whose soft cap is tight. The same workload runs against
## each server: an unpinned filler entry, then the lock's ``.deb`` copies
## (``publishAptDebCopies``), whose payloads are then made the oldest blobs
## but the filler's, then three newer unpinned fillers. Each filler is
## larger than half the soft cap, so each publish after the first sweeps.
##
## Pinned by entry key, the sweep evicts unpinned fillers and keeps every
## copy, though the copies are the oldest blobs left; after the archive
## drops every ``.deb``, a fresh store realises the closure from the cache,
## and ``--verify-lock-copies`` exits 0. The pin source may be a directory
## of pin lists, and a payload digest still pins its blob directly.
##
## Negative control: the same workload against a server whose pin list
## names nothing evicts the copies; realisation then fails with the
## archive's 404 naming a dropped SHA-256, and ``--verify-lock-copies``
## exits 3 naming every missing SHA-256. A pin list that cannot be read
## stops the sweep instead of evicting without it.
##
## Falsifying mutations (``-d:reproAddonMutation``, in
## ``repro_binary_cache_server/server``): ``bcache-pins-unresolved`` hands
## the sweep the entry keys as read, as the server did before, and
## ``bcache-skips-soft-cap`` never sweeps; each turns "pinned by entry key"
## red.
##
## *Mocking.* The archive is a directory served by a fetcher that answers
## ``EAptDebUnserved`` (the archive's 404) for a missing file, as
## ``httpDebFetcher`` does; the binary cache is the real server and client.

import std/[algorithm, asyncdispatch, options, os, random, sets, strutils, tables,
            tempfiles, times, unittest]

import repro_binary_cache_client/cache_key
import repro_binary_cache_client/in_process
import repro_binary_cache_client/types
import repro_dsl_stdlib/packages/apt_closure
import repro_dsl_stdlib/packages/apt_deb_copy
from repro_dsl_stdlib/packages/apt_jammy import sha256OfFile
import repro_local_store
import repro_peer_cache/auth as peerAuth

import ../../repro_binary_cache_server/src/repro_binary_cache_server/index
import ../../repro_binary_cache_server/src/repro_binary_cache_server/server

import repro_harvest_apt {.all.}

import ./apt_deb_fixture_builder

const
  FillerBytes = 64 * 1024
  SoftCap = int64(FillerBytes + FillerBytes div 2)
    ## Room for the copies and one filler, never two fillers.

var
  confRoot, confPins: string
  serverReady: Channel[int]
  serverThreads: array[5, Thread[void]]
  serverCount = 0

proc serve() {.thread.} =
  {.gcsafe.}:
    let state = openBinaryCacheServer(confRoot, softCapBytes = SoftCap,
                                      hardCapBytes = 0,
                                      pinListPath = confPins)
    let srv = newBinaryCacheHttpServer(state)
    waitFor srv.start("127.0.0.1:0")
    serverReady.send(int(srv.listenPort))
    runForever()

proc startCache(root, pins: string): string =
  ## A server on ``root`` with the tight soft cap, its pin list at
  ## ``pins``.
  confRoot = root
  confPins = pins
  createThread(serverThreads[serverCount], serve)
  inc serverCount
  "http://127.0.0.1:" & $serverReady.recv()

type Archive = object
  root: string
  lock: AptClosureLock
  paths: Table[string, string]   ## url -> file in the archive

proc buildArchive(root: string): Archive =
  ## Two members, as a live mirror serves them; the lock names both.
  result.root = root
  result.lock = AptClosureLock(
    archive: "http://archive.invalid/raspbian", suite: "trixie",
    components: @["main"], architecture: "armhf", snapshot: "",
    inReleaseSha256: "c".repeat(64),
    indexes: @[AptIndexDigest(path: "main/binary-armhf/Packages.xz",
                              sha256: "d".repeat(64))],
    roots: @["fx-svc"])
  for (name, file, content) in [("fx-lib", "usr/lib/fx/libfx.txt", "lib\n"),
                                ("fx-svc", "usr/share/fx/svc.txt", "svc\n")]:
    let rel = "pool/main/" & name & "_1.0_armhf.deb"
    let path = root / rel
    createDir(parentDir(path))
    writeFile(path, debArchiveBytes(file, content, ddcPlain))
    result.lock.debs.add(AptLockedDeb(name: name, version: "1.0",
      architecture: "armhf", filename: rel, size: getFileSize(path),
      sha256: sha256OfFile(path)))
    result.paths[result.lock.archive & "/" & rel] = path

proc fetcher(a: Archive): AptDebFetcher =
  ## The archive: a file it no longer holds is its 404.
  let paths = a.paths
  result = proc (url, dest: string; expectedSize: int64) =
    if url notin paths or not fileExists(paths[url]):
      raise newException(EAptDebUnserved, "HTTP 404 for " & url)
    copyFile(paths[url], dest)

proc realise(a: Archive; store: string; fetch: AptDebFetcher): string =
  realiseAptClosure(a.lock, store / "store", store / "cache", fetch,
                    hostMachine = "armv7l")

type Workload = object
  ## One server's run of the workload: where each blob lives on its disk.
  url, root: string
  published: seq[AptDebCopyReport]
  oldFiller: string            ## CAS path of the filler older than the copies
  newFillers: seq[string]      ## CAS paths of the three newer fillers
  copies: seq[string]          ## CAS paths of the ``.deb`` copies' payloads
  copyDigests: seq[string]

proc payloadPaths(root, key: string): seq[string] =
  ## The CAS paths of the payloads entry ``key``'s manifest on the server
  ## at ``root`` names, read from its disk.
  let view = BinaryCacheServerState(root: root)
  for p in loadManifest(view, key).payloads:
    result.add(payloadCasPathFor(view, p))

proc publishFiller(url, root: string; keypair: peerAuth.PeerKeypair;
                   n: int): string =
  ## An unpinned entry of one incompressible ``FillerBytes`` file; the CAS
  ## path of its payload.
  let stage = createTempDir("a18-filler-", "")
  defer: removeDir(stage)
  var r = initRand(n + 1)
  var bytes = newString(FillerBytes)
  for i in 0 ..< bytes.len: bytes[i] = char(r.rand(255))
  writeFile(stage / "filler.bin", bytes)
  let idy = newCacheEntryIdentity("a18-filler-" & $n, "1",
    publicInterfaceTriple(), publicInterfaceToolchain("a18-filler"), $n)
  let key = deriveCacheEntryKeyHex(idy)
  let res = publishInProcess(PublishInProcessRequest(entryKeyHex: key,
    prefixDir: stage, identity: idy, endpoint: url, keypair: keypair))
  doAssert res.ok, "filler " & $n & ": " & res.error
  payloadPaths(root, key)[0]

proc ageTo(path: string; secondsAgo: int) =
  setLastModificationTime(path, fromUnix(getTime().toUnix - secondsAgo))

proc runWorkload(root, pins: string; a: Archive;
                 keypair: peerAuth.PeerKeypair): Workload =
  result.root = root
  result.url = startCache(root, pins)
  result.oldFiller = publishFiller(result.url, root, keypair, 0)
  result.published = publishAptDebCopies(a.lock, result.url, keypair,
                                         a.fetcher)
  for d in a.lock.debs:
    for p in payloadPaths(root, aptDebCopyEntryKeyHex(d)):
      result.copies.add(p)
      result.copyDigests.add(extractFilename(p))
  ageTo(result.oldFiller, 7200)
  for p in result.copies: ageTo(p, 3600)
  for n in 1 .. 3:
    result.newFillers.add(publishFiller(result.url, root, keypair, n))

proc footprint(w: Workload): int64 =
  for f in walkDirRec(w.root / "store" / "cas" / "blake3"):
    result += getFileSize(f)

proc copiesKept(w: Workload): int =
  for p in w.copies:
    if fileExists(p): inc result

proc fillersKept(w: Workload): int =
  for p in w.newFillers & @[w.oldFiller]:
    if fileExists(p): inc result

proc verify(w: Workload; lockPath: string): VerifyLockCopiesResult =
  ## ``repro-harvest-apt --verify-lock-copies <lockPath>`` against ``w``'s
  ## server, as the CLI runs it.
  putEnv("REPRO_BINARY_CACHE_URL", w.url)
  verifyLockCopies(parseArgs(@["--verify-lock-copies", lockPath]))

suite "a committed lock's .deb copies survive the cache's soft-cap sweep":
  let root = createTempDir("a18-deb-retain-", "")
  serverReady.open()
  # The CLI reads the cache list from caches.conf; an empty one leaves only
  # REPRO_BINARY_CACHE_URL, which each case points at its server.
  writeFile(root / "caches.conf", "")
  putEnv("REPRO_CACHES_CONFIG", root / "caches.conf")
  delEnv("REPRO_CACHE_DISABLE")
  let keypair = peerAuth.generateKeypair()
  let a = buildArchive(root / "archive")
  let lockPath = root / "fx.lock"
  writeFile(lockPath, renderAptClosureLock(a.lock))

  # The committed lock's pin lines, as ``--print-pin-keys`` prints them.
  let pinText = renderPinKeys(parseArgs(@["--print-pin-keys", lockPath,
                                          "--print-pin-keys", lockPath]))
  writeFile(root / "pins-by-key.txt", pinText)
  writeFile(root / "pins-none.txt", "# no committed lock names a copy\n")
  createDir(root / "pins-dir")
  writeFile(root / "pins-dir" / "fx.pins", pinText)
  writeFile(root / "pins-dir" / ".fx.pins-partial.tmp", "")

  let pinned = runWorkload(root / "pinned", root / "pins-by-key.txt", a,
                           keypair)
  let unpinned = runWorkload(root / "unpinned", root / "pins-none.txt", a,
                             keypair)
  let byDir = runWorkload(root / "by-dir", root / "pins-dir", a, keypair)
  let noList = runWorkload(root / "no-list", root / "absent-pins.txt", a,
                           keypair)
  # Pinned by payload digest, the form the pin list took before entry keys
  # were resolved: the digests are the same on every server.
  writeFile(root / "pins-by-digest.txt",
            pinned.copyDigests.join("\n") & "\n")
  let byDigest = runWorkload(root / "by-digest", root / "pins-by-digest.txt",
                             a, keypair)

  # The archive then drops every .deb the lock names.
  for path in a.paths.values: removeFile(path)

  test "--print-pin-keys prints one entry-key line per copy, sorted":
    var want: seq[string]
    for d in a.lock.debs: want.add(aptDebCopyEntryKeyHex(d))
    let lines = pinText.strip().splitLines()
    check lines.len == a.lock.debs.len   # the repeated lock adds none
    var keys: seq[string]
    for line in lines: keys.add(line.split(' ', 1)[0])
    check keys == sorted(want)
    check parsePinList(pinText) == toHashSet(want)
    for d in a.lock.debs:
      check (aptDebCopyEntryKeyHex(d) & "  # " & d.name & " " & d.version &
             " " & d.architecture) in lines

  test "the workload is the one the cases need":
    # Anti-vacuity: the copies were published, fit beside one filler, and
    # every filler is large enough that two never fit.
    for w in [pinned, unpinned, byDir, noList, byDigest]:
      for r in w.published:
        checkpoint r.name & ": " & r.detail
        check r.status == adcPublished
      check w.copies.len == a.lock.debs.len
    var copyBytes: int64 = 0
    for p in byDigest.copies: copyBytes += getFileSize(p)
    check copyBytes > 0 and copyBytes < SoftCap - FillerBytes
    check getFileSize(noList.oldFiller) >= FillerBytes

  test "pinned by entry key, the sweep evicts fillers and keeps every copy":
    # The sweep ran: the oldest filler and others are gone, and the cache
    # is back under its soft cap.
    check not fileExists(pinned.oldFiller)
    check pinned.fillersKept < 4
    check pinned.footprint <= SoftCap
    # Every copy is kept, though the copies are the oldest blobs left.
    check pinned.copiesKept == pinned.copies.len
    var newest = 0'i64
    for p in pinned.copies:
      newest = max(newest, getLastModificationTime(p).toUnix)
    for p in pinned.newFillers:
      if fileExists(p):
        check getLastModificationTime(p).toUnix > newest

  test "a fresh store realises the closure from the pinned copies":
    let p = a.realise(root / "fresh-pinned", fleetCopyFirst(a.lock,
      @[SubstituteEndpoint(baseUrl: pinned.url)], a.fetcher))
    check readFile(p / "usr/lib/fx/libfx.txt") == "lib\n"
    check readFile(p / "usr/share/fx/svc.txt") == "svc\n"

  test "--verify-lock-copies passes when every copy is obtainable":
    let r = pinned.verify(lockPath)
    checkpoint r.summary
    check r.exitCode == 0
    check r.missing.len == 0
    check ("2 of 2 .deb copies obtainable from " & pinned.url) in r.summary

  test "a directory of pin lists pins as one file does":
    check not fileExists(byDir.oldFiller)
    check byDir.copiesKept == byDir.copies.len

  test "a payload digest still pins its blob directly":
    check not fileExists(byDigest.oldFiller)
    check byDigest.copiesKept == byDigest.copies.len

  test "negative control: unpinned, the same workload evicts the copies":
    check not fileExists(unpinned.oldFiller)
    check unpinned.copiesKept < unpinned.copies.len
    let dropped = block:
      var s = initHashSet[string]()
      for d in a.lock.debs:
        if not fileExists(payloadPaths(unpinned.root,
                                       aptDebCopyEntryKeyHex(d))[0]):
          s.incl(d.sha256)
      s
    check dropped.len > 0
    try:
      discard a.realise(root / "fresh-unpinned", fleetCopyFirst(a.lock,
        @[SubstituteEndpoint(baseUrl: unpinned.url)], a.fetcher))
      check false
    except EAptDebUnserved as e:
      checkpoint e.msg
      check "404" in e.msg
      var named = false
      for sha in dropped:
        if sha in e.msg: named = true
      check named

  test "--verify-lock-copies fails naming every missing SHA-256":
    let r = unpinned.verify(lockPath)
    checkpoint r.summary
    check r.exitCode == 3
    for d in a.lock.debs:
      let gone = not fileExists(payloadPaths(unpinned.root,
                                             aptDebCopyEntryKeyHex(d))[0])
      var named = false
      for line in r.missing:
        if line.startsWith("missing " & d.sha256 & " " & d.name): named = true
      check named == gone
    check r.missing.len == unpinned.copies.len - unpinned.copiesKept

  test "a pin list that cannot be read stops the sweep":
    check fileExists(noList.oldFiller)
    check noList.fillersKept == 4
    check noList.copiesKept == noList.copies.len
    check noList.footprint > SoftCap

  test "--pin-list adds a lock's keys and keeps every line already there":
    let path = root / "merge" / "pinned-entries.txt"
    createDir(parentDir(path))
    let other = "f".repeat(64)
    writeFile(path, "# operator's own pins\n" & other & "  # kept\n" &
      aptDebCopyEntryKeyHex(a.lock.debs[0]))   # no trailing newline
    check mergeAptDebCopyPins(path, [a.lock]) == 1
    let text = readFile(path)
    check text.startsWith("# operator's own pins\n" & other & "  # kept\n")
    var want = toHashSet([other])
    for d in a.lock.debs: want.incl(aptDebCopyEntryKeyHex(d))
    check parsePinList(text) == want
    # Merging again adds nothing and leaves the bytes as they are.
    check mergeAptDebCopyPins(path, [a.lock]) == 0
    check readFile(path) == text
    for kind, f in walkDir(parentDir(path)):
      check extractFilename(f) in ["pinned-entries.txt",
                                   "pinned-entries.txt.lock"]
