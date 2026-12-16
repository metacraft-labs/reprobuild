## The tracked-destination rule of a `netFetch` action.
##
## Sandbox-And-Monitoring.md, "Run-time `netFetch` destinations as evidence
## (SRE-M2)": a network destination is an absolute http or https URL matched
## by scheme, host (ASCII lower case, a trailing dot removed, no wildcards),
## port (the scheme's default when none is written) and a path prefix at a
## segment boundary, after percent-encoded unreserved characters are decoded
## (so `%2E%2E` is `..`), the remaining percent-encoding hex digits are
## upper-cased and dot segments are removed; a backslash makes a URL
## unparsable; a CONNECT tunnel shows host and port only. Local and
## delegated destinations are never matched, and anything else is invalid.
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

import std/unittest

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
