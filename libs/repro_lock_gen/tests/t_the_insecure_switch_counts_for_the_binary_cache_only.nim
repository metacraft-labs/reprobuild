## `REPRO_BINARY_CACHE_TLS_INSECURE` switches the certificate check off for
## the binary cache, and for nothing else the shared HTTP client fetches.
##
## What a binary cache serves is used only after a check against a trusted
## signer or a pinned digest. A published checksum that `repro lock refresh`
## reads has no such check: it becomes the pin, so the certificate is all
## that says who sent it.
##
## THE PROPERTIES, EACH WITH THE DEFECT IT CATCHES:
##
##   * with the switch set, a lock generation refuses a server whose
##     certificate nobody vouches for, and that server SEES NO REQUEST.
##     Catches the switch reaching the lock's fetch;
##   * so do the lock's other metadata fetch, the apt download and a pool
##     nobody made for a binary cache. Catches a new user of the client that
##     inherits the switch without asking for it;
##   * every reader of a binary cache still reads from the same server, in
##     the same process, before and after a refusal. This is the control:
##     without it the refusals could come from a server that is broken. It
##     also catches one TLS context being kept for both, and a reader of the
##     cache that lost the switch;
##   * without the switch, a binary cache's certificate is checked too.
##
## The certificate is refused because the CA file names another one, not
## because a host has no CA bundle: the outcome is the same on every host.
##
## Test-double policy: no mocks. The peer is a real TLS server on loopback
## with a throwaway certificate from the dev shell's `openssl`; the client is
## the shipped one. Built with `-d:ssl`, as the shipped engine is.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[net, os, osproc, strutils, tempfiles, unittest]

import repro_binary_cache_client
import repro_binary_cache_client/daemon_service
import repro_binary_cache_client/http_pool
import repro_dsl_stdlib/packages/apt_closure
import repro_dsl_stdlib/packages/apt_deb_copy
import repro_lock_gen
import repro_lock_gen/metadata_objects
import repro_solver

const
  File = "nim-2.2.8.tar.xz"
  Body = "4444444444444444444444444444444444444444444444444444444444444444  " &
    File & "\n"
  Refused = "certificate verify failed"

type Peer = object
  ## One TLS server. It answers every request with ``Body`` and keeps the
  ## target of those it could read in ``seen``, to be read once it has
  ## ended. ``stop`` ends it.
  socket: Socket
  cert, key: string
  seen: seq[string]

proc serve(peer: ptr Peer) {.thread.} =
  {.cast(gcsafe).}:
    let ctx = newContext(verifyMode = CVerifyNone, certFile = peer.cert,
      keyFile = peer.key)
    var last = false
    while not last:
      var client: Socket
      try:
        peer.socket.accept(client)
      except CatchableError:
        break
      try:
        ctx.wrapConnectedSocket(client, handshakeAsServer)
        let line = client.recvLine(timeout = 10_000)
        while client.recvLine(timeout = 10_000) notin ["", "\r\n"]: discard
        last = line.startsWith("GET /stop ")
        if not last and line.len > 0: peer.seen.add(line.splitWhitespace()[1])
        client.send("HTTP/1.1 200 OK\r\nContent-Length: " & $Body.len &
          "\r\nConnection: close\r\n\r\n" & Body)
      except CatchableError:
        discard # a client that refused the certificate
      try: client.close()
      except CatchableError: discard

proc stop(peer: ptr Peer; thread: var Thread[ptr Peer]) =
  ## Ends the server with a client of its own: one of the clients under test
  ## might refuse the certificate, and the test would then wait for ever.
  let port = peer.socket.getLocalAddr()[1]
  let poke = newSocket()
  poke.connect("127.0.0.1", port)
  newContext(verifyMode = CVerifyNone).wrapConnectedSocket(poke,
    handshakeAsClient)
  poke.send("GET /stop HTTP/1.1\r\n\r\n")
  joinThread(thread)
  poke.close()
  peer.socket.close()

proc mint(dir, name: string): tuple[cert, key: string] =
  result = (cert: dir / name & ".pem", key: dir / name & ".key")
  let (output, code) = execCmdEx("openssl req -x509 -newkey ec -pkeyopt " &
    "ec_paramgen_curve:prime256v1 -nodes -keyout " & quoteShell(result.key) &
    " -out " & quoteShell(result.cert) & " -days 2 -subj /CN=" & name &
    " -addext subjectAltName=DNS:localhost,IP:127.0.0.1")
  doAssert code == 0, "openssl could not mint a test certificate: " & output

template refusal(body: untyped): string =
  ## The message ``body`` fails with, "" when it does not.
  block:
    var said = ""
    try: discard body
    except CatchableError as err: said = err.msg
    said

proc read(pool: HttpPool; url: string): string =
  ## The body, or the error's message.
  try:
    for b in pool.getEntireBody(url).body: result.add(char(b))
  except HttpError as err:
    result = err.msg

suite "the switch that skips the certificate check":

  test "counts for the binary cache only":
    let dir = createTempDir("repro-insecure-switch-", "")
    defer: removeDir(dir)
    let peer = create(Peer)
    (peer.cert, peer.key) = mint(dir, "server")
    putEnv("REPRO_BINARY_CACHE_CA_FILE", mint(dir, "another").cert)
    defer: delEnv("REPRO_BINARY_CACHE_CA_FILE")
    putEnv("REPRO_BINARY_CACHE_TLS_INSECURE", "1")
    defer: delEnv("REPRO_BINARY_CACHE_TLS_INSECURE")

    peer.socket = newSocket()
    peer.socket.bindAddr(Port(0), "127.0.0.1")
    let base = "https://localhost:" & $int(peer.socket.getLocalAddr()[1])
    peer.socket.listen()
    var thread: Thread[ptr Peer]
    createThread(thread, serve, peer)

    let cache = newHttpPool(forBinaryCache = true)
    let other = newHttpPool()
    let before = cache.read(base & "/manifests/before")

    # Everything that is no binary cache.
    var refused: seq[tuple[who, said: string]]
    refused.add ("a plain pool", other.read(base & "/plain"))
    refused.add ("the checksum fetch", refusal(
      fetchMetadataObjectIfPublished(base & "/checksum",
        [base & "/"])))
    refused.add ("the other metadata fetch", refusal(
      fetchMetadataObject(base & "/metadata")))
    refused.add ("the apt download", refusal(
      downloadBounded(base & "/deb", dir / "deb", 1000)))
    var nim = newPackage("nim", @["2.2.8"])
    nim.source = "store"
    refused.add ("the lock generation", refusal(
      runLockSolve(LockGenerationRequest(
        packages: @[newPackage("app", @["0.1.0"],
          @[newDependency("nim", "==2.2.8")]), nim],
        inputsText: "switch fixture",
        platform: "amd64-linux",
        strategy: lsDefault,
        endpoints: @[],
        workDir: dir / "gen",
        entryPoint: lgeLockSolve,
        nimReleaseBase: base), "")))

    # Every reader of a binary cache. The answer is no manifest, so the last
    # two fail, but only after they have read it.
    let after = cache.read(base & "/manifests/after")
    let endpoint = SubstituteEndpoint(baseUrl: base)
    let service = newDaemonSubstituteService(
      defaultConfig(dir / "daemon-store", @[endpoint]))
    let viaDaemon = service.pool.read(base & "/manifests/daemon")
    service.close()
    let key = "ab".repeat(32)
    let substituted = substituteInProcess(key, dir / "store", @[endpoint])
    let deb = AptLockedDeb(name: "x", version: "1", architecture: "all",
      filename: "x.deb", size: 10, sha256: "cd".repeat(32))
    discard refusal(fetchAptDebCopy(endpoint, deb, dir / "copy.deb"))

    delEnv("REPRO_BINARY_CACHE_TLS_INSECURE")
    let unswitched = newHttpPool(forBinaryCache = true)
    refused.add ("a binary cache without the switch",
      unswitched.read(base & "/manifests/unswitched"))

    peer.stop(thread)
    for pool in [cache, other, unswitched]: pool.close()

    for (who, said) in refused:
      checkpoint(who & ": " & said)
      check Refused in said
    check before == Body
    check after == Body
    check viaDaemon == Body
    check not substituted.ok
    # Who was read from, and nobody else: a refused client sent nothing.
    checkpoint($peer.seen)
    check peer.seen == @["/manifests/before", "/manifests/after",
      "/manifests/daemon", "/manifests/" & key,
      "/manifests/" & aptDebCopyEntryKeyHex(deb)]
