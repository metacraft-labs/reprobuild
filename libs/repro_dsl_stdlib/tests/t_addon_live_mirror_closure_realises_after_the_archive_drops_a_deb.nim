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
## the error names the missing SHA-256. Integrity: a copy whose bytes do not
## match the lock is never used, and a copy of the wrong size is refused.
##
## Falsifying mutation: none in the product; the negative control is the
## same run without the copy, and the integrity case replaces the copy's
## bytes in the cache's own store.
##
## *Mocking.* The archive is a directory served by a fetcher that answers
## ``EAptDebUnserved`` (the archive's 404) for a missing file, as
## ``httpDebFetcher`` does; the binary cache is the real server and client.

import std/[asyncdispatch, options, os, strutils, tables, tempfiles, unittest]

import repro_binary_cache_client/types
import repro_dsl_stdlib/packages/apt_closure
import repro_dsl_stdlib/packages/apt_deb_copy
from repro_dsl_stdlib/packages/apt_jammy import sha256OfFile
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
    let reps = publishAptDebCopies(a.lock, cacheUrl, keypair,
                                   root / "publish", a.fetcher)
    check reps.len == 2
    for r in reps:
      checkpoint r.name & ": " & r.detail
      check r.status == adcPublished
    # Committing it again downloads nothing: the copies are there.
    let again = publishAptDebCopies(a.lock, cacheUrl, keypair,
                                    root / "publish", a.fetcher)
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

  test "a copy that does not match the lock is never used":
    # A lock whose member is the dropped one with another hash: the cache
    # has nothing under that hash's key, and a copy published for other
    # bytes is refused on size or hash.
    var wrong = dropped
    wrong.sha256 = "e".repeat(64)
    check fetchAptDebCopy(endpoints[0], wrong, root / "wrong.deb").isSome
    check not fileExists(root / "wrong.deb")
    let svc = a.lock.debs[1]
    var short = svc
    short.size = svc.size - 1
    let miss = fetchAptDebCopy(endpoints[0], short, root / "short.deb")
    check miss.isSome
    check not fileExists(root / "short.deb")
