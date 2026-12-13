## ``addon_live_mirror_closure_realises_after_the_archive_drops_a_deb``
## (ReproOS Add-On Mode §8.3 item 1, "A lock against a live mirror is kept
## obtainable by the fleet"; milestone A18).
##
## A lock against a local test archive with no snapshot service is
## committed: every ``.deb`` it names is copied into a binary cache
## (``publishAptDebCopies``, a real ``repro-binary-cache`` server in this
## process, on a loopback port). The archive then deletes one locked
## ``.deb``. A fresh store realises the closure through ``fleetCopyFirst``:
## the dropped member comes from the cache copy, byte-identical to the lock.
##
## Positive control: the same lock against the full archive realises with
## no cache at all. Negative control: with the cache copy removed,
## realisation fails with the archive's ``404`` (``EAptDebUnserved``) and
## the error names the missing SHA-256. Integrity: a copy of the wrong size
## is refused, and so is a copy of the right size whose bytes are not the
## lock's (the cache holds a forged copy under the lock's own key, so the
## SHA-256 comparison is what refuses it). A scratch path a local user could
## predict and plant is never used: a link planted at ``<dest>.copy-extract``
## leaves its target's contents in place.
##
## Falsifying mutations (``-d:reproAddonMutation``):
## ``deb-copy-skips-lock-check`` and ``deb-copy-skips-hash-check`` turn the
## integrity case red; ``deb-copy-predictable-scratch`` turns the planted-link
## case red.
##
## *Mocking.* The archive is a directory served by a fetcher that answers
## ``EAptDebUnserved`` (the archive's 404) for a missing file, as
## ``httpDebFetcher`` does; the binary cache is the real server and client.

import std/[asyncdispatch, options, os, strutils, tables, tempfiles, unittest]

import repro_binary_cache_client/cache_key
import repro_binary_cache_client/in_process
import repro_binary_cache_client/types
import repro_dsl_stdlib/packages/apt_closure
import repro_dsl_stdlib/packages/apt_deb_copy
from repro_dsl_stdlib/packages/apt_jammy import sha256OfFile, sha256OfString
import repro_peer_cache/auth as peerAuth

import ../../repro_binary_cache_server/src/repro_binary_cache_server/index
import ../../repro_binary_cache_server/src/repro_binary_cache_server/server

import ./apt_deb_fixture_builder

var
  serverPort: int
  serverRoot: string
  serverThread: Thread[void]
  serverReady: Channel[int]

proc serve() {.thread.} =
  {.gcsafe.}:
    let srv = newBinaryCacheHttpServer(openBinaryCacheServer(serverRoot))
    waitFor srv.start("127.0.0.1:0")
    serverReady.send(int(srv.listenPort))
    runForever()

proc startCache(root: string): string =
  serverRoot = root
  serverReady.open()
  createThread(serverThread, serve)
  serverPort = serverReady.recv()
  "http://127.0.0.1:" & $serverPort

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

suite "a live-mirror closure stays obtainable from the fleet's cache":
  let root = createTempDir("a18-deb-copy-", "")
  let cacheUrl = startCache(root / "cache-server")
  let endpoints = @[SubstituteEndpoint(baseUrl: cacheUrl)]
  let keypair = peerAuth.generateKeypair()
  let a = buildArchive(root / "archive")
  let dropped = a.lock.debs[0]   # fx-lib
  let droppedUrl = debUrl(a.lock, dropped)

  test "positive control: the lock against the full archive realises":
    let p = a.realise(root / "control", a.fetcher)
    check fileExists(p / "usr/lib/fx/libfx.txt")
    check fileExists(p / "usr/share/fx/svc.txt")

  test "committing the lock copies every .deb into the cache":
    let reps = publishAptDebCopies(a.lock, cacheUrl, keypair, a.fetcher)
    check reps.len == 2
    for r in reps:
      checkpoint r.name & ": " & r.detail
      check r.status == adcPublished
    # Committing it again downloads nothing: the copies are there.
    let again = publishAptDebCopies(a.lock, cacheUrl, keypair, a.fetcher)
    for r in again: check r.status == adcPresent

  test "the archive drops a .deb; a fresh store realises from the copy":
    removeFile(a.paths[droppedUrl])
    let notes = new seq[string]
    let p = a.realise(root / "fresh",
                      fleetCopyFirst(a.lock, endpoints, a.fetcher, notes))
    check readFile(p / "usr/lib/fx/libfx.txt") == "lib\n"
    check readFile(p / "usr/share/fx/svc.txt") == "svc\n"
    # The copy is byte-identical to the lock.
    let copy = root / "copy.deb"
    check fetchAptDebCopy(endpoints[0], dropped, copy).isNone
    check getFileSize(copy) == dropped.size
    check sha256OfFile(copy) == dropped.sha256

  test "negative control: without the copy, the archive's 404 names the hash":
    # The cache server's manifest for the dropped member is removed.
    let key = aptDebCopyEntryKeyHex(dropped)
    var removed = 0
    for f in walkDirRec(root / "cache-server"):
      if key in extractFilename(f):
        removeFile(f)
        inc removed
    check removed > 0
    let fresh = root / "fresh-no-copy"
    try:
      discard a.realise(fresh, fleetCopyFirst(a.lock, endpoints, a.fetcher))
      check false
    except EAptDebUnserved as e:
      check "404" in e.msg
      check dropped.sha256 in e.msg
    except CatchableError as e:
      checkpoint e.msg
      check "404" in e.msg and dropped.sha256 in e.msg

  test "a copy of another size than the lock's is refused":
    let svc = a.lock.debs[1]
    var short = svc
    short.size = svc.size - 1
    let miss = fetchAptDebCopy(endpoints[0], short, root / "short.deb")
    check miss.isSome
    check not fileExists(root / "short.deb")

  test "a copy of the lock's size whose bytes are not the lock's is refused":
    # A forged copy under the lock's own key: the same length as the real
    # .deb, other bytes. Only the SHA-256 comparison can refuse it.
    let real = a.lock.debs[1]
    let realBytes = readFile(a.paths[debUrl(a.lock, real)])
    var forgedBytes = realBytes
    forgedBytes[^2] = (if forgedBytes[^2] == 'x': 'y' else: 'x')
    check forgedBytes.len == realBytes.len and forgedBytes != realBytes
    var forged = real
    forged.name = "fx-forged"
    forged.sha256 = sha256OfString(forgedBytes & "-not-these-bytes")
    # Published under the forged lock line's key, with bytes that do not
    # hash to it.
    let stage = createTempDir("a18-forged-", "")
    defer: removeDir(stage)
    writeFile(stage / (forged.sha256 & ".deb"), forgedBytes)
    let idy = aptDebCopyIdentity(forged)
    let pub = publishInProcess(PublishInProcessRequest(
      entryKeyHex: deriveCacheEntryKeyHex(idy), prefixDir: stage,
      identity: idy, endpoint: cacheUrl, keypair: keypair))
    check pub.ok
    let dest = root / "forged.deb"
    let miss = fetchAptDebCopy(endpoints[0], forged, dest)
    check miss.isSome
    if miss.isSome:
      checkpoint miss.get
      check "does not match the lock's sha256" in miss.get
    check not fileExists(dest)

  test "a link planted at a predictable scratch path is never followed":
    # Another local user can compute ``<dest>.copy-extract`` from the
    # public SHA-256 and plant a link to a directory of theirs there.
    let svc = a.lock.debs[1]
    let destDir = createTempDir("a18-plant-", "")
    defer: removeDir(destDir)
    let victim = createTempDir("a18-victim-", "")
    defer: removeDir(victim)
    writeFile(victim / "keep", "keep\n")
    let dest = destDir / "svc.deb"
    createSymlink(victim, dest & ".copy-extract")
    check fetchAptDebCopy(endpoints[0], svc, dest).isNone
    check fileExists(victim / "keep")
    check sha256OfFile(dest) == svc.sha256
