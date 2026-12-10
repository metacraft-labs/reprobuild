## The capture log masks exactly what egress rule 1 reads as user
## information, a registry or source-set URL's `?subdir=` split never cuts
## into the authority rule 1 vets, and rule 2 never takes a documentation or
## IETF protocol assignment address for a public one.
##
## Rule 1 reads the authority up to the first `/` (`authorityBounds`) and
## refuses one holding an `@` wherever it stands, a `?` or `#` before it
## included. The capture log records a refused URL with that user
## information masked, so a marker placed in each such position must not
## reach the log's bytes. The address classes follow the IANA IPv4 and IPv6
## Special-Purpose Address Registries: Documentation (TEST-NET-1/2/3,
## RFC 5737; 2001:db8::/32, RFC 3849; 3fff::/20, RFC 9637) is not globally
## reachable, and neither is the IETF Protocol Assignments block 2001::/23
## (RFC 2928) with Teredo 2001::/32 (RFC 4380), as 192.0.0.0/24 already is
## for IPv4. Each range is checked at both ends and at the first address
## outside it.

import std/[net, os, strutils, tempfiles, unittest]

import repro_nimble_generator

const Marker = "m4rk3dVALUE"

proc refusalKind(url: string): string =
  try:
    discard parseOriginUrl(url)
    "accepted"
  except EgressError as e:
    $e.refusal.kind

proc loggedBytes(url: string): string =
  ## The capture log's bytes for a generation that refused ``url``.
  var g: GenerationResult
  g.refusals.add CapturedRefusal(package: "pkg", family: efRegistry,
    refusal: EgressRefusal(kind: erCredentials, url: url,
      detail: "carries credentials"))
  let dir = createTempDir("capture-masking", "")
  defer: removeDir(dir)
  let log = dir / "captures.log"
  appendCaptures(log, capturesOfGeneration(g, 1))
  readFile(log)

suite "the capture log masks what egress rule 1 reads as user information":
  test "a marker in each user-information position stays out of the log":
    for (url, kind) in [
        ("https://" & Marker & "@forge.example/o/r.git", "credentials"),
        ("https://user:" & Marker & "@forge.example/o/r.git", "credentials"),
        ("https://a:" & Marker & "@b@forge.example/o/r.git", "credentials"),
        ("https://forge.example?u=" & Marker & "@b/o/r.git", "credentials"),
        ("https://forge.example?" & Marker & "@b", "credentials"),
        ("https://user:pa?" & Marker & "@forge.example/o/r.git",
         "credentials"),
        ("https://user:" & Marker & "#x@forge.example/o/r.git", "malformed")]:
      checkpoint url
      check refusalKind(url) == kind
      check Marker notin withoutCredentials(url)
      check Marker notin loggedBytes(url)

  test "the mask keeps the host, and an `@` after the authority is no user":
    check withoutCredentials("https://user:" & Marker &
      "@forge.example/o/r.git") == "https://***@forge.example/o/r.git"
    check withoutCredentials("https://forge.example?u=" & Marker &
      "@b/o/r.git") == "https://***@b/o/r.git"
    let after = "https://forge.example/o/r.git?u=a@b"
    check refusalKind(after) == "accepted"
    check withoutCredentials(after) == after

suite "a `?subdir=` split leaves the authority to egress rule 1":
  test "a `?` inside the authority is not a query":
    let given = "https://user:pa?" & Marker & "@forge.example/o/r.git" &
      "?subdir=pkg"
    let (url, subdir) = splitOriginUrl(given)
    check url == "https://user:pa?" & Marker & "@forge.example/o/r.git"
    check subdir == "pkg"
    check refusalKind(url) == "credentials"
    let logged = loggedBytes(url)
    check Marker notin logged
    check "user" notin logged
    check "pa%3F" notin logged and "pa?" notin logged

  test "the query after the path is still split off":
    check splitOriginUrl("https://forge.example/o/r?subdir=a/b/") ==
      ("https://forge.example/o/r", "a/b")
    check splitOriginUrl("https://forge.example/o/r") ==
      ("https://forge.example/o/r", "")

suite "egress rule 2 follows the special-purpose address registries":
  # Classes are compared by name: `$classifyAddress` is what the capture
  # log and a refusal's text carry.
  proc classOf(a: string): string = $classifyAddress(parseIpAddress(a))

  test "documentation ranges are never public, their neighbours are":
    for (a, c) in [
        ("192.0.2.0", "documentation"), ("192.0.2.255", "documentation"),
        ("192.0.1.255", "public"), ("192.0.3.0", "public"),
        ("198.51.100.0", "documentation"), ("198.51.100.255", "documentation"),
        ("198.51.99.255", "public"), ("198.51.101.0", "public"),
        ("203.0.113.0", "documentation"), ("203.0.113.255", "documentation"),
        ("203.0.112.255", "public"), ("203.0.114.0", "public"),
        ("2001:db8::", "documentation"),
        ("2001:db8:ffff:ffff:ffff:ffff:ffff:ffff", "documentation"),
        ("2001:db7:ffff:ffff:ffff:ffff:ffff:ffff", "public"),
        ("2001:db9::", "public"),
        ("3fff::", "documentation"), ("3fff::1", "documentation"),
        ("3fff:fff:ffff:ffff:ffff:ffff:ffff:ffff", "documentation"),
        ("3fff:1000::", "public"),
        # The top of 2000::/3 lies outside 3fff::/20: still public.
        ("3fff:ffff::1", "public"),
        ("3ffe:ffff:ffff:ffff:ffff:ffff:ffff:ffff", "public"),
        # The IPv4 ranges in their IPv6 spellings.
        ("::ffff:192.0.2.1", "documentation"),
        ("64:ff9b::c633:6401", "documentation"),
        ("2002:cb00:7101::", "documentation")]:
      checkpoint a
      check classOf(a) == c

  test "the IETF protocol assignment and relay anycast blocks are never public":
    for (a, c) in [
        ("192.88.99.0", "reserved"), ("192.88.99.2", "reserved"),
        ("192.88.99.255", "reserved"), ("192.88.98.255", "public"),
        ("192.88.100.0", "public"),
        ("2001::", "reserved"), ("2001::1", "reserved"),
        ("2001:0:4136:e378:8000:63bf:3fff:fdd2", "reserved"),
        ("2001:2::1", "reserved"), ("2001:20::1", "reserved"),
        ("2001:1ff:ffff:ffff:ffff:ffff:ffff:ffff", "reserved"),
        ("2001:200::", "public"),
        ("2000:ffff:ffff:ffff:ffff:ffff:ffff:ffff", "public")]:
      checkpoint a
      check classOf(a) == c

  test "a host resolving to a documentation address is refused":
    let policy = EgressPolicy(limits: DefaultLimits,
      resolver: proc(host: string): seq[IpAddress] {.gcsafe.} =
        @[parseIpAddress("1.2.3.4"), parseIpAddress("203.0.113.10")])
    var kind = "accepted"
    var cls = ""
    try:
      discard vetHost(policy, parseOriginUrl("https://forge.example/o/r.git"))
    except EgressError as e:
      kind = $e.refusal.kind
      cls = $e.refusal.addressClass
    check kind == "address"
    check cls == "documentation"
