import std/[envvars, json, net, options, os, streams, strutils, unittest]
import repro_test_support/reasoned_skip
when defined(posix):
  import std/posix

import repro_hcr_agent
import repro_hcr_test

const
  SupportProfile = "macos-arm64-direct-hcr-in-codetracer-v1"
  FunctionName = "_reprobuild_hcr_patchable_value"

proc resolveTargetSymbol(ctx: pointer; symbolName: string): uint64 =
  let target = cast[ptr FakeTarget](ctx)
  if symbolName == FunctionName:
    target[].entryAddress(symbolName)
  else:
    0

proc runtimeOps(target: var FakeTarget): HcrAgentRuntimeOps =
  HcrAgentRuntimeOps(
    ctx: addr target,
    targetEnv: target.targetOps(),
    resolveTargetSymbol: resolveTargetSymbol)

proc agentHello(): HcrAgentMessage =
  HcrAgentMessage(
    schemaId: HcrAgentProtocolSchemaId,
    transportScope: HcrAgentTransportScope,
    protocolVersion: HcrAgentProtocolVersion,
    messageId: "agent-hello-1",
    kind: hmkHello,
    hello: HcrHello(
      supportProfile: SupportProfile,
      agentPid: 1234,
      capabilities: @["hcr-agent-protocol", "direct-patch-injection"]))

proc coordinatorHelloAck(): HcrAgentMessage =
  HcrAgentMessage(
    schemaId: HcrAgentProtocolSchemaId,
    transportScope: HcrAgentTransportScope,
    protocolVersion: HcrAgentProtocolVersion,
    messageId: "coordinator-hello-ack-1",
    kind: hmkHelloAck,
    hello: HcrHello(
      supportProfile: SupportProfile,
      agentPid: 0,
      capabilities: @["hcr-agent-protocol"]))

proc sourceGenerations(): seq[HcrSourceGenerationEntry] =
  @[
    HcrSourceGenerationEntry(
      sourcePath: "src/patchable.c",
      generation: 1,
      snapshotDigest: "blake3-256:source-generation-1",
      lineTableDigest: "blake3-256:line-table-1")
  ]

proc makeRequest(patchBytes: seq[byte]): HcrPatchRequest =
  directPatchRequest(
    patchId = "patch-0001",
    supportProfile = SupportProfile,
    changedFunctions = [FunctionName],
    targetSymbols = [FunctionName],
    directPatchBytes = patchBytes,
    debugObjectBytes = [byte 0x7f, 0x45, 0x4c, 0x46],
    unwindMetadataBytes = [byte 0x10, 0x00, 0x00, 0x00],
    sourceGenerationMap = sourceGenerations())

proc openSocketPair(): tuple[
    listener: HcrAgentUnixListener,
    coordinator: HcrAgentSocketConnection,
    agent: HcrAgentSocketConnection] =
  let socketPath = getTempDir() /
    ("repro-hcr-agent-ipc-" & $getCurrentProcessId() & ".sock")
  result.listener = listenHcrAgentUnixSocket(socketPath)
  result.coordinator = connectHcrAgentUnixSocket(socketPath)
  result.agent = result.listener.acceptHcrAgentConnection()

when defined(posix):
  proc lowestFreeDescriptor(): cint =
    ## The descriptor the next `open` is handed. POSIX hands out the lowest
    ## unused one, so a descriptor that a call leaves open moves this number.
    result = posix.open("/dev/null", O_RDONLY)
    doAssert result >= 0, "cannot open /dev/null"
    discard posix.close(result)

suite "HCR agent IPC":
  test "launch environment names the agent socket path":
    let entry = hcrAgentSocketEnv("/tmp/repro-hcr-agent.sock")
    check entry.name == ReproHcrAgentSocketEnv
    check entry.value == "/tmp/repro-hcr-agent.sock"

    let hadPrevious = existsEnv(ReproHcrAgentSocketEnv)
    let previous = getEnv(ReproHcrAgentSocketEnv, "")
    defer:
      if hadPrevious:
        putEnv(ReproHcrAgentSocketEnv, previous)
      else:
        delEnv(ReproHcrAgentSocketEnv)

    delEnv(ReproHcrAgentSocketEnv)
    expect ValueError:
      discard requireHcrAgentSocketPathFromEnv()

    putEnv(ReproHcrAgentSocketEnv, entry.value)
    check requireHcrAgentSocketPathFromEnv() == entry.value

  test "Unix socket transport carries framed protocol messages":
    when defined(posix):
      var sockets = openSocketPair()
      var listener = sockets.listener
      defer: listener.close()
      var coordinatorConnection = sockets.coordinator
      defer: coordinatorConnection.close()
      var agentConnection = sockets.agent
      defer: agentConnection.close()

      discard agentConnection.writeAgentMessage(agentHello())
      let hello = coordinatorConnection.readAgentMessage()
      check hello.kind == hmkHello
      check hello.hello.supportProfile == SupportProfile
      check hello.hello.capabilities == @[
        "hcr-agent-protocol", "direct-patch-injection"]

      discard coordinatorConnection.writeAgentMessage(coordinatorHelloAck())
      let ack = agentConnection.readAgentMessage()
      check ack.kind == hmkHelloAck
      check ack.hello.supportProfile == SupportProfile
    else:
      skip()

  test "agent can connect through launch environment socket path":
    when defined(posix):
      let hadPrevious = existsEnv(ReproHcrAgentSocketEnv)
      let previous = getEnv(ReproHcrAgentSocketEnv, "")
      defer:
        if hadPrevious:
          putEnv(ReproHcrAgentSocketEnv, previous)
        else:
          delEnv(ReproHcrAgentSocketEnv)

      let socketPath = getTempDir() /
        ("repro-hcr-agent-env-" & $getCurrentProcessId() & ".sock")
      var listener = listenHcrAgentUnixSocket(socketPath)
      defer: listener.close()
      putEnv(ReproHcrAgentSocketEnv, socketPath)

      var agentConnection = connectHcrAgentFromEnv()
      defer: agentConnection.close()
      var coordinatorConnection = listener.acceptHcrAgentConnection()
      defer: coordinatorConnection.close()

      discard agentConnection.writeAgentMessage(agentHello())
      let hello = coordinatorConnection.readAgentMessage()
      check hello.kind == hmkHello
      check hello.hello.supportProfile == SupportProfile
    else:
      skip()

  test "coordinator and endpoint use Unix socket IPC with session validation":
    when defined(posix):
      var target = initFakeTarget(
        FunctionName, aarch64PatchableReturnBytes(11, sledNops = 4))
      let patchBytes = aarch64ReturnImmediateBytes(77)
      let request = makeRequest(patchBytes)
      var endpoint = initHcrAgentEndpoint(
        SupportProfile, runtimeOps(target), agentPid = 1234)
      var coordinator = initHcrCoordinatorClient(SupportProfile)

      var sockets = openSocketPair()
      var listener = sockets.listener
      defer: listener.close()
      var coordinatorConnection = sockets.coordinator
      defer: coordinatorConnection.close()
      var agentConnection = sockets.agent
      defer: agentConnection.close()

      discard agentConnection.writeAgentMessage(endpoint.agentHelloMessage())
      discard coordinator.receiveAgentMessage(coordinatorConnection)
      coordinator.sendCoordinatorMessage(
        coordinatorConnection, coordinator.coordinatorHelloAckMessage())
      coordinator.sendCoordinatorMessage(
        coordinatorConnection,
        coordinator.coordinatorPatchRequestMessage(request))

      discard endpoint.handleCoordinatorMessage(
        agentConnection.readAgentMessage())
      for response in endpoint.handleCoordinatorMessage(
          agentConnection.readAgentMessage()):
        discard agentConnection.writeAgentMessage(response)

      while coordinator.session.state == hssPatchRequested:
        discard coordinator.receiveAgentMessage(coordinatorConnection)

      check coordinator.session.state == hssPatchFinished
      check coordinator.patchApplied.isSome
      check coordinator.patchApplied.get().patchId == "patch-0001"
      check target.callOriginalPointer(FunctionName) == 77
    else:
      skip()

  test "an over-long agent socket path is refused with an error naming the limit":
    # `std/net` refuses a Unix-socket path of `Sockaddr_un_path_length` bytes
    # or more (108 on Linux, 92 on macOS) with a bare `socket path too long`
    # that names neither the path nor the limit. The library refuses first,
    # on both the listening and the dialling side, and says which.
    when defined(posix):
      let limit = min(Sockaddr_un_path_length,
        sizeof(Sockaddr_un().sun_path)) - 1
      let socketPath = "/tmp/" & repeat('h', limit + 1 - "/tmp/".len)
      require socketPath.len == limit + 1
      for side in ["listen", "connect"]:
        try:
          if side == "listen":
            var listener = listenHcrAgentUnixSocket(socketPath)
            listener.close()
          else:
            var connection = connectHcrAgentUnixSocket(socketPath)
            connection.close()
          checkpoint(side & " accepted an over-long path")
          check false
        except ValueError as err:
          checkpoint(side & ": " & err.msg)
          check socketPath in err.msg
          check ($socketPath.len & " bytes") in err.msg
          check $limit in err.msg
          check "socket path too long" notin err.msg
      check not fileExists(socketPath)
    else:
      skip("Windows HCR agents use named pipes, which have no sun_path limit; the bound is POSIX-only")

  test "a listen or connect that fails raises and closes the socket it created":
    # The socket exists before the bind or connect that fails, and the caller
    # never receives it, so only the library can close it. A directory that
    # does not exist fails the bind and the connect alike.
    when defined(posix):
      let socketPath = getTempDir() /
        ("repro-hcr-agent-nodir-" & $getCurrentProcessId()) / "agent.sock"
      require not dirExists(socketPath.parentDir)
      for side in ["listen", "connect"]:
        let before = lowestFreeDescriptor()
        expect OSError:
          if side == "listen":
            var listener = listenHcrAgentUnixSocket(socketPath)
            listener.close()
          else:
            var connection = connectHcrAgentUnixSocket(socketPath)
            connection.close()
        checkpoint(side & ": the lowest free descriptor was " & $before &
          " before the call")
        check lowestFreeDescriptor() == before
    else:
      skip("Windows HCR agents use named pipes; the Unix-socket listen and connect are POSIX-only")

# ---------------------------------------------------------------------------
# Socket-path derivation, listener lifecycle and raw-frame fidelity.
# ---------------------------------------------------------------------------

proc framedWithExtraHeader(message: HcrAgentMessage): string =
  ## A frame as a foreign peer may write it: a lowercase header name and an
  ## extra header line the codec does not interpret.
  let body = $agentMessageJson(message)
  "content-length: " & $body.len & "\r\nX-Trace: 7\r\n\r\n" & body

suite "HCR agent IPC paths and frames":
  test "a derived socket path is stable, private to this user, and keyed on the whole path":
    when defined(posix):
      let root = getTempDir() / ("repro-hcr-derive-" & $getCurrentProcessId())
      let privateDir = hcrAgentPrivateSocketDir(root)
      check privateDir == root / ("repro-hcr-" & $int(geteuid()))
      let derived = hcrAgentDerivedSocketPath("/work/game/ab", root)
      check derived == hcrAgentDerivedSocketPath("/work/game/ab", root)
      check derived.parentDir == privateDir
      check derived.endsWith(".sock")
      # The same characters in another order are another target.
      check derived != hcrAgentDerivedSocketPath("/work/game/ba", root)
      check hcrAgentDerivedSocketPath("/work/game/a", root) !=
        hcrAgentDerivedSocketPath("/work/game/b", root)
    else:
      skip()

  test "closing a listener removes its socket file":
    when defined(posix):
      let socketPath = getTempDir() /
        ("repro-hcr-agent-close-" & $getCurrentProcessId() & ".sock")
      var listener = listenHcrAgentUnixSocket(socketPath)
      # Present while listening (getFileInfo raises for a missing path)…
      discard getFileInfo(socketPath)
      listener.close()
      # …and gone once closed.
      expect OSError:
        discard getFileInfo(socketPath)
    else:
      skip()

  test "a stale socket file left by a crashed session is replaced on listen":
    when defined(posix):
      let socketPath = getTempDir() /
        ("repro-hcr-agent-stale-" & $getCurrentProcessId() & ".sock")
      writeFile(socketPath, "")
      defer:
        try: removeFile(socketPath) except OSError: discard
      # The control: asked to keep what is there, the bind fails on it.
      expect OSError:
        var kept = listenHcrAgentUnixSocket(socketPath, removeExisting = false)
        kept.close()
      writeFile(socketPath, "")
      var listener = listenHcrAgentUnixSocket(socketPath)
      defer: listener.close()
      var connection = connectHcrAgentUnixSocket(socketPath)
      defer: connection.close()
      var accepted = listener.acceptHcrAgentConnection()
      defer: accepted.close()
      discard connection.writeAgentMessage(agentHello())
      check accepted.readAgentMessage().kind == hmkHello
    else:
      skip()

  test "the raw frame read from a socket is the frame the peer wrote":
    when defined(posix):
      var sockets = openSocketPair()
      var listener = sockets.listener
      defer: listener.close()
      var coordinatorConnection = sockets.coordinator
      defer: coordinatorConnection.close()
      var agentConnection = sockets.agent
      defer: agentConnection.close()

      let sent = framedWithExtraHeader(agentHello())
      agentConnection.socket.send(sent)
      let (frame, message) = coordinatorConnection.readAgentMessageWithFrame()
      check message.kind == hmkHello
      check message.hello.supportProfile == SupportProfile
      check frame == sent
    else:
      skip()

  test "the raw frame read from a stream is the frame the peer wrote":
    let sent = framedWithExtraHeader(agentHello())
    let stream = newStringStream(sent)
    let (frame, message) = stream.readAgentMessageWithFrame()
    check message.kind == hmkHello
    check frame == sent
