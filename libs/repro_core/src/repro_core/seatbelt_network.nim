## Seatbelt (the macOS sandbox) rules for the network dimension of a build
## action.
##
## One builder for every Seatbelt profile that confines the network: the
## engine's profile for a `netDenied` action on macOS, and the floor and
## egress layers of the execution lease's profile. Keeping the rules in one
## place means the two cannot drift.
##
## The profile language (SBPL) gives a later rule precedence over an earlier
## one, so each rule here is a broad deny followed by its narrow re-allows.
## Apple does not document SBPL; the forms used are the ones the system's
## own profiles under `/System/Library/Sandbox/Profiles` use, and the macOS
## test runs each under `sandbox-exec`.
##
## What a `netDenied` profile closes, and why each rule is there:
##
## * unix-socket connects, except beneath the action's own writable
##   directories (where only it can bind one) and the exempt endpoints: a
##   local daemon reached over a pathname socket can reach the network on
##   the action's behalf;
## * every IP connect, loopback included: Seatbelt cannot tell a listener the
##   action bound on loopback from a host service on the same address (a
##   local proxy, a daemon on `localhost`);
## * binding and inbound connections beyond loopback, so the action cannot
##   listen where another host reaches it;
## * the Mach services that reach the network or run code outside the
##   sandbox on the action's behalf, mDNSResponder (name resolution) first.

import std/strutils

const NetDeniedMachServices* = [
  "com.apple.dnssd.service",
    # mDNSResponder: name resolution goes through it, so leaving it open
    # lets DNS out (threat model G8).
  "com.apple.coreservices.launchservicesd",
    # LaunchServices: `open` asks it to launch an application outside the
    # sandbox.
  "com.apple.coreservices.appleevents",
    # AppleEvents: `osascript` drives another application outside the
    # sandbox.
  "com.apple.lsd.mapdb",
    # LaunchServices' database. Measured on macOS 26.5.1 (2026-12-18):
    # `open -a` launches an application outside the sandbox unless this is
    # denied; denying `launchservicesd`, `lsd.open`, `lsd.openurl` or
    # `lsd.xpc` does not stop it. With it denied, 13 of 13 toolchain checks
    # (xcrun, clang, cc, ld, swiftc, nim, git, make, xcodebuild) pass.
]
  ## The Mach services a `netDenied` profile denies by default, measured
  ## against the toolchains on macOS 26.5.1 (Sandbox-And-Monitoring, SRE-M3
  ## position M3-a). `launchctl submit` is refused under the profile without
  ## a rule of its own. Whether the AppleEvents deny refuses `osascript` is
  ## not settled: on the measuring host it waited on the system's
  ## automation-consent prompt.

proc sbplQuote*(s: string): string =
  ## `s` as an SBPL string literal: in double quotes, with every double
  ## quote and backslash escaped.
  result = "\""
  for ch in s:
    if ch == '"' or ch == '\\': result.add('\\')
    result.add(ch)
  result.add('"')

proc seatbeltUnixSocketDeny*(tag: string): string =
  ## Deny every connect to a unix socket. `tag` is the rule's modifier, such
  ## as `(with message "…")`, which names the action in the kernel's report.
  "(deny network-outbound (remote unix-socket) " & tag & ")\n"

proc seatbeltIpEgressDeny*(tag: string; loopbackPorts: openArray[int]): string =
  ## Deny every IP connect, then re-allow `localhost:<port>` for each of
  ## `loopbackPorts`: the execution lease's forwarders. The engine's
  ## `netDenied` profile passes none.
  result = "(deny network-outbound (remote ip) " & tag & ")\n"
  for port in loopbackPorts:
    result.add("(allow network-outbound (remote ip \"localhost:" & $port &
      "\"))\n")

proc seatbeltNetDeniedProfile*(tag: string; ownDirs, exemptSockets,
                               machDenies: openArray[string];
                               supervisorDirs: openArray[string] = []):
                               string =
  ## The whole Seatbelt profile for a `netDenied` action. It starts from
  ## `(allow default)`: it confines the network only, and the action's
  ## filesystem is the monitor's concern. `ownDirs` are the action's own
  ## writable directories (a unix socket beneath one is the action's own),
  ## `exemptSockets` the exempt endpoints' socket paths (the blessed harness
  ## endpoint and RunQuota), and `machDenies` the Mach services to deny
  ## (`NetDeniedMachServices` by default). `supervisorDirs` are directories
  ## only the supervisor writes (its report and failure note): the action
  ## may not write beneath them, so it cannot rewrite what the supervisor
  ## says of it. Paths must be resolved, since Seatbelt matches resolved
  ## paths (`/tmp` is `/private/tmp`).
  result = "(version 1)\n(allow default)\n"
  if supervisorDirs.len > 0:
    result.add("; the supervisor's own directories: the action may not write there\n")
  for d in supervisorDirs:
    result.add("(deny file-write* (subpath " & sbplQuote(d) & "))\n")
  result.add("; netDenied: no unix-socket peer but the action's own and the exempt endpoints\n")
  result.add(seatbeltUnixSocketDeny(tag))
  for d in ownDirs:
    result.add("(allow network-outbound (remote unix-socket (subpath " &
      sbplQuote(d) & ")))\n")
  for s in exemptSockets:
    result.add("(allow network-outbound (remote unix-socket (path-literal " &
      sbplQuote(s) & ")))\n")
  result.add("; netDenied: no IP destination, loopback included\n")
  result.add(seatbeltIpEgressDeny(tag, []))
  result.add("; netDenied: listen and accept on loopback only\n")
  result.add("(deny network-bind (local ip \"*:*\") " & tag & ")\n")
  result.add("(allow network-bind (local ip \"localhost:*\"))\n")
  result.add("(deny network-inbound (local ip \"*:*\") " & tag & ")\n")
  result.add("(allow network-inbound (local ip \"localhost:*\"))\n")
  if machDenies.len > 0:
    result.add("; netDenied: no Mach service that reaches the network for the action\n")
  for svc in machDenies:
    result.add("(deny mach-lookup (global-name " & sbplQuote(svc) & ") " &
      tag & ")\n")
