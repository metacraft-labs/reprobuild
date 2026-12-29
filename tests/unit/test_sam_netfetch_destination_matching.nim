## The tracked-destination rule of a `netFetch` action.
##
## Sandbox-And-Monitoring.md, "Run-time `netFetch` destinations as evidence
## (SRE-M2)": a network destination is an absolute http or https URL matched
## by scheme, host (ASCII lower case, a trailing dot removed, no wildcards),
## port (the scheme's default when none is written) and a path prefix at a
## segment boundary, after percent-encoded unreserved characters are decoded
## (so `%2E%2E` is `..`), the remaining percent-encoding hex digits are
## upper-cased and dot segments are removed; a backslash makes a URL
## unparsable; behind a destination's path an encoded separator, percent sign,
## control or non-ASCII character, a `;`, and a segment that a server may trim
## or cut to `.` or `..` are refused, since they may lead out of it; a CONNECT
## tunnel shows host and port only. Local and delegated destinations are never
## matched, and anything else is invalid.
##
## The rule is `net_destinations.c`, which the supervisor's egress proxy and
## the engine's own fetchers share; this drives it through its Nim face.
##
## Falsifying mutations (each applied, the case observed to fail, reverted):
## `nd_path_granted` ignoring the segment boundary (`/a/bc` granted by
## `/a/b`); `nd_parse` keeping the host's case (`EXAMPLE.com` refused);
## `nd_remove_dot_segments` skipped (`/a/x/../b` refused, `/a/b/../../etc`
## granted by `/a/b/`); unreserved percent-encodings kept encoded
## (`/a/b/%2E%2E/%2E%2E/etc` granted by `/a/b`).
##
## NO MOCKS: pure functions over strings.

import std/[strutils, unittest]

import repro_build_engine/net_destinations

suite "netFetch destinations":
  test "test_sam_netfetch_destination_matching":
    let tracked = @["https://Example.com/a/b", "http://h.test:8080/x/",
                    "https://only.host"]

    # Host case and a trailing dot are not part of the name.
    check tracked.destinationGrants("https://example.com/a/b")
    check tracked.destinationGrants("https://EXAMPLE.com./a/b/c?q=1#f")
    # A path prefix ends at a segment boundary.
    check not tracked.destinationGrants("https://example.com/a/bc")
    check not tracked.destinationGrants("https://example.com/a")
    # The scheme's default port is the port.
    check tracked.destinationGrants("https://example.com:443/a/b")
    check not tracked.destinationGrants("https://example.com:8443/a/b")
    check not tracked.destinationGrants("http://example.com/a/b")
    # Dot segments are resolved before matching, in both directions.
    check tracked.destinationGrants("https://example.com/a/x/../b/z")
    check not tracked.destinationGrants("http://h.test:8080/x/../y")
    check not tracked.destinationGrants("https://example.com/a/b/../../etc")
    # A destination ending in "/" grants what is under it, not itself bare.
    check tracked.destinationGrants("http://h.test:8080/x/y")
    check not tracked.destinationGrants("http://h.test:8080/x")
    check not tracked.destinationGrants("http://h.test/x/y")
    # An empty path grants the whole origin; another host gets nothing.
    check tracked.destinationGrants("https://only.host/anything/at/all")
    check not tracked.destinationGrants("https://other.host/")
    check not tracked.destinationGrants("https://sub.only.host/")
    # A reserved percent-encoding is compared as written, hex digits
    # upper-cased; an unreserved one is decoded, so encoded dot segments
    # cannot climb out of a prefix.
    check @["https://e.test/a%2fb"].destinationGrants("https://e.test/a%2Fb/c")
    check not @["https://e.test/a/b"].destinationGrants("https://e.test/a%2Fb")
    check @["https://e.test/a/b"].destinationGrants("https://e.test/a/%62/c")
    check not tracked.destinationGrants(
      "https://example.com/a/b/%2E%2E/%2e%2E/etc")
    check not tracked.destinationGrants("https://example.com/a/b\\..\\etc")
    # A CONNECT tunnel shows host and port: the path no longer narrows.
    check tracked.destinationGrants("https://example.com/elsewhere",
      pathVisible = false)
    check not tracked.destinationGrants("https://example.com:8443/",
      pathVisible = false)
    # Nothing is granted by local or delegated destinations, or to a URL
    # that is not http(s).
    check not @["/var/mirror", "nix://path:/x"].destinationGrants(
      "https://example.com/")
    check not tracked.destinationGrants("ftp://example.com/a/b")
    check not newSeq[string]().destinationGrants("https://example.com/")

    check destinationKind("https://[::1]:8443/p") == ndkNetwork
    check destinationKind("/var/mirror") == ndkLocal
    check destinationKind("file:///srv/mirror/") == ndkLocal
    check destinationKind("nix://path:/flake") == ndkDelegated
    check destinationKind("scoop://main/git") == ndkDelegated
    for bad in ["", "git://host/repo", "https://user@host/", "https://host/?q",
                "https://host/#f", "https://host:0/", "https://host:65536/",
                "https:///path"]:
      checkpoint bad
      check destinationKind(bad) == ndkInvalid

    check normalizedUrl("HTTPS://Example.COM:443/a/./b/../c?x#y") ==
      "https://example.com/a/c"
    check normalizedUrl("http://h.test:8080") == "http://h.test:8080/"
    check normalizedUrl("ftp://h.test/") == ""
    check normalizedUrl("http://h.test/a/b/%2E%2E/c") == "http://h.test/a/c"
    check requestTarget("http://h.test/a/./%62/../c?x=1&y=%2F#frag") ==
      "/a/c?x=1&y=%2F"
    check requestTarget("http://h.test") == "/"
    check requestTarget("http://h.test/a\\b") == ""

  let narrow = ["https://e.test/a/b", "https://e.test/a/b/"]
  let origins = ["https://e.test", "https://e.test/"]

  proc granted(destinations: openArray[string];
               behind: openArray[string]): seq[string] =
    ## What of ``behind`` one of ``destinations`` grants behind `/a/b/`.
    for destination in destinations:
      for rest in behind:
        if @[destination].destinationGrants("https://e.test/a/b/" & rest):
          result.add rest

  test "an encoded slash behind a path is refused":
    check granted(narrow, ["..%2F..%2Fc", "..%2f..%2fc", "x%2Fy"]).len == 0

  test "an encoded backslash behind a path is refused":
    check granted(narrow, ["..%5C..%5Cc", "..%5c..%5cc", "x%5Cy"]).len == 0

  test "an encoded percent sign behind a path is refused":
    # A server that decodes twice reads "%252F" as "/".
    check granted(narrow, ["..%252F..%252Fc", "..%255C..%255Cc",
      "100%25"]).len == 0

  test "a semicolon behind a path is refused":
    # Some servers end a segment's name there: "..;" is then "..".
    check granted(narrow, ["..;/..;/c", "c;v=1"]).len == 0

  test "encoded non-ASCII behind a path is refused":
    # U+FF0F, the fullwidth solidus, becomes "/" under NFKC normalization.
    check granted(narrow, ["..%EF%BC%8F..%ef%bc%8Fc", "caf%C3%A9"]).len == 0

  test "an encoded control character behind a path is refused":
    # A server may cut a segment there, or trim it off.
    for value in 0 .. 0x7F:
      if value > 0x1F and value != 0x7F: continue
      let encoded = "%" & toHex(value, 2)
      checkpoint encoded
      check granted(narrow, ["x" & encoded & "y", ".." & encoded & "/c",
        ("c/z" & encoded).toLowerAscii]).len == 0

  test "a dot segment with an encoded character behind it is refused":
    # A server that trims or cuts there reads "." or "..".
    for encoded in ["%20", "%3F", "%23", "%3f", "%22", "%7C"]:
      checkpoint encoded
      check granted(narrow, [".." & encoded, "." & encoded,
        ".." & encoded & "/c", "c/.." & encoded & "x/d", "%2E." & encoded,
        "%2e%2E" & encoded]).len == 0
      # The same in a segment that normalization drops.
      check granted(narrow, [".." & encoded & "/../c",
        "%2e%2E" & encoded & "/../c"]).len == 0
    # Elsewhere in a segment these characters stay allowed, and so is a name
    # that begins with dots and goes on with an ordinary character.
    let allowed = ["a%20b", "c%3Fd%23e", "x..%20", "...%20", "..x%20",
      "..%41%20", ".hidden%20file", "..%41%20/../c"]
    check granted(narrow, allowed).len == narrow.len * allowed.len

  test "a dot segment with blanks or a plus around it is refused":
    # A server that trims a segment reads "." or "..", and one that decodes
    # "+" as in a form reads a blank there. One that also cuts at a special
    # character reads them in the last seven.
    for rest in ["%20..", "..+", "+..", "%20.", "+.", ".+", "%20..%20",
        "+%20..", "..+%20", "%2B..", "..%2b", "%20%2e%2E", "%2E.+", "+../c",
        "c/..+/d", "c/%20..", "..+/../c", "%20../../c", "..+x", ".+.x",
        "+..%3Fx", "..+%3Fx", "+.%23x/c", "%20..%3Fx/../c", "c/..+%3Fx/../d"]:
      let by = granted(narrow, [rest]).len
      checkpoint rest & " granted by " & $by
      check by == 0
    # A plus or a blank elsewhere is part of a name.
    for rest in ["g++-13.tar", "+", "%20", "a+b", "...+", "+...", "x+..",
        "+..x", "+.x%3F", "+...%3F", "c++/..x+", "g++-13.tar/../c"]:
      let by = granted(narrow, [rest]).len
      checkpoint rest & " granted by " & $by
      check by == narrow.len

  test "the path as written is checked too":
    # Removing the dot segment takes the "x%2F" with it; a server that
    # decodes first sees one separator more.
    check granted(narrow, ["x%2F/../c", "x;/../c"]).len == 0
    # So does one that is dropped before the prefix ends: decoded first,
    # "/a/..%2Fz/../b/c" is "/b/c".
    for path in ["/a/x%2F/../b/c", "/a/..%2Fz/../b/c", "/a/..;/../b/c",
                 "/z;/../a/b/c"]:
      checkpoint path
      for destination in narrow:
        check not @[destination].destinationGrants("https://e.test" & path)
    # Dot segments alone are no reason to refuse.
    check @[narrow[0]].destinationGrants("https://e.test/a/x/../b/./c")
    # A prefix that is spelled differently ends at the same segment.
    check @[narrow[0]].destinationGrants("https://e.test/%61/b/c")
    check not @[narrow[0]].destinationGrants("https://e.test/%61/b/c%2Fd")

  test "an ill-formed encoding of non-ASCII is unparsable":
    # A lenient decoder reads the overlong "%C0%AF" as "/".
    for bad in ["%C0%AF", "%E0%80%AF", "%F0%80%80%AF", "%C3", "%C3x", "%80",
                "%ED%A0%80", "%F4%90%80%80", "%F5%80%80%80", "%C3%28"]:
      checkpoint bad
      check normalizedUrl("https://e.test/" & bad) == ""
      check not @[origins[0]].destinationGrants("https://e.test/" & bad)

  test "what a destination names itself, and other characters, stay granted":
    check @["https://e.test/a%2fb;v=1/c%25/caf%C3%A9"].destinationGrants(
      "https://e.test/a%2Fb;v=1/c%25/caf%c3%a9/d")
    # The last three are of two, three and four bytes.
    for origin in origins:
      check @[origin].destinationGrants(
        "https://e.test/x%2Fy;v=1/%5C%25/%C3%A9%E2%82%AC%F0%9F%98%80")
    for destination in narrow:
      check @[destination].destinationGrants("https://e.test/a/b/c%20d%3Fe+f")
      # The query is no part of the path.
      check @[destination].destinationGrants(
        "https://e.test/a/b/c?x=%2F;y=%25%5C%C3%A9")
