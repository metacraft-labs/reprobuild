## Every https client of this repository accepts a server only when its
## certificate names the host that was asked for, on every platform, and an
## address only when the certificate has that address.
##
## `std/net` compares the name after the handshake, not on Windows and not
## for an address, and `std/asyncnet` compares none. A certificate that a
## trusted authority issued for some other host was accepted there. OpenSSL
## makes the comparison now, during the handshake
## (`repro_core/tls_peer_name`), so a refused server never sees a request.
##
## Per client, against the same three servers:
##
## * the right name and the right address are answered. This is the control:
##   the certificates are trusted and the servers work;
## * a trusted certificate for another name is refused;
## * a trusted certificate for the name, without the address, is refused
##   when the server is asked for by address.
##
## "Refused" is judged by the server: it saw no request. The error names the
## host or the address that the certificate lacks, and does so for no other
## failure (a certificate from nobody we trust). The deploy agent
## also still follows a redirect to another host, whose certificate is then
## compared with that host, and all hops together have its one deadline.
##
## Test-double policy: no mocks. The servers are real TLS servers on
## loopback with certificates minted for the run by the `openssl` command
## line tool of the dev shell; the clients are the product's own.
##
## Build with `-d:ssl`.

import std/[asyncdispatch, atomics, httpclient, monotimes, net, os, osproc, strutils,
            tempfiles, times, unittest, uri]

import nimcrypto/sha2

import repro_binary_cache_client/cli_dispatch
import repro_binary_cache_client/http_pool
import repro_binary_cache_client/in_process
import repro_core/tls_peer_name_errors
import repro_deploy_agent/agent
import repro_nimble_fetch/https_get
import repro_nimble_generator/egress
import repro_remix_registry/submission

const
  PublicAddress = "93.184.216.34"
    ## Where the clients that refuse loopback believe the servers to be.
  SharedFile = currentSourcePath().parentDir.parentDir.parentDir /
    "libs/repro_core/src/repro_core/tls_peer_name.nim"
  SharedFileSha256 =
    "B512B7E570ADEDEE72E7DF1F4FD71AB9DD576910B8F58A87F9AD0A220A18DB0D"

type
  Server = object
    ## One TLS server. ``requests`` counts the requests it could read.
    socket: Socket
    cert, key: string
    location: string   ## when set, answers with a redirect there
    delayMs: int       ## waits this long before it answers
    breaks: bool       ## reads one byte of the body, then breaks the TLS stream
    requests: Atomic[int]
    stopping: Atomic[bool]
    thread: Thread[ptr Server]

  Client = object
    address: string    ## the address it is given for the servers
    silent: bool       ## its caller does not get the reason of a failure
    get: proc (url: string)

proc serve(server: ptr Server) {.thread.} =
  let context = newContext(verifyMode = CVerifyNone, certFile = server.cert,
    keyFile = server.key)
  while true:
    var connection: Socket
    server.socket.accept(connection)
    if server.stopping.load:
      connection.close()
      break
    try:
      context.wrapConnectedSocket(connection, handshakeAsServer)
      let first = connection.recvLine(timeout = 5000)
      while connection.recvLine(timeout = 5000) notin ["", "\r\n"]: discard
      if first.len > 0:
        server.requests.atomicInc
        sleep(server.delayMs)
        if server.breaks:
          discard connection.recv(1, timeout = 5000)
          newSocket(connection.getFd, buffered = false).send(
            "\x17\x03\x03\x00\x20" & repeat('x', 32))
          connection.close()
          continue
        connection.send(
          if server.location.len > 0:
            "HTTP/1.1 302 Found\r\nLocation: " & server.location &
              "\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
          else:
            "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n" &
              "Connection: close\r\n\r\nok")
    except CatchableError:
      discard # A client that refuses the certificate ends up here.
    connection.close()

proc port(server: ptr Server): string = $int(server.socket.getLocalAddr()[1])

proc start(dir, name, altNames: string): ptr Server =
  result = create(Server)
  result.cert = dir / name & ".pem"
  result.key = dir / name & ".key"
  # A configuration of its own: not every OpenSSL on Windows brings one.
  let config = dir / "openssl.cnf"
  writeFile(config, "[req]\ndistinguished_name=dn\nx509_extensions=v3\n" &
    "[dn]\n[v3]\nbasicConstraints=critical,CA:TRUE\n")
  let (output, code) = execCmdEx("openssl req -x509 -config " &
    quoteShell(config) & "  -newkey ec -pkeyopt " &
    "ec_paramgen_curve:prime256v1 -nodes -keyout " & quoteShell(result.key) &
    " -out " & quoteShell(result.cert) & " -days 2 -subj /CN=" & name &
    " -addext subjectAltName=" & altNames)
  doAssert code == 0, "openssl could not mint a test certificate: " & output
  result.socket = newSocket()
  result.socket.bindAddr(Port(0), "127.0.0.1")
  result.socket.listen()

proc stop(server: ptr Server) =
  server.stopping.store(true)
  let poke = newSocket()
  poke.connect("127.0.0.1", server.socket.getLocalAddr()[1])
  joinThread(server.thread)
  poke.close()
  server.socket.close()

suite "https clients check the server host name":
  let dir = createTempDir("repro-host-name-", "")
  let right = start(dir, "right",
    "DNS:localhost,IP:127.0.0.1,IP:" & PublicAddress)
  let other = start(dir, "other", "DNS:other.example")
  let nameOnly = start(dir, "nameonly", "DNS:localhost")
  let toAddress = start(dir, "toaddress", "DNS:localhost")
  toAddress.location = "https://127.0.0.1:" & right.port & "/moved"
  let toOther = start(dir, "toother", "DNS:localhost")
  toOther.location = "https://127.0.0.1:" & nameOnly.port & "/moved"
  let toItself = start(dir, "toitself", "IP:127.0.0.1")
  toItself.location = "https://127.0.0.1:" & toItself.port & "/again"
  toItself.delayMs = 400
  let stranger = start(dir, "stranger", "DNS:localhost")
  let breaker = start(dir, "breaker", "DNS:localhost")
  breaker.breaks = true
  let servers = [right, other, nameOnly, toAddress, toOther, toItself,
    stranger, breaker]

  # All but the stranger's certificate are trusted, so nothing but the name
  # can refuse one of them.
  let anchors = dir / "anchors.pem"
  var bundle = ""
  for server in servers:
    if server != stranger: bundle.add readFile(server.cert)
  writeFile(anchors, bundle)
  putEnv("REPRO_BINARY_CACHE_CA_FILE", anchors)
  delEnv("REPRO_BINARY_CACHE_TLS_INSECURE")
  for server in servers: createThread(server.thread, serve, server)

  proc asks(client: Client; server: ptr Server; host: string):
      tuple[seen: int; said: string] =
    ## How many requests ``server`` saw when ``client`` asked it as ``host``.
    let before = server.requests.load
    try:
      client.get("https://" & host & ":" & server.port & "/x")
    except CatchableError as err:
      result.said = err.msg
    result.seen = server.requests.load - before

  template checkClient(client: Client) =
    for host in ["localhost", client.address]:
      let answered = client.asks(right, host)
      checkpoint("right certificate, asked as " & host & ": " &
        $answered.seen & " seen, " & answered.said)
      check answered.seen == 1
    let otherName = client.asks(other, "localhost")
    checkpoint("certificate for another name: " & $otherName.seen &
      " seen, " & otherName.said)
    check otherName.seen == 0
    if not client.silent:
      check "the certificate does not name this host: localhost (" in
        otherName.said
    let noAddress = client.asks(nameOnly, client.address)
    checkpoint("certificate without the address: " & $noAddress.seen &
      " seen, " & noAddress.said)
    check noAddress.seen == 0
    if not client.silent:
      check ("the certificate does not name this address: " &
        client.address & " (") in noAddress.said
    # Another failure is not blamed on the name.
    let untrusted = client.asks(stranger, "localhost")
    checkpoint("certificate from nobody: " & $untrusted.seen & " seen, " &
      untrusted.said)
    check untrusted.seen == 0
    check "does not name" notin untrusted.said

  test "the pool that reads caches and checksums":
    checkClient Client(address: "127.0.0.1", get: proc (url: string) =
      let pool = newHttpPool()
      defer: pool.close()
      discard pool.getEntireBody(url))

  test "the client that publishes to a cache and queries it":
    checkClient Client(address: "127.0.0.1", get: proc (url: string) =
      let client = newCacheHttpClient(url, 5000)
      defer: client.close()
      discard explainingNameRefusal(parseUri(url).hostname,
        client.getContent(url)))

  test "the deploy agent, on each hop of a redirect":
    let agent = Client(address: "127.0.0.1", get: proc (url: string) =
      let answer = httpGetBounded(url, 5000, 20000)
      if not answer.ok: raise newException(IOError, answer.error))
    checkClient agent
    # From a name to an address: another host, with its own certificate.
    let beforeRight = right.requests.load
    let followed = agent.asks(toAddress, "localhost")
    checkpoint("redirect to a right certificate: " &
      $(right.requests.load - beforeRight) & " seen there, " & followed.said)
    check followed.seen == 1
    check followed.said == ""
    check right.requests.load == beforeRight + 1
    let beforeNameOnly = nameOnly.requests.load
    let refused = agent.asks(toOther, "localhost")
    checkpoint("redirect to a certificate without the address: " &
      $(nameOnly.requests.load - beforeNameOnly) & " seen there, " &
      refused.said)
    check refused.seen == 1
    check "the certificate does not name this address: 127.0.0.1 (" in
      refused.said
    check nameOnly.requests.load == beforeNameOnly

  test "all redirects of the deploy agent have one deadline":
    # Six answers of 400 ms each, none slower than the time for one. Asked by
    # its address: Windows takes seconds to find that nothing listens at ::1.
    let started = getMonoTime()
    let answer = httpGetBounded("https://127.0.0.1:" & toItself.port & "/x",
      1000, 1000)
    let tookMs = (getMonoTime() - started).inMilliseconds
    checkpoint("asked " & $toItself.requests.load & " times: " & answer.error)
    check not answer.ok
    check toItself.requests.load in 1 .. 3
    check tookMs < 2000

  test "where a redirect of the deploy agent leads":
    let current = parseUri("https://[::1]:8443/a/b?c")
    for (location, target) in {
        "/x?y": "https://[::1]:8443/x?y", "?z": "https://[::1]:8443/a/b?z",
        "/v1./x": "https://[::1]:8443/v1./x",
        "//other.example/x": "https://other.example/x",
        "http://other.example:81/x": "http://other.example:81/x"}:
      let got = $redirectTarget(current, location)
      checkpoint(location & " leads to " & got)
      check got == target
    for location in ["/a\n /b", "https://e.test/\r", "/\x7f", "ftp://e.test/x",
        "file:///etc/passwd", "http:///x"]:
      var got = "refused"
      try: got = $redirectTarget(current, location)
      except IOError: discard
      checkpoint(location.escape() & " leads to " & got)
      check got == "refused"

  test "a cache that redirects is not followed, and a bad address is an answer":
    let client = newCacheHttpClient("https://localhost:" & toAddress.port, 5000)
    let before = right.requests.load
    let status = explainingNameRefusal("localhost",
      client.get("https://localhost:" & toAddress.port & "/x").status)
    client.close()
    checkpoint("status " & status & ", " &
      $(right.requests.load - before) & " seen there")
    check status.startsWith("302")
    check right.requests.load == before
    # No raise: what a caller of the library and the command line expect.
    putEnv("REPRO_BINARY_CACHE_URL", "https://10.1")
    let looked = cacheLookup(repeat('a', 64))
    delEnv("REPRO_BINARY_CACHE_URL")
    check looked == 3

  test "the client that hands a release to a registry":
    checkClient Client(address: "127.0.0.1", get: proc (url: string) =
      let registry = openRegistry(url[0 ..< url.rfind('/')], anchors)
      let answer = registry.sendRecord("release", "x",
        proc (ms: int) = poll(ms), seconds = 5)
      # Refused in the handshake, the record has certainly not been sent.
      check answer.reached == (answer.problem.len == 0)
      if answer.problem.len > 0:
        raise newException(IOError, answer.problem))

  test "a registry that breaks the connection may have the release":
    # It reads the whole request and then sends bytes that are no TLS.
    let answer = openRegistry("https://localhost:" & breaker.port, anchors)
      .sendRecord("release", "x", proc (ms: int) = poll(ms), seconds = 5)
    checkpoint answer.problem
    check breaker.requests.load == 1
    check answer.reached
    check answer.status == 0 and answer.problem.len > 0

  test "the fetcher of Nimble packages":
    checkClient Client(address: PublicAddress, get: proc (url: string) =
      discard httpsRequestWith(anchors, DefaultLimits, "GET",
        parseOriginUrl(url), parseIpAddress("127.0.0.1"), 1000))

  test "the discovery of a Nimble package's origin":
    let policy = EgressPolicy(limits: DefaultLimits, caFile: anchors,
      resolver: proc (host: string): seq[IpAddress] {.gcsafe.} =
        @[parseIpAddress(PublicAddress)],
      dialer: proc (address: IpAddress): IpAddress {.gcsafe.} =
        parseIpAddress("127.0.0.1"))
    # Its caller goes on after a failure, and git's own run then reports it.
    checkClient Client(address: PublicAddress, silent: true,
      get: proc (url: string) = discard vetOrigin(policy, url))

  test "the shared comparison is the reviewed file, unchanged":
    # It is kept in step with its origin, so it is not edited here.
    check $sha256.digest(readFile(SharedFile)) == SharedFileSha256

  for server in servers: server.stop()
  removeDir(dir)
