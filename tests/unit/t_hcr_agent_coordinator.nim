import std/[json, options, os, sequtils, streams, unittest]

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

proc collectMessages(stream: StringStream): seq[HcrAgentMessage] =
  stream.setPosition(0)
  while not stream.atEnd:
    result.add stream.readAgentMessage()

suite "HCR coordinator":
  test "coordinator negotiates, sends direct patch bundle, and validates response":
    var target = initFakeTarget(
      FunctionName, aarch64PatchableReturnBytes(11, sledNops = 4))
    let patchBytes = aarch64ReturnImmediateBytes(77)
    let request = makeRequest(patchBytes)

    var endpoint = initHcrAgentEndpoint(
      SupportProfile, runtimeOps(target), agentPid = 1234)
    var previewCoordinator = initHcrCoordinatorClient(SupportProfile)

    let agentToCoordinator = newStringStream()
    discard agentToCoordinator.writeAgentMessage(endpoint.agentHelloMessage())
    discard endpoint.handleCoordinatorMessage(
      previewCoordinator.coordinatorHelloAckMessage())
    for response in endpoint.handleCoordinatorMessage(
        previewCoordinator.coordinatorPatchRequestMessage(request)):
      discard agentToCoordinator.writeAgentMessage(response)
    agentToCoordinator.setPosition(0)

    let coordinatorToAgent = newStringStream()
    var coordinator = initHcrCoordinatorClient(SupportProfile)
    let delivery = coordinator.deliverPatchRequest(
      agentToCoordinator, coordinatorToAgent, request)

    check delivery.session.state == hssPatchFinished
    check delivery.patchApplied.isSome
    check delivery.patchFailed.isNone
    check delivery.patchApplied.get().patchId == "patch-0001"
    check delivery.patchApplied.get().changedFunctions == @[FunctionName]
    check delivery.patchApplied.get().symbolGeneration == 1'u64
    check delivery.patchApplied.get().oldCodeRetained
    check not delivery.patchApplied.get().sharedLibraryPositivePath
    check target.callOriginalPointer(FunctionName) == 77

    let coordinatorMessages = collectMessages(coordinatorToAgent)
    check coordinatorMessages.len == 2
    check coordinatorMessages[0].kind == hmkHelloAck
    check coordinatorMessages[1].kind == hmkPatchRequest
    check coordinatorMessages[1].patchRequest.directPatchPayload.bytes ==
      patchBytes

    check delivery.transcript.len == 6
    check delivery.transcript[0].direction == hmdAgentToCoordinator
    check delivery.transcript[0].message.kind == hmkHello
    check delivery.transcript[1].direction == hmdCoordinatorToAgent
    check delivery.transcript[1].message.kind == hmkHelloAck
    check delivery.transcript[2].direction == hmdCoordinatorToAgent
    check delivery.transcript[2].message.kind == hmkPatchRequest
    check delivery.transcript[5].direction == hmdAgentToCoordinator
    check delivery.transcript[5].message.kind == hmkPatchApplied

    let report = coordinatorDeliveryJson(delivery)
    check report["schemaId"].getStr() ==
      "reprobuild.hcr.coordinator-report.v1"
    check report["supportProfile"].getStr() == SupportProfile
    check report["sessionState"].getStr() == "hssPatchFinished"
    check report["patchApplied"]["patchId"].getStr() == "patch-0001"
    check report["transcript"]["schemaId"].getStr() ==
      "reprobuild.hcr.agent-protocol-transcript.v1"
    check report["transcript"]["messages"].len == 6

# ---------------------------------------------------------------------------
# Coordinator message construction, open-session deliveries and the JSON
# report, beyond the single happy path above.
# ---------------------------------------------------------------------------

proc agentHelloWith(capabilities: seq[string]): HcrAgentMessage =
  HcrAgentMessage(
    schemaId: HcrAgentProtocolSchemaId,
    transportScope: HcrAgentTransportScope,
    protocolVersion: HcrAgentProtocolVersion,
    messageId: "agent-hello-1",
    kind: hmkHello,
    hello: HcrHello(supportProfile: SupportProfile, agentPid: 1234,
      capabilities: capabilities))

proc v2Request(): HcrPatchRequest =
  directPatchRequest(
    patchId = "patch-0001",
    supportProfile = SupportProfile,
    changedFunctions = [FunctionName],
    targetSymbols = [FunctionName],
    directPatchBytes = aarch64ReturnImmediateBytes(77),
    debugObjectBytes = [byte 0x7f, 0x45, 0x4c, 0x46],
    unwindMetadataBytes = [byte 0x10, 0x00, 0x00, 0x00],
    sourceGenerationMap = sourceGenerations(),
    targetSymbolRefs = [HcrSymbolRef(symbolName: FunctionName,
      binding: HcrSymbolBindingGlobal)])

proc coordinatorAfterHello(capabilities: seq[string]): HcrCoordinatorClient =
  result = initHcrCoordinatorClient(SupportProfile)
  let stream = newStringStream()
  discard stream.writeAgentMessage(agentHelloWith(capabilities))
  stream.setPosition(0)
  discard result.receiveAgentMessage(stream)

suite "HCR coordinator messages and deliveries":
  test "the helloAck carries the coordinator's capabilities, defaulted when none are given":
    var defaulted = initHcrCoordinatorClient(SupportProfile)
    let ack = defaulted.coordinatorHelloAckMessage()
    check ack.kind == hmkHelloAck
    check ack.hello.supportProfile == SupportProfile
    check ack.hello.capabilities == @DefaultCoordinatorCapabilities

    var custom = initHcrCoordinatorClient(SupportProfile,
      ["hcr-agent-protocol", "coordinator-agent-negotiation"])
    check custom.coordinatorHelloAckMessage().hello.capabilities ==
      @["hcr-agent-protocol", "coordinator-agent-negotiation"]

  test "every message the coordinator issues has a distinct id":
    var coordinator = initHcrCoordinatorClient(SupportProfile)
    let ids = @[
      coordinator.coordinatorHelloAckMessage().messageId,
      coordinator.coordinatorPatchRequestMessage(
        makeRequest(aarch64ReturnImmediateBytes(77))).messageId,
      coordinator.coordinatorPatchRequestMessage(
        makeRequest(aarch64ReturnImmediateBytes(78))).messageId,
      coordinator.coordinatorSourceChangedMessage(HcrSourceChanged(
        reloadId: "r-0002", language: "gdscript")).messageId]
    check ids.deduplicate().len == ids.len

  test "directPatchRequest refuses SymbolRefs that cannot name the target":
    expect ValueError:
      discard directPatchRequest(
        patchId = "patch-0001",
        supportProfile = SupportProfile,
        changedFunctions = [FunctionName],
        targetSymbols = [FunctionName],
        directPatchBytes = aarch64ReturnImmediateBytes(77),
        debugObjectBytes = [byte 0x7f, 0x45, 0x4c, 0x46],
        unwindMetadataBytes = [byte 0x10, 0x00, 0x00, 0x00],
        sourceGenerationMap = sourceGenerations(),
        targetSymbolRefs = [HcrSymbolRef(symbolName: "another_function",
          binding: HcrSymbolBindingGlobal)])

  test "a SymbolRef request is not sent to an agent that would resolve it by bare name":
    var legacy = coordinatorAfterHello(@["hcr-agent-protocol"])
    expect ValueError:
      discard legacy.coordinatorPatchRequestMessage(v2Request())
    # The control: an agent advertising the capability is sent the request.
    var current = coordinatorAfterHello(
      @["hcr-agent-protocol", HcrPatchTargetSymbolRefsCapability])
    let message = current.coordinatorPatchRequestMessage(v2Request())
    check message.patchRequest.schemaId == HcrPatchRequestSchemaId

  test "on an open session each delivery reports only its own patch's outcome":
    when defined(posix):
      var target = initFakeTarget(
        FunctionName, aarch64PatchableReturnBytes(11, sledNops = 4))
      var endpoint = initHcrAgentEndpoint(
        SupportProfile, runtimeOps(target), agentPid = 1234)
      var coordinator = initHcrCoordinatorClient(SupportProfile)
      let socketPath = getTempDir() /
        ("repro-hcr-coordinator-" & $getCurrentProcessId() & ".sock")
      var listener = listenHcrAgentUnixSocket(socketPath)
      defer: listener.close()
      var coordinatorConnection = connectHcrAgentUnixSocket(socketPath)
      defer: coordinatorConnection.close()
      var agentConnection = listener.acceptHcrAgentConnection()
      defer: agentConnection.close()

      discard agentConnection.writeAgentMessage(endpoint.agentHelloMessage())
      coordinator.completeHandshake(coordinatorConnection)
      discard endpoint.handleCoordinatorMessage(
        agentConnection.readAgentMessage())

      # The real endpoint answers each request; its replies are queued on the
      # socket before the coordinator sends, so no thread is needed.
      var unresolvable = makeRequest(aarch64ReturnImmediateBytes(77))
      unresolvable.patchId = "patch-0001"
      unresolvable.targetSymbols = @["_not_in_this_target"]
      var good = makeRequest(aarch64ReturnImmediateBytes(77))
      good.patchId = "patch-0002"
      var unresolvableAgain = unresolvable
      unresolvableAgain.patchId = "patch-0003"

      var deliveries: seq[HcrCoordinatorDelivery] = @[]
      for request in [unresolvable, good, unresolvableAgain]:
        for response in endpoint.handleCoordinatorMessage(HcrAgentMessage(
            schemaId: HcrAgentProtocolSchemaId,
            transportScope: HcrAgentTransportScope,
            protocolVersion: HcrAgentProtocolVersion,
            messageId: "preview-" & request.patchId,
            kind: hmkPatchRequest,
            patchRequest: request)):
          discard agentConnection.writeAgentMessage(response)
        deliveries.add coordinator.requestPatchOnOpenSession(
          coordinatorConnection, request)

      check deliveries[0].patchFailed.isSome
      check deliveries[0].patchFailed.get().patchId == "patch-0001"
      check deliveries[0].patchApplied.isNone
      # A success after a failure does not still carry the failure…
      check deliveries[1].patchApplied.isSome
      check deliveries[1].patchApplied.get().patchId == "patch-0002"
      check deliveries[1].patchFailed.isNone
      # …and a failure after a success does not still carry the success.
      check deliveries[2].patchFailed.isSome
      check deliveries[2].patchFailed.get().patchId == "patch-0003"
      check deliveries[2].patchApplied.isNone
      check coordinator.session.patchesRequested == 3
      check target.callOriginalPointer(FunctionName) == 77

      # The agent side received the three requests in order.
      for patchId in ["patch-0001", "patch-0002", "patch-0003"]:
        check agentConnection.readAgentMessage().patchRequest.patchId == patchId
    else:
      skip()

  test "the coordinator report records directions, frame sizes, lifecycle and failure":
    var target = initFakeTarget(
      FunctionName, aarch64PatchableReturnBytes(11, sledNops = 4))
    var request = makeRequest(aarch64ReturnImmediateBytes(77))
    request.targetSymbols = @["_not_in_this_target"]
    var endpoint = initHcrAgentEndpoint(
      SupportProfile, runtimeOps(target), agentPid = 1234)
    var preview = initHcrCoordinatorClient(SupportProfile)
    let agentToCoordinator = newStringStream()
    discard agentToCoordinator.writeAgentMessage(endpoint.agentHelloMessage())
    discard endpoint.handleCoordinatorMessage(
      preview.coordinatorHelloAckMessage())
    for response in endpoint.handleCoordinatorMessage(
        preview.coordinatorPatchRequestMessage(request)):
      discard agentToCoordinator.writeAgentMessage(response)
    agentToCoordinator.setPosition(0)

    var coordinator = initHcrCoordinatorClient(SupportProfile)
    let delivery = coordinator.deliverPatchRequest(
      agentToCoordinator, newStringStream(), request)
    check delivery.session.state == hssFailed

    let report = coordinatorDeliveryJson(delivery)
    check report["sessionState"].getStr() == "hssFailed"
    check report["lifecycleEvents"] == %["hcr/patchApplying", "hcr/patchFailed"]
    check report["patchFailed"]["patchId"].getStr() == "patch-0001"
    check report["patchFailed"]["stage"].getStr() == "applyDirectPatchRequest"
    check not report.hasKey("patchApplied")
    let messages = report["transcript"]["messages"]
    check messages.len == delivery.transcript.len
    for index, entry in delivery.transcript:
      checkpoint($index)
      check messages[index]["direction"].getStr() ==
        (if entry.direction == hmdAgentToCoordinator: "agent-to-coordinator"
          else: "coordinator-to-agent")
      check messages[index]["kind"].getStr() == entry.message.kind.kindName
      check messages[index]["rawFrameByteCount"].getInt() == entry.rawFrame.len
      check entry.rawFrame.len > 0
    check messages[1]["direction"].getStr() == "coordinator-to-agent"
