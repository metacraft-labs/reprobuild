## Unit tests for repro-daemon protocol 1.2 IDE interfaces:
##   * feature flags and human-facing descriptions
##   * binary IPC codecs and backward-compatible trailing fields
##   * canonical projectRoot validation and normalization
##   * structured compiler diagnostic extraction (Clang/GCC, Nim, MSVC, ANSI)
##   * canonical HCR lifecycle event payloads and SSE framing/routing
##   * per-project bounded replay ring buffer and generation-change replayGap
##   * local HTTP Control API Access Control (Host, Origin, read/control tokens)

import std/[json, os, strutils, times, unittest]

import repro_daemon_core/ide_events
import repro_daemon_core/ide_http
import repro_daemon_core/protocol

proc uniqueScratchDir(tag: string): string =
  let base = getTempDir()
  result = base / ("repro-" & tag & "-" & $getCurrentProcessId() & "-" &
    $(getTime().nanosecond))
  createDir(result)

suite "protocol 1.2 IDE feature flags and wire codecs":

  test "all five IDE feature flags are advertised with exact descriptions":
    let advertised = UserDaemonFeatureFlags.split(',')
    check UserDaemonProtocolMajor == 1'u16
    check UserDaemonProtocolMinor == 2'u16
    for flag in [
      "project-event-subscribe",
      "hcr-events",
      "hcr-watch-routing",
      "structured-diagnostics",
      "runnables-discovery"
    ]:
      check flag in advertised
      let desc = userDaemonFeatureDescription(flag)
      check desc.len > 0
      check desc != unknownUserDaemonFeatureDescription(flag)
    check userDaemonFeatureDescription("project-event-subscribe") ==
      "subscribing passively to build, watch, and HCR events for a project root"
    check userDaemonFeatureDescription("hcr-events") ==
      "streaming structured hot-code-reload lifecycle events"
    check userDaemonFeatureDescription("hcr-watch-routing") ==
      "hosting a daemon-managed HCR watch session for an IDE-launched target"
    check userDaemonFeatureDescription("structured-diagnostics") ==
      "streaming structured compiler and build diagnostics with file and span metadata"
    check userDaemonFeatureDescription("runnables-discovery") ==
      "querying a project's declared build, run, test, watch, and HCR targets"

  test "IDE binary IPC frames round-trip losslessly":
    let subReq = DaemonProjectSubscribeRequest(
      projectRoot: "/workspace/flame",
      afterEventId: 418'u64)
    let subParsed = parseProjectSubscribeRequestBody(
      projectSubscribeRequestBody(subReq))
    check subParsed == subReq

    let hcrStart = DaemonHcrWatchStartRequest(
      projectRoot: "/workspace/flame",
      target: "flame-client",
      hcrSocketPath: "/run/user/1000/ct-hcr-48100.sock",
      targetPid: 48120,
      debounceMs: 150,
      detachOnDisconnect: false,
      hcrMode: "direct",
      hcrDebug: "embedded",
      engineDigest: "blake3-256:abcd")
    let hcrStartParsed = parseHcrWatchStartRequestBody(
      hcrWatchStartRequestBody(hcrStart))
    check hcrStartParsed == hcrStart

    let hcrAck = DaemonHcrWatchStartResponse(
      ok: true,
      sessionId: "hcr-9f2a10",
      runId: "hcr-9f2a10",
      projectRoot: "/workspace/flame",
      target: "flame-client",
      hcrSocketPath: "/run/user/1000/ct-hcr-48100.sock",
      listening: true,
      detachOnDisconnect: false,
      state: "watching")
    let hcrAckParsed = parseHcrWatchStartResponseBody(
      hcrWatchStartResponseBody(hcrAck))
    check hcrAckParsed == hcrAck

    let stopReq = DaemonHcrWatchStopRequest(sessionId: "hcr-9f2a10")
    check parseHcrWatchStopRequestBody(hcrWatchStopRequestBody(stopReq)) ==
      stopReq

    let stopAck = DaemonHcrWatchStopResponse(
      ok: true,
      found: true,
      sessionId: "hcr-9f2a10",
      state: "stopped",
      message: "HCR watch session stopped")
    check parseHcrWatchStopResponseBody(hcrWatchStopResponseBody(stopAck)) ==
      stopAck

    let runReq = DaemonRunnablesRequest(projectRoot: "/workspace/flame")
    check parseRunnablesRequestBody(runnablesRequestBody(runReq)) == runReq

    let runResp = DaemonRunnablesResponse(
      ok: true,
      projectRoot: "/workspace/flame",
      runnablesJson: "{\"schemaId\":\"reprobuild.daemon.runnables.v1\"}")
    check parseRunnablesResponseBody(runnablesResponseBody(runResp)) == runResp

  test "UserDaemonStatus carries trailing HTTP token paths with backward compatibility":
    let st = UserDaemonStatus(
      running: true,
      role: UserDaemonRole,
      endpoint: "/tmp/example.sock",
      stateDir: "/tmp/state",
      logPath: "/tmp/state/logs/repro-daemon.log",
      pid: 4242,
      uptimeSeconds: 12,
      protocolMajor: UserDaemonProtocolMajor,
      protocolMinor: UserDaemonProtocolMinor,
      binary: BinaryIdentity(name: "repro-daemon", path: "/usr/bin/repro",
        version: "0.2.5"),
      featureFlags: UserDaemonFeatureFlags,
      generation: "gen-1",
      activeSessionCount: 1,
      httpTokenPath: "/tmp/state/http/key/http-token",
      httpReadTokenPath: "/tmp/state/http/key/http-token-read")
    let parsed = parseStatusBody(statusBody(st))
    check parsed.httpTokenPath == st.httpTokenPath
    check parsed.httpReadTokenPath == st.httpReadTokenPath

suite "canonical projectRoot and structured compiler diagnostics":

  test "canonicalizeProjectRoot rejects empty and relative paths and resolves symlinks":
    expect ValueError:
      discard canonicalizeProjectRoot("")
    expect ValueError:
      discard canonicalizeProjectRoot("relative/project")
    let tmp = uniqueScratchDir("canon")
    defer: removeDir(tmp)
    let realDir = tmp / "real-proj"
    createDir(realDir)
    let canonReal = canonicalizeProjectRoot(realDir & "/")
    check not canonReal.endsWith("/")
    check canonReal.endsWith("real-proj")
    when defined(posix):
      let linkPath = tmp / "link-proj"
      createSymlink(realDir, linkPath)
      check canonicalizeProjectRoot(linkPath) == canonReal

  test "parseCompilerDiagnostics parses Clang, Nim, and MSVC and strips ANSI":
    let tmp = uniqueScratchDir("diag")
    defer: removeDir(tmp)
    let rawOutput =
      "\x1b[1;31m" & tmp & "/src/flame_sim.cpp:238:5: error: " &
      "use of undeclared identifier 'g_prev_turb_missing' [-Wundeclared_var_use]\x1b[0m\n" &
      "src/helper.nim(42, 11) Warning: unused import 'os' [UnusedImport]\n" &
      "src/win_bridge.cpp(19,3): error C2065: 'foo': undeclared identifier\n" &
      "plain informational line without file location\n"
    let diags = parseCompilerDiagnostics(rawOutput, tmp, "flame-client")
    require diags.len == 3

    check diags[0].file == "src/flame_sim.cpp"
    check diags[0].line == 238
    check diags[0].col == 5
    check diags[0].severity == "error"
    check diags[0].message ==
      "use of undeclared identifier 'g_prev_turb_missing'"
    check diags[0].code == "undeclared_var_use"
    check diags[0].target == "flame-client"
    check "\x1b" notin diags[0].message

    check diags[1].file == "src/helper.nim"
    check diags[1].line == 42
    check diags[1].col == 11
    check diags[1].severity == "warning"
    check diags[1].code == "UnusedImport"

    check diags[2].file == "src/win_bridge.cpp"
    check diags[2].line == 19
    check diags[2].col == 3
    check diags[2].severity == "error"
    check diags[2].code == "C2065"

    let payload = parseJson(structuredDiagnosticPayloadJson(diags[0]))
    check payload["diagnostic"]["file"].getStr() == "src/flame_sim.cpp"
    check payload["diagnostic"]["line"].getInt() == 238
    check payload["diagnostic"]["col"].getInt() == 5
    check payload["diagnostic"]["target"].getStr() == "flame-client"

  test "HCR lifecycle event payloads and SSE event names match the spec":
    let compiling = hcrCompilingPayloadJson("flame-client",
      ["src/flame_sim.cpp"], cycleId = 2, generation = 4)
    let compilingJson = parseJson(compiling)
    check compilingJson["hcrPhase"].getStr() == "hcr_compiling"
    check compilingJson["target"].getStr() == "flame-client"
    check compilingJson["cycleId"].getInt() == 2
    check compilingJson["generation"].getInt() == 4

    let planned = hcrPatchPlannedPayloadJson("flame-client", "patch-4-9f3a1c",
      generation = 4, changedSymbols = ["on_burst_reset"],
      objectDigest = "blake3:1234")
    let plannedJson = parseJson(planned)
    check plannedJson["hcrPhase"].getStr() == "hcr_patch_planned"
    check plannedJson["patchId"].getStr() == "patch-4-9f3a1c"
    check plannedJson["objectDigest"].getStr() == "blake3:1234"

    let reloaded = hcrReloadedPayloadJson("flame-client", "patch-4-9f3a1c",
      generation = 4, changedFiles = ["src/flame_sim.cpp"],
      changedSymbols = ["on_burst_reset"], targetPid = 48120,
      occurredAtUnixMs = 1765500000123'i64, durationMs = 42)
    let reloadedJson = parseJson(reloaded)
    check reloadedJson["hcrPhase"].getStr() == "hcr_reloaded"
    check reloadedJson["targetPid"].getBiggestInt() == 48120'i64
    check reloadedJson["durationMs"].getBiggestInt() == 42'i64

    let diag = StructuredDiagnostic(
      file: "src/flame_sim.cpp", line: 10, col: 2, severity: "error",
      message: "syntax error", code: "parse_err", target: "flame-client")
    let failed = hcrFailedPayloadJson("flame-client", "patch-5", generation = 5,
      reason = "compilation failed", diagnostics = [diag])
    let failedJson = parseJson(failed)
    check failedJson["hcrPhase"].getStr() == "hcr_failed"
    check failedJson["diagnostics"].len == 1
    check failedJson["diagnostics"][0]["file"].getStr() == "src/flame_sim.cpp"

    let hcrEv = UserDaemonBuildEvent(command: "watch", kind: bekDiagnostic,
      payloadJson: reloaded)
    check sseEventNameFor(hcrEv) == "hcr"
    let diagEv = UserDaemonBuildEvent(command: "build", kind: bekDiagnostic,
      payloadJson: structuredDiagnosticPayloadJson(diag))
    check sseEventNameFor(diagEv) == "diagnostic"
    let watchEv = UserDaemonBuildEvent(command: "watch", kind: bekDiagnostic,
      payloadJson: "{\"watchEvent\":\"watching\"}")
    check sseEventNameFor(watchEv) == "watch"
    let buildEv = UserDaemonBuildEvent(command: "build", kind: bekFinished,
      payloadJson: "{}")
    check sseEventNameFor(buildEv) == "build"

    let frame = formatSseFrame(42'u64, "hcr", "{\"ok\":true}")
    check frame == "id: 42\nevent: hcr\ndata: {\"ok\":true}\n\n"

suite "per-project bounded replay ring buffer and snapshot state":

  test "bounded ring buffer replays within capacity and flags replayGap on eviction or restart":
    let tmp = uniqueScratchDir("ring")
    defer: removeDir(tmp)
    let stateDir = tmp / "state"
    let projectA = tmp / "proj-a"
    createDir(projectA)

    # Publish 6 events with ring capacity = 4 -> retains eventIds 3, 4, 5, 6.
    for i in 1 .. 6:
      let payload =
        if i == 6:
          hcrReloadedPayloadJson("flame-client", "patch-6", generation = 6,
            changedFiles = ["src/a.cpp"], changedSymbols = ["tick"],
            targetPid = 1234, occurredAtUnixMs = 1765500000000'i64 + i)
        else:
          hcrCompilingPayloadJson("flame-client", ["src/a.cpp"],
            cycleId = i, generation = i)
      let published = publishProjectEvent(stateDir, "gen-1",
        UserDaemonBuildEvent(
          runId: "hcr-1",
          sessionId: "hcr-1",
          projectRoot: projectA,
          command: "hcr",
          kind: bekDiagnostic,
          severity: "info",
          message: "event " & $i,
          payloadJson: payload),
        ringCapacity = 4)
      check published.eventId == uint64(i)

    # Fresh subscribe (afterEventId = 0): snapshot only, no replay gap.
    let fresh = readProjectEventSnapshot(stateDir, "gen-1", projectA, 0'u64, @[])
    check fresh.latestEventId == 6'u64
    check not fresh.replayGap
    check fresh.replayEvents.len == 0
    check fresh.snapshotJson["schemaId"].getStr() == ProjectSnapshotSchemaId
    check fresh.snapshotJson["projectState"].getStr() == "reloaded"
    check fresh.snapshotJson["hcr"].len == 1
    check fresh.snapshotJson["hcr"][0]["generation"].getInt() == 6
    check fresh.snapshotJson["hcr"][0]["targetPid"].getBiggestInt() == 1234'i64

    # Reconnect at afterEventId = 4 (within retained 3..6): replays 5 and 6.
    let mid = readProjectEventSnapshot(stateDir, "gen-1", projectA, 4'u64, @[])
    check not mid.replayGap
    require mid.replayEvents.len == 2
    check mid.replayEvents[0].eventId == 5'u64
    check mid.replayEvents[1].eventId == 6'u64

    # Reconnect at afterEventId = 2 (right before oldest 3 -> 0 missed): replays 3..6.
    let edge = readProjectEventSnapshot(stateDir, "gen-1", projectA, 2'u64, @[])
    check not edge.replayGap
    check edge.replayEvents.len == 4
    check edge.replayEvents[0].eventId == 3'u64

    # Reconnect at afterEventId = 1 (event 2 was evicted): replayGap = true.
    let gap = readProjectEventSnapshot(stateDir, "gen-1", projectA, 1'u64, @[])
    check gap.replayGap
    check gap.replayEvents.len == 0

    # Reconnect after daemon `--dev` self-restart (new generation `gen-2`):
    # old cursor must report replayGap = true.
    let restarted = readProjectEventSnapshot(stateDir, "gen-2", projectA,
      6'u64, @[])
    check restarted.replayGap
    check restarted.latestEventId == 0'u64
    check restarted.snapshotJson["daemonGeneration"].getStr() == "gen-2"

suite "local HTTP Control API Access Control":

  test "enforces Host, Origin, read token, and control token in exact order":
    let tmp = uniqueScratchDir("http-acl")
    defer: removeDir(tmp)
    let access = initDaemonHttpAccess(tmp / "state", tmp / "daemon.sock")
    defer: cleanupDaemonHttpAccess(access)

    check access.controlToken.len == 64
    check access.readToken.len == 64
    check access.controlToken != access.readToken
    check fileExists(access.controlTokenPath)
    check fileExists(access.readTokenPath)

    # Foreign Host rejected with 403 even before token check.
    let badHost = checkDaemonHttpAccess(
      DaemonHttpRequest(httpMethod: "GET", path: "/v1/capabilities",
        headers: @[("Host", "evil.example"),
          ("Authorization", "Bearer " & access.controlToken)]),
      access, isMutatingRoute = false)
    check not badHost.allowed
    check badHost.status == 403

    # Any Origin header rejected with 403 on AF_UNIX (port == 0).
    let badOrigin = checkDaemonHttpAccess(
      DaemonHttpRequest(httpMethod: "GET", path: "/v1/capabilities",
        headers: @[("Host", "localhost"),
          ("Origin", "http://localhost:8080"),
          ("Authorization", "Bearer " & access.controlToken)]),
      access, isMutatingRoute = false)
    check not badOrigin.allowed
    check badOrigin.status == 403

    # Missing Bearer token -> 401 with WWW-Authenticate: Bearer.
    let noAuth = checkDaemonHttpAccess(
      DaemonHttpRequest(httpMethod: "GET", path: "/v1/capabilities",
        headers: @[("Host", "localhost")]),
      access, isMutatingRoute = false)
    check not noAuth.allowed
    check noAuth.status == 401
    check "WWW-Authenticate: Bearer" in noAuth.extraHeaders

    # Read token allowed on read-only route.
    let readOk = checkDaemonHttpAccess(
      DaemonHttpRequest(httpMethod: "GET", path: "/v1/events",
        headers: @[("Host", "127.0.0.1"),
          ("Authorization", "Bearer " & access.readToken)]),
      access, isMutatingRoute = false)
    check readOk.allowed
    check readOk.tokenClass == htcRead

    # Read token refused on mutating route with exact 403 payload.
    let readMutate = checkDaemonHttpAccess(
      DaemonHttpRequest(httpMethod: "POST", path: "/v1/sessions/hcr-watch",
        headers: @[("Host", "localhost"),
          ("Authorization", "Bearer " & access.readToken)]),
      access, isMutatingRoute = true)
    check not readMutate.allowed
    check readMutate.status == 403
    let errBody = parseJson(readMutate.body)
    check errBody["error"].getStr() == "read-only token"
    check errBody["reason"].getStr() == "read-only"

    # Control token allowed on mutating route.
    let controlOk = checkDaemonHttpAccess(
      DaemonHttpRequest(httpMethod: "POST", path: "/v1/sessions/hcr-watch",
        headers: @[("Host", "[::1]"),
          ("Authorization", "Bearer " & access.controlToken)]),
      access, isMutatingRoute = true)
    check controlOk.allowed
    check controlOk.tokenClass == htcControl
