## Shared fixture of the `test_sam_net*` tests (Sandbox-And-Monitoring.md,
## "Run-time enforcement of `netDenied` on Linux (SRE-M1)").
##
## * `netProbeMain` is the action every case runs: the test's own executable
##   in its `fixture-net-probe` mode. It connects to the destinations it is
##   given and writes the errno of each attempt to a file, so a case can tell
##   a refusal from a connection and from a socket that is not there.
## * `startUnixListener` binds a pathname unix socket in THIS process (the
##   host's namespaces) and counts the connections it accepts: the "local
##   proxy" a confined action must not reach.
## * The TCP listener is `rqe_cg5_plan_fixture.startListener`.
##
## NO MOCKS: real sockets, the real engine and monitor.

import std/[atomics, os, posix, strutils]

proc sockaddrUn(path: string): Sockaddr_un =
  result.sun_family = TSa_Family(AF_UNIX)
  for i, c in path:
    if i >= result.sun_path.len - 1: break
    result.sun_path[i] = c

proc tcpAttempt(spec: string): int =
  let colon = spec.rfind(':')
  var a: Sockaddr_in
  a.sin_family = TSa_Family(AF_INET)
  a.sin_port = htons(uint16(parseInt(spec[colon + 1 .. ^1])))
  discard inet_pton(AF_INET, spec[0 ..< colon].cstring, addr a.sin_addr)
  let s = socket(AF_INET, SOCK_STREAM, 0)
  result = if connect(s, cast[ptr SockAddr](addr a), SockLen(sizeof(a))) == 0: 0
           else: int(errno)
  discard posix.close(s)

proc unixAttempt(path: string): int =
  var a = sockaddrUn(path)
  let s = socket(AF_UNIX, SOCK_STREAM, 0)
  result = if connect(s, cast[ptr SockAddr](addr a), SockLen(sizeof(a))) == 0: 0
           else: int(errno)
  discard posix.close(s)

proc selfTcpAttempt(): int =
  ## Listen on 127.0.0.1:0 and connect to it: the action's own listener.
  let l = socket(AF_INET, SOCK_STREAM, 0)
  var a: Sockaddr_in
  a.sin_family = TSa_Family(AF_INET)
  a.sin_addr.s_addr = htonl(0x7f000001'u32)
  var len = SockLen(sizeof(a))
  if bindSocket(l, cast[ptr SockAddr](addr a), len) != 0 or listen(l, 4) != 0 or
      getsockname(l, cast[ptr SockAddr](addr a), addr len) != 0:
    result = int(errno)
    discard posix.close(l)
    return
  let s = socket(AF_INET, SOCK_STREAM, 0)
  result = if connect(s, cast[ptr SockAddr](addr a), SockLen(sizeof(a))) == 0: 0
           else: int(errno)
  discard posix.close(s)
  discard posix.close(l)

proc selfUnixAttempt(path: string): int =
  ## Listen at `path` and connect to it: the action's own unix socket.
  var a = sockaddrUn(path)
  discard posix.unlink(path.cstring)
  let l = socket(AF_UNIX, SOCK_STREAM, 0)
  if bindSocket(l, cast[ptr SockAddr](addr a), SockLen(sizeof(a))) != 0 or
      listen(l, 4) != 0:
    result = int(errno)
    discard posix.close(l)
    return
  result = unixAttempt(path)
  discard posix.close(l)
  discard posix.unlink(path.cstring)

proc staleSelfUnixAttempt(path: string): int =
  ## Bind and listen at `path`, close the listener WITHOUT unlinking it, then
  ## connect: the action's own stale endpoint, as a daemon leaves behind when
  ## it exits. Nothing binds the file any more, so the kernel answers
  ## ECONNREFUSED. A failed bind answers its own errno, negated, so it can
  ## never be mistaken for the connect's.
  var a = sockaddrUn(path)
  discard posix.unlink(path.cstring)
  let l = socket(AF_UNIX, SOCK_STREAM, 0)
  if bindSocket(l, cast[ptr SockAddr](addr a), SockLen(sizeof(a))) != 0 or
      listen(l, 4) != 0:
    result = -int(errno)
    discard posix.close(l)
    return
  discard posix.close(l)
  result = unixAttempt(path)

proc dnsAttempt(name: string): int =
  ## Resolve `name` with getaddrinfo: 0 when it resolved, else the
  ## getaddrinfo error (never 0). On macOS name resolution goes through
  ## mDNSResponder, which a Seatbelt-confined action cannot reach.
  var hints: AddrInfo
  hints.ai_family = AF_UNSPEC
  hints.ai_socktype = SOCK_STREAM
  var res: ptr AddrInfo = nil
  let rc = getaddrinfo(name.cstring, "80", addr hints, res)
  if res != nil:
    freeaddrinfo(res)
  int(rc)

const NetProbeVerb* = "fixture-net-probe"
  ## `<this test> fixture-net-probe <out> <op>...`: the probe every case
  ## runs as its action.

proc netProbeMain*(args: seq[string]) =
  ## The probe. `args` are the words after the verb: the output file, then
  ## any of `tcp=<a.b.c.d:port>`, `unix=<path>`, `touch=<path>`,
  ## `wait=<path>` (block until it exists, at most 30 s), `selftcp`,
  ## `selfunix=<path>`, `staleunix=<path>`, `unixrepeat=<n>:<path>`,
  ## `dns=<name>`. Each attempt writes `<what>=<errno>` (0: connected; for
  ## `dns`, 0: resolved, else getaddrinfo's error).
  var lines: seq[string] = @[]
  for arg in args[1 .. ^1]:
    if arg.startsWith("tcp="): lines.add("tcp=" & $tcpAttempt(arg[4 .. ^1]))
    elif arg.startsWith("unix="): lines.add("unix=" & $unixAttempt(arg[5 .. ^1]))
    elif arg.startsWith("unixrepeat="):
      # `unixrepeat=<n>:<path>`: n attempts; writes how many did NOT answer
      # ECONNREFUSED (0 when every one was refused the same way).
      let spec = arg[11 .. ^1]
      let colon = spec.find(':')
      var odd = 0
      for i in 0 ..< parseInt(spec[0 ..< colon]):
        if unixAttempt(spec[colon + 1 .. ^1]) != int(ECONNREFUSED): inc odd
      lines.add("unixrepeat=" & $odd)
    elif arg == "selftcp": lines.add("selftcp=" & $selfTcpAttempt())
    elif arg.startsWith("dns="): lines.add("dns=" & $dnsAttempt(arg[4 .. ^1]))
    elif arg.startsWith("selfunix="):
      lines.add("selfunix=" & $selfUnixAttempt(arg[9 .. ^1]))
    elif arg.startsWith("staleunix="):
      lines.add("staleunix=" & $staleSelfUnixAttempt(arg[10 .. ^1]))
    elif arg.startsWith("touch="): writeFile(arg[6 .. ^1], "")
    elif arg.startsWith("wait="):
      var n = 0
      while not fileExists(arg[5 .. ^1]) and n < 3000:
        sleep(10); inc n
    writeFile(args[0], lines.join("\n") & "\n")

proc probeResults*(path: string): seq[(string, int)] =
  ## The `<what>=<errno>` lines a probe wrote, in order.
  if not fileExists(path):
    return
  for line in readFile(path).splitLines():
    let eq = line.find('=')
    if eq > 0:
      result.add((line[0 ..< eq], parseInt(line[eq + 1 .. ^1])))

# ---------------------------------------------------------------------------
# A pathname unix listener in this process, counting accepted connections.
# ---------------------------------------------------------------------------

type
  UnixListenerArgs = object
    path, bindAfter: string
  UnixListener* = object
    path*: string
    thread: Thread[UnixListenerArgs]

var unixAccepted: Atomic[int]
var unixStop: Atomic[bool]
var unixBound: Atomic[bool]

proc listenerLoop(args: UnixListenerArgs) {.thread.} =
  # Bind only once `bindAfter` exists (when given): a socket the host binds
  # after the action started.
  if args.bindAfter.len > 0:
    var n = 0
    while not fileExists(args.bindAfter) and not unixStop.load and n < 3000:
      sleep(10); inc n
  let fd = socket(AF_UNIX, SOCK_STREAM, 0)
  var a: Sockaddr_un
  a.sun_family = TSa_Family(AF_UNIX)
  for i, c in args.path:
    if i >= a.sun_path.len - 1: break
    a.sun_path[i] = c
  discard posix.unlink(args.path.cstring)
  if bindSocket(fd, cast[ptr SockAddr](addr a), SockLen(sizeof(a))) != 0:
    return
  discard listen(fd, 16)
  discard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) or O_NONBLOCK)
  unixBound.store(true)
  while not unixStop.load:
    let c = accept(fd, nil, nil)
    if int(c) >= 0:
      unixAccepted.atomicInc
      discard posix.close(c)
    else:
      sleep(10)
  discard posix.close(fd)
  discard posix.unlink(args.path.cstring)

proc startUnixListener*(l: var UnixListener; path: string;
                        bindAfter = "") =
  ## Listen at `path` in this process; when `bindAfter` is given, bind only
  ## once that file exists. Returns at once for a deferred bind, else once
  ## the socket is bound.
  unixAccepted.store(0)
  unixStop.store(false)
  unixBound.store(false)
  l.path = path
  createThread(l.thread, listenerLoop,
    UnixListenerArgs(path: path, bindAfter: bindAfter))
  if bindAfter.len == 0:
    var n = 0
    while not unixBound.load and n < 500:
      sleep(10); inc n

proc unixListenerBound*(): bool = unixBound.load

proc unixAcceptedCount*(): int =
  ## Connections accepted so far, after a short grace for one in flight.
  sleep(100)
  unixAccepted.load

proc stop*(l: var UnixListener) =
  unixStop.store(true)
  joinThread(l.thread)

# ---------------------------------------------------------------------------
# A passive pathname unix socket: bound and listening, never served. A
# connection to it waits in its backlog, so `drainPending` counts what
# reached it.
# ---------------------------------------------------------------------------

proc bindPassiveUnix*(path: string): SocketHandle =
  ## A listening socket at `path`, non-blocking; -1 when it cannot be bound.
  result = socket(AF_UNIX, SOCK_STREAM, 0)
  var a: Sockaddr_un
  a.sun_family = TSa_Family(AF_UNIX)
  for i, c in path:
    if i >= a.sun_path.len - 1: break
    a.sun_path[i] = c
  discard posix.unlink(path.cstring)
  if bindSocket(result, cast[ptr SockAddr](addr a), SockLen(sizeof(a))) != 0 or
      listen(result, 16) != 0:
    discard posix.close(result)
    return SocketHandle(-1)
  discard fcntl(result, F_SETFL, fcntl(result, F_GETFL) or O_NONBLOCK)

proc drainPending*(fd: SocketHandle): int =
  ## How many connections wait in `fd`'s backlog (each is accepted and
  ## closed).
  while true:
    let c = accept(fd, nil, nil)
    if int(c) < 0: break
    inc result
    discard posix.close(c)
