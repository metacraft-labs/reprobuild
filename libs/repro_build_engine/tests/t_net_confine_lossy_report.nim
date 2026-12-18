## The macOS side of run-time `netDenied` enforcement, on every platform:
## reading a kernel deny line from `log stream`, and the report the macOS
## supervisor writes, read back by the engine's own parser.
##
## Sandbox-And-Monitoring.md, "Run-time `netDenied` on macOS and Windows
## (SRE-M3)", "Mechanism (macOS)". The lines below are verbatim from
## `log stream --style compact` on macOS 26.5.1 (m3, 2026-12-18).
##
## Falsifying mutation: the parser treating `enforced-lossy` as `enforced`
## (the lossy case's kind check fails); `parseSandboxDenyLine` keeping the
## trailing `(` of the process name (the process check fails).
##
## NO MOCKS: pure functions over strings.

import std/[options, strutils, unittest]

import repro_build_engine/net_confine

const
  TcpLine = "2026-12-18 15:58:14.435 E  kernel[0:23f93381] (Sandbox) " &
    "Sandbox: curl(88604) deny(1) network-outbound remote:*:8765"
  MachLine = "2026-12-18 12:41:26.899 E  kernel[0:23c18843] (Sandbox) " &
    "Sandbox: open(59415) deny(1) mach-lookup com.apple.lsd.mapdb"
  UnixLine = "2026-12-18 12:41:27.001 E  kernel[0:23c18850] (Sandbox) " &
    "Sandbox: dscacheutil(59500) deny(1) network-outbound " &
    "/private/var/run/mDNSResponder"

suite "the macOS netDenied report":
  test "a kernel deny line is read into its process, pid, operation and target":
    let t = parseSandboxDenyLine(TcpLine)
    require t.isSome
    check t.get.process == "curl"
    check t.get.pid == 88604
    check t.get.operation == "network-outbound"
    check t.get.target == "remote:*:8765"
    let m = parseSandboxDenyLine(MachLine)
    require m.isSome
    check m.get.operation == "mach-lookup"
    check m.get.target == "com.apple.lsd.mapdb"
    let u = parseSandboxDenyLine(UnixLine)
    require u.isSome
    check u.get.target == "/private/var/run/mDNSResponder"

  test "a process name with parentheses keeps them":
    let p = parseSandboxDenyLine("(Sandbox) Sandbox: a(b)c(42) deny(1) " &
      "network-outbound remote:*:1")
    require p.isSome
    check p.get.process == "a(b)c"
    check p.get.pid == 42

  test "lines that are not denials are none":
    check parseSandboxDenyLine("Filtering the log data using " &
      "\"composedMessage CONTAINS \"x\"\"").isNone
    check parseSandboxDenyLine("").isNone
    check parseSandboxDenyLine("Sandbox: curl(x) deny(1) network-outbound").isNone

  test "the lossy report reads back as enforced-lossy with its refusals":
    let d = parseSandboxDenyLine(TcpLine).get
    let report = parseNetDeniedReport(netDeniedLossyReport([d]))
    check report.kind == ndrEnforcedLossy
    require report.refusals.len == 1
    check report.refusals[0].call == "network-outbound"
    check report.refusals[0].destination == "remote:*:8765"
    check report.refusals[0].pid == 88604
    check report.refusals[0].executable == "curl"
    # The engine's build error names the denial.
    check "network-outbound to remote:*:8765 by curl" in
      netDeniedFailureReason(report, newSeq[string]())

  test "a lossy report with no denials is enforced-lossy and fails nothing":
    let report = parseNetDeniedReport(netDeniedLossyReport(newSeq[SandboxDeny]()))
    check report.kind == ndrEnforcedLossy
    check report.refusals.len == 0
    check netDeniedFailureReason(report, newSeq[string]()) == ""

  test "a profile that could not be applied reads back as unenforced":
    let report = parseNetDeniedReport(netDeniedLossyReport(newSeq[SandboxDeny](),
      "the Seatbelt profile was refused: bad\tthing"))
    check report.kind == ndrUnenforced
    check "bad thing" in report.cause

  test "a lossy report without its end line is incomplete, never enforced":
    var text = netDeniedLossyReport(newSeq[SandboxDeny]())
    text = text[0 ..< text.find("end\n")]
    check parseNetDeniedReport(text).kind == ndrIncomplete
