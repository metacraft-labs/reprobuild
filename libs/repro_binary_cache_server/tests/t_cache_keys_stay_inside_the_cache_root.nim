## ``t_cache_keys_stay_inside_the_cache_root``: a key on ``/manifests``,
## ``/payloads`` or ``/sentinel`` names a file in its shard under the cache
## root and nothing else, and only a token holder writes sentinels.
##
## Four layers, each tested on its own so a mutant of any one of them is
## caught even while the others hold:
##
## - the router serves only plain paths: no percent escapes, backslashes or
##   ``.``/``..`` segments (``isCanonicalRoutePath``, and over HTTP);
## - the path builders accept only 64 lowercase hex characters
##   (``manifestPathFor``/``sentinelPathFor`` called directly, so the router
##   cannot mask them), and the HTTP routes answer 400 for any other key;
## - a shard directory that is a symlink is refused, not followed; a leaf
##   that is a symlink is never served or honoured, a write replaces it, and
##   a writer's temporary file is never written through a planted name;
## - ``POST``/``DELETE /sentinel/<key>`` need the bearer token from a 0600
##   file owned by the server's user; with no token they are refused.
##
## Where a key would name a file outside the cache root if it were joined
## unvalidated, the test puts a file at that place, so a regression shows as
## a file read, created or removed there.
##
## The symlink cases run on POSIX only: Windows needs a privilege to create
## symlinks.
##
## *Mocking.* None: the real server on real loopback sockets, real files.

import std/[asyncdispatch, asyncnet, net, os, sequtils, strutils, unittest]
when defined(posix):
  import std/posix

import ../src/repro_binary_cache_server/key
import ../src/repro_binary_cache_server/index
import ../src/repro_binary_cache_server/sentinel
import ../src/repro_binary_cache_server/server

const Token = "t0k3n-for-the-sentinel-write-test-0123456789"

type Fixture = object
  base: string      ## Scratch directory holding the root and "outside".
  root: string      ## The cache root.
  outside: string   ## A directory beside the root, never served.

proc newFixture(tag: string): Fixture =
  result.base = getTempDir() / ("t-bcs-keys-" & tag & "-" & $getCurrentProcessId())
  removeDir(result.base)
  # A deep root, so an escaping key still lands inside ``base``.
  result.root = result.base / "a" / "b" / "c" / "cache"
  result.outside = result.base / "outside"
  createDir(result.root)
  createDir(result.outside)

proc writeToken(f: Fixture; mode = {fpUserRead, fpUserWrite};
                name = "sentinel-token"): string =
  result = f.base / name
  writeFile(result, Token & "\n")
  setFilePermissions(result, mode)

proc escapingKey(f: Fixture; subroot, ext, name: string): tuple[key, target: string] =
  ## A 64-character key that is not hex and would name a file in
  ## ``f.outside`` if joined unvalidated, and that file's path.
  var key = repeat("../", 4) & "outside/" & name
  key.add(repeat('p', 64 - key.len))
  doAssert key.len == 64
  result = (key, normalizedPath(subroot / key[0 .. 1] / (key & ext)))
  doAssert result.target.startsWith(f.outside & DirSep), result.target

proc request(port: Port; meth, target: string;
             headers: seq[string] = @[]): Future[tuple[code: int; body: string]] {.async.} =
  ## One raw HTTP/1.1 request; ``target`` goes on the wire byte for byte.
  let s = newAsyncSocket()
  defer: s.close()
  await s.connect("127.0.0.1", port)
  var req = meth & " " & target & " HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n"
  for h in headers: req.add(h & "\r\n")
  if meth in ["POST", "DELETE"]: req.add("Content-Length: 0\r\n")
  req.add("\r\n")
  await s.send(req)
  var raw = ""
  while true:
    let chunk = await s.recv(4096)
    if chunk.len == 0: break
    raw.add(chunk)
  let statusLine = raw.split("\r\n", 1)[0]
  result.code = parseInt(statusLine.split(' ')[1])
  let sep = raw.find("\r\n\r\n")
  result.body = if sep < 0: "" else: raw[sep + 4 .. ^1]

proc serve(f: Fixture; token = ""): BinaryCacheHttpServer =
  let state = openBinaryCacheServer(f.root)
  state.sentinelToken = token
  result = newBinaryCacheHttpServer(state)
  waitFor result.start("127.0.0.1:0")

proc stop(srv: BinaryCacheHttpServer) =
  srv.close()
  close(srv.state)

proc liveRecord(): string =
  ## A sentinel record the server would parse and treat as held.
  encodeSentinel(SentinelRecord(producer: "planted", claimedAtUnix: nowUnix(),
                                ttlSeconds: 3600))

proc auth(): seq[string] = @["Authorization: Bearer " & Token]

suite "the router serves only plain paths":
  test "percent escapes, backslashes, control characters and dot segments are refused":
    for path in ["/manifests/%2e%2e%2f", "/manifests/..%2fx", "/sentinel/%2E%2E/x",
                 "/sentinel/%252e%252e", "/manifests/..\\x", "/manifests/a\tb",
                 "/manifests/../manifests/x", "/sentinel/./x", "/sentinel/..",
                 "/../etc", "", "manifests/x"]:
      check not isCanonicalRoutePath(path)
    for path in ["/healthz", "/manifests/" & repeat('a', 64),
                 "/sentinel/" & repeat('0', 64) & "/", "/publish"]:
      check isCanonicalRoutePath(path)

  test "over HTTP every such path is answered 400, for every method":
    let f = newFixture("router")
    defer: removeDir(f.base)
    let srv = serve(f, Token)
    defer: srv.stop()
    let probe = repeat("../", 11) & repeat('q', 31)
    for (meth, target) in [("GET", "/manifests/" & probe), ("GET", "/sentinel/" & probe),
                           ("DELETE", "/sentinel/" & probe), ("POST", "/sentinel/" & probe),
                           ("GET", "/manifests/" & repeat("%2e%2e%2f", 7) & "x"),
                           ("DELETE", "/sentinel/" & repeat("..%2f", 12) & "x"),
                           ("GET", "/payloads/../manifests/" & repeat('a', 64))]:
      let r = waitFor request(srv.listenPort, meth, target, auth())
      check r.code == 400

suite "a key must be 64 lowercase hex characters":
  test "the path builders refuse an escaping key before any join":
    let f = newFixture("builders")
    defer: removeDir(f.base)
    let state = openBinaryCacheServer(f.root)
    defer: close(state)
    let m = escapingKey(f, state.manifestsRoot, ManifestExt, "m")
    let s = escapingKey(f, state.sentinelsRoot, SentinelExt, "s")
    # The planted files sit where the unvalidated join resolves, outside.
    check not m.target.startsWith(f.root & DirSep)
    check not s.target.startsWith(f.root & DirSep)
    createDir(parentDir(m.target))
    createDir(parentDir(s.target))
    writeFile(m.target, "planted manifest")
    writeFile(s.target, liveRecord())
    expect BinaryCacheKeyError: discard manifestPathFor(state, m.key)
    expect BinaryCacheKeyError: discard manifestExists(state, m.key)
    expect BinaryCacheKeyError: discard manifestRawBytes(state, m.key)
    expect BinaryCacheKeyError: discard sentinelPathFor(state, s.key)
    expect BinaryCacheKeyError: removeSentinel(state, s.key)
    expect BinaryCacheKeyError:
      discard claimSentinel(state, s.key, "producer", 60)
    check fileExists(m.target) and fileExists(s.target)
    check readFile(m.target) == "planted manifest"

  test "uppercase, non-hex, short and long keys are refused":
    for key in [repeat('A', 64), repeat('g', 64), repeat('a', 63) & "/",
                repeat('a', 63), repeat('a', 65), repeat('a', 62) & "..",
                repeat('a', 32) & "/" & repeat('a', 31)]:
      check not isEntryKeyHex(key)
    check isEntryKeyHex(repeat('a', 32) & repeat('9', 32))

  test "over HTTP an invalid key is answered 400 on every keyed route":
    let f = newFixture("http-keys")
    defer: removeDir(f.base)
    let srv = serve(f, Token)
    defer: srv.stop()
    for key in [repeat('A', 64), repeat('g', 64), repeat('a', 63)]:
      for (meth, prefix) in [("GET", "/manifests/"), ("GET", "/payloads/"),
                             ("GET", "/sentinel/"), ("POST", "/sentinel/"),
                             ("DELETE", "/sentinel/")]:
        check (waitFor request(srv.listenPort, meth, prefix & key, auth())).code == 400
    check toSeq(walkDirRec(f.root / SentinelSubdir)).len == 0

when defined(posix):
  suite "symlinks under the cache root are not followed":
    test "a symlinked manifest shard is refused and its target never served":
      let f = newFixture("manifest-shard")
      defer: removeDir(f.base)
      let srv = serve(f, Token)
      defer: srv.stop()
      let key = "ab" & repeat('1', 62)
      writeFile(f.outside / (key & ManifestExt), "planted manifest")
      createSymlink(f.outside, f.root / ManifestsSubdir / "ab")
      let r = waitFor request(srv.listenPort, "GET", "/manifests/" & key)
      check r.code == 403
      check "planted" notin r.body

    test "a symlinked manifest leaf is not served":
      let f = newFixture("manifest-leaf")
      defer: removeDir(f.base)
      let srv = serve(f, Token)
      defer: srv.stop()
      let key = "cd" & repeat('2', 62)
      writeFile(f.outside / "secret.manifest", "planted manifest")
      createDir(f.root / ManifestsSubdir / "cd")
      createSymlink(f.outside / "secret.manifest",
                    f.root / ManifestsSubdir / "cd" / (key & ManifestExt))
      let r = waitFor request(srv.listenPort, "GET", "/manifests/" & key)
      check r.code == 404
      check "planted" notin r.body

    test "a symlinked sentinel shard is refused for read, claim and release":
      let f = newFixture("sentinel-shard")
      defer: removeDir(f.base)
      let srv = serve(f, Token)
      defer: srv.stop()
      let held = "ef" & repeat('3', 62)
      let fresh = "ef" & repeat('4', 62)
      let planted = f.outside / (held & SentinelExt)
      writeFile(planted, liveRecord())
      createDir(f.root / SentinelSubdir)
      createSymlink(f.outside, f.root / SentinelSubdir / "ef")
      check (waitFor request(srv.listenPort, "GET", "/sentinel/" & held)).code == 403
      check (waitFor request(srv.listenPort, "DELETE", "/sentinel/" & held, auth())).code == 403
      check (waitFor request(srv.listenPort, "POST", "/sentinel/" & fresh,
                             auth() & @["X-Repro-Producer: p"])).code == 403
      check fileExists(planted)
      check not fileExists(f.outside / (fresh & SentinelExt))

    test "a symlinked sentinel leaf is not read, and a planted temporary name is not written through":
      # The leaf half (SEC-662): the shard is a real directory, the leaf a
      # symlink to a live record outside the root. The record is neither read
      # (GET answers 404) nor honoured (a claim is granted), and the claim
      # replaces the symlink instead of writing through it. A symlink planted
      # at the fixed name a writer might use for its temporary file
      # (``<sentinel>.tmp``) is never written through either.
      let f = newFixture("sentinel-leaf")
      defer: removeDir(f.base)
      let srv = serve(f, Token)
      defer: srv.stop()
      let held = "a1" & repeat('5', 62)
      let fresh = "a1" & repeat('6', 62)
      let planted = f.outside / "held.sentinel"
      let record = liveRecord()
      writeFile(planted, record)
      let canary = f.outside / "canary"
      writeFile(canary, "canary")
      createDir(f.root / SentinelSubdir / "a1")
      let heldLeaf = f.root / SentinelSubdir / "a1" / (held & SentinelExt)
      let freshLeaf = f.root / SentinelSubdir / "a1" / (fresh & SentinelExt)
      createSymlink(planted, heldLeaf)
      createSymlink(canary, freshLeaf & ".tmp")
      let read = waitFor request(srv.listenPort, "GET", "/sentinel/" & held)
      check read.code == 404
      check "planted" notin read.body
      let claim = waitFor request(srv.listenPort, "POST", "/sentinel/" & held,
                                  auth() & @["X-Repro-Producer: p"])
      check claim.code == 201
      check not symlinkExists(heldLeaf)
      check readFile(planted) == record
      let claimFresh = waitFor request(srv.listenPort, "POST", "/sentinel/" & fresh,
                                       auth() & @["X-Repro-Producer: p"])
      check claimFresh.code == 201
      check readFile(canary) == "canary"
      check fileExists(freshLeaf) and not symlinkExists(freshLeaf)

suite "sentinel writes need the token":
  test "an unconfigured server refuses POST and DELETE, and GET stays open":
    let f = newFixture("unconfigured")
    defer: removeDir(f.base)
    let srv = serve(f)
    defer: srv.stop()
    let key = repeat('5', 64)
    for headers in [newSeq[string](), auth()]:
      check (waitFor request(srv.listenPort, "POST", "/sentinel/" & key,
                             headers & @["X-Repro-Producer: p"])).code == 403
      check (waitFor request(srv.listenPort, "DELETE", "/sentinel/" & key, headers)).code == 403
    check (waitFor request(srv.listenPort, "GET", "/sentinel/" & key)).code == 404
    check not dirExists(f.root / SentinelSubdir / "55")

  test "a configured server takes the token and nothing else":
    let f = newFixture("configured")
    defer: removeDir(f.base)
    let srv = serve(f, Token)
    defer: srv.stop()
    let key = repeat('6', 64)
    let producer = @["X-Repro-Producer: p"]
    for bad in [newSeq[string](), @["Authorization: Bearer wrong"],
                @["Authorization: Bearer " & Token & "x"],
                @["Authorization: Bearer " & Token[0 .. ^2]],
                @["Authorization: Basic " & Token], @["Authorization: " & Token]]:
      check (waitFor request(srv.listenPort, "POST", "/sentinel/" & key,
                             bad & producer)).code == 401
    check not fileExists(f.root / SentinelSubdir / "66" / (key & SentinelExt))
    check (waitFor request(srv.listenPort, "POST", "/sentinel/" & key,
                           auth() & producer)).code == 201
    check (waitFor request(srv.listenPort, "GET", "/sentinel/" & key)).code == 200
    check (waitFor request(srv.listenPort, "DELETE", "/sentinel/" & key)).code == 401
    check (waitFor request(srv.listenPort, "GET", "/sentinel/" & key)).code == 200
    # The scheme is case-insensitive (RFC 9110): a same-producer refresh.
    check (waitFor request(srv.listenPort, "POST", "/sentinel/" & key,
                           @["Authorization: bearer " & Token] & producer)).code == 200
    check (waitFor request(srv.listenPort, "DELETE", "/sentinel/" & key, auth())).code == 200
    check (waitFor request(srv.listenPort, "GET", "/sentinel/" & key)).code == 404

suite "the sentinel token file":
  test "a 0600 file owned by the server's user is read":
    let f = newFixture("token-ok")
    defer: removeDir(f.base)
    check loadSentinelTokenFile(writeToken(f)) == Token

  test "a file others can read, a symlink, a directory or a malformed token is refused":
    let f = newFixture("token-bad")
    defer: removeDir(f.base)
    when defined(posix):
      expect SentinelError:
        discard loadSentinelTokenFile(writeToken(f, {fpUserRead, fpUserWrite, fpOthersRead}, "o"))
      expect SentinelError:
        discard loadSentinelTokenFile(writeToken(f, {fpUserRead, fpGroupRead}, "g"))
    let good = writeToken(f)
    when defined(posix):
      createSymlink(good, f.base / "linked-token")
      expect SentinelError: discard loadSentinelTokenFile(f.base / "linked-token")
      # A file that is neither regular, a symlink nor a directory, owned by
      # this user with mode 0600, is refused too.
      # A short directory: macOS caps a unix socket path at 104 bytes.
      let socketDir = "/tmp" / ("tk-" & $getCurrentProcessId())
      createDir(socketDir)
      defer: removeDir(socketDir)
      let socketPath = socketDir / "token-socket"
      let unixSocket = newSocket(Domain.AF_UNIX, SockType.SOCK_STREAM, Protocol.IPPROTO_IP)
      defer: unixSocket.close()
      unixSocket.bindUnix(socketPath)
      setFilePermissions(socketPath, {fpUserRead, fpUserWrite})
      expect SentinelError: discard loadSentinelTokenFile(socketPath)
      # A FIFO owned by the user, mode 0600, already holding a valid token:
      # only the regular-file check refuses it (and the loader must not wait
      # on it).
      let fifo = f.base / "fifo-token"
      doAssert mkfifo(fifo.cstring, Mode(0o600)) == 0
      let writer = posix.open(fifo.cstring, O_RDWR or O_NONBLOCK)
      doAssert writer >= 0
      defer: discard posix.close(writer)
      let held = Token & "\n"
      doAssert posix.write(writer, unsafeAddr held[0], held.len) == held.len
      expect SentinelError: discard loadSentinelTokenFile(fifo)
    when defined(macosx):
      # macOS can give a symlink mode 0600 (lchmod): it is still refused
      # (the loader opens without following it).
      proc lchmod(path: cstring; mode: Mode): cint {.importc, header: "<sys/stat.h>".}
      let tightLink = f.base / "tight-linked-token"
      createSymlink(good, tightLink)
      doAssert lchmod(tightLink.cstring, Mode(0o600)) == 0
      expect SentinelError: discard loadSentinelTokenFile(tightLink)
    expect SentinelError: discard loadSentinelTokenFile(f.base / "missing")
    createDir(f.base / "a-directory")
    expect SentinelError: discard loadSentinelTokenFile(f.base / "a-directory")
    # Commas would be split off by the plain-HTTP header parser, so the
    # token is held to RFC 6750's token68 characters.
    for content in ["short", "has a space but is long enough to pass the length",
                    "has,a,comma,and,is,long,enough,to,pass,the,length",
                    "has-a-colon:and-is-long-enough-to-pass-the-length",
                    repeat('=', 40)]:
      writeFile(good, content)
      expect SentinelError: discard loadSentinelTokenFile(good)
    for content in ["0123456789abcdef0123456789abcdef", "A-Z.a_z~0+9/aaaaaaaaaaaaaaaaaaaaaa==\n"]:
      writeFile(good, content)
      check loadSentinelTokenFile(good) == content.strip()

  test "the comparison sees every byte and the length":
    check constantTimeEquals(Token, Token)
    check not constantTimeEquals(Token, Token & "x")
    check not constantTimeEquals(Token, "")
    check not constantTimeEquals("a" & Token[1 .. ^1], Token)
    check not constantTimeEquals(Token[0 .. ^2] & "z", Token)
