## Live Unix-socket integration test for repro-daemon protocol 1.2 IDE
## interfaces:
##   * boots an isolated real `runUserDaemonForeground` process on a unique
##     temporary Unix socket (never touching the host's user daemon)
##   * verifies capability advertisement via binary IPC (`udkHelloAck`/
##     `udkStatus`) and HTTP `GET /v1/capabilities`
##   * enforces Control API Access Control (`Host`, `Origin`, Bearer control
##     vs read-only token, `401`/`403`/`405`/`400`/`404`)
##   * connects concurrent real SSE clients to `GET /v1/events?projectRoot=...`,
##     triggers a watch session and build/HCR/diagnostic events,
##     verifies strict ordering, monotonic `id:`, exact `event:`/`data:` frames,
##     symlink canonicalization, and zero cross-project leakage
##   * verifies passive disconnect safety (disconnecting an SSE observer never
##     mutates/cancels active sessions), `Last-Event-ID` bounded replay and
##     `replayGap: true` on out-of-range/prior-generation cursors
##   * verifies `DELETE /v1/sessions/{id}` idempotency and unknown-id 404
##   * verifies `GET /v1/projects/runnables?projectRoot=...` and binary IPC
##     parity (`requestUserDaemonRunnables`, `requestUserDaemonHcrWatchStop`,
##     `requestUserDaemonProjectSubscribe`)
##   * verifies that `POST /v1/sessions/hcr-watch` and
##     `requestUserDaemonHcrWatchStart` start nothing: the daemon refuses both

when not defined(posix):
  import std/[strutils, unittest]
  import repro_daemon_core/protocol
  suite "live Unix-socket IDE daemon integration":
    test "IDE feature flags are advertised on non-POSIX hosts":
      check UserDaemonProtocolMajor == 1'u16
      check UserDaemonProtocolMinor == 2'u16
      let flags = UserDaemonFeatureFlags.split(',')
      check "project-event-subscribe" in flags
      check "hcr-events" in flags
      check "hcr-watch-routing" in flags
      check "structured-diagnostics" in flags
      check "runnables-discovery" in flags
else:
  import std/[json, net, os, osproc, posix, strutils, times, unittest]

  import repro_core/ambient_execution
  import repro_daemon_core
  import repro_dev_env_engine/directory_trust

  proc serveLiveTestDaemon(endpoint, stateDir, logPath: string): int =
    # Register a real build executor that emits a Clang compiler error and a
    # clean build completion so we verify automatic structured-diagnostic
    # extraction and build fan-out over live SSE.
    setUserDaemonBuildExecutor(proc(request: UserDaemonBuildRequest;
        emit: UserDaemonBuildEmit;
        cancelCheck: UserDaemonBuildCancelCheck): int =
      if cancelCheck != nil:
        discard cancelCheck()
      emit(bekDiagnostic,
        request.projectRoot & "/src/flame_sim.cpp:238:5: error: " &
        "use of undeclared identifier 'g_prev_turb_missing' [-Wundeclared_var_use]",
        false, 0, "error", "{\"stream\":\"stderr\"}")
      emit(bekFinished, "build finished for " & request.target, true, 1,
        "error", "{\"target\":" & $(%request.target) & "}")
      1)

    # Register a watch executor that emits canonical `hcr_compiling`,
    # `hcr_patch_planned`, `hcr_reloaded`, and `hcr_failed` events, as
    # `repro watch` with its `--hcr-*` options does, and stays alive in
    # `watching` state until `cancelCheck()` fires.
    setUserDaemonWatchExecutor(proc(request: UserDaemonWatchRequest;
        emit: UserDaemonWatchEmit;
        cancelCheck: UserDaemonWatchCancelCheck;
        admitted: UserDaemonWatchAdmitted): int =
      admitted()
      emit(bekDiagnostic, "hcr compiling", false, 0, "info",
        hcrCompilingPayloadJson(request.target, ["src/flame_sim.cpp"],
          cycleId = 1, generation = 4),
        @[request.projectRoot / "src"], "compiling")
      emit(bekDiagnostic, "hcr patch planned", false, 0, "info",
        hcrPatchPlannedPayloadJson(request.target, "patch-4-9f3a1c",
          generation = 4, changedSymbols = ["on_burst_reset"],
          objectDigest = "blake3:deadbeef"),
        @[request.projectRoot / "src"], "planned")
      emit(bekDiagnostic, "hcr reloaded", false, 0, "info",
        hcrReloadedPayloadJson(request.target, "patch-4-9f3a1c",
          generation = 4, changedFiles = ["src/flame_sim.cpp"],
          changedSymbols = ["on_burst_reset"],
          targetPid = 48120'i64,
          occurredAtUnixMs = 1765500000123'i64, durationMs = 37,
          objectDigest = "blake3:deadbeef", sourceDigest = "blake3:cafebabe",
          symbolCount = 128),
        @[request.projectRoot / "src"], "reloaded")
      emit(bekDiagnostic, "hcr cycle failed", false, 0, "error",
        hcrFailedPayloadJson(request.target, "patch-5-err", generation = 5,
          reason = "compilation error",
          diagnostics = [StructuredDiagnostic(
            file: "src/flame_sim.cpp", line: 238, col: 5,
            endLine: 238, endCol: 29, severity: "error",
            message: "use of undeclared identifier 'g_prev_turb_missing'",
            code: "undeclared_var_use", target: request.target)]),
        @[request.projectRoot / "src"], "failed")

      while not cancelCheck() and endpointExistsLocal(endpoint):
        sleep(25)
      0)

    # Register a deterministic runnables resolver returning the full schema.
    setUserDaemonRunnablesResolver(proc(projectRoot: string;
        requireAllowed: UserDaemonRequireAllowed): DaemonRunnablesDocument =
      DaemonRunnablesDocument(
        projectRoot: projectRoot,
        runnables: @[
          DaemonRunnableEntry(
            name: "flame-client",
            kind: "hcr",
            description: "Build and hot-reload the Flame particle client",
            isDefault: true,
            hcrCapable: true,
            activities: @["default", "debugging"]),
          DaemonRunnableEntry(
            name: "build",
            kind: "build",
            description: "Build all default targets",
            isDefault: true,
            hcrCapable: false,
            activities: @["default"]),
          DaemonRunnableEntry(
            name: "test",
            kind: "test",
            description: "Run project unit and integration tests",
            isDefault: true,
            hcrCapable: false,
            activities: @["default", "testing"])
        ]))

    var cfg = defaultUserDaemonConfig(foreground = true)
    cfg.endpoint = endpoint
    cfg.stateDir = stateDir
    cfg.logPath = logPath
    runUserDaemonForeground(cfg)

  # Self-exec dispatch when invoked as the isolated daemon child.
  if paramCount() == 4 and paramStr(1) == "--serve-live-ide-daemon":
    quit(serveLiveTestDaemon(paramStr(2), paramStr(3), paramStr(4)))

  const NoHotReload = "repro-daemon does not start hot-reload sessions"

  type
    RawHttpResponse = object
      status: int
      headers: seq[tuple[name, value: string]]
      body: string

    SseFrame = object
      id: uint64
      event: string
      data: string

  proc headerOf(resp: RawHttpResponse; name: string): string =
    for h in resp.headers:
      if cmpIgnoreCase(h.name, name) == 0:
        return h.value
    ""

  proc urlEncodeQuery(s: string): string =
    for ch in s:
      if ch in {'a'..'z', 'A'..'Z', '0'..'9', '-', '_', '.', '~'}:
        result.add(ch)
      else:
        result.add("%" & toHex(ord(ch), 2))

  proc httpRequestUnix(endpoint, httpMethod, target: string;
                       extraHeaders: openArray[tuple[name, value: string]] = [];
                       body = ""): RawHttpResponse =
    var sock = newSocket(AF_UNIX, SOCK_STREAM, IPPROTO_NONE)
    defer: sock.close()
    sock.connectUnix(endpoint)
    var req = httpMethod & " " & target & " HTTP/1.1\r\n"
    for h in extraHeaders:
      req.add(h.name & ": " & h.value & "\r\n")
    if body.len > 0:
      req.add("Content-Length: " & $body.len & "\r\n")
    req.add("Connection: close\r\n\r\n" & body)
    sock.send(req)

    let statusLine = sock.recvLine(timeout = 5000)
    let statusParts = statusLine.splitWhitespace()
    if statusParts.len >= 2:
      result.status = parseInt(statusParts[1])
    var contentLen = -1
    while true:
      let line = sock.recvLine(timeout = 5000)
      if line.len == 0 or line == "\r\n":
        break
      let colon = line.find(':')
      if colon > 0:
        let k = line[0 ..< colon].strip()
        let v = line[colon + 1 .. ^1].strip()
        result.headers.add((k, v))
        if cmpIgnoreCase(k, "Content-Length") == 0:
          contentLen = parseInt(v)
    if contentLen > 0:
      result.body = sock.recv(contentLen, timeout = 5000)
    elif contentLen < 0:
      while true:
        try:
          let chunk = sock.recv(4096, timeout = 500)
          if chunk.len == 0:
            break
          result.body.add(chunk)
        except TimeoutError:
          break

  proc openSseUnix(endpoint, target, token: string;
                   lastEventId = ""): tuple[sock: Socket; status: int;
                                            contentType: string] =
    var sock = newSocket(AF_UNIX, SOCK_STREAM, IPPROTO_NONE)
    sock.connectUnix(endpoint)
    var req = "GET " & target & " HTTP/1.1\r\n" &
      "Host: localhost\r\n" &
      "Accept: text/event-stream\r\n" &
      "Authorization: Bearer " & token & "\r\n"
    if lastEventId.len > 0:
      req.add("Last-Event-ID: " & lastEventId & "\r\n")
    req.add("\r\n")
    sock.send(req)
    let statusLine = sock.recvLine(timeout = 5000)
    let parts = statusLine.splitWhitespace()
    result.status = if parts.len >= 2: parseInt(parts[1]) else: 0
    while true:
      let line = sock.recvLine(timeout = 5000)
      if line.len == 0 or line == "\r\n":
        break
      let colon = line.find(':')
      if colon > 0 and cmpIgnoreCase(line[0 ..< colon].strip(),
          "Content-Type") == 0:
        result.contentType = line[colon + 1 .. ^1].strip()
    result.sock = sock

  proc readNextSseFrame(sock: Socket; timeoutMs = 4000;
                        frame: var SseFrame): bool =
    var idVal = 0'u64
    var evName = ""
    var dataLines: seq[string] = @[]
    var sawField = false
    let deadline = epochTime() + float(timeoutMs) / 1000.0
    while epochTime() < deadline:
      let rem = max(1, int((deadline - epochTime()) * 1000.0))
      var line = ""
      try:
        line = sock.recvLine(timeout = rem)
      except TimeoutError:
        return false
      if line == "\r\n" or line == "":
        if sawField:
          frame = SseFrame(id: idVal, event: evName,
            data: dataLines.join("\n"))
          return true
        continue
      if line.startsWith(":"):
        # Heartbeat / SSE comment — ignore and keep reading.
        continue
      if line.startsWith("id:"):
        idVal = uint64(parseBiggestUInt(line[3 .. ^1].strip()))
        sawField = true
      elif line.startsWith("event:"):
        evName = line[6 .. ^1].strip()
        sawField = true
      elif line.startsWith("data:"):
        dataLines.add(line[5 .. ^1].strip())
        sawField = true
    false

  proc shortTestRoot(): string =
    ## Keep AF_UNIX socket paths well within platform `sun_path` bounds.
    let candidate = getTempDir() / ("rbide-" & $getCurrentProcessId() & "-" &
      $(getTime().nanosecond mod 1_000_000))
    if ipcEndpointFits(candidate / "hcr-target.sock"):
      result = candidate
    else:
      result = "/tmp" / ("rbide-" & $getCurrentProcessId() & "-" &
        $(getTime().nanosecond mod 1_000_000))
    createDir(result)

  suite "live Unix-socket repro-daemon IDE protocol 1.2 integration":

    test "end-to-end capabilities, access control, SSE fan-out, isolation, no hot-reload start, watch events, replay, and runnables":
      let root = shortTestRoot()
      defer: removeDir(root)

      let endpoint = root / "d.sock"
      let stateDir = root / "state"
      let logPath = stateDir / "logs" / "repro-daemon.log"
      let projectA = root / "proj-a"
      let projectALink = root / "proj-a-link"
      let projectB = root / "proj-b"
      createDir(projectA / "src")
      createDir(projectB / "src")
      createSymlink(projectA, projectALink)
      let canonProjectA = canonicalizeProjectRoot(projectA)
      let canonProjectB = canonicalizeProjectRoot(projectB)

      # The daemon and this test's `repro allow` share a configuration
      # directory of their own. The user allowed project A.
      putEnv("XDG_CONFIG_HOME", root / "config")
      writeAllowRecord(canonProjectA)

      let daemonProc = uncontrolledStartProcess(
        getAppFilename(),
        args = ["--serve-live-ide-daemon", endpoint, stateDir, logPath],
        options = {poStdErrToStdOut})
      defer:
        try:
          discard requestUserDaemonShutdown(endpoint)
        except CatchableError:
          try: daemonProc.terminate() except CatchableError: discard
        discard daemonProc.waitForExit(timeout = 5000)
        daemonProc.close()

      # 1. Wait for live daemon and verify binary IPC capability advertisement.
      let status = waitForUserDaemonStatus(endpoint, timeoutMs = 10_000)
      require status.running
      check status.protocolMajor == 1'u16
      check status.protocolMinor == 2'u16
      let ipcFlags = status.featureFlags.split(',')
      for flag in [
        "project-event-subscribe",
        "hcr-events",
        "hcr-watch-routing",
        "structured-diagnostics",
        "runnables-discovery"
      ]:
        check flag in ipcFlags
      require status.httpTokenPath.len > 0
      require status.httpReadTokenPath.len > 0
      require fileExists(status.httpTokenPath)
      require fileExists(status.httpReadTokenPath)

      let controlToken = readFile(status.httpTokenPath).strip()
      let readToken = readFile(status.httpReadTokenPath).strip()
      check controlToken.len == 64
      check readToken.len == 64
      check controlToken != readToken

      # 2. Verify HTTP /v1/capabilities and Control API Access Control.
      let capsResp = httpRequestUnix(endpoint, "GET", "/v1/capabilities",
        @[("Host", "localhost"),
          ("Authorization", "Bearer " & readToken)])
      require capsResp.status == 200
      let capsJson = parseJson(capsResp.body)
      check capsJson["schemaId"].getStr() == CapabilitiesSchemaId
      check capsJson["protocolMajor"].getInt() == 1
      check capsJson["protocolMinor"].getInt() == 2
      var httpFeatures: seq[string] = @[]
      for item in capsJson["features"]:
        httpFeatures.add(item.getStr())
      for flag in [
        "project-event-subscribe",
        "hcr-events",
        "hcr-watch-routing",
        "structured-diagnostics",
        "runnables-discovery"
      ]:
        check flag in httpFeatures

      # Missing/bad Host -> 403.
      let badHost = httpRequestUnix(endpoint, "GET", "/v1/capabilities",
        @[("Host", "attacker.example"),
          ("Authorization", "Bearer " & controlToken)])
      check badHost.status == 403

      # Any Origin on AF_UNIX -> 403.
      let badOrigin = httpRequestUnix(endpoint, "GET", "/v1/capabilities",
        @[("Host", "localhost"),
          ("Origin", "http://localhost:3000"),
          ("Authorization", "Bearer " & controlToken)])
      check badOrigin.status == 403

      # Missing Bearer token -> 401 + WWW-Authenticate: Bearer.
      let noAuth = httpRequestUnix(endpoint, "GET", "/v1/capabilities",
        @[("Host", "localhost")])
      check noAuth.status == 401
      check "Bearer" in noAuth.headerOf("WWW-Authenticate")

      # Read-only token refused on mutating POST /v1/sessions/hcr-watch -> 403.
      let readPost = httpRequestUnix(endpoint, "POST", "/v1/sessions/hcr-watch",
        @[("Host", "localhost"),
          ("Authorization", "Bearer " & readToken),
          ("Content-Type", "application/json")],
        body = "{}")
      check readPost.status == 403
      let readPostErr = parseJson(readPost.body)
      check readPostErr["error"].getStr() == "read-only token"
      check readPostErr["reason"].getStr() == "read-only"

      # The control token starts no hot-reload session either, and the answer
      # does not depend on what the request holds.
      let badCt = httpRequestUnix(endpoint, "POST", "/v1/sessions/hcr-watch",
        @[("Host", "localhost"),
          ("Authorization", "Bearer " & controlToken),
          ("Content-Type", "text/plain")],
        body = "{}")
      check badCt.status == 403
      check parseJson(badCt.body) == %*{"error": NoHotReload}

      # Wrong method with control token -> 405.
      let badMethod = httpRequestUnix(endpoint, "GET", "/v1/sessions/hcr-watch",
        @[("Host", "localhost"),
          ("Authorization", "Bearer " & controlToken)])
      check badMethod.status == 405

      # Invalid/relative projectRoot -> 400 across all project-scoped routes.
      let relEvents = httpRequestUnix(endpoint, "GET",
        "/v1/events?projectRoot=relative/path",
        @[("Host", "localhost"),
          ("Authorization", "Bearer " & readToken)])
      check relEvents.status == 400
      let relRunnables = httpRequestUnix(endpoint, "GET",
        "/v1/projects/runnables?projectRoot=relative/path",
        @[("Host", "localhost"),
          ("Authorization", "Bearer " & readToken)])
      check relRunnables.status == 400

      # 3. Connect two concurrent passive SSE clients:
      #    - sseA watches projectA via symlink (testing canonicalization)
      #    - sseB watches projectB (negative isolation test)
      var sseA = openSseUnix(endpoint,
        "/v1/events?projectRoot=" & urlEncodeQuery(projectALink), readToken)
      defer:
        if sseA.sock != nil:
          try: sseA.sock.close() except CatchableError: discard
      require sseA.status == 200
      check sseA.contentType.startsWith("text/event-stream")

      var sseB = openSseUnix(endpoint,
        "/v1/events?projectRoot=" & urlEncodeQuery(canonProjectB), readToken)
      defer:
        if sseB.sock != nil:
          try: sseB.sock.close() except CatchableError: discard
      require sseB.status == 200

      var snapA: SseFrame
      require readNextSseFrame(sseA.sock, 3000, snapA)
      check snapA.event == "snapshot"
      let snapAJson = parseJson(snapA.data)
      check snapAJson["schemaId"].getStr() == ProjectSnapshotSchemaId
      check snapAJson["projectRoot"].getStr() == canonProjectA
      check snapAJson["replayGap"].getBool() == false
      check snapAJson["projectState"].getStr() == "idle"

      var snapB: SseFrame
      require readNextSseFrame(sseB.sock, 3000, snapB)
      check snapB.event == "snapshot"
      check parseJson(snapB.data)["projectRoot"].getStr() == canonProjectB

      # 4. POST /v1/sessions/hcr-watch starts nothing, not even for project A,
      #    which the user allowed. The events come from a watch session.
      let hcrSockPath = root / "ct-hcr.sock"
      let hcrResp = httpRequestUnix(endpoint, "POST", "/v1/sessions/hcr-watch",
        @[("Host", "localhost"),
          ("Authorization", "Bearer " & controlToken),
          ("Content-Type", "application/json")],
        body = $(%*{
          "projectRoot": projectALink,
          "target": "flame-client",
          "hcrSocketPath": hcrSockPath,
          "targetPid": 48120,
          "debounceMs": 100,
          "detachOnDisconnect": false,
          "hcrMode": "direct",
          "hcrDebug": "embedded"
        }))
      check hcrResp.status == 403
      check parseJson(hcrResp.body) == %*{"error": NoHotReload}
      check requestUserDaemonSessions(endpoint = endpoint).len == 0
      check not endpointExistsLocal(hcrSockPath)

      proc startWatch(runId: string): UserDaemonWatchResult =
        requestUserDaemonWatchStart(
          UserDaemonWatchRequest(
            runId: runId,
            target: "flame-client",
            workingDir: canonProjectA,
            projectRoot: canonProjectA,
            publicCliPath: getAppFilename(),
            engineDigest: status.runningHash,
            detached: true),
          endpoint = endpoint)
      let watch = startWatch("watch-ide-1")
      require watch.supported
      require watch.exitCode == 0
      let sessionId = watch.sessionId
      check sessionId == "watch-ide-1"

      # 5. Also trigger a real binary IPC build request on projectA to verify
      #    all-initiator fan-out + automatic structured-diagnostic extraction.
      let buildRes = requestUserDaemonBuild(
        UserDaemonBuildRequest(
          runId: "build-ide-1",
          target: "flame-client",
          workingDir: canonProjectA,
          projectRoot: canonProjectA,
          publicCliPath: getAppFilename(),
          engineDigest: status.runningHash,
          attached: true,
          cancelOnDisconnect: false),
        endpoint = endpoint)
      check buildRes.exitCode == 1

      # 6. Collect live SSE frames from sseA and verify ordering, monotonic
      #    event IDs, HCR phases, and structured diagnostics.
      var receivedA: seq[SseFrame] = @[]
      var sawPhases: seq[string] = @[]
      var sawStructuredDiag = false
      var sawBuildFinished = false
      var prevId = 0'u64
      var idAfterCompiling = 0'u64
      let collectDeadline = epochTime() + 6.0
      while epochTime() < collectDeadline and
          (sawPhases.len < 4 or not sawStructuredDiag or not sawBuildFinished):
        var f: SseFrame
        if not readNextSseFrame(sseA.sock, 500, f):
          continue
        check f.id > prevId
        prevId = f.id
        receivedA.add(f)
        let dataNode = parseJson(f.data)
        check dataNode["schemaId"].getStr() == BuildEventSchemaId
        check dataNode["projectRoot"].getStr() == canonProjectA
        let rawPayload = dataNode{"payloadJson"}.getStr()
        let payloadObj =
          if rawPayload.len > 0: parseJson(rawPayload)
          else: newJObject()
        if payloadObj.kind == JObject and payloadObj.hasKey("hcrPhase"):
          let phase = payloadObj["hcrPhase"].getStr()
          check f.event == "hcr"
          sawPhases.add(phase)
          if phase == "hcr_compiling":
            idAfterCompiling = f.id
          if phase == "hcr_reloaded":
            check payloadObj["generation"].getInt() == 4
            check payloadObj["targetPid"].getBiggestInt() == 48120'i64
            check payloadObj["durationMs"].getBiggestInt() == 37'i64
        if f.event == "diagnostic" and payloadObj.kind == JObject and
            payloadObj.hasKey("diagnostic"):
          let d = payloadObj["diagnostic"]
          check d["file"].getStr() == "src/flame_sim.cpp"
          check d["line"].getInt() == 238
          check d["col"].getInt() == 5
          check d["severity"].getStr() == "error"
          check d["code"].getStr() == "undeclared_var_use"
          check d["target"].getStr() == "flame-client"
          sawStructuredDiag = true
        if dataNode["command"].getStr() == "build" and
            dataNode["kind"].getStr() == "finished":
          sawBuildFinished = true

      check sawPhases == @["hcr_compiling", "hcr_patch_planned",
        "hcr_reloaded", "hcr_failed"]
      check sawStructuredDiag
      check sawBuildFinished
      check idAfterCompiling > 0'u64

      # Negative isolation check: sseB (projectB) MUST receive zero leaked events!
      var leakedFrame: SseFrame
      check not readNextSseFrame(sseB.sock, 400, leakedFrame)

      # 7. Passive observer disconnect MUST NOT mutate or stop the watch session.
      sseA.sock.close()
      sseA.sock = nil
      sleep(100)
      let stillWatching = httpRequestUnix(endpoint, "GET",
        "/v1/sessions/" & sessionId,
        @[("Host", "localhost"),
          ("Authorization", "Bearer " & readToken)])
      require stillWatching.status == 200
      check parseJson(stillWatching.body)["state"].getStr() == "watching"

      # 8. Reconnect with Last-Event-ID and verify bounded replay + snapshot HCR state.
      var sseReplay = openSseUnix(endpoint,
        "/v1/events?projectRoot=" & urlEncodeQuery(canonProjectA), readToken,
        lastEventId = $idAfterCompiling)
      defer:
        try: sseReplay.sock.close() except CatchableError: discard
      require sseReplay.status == 200
      var replaySnap: SseFrame
      require readNextSseFrame(sseReplay.sock, 3000, replaySnap)
      check replaySnap.event == "snapshot"
      let replaySnapJson = parseJson(replaySnap.data)
      check replaySnapJson["replayGap"].getBool() == false
      check replaySnapJson["activeSessions"].len == 1
      check replaySnapJson["hcr"].len == 1
      check replaySnapJson["hcr"][0]["target"].getStr() == "flame-client"
      check replaySnapJson["hcr"][0]["patchId"].getStr() == "patch-5-err"
      check replaySnapJson["hcr"][0]["state"].getStr() == "failed"
      check replaySnapJson["hcr"][0]["generation"].getInt() == 5
      check replaySnapJson["hcr"][0]["symbolTable"]["objectDigest"].getStr() ==
        "blake3:deadbeef"
      check replaySnapJson["hcr"][0]["symbolTable"]["symbolCount"].getInt() == 128

      var replayedPhases: seq[string] = @[]
      for _ in 0 ..< 16:
        var rf: SseFrame
        if not readNextSseFrame(sseReplay.sock, 300, rf):
          break
        check rf.id > idAfterCompiling
        let rawP = parseJson(rf.data){"payloadJson"}.getStr()
        let p = if rawP.len > 0: parseJson(rawP) else: newJObject()
        if p.kind == JObject and p.hasKey("hcrPhase"):
          replayedPhases.add(p["hcrPhase"].getStr())
      check replayedPhases == @["hcr_patch_planned", "hcr_reloaded", "hcr_failed"]

      # Prior-generation / out-of-range Last-Event-ID sets replayGap = true.
      var sseGap = openSseUnix(endpoint,
        "/v1/events?projectRoot=" & urlEncodeQuery(canonProjectA), readToken,
        lastEventId = "999999")
      defer:
        try: sseGap.sock.close() except CatchableError: discard
      var gapSnap: SseFrame
      require readNextSseFrame(sseGap.sock, 3000, gapSnap)
      check parseJson(gapSnap.data)["replayGap"].getBool() == true

      # 9. DELETE /v1/sessions/{id} stops cleanly, is idempotent, and 404s on unknown.
      let delReadOnly = httpRequestUnix(endpoint, "DELETE",
        "/v1/sessions/" & sessionId,
        @[("Host", "localhost"),
          ("Authorization", "Bearer " & readToken)])
      check delReadOnly.status == 403

      let delResp = httpRequestUnix(endpoint, "DELETE",
        "/v1/sessions/" & sessionId,
        @[("Host", "localhost"),
          ("Authorization", "Bearer " & controlToken)])
      require delResp.status == 200
      check parseJson(delResp.body)["state"].getStr() == "stopped"

      let delAgain = httpRequestUnix(endpoint, "DELETE",
        "/v1/sessions/" & sessionId,
        @[("Host", "localhost"),
          ("Authorization", "Bearer " & controlToken)])
      check delAgain.status == 200

      let delUnknown = httpRequestUnix(endpoint, "DELETE",
        "/v1/sessions/hcr-does-not-exist",
        @[("Host", "localhost"),
          ("Authorization", "Bearer " & controlToken)])
      check delUnknown.status == 404

      # 10. Runnables discovery via HTTP GET /v1/projects/runnables and IPC
      #     parity.
      let runHttp = httpRequestUnix(endpoint, "GET",
        "/v1/projects/runnables?projectRoot=" & urlEncodeQuery(projectALink),
        @[("Host", "localhost"),
          ("Authorization", "Bearer " & controlToken)])
      require runHttp.status == 200
      let runJson = parseJson(runHttp.body)
      check runJson["schemaId"].getStr() == RunnablesSchemaId
      check runJson["schemaVersion"].getInt() == 1
      check runJson["projectRoot"].getStr() == canonProjectA
      require runJson["runnables"].len == 3
      check runJson["runnables"][0]["name"].getStr() == "flame-client"
      check runJson["runnables"][0]["kind"].getStr() == "hcr"
      check runJson["runnables"][0]["default"].getBool() == true
      check runJson["runnables"][0]["hcrCapable"].getBool() == true

      let runIpc = requestUserDaemonRunnables(projectALink, endpoint = endpoint)
      check runIpc.ok
      check runIpc.projectRoot == canonProjectA
      check parseJson(runIpc.runnablesJson) == runJson

      # The read token gets the list that is there by now.
      let runRead = httpRequestUnix(endpoint, "GET",
        "/v1/projects/runnables?projectRoot=" & urlEncodeQuery(projectALink),
        @[("Host", "localhost"),
          ("Authorization", "Bearer " & readToken)])
      require runRead.status == 200
      check parseJson(runRead.body) == runJson

      # 11. IPC parity for passive project-event-subscribe & session stop; the
      #     start of a hot-reload session is refused here too.
      var ipcSnapSeen = false
      let ipcSubEvents = requestUserDaemonProjectSubscribe(
        projectALink,
        afterEventId = 0'u64,
        endpoint = endpoint,
        onEvent = proc(ev: UserDaemonBuildEvent): bool =
          let p = parseJson(ev.payloadJson)
          if p{"eventType"}.getStr() == "snapshot":
            ipcSnapSeen = true
          false)
      check ipcSnapSeen
      check ipcSubEvents.len == 1

      let hcrSock2 = root / "ct-hcr-ipc.sock"
      let ipcStart = requestUserDaemonHcrWatchStart(
        DaemonHcrWatchStartRequest(
          projectRoot: canonProjectA,
          target: "flame-client",
          hcrSocketPath: hcrSock2,
          targetPid: 48200,
          debounceMs: 120),
        endpoint = endpoint)
      check ipcStart == DaemonHcrWatchStartResponse(ok: false,
        reason: NoHotReload)
      check not endpointExistsLocal(hcrSock2)

      let ipcWatch = startWatch("watch-ide-2")
      require ipcWatch.supported
      let ipcStop = requestUserDaemonHcrWatchStop(ipcWatch.sessionId,
        endpoint = endpoint)
      check ipcStop.ok
      check ipcStop.found
      check ipcStop.state == "stopped"
