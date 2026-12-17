## The netFetch egress proxy reads a request head strictly, re-emits only
## what it allows, and dials only public addresses.
##
## Sandbox-And-Monitoring.md, "Run-time `netFetch` destinations as evidence
## (SRE-M2)", mechanism 2, the SEC-865 amendments: every header line must be
## `field-name ":" OWS field-value OWS` (RFC 9112 section 5.1), obs-fold and
## whitespace before the colon are refused, Transfer-Encoding is refused,
## Content-Length must be digits and appear once; the forwarded head is
## re-emitted with a generated Host and the allowlisted fields only; and an
## address in any non-public range is never dialled.
##
## Each smuggling shape and each address range is its own case. The code
## under test is `net_http_head.c`, the proxy's parser, compiled into this
## test: the same functions the supervisor runs and the fuzzer drives.
##
## Falsifying mutations (each applied, the cases observed to fail, reverted):
## `nhh_tchar` accepting a space (whitespace before the colon passes);
## the obs-fold check removed (the line is then refused only as a bad field
## name, and the case asserts the reason); `nhh_v4_private` without 100.64/10; the
## IPv4-mapped check removed.
##
## NO MOCKS: pure functions over bytes.

import std/[nativesockets, net, os, strutils, unittest]

{.compile: "../../libs/repro_build_engine/c/net_http_head.c".}
const HeadHeader = currentSourcePath().parentDir.parentDir.parentDir /
  "libs/repro_build_engine/c/net_http_head.h"

const
  NhhOk = 0.cint
  NhhBad = 400.cint
  NhhLength = 411.cint
  MaxHeaders = 100

type
  NhhHeader {.importc: "struct nhh_header", header: HeadHeader.} = object
    name, value: cstring
  NhhRequest {.importc: "struct nhh_request", header: HeadHeader.} = object
    meth {.importc: "method".}: cstring
    target, version: cstring
    nHeaders {.importc: "n_headers".}: cint
    headers: array[MaxHeaders, NhhHeader]
    contentLength {.importc: "content_length".}: clonglong
    why: cstring

proc nhhParseRequest(buf: cstring; len: csize_t; r: var NhhRequest): cint
  {.importc: "nhh_parse_request", header: HeadHeader.}
proc nhhEmitRequest(r: var NhhRequest; target, authority: cstring;
                    outp: cstring; cap: csize_t): cint
  {.importc: "nhh_emit_request", header: HeadHeader.}
proc nhhPublicAddress(sa: pointer): cint
  {.importc: "nhh_public_address", header: HeadHeader.}

var kept: seq[ref string]
  ## The parsed buffers: a request's fields point into its buffer, so each
  ## is kept alive for the rest of the test.

proc parse(head: string): (cint, NhhRequest, string) =
  let held = new(string)
  # A fresh heap copy: the parser writes NULs into its buffer, and a string
  # that shares a literal's payload (copy-on-write) is read-only memory.
  held[] = newStringOfCap(head.len)
  held[].add(head)
  kept.add(held)
  template buf: untyped = held[]
  var r: NhhRequest
  let st = nhhParseRequest(buf.cstring, csize_t(buf.len), r)
  (st, r, (if r.why.isNil: "" else: $r.why))

proc refuses(head: string; want = NhhBad; because = ""): bool =
  ## Whether the parser refuses ``head`` with status ``want`` (and, when
  ## given, a reason naming ``because``).
  let (st, _, why) = parse(head)
  checkpoint why
  st == want and (because.len == 0 or because in why)

proc isPublic(address: string): bool =
  let ip = parseIpAddress(address)
  var storage: Sockaddr_storage
  var len: SockLen
  toSockAddr(ip, Port(80), storage, len)
  nhhPublicAddress(addr storage) == 1

const Get = "GET http://origin.test/a HTTP/1.1\r\n"

suite "the egress proxy refuses every smuggling shape":
  test "a well-formed request is read":
    let (st, r, _) = parse(Get & "Host: x\r\nAccept: */*\r\nContent-Length: 3\r\n\r\n")
    check st == NhhOk
    check $r.meth == "GET"
    check $r.target == "http://origin.test/a"
    check r.contentLength == 3
  test "Transfer-Encoding is refused":
    check refuses(Get & "Transfer-Encoding: chunked\r\n\r\n", NhhLength)
  test "Transfer-Encoding with whitespace before the colon is refused":
    check refuses(Get & "Transfer-Encoding : chunked\r\n\r\n")
  test "Host with whitespace before the colon is refused":
    check refuses(Get & "Host : evil.test\r\n\r\n")
  test "an obs-fold continuation is refused":
    check refuses(Get & "X-A: a\r\n b\r\n\r\n", because = "obs-fold")
  test "a header line with leading whitespace is refused":
    check refuses(Get & " Host: evil.test\r\n\r\n", because = "obs-fold")
  test "a header line without a colon is refused":
    check refuses(Get & "Host evil.test\r\n\r\n")
  test "a Content-Length with a trailing token is refused":
    check refuses(Get & "Content-Length: 5 junk\r\n\r\n")
  test "a non-numeric Content-Length is refused":
    check refuses(Get & "Content-Length: +5\r\n\r\n")
  test "Content-Length given twice, even equal, is refused":
    check refuses(Get & "Content-Length: 5\r\nContent-Length: 5\r\n\r\n")
  test "conflicting Content-Length values are refused":
    check refuses(Get & "Content-Length: 5\r\nContent-Length: 6\r\n\r\n")
  test "a bare LF is refused":
    check refuses("GET http://origin.test/a HTTP/1.1\nHost: x\r\n\r\n")
  test "a bare CR is refused":
    check refuses(Get & "X-A: a\rb\r\n\r\n")
  test "a version other than HTTP/1.0 or HTTP/1.1 is refused":
    check refuses("GET http://origin.test/a HTTP/2\r\n\r\n")
  test "a control byte in a field value is refused":
    check refuses(Get & "X-A: a\x01b\r\n\r\n")

suite "the egress proxy re-emits a head it generated":
  test "Host is generated from the authority, the client's is dropped":
    # A heap copy the parser may write into (not the folded literal).
    var buf = newStringOfCap(256)
    buf.add(Get & "Host: evil.test\r\nX-Forwarded-For: 1.2.3.4\r\n" &
      "Accept: */*\r\nContent-Length: 0\r\nUpgrade: h2c\r\n\r\n")
    var r: NhhRequest
    check nhhParseRequest(buf.cstring, csize_t(buf.len), r) == NhhOk
    var outBuf = newString(4096)
    let n = nhhEmitRequest(r, "/a", "origin.test:8080", outBuf.cstring,
      csize_t(outBuf.len))
    check n > 0
    let emitted = outBuf[0 ..< n]
    checkpoint emitted
    check emitted.startsWith("GET /a HTTP/1.1\r\nHost: origin.test:8080\r\n")
    check "evil.test" notin emitted
    check "X-Forwarded-For" notin emitted
    check "Upgrade" notin emitted
    check "Accept: */*\r\n" in emitted
    check "Content-Length: 0\r\n" in emitted
    check emitted.endsWith("Connection: close\r\n\r\n")

suite "the egress proxy dials only public addresses":
  for (name, address) in [
      ("0.0.0.0/8", "0.1.2.3"), ("10/8", "10.1.2.3"),
      ("100.64/10", "100.100.1.1"), ("127/8", "127.0.0.2"),
      ("169.254/16", "169.254.1.1"), ("172.16/12", "172.31.1.1"),
      ("192.168/16", "192.168.1.1"), ("224/4 multicast", "239.1.2.3"),
      ("240/4 and broadcast", "255.255.255.255"),
      ("::/128 unspecified", "::"), ("::1 loopback", "::1"),
      ("fc00::/7 ULA", "fd12::1"), ("fe80::/10 link-local", "fe80::1"),
      ("fec0::/10 site-local", "fec0::1"), ("ff00::/8 multicast", "ff02::1"),
      ("::ffff:0:0/96 IPv4-mapped", "::ffff:8.8.8.8"),
      ("::/96 IPv4-compatible", "::7f00:1"),
      ("64:ff9b::/96 NAT64", "64:ff9b::a00:1"),
      ("2002::/16 6to4", "2002:7f00:1::1")]:
    test "non-public: " & name:
      check not isPublic(address)
  test "public addresses are dialled (control)":
    for address in ["8.8.8.8", "192.0.2.10", "100.63.255.255",
                    "172.15.0.1", "2606:4700::1111"]:
      checkpoint address
      check isPublic(address)
