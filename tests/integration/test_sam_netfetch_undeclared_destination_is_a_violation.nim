## A `netFetch` process action that reaches a destination outside its
## tracked set is a violation, not a promotion.
##
## Sandbox-And-Monitoring.md, "Run-time `netFetch` destinations as evidence
## (SRE-M2)", mechanism 2: on Linux a process `netFetch` action is confined
## as an enforced `netDenied` action is, and reaches the network only through
## its supervisor's egress proxy, which grants what the action's tracked
## destinations grant and refuses the rest.
##
## THE CASE. Two HTTP origins of this test listen on the host's loopback, A
## and B. One process action, `netFetch`, pinned, tracking A only
## (`http://127.0.0.1:<A>/ok` and `https://127.0.0.1:<A>/`), runs a probe
## that, through the proxy its environment names:
##
## 1. requests `http://127.0.0.1:<A>/ok` (absolute form): 200;
## 2. tunnels to `127.0.0.1:<A>` (CONNECT) and requests over the tunnel: 200;
## 3. requests `http://127.0.0.1:<B>/x`: 403 from the proxy;
## 4. tunnels to `127.0.0.1:<B>`: 403 from the proxy;
## 5. connects to `127.0.0.1:<B>` directly, around the proxy: refused
##    (ECONNREFUSED), as under `netDenied`;
## 6. requests `http://127.0.0.1:<A>/ok` with a forged `Host: evil.test`:
##    200, and A sees `Host: 127.0.0.1:<A>` (the proxy names the URL's
##    authority, never the client's);
## 7. requests `http://127.0.0.1:<A>/ok/%2E%2E/secret`, which a server
##    resolves to `/secret`: 403 (percent-encoded dot segments are decoded
##    before matching);
## 8. tunnels to `127.0.0.1#.evil:<A>`: 400, a target the proxy will not
##    read loosely;
## 9. requests `http://localhost:<A>/ok`, tracked by name: 403, because the
##    name resolves only to a host-internal address.
##
## The action fails (`asFailed`) although the probe exits 0. Its reason names
## B and the tracked set; B saw no request; A saw two; the trace carries
## `network-fetch-violation` and `network-fetch-reached` naming the two
## reaches of A.
##
## NEGATIVE CONTROL: the same probe with B tracked too. Every request
## succeeds, B sees its two requests, the action succeeds, and its evidence
## carries the `network-reached` diagnostic. So B's zero in the case is the
## proxy's refusal, not a probe that never asked.
##
## Falsifying mutations (each applied, the case observed to fail, reverted):
## `repro_net_dest_matches` returning 1 for any URL (B is reached and the
## action succeeds); the engine not passing the destinations to the monitor
## (`netFetchFlags` returning nothing: the confinement has no proxy, so
## requests 1 and 2 fail too).
##
## NO MOCKS: real sockets, the real engine, monitor and supervisor; the
## probe is this test's own executable.

import std/[atomics, net, os, posix, strutils, tempfiles, unittest]

import repro_build_engine
import repro_core
import repro_test_support

const ProbeVerb = "fixture-netfetch-probe"
const Pin = "sha256:" & repeat("ab", 32)

# ---------------------------------------------------------------------------
# The probe (the action).
# ---------------------------------------------------------------------------

proc readStatus(s: Socket): int =
  ## The status code of the response on `s`, or -1.
  try:
    let line = s.recvLine(timeout = 10_000)
    let parts = line.split(' ')
    if parts.len >= 2: result = parseInt(parts[1]) else: result = -1
  except CatchableError:
    result = -1

proc proxyEndpoint(): (string, Port) =
  let p = getEnv("http_proxy")
  let hostPort = p.split("://")[^1].strip(chars = {'/'})
  let colon = hostPort.rfind(':')
  (hostPort[0 ..< colon], Port(parseInt(hostPort[colon + 1 .. ^1])))

proc getThroughProxy(url: string; host = ""): int =
  ## An absolute-form GET through the proxy; `host` forges the Host header.
  try:
    let (h, p) = proxyEndpoint()
    let s = newSocket()
    defer: s.close()
    s.connect(h, p, timeout = 10_000)
    let authority = url.split("://")[1].split('/')[0]
    s.send("GET " & url & " HTTP/1.1\r\nHost: " &
      (if host.len > 0: host else: authority) &
      "\r\nConnection: close\r\n\r\n")
    readStatus(s)
  except CatchableError:
    -1

proc tunnelThroughProxy(authority: string): int =
  ## CONNECT, then a GET over the tunnel; the tunnel's status when it is
  ## refused, else the origin's.
  try:
    let (h, p) = proxyEndpoint()
    let s = newSocket()
    defer: s.close()
    s.connect(h, p, timeout = 10_000)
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
  ## A TCP connect around the proxy: 0 when it connected, else errno.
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
  ## `<out> get=<url> | tunnel=<host:port> | direct=<host:port> ...`; writes
  ## `<op>=<result>` per line.
  var lines: seq[string]
  for arg in args[1 .. ^1]:
    if arg.startsWith("get="): lines.add(arg & " " & $getThroughProxy(arg[4 .. ^1]))
    elif arg.startsWith("forged="):
      lines.add(arg & " " & $getThroughProxy(arg[7 .. ^1], "evil.test"))
    elif arg.startsWith("tunnel="):
      lines.add(arg & " " & $tunnelThroughProxy(arg[7 .. ^1]))
    elif arg.startsWith("direct="):
      lines.add(arg & " " & $directAttempt(arg[7 .. ^1]))
  writeFile(args[0], lines.join("\n") & "\n")

# ---------------------------------------------------------------------------
# The origins (this test's process, the host's namespaces).
# ---------------------------------------------------------------------------

type Origin = object
  socket: Socket
  port: int
  thread: Thread[ptr Origin]
  requests: Atomic[int]
  forgedHost: Atomic[int]   ## requests that arrived with `Host: evil.test`
  stopping: Atomic[bool]

proc serve(o: ptr Origin) {.thread.} =
  while not o.stopping.load:
    var client: Socket
    try:
      o.socket.accept(client)
    except CatchableError:
      continue
    if o.stopping.load:
      client.close()
      break
    try:
      # Read the head, then answer.
      while true:
        let line = client.recvLine(timeout = 10_000)
        if line in ["", "\r\n"]: break
        if line.toLowerAscii.startsWith("host:") and "evil" in line:
          o.forgedHost.atomicInc
      o.requests.atomicInc
      client.send("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
    except CatchableError:
      discard
    client.close()

proc start(o: var Origin) =
  o.socket = newSocket()
  o.socket.setSockOpt(OptReuseAddr, true)
  o.socket.bindAddr(Port(0), "127.0.0.1")
  o.socket.listen()
  o.port = int(o.socket.getLocalAddr()[1])
  createThread(o.thread, serve, addr o)

proc stop(o: var Origin) =
  o.stopping.store(true)
  try:
    let s = newSocket()
    s.connect("127.0.0.1", Port(o.port), timeout = 2000)
    s.close()
  except CatchableError:
    discard
  joinThread(o.thread)
  o.socket.close()

proc probeResults(path: string): seq[string] =
  for line in readFile(path).splitLines():
    if line.len > 0: result.add(line)

when isMainModule:
  let params = commandLineParams()
  if params.len > 0 and params[0] == ProbeVerb:
    probeMain(params[1 .. ^1])
    quit 0

suite "netFetch destinations are enforced at run time on Linux":

  when defined(linux):
    test "test_sam_netfetch_undeclared_destination_is_a_violation":
      let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
      let work = createTempDir("samfetch-", "")
      defer: removeDir(work)
      var a, b: Origin
      a.start()
      defer: a.stop()
      b.start()
      defer: b.stop()
      let aAuth = "127.0.0.1:" & $a.port
      let bAuth = "127.0.0.1:" & $b.port
      let tools = prepareMonitorTools(repoRoot, work / "monitor", "samfetch")
      putEnv("REPRO_MONITOR_SHIM_LIB", tools.shim)

      proc runProbe(name: string; tracked: seq[string];
                    extra: seq[string] = @[]): BuildRunResult =
        let outFile = work / (name & ".txt")
        var act = action(name,
          @[getAppFilename(), ProbeVerb, outFile,
            "get=http://" & aAuth & "/ok", "tunnel=" & aAuth,
            "get=http://" & bAuth & "/x", "tunnel=" & bAuth,
            "direct=" & bAuth] & extra,
          cwd = work, outputs = [outFile], commandStatsId = "sam-netfetch",
          governingLockIdentity = lockIdentityOutsideSolvedGraph())
        act.networkMode = netFetch
        act.netDestinations = tracked
        act.fetchPins = @[Pin]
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
        if fileExists(outFile):
          checkpoint readFile(outFile)

      let aTracked = @["http://" & aAuth & "/ok", "https://" & aAuth & "/"]

      # NEGATIVE CONTROL: B tracked too. Everything goes through.
      block control:
        let run = runProbe("control", aTracked &
          @["http://" & bAuth & "/", "https://" & bAuth & "/"])
        require run.results.len == 1
        let r = run.results[0]
        check probeResults(work / "control.txt") == @[
          "get=http://" & aAuth & "/ok 200", "tunnel=" & aAuth & " 200",
          "get=http://" & bAuth & "/x 200", "tunnel=" & bAuth & " 200",
          "direct=" & bAuth & " " & $ECONNREFUSED]
        check a.requests.load == 2
        check b.requests.load == 2
        # The direct attempt is still refused and reported: the control
        # fails on it alone, never on the proxied requests.
        check r.status == asFailed
        check ("connect to " & bAuth) in r.reason
        check ("http://" & bAuth & "/x through") notin r.reason
        a.requests.store(0)
        b.requests.store(0)

      # NEGATIVE CONTROL, proxied requests only: B tracked, no direct attempt.
      block controlClean:
        let outFile = work / "clean.txt"
        var act = action("clean",
          @[getAppFilename(), ProbeVerb, outFile,
            "get=http://" & aAuth & "/ok", "get=http://" & bAuth & "/x"],
          cwd = work, outputs = [outFile], commandStatsId = "sam-netfetch",
          governingLockIdentity = lockIdentityOutsideSolvedGraph())
        act.networkMode = netFetch
        act.netDestinations = aTracked & @["http://" & bAuth & "/"]
        act.fetchPins = @[Pin]
        let run = runBuild(graph(@[act]), BuildEngineConfig(
          cacheRoot: work / "cache-clean",
          runQuotaCliPath: tools.monitorCliPath,
          monitorCliPath: tools.monitorCliPath,
          monitorCliArgs: tools.monitorCliArgs, maxParallelism: 1'u32,
          stdoutLimit: 1024 * 1024, stderrLimit: 1024 * 1024,
          bypassRunQuota: true))
        for r in run.results:
          checkpoint r.id & ": " & $r.status & " " & r.reason & "\n" & r.stderr
        require run.results.len == 1
        let r = run.results[0]
        check r.status == asSucceeded
        check probeResults(outFile) == @[
          "get=http://" & aAuth & "/ok 200", "get=http://" & bAuth & "/x 200"]
        var diag = ""
        for d in r.evidence.diagnostics:
          if d.startsWith("network-reached:"): diag = d
        checkpoint diag
        check ("http://" & aAuth & "/ok") in diag
        check ("http://" & bAuth & "/x") in diag
        a.requests.store(0)
        b.requests.store(0)

      # THE CASE: only A tracked (and `localhost:<A>` by name).
      let run = runProbe("case", aTracked &
        @["http://localhost:" & $a.port & "/"],
        @["forged=http://" & aAuth & "/ok",
          "get=http://" & aAuth & "/ok/%2E%2E/secret",
          "tunnel=127.0.0.1#.evil:" & $a.port,
          "get=http://localhost:" & $a.port & "/ok"])
      require run.results.len == 1
      let r = run.results[0]
      check probeResults(work / "case.txt") == @[
        "get=http://" & aAuth & "/ok 200", "tunnel=" & aAuth & " 200",
        "get=http://" & bAuth & "/x 403", "tunnel=" & bAuth & " 403",
        "direct=" & bAuth & " " & $ECONNREFUSED,
        "forged=http://" & aAuth & "/ok 200",
        "get=http://" & aAuth & "/ok/%2E%2E/secret 403",
        "tunnel=127.0.0.1#.evil:" & $a.port & " 400",
        "get=http://localhost:" & $a.port & "/ok 403"]
      check a.requests.load == 3
      check a.forgedHost.load == 0
      check b.requests.load == 0
      check ("http://" & aAuth & "/secret through the egress proxy") in r.reason
      check "CONNECT 127.0.0.1#.evil" in r.reason
      check "host-internal" in r.reason
      check r.status == asFailed
      check "tracked destinations" in r.reason
      check ("http://" & bAuth & "/x through the egress proxy") in r.reason
      check ("https://" & bAuth & " through the egress proxy") in r.reason
      var violation, reached = false
      for t in run.trace:
        if t.actionId == "case" and t.event == "network-fetch-violation":
          violation = true
        if t.actionId == "case" and t.event == "network-fetch-reached":
          reached = ("http://" & aAuth & "/ok") in t.detail and
            ("https://" & aAuth) in t.detail and bAuth notin t.detail
      check violation
      check reached

    test "a process netFetch edge without fetchPins is refused by the audit":
      var act = action("unpinned", @["/bin/true"],
        governingLockIdentity = lockIdentityOutsideSolvedGraph())
      act.networkMode = netFetch
      act.netDestinations = @["https://example.test/"]
      let findings = auditNetworkPolicy(graph(@[act]))
      check findings.len == 1
      check "pinned fetch" in findings[0].reason
      act.fetchPins = @["sha256:not-hex"]
      check auditNetworkPolicy(graph(@[act])).len == 1
      act.fetchPins = @[Pin]
      check auditNetworkPolicy(graph(@[act])).len == 0
      act.netDestinations = @["https://user@example.test/"]
      check auditNetworkPolicy(graph(@[act])).len == 1
      # A process edge reaches the network only through its proxy: a local
      # or delegated destination grants it nothing and is refused.
      for other in ["/srv/mirror", "nix://path:/flake", "git://host/repo"]:
        act.netDestinations = @[other]
        checkpoint other
        check auditNetworkPolicy(graph(@[act])).len == 1
