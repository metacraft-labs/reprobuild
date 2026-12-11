## Text, tree paths and the discovery connection, each read one way only.
##
## * UTF-8 is well-formed as RFC 3629 defines it wherever a source set, a
##   tree path or an index record is read: an overlong form (`E0 80 AF` for
##   `/`, `E0 80 AE` for `.`), a UTF-16 surrogate or a code point above
##   U+10FFFF is refused, so a lenient decoder on a client cannot read a
##   separator, a `..` or a `.git` that a byte comparison did not see.
## * An egress refusal's message names the URL without its user
##   information, as the capture log does: a fetch records that message as
##   its capture record's detail.
## * A tree path a client file system may take for `.git` (`.git.`,
##   `GIT~1`, `.git` with code points HFS+ ignores) is unsafe, and a
##   version whose tree holds one is not offered, with or without
##   submodules. A link is matched whatever its letter case, as a
##   case-insensitive client matches it.
## * Discovery is bounded: an origin that holds the TLS handshake, silent
##   or a byte at a time, is refused as stalled within the stall limit. An
##   origin given as an address is trusted only with a certificate that
##   names the address: no redirect is followed from a peer that does not
##   hold it.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[atomics, monotimes, nativesockets, net, os, strutils, tables,
            tempfiles, times, unittest]

import repro_domain_types/nimble_index
import repro_nimble_generator

import ./submodule_fixtures

const Marker = "m4rk3dVALUE"

proc sourceSetRefusal(text: string): string =
  try:
    discard parseSourceSet(text, "nimble-sources.toml")
    ""
  except SourceSetError as e:
    e.msg

proc eventsRefusal(before: string): string =
  try:
    validateEvents(NimbleEvents(events: @[OriginEvent(package: "pkg",
      before: before, after: "x")]))
    ""
  except NimbleIndexError as e:
    $e.reason

suite "UTF-8 is read as RFC 3629 defines it":
  test "a tree path with an overlong, surrogate or out-of-range form is unsafe":
    for p in ["a\xE0\x80\xAFb", "\xE0\x80\xAE\xE0\x80\xAE/x",
              "\xE0\x80\xAEgit/config", "a/\xED\xA0\x80", "a/\xF0\x80\x80\xAF",
              "a/\xF4\x90\x80\x80", "a/\xF5\x80\x80\x80", "a\xC0\xAFb"]:
      checkpoint p.escape()
      check not safePath(p)
    for p in ["a/b", "caf\xC3\xA9/x", "a/\xEF\xBF\xBD", "a/\xF4\x8F\xBF\xBF"]:
      checkpoint p.escape()
      check safePath(p)

  test "a source set holding an overlong form is not UTF-8":
    let ok = "schema = \"reprobuild.nimble-source-set.v1\"\n" &
      "[[extra]]\nname = \"a\"\norigin = \"https://x.invalid/a\"\n"
    check sourceSetRefusal(ok) == ""
    check sourceSetRefusal("# caf\xC3\xA9\n" & ok) == ""
    check sourceSetRefusal("# \xE0\x80\xAF\n" & ok) ==
      "nimble-sources.toml: is not valid UTF-8 (byte 2); TOML is UTF-8"
    check sourceSetRefusal("# \xED\xA0\x80\n" & ok) ==
      "nimble-sources.toml: is not valid UTF-8 (byte 2); TOML is UTF-8"

  test "an index record's text holding an overlong form is refused":
    check eventsRefusal("caf\xC3\xA9") == ""
    check eventsRefusal("a\xE0\x80\xAFb") == $nrInvalidText
    check eventsRefusal("\xF4\x90\x80\x80") == $nrInvalidText

suite "an egress refusal's message carries no user information":
  test "the message masks what the capture log masks":
    let policy = EgressPolicy(limits: DefaultLimits,
      resolver: proc(host: string): seq[IpAddress] {.gcsafe.} =
        @[parseIpAddress("1.2.3.4")])
    for url in ["https://user:" & Marker & "@forge.example/o/r.git",
                "https://forge.example?u=" & Marker & "@b/o/r.git",
                "http://user:" & Marker & "@forge.example/o/r.git"]:
      checkpoint url
      var msg = ""
      try:
        discard vetOrigin(policy, url)
      except EgressError as e:
        msg = e.msg
      check msg.startsWith("origin refused (")
      check Marker notin msg

suite "a tree path a client may take for .git is unsafe on every version":
  test "each look-alike of .git is unsafe, a longer name is not":
    for n in [".git", ".GIT", ".git.", ".git ", ".git. .", ".Git..",
              "GIT~1", "git~1.", ".git::$INDEX_ALLOCATION", "x\\.git",
              ".g\u200Cit", "\uFEFF.git", ".gi\u206At"]:
      checkpoint n.escape()
      check not safePath("sub/" & n & "/config")
      check not safePath(n)
    for n in [".github", ".gitignore", ".git-blame-ignore-revs", ".gitx",
              "x.git", "git~10", "GIT~2", "git", "\u200Cgit"]:
      checkpoint n.escape()
      check safePath("sub/" & n & "/config")

  test "a version without submodules holding a .git path is not offered":
    let f = newFixture("dotgit-tree")
    let work = createTempDir("npc-dotgit-tree-", "")
    let nimbleD = nimbleFile("dotgit")
    let d = f.craftedCommit("nim/dotgit.git", @[
      blob(nimbleD.path, nimbleD.content), blob("src/dotgit.nim", "discard\n"),
      blob("src/.git/config", "[core]\n\tbare = false\n")], "v1.0.0")
    let nimbleL = nimbleFile("lookalike")
    let l = f.craftedCommit("nim/lookalike.git", @[
      blob(nimbleL.path, nimbleL.content), blob("GIT~1/HEAD", "x\n")],
      "v1.0.0")
    discard f.served("nim/clean.git", @[nimbleFile("clean"),
      file(".github/workflows/ci.yml", "on: push\n")], tags = @["v1.0.0"])
    let reg = f.registryOf(@[("dotgit", f.url("nim/dotgit.git")),
      ("lookalike", f.url("nim/lookalike.git")),
      ("clean", f.url("nim/clean.git"))])
    let g = f.generation(reg, 1_790_000_000, work / "state")
    checkpoint "events: " & $g.events
    check not g.built.hasPackage("dotgit")
    let gone = g.goneOf("dotgit")
    check gone.len == 1
    if gone.len == 1:
      check gone[0].before == d
      check gone[0].after.endsWith("src/.git/config: unsafe path")
    check not g.built.hasPackage("lookalike")
    let goneL = g.goneOf("lookalike")
    check goneL.len == 1
    if goneL.len == 1:
      check goneL[0].before == l
      check goneL[0].after.endsWith("GIT~1/HEAD: unsafe path")
    check g.built.offeredTags("clean") == @["v1.0.0"]

  test "a link is matched whatever its letter case":
    var t = FetchedTree(commitTime: 1)
    t.entries = @[
      TreeEntry(kind: teSymlink, mode: "120000", oid: "l1", path: "a/up"),
      TreeEntry(kind: teSymlink, mode: "120000", oid: "l2", path: "b"),
      TreeEntry(kind: teSymlink, mode: "120000", oid: "l3", path: "c"),
      TreeEntry(kind: teFile, mode: "100644", oid: "f1", path: "x.nimble")]
    t.blobs = {"l1": "..", "l2": "a/UP/..", "l3": "a/Up",
               "f1": "version = \"1.0.0\"\n"}.toTable
    var verdicts = initTable[string, LinkVerdict]()
    for link in sourceFacts(t).facts.links:
      verdicts[link.path] = link.verdict
    checkpoint $verdicts
    check verdicts.getOrDefault("a/up", lvOutside) == lvInside
    check verdicts.getOrDefault("b", lvInside) == lvOutside
    check verdicts.getOrDefault("c", lvInside) == lvOutside
    # A link whose own name holds capitals is found from a lower-case path.
    var u = FetchedTree(commitTime: 1)
    u.entries = @[
      TreeEntry(kind: teSymlink, mode: "120000", oid: "l1", path: "D/Up"),
      TreeEntry(kind: teSymlink, mode: "120000", oid: "l2", path: "e"),
      TreeEntry(kind: teFile, mode: "100644", oid: "f1", path: "x.nimble")]
    u.blobs = {"l1": "..", "l2": "d/up/..",
               "f1": "version = \"1.0.0\"\n"}.toTable
    var upper = initTable[string, LinkVerdict]()
    for link in sourceFacts(u).facts.links:
      upper[link.path] = link.verdict
    checkpoint $upper
    check upper.getOrDefault("D/Up", lvOutside) == lvInside
    check upper.getOrDefault("e", lvInside) == lvOutside

type
  Outcome = object
    done: Atomic[bool]
    refused: bool
    kind: EgressRefusalKind
    ms: int64
  VetArgs = tuple[cert: string; port: int; o: ptr Outcome]
  Held = tuple[done, refused: bool; kind: EgressRefusalKind; ms: int64]
  DripArgs = tuple[listenFd: int; stop: ptr Atomic[bool]]

proc vetHeld(a: VetArgs) {.thread.} =
  ## Vets the forge on ``a.port`` under a stall limit of 2 s.
  var limits = DefaultLimits
  limits.stallSeconds = 2
  limits.connectTimeoutMs = 2_000
  let policy = EgressPolicy(limits: limits, resolver: testResolver(),
    dialer: testDialer(), caFile: a.cert)
  let t0 = getMonoTime()
  try:
    discard vetOrigin(policy, "https://" & ForgeHost & ":" & $a.port &
      "/held.git")
  except EgressError as e:
    a.o.refused = true
    a.o.kind = e.refusal.kind
  except CatchableError:
    discard
  a.o.ms = (getMonoTime() - t0).inMilliseconds
  a.o.done.store(true)

proc drip(a: DripArgs) {.thread.} =
  ## Accepts one connection and answers its handshake with the header of a
  ## 16 KiB TLS record, then one byte every 200 ms until told to stop.
  let listener = newSocket(SocketHandle(a.listenFd), buffered = false)
  var client: Socket
  try:
    listener.accept(client)
    client.send("\x16\x03\x03\x40\x00")
    let until = getMonoTime() + initDuration(seconds = 12)
    while not a.stop[].load() and getMonoTime() < until:
      client.send("\x00")
      sleep(200)
    client.close()
  except CatchableError:
    discard

proc heldVetting(dripping: bool): Held =
  ## Vets an origin that holds the TLS handshake (silent, or a byte at a
  ## time), waiting 10 s at most; the origin is let go before returning.
  let f = newFixture(if dripping: "drip-tls" else: "silent-tls")
  let held = newSocket()
  held.setSockOpt(OptReuseAddr, true)
  held.bindAddr(Port(0), "127.0.0.1")
  held.listen()
  let stop = cast[ptr Atomic[bool]](allocShared0(sizeof(Atomic[bool])))
  var dripper: Thread[DripArgs]
  if dripping:
    createThread(dripper, drip, (int(held.getFd()), stop))
  let o = cast[ptr Outcome](allocShared0(sizeof(Outcome)))
  var vetter: Thread[VetArgs]
  createThread(vetter, vetHeld, (f.cert, int(held.getLocalAddr()[1]), o))
  let until = getMonoTime() + initDuration(seconds = 10)
  while not o.done.load() and getMonoTime() < until:
    sleep(20)
  result.done = o.done.load()
  stop[].store(true)
  if dripping:
    joinThread(dripper)
  held.close() # resets a connection still queued: a held handshake fails
  joinThread(vetter)
  result.refused = o.refused
  result.kind = o.kind
  result.ms = o.ms
  deallocShared(o)
  deallocShared(stop)

proc addressPolicy(f: Fixture; address: string): EgressPolicy =
  ## The fixture's policy with ``address`` dialled to the local forge too.
  result = f.testPolicy()
  let forge = parseIpAddress(address)
  result.dialer = proc(a: IpAddress): IpAddress {.gcsafe.} =
    if a == forge or $a == ForgeAddress: parseIpAddress("127.0.0.1") else: a

suite "discovery is bounded and trusts only a certificate naming the origin":
  test "an origin silent in the TLS handshake is refused as stalled":
    let o = heldVetting(dripping = false)
    checkpoint "held: " & $o
    check o.done
    check o.refused and o.kind == erStall
    check o.ms >= 1_900 and o.ms < 4_000

  test "an origin dripping the TLS handshake is refused as stalled":
    let o = heldVetting(dripping = true)
    checkpoint "held: " & $o
    check o.done
    check o.refused and o.kind == erStall
    check o.ms >= 1_900 and o.ms < 4_000

  test "an address origin's redirect is followed only when its certificate names it":
    let target = "https://" & ForgeHost &
      ":{port}/nim/x.git/info/refs?service=git-upload-pack"
    let f = newFixture("address-origin", @[
      Route(prefix: "/named/", redirectTo: target),
      Route(prefix: "/unnamed/", redirectTo: target)])
    # The certificate names ForgeAddress; 1.2.3.5 reaches the same peer.
    let named = vetOrigin(f.addressPolicy("1.2.3.5"),
      "https://" & ForgeAddress & ":" & $f.port & "/named/x.git")
    check named.redirects.len == 1
    check named.final.host == ForgeHost
    let unnamed = vetOrigin(f.addressPolicy("1.2.3.5"),
      "https://1.2.3.5:" & $f.port & "/unnamed/x.git")
    check unnamed.redirects.len == 0
    check unnamed.final.host == "1.2.3.5"
    var asked = 0
    for line in f.requests():
      if line.startsWith("GET /unnamed/"): inc asked
    check asked == 0
