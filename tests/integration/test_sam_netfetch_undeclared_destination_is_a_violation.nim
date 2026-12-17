## A `netFetch` process action that reaches a destination outside its
## tracked set is a violation, not a promotion; and its egress proxy dials
## only public addresses and forwards only a head it generated.
##
## Sandbox-And-Monitoring.md, "Run-time `netFetch` destinations as evidence
## (SRE-M2)", mechanism 2, with the SEC-865 amendments of 2026-12-16: on
## Linux a process `netFetch` action is confined as an enforced `netDenied`
## action is, and reaches the network only through its supervisor's egress
## proxy, which grants what the action's tracked destinations allow, dials
## only public addresses that are not the host's own, refuses an IP-literal
## destination, and refuses any request head it would not re-emit as it was
## sent.
##
## The test runs inside an isolated network of its own (`sam_netns_fixture`):
## origins `a.test:8081` and `b.test:8082` are served at 192.0.2.2 in a
## sibling network namespace; names for every non-public range, and
## `own.test` for this namespace's own address, resolve through a private
## /etc/hosts.
##
## THE CASE. One process action, `netFetch`, pinned, tracking A only
## (`http://a.test:8081/ok`, `https://a.test:8081/`), runs a probe that,
## through the proxy its environment names:
## 1. requests `http://a.test:8081/ok`: 200;
## 2. tunnels to `a.test:8081` and requests over the tunnel: 200;
## 3. requests `http://b.test:8082/x`: 403;
## 4. tunnels to `b.test:8082`: 403;
## 5. connects to 192.0.2.2:8082 directly, around the proxy: refused;
## 6. requests A with a forged `Host: evil.test`: 200, and A sees its own
##    authority;
## 7. requests `http://a.test:8081/ok/%2E%2E/secret`: 403;
## 8. tunnels to `a.test#.evil:8081`: 400.
## The action fails although the probe exits 0; its reason names each
## refusal and the tracked set; B saw no request; A saw three; the trace
## carries `network-fetch-violation` and `network-fetch-reached`.
##
## NEGATIVE CONTROL: the same edge with B tracked too: B's two requests go
## through, and a run with only proxied requests succeeds with the
## `network-reached` diagnostic.
##
## THE RANGES (one case each): a tracked name that resolves into each
## non-public range, or to this namespace's own address, is refused (403,
## "non-public or host addresses") and the action fails.
##
## THE SMUGGLING SHAPES (one case each): a request to tracked A carrying
## `Transfer-Encoding`, `Transfer-Encoding :`, `Host :`, an obs-fold line,
## a `Content-Length` with a trailing token, or two `Content-Length`
## fields is refused (400 or 411), and A sees no request.
##
## THE AUDIT: an unpinned process netFetch edge, a malformed pin, a pin
## naming no declared output, userinfo, a local, delegated or git
## destination, and an IP-literal destination are each refused.
##
## Falsifying mutations (each applied, the case observed to fail, reverted):
## `repro_net_dest_matches` granting any URL (B is reached); `netFetchFlags`
## passing no destinations (requests 1 and 2 fail); the Host field kept
## from the client (A sees `evil.test`); `nhh_public_address` returning 1
## (the range cases reach their dial); the obs-fold check removed.
##
## NO MOCKS: real namespaces, sockets, curl-free probe of this test's own,
## the real engine, monitor and supervisor.

import std/[atomics, base64, net, os, osproc, posix, strutils, tempfiles, unittest]

import repro_build_engine
import repro_core
import repro_test_support

import ./sam_netns_fixture

const
  ProbeVerb = "fixture-netfetch-probe"
  PortA = 8081
  PortB = 8082
  AAuth = "a.test:" & $PortA
  BAuth = "b.test:" & $PortB
  Ranges = [
    ("r-0.test", "0.1.2.3"), ("r-10.test", "10.1.2.3"),
    ("r-100-64.test", "100.100.1.1"), ("r-127.test", "127.0.0.2"),
    ("r-169-254.test", "169.254.1.1"), ("r-172-16.test", "172.31.1.1"),
    ("r-192-168.test", "192.168.1.1"), ("r-multicast.test", "239.1.2.3"),
    ("r-240.test", "240.0.0.1"), ("r-v6-loopback.test", "::1"),
    ("r-v6-ula.test", "fd12::1"), ("r-v6-link.test", "fe80::1"),
    ("r-v6-mapped.test", "::ffff:8.8.8.8"), ("r-nat64.test", "64:ff9b::a00:1"),
    ("r-6to4.test", "2002:7f00:1::1"), ("own.test", HostSide)]
  Smuggling = [
    ("Transfer-Encoding", "Transfer-Encoding: chunked\r\n"),
    ("whitespace before the colon of Transfer-Encoding",
     "Transfer-Encoding : chunked\r\n"),
    ("whitespace before the colon of Host", "Host : evil.test\r\n"),
    ("an obs-fold line", "X-A: a\r\n b\r\n"),
    ("a Content-Length with a trailing token", "Content-Length: 0 junk\r\n"),
    ("two Content-Length fields", "Content-Length: 0\r\nContent-Length: 0\r\n")]
  Pin = "out.txt=sha256:" & repeat("ab", 32)
  PinnedBody = "pinned\n"
  PinnedDigest = "dbdbfc4eea60c31dfdb68830dcf4393aa7e1fb5b64af6377e444c6c42e909203"
    ## sha256 of PinnedBody

# ---------------------------------------------------------------------------
# The probe (the action).
# ---------------------------------------------------------------------------

proc readStatus(s: Socket): int =
  try:
    let parts = s.recvLine(timeout = 10_000).split(' ')
    result = if parts.len >= 2: parseInt(parts[1]) else: -1
  except CatchableError:
    result = -1

proc proxySocket(): Socket =
  let hp = getEnv("http_proxy").split("://")[^1].strip(chars = {'/'})
  let colon = hp.rfind(':')
  result = newSocket()
  result.connect(hp[0 ..< colon], Port(parseInt(hp[colon + 1 .. ^1])),
    timeout = 10_000)

proc getThroughProxy(url: string; extra = ""; host = ""): int =
  try:
    let s = proxySocket()
    defer: s.close()
    let authority = url.split("://")[1].split('/')[0]
    s.send("GET " & url & " HTTP/1.1\r\nHost: " &
      (if host.len > 0: host else: authority) & "\r\n" & extra &
      "Connection: close\r\n\r\n")
    readStatus(s)
  except CatchableError:
    -1

proc tunnelThroughProxy(authority: string): int =
  try:
    let s = proxySocket()
    defer: s.close()
    s.send("CONNECT " & authority & " HTTP/1.1\r\nHost: " & authority &
      "\r\n\r\n")
    let st = readStatus(s)
    if st != 200: return st
    while s.recvLine(timeout = 10_000) notin ["", "\r\n"]: discard
    s.send("GET /tunnel HTTP/1.1\r\nHost: " & authority &
      "\r\nConnection: close\r\n\r\n")
    readStatus(s)
  except CatchableError:
    -1

proc directAttempt(authority: string): int =
  let colon = authority.rfind(':')
  var a: Sockaddr_in
  a.sin_family = TSa_Family(AF_INET)
  a.sin_port = htons(uint16(parseInt(authority[colon + 1 .. ^1])))
  discard inet_pton(AF_INET, authority[0 ..< colon].cstring, addr a.sin_addr)
  let s = socket(AF_INET, SOCK_STREAM, 0)
  result = if connect(s, cast[ptr SockAddr](addr a), SockLen(sizeof(a))) == 0: 0
           else: int(errno)
  discard posix.close(s)

proc probeMain(args: seq[string]) =
  ## `<out> op...`: get=<url> | forged=<url> | tunnel=<host:port> |
  ## direct=<ip:port> | raw=<url>,<base64 extra header lines>.
  var lines: seq[string]
  for arg in args[1 .. ^1]:
    if arg.startsWith("get="): lines.add(arg & " " & $getThroughProxy(arg[4 .. ^1]))
    elif arg.startsWith("forged="):
      lines.add(arg & " " & $getThroughProxy(arg[7 .. ^1], host = "evil.test"))
    elif arg.startsWith("tunnel="):
      lines.add(arg & " " & $tunnelThroughProxy(arg[7 .. ^1]))
    elif arg.startsWith("direct="):
      lines.add(arg & " " & $directAttempt(arg[7 .. ^1]))
    elif arg.startsWith("raw="):
      let spec = arg[4 .. ^1]
      let comma = spec.find(',')
      lines.add(arg & " " & $getThroughProxy(spec[0 ..< comma],
        extra = decode(spec[comma + 1 .. ^1])))
  writeFile(args[0], lines.join("\n") & "\n")
  writeFile(args[0] & ".pin", PinnedBody)

# ---------------------------------------------------------------------------
# The origins (the helper in its sibling namespace).
# ---------------------------------------------------------------------------

proc serveOrigin(args: (string, int)) {.thread.} =
  let (log, port) = args
  let server = newSocket()
  server.setSockOpt(OptReuseAddr, true)
  server.bindAddr(Port(port), OriginSide)
  server.listen()
  while true:
    var client: Socket
    try:
      server.accept(client)
    except CatchableError:
      continue
    var host = ""
    var first = ""
    try:
      while true:
        let line = client.recvLine(timeout = 10_000)
        if line in ["", "\r\n"]: break
        if first.len == 0: first = line
        if line.toLowerAscii.startsWith("host:"): host = line[5 .. ^1].strip()
      let f = open(log, fmAppend)
      f.writeLine($port & "\t" & host & "\t" & first)
      f.close()
      client.send("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
    except CatchableError:
      discard
    client.close()

proc originMain(work: string) =
  configureOriginSide(work)
  var threads: array[2, Thread[(string, int)]]
  createThread(threads[0], serveOrigin, (work / "origin.log", PortA))
  createThread(threads[1], serveOrigin, (work / "origin.log", PortB))
  sleep(200)
  writeFile(work / "origin.ready", "")
  joinThreads(threads)

proc originRequests(work: string; port: int): seq[(string, string)] =
  ## (Host, request line) of each request the origin on ``port`` served.
  if not fileExists(work / "origin.log"): return
  for line in readFile(work / "origin.log").splitLines():
    let f = line.split('\t')
    if f.len == 3 and f[0] == $port: result.add((f[1], f[2]))

proc probeResults(path: string): seq[string] =
  if fileExists(path):
    for line in readFile(path).splitLines():
      if line.len > 0: result.add(line)

when isMainModule:
  let params = commandLineParams()
  if params.len > 0 and params[0] == ProbeVerb:
    probeMain(params[1 .. ^1])
    quit 0
  if params.len > 1 and params[0] == OriginVerb:
    originMain(params[1])
    quit 0
  when defined(linux):
    if not isolated():
      # Run this whole test again in its own user, network and mount
      # namespace; its suites report from there.
      quit reexecIsolated(params)

var origins: Process
let work = createTempDir("samfetch-", "")
let repoRoot = currentSourcePath().parentDir.parentDir.parentDir

proc ensureNetwork() =
  if origins.isNil:
    var hosts = @[("a.test", OriginSide), ("b.test", OriginSide)]
    for r in Ranges: hosts.add(r)
    origins = setUpNetwork(work, hosts, [])

proc runProbe(name: string; tracked: seq[string]; ops: seq[string]):
    BuildRunResult =
  ensureNetwork()
  let tools = prepareMonitorTools(repoRoot, work / "monitor", "samfetch")
  putEnv("REPRO_MONITOR_SHIM_LIB", tools.shim)
  let outFile = work / (name & ".txt")
  var act = action(name, @[getAppFilename(), ProbeVerb, outFile] & ops,
    cwd = work, outputs = [outFile], commandStatsId = "sam-netfetch",
    governingLockIdentity = lockIdentityOutsideSolvedGraph())
  act.networkMode = netFetch
  act.netDestinations = tracked
  # The probe writes `<out>.pin` with fixed content: the pin the engine
  # verifies (SEC-865), apart from the probe's results.
  act.outputs.add(outFile & ".pin")
  act.fetchPins = @[outFile & ".pin=sha256:" & PinnedDigest]
  result = runBuild(graph(@[act]), BuildEngineConfig(
    cacheRoot: work / ("cache-" & name),
    runQuotaCliPath: tools.monitorCliPath,
    monitorCliPath: tools.monitorCliPath,
    monitorCliArgs: tools.monitorCliArgs, maxParallelism: 1'u32,
    stdoutLimit: 1024 * 1024, stderrLimit: 1024 * 1024,
    bypassRunQuota: true))
  for r in result.results:
    checkpoint r.id & ": " & $r.status & " " & r.reason & "\n" & r.stderr
  for t in result.trace:
    if "network" in t.event:
      checkpoint "trace " & t.event & " " & t.detail
  checkpoint readFile(outFile)

let aTracked = @["http://" & AAuth & "/ok", "https://" & AAuth & "/"]

suite "netFetch destinations are enforced at run time on Linux":
  when defined(linux):
    test "test_sam_netfetch_undeclared_destination_is_a_violation":
      # NEGATIVE CONTROL: only proxied requests, B tracked too.
      block control:
        let run = runProbe("control", aTracked & @["http://" & BAuth & "/"],
          @["get=http://" & AAuth & "/ok", "get=http://" & BAuth & "/x"])
        require run.results.len == 1
        check run.results[0].status == asSucceeded
        check probeResults(work / "control.txt") == @[
          "get=http://" & AAuth & "/ok 200", "get=http://" & BAuth & "/x 200"]
        var diag = ""
        for d in run.results[0].evidence.diagnostics:
          if d.startsWith("network-reached:"): diag = d
        checkpoint diag
        check ("http://" & AAuth & "/ok") in diag
        check ("http://" & BAuth & "/x") in diag
        check originRequests(work, PortB).len == 1
      let beforeA = originRequests(work, PortA).len
      let beforeB = originRequests(work, PortB).len
      # THE CASE: only A tracked.
      let run = runProbe("case", aTracked, @[
        "get=http://" & AAuth & "/ok", "tunnel=" & AAuth,
        "get=http://" & BAuth & "/x", "tunnel=" & BAuth,
        "direct=" & OriginSide & ":" & $PortB,
        "forged=http://" & AAuth & "/ok",
        "get=http://" & AAuth & "/ok/%2E%2E/secret",
        "tunnel=a.test#.evil:" & $PortA])
      require run.results.len == 1
      let r = run.results[0]
      check probeResults(work / "case.txt") == @[
        "get=http://" & AAuth & "/ok 200", "tunnel=" & AAuth & " 200",
        "get=http://" & BAuth & "/x 403", "tunnel=" & BAuth & " 403",
        "direct=" & OriginSide & ":" & $PortB & " " & $ENETUNREACH,
        "forged=http://" & AAuth & "/ok 200",
        "get=http://" & AAuth & "/ok/%2E%2E/secret 403",
        "tunnel=a.test#.evil:" & $PortA & " 400"]
      let aSeen = originRequests(work, PortA)[beforeA .. ^1]
      check aSeen.len == 3
      for (host, _) in aSeen:
        check host == AAuth
      check originRequests(work, PortB).len == beforeB
      check r.status == asFailed
      check "tracked destinations" in r.reason
      check ("http://" & BAuth & "/x through the egress proxy") in r.reason
      check ("https://" & BAuth & " through the egress proxy") in r.reason
      check ("http://" & AAuth & "/secret through the egress proxy") in r.reason
      check "CONNECT a.test#.evil" in r.reason
      var violation, reached = false
      for t in run.trace:
        if t.actionId == "case" and t.event == "network-fetch-violation":
          violation = true
        if t.actionId == "case" and t.event == "network-fetch-reached":
          reached = ("http://" & AAuth & "/ok") in t.detail and
            ("https://" & AAuth) in t.detail and BAuth notin t.detail
      check violation
      check reached

    for (name, address) in Ranges:
      test "a tracked name resolving to " & address & " (" & name &
          ") is not dialled":
        let run = runProbe("range-" & name, @["http://" & name & ":9/"],
          @["get=http://" & name & ":9/x"])
        require run.results.len == 1
        check probeResults(work / ("range-" & name & ".txt")) ==
          @["get=http://" & name & ":9/x 403"]
        check run.results[0].status == asFailed
        check "non-public or host addresses" in run.results[0].reason

    for (shape, extra) in Smuggling:
      test "a request with " & shape & " is refused":
        let before = originRequests(work, PortA).len
        let name = "smuggle-" & $shape.len & "-" & $extra.len
        let run = runProbe(name, aTracked,
          @["raw=http://" & AAuth & "/ok," & encode(extra)])
        require run.results.len == 1
        let got = probeResults(work / (name & ".txt"))
        require got.len == 1
        check got[0].endsWith(" 400") or got[0].endsWith(" 411")
        check originRequests(work, PortA).len == before
        check run.results[0].status == asFailed

  test "the audit refuses what a process netFetch edge may not declare":
    var act = action("audit", @["/bin/true"], outputs = ["out.txt"],
      governingLockIdentity = lockIdentityOutsideSolvedGraph())
    act.networkMode = netFetch
    act.netDestinations = @["https://example.test/"]
    var findings = auditNetworkPolicy(graph(@[act]))
    check findings.len == 1
    check "pinned fetch" in findings[0].reason
    act.fetchPins = @["sha256:" & repeat("ab", 32)]
    check auditNetworkPolicy(graph(@[act])).len == 1
    act.fetchPins = @["other.txt=sha256:" & repeat("ab", 32)]
    findings = auditNetworkPolicy(graph(@[act]))
    check findings.len == 1
    check "not a declared output" in findings[0].reason
    act.fetchPins = @[Pin]
    check auditNetworkPolicy(graph(@[act])).len == 0
    for other in ["https://user@example.test/", "/srv/mirror",
                  "nix://path:/flake", "git://host/repo",
                  "http://192.0.2.2:8081/", "https://[2001:db8::1]/",
                  "http://2130706433/"]:
      act.netDestinations = @[other]
      checkpoint other
      check auditNetworkPolicy(graph(@[act])).len == 1
