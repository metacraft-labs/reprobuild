## The host's two channels (spec §"Encoding and transport", and on
## Windows §"The Windows transport").
##
## POSIX: `provider.sock` and `consent.sock`, two Unix domain sockets in a
## `0700` directory. Every accepted connection's peer must have the host's
## uid, checked at accept from the kernel's peer credentials: Linux
## `SO_PEERCRED` (socket(7),
## https://man7.org/linux/man-pages/man7/unix.7.html); macOS and the BSDs
## `getpeereid(3)`.
##
## Windows: two named pipes, `\\.\pipe\reproos-agent-<SID>-<nonce>-provider`
## and `…-consent`, created owner-only, local-only and first-instance
## (`named_pipe`). A named-pipe server can identify its client only after
## reading from it, so the host reads the first frame's 4-byte header, takes
## the user SID of the client's impersonation token, and admits the peer
## only when it equals the host's own; nothing is answered before that,
## on either platform.
##
## On `consent` an optional `consentPeer` predicate must also accept the
## peer's pid (ReproOS passes one that compares `/proc/<pid>/exe` with the
## consent surface binary of the active generation). The predicate is a
## policy hook, not a default: when one is configured and the pid cannot be
## obtained on this platform, the connection is refused. On Windows that
## pid is advisory (a client can spoof it); the identity check above is the
## one that holds.
##
## Each connection reads length-prefixed CBOR frames and answers each with
## one frame. The host is single-threaded. A request runs to completion
## before the next request of its connection starts, and responses keep
## request order, with one exception: `plan.cancel` is answered as soon as
## it is read, ahead of anything queued, so a cancellation never waits for
## the execution it cancels (`requestId` tells the answers apart). A
## backend call waits through `Host.pump`, which runs the dispatcher, so
## other connections are served, and cancellations read, meanwhile.

import std/[asyncdispatch, deques, os]

when defined(windows):
  import ./named_pipe
  export named_pipe.ClientImpersonation, named_pipe.PipeStream
else:
  import std/[asyncnet, nativesockets, posix]

import repro_core/file_lock

import ./[types, canonical, host, wire, desktop]

type
  PeerCred* = object
    uid*: int ## POSIX only; -1 on Windows
    pid*: int ## -1 when the platform does not report it
    sid*: string ## Windows only: the user SID of the client's token

  ConsentPeerCheck* = proc (pid: int): bool {.gcsafe.}
    ## Called for every consent-channel peer, with -1 when the platform
    ## does not report the peer's pid (macOS `getpeereid`).

when defined(windows):
  type
    Stream = PipeStream
    Listener = PipeListener
else:
  type
    Stream = AsyncSocket
    Listener = AsyncSocket

type
  HostServer* = ref object
    host*: Host
    dir*: string
    providerPath*: string ## what a provider connects to (`REPROOS_AGENT_SOCKET`)
    consentPath*: string  ## what the consent surface connects to
    provider, consent: Listener
    consentPeer*: ConsentPeerCheck
    ownSid: string ## Windows: the host's user SID
    lock: ReproFileLock
      ## `host.lock` in `dir`, held from before the channels are created
      ## until after they are removed: only its holder touches them.
    closed: bool

when defined(posix):
  from repro_core/peer_identity import socketPeerCredentials

  proc peerCred*(fd: SocketHandle): PeerCred =
    ## The kernel's record of the peer (``SO_PEERCRED`` on Linux, no pid
    ## from ``getpeereid`` elsewhere): ``repro_core/peer_identity``.
    let c = socketPeerCredentials(fd)
    PeerCred(uid: c.uid, pid: c.pid)
else:
  proc peerCred*(s: PipeStream): PeerCred =
    ## The client's identity, from its impersonation token (raises
    ## `PipeSecurityError` when it cannot be identified), and its advisory
    ## pid. Data must have been read from the pipe first.
    PeerCred(uid: -1, pid: s.clientPid, sid: s.clientSid)

proc providerSocketPath*(dir: string): string = dir / "provider.sock"
  ## POSIX: the provider socket of a server started on `dir`. Use
  ## `HostServer.providerPath`, which is right on every platform.
proc consentSocketPath*(dir: string): string = dir / "consent.sock"
  ## POSIX: see `providerSocketPath`.

const
  ProviderSuffix = "-provider"
  ConsentSuffix = "-consent"

proc consentPathBeside*(providerPath: string): string =
  ## The consent channel of the host whose provider channel is
  ## `providerPath`. A provider can always compute this; the channel is
  ## protected by the peer checks, never by its name being unknown.
  when defined(windows):
    if providerPath.len > ProviderSuffix.len and
        providerPath[^ProviderSuffix.len .. ^1] == ProviderSuffix:
      providerPath[0 ..< providerPath.len - ProviderSuffix.len] & ConsentSuffix
    else:
      providerPath & ConsentSuffix
  else:
    providerPath.parentDir / "consent.sock"

# ---------------------------------------------------------------------
# Byte streams

proc recvBytes(s: Stream; n: int): Future[string] =
  s.recv(n)

proc sendBytes(s: Stream; data: string): Future[void] =
  s.send(data)

proc closeStream(s: Stream) = s.close()

proc frameLength(head: string): int =
  (int(ord(head[0])) shl 24) or (int(ord(head[1])) shl 16) or
    (int(ord(head[2])) shl 8) or int(ord(head[3]))

proc readHeader(s: Stream): Future[int] {.async.} =
  ## The announced length of the next frame, or -1 when the peer closed or
  ## announced more than the bound.
  var head = ""
  while head.len < 4:
    let part = await s.recvBytes(4 - head.len)
    if part.len == 0:
      return -1
    head.add part
  let n = frameLength(head)
  if n > MaxFrameBytes: -1 else: n

proc readBody(s: Stream; n: int): Future[seq[byte]] {.async.} =
  ## The `n`-byte body of a frame; empty when the peer closed first.
  var body = ""
  while body.len < n:
    let part = await s.recvBytes(n - body.len)
    if part.len == 0:
      return @[]
    body.add part
  result = newSeq[byte](n)
  for i in 0 ..< n:
    result[i] = byte(ord(body[i]))

proc readFrame(s: Stream): Future[seq[byte]] {.async.} =
  ## One frame, or an empty seq when the peer closed. A frame header that
  ## announces more than the bound closes the connection.
  let n = await readHeader(s)
  if n < 0:
    return @[]
  return await readBody(s, n)

proc toWire(payload: seq[byte]): string =
  let f = frame(payload)
  result = newString(f.len)
  for i, b in f:
    result[i] = char(b)

const
  MaxPendingBytes* = 2 * MaxFrameBytes
    ## How much of one connection may wait in the host: requests that are
    ## read but not handled, and, counted apart, answers and events the
    ## peer has not taken. It leaves room for a request of any size.
    ##
    ## The host never stops reading, because a cancellation and the peer's
    ## end must be noticed while a request executes. So a peer that has
    ## more requests waiting than this is disconnected. Answers the peer
    ## does not read hold back its further requests, and end the connection
    ## at twice the bound, which only events and answers to `plan.cancel`,
    ## neither of which waits, can reach.
  PendingItemCost* = 1024
    ## Counted for each waiting item beside its bytes, so that the bound
    ## limits their number too: a small frame costs the host far more than
    ## its length.

type ConnState = ref object
  server: HostServer
  sock: Stream
  conn: Connection
  queue: Deque[seq[byte]]
  busy: bool   ## a request of this connection is being handled
  closed: bool
  sending: Future[void] ## the last queued send; sends are chained in order
  waiting: int ## cost of the queued requests
  unsent: int  ## cost of the answers and events not yet sent
  room: Future[void] ## pending while `drain` waits for `unsent` to shrink

proc madeRoom(st: ConnState) =
  ## Wake `drain`, if it waits.
  let room = st.room
  st.room = nil
  if not room.isNil and not room.finished:
    room.complete()

proc drop(st: ConnState) =
  ## End the connection: forget its queued requests and end the read in
  ## `serve`, which closes it and tells the host.
  if st.closed:
    return
  st.closed = true
  st.queue.clear()
  st.waiting = 0
  st.madeRoom()
  when defined(windows):
    st.sock.closeStream()
  else:
    discard posix.shutdown(st.sock.getFd, SHUT_RDWR)

proc sendAfter(st: ConnState; prev: Future[void]; data: string) {.async.} =
  if not prev.isNil:
    await prev
  if not st.closed:
    try:
      await st.sock.sendBytes(data)
    except CatchableError:
      st.drop()
  st.unsent -= data.len + PendingItemCost
  st.madeRoom()

proc send(st: ConnState; payload: seq[byte]) =
  if st.closed:
    return
  let data = toWire(payload)
  if st.unsent + data.len + PendingItemCost > 2 * MaxPendingBytes:
    st.drop()
    return
  st.unsent += data.len + PendingItemCost
  st.sending = st.sendAfter(st.sending, data)

proc answer(st: ConnState; req: seq[byte]) =
  try:
    st.send(st.server.host.handleMessage(st.conn, req))
  except CatchableError:
    st.drop() # a response larger than a frame: drop the peer

proc drain(st: ConnState) {.async.} =
  ## Handle the queued requests in order, each once the peer has taken
  ## enough of the answers before it. Runs from the dispatcher (never
  ## inside `serve`'s own frame), so `serve` keeps reading while a request
  ## executes.
  if st.busy:
    return
  st.busy = true
  try:
    while st.queue.len > 0 and not st.closed:
      if st.unsent > MaxPendingBytes:
        if st.room.isNil:
          st.room = newFuture[void]("agent protocol: room")
        await st.room
        continue
      let req = st.queue.popFirst()
      st.waiting -= req.len + PendingItemCost
      st.answer(req)
  finally:
    st.busy = false

proc enqueue(st: ConnState; req: seq[byte]) =
  if requestKind(req) == "plan.cancel":
    st.answer(req)
  elif st.waiting + req.len + PendingItemCost > MaxPendingBytes:
    st.drop()
  else:
    st.queue.addLast req
    st.waiting += req.len + PendingItemCost
    if not st.busy:
      callSoon(proc () {.gcsafe.} =
        {.cast(gcsafe).}: asyncCheck st.drain())

proc serve(s: HostServer; sock: Stream; channel: AgentChannel;
           first: seq[byte]; peerPid: int) {.async.} =
  ## Serve an admitted peer. `first`, when not empty, is a request already
  ## read (on Windows, the frame whose header was read to identify it). A
  ## consent peer's connection carries the desktop of its pid, so the
  ## sessions it creates record that desktop (§"Parties").
  let st = ConnState(server: s, sock: sock, conn: newConnection(channel),
                     queue: initDeque[seq[byte]]())
  if channel == chConsent:
    st.conn.desktop = desktopOfPid(peerPid)
  else:
    st.conn.onEvent = proc (e: HostEvent) {.gcsafe.} =
      # In order with the responses: sends are chained.
      {.cast(gcsafe).}: st.send(encodeEvent(e))
  st.conn.closer = proc () {.gcsafe.} =
    # Another connection replaced this one as its session's attachment.
    {.cast(gcsafe).}: st.drop()
  try:
    if first.len > 0:
      st.enqueue(first)
    while not s.closed and not st.closed:
      let req = await readFrame(sock)
      if req.len == 0 or st.closed:
        break
      st.enqueue(req)
  except CatchableError:
    discard # a broken connection ends the session's attachment below
  finally:
    st.closed = true
    st.madeRoom()
    s.host.disconnect(st.conn)
    sock.closeStream()

proc admitConsentPid(s: HostServer; channel: AgentChannel; pid: int): bool =
  if channel == chConsent and not s.consentPeer.isNil:
    # The policy always sees the attempt (it may audit it), with -1 when
    # the platform does not report the peer's pid; an unknown pid is
    # refused whatever the policy says.
    let accepted = s.consentPeer(pid)
    if pid < 0 or not accepted:
      return false
  true

when defined(windows):
  proc admitAndServe(s: HostServer; pipe: PipeStream;
                     channel: AgentChannel) {.async.} =
    ## Identify the client after reading its first frame header, then
    ## serve it. A refused or unidentifiable peer is closed without a
    ## response: it is not a protocol participant.
    var admitted = false
    var first: seq[byte]
    var pid = -1
    try:
      let n = await readHeader(pipe)
      if n >= 0:
        let cred =
          try: peerCred(pipe)
          except OSError: PeerCred(uid: -1, pid: -1, sid: "")
        pid = cred.pid
        if cred.sid.len > 0 and cred.sid == s.ownSid and
            s.admitConsentPid(channel, cred.pid):
          first = await readBody(pipe, n)
          # An empty frame ends the connection here as it does on POSIX
          # (`readFrame` cannot tell it from a close).
          admitted = first.len > 0
    except CatchableError:
      admitted = false
    if not admitted:
      pipe.close()
      return
    await s.serve(pipe, channel, first, pid)
else:
  proc admit(s: HostServer; client: AsyncSocket;
             channel: AgentChannel): tuple[ok: bool; pid: int] =
    ## The peer-credential checks, and the peer's pid (-1 when the
    ## platform does not report it). A refused peer is closed without a
    ## response: it is not a protocol participant.
    let cred =
      try: peerCred(client.getFd)
      except OSError: return (false, -1)
    if cred.uid != int(getuid()):
      return (false, cred.pid)
    (s.admitConsentPid(channel, cred.pid), cred.pid)

proc acceptLoop(s: HostServer; listener: Listener;
                channel: AgentChannel) {.async.} =
  while not s.closed:
    let client =
      try: await listener.accept()
      except CatchableError:
        if s.closed: return
        continue
    if s.closed:
      client.closeStream()
      return
    when defined(windows):
      asyncCheck s.admitAndServe(client, channel)
    else:
      let (ok, pid) = s.admit(client, channel)
      if ok:
        asyncCheck s.serve(client, channel, @[], pid)
      else:
        client.close()

when not defined(windows):
  proc listenUnix(path: string): AsyncSocket =
    if fileExists(path) or symlinkExists(path):
      removeFile(path)
    result = newAsyncSocket(Domain.AF_UNIX, SockType.SOCK_STREAM,
                            Protocol.IPPROTO_IP)
    result.bindUnix(path)
    result.listen()

proc hostLockPath*(dir: string): string = dir / "host.lock"
  ## The lock a serving host holds (spec §"Encoding and transport",
  ## Transport).

proc startServer*(h: Host; dir: string;
                  consentPeer: ConsentPeerCheck = nil;
                  pipeNonce = ""; pipeSecurity = ""): HostServer =
  ## Listen on both channels. The caller drives the dispatcher
  ## (`runForever`, `poll`, or `waitFor`).
  ##
  ## POSIX: the sockets go in `dir`, created with mode 0700.
  ##
  ## Windows: `dir` is created (the conformance harness keeps its files
  ## there) but the channels are named pipes: `providerPath` and
  ## `consentPath` name them. `pipeNonce` fixes the per-start part of the
  ## names (default: 128 random bits); `pipeSecurity` replaces the
  ## owner-only DACL with another SDDL string, which exists for tests that
  ## show the identity check holds without the DACL's help. Raises OSError
  ## when either name already exists. Both parameters are ignored on POSIX.
  ##
  ## One live host per endpoint: the server first takes `host.lock` in
  ## `dir` and raises OSError, touching nothing, when another host holds
  ## it. Only the holder creates, removes or replaces the channels, so a
  ## second host never takes over a live host's sockets; a socket a dead
  ## host left behind is replaced.
  createDir(dir)
  when not defined(windows):
    setFilePermissions(dir, {fpUserRead, fpUserWrite, fpUserExec})
  var lock: ReproFileLock
  let held =
    try: tryAcquireExclusiveFileLock(hostLockPath(dir), lock)
    except IOError as e: raise newException(OSError, e.msg)
  if not held:
    raise newException(OSError, "another integration host serves " & dir &
      " (it holds " & hostLockPath(dir) & ")")
  result = HostServer(host: h, dir: dir, consentPeer: consentPeer, lock: lock)
  h.pump = proc (waitMs: int) {.gcsafe.} =
    {.cast(gcsafe).}:
      try: poll(waitMs)
      except ValueError: sleep(waitMs) # nothing registered
  when defined(windows):
    result.ownSid = currentUserSid()
    let nonce = if pipeNonce.len > 0: pipeNonce else: randomNonce()
    let base = "\\\\.\\pipe\\reproos-agent-" & result.ownSid & "-" & nonce
    let sddl =
      if pipeSecurity.len > 0: pipeSecurity else: ownerOnlySddl(result.ownSid)
    result.providerPath = base & ProviderSuffix
    result.consentPath = base & ConsentSuffix
    try:
      result.provider = listenPipe(result.providerPath, sddl)
      try:
        result.consent = listenPipe(result.consentPath, sddl)
      except OSError:
        result.provider.close()
        raise
    except OSError:
      releaseExclusiveFileLock(result.lock)
      raise
  else:
    discard pipeNonce
    discard pipeSecurity
    result.providerPath = providerSocketPath(dir)
    result.consentPath = consentSocketPath(dir)
    try:
      result.provider = listenUnix(result.providerPath)
      result.consent = listenUnix(result.consentPath)
    except CatchableError:
      if not result.provider.isNil:
        result.provider.close()
      releaseExclusiveFileLock(result.lock)
      raise
  asyncCheck result.acceptLoop(result.provider, chProvider)
  asyncCheck result.acceptLoop(result.consent, chConsent)

proc stop*(s: HostServer) =
  ## Ends the service: no new connection is accepted. Requests already
  ## queued on an open one can still be served until `host.close`, which the
  ## caller calls next; the host goes on, and holds its state, until then.
  ## That is so after a `startServer` that failed, too.
  s.closed = true
  s.host.pump = nil
  s.provider.close()
  s.consent.close()
  when not defined(windows):
    removeFile(s.providerPath)
    removeFile(s.consentPath)
  releaseExclusiveFileLock(s.lock)

# ---------------------------------------------------------------------
# A minimal client, for the consent surface, tests and Nim providers.

type HostClient* = ref object
  sock: Stream
  events: Deque[seq[byte]]
    ## Events read while waiting for a response (§"Messages": an event
    ## carries no `outcome`), kept for `receiveEvent`.
  responses: Deque[seq[byte]]
    ## Responses read while waiting for an event, kept for `receive`.

when defined(windows):
  proc connectHost*(path: string;
                    level = ciIdentification): Future[HostClient] {.async.} =
    ## Connect to a host channel. `level` is the impersonation level the
    ## client grants; the protocol's is `ciIdentification`, and a host
    ## refuses a client it cannot identify.
    return HostClient(sock: await openPipe(path, level),
                      events: initDeque[seq[byte]](),
                      responses: initDeque[seq[byte]]())

  proc newHostClient*(pipe: PipeStream): HostClient =
    ## A client over a pipe the caller opened itself (`openPipeNow`), for
    ## a caller that must open it under another token.
    HostClient(sock: pipe, events: initDeque[seq[byte]](),
               responses: initDeque[seq[byte]]())
else:
  proc connectHost*(path: string): Future[HostClient] {.async.} =
    let sock = newAsyncSocket(Domain.AF_UNIX, SockType.SOCK_STREAM,
                              Protocol.IPPROTO_IP)
    await sock.connectUnix(path)
    return HostClient(sock: sock, events: initDeque[seq[byte]](),
                      responses: initDeque[seq[byte]]())

proc send*(c: HostClient; payload: seq[byte]) {.async.} =
  ## Send one request frame without waiting for its response.
  await c.sock.sendBytes(toWire(payload))

proc isEventFrame*(payload: openArray[byte]): bool =
  ## Whether a frame from the host is an event: a record with `kind` and
  ## no `outcome`.
  try:
    let v = decodeRecord(payload)
    v.field("outcome").isNil and not v.field("kind").isNil
  except AgentRefusal, CatchableError:
    false

proc receive*(c: HostClient): Future[seq[byte]] {.async.} =
  ## The next response frame, keeping any event that arrives first for
  ## `receiveEvent`; empty when the host closed the connection.
  if c.responses.len > 0:
    return c.responses.popFirst()
  while true:
    let f = await readFrame(c.sock)
    if f.len > 0 and isEventFrame(f):
      c.events.addLast f
      continue
    return f

proc receiveEvent*(c: HostClient): Future[seq[byte]] {.async.} =
  ## The next event frame, keeping any response that arrives first for
  ## `receive`; empty when the host closed the connection.
  if c.events.len > 0:
    return c.events.popFirst()
  while true:
    let f = await readFrame(c.sock)
    if f.len > 0 and not isEventFrame(f):
      c.responses.addLast f
      continue
    return f

proc pendingEvents*(c: HostClient): int =
  ## Events already read and not yet taken by `receiveEvent`.
  c.events.len

proc request*(c: HostClient; payload: seq[byte]): Future[seq[byte]] {.async.} =
  ## Send one request frame and wait for its response frame; empty when
  ## the host closed the connection.
  await c.send(payload)
  return await c.receive()

proc close*(c: HostClient) = c.sock.closeStream()
