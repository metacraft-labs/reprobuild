## The checksum that becomes a pin is fetched through redirects only to the
## places named for that upstream.
##
## nim-lang.org answers every download with a redirect to its release on
## GitHub, which redirects once more to GitHub's content host (measured
## 2026-12-26). `repro lock refresh` fetches the `.sha256` of a pinned Nim
## there, and that checksum is the pin: whoever serves it is trusted. So the
## fetch follows at most three redirects, `https` only, and only to a
## destination its edge declares; any other target is refused before a byte is
## sent to it, by a message that names it.
##
## THE PROPERTIES, EACH WITH THE DEFECT IT CATCHES:
##
##   * the chain upstream uses today is followed. Catches the defect itself:
##     every redirect refused as "returned HTTP 302";
##   * a target on another host, or beside the declared path of the same host,
##     is refused, and THAT SERVER SEES NO CONNECTION. Catches a client that
##     connects first and judges afterwards;
##   * an `http` target is refused even when it is declared. Catches a policy
##     that leaves `https` to whoever writes the list;
##   * a loop and a fourth redirect are refused, each by its own message; a
##     third is followed. Catches a bound that is off by one, or absent;
##   * what is requested is what was checked, letter by letter. Catches a
##     second URL parser between the two;
##   * "not published" (404) after a redirect is still "not published". Catches
##     macOS losing its fall-back to the source archive. From an address that no
##     longer names the file it is a failure. Catches a lost object silently
##     turning into another pin;
##   * a message prints neither a target's query, where a content host's
##     signature is, nor a character a terminal obeys;
##   * the edge declares exactly those places for the official base and only
##     itself for a site's own mirror, and the executor obeys what the EDGE
##     declares. Catches a list that is checked but not declared.
##
## Test-double policy: no mocks. The peers are real TLS servers on loopback
## with a throwaway certificate (the `openssl` CLI of the dev shell), and the
## client is the shipped in-process one, told to trust that certificate
## through its own variable. Only what the servers answer is fixture data.
## `localhost` and `127.0.0.1`, and two ports, stand for different hosts.
## Built with `-d:ssl`, as the shipped engine is.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[net, os, osproc, strutils, tables, tempfiles, unittest]

import repro_build_engine
import repro_lock
import repro_lock_gen
import repro_lock_gen/metadata_objects
import repro_lock_gen/upstream_archives
import repro_solver

const
  File = "nim-2.2.8.tar.xz"
  Digest = "4".repeat(64)
  DigestBody = Digest & "  " & File & "\n"

type
  Answer = tuple[status, location, body: string]
  Peer = object
    ## One server: ``answers`` by request target, everything else is 404.
    ## ``seen`` is what it was asked for, read after ``stop``.
    socket: Socket
    port: Port
    cert, key: string ## "" for a plain ``http`` peer
    answers: Table[string, Answer]
    seen: seq[string]
    accepted: int ## connections, the one of ``stop`` included
  Server = ref object
    peer: ptr Peer
    thread: Thread[ptr Peer]
    stopped: bool

const Bye = "/stop"

proc serve(peer: ptr Peer) {.thread.} =
  {.cast(gcsafe).}:
    let tls = peer.cert.len > 0
    let ctx =
      if tls: newContext(verifyMode = CVerifyNone, certFile = peer.cert,
        keyFile = peer.key)
      else: nil
    while true:
      var client: Socket
      try:
        peer.socket.accept(client)
      except CatchableError:
        break
      inc peer.accepted
      var last = false
      try:
        if tls: ctx.wrapConnectedSocket(client, handshakeAsServer)
        let parts = client.recvLine(timeout = 10_000).splitWhitespace()
        while client.recvLine(timeout = 10_000) notin ["", "\r\n"]: discard
        let target = if parts.len > 1: parts[1] else: ""
        if target == Bye:
          last = true
        else:
          peer.seen.add(target)
          let a = peer.answers.getOrDefault(target,
            (status: "404 Not Found", location: "", body: "Not Found"))
          client.send("HTTP/1.1 " & a.status & "\r\n" &
            (if a.location.len > 0: "Location: " & a.location & "\r\n"
             else: "") &
            "Content-Length: " & $a.body.len &
            "\r\nConnection: close\r\n\r\n" & a.body)
      except CatchableError:
        discard
      try: client.close()
      except CatchableError: discard
      if last: break

let certDir = createTempDir("repro-redirect-cert-", "")
let certFile = certDir / "cert.pem"
let keyFile = certDir / "key.pem"

block:
  let (output, code) = execCmdEx("openssl req -x509 -newkey ec -pkeyopt " &
    "ec_paramgen_curve:prime256v1 -nodes -keyout " & quoteShell(keyFile) &
    " -out " & quoteShell(certFile) & " -days 2 -subj /CN=localhost " &
    "-addext subjectAltName=DNS:localhost,IP:127.0.0.1")
  doAssert code == 0, "openssl could not mint a test certificate: " & output
  # The client's own variable for a private trust anchor. Set before its first
  # request, because it builds its TLS context once.
  putEnv("REPRO_BINARY_CACHE_CA_FILE", certFile)
  delEnv("REPRO_BINARY_CACHE_TLS_INSECURE")

proc start(tls = true): Server =
  result = Server(peer: create(Peer))
  let peer = result.peer
  peer.socket = newSocket()
  peer.socket.setSockOpt(OptReuseAddr, true)
  peer.socket.bindAddr(Port(0), "127.0.0.1")
  peer.port = peer.socket.getLocalAddr()[1]
  peer.socket.listen()
  if tls:
    peer.cert = certFile
    peer.key = keyFile

proc run(servers: varargs[Server]) =
  ## Started once every answer is set: the thread owns the peer from here on.
  for s in servers: createThread(s.thread, serve, s.peer)

proc stop(s: Server) =
  if s.stopped: return
  s.stopped = true
  let poke = newSocket()
  try:
    poke.connect("127.0.0.1", s.peer.port)
    if s.peer.cert.len > 0:
      newContext(verifyMode = CVerifyNone).wrapConnectedSocket(poke,
        handshakeAsClient)
    poke.send("GET " & Bye & " HTTP/1.1\r\n\r\n")
  except CatchableError: discard
  joinThread(s.thread)
  try: poke.close()
  except CatchableError: discard
  try: s.peer.socket.close()
  except CatchableError: discard

proc seen(s: Server): seq[string] =
  ## What the server was asked for, in order. Stops it first.
  s.stop()
  s.peer.seen

proc untouched(s: Server): bool =
  ## Whether nobody but ``stop`` connected.
  s.stop()
  s.peer.accepted == 1 and s.peer.seen.len == 0

proc origin(s: Server; host = "127.0.0.1"): string =
  (if s.peer.cert.len > 0: "https://" else: "http://") & host & ":" &
    $int(s.peer.port)

proc redirect(s: Server; path, location: string; status = "302 Found") =
  s.peer.answers[path] = (status: status, location: location, body: "")

proc serves(s: Server; path, body: string) =
  s.peer.answers[path] = (status: "200 OK", location: "", body: body)

proc refusal(url: string; tracked: openArray[string]): string =
  ## The message a fetch of ``url`` is refused with, "" when it is not.
  try:
    discard fetchMetadataObjectIfPublished(url, tracked)
  except MetadataFetchError as err:
    result = err.msg
  checkpoint(result)

suite "a redirected digest file":

  test "the chain upstream uses is followed: site, forge, content host":
    let site = start()
    let forge = start()
    let content = start()
    site.redirect("/download/" & File & ".sha256",
      forge.origin("localhost") & "/website/releases/" & File & ".sha256")
    forge.redirect("/website/releases/" & File & ".sha256",
      content.origin & "/asset/1?sig=SECRET&x=%2F")
    content.serves("/asset/1?sig=SECRET&x=%2F", DigestBody)
    run(site, forge, content)
    let got = fetchMetadataObjectIfPublished(
      site.origin & "/download/" & File & ".sha256",
      [site.origin & "/download/",
       forge.origin("localhost") & "/website/releases/",
       content.origin & "/"])
    check got.published
    check got.retrieved.body == DigestBody
    # The object is named by what was asked for, not by a signed address.
    check got.retrieved.url == site.origin & "/download/" & File & ".sha256"
    check site.seen == @["/download/" & File & ".sha256"]
    check forge.seen == @["/website/releases/" & File & ".sha256"]
    check content.seen == @["/asset/1?sig=SECRET&x=%2F"]

  test "a relative target is resolved against the redirecting address":
    let site = start()
    site.redirect("/download/a", "moved/a", "307 Temporary Redirect")
    site.redirect("/download/moved/a", "/download/b", "301 Moved Permanently")
    site.serves("/download/b", "ok")
    run(site)
    check fetchMetadataObjectIfPublished(site.origin & "/download/a",
      [site.origin & "/download/"]).retrieved.body == "ok"
    check site.seen == @["/download/a", "/download/moved/a", "/download/b"]

  test "another host is refused by name, and is not asked":
    let site = start()
    let other = start()
    # The same server under another name: only the name differs.
    let target = other.origin("localhost") & "/website/releases/x"
    site.redirect("/download/x", target & "?sig=SECRET")
    other.serves("/website/releases/x?sig=SECRET", DigestBody)
    run(site, other)
    let said = refusal(site.origin & "/download/x",
      [site.origin & "/download/", other.origin & "/website/releases/"])
    check said.contains("redirects to " & target & ", which is not under a " &
      "destination this fetch declares")
    check not said.contains("SECRET")
    check site.seen == @["/download/x"]
    check other.untouched

  test "a declared host is granted for its declared path only":
    let site = start()
    let forge = start()
    let outside = forge.origin & "/someone-else/releases/x"
    # Spelled so that it begins like the declared path until it is resolved.
    site.redirect("/download/x",
      forge.origin & "/website/releases/%2e%2e/../someone-else/releases/x")
    forge.serves("/someone-else/releases/x", DigestBody)
    run(site, forge)
    let said = refusal(site.origin & "/download/x",
      [site.origin & "/download/", forge.origin & "/website/releases/"])
    check said.contains("redirects to " & outside & ", which is not under a " &
      "destination this fetch declares")
    check forge.untouched

  test "what was checked is what is requested":
    let site = start()
    site.redirect("/download/a", "./x/%2e%2e/%62?q=%2F&%62#part")
    site.redirect("/download/b?q=%2F&%62", "?r=1")
    site.serves("/download/b?r=1", "ok")
    run(site)
    check fetchMetadataObjectIfPublished(site.origin & "/download/a",
      [site.origin & "/download/"]).retrieved.body == "ok"
    check site.seen == @["/download/a", "/download/b?q=%2F&%62",
      "/download/b?r=1"]

  test "a spelling that another parser would tidy up is refused":
    let site = start()
    let host = "127.0.0.1:" & $int(site.peer.port)
    let targets = ["https://@" & host & "/download/x",
      "https://:pw@" & host & "/download/x",
      "https://[127.0.0.1]:" & $int(site.peer.port) & "/download/x",
      "https://127.0.0.1:/download/x", "https:/download/x",
      "https://" & host & "\\@elsewhere.example/download/x",
      "/download/..%2Fx", "/download/..%5cx", "/download/%252e%252e/x",
      "/download/..;/x", "/other/x", "../x"]
    for i, target in targets: site.redirect("/download/" & $i, target)
    site.serves("/download/x", "reached")
    run(site)
    var asked: seq[string]
    for i in 0 .. targets.high:
      checkpoint(targets[i])
      check refusal(site.origin & "/download/" & $i,
        [site.origin & "/download/"]).contains("redirects to ")
      asked.add("/download/" & $i)
    check site.seen == asked

  test "http is refused, even where it is declared":
    let site = start()
    let plain = start(tls = false)
    site.redirect("/download/x", plain.origin & "/x")
    plain.serves("/x", DigestBody)
    run(site, plain)
    let said = refusal(site.origin & "/download/x",
      [site.origin & "/download/", plain.origin & "/"])
    check said.contains("redirects to " & plain.origin &
      "/x, which is not a usable https URL")
    check plain.untouched

  test "a target that is no https address is refused without its login":
    let site = start()
    site.redirect("/download/a", "https://user:SECRET@127.0.0.1:" &
      $int(site.peer.port) & "/download/b")
    site.redirect("/download/c", "file:///etc/hostname")
    site.redirect("/download/d", "")
    run(site)
    let tracked = [site.origin & "/download/"]
    let login = refusal(site.origin & "/download/a", tracked)
    check login.contains("redirects to " & site.origin & "/download/b, " &
      "which is not a usable https URL")
    check not login.contains("SECRET")
    check refusal(site.origin & "/download/c", tracked).contains(
      "redirects to file:///etc/hostname, which is not a usable https URL")
    check refusal(site.origin & "/download/d", tracked).contains(
      "redirects without a target")
    check site.seen == @["/download/a", "/download/c", "/download/d"]

  test "every redirect status is followed, and no other one":
    let site = start()
    for status in ["301", "302", "303", "307", "308", "300", "304", "305"]:
      site.redirect("/download/" & status, "/download/x", status & " Status")
    site.serves("/download/x", "ok")
    run(site)
    let tracked = [site.origin & "/download/"]
    for status in ["301", "302", "303", "307", "308"]:
      checkpoint(status)
      check fetchMetadataObjectIfPublished(site.origin & "/download/" & status,
        tracked).retrieved.body == "ok"
    for status in ["300", "304", "305"]:
      check refusal(site.origin & "/download/" & status, tracked).contains(
        "returned HTTP " & status)

  test "a message has no signature and nothing a terminal obeys":
    let site = start()
    site.redirect("/download/big", "/download/much?sig=SECRET")
    site.serves("/download/much?sig=SECRET", "a".repeat(64 * 1024 + 1))
    site.redirect("/download/esc", "https://other.example/\e[2J" &
      "x".repeat(1000))
    run(site)
    let tracked = [site.origin & "/download/"]
    let big = refusal(site.origin & "/download/big", tracked)
    check big.contains("exceeds the 65536-byte cap")
    check not big.contains("SECRET")
    let esc = refusal(site.origin & "/download/esc", tracked)
    check esc.contains("https://other.example/?[2Jxxx")
    check '\e' notin esc
    check esc.len < 600
    # The digest file's own text is the server's as well.
    var said = ""
    try: discard parseSha256File("\e[2Jnot a digest", File)
    except UpstreamArchiveError as err: said = err.msg
    check said.contains("?[2Jnot a digest")

  test "a loop is refused as a loop":
    let site = start()
    site.redirect("/download/a", "/download/b")
    site.redirect("/download/b", "/download/a")
    run(site)
    check refusal(site.origin & "/download/a",
      [site.origin & "/download/"]).contains("redirects back to " &
      site.origin & "/download/a, which was already requested")
    check site.seen == @["/download/a", "/download/b"]

  test "a third redirect is followed and a fourth is refused":
    let site = start()
    for i in 1 .. 4:
      site.redirect("/download/" & $i, "/download/" & $(i + 1))
    site.serves("/download/5", "ok")
    run(site)
    let tracked = [site.origin & "/download/"]
    check fetchMetadataObjectIfPublished(site.origin & "/download/2",
      tracked).retrieved.body == "ok"
    check refusal(site.origin & "/download/1", tracked).contains(
      "redirects to " & site.origin & "/download/5, the redirect after the " &
      "3 that are followed")
    check site.seen == @["/download/2", "/download/3", "/download/4",
      "/download/5", "/download/1", "/download/2", "/download/3",
      "/download/4"]

  test "not published stays not published after a redirect; a failure fails":
    let site = start()
    site.redirect("/download/gone", "/download/moved/gone")
    site.redirect("/download/gone2", "/download/moved/gone2")
    site.peer.answers["/download/moved/gone2"] =
      (status: "410 Gone", location: "", body: "")
    site.redirect("/download/lost", "/download/moved/lost")
    site.redirect("/download/moved/lost", "/download/asset/1")
    site.redirect("/download/broken", "/download/denied")
    site.peer.answers["/download/denied"] =
      (status: "403 Forbidden", location: "", body: "expired")
    run(site)
    let tracked = [site.origin & "/download/"]
    for name in ["gone", "gone2"]:
      let got = fetchMetadataObjectIfPublished(
        site.origin & "/download/" & name, tracked)
      check not got.published
      # Who said so, for the message that lists where it was looked for.
      check got.retrieved.url == site.origin & "/download/moved/" & name
    check refusal(site.origin & "/download/lost", tracked).contains(
      "returned HTTP 404 from " & site.origin & "/download/asset/1")
    check refusal(site.origin & "/download/broken", tracked).contains(
      "returned HTTP 403 from " & site.origin & "/download/denied")
    check site.seen.len == 9

  test "the first address has to be declared too":
    let site = start()
    site.serves("/elsewhere/x", "ok")
    run(site)
    check refusal(site.origin & "/elsewhere/x",
      [site.origin & "/download/"]).contains("is not under a destination")
    check site.seen.len == 0

  test "a digest file is one line: a larger answer is refused":
    let site = start()
    site.serves("/download/x", "a".repeat(64 * 1024 + 1))
    run(site)
    check refusal(site.origin & "/download/x",
      [site.origin & "/download/"]).contains("exceeds the 65536-byte cap")

suite "the edge of a pinned Nim declares where it may be redirected":

  proc request(scratch, base: string): LockGenerationRequest =
    var nim = newPackage("nim", @["2.2.8"])
    nim.source = "store"
    LockGenerationRequest(
      packages: @[newPackage("app", @["0.1.0"],
        @[newDependency("nim", "==2.2.8")]), nim],
      inputsText: "redirect fixture",
      platform: "amd64-linux",
      strategy: lsDefault,
      endpoints: @[],
      workDir: scratch / "gen",
      entryPoint: lgeLockSolve,
      nimReleaseBase: base)

  proc edgeDestinations(base: string): seq[string] =
    for action in request(certDir, base).generationWaveOne():
      if action.kind == bakMetadataFetch:
        result.add(action.netDestinations)

  test "upstream's own places for the official base, itself for a mirror":
    const official = @["https://nim-lang.org/download/",
      "https://github.com/nim-lang/website/releases/download/",
      "https://release-assets.githubusercontent.com/"]
    check edgeDestinations("") == official
    check edgeDestinations("https://nim-lang.org/download/") == official
    check edgeDestinations("https://mirror.example/nim") ==
      @["https://mirror.example/nim/"]

  test "the edge's own list is the one that is obeyed":
    let site = start()
    site.redirect("/download/" & File & ".sha256", "/download/moved/1")
    site.serves("/download/moved/1", DigestBody)
    run(site)
    let base = site.origin & "/download"
    # Narrower than what the base would be given.
    var said = ""
    try:
      discard resolveUpstreamArchive(renderUpstreamArchiveRequest("nim",
        "2.2.8", "amd64-linux", base), [base & "/" & File & ".sha256"])
    except MetadataFetchError as err:
      said = err.msg
    checkpoint(said)
    check said.contains("redirects to " & base & "/moved/1, which is not " &
      "under a destination this fetch declares")
    check site.seen == @["/download/" & File & ".sha256"]

  test "a lock is generated through a declared redirect, and records the base":
    let site = start()
    site.redirect("/download/" & File & ".sha256", "/download/moved/1")
    site.serves("/download/moved/1", DigestBody)
    run(site)
    let scratch = createTempDir("repro-redirect-", "")
    defer: removeDir(scratch)
    let gen = runLockSolve(request(scratch, site.origin & "/download"), "")
    var archive: LockedArchive
    for d in parseLockedDependencies(gen.lockDocument).deps:
      if d.name == "nim": archive = d.archive
    check archive.sha256 == Digest
    check archive.url == site.origin & "/download/" & File
    check site.seen == @["/download/" & File & ".sha256", "/download/moved/1"]

  test "a redirect the edge does not declare fails the generation by name":
    let site = start()
    let other = start()
    site.redirect("/download/" & File & ".sha256", other.origin & "/x")
    other.serves("/x", DigestBody)
    run(site, other)
    let scratch = createTempDir("repro-redirect-", "")
    defer: removeDir(scratch)
    var said = ""
    try:
      discard runLockSolve(request(scratch, site.origin & "/download"), "")
    except CatchableError as err:
      said = err.msg
    checkpoint(said)
    check said.contains("redirects to " & other.origin & "/x, which is not " &
      "under a destination this fetch declares")
    check other.untouched

removeDir(certDir)
