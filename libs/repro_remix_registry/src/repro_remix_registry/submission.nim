## Handing one record to a registry's intake (`Remix-Registry.md`
## §"The Boundary vocabulary") from a host that serves others meanwhile.
##
## The record goes to the address the caller names and nowhere else: an
## answer that points to another place is returned as its status, never
## followed. Over https the server's certificate has to name the host, and
## without that check nothing is sent.
##
## The sender runs on the caller's `asyncdispatch` loop, under one deadline
## for connecting, sending and the answer together. It reads the status line
## and nothing after it, so an answer can neither be long nor drag on.
## Looking up a DNS name is the one step that blocks; the system's resolver
## bounds it.

import std/[asyncdispatch, asyncnet, monotimes, nativesockets, strutils, times, uri]

when defined(ssl):
  import std/[net, openssl]
  import repro_core/[tls_peer_name, tls_peer_name_errors]

const MaxStatusLine = 1024

type
  Registry* = object
    ## A registry's intake, ready to be sent to.
    host: string
    authority: string   ## the host and port as the origin writes them
    port: Port
    when defined(ssl):
      context: SslContext   ## nil for http

  Answer* = object
    reached*: bool
      ## Whether any of the record may have reached the registry. False is
      ## certain: nothing was sent.
    status*: int
      ## The HTTP status; 0 when no well-formed one arrived.
    problem*: string
      ## Why there is no status.

  Attempt = ref object
    socket: AsyncSocket
    sending: bool     ## the record may be on its way; never unset
    abandoned: bool   ## past its deadline: nothing more is sent
    status: int

proc openRegistry*(origin: string; caFile = ""): Registry =
  ## Get ready to send to `origin` (`https://<host>[:<port>]`, or `http`).
  ## Contacts nobody. Raises when a certificate could not be checked.
  let u = parseUri(origin)
  if u.scheme notin ["http", "https"] or u.hostname.len == 0:
    raise newException(ValueError, "not a registry's origin: " & origin.escape)
  result = Registry(host: u.hostname, authority: origin[u.scheme.len + 3 .. ^1],
    port: Port(if u.port.len > 0: parseInt(u.port)
               elif u.scheme == "https": 443 else: 80))
  if u.scheme == "https":
    when defined(ssl):
      result.context = contextForUrl(origin, caFile)
      noteNameRefusals(result.context)
    else:
      raise newException(ValueError, "this program was built without TLS")

proc statusOf(line: string): int =
  ## The status a status line states, or 0 when it is not one.
  if line.len >= 12 and line.startsWith("HTTP/1.") and line[8] == ' ' and
      line[9 .. 11].allCharsInSet(Digits) and (line.len == 12 or line[12] == ' '):
    parseInt(line[9 .. 11])
  else: 0

proc exchange(a: Attempt; r: Registry; request: string) {.async.} =
  let socket = await asyncnet.dial(r.host, r.port)
  if a.abandoned:
    socket.close()
    return
  a.socket = socket
  when defined(ssl):
    if not r.context.isNil:
      wrapConnectedSocket(r.context, socket, handshakeAsClient, r.host)
  # The first byte goes alone: by the time it has left, the server's
  # certificate has been accepted, and one byte is no record. Whether the
  # rest was tried is then known for certain. OpenSSL can't be asked
  # afterwards: a later failure puts it back to "in the handshake".
  await socket.send(request[0 .. 0])
  when defined(ssl):
    if socket.isSsl and SSL_in_init(socket.sslHandle) != 0:
      raise newException(IOError, "the connection ended in the TLS handshake")
  if a.abandoned:
    return
  a.sending = true
  await socket.send(request[1 .. ^1])
  if not a.abandoned:
    a.status = statusOf(await socket.recvLine(maxLength = MaxStatusLine))

proc sendRecord*(r: Registry; kind: string; payload: string;
                 wait: proc (ms: int); seconds = 60): Answer =
  ## POST one record. `wait` runs the thread's dispatcher for up to so many
  ## milliseconds; what else the caller serves goes on in it. An error out
  ## of it ends the attempt. Raises nothing for any of these.
  let a = Attempt()
  when defined(ssl): startNoting()
  let request = "POST /v1/submit/" & kind & " HTTP/1.1\r\nHost: " &
    r.authority & "\r\nContent-Type: application/octet-stream\r\n" &
    "Content-Length: " & $payload.len & "\r\nConnection: close\r\n\r\n" & payload
  let done = a.exchange(r, request)
  let deadline = getMonoTime() + initDuration(seconds = seconds)
  var interrupted = ""
  try:
    while not done.finished and getMonoTime() < deadline:
      wait(10)
  except CatchableError as e:
    interrupted = "the host was interrupted: " & e.msg.splitLines()[0]
  a.abandoned = true
  if not done.finished and interrupted.len > 0:
    result.problem = interrupted
  elif not done.finished:
    result.problem = "no answer within " & $seconds & " s"
  elif done.failed:
    let e = (ref CatchableError)(msg: done.error.msg.splitLines()[0])
    when defined(ssl): explain(e, r.host)
    result.problem = e.msg
  elif a.status == 0:
    result.problem = "the connection ended without an HTTP answer"
  result.reached = a.sending
  result.status = a.status
  if not a.socket.isNil:
    try: a.socket.close()
    except CatchableError: discard
