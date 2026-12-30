## A relay in front of a real binary-cache server that moves files at one
## chosen moment, so a test can place an eviction, or the end of one, between
## two requests of a client.
##
## Such an interleaving is a race between hosts: a cache sweeps after another
## host's publish, or another host restores an entry, while this client is
## between reading a manifest and acting on it. Two free-running clients would
## hit it once in a long while. The relay forwards every request to the server,
## with the headers the server reads for reads and publishes, and every answer
## back; only the timing is arranged. An eviction is
## the payload file moved away, as the soft-cap sweep leaves the server's disk,
## and moving it back is what a repeated publish of the same content does.

import std/[asyncdispatch, asynchttpserver, httpclient, os]

type
  RelayMoment* = enum
    rmAfterFirstManifest
      ## the server answered the first ``GET /manifests/`` with 200, and the
      ## client has not seen the answer yet
    rmBeforeFirstReplacement
      ## the first publish that names a manifest to replace has arrived, and
      ## the server has not seen it yet

  RelayConfig = object
    upstream: string
    moment: RelayMoment
    moves: seq[tuple[source, dest: string]]
    ready: ptr Channel[int]
    fired: ptr bool

  CacheRelay* = object
    url*: string
    ready: ptr Channel[int]
    firedFlag: ptr bool

proc fired*(r: CacheRelay): bool =
  ## Whether the moment came and the files were moved.
  r.firedFlag[]

proc relay(c: RelayConfig) {.thread.} =
  {.cast(gcsafe).}:
    proc arrange() =
      if c.fired[]: return
      for move in c.moves: moveFile(move.source, move.dest)
      c.fired[] = true

    proc handle(req: Request) {.async, gcsafe.} =
      {.cast(gcsafe).}:
        if c.moment == rmBeforeFirstReplacement and
            req.headers.hasKey("x-repro-replace-manifest"):
          arrange()
        let client = newHttpClient(timeout = 60_000)
        defer: client.close()
        for name in ["content-type", "x-repro-replace-manifest"]:
          if req.headers.hasKey(name):
            client.headers[name] = $req.headers[name]
        let path = req.url.path &
          (if req.url.query.len > 0: "?" & req.url.query else: "")
        let answer = client.request(c.upstream & path, req.reqMethod, req.body)
        let body = answer.body
        if c.moment == rmAfterFirstManifest and req.reqMethod == HttpGet and
            answer.code == Http200 and
            req.url.path.len > "/manifests/".len and
            req.url.path[0 ..< "/manifests/".len] == "/manifests/":
          arrange()
        var headers = newHttpHeaders()
        for name, value in answer.headers:
          if name notin ["content-length", "connection", "transfer-encoding"]:
            headers[name] = value
        await req.respond(answer.code, body, headers)

    let server = newAsyncHttpServer(maxBody = 64 * 1024 * 1024)
    server.listen(Port(0), "127.0.0.1")
    c.ready[].send(int(server.getPort))
    while true:
      waitFor server.acceptRequest(handle)

proc startCacheRelay*(upstream: string; moment: RelayMoment;
                      moves: seq[tuple[source, dest: string]]): CacheRelay =
  ## Starts a relay to ``upstream`` on a loopback port. It moves the files once,
  ## at ``moment``, and runs until the process exits.
  result.ready = createShared(Channel[int])
  result.ready[].open()
  result.firedFlag = createShared(bool)
  let thread = createShared(Thread[RelayConfig])
  createThread(thread[], relay, RelayConfig(upstream: upstream, moment: moment,
    moves: moves, ready: result.ready, fired: result.firedFlag))
  result.url = "http://127.0.0.1:" & $result.ready[].recv()
