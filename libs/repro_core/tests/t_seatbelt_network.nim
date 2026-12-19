## The Seatbelt network rules (`repro_core/seatbelt_network`): the one
## builder the engine's macOS `netDenied` profile and the execution lease's
## floor and egress layers share, so the two cannot drift.
##
## Sandbox-And-Monitoring, "Run-time `netDenied` on macOS and Windows
## (SRE-M3)", position M3-a: every unix-socket connect is denied except
## beneath the action's own writable directories and the exempt endpoints;
## every IP connect is denied, loopback included (Seatbelt cannot tell the
## action's own listener from a host service on the same address); binding
## and inbound connections are allowed on loopback only; the Mach services
## that reach the network for the action are denied.
##
## These cases check the SBPL text the builder emits, on every platform.
## Whether macOS enforces it is `test_sam_macos_netdenied_seatbelt_refuses_ip_unix_and_dns`,
## which runs the profile under `sandbox-exec` on a macOS host.
##
## NO MOCKS: pure functions over strings.

import std/[strutils, unittest]

import repro_core/seatbelt_network

const Tag = "(with message \"repro-net-a1\")"

proc indexOfLine(profile, line: string): int =
  ## The line number of `line` in `profile`, or -1.
  var i = 0
  for l in profile.splitLines:
    if l == line: return i
    inc i
  -1

suite "Seatbelt network rules":
  test "a string is quoted for SBPL, its quotes and backslashes escaped":
    check sbplQuote("/a b") == "\"/a b\""
    check sbplQuote("a\"b\\c") == "\"a\\\"b\\\\c\""

  test "the lease's floor and egress layers come from the shared builder":
    check seatbeltUnixSocketDeny(Tag) ==
      "(deny network-outbound (remote unix-socket) " & Tag & ")\n"
    check seatbeltIpEgressDeny(Tag, []) ==
      "(deny network-outbound (remote ip) " & Tag & ")\n"
    check seatbeltIpEgressDeny(Tag, [5000, 5001]) ==
      "(deny network-outbound (remote ip) " & Tag & ")\n" &
      "(allow network-outbound (remote ip \"localhost:5000\"))\n" &
      "(allow network-outbound (remote ip \"localhost:5001\"))\n"

  test "a netDenied profile denies IP, loopback included, with no re-allow":
    let p = seatbeltNetDeniedProfile(Tag, ownDirs = ["/w/out"],
      exemptSockets = ["/run/rq.sock"], machDenies = ["com.apple.dnssd.service"])
    check p.startsWith("(version 1)\n(allow default)\n")
    check ("(deny network-outbound (remote ip) " & Tag & ")") in p
    # Nothing re-allows an IP destination: the engine has no forwarders, and
    # a loopback re-allow would reach a host service on localhost.
    check "(allow network-outbound (remote ip" notin p

  test "a netDenied profile re-allows unix sockets only beneath its own directories and the exempt endpoints":
    let p = seatbeltNetDeniedProfile(Tag, ownDirs = ["/w/out", "/w/tmp"],
      exemptSockets = ["/run/rq.sock"], machDenies = [])
    let deny = p.indexOfLine("(deny network-outbound (remote unix-socket) " & Tag & ")")
    check deny >= 0
    for allowed in ["(allow network-outbound (remote unix-socket (subpath \"/w/out\")))",
        "(allow network-outbound (remote unix-socket (subpath \"/w/tmp\")))",
        "(allow network-outbound (remote unix-socket (path-literal \"/run/rq.sock\")))"]:
      let at = p.indexOfLine(allowed)
      checkpoint allowed
      check at > deny  # Seatbelt gives the later rule precedence.
    var allows = 0
    for l in p.splitLines:
      if l.startsWith("(allow network-outbound (remote unix-socket"): inc allows
    check allows == 3

  test "a netDenied profile listens and accepts on loopback only":
    let p = seatbeltNetDeniedProfile(Tag, ownDirs = [], exemptSockets = [],
      machDenies = [])
    for (deny, allow) in [
        ("(deny network-bind (local ip \"*:*\") " & Tag & ")",
         "(allow network-bind (local ip \"localhost:*\"))"),
        ("(deny network-inbound (local ip \"*:*\") " & Tag & ")",
         "(allow network-inbound (local ip \"localhost:*\"))")]:
      checkpoint deny
      check p.indexOfLine(deny) >= 0
      check p.indexOfLine(allow) > p.indexOfLine(deny)

  test "a netDenied profile denies each Mach service it is given":
    let p = seatbeltNetDeniedProfile(Tag, ownDirs = [], exemptSockets = [],
      machDenies = ["com.apple.dnssd.service", "com.apple.coreservices.appleevents"])
    for svc in ["com.apple.dnssd.service", "com.apple.coreservices.appleevents"]:
      check p.indexOfLine("(deny mach-lookup (global-name " & sbplQuote(svc) &
        ") " & Tag & ")") >= 0

  test "the default Mach deny list names mDNSResponder and LaunchServices' database":
    # Name resolution goes through mDNSResponder, so a profile that leaves
    # it open lets DNS out (threat model G8).
    check "com.apple.dnssd.service" in NetDeniedMachServices
    # Measured on macOS 26.5.1: `open -a` launches an application outside
    # the sandbox unless `com.apple.lsd.mapdb` is denied; denying
    # `launchservicesd`, `lsd.open`, `lsd.openurl` or `lsd.xpc` does not
    # stop it. A launched application reaches the network for the action.
    check "com.apple.lsd.mapdb" in NetDeniedMachServices

  test "a netDenied profile denies writes beneath the supervisor's directories":
    # The supervisor's report says how the action was confined; an action
    # that could write it could raise its own level (SRE-M3). Nothing in the
    # profile re-allows a write there.
    # Falsifying mutation: dropping the `supervisorDirs` loop (no deny line).
    let p = seatbeltNetDeniedProfile(Tag, ownDirs = ["/w/out"],
      exemptSockets = [], machDenies = [],
      supervisorDirs = ["/w/cache/x.net-denied.d"])
    check p.indexOfLine(
      "(deny file-write* (subpath \"/w/cache/x.net-denied.d\"))") >= 0
    check "(allow file-write" notin p
    let none = seatbeltNetDeniedProfile(Tag, ownDirs = [], exemptSockets = [],
      machDenies = [])
    check "file-write" notin none
