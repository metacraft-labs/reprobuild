## The tracked-destination rule of a `netFetch` action.
##
## Sandbox-And-Monitoring.md, "Run-time `netFetch` destinations as evidence
## (SRE-M2)". The rule itself is ``net_destinations.c``, which the network
## supervisor's egress proxy compiles too, so the engine's own fetchers and
## the proxy decide every request the same way. This module is the Nim face
## of it: the kind of a destination string (for the graph audit), whether a
## requested URL is granted, and the URL's normalized spelling (what the
## evidence records).

{.compile: "../../c/net_destinations.c".}

type
  NetDestinationKind* = enum
    ndkInvalid
      ## Not a destination the spec defines; the graph audit refuses it.
    ndkNetwork
      ## An absolute ``http`` or ``https`` URL, matched by this module.
    ndkLocal
      ## An absolute path or a ``file://`` URL: a mirror on this host's
      ## filesystem, read as a file and governed by the path dimension.
    ndkDelegated
      ## ``nix://`` or ``scoop://``: a foreign provisioner whose own policy
      ## governs what it fetches; what it reports is recorded, not matched.

proc cDestKind(dest: cstring): cint
  {.importc: "repro_net_dest_kind", cdecl.}
proc cDestMatches(dests: cstringArray; n: cint; url: cstring;
                  pathVisible: cint): cint
  {.importc: "repro_net_dest_matches", cdecl.}
proc cUrlNormalize(url: cstring; outp: cstring; cap: csize_t): cint
  {.importc: "repro_net_url_normalize", cdecl.}
proc cHostIsLiteral(dest: cstring): cint
  {.importc: "repro_net_dest_host_is_literal", cdecl.}
proc cRequestTarget(url: cstring; outp: cstring; cap: csize_t): cint
  {.importc: "repro_net_url_request_target", cdecl.}

proc destinationKind*(dest: string): NetDestinationKind =
  ## The kind of the tracked destination ``dest``.
  case cDestKind(dest.cstring)
  of 1: ndkNetwork
  of 2: ndkLocal
  of 3: ndkDelegated
  else: ndkInvalid

proc destinationGrants*(tracked: openArray[string]; url: string;
                        pathVisible = true): bool =
  ## Whether some network destination of ``tracked`` grants a request for
  ## ``url``. ``pathVisible = false`` compares scheme, host and port only:
  ## what a ``CONNECT`` tunnel shows. Local and delegated destinations
  ## grant nothing here, and an unparsable URL is never granted.
  if tracked.len == 0:
    return false
  let arr = allocCStringArray(tracked)
  defer: deallocCStringArray(arr)
  cDestMatches(arr, cint(tracked.len), url.cstring,
    cint(if pathVisible: 1 else: 0)) == 1

proc normalizedUrl*(url: string): string =
  ## ``url`` as the evidence records it: lower-case scheme and host, the
  ## port only when it is not the scheme's default, the path with its dot
  ## segments removed, no query or fragment. "" when ``url`` is not an
  ## absolute ``http`` or ``https`` URL.
  var buf = newString(url.len + 64)
  if cUrlNormalize(url.cstring, buf.cstring, csize_t(buf.len)) == 1:
    result = $buf.cstring

proc requestTarget*(url: string): string =
  ## The origin-form request target a forwarding proxy sends for ``url``:
  ## its normalized path, then its query as written; "" when ``url`` is not
  ## an absolute ``http`` or ``https`` URL.
  var buf = newString(url.len + 64)
  if cRequestTarget(url.cstring, buf.cstring, csize_t(buf.len)) == 1:
    result = $buf.cstring

proc destinationHostIsLiteral*(dest: string): bool =
  ## Whether the network destination ``dest`` names an IP address (or a
  ## numeric spelling the resolver reads as one) rather than a host name.
  cHostIsLiteral(dest.cstring) == 1
