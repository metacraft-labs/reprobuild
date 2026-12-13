## Local HTTP/1.1 and SSE transport + access-control layer for ``repro-daemon``
## IDE routes (`/v1/events`, `/v1/sessions/hcr-watch`, `/v1/sessions/{id}`,
## `/v1/projects/runnables`, `/v1/capabilities`).
##
## Served directly over the per-user daemon's AF_UNIX socket (multiplexed
## alongside binary `RBUD` IPC frames on the first 4 bytes of each connection)
## under the local Control API Access Control rules:
##   * Per-daemon 256-bit CSPRNG control token (`http-token`) and read token
##     (`http-token-read`) stored mode `0600` in a `0700` directory.
##   * Strict check order: Host -> Origin -> Bearer token (constant-time) ->
##     read-only refusal on mutating routes -> method -> Content-Type.

import std/[monotimes, net, os, strutils, sysrand, times]

import ./ipc
import ./protocol

when defined(posix):
  import std/posix except Time
  var O_NOFOLLOW_HTTP {.importc: "O_NOFOLLOW", header: "<fcntl.h>".}: cint

const
  DaemonHttpTokenBytes = 32
  DaemonHttpMaxHeaderLineBytes* = 8192
  DaemonHttpMaxHeaderCount* = 100
  DaemonHttpMaxBodyBytes* = 256 * 1024
  DaemonHttpReadTimeoutMs* = 5_000
  DaemonHttpWriteTimeoutMs* = 5_000

type
  DaemonHttpAccess* = object
    tokenDir*: string
    controlTokenPath*: string
    readTokenPath*: string
    controlToken*: string
    readToken*: string
    configuredHost*: string
    port*: int

  DaemonHttpHeader* = tuple[name, value: string]

  DaemonHttpRequest* = object
    httpMethod*: string
    rawTarget*: string
    path*: string
    query*: string
    headers*: seq[DaemonHttpHeader]
    body*: string
    valid*: bool
    errorStatus*: int
    errorMessage*: string

  DaemonHttpTokenClass* = enum
    htcNone
    htcRead
    htcControl

proc mintDaemonHttpToken*(): string =
  var bytes: array[DaemonHttpTokenBytes, byte]
  if not urandom(bytes):
    raise newException(IOError,
      "OS random number generator failed while minting daemon HTTP token")
  result = newStringOfCap(DaemonHttpTokenBytes * 2)
  for b in bytes:
    result.add(toHex(int(b), 2).toLowerAscii())

proc ensurePrivateTokenDir(dir: string) =
  createDir(dir)
  when defined(posix):
    discard chmod(dir.cstring, Mode(0o700))

proc writePrivateTokenFile(path, token: string) =
  when defined(posix):
    if unlink(path.cstring) != 0 and errno != ENOENT:
      raiseOSError(osLastError(), "cannot replace " & path)
    let fd = posix.open(path.cstring,
      O_WRONLY or O_CREAT or O_EXCL or O_NOFOLLOW_HTTP or O_CLOEXEC,
      Mode(0o600))
    if fd < 0:
      raiseOSError(osLastError(), "cannot create " & path)
    var ok = false
    try:
      if fchmod(fd, Mode(0o600)) != 0:
        raiseOSError(osLastError(), path)
      var written = 0
      while written < token.len:
        let n = posix.write(fd, unsafeAddr token[written], token.len - written)
        if n < 0:
          if errno == EINTR:
            continue
          raiseOSError(osLastError(), "cannot write " & path)
        written += n
      ok = true
    finally:
      discard posix.close(fd)
      if not ok:
        discard unlink(path.cstring)
  else:
    writeFile(path, token)

proc initDaemonHttpAccess*(stateDir, endpoint: string;
                           configuredHost = ""; port = 0): DaemonHttpAccess =
  ## Mint fresh control and read tokens and write them owner-only before the
  ## daemon publishes its endpoint.
  result.tokenDir = httpTokenDirForEndpoint(stateDir, endpoint)
  result.controlTokenPath = httpControlTokenPathForEndpoint(stateDir, endpoint)
  result.readTokenPath = httpReadTokenPathForEndpoint(stateDir, endpoint)
  result.controlToken = mintDaemonHttpToken()
  result.readToken = mintDaemonHttpToken()
  result.configuredHost = configuredHost
  result.port = port
  ensurePrivateTokenDir(result.tokenDir)
  writePrivateTokenFile(result.controlTokenPath, result.controlToken)
  writePrivateTokenFile(result.readTokenPath, result.readToken)

proc cleanupDaemonHttpAccess*(access: DaemonHttpAccess) =
  for path in [access.controlTokenPath, access.readTokenPath]:
    if path.len == 0:
      continue
    try: removeFile(path)
    except OSError: discard
  if access.tokenDir.len > 0:
    when defined(posix):
      discard rmdir(access.tokenDir.cstring)
    else:
      try:
        var empty = true
        for _ in walkDir(access.tokenDir):
          empty = false
          break
        if empty:
          removeDir(access.tokenDir)
      except OSError:
        discard

proc daemonHttpTokensEqual*(presented, expected: string): bool =
  ## Constant-time token comparison over ``expected.len``.
  var diff = presented.len xor expected.len
  for i in 0 ..< expected.len:
    let c = if i < presented.len: presented[i] else: '\0'
    diff = diff or (ord(c) xor ord(expected[i]))
  diff == 0 and expected.len > 0

proc stripHostBrackets(host: string): string =
  if host.len >= 2 and host[0] == '[' and host[^1] == ']':
    host[1 .. ^2]
  else:
    host

proc isDaemonLoopbackHost*(host: string): bool =
  let bare = stripHostBrackets(host)
  if cmpIgnoreCase(bare, "localhost") == 0:
    return true
  try:
    let address = parseIpAddress(bare)
    case address.family
    of IpAddressFamily.IPv4: address.address_v4[0] == 127
    of IpAddressFamily.IPv6: address == parseIpAddress("::1")
  except ValueError:
    false

proc splitDaemonHostPort*(value: string):
    tuple[host, port: string; ok: bool] =
  if value.len == 0:
    return ("", "", false)
  if value[0] == '[':
    let close = value.find(']')
    if close < 0:
      return ("", "", false)
    let rest = value[close + 1 .. ^1]
    if rest.len == 0:
      return (value[1 ..< close], "", true)
    if rest[0] != ':':
      return ("", "", false)
    return (value[1 ..< close], rest[1 .. ^1], true)
  case value.count(':')
  of 0: (value, "", true)
  of 1:
    let colon = value.find(':')
    (value[0 ..< colon], value[colon + 1 .. ^1], true)
  else: ("", "", false)

proc daemonHostAccepted(host, configuredHost: string): bool =
  host.len > 0 and (isDaemonLoopbackHost(host) or
    (configuredHost.len > 0 and
      cmpIgnoreCase(host, stripHostBrackets(configuredHost)) == 0))

proc daemonHttpHostHeaderAccepted*(hostHeader, configuredHost: string): bool =
  let parts = splitDaemonHostPort(hostHeader.strip())
  parts.ok and daemonHostAccepted(parts.host, configuredHost)

proc daemonHttpOriginAccepted*(origin, configuredHost: string;
                               port: int): bool =
  const scheme = "http://"
  if port <= 0 or not origin.startsWith(scheme):
    return false
  let rest = origin[scheme.len .. ^1]
  if rest.contains('/'):
    return false
  let parts = splitDaemonHostPort(rest)
  parts.ok and parts.port == $port and
    daemonHostAccepted(parts.host, configuredHost)

proc headerValues*(headers: openArray[DaemonHttpHeader];
                   name: string): seq[string] =
  for h in headers:
    if cmpIgnoreCase(h.name, name) == 0:
      result.add(h.value)

proc firstHeaderValue*(headers: openArray[DaemonHttpHeader];
                       name: string): string =
  for h in headers:
    if cmpIgnoreCase(h.name, name) == 0:
      return h.value
  ""

proc daemonHttpBearerToken*(values: openArray[string]): string =
  const scheme = "bearer "
  if values.len != 1 or values[0].len <= scheme.len or
      cmpIgnoreCase(values[0][0 ..< scheme.len], scheme) != 0:
    return ""
  values[0][scheme.len .. ^1].strip()

proc daemonHttpClassifyToken*(headers: openArray[DaemonHttpHeader];
                              access: DaemonHttpAccess): DaemonHttpTokenClass =
  let presented = daemonHttpBearerToken(headers.headerValues("Authorization"))
  if presented.len == 0:
    return htcNone
  let isControl = daemonHttpTokensEqual(presented, access.controlToken)
  let isRead = daemonHttpTokensEqual(presented, access.readToken)
  if isControl:
    htcControl
  elif isRead:
    htcRead
  else:
    htcNone

proc daemonHttpIsJsonMediaType*(values: openArray[string]): bool =
  values.len == 1 and
    cmpIgnoreCase(values[0].split(';')[0].strip(), "application/json") == 0

proc decodePercent*(raw: string): string =
  ## Decode RFC 3986 percent-encoding in query/path segments (leaving `+`
  ## literal so file paths containing `+` are preserved).
  result = newStringOfCap(raw.len)
  var i = 0
  while i < raw.len:
    if raw[i] == '%' and i + 2 < raw.len:
      try:
        let v = parseHexInt(raw[i + 1 .. i + 2])
        result.add(char(v))
        i += 3
        continue
      except ValueError:
        discard
    result.add(raw[i])
    inc i

proc splitPathAndQuery*(target: string): tuple[path, query: string] =
  let q = target.find('?')
  if q < 0:
    (path: target, query: "")
  else:
    (path: target[0 ..< q], query: target[q + 1 .. ^1])

proc queryParam*(query, name: string): tuple[found: bool; value: string] =
  if query.len == 0:
    return (false, "")
  for part in query.split('&'):
    let eq = part.find('=')
    if eq > 0 and part[0 ..< eq] == name:
      return (true, decodePercent(part[eq + 1 .. ^1]))
    elif eq < 0 and part == name:
      return (true, "")
  (false, "")

proc isHttpRequestPrefix*(prefix: openArray[byte]): bool =
  ## Distinguish an incoming HTTP/1.1 request from binary `RBUD` IPC frames on
  ## the first 4 bytes of a connection.
  if prefix.len < 4:
    return false
  let s = $char(prefix[0]) & $char(prefix[1]) & $char(prefix[2]) &
    $char(prefix[3])
  s in ["GET ", "POST", "DELE", "HEAD", "PUT ", "OPTI", "PATC"]

proc remainingMs(deadline: MonoTime): int =
  max(0, int((deadline - getMonoTime()).inMilliseconds))

proc readLineFromConn(conn: IpcConn; seed: string; deadline: MonoTime):
    tuple[line: string; ok: bool] =
  result.line = seed
  while true:
    let left = remainingMs(deadline)
    if left <= 0:
      return (result.line, false)
    var b: seq[byte]
    try:
      b = conn.recvBytesExact(1, left)
    except CatchableError:
      return (result.line, false)
    if b.len == 0:
      return (result.line, false)
    let ch = char(b[0])
    if ch == '\n':
      if result.line.len > 0 and result.line[^1] == '\r':
        result.line.setLen(result.line.len - 1)
      return (result.line, true)
    if result.line.len >= DaemonHttpMaxHeaderLineBytes:
      return (result.line, false)
    result.line.add(ch)

proc readDaemonHttpRequest*(conn: IpcConn; prefix: openArray[byte];
                            timeoutMs = DaemonHttpReadTimeoutMs):
    DaemonHttpRequest =
  ## Parse one HTTP/1.1 request from ``conn`` given the 4-byte ``prefix``
  ## already read for protocol multiplexing.
  let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
  var seed = newString(prefix.len)
  for i, b in prefix:
    seed[i] = char(b)
  let (requestLine, reqOk) = readLineFromConn(conn, seed, deadline)
  if not reqOk or requestLine.len == 0:
    result.errorStatus = 400
    result.errorMessage = "malformed HTTP request line"
    return
  let parts = requestLine.splitWhitespace()
  if parts.len < 2:
    result.errorStatus = 400
    result.errorMessage = "malformed HTTP request line"
    return
  result.httpMethod = parts[0].toUpperAscii()
  result.rawTarget = parts[1]
  let pq = splitPathAndQuery(result.rawTarget)
  result.path = pq.path
  result.query = pq.query

  while true:
    let (line, ok) = readLineFromConn(conn, "", deadline)
    if not ok:
      result.errorStatus = 400
      result.errorMessage = "truncated HTTP headers"
      return
    if line.len == 0:
      break
    if result.headers.len >= DaemonHttpMaxHeaderCount:
      result.errorStatus = 431
      result.errorMessage = "too many HTTP headers"
      return
    let colon = line.find(':')
    if colon <= 0:
      result.errorStatus = 400
      result.errorMessage = "malformed HTTP header"
      return
    result.headers.add((
      name: line[0 ..< colon].strip(),
      value: line[colon + 1 .. ^1].strip()))

  let lengths = result.headers.headerValues("Content-Length")
  if lengths.len > 1:
    result.errorStatus = 400
    result.errorMessage = "duplicate Content-Length header"
    return
  if lengths.len == 1:
    var contentLen = 0
    try:
      contentLen = parseInt(lengths[0].strip())
    except ValueError:
      result.errorStatus = 400
      result.errorMessage = "invalid Content-Length header"
      return
    if contentLen < 0 or contentLen > DaemonHttpMaxBodyBytes:
      result.errorStatus = 413
      result.errorMessage = "request body exceeds size limit"
      return
    if contentLen > 0:
      let left = remainingMs(deadline)
      if left <= 0:
        result.errorStatus = 408
        result.errorMessage = "timed out reading request body"
        return
      try:
        let rawBody = conn.recvBytesExact(contentLen, left)
        result.body = newString(rawBody.len)
        for i, b in rawBody:
          result.body[i] = char(b)
      except CatchableError:
        result.errorStatus = 400
        result.errorMessage = "truncated request body"
        return

  result.valid = true

proc httpStatusReason(status: int): string =
  case status
  of 200: "OK"
  of 201: "Created"
  of 202: "Accepted"
  of 400: "Bad Request"
  of 401: "Unauthorized"
  of 403: "Forbidden"
  of 404: "Not Found"
  of 405: "Method Not Allowed"
  of 408: "Request Timeout"
  of 409: "Conflict"
  of 413: "Payload Too Large"
  of 415: "Unsupported Media Type"
  of 431: "Request Header Fields Too Large"
  of 500: "Internal Server Error"
  of 503: "Service Unavailable"
  else: "Error"

proc sendDaemonHttpResponse*(conn: IpcConn; status: int;
                             contentType, body: string;
                             extraHeaders = "";
                             timeoutMs = DaemonHttpWriteTimeoutMs) =
  let response =
    "HTTP/1.1 " & $status & " " & httpStatusReason(status) & "\r\n" &
    "Content-Type: " & contentType & "\r\n" &
    "Content-Length: " & $body.len & "\r\n" &
    extraHeaders &
    "Connection: close\r\n\r\n" & body
  conn.sendByteString(response, timeoutMs = timeoutMs)

proc sendDaemonHttpJson*(conn: IpcConn; status: int; body: string;
                         extraHeaders = "") =
  let payload =
    if body.endsWith("\n"): body
    else: body & "\n"
  conn.sendDaemonHttpResponse(status, "application/json", payload,
    extraHeaders = extraHeaders)

proc sendDaemonSseHeaders*(conn: IpcConn; timeoutMs = DaemonHttpWriteTimeoutMs) =
  conn.sendByteString(
    "HTTP/1.1 200 OK\r\n" &
    "Content-Type: text/event-stream; charset=utf-8\r\n" &
    "Cache-Control: no-cache\r\n" &
    "Connection: keep-alive\r\n" &
    "X-Accel-Buffering: no\r\n\r\n",
    timeoutMs = timeoutMs)

proc sendDaemonSseHeartbeat*(conn: IpcConn;
                             timeoutMs = DaemonHttpWriteTimeoutMs) =
  conn.sendByteString(": heartbeat\n\n", timeoutMs = timeoutMs)

proc checkDaemonHttpAccess*(req: DaemonHttpRequest; access: DaemonHttpAccess;
                            isMutatingRoute: bool):
    tuple[allowed: bool; status: int; body: string; extraHeaders: string;
          tokenClass: DaemonHttpTokenClass] =
  ## Enforce Host -> Origin -> Bearer token -> read-only check on mutating
  ## routes, in the exact order required by Control API Access Control.
  let hosts = req.headers.headerValues("Host")
  if hosts.len != 1 or
      not daemonHttpHostHeaderAccepted(hosts[0], access.configuredHost):
    return (false, 403, "{\"error\":\"Host is not this API\"}", "", htcNone)
  let origins = req.headers.headerValues("Origin")
  if origins.len > 1 or (origins.len == 1 and
      not daemonHttpOriginAccepted(origins[0], access.configuredHost,
        access.port)):
    return (false, 403, "{\"error\":\"cross-origin requests are refused\"}",
      "", htcNone)
  let tokenClass = daemonHttpClassifyToken(req.headers, access)
  if tokenClass == htcNone:
    return (false, 401, "{\"error\":\"the session token is required\"}",
      "WWW-Authenticate: Bearer\r\n", htcNone)
  if isMutatingRoute and tokenClass == htcRead:
    return (false, 403,
      "{\"error\":\"read-only token\",\"reason\":\"read-only\"}", "", tokenClass)
  (true, 200, "", "", tokenClass)
