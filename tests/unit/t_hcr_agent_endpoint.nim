import std/[os, sequtils, streams, strutils, unittest]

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

proc patchRequest(patchBytes: seq[byte]): HcrAgentMessage =
  HcrAgentMessage(
    schemaId: HcrAgentProtocolSchemaId,
    transportScope: HcrAgentTransportScope,
    protocolVersion: HcrAgentProtocolVersion,
    messageId: "coordinator-patch-request-1",
    kind: hmkPatchRequest,
    patchRequest: HcrPatchRequest(
      schemaId: HcrPatchRequestSchemaIdV1,
      patchId: "patch-0001",
      supportProfile: SupportProfile,
      mode: hpmDirect,
      changedFunctions: @[FunctionName],
      targetSymbols: @[FunctionName],
      directPatchPayload: payload(patchBytes),
      debugObjectPayload: payload([byte 0x7f, 0x45, 0x4c, 0x46]),
      unwindMetadataPayload: payload([byte 0x10, 0x00, 0x00, 0x00]),
      sourceGenerationMap: @[
        HcrSourceGenerationEntry(
          sourcePath: "src/patchable.c",
          generation: 1,
          snapshotDigest: "blake3-256:source-generation-1",
          lineTableDigest: "blake3-256:line-table-1")
      ]))

proc collectMessages(stream: StringStream): seq[HcrAgentMessage] =
  stream.setPosition(0)
  while not stream.atEnd:
    result.add stream.readAgentMessage()

suite "HCR agent endpoint":
  test "framed transport carries multiple coordinator messages":
    let patchBytes = aarch64ReturnImmediateBytes(77)
    let stream = newStringStream()
    discard stream.writeAgentMessage(coordinatorHelloAck())
    discard stream.writeAgentMessage(patchRequest(patchBytes))

    let messages = collectMessages(stream)
    check messages.len == 2
    check messages[0].kind == hmkHelloAck
    check messages[1].kind == hmkPatchRequest
    check messages[1].patchRequest.directPatchPayload.bytes == patchBytes

  test "agent endpoint negotiates and applies direct patch request":
    var target = initFakeTarget(
      FunctionName, aarch64PatchableReturnBytes(11, sledNops = 4))
    let patchBytes = aarch64ReturnImmediateBytes(77)
    var endpoint = initHcrAgentEndpoint(
      SupportProfile, runtimeOps(target), agentPid = 1234)

    let input = newStringStream()
    let output = newStringStream()
    discard input.writeAgentMessage(coordinatorHelloAck())
    discard input.writeAgentMessage(patchRequest(patchBytes))
    input.setPosition(0)

    endpoint.runAgentEndpointOnce(input, output)

    let messages = collectMessages(output)
    check messages.len == 4
    check messages[0].kind == hmkHello
    check messages[0].hello.supportProfile == SupportProfile
    check messages[1].kind == hmkLifecycleEvent
    check messages[1].lifecycleEvent.event == "hcr/patchApplying"
    check messages[2].kind == hmkLifecycleEvent
    check messages[2].lifecycleEvent.event == "hcr/patchApplied"
    check messages[3].kind == hmkPatchApplied
    check messages[3].patchApplied.patchId == "patch-0001"
    check messages[3].patchApplied.symbolGeneration == 1'u64
    check messages[3].patchApplied.oldCodeRetained
    check not messages[3].patchApplied.sharedLibraryPositivePath
    check target.callOriginalPointer(FunctionName) == 77

  test "agent endpoint reports patch failures without a shared-library fallback":
    var target = initFakeTarget(
      FunctionName, aarch64PatchableReturnBytes(11, sledNops = 4))
    var request = patchRequest(aarch64ReturnImmediateBytes(77))
    request.patchRequest.directPatchPayload.digest = "blake3-256:wrong"
    var endpoint = initHcrAgentEndpoint(
      SupportProfile, runtimeOps(target), agentPid = 1234)

    discard endpoint.handleCoordinatorMessage(coordinatorHelloAck())
    let responses = endpoint.handleCoordinatorMessage(request)

    check responses.len == 3
    check responses[0].kind == hmkLifecycleEvent
    check responses[0].lifecycleEvent.event == "hcr/patchApplying"
    check responses[1].kind == hmkLifecycleEvent
    check responses[1].lifecycleEvent.event == "hcr/patchFailed"
    check responses[2].kind == hmkPatchFailed
    check responses[2].patchFailed.stage == "applyDirectPatchRequest"
    check target.callOriginalPointer(FunctionName) == 11

  # -------------------------------------------------------------------------
  # GDH-M4 — the endpoint half of design §4.4's capability negotiation.
  #
  # The C agent (`repro_hcr_agent.c`) is what the campaign's gates drive, and
  # it enforces the same rule. This suite covers the Nim endpoint, which is the
  # host shape a Nim embedding uses, so the rule cannot hold in one
  # implementation and quietly not in the other.
  # -------------------------------------------------------------------------

  test "a sourceChanged to a host that did not advertise source-reload is REFUSED, not ignored":
    var target = initFakeTarget(
      FunctionName, aarch64PatchableReturnBytes(11, sledNops = 4))
    var endpoint = initHcrAgentEndpoint(
      SupportProfile, runtimeOps(target), agentPid = 1234)
    discard endpoint.handleCoordinatorMessage(coordinatorHelloAck())

    # Anti-vacuity, the same order the campaign's gate uses: the capability is
    # ASSERTED ABSENT before the refusal means anything.
    check not endpoint.advertisesSourceReload()

    let content = bytesOfString("extends Node\n\nfunc tick() -> int:\n\treturn 2\n")
    let changed = HcrSourceChanged(
      reloadId: "r-0002",
      language: "gdscript",
      changedFiles: @[sourceChangedFile("res://probe.gd", 2'u32, content)])
    let responses = endpoint.handleCoordinatorMessage(HcrAgentMessage(
      schemaId: HcrAgentProtocolSchemaId,
      transportScope: HcrAgentTransportScope,
      protocolVersion: HcrAgentProtocolVersionSourceReload,
      messageId: "coordinator-source-changed-1",
      kind: hmkSourceChanged,
      sourceChanged: changed))

    # The host ANSWERED. An ignored notification would be an empty response
    # sequence, and design §4.4 calls that worse than a refused session.
    check responses.len == 1
    check responses[0].kind == hmkSourceReloadResult
    let res = responses[0].sourceReloadResult
    check res.reloadId == "r-0002"
    check res.outcome == hsroFailed
    check res.reason == HcrReloadReasonCapabilityNotNegotiated
    check res.appliedFiles.len == 0
    check res.refusedFiles.len == 1
    check res.refusedFiles[0].reason == HcrReloadReasonCapabilityNotNegotiated
    # And it survives the wire, so the refusal is a message and not just an
    # object this test built.
    let restored = parseFramedAgentMessage(frameAgentMessage(responses[0]))
    check restored.sourceReloadResult.reason ==
      HcrReloadReasonCapabilityNotNegotiated

  test "the control: the same message to a host that DID advertise is applied":
    var target = initFakeTarget(
      FunctionName, aarch64PatchableReturnBytes(11, sledNops = 4))
    var endpoint = initHcrAgentEndpoint(
      SupportProfile, runtimeOps(target), agentPid = 1234)

    var appliedContent: seq[byte] = @[]
    endpoint.withSourceReload(proc(changed: HcrSourceChanged):
        HcrSourceReloadResult {.gcsafe, raises: [CatchableError].} =
      # A handler that does something observable: it keeps the bytes and
      # reports a digest it recomputed over them, not the one it was sent.
      let file = changed.changedFiles[0]
      {.cast(gcsafe).}:
        appliedContent = file.content
      HcrSourceReloadResult(
        reloadId: changed.reloadId,
        outcome: hsroApplied,
        appliedFiles: @[
          HcrSourceReloadAppliedFile(
            sourcePath: file.sourcePath,
            generation: file.generation,
            pathIndex: 7'u64,
            stepIndex: 481230'u64,
            appliedDigest: sourceSnapshotDigest(file.content),
            appliedLineCount: sourceLineCount(file.content))]))

    check endpoint.advertisesSourceReload()
    check endpoint.capabilities.contains(HcrSourceReloadCapability)
    discard endpoint.handleCoordinatorMessage(coordinatorHelloAck())

    let content = bytesOfString("extends Node\n\nfunc tick() -> int:\n\treturn 2\n")
    let changed = HcrSourceChanged(
      reloadId: "r-0002",
      language: "gdscript",
      changedFiles: @[sourceChangedFile("res://probe.gd", 2'u32, content)])
    let responses = endpoint.handleCoordinatorMessage(HcrAgentMessage(
      schemaId: HcrAgentProtocolSchemaId,
      transportScope: HcrAgentTransportScope,
      protocolVersion: HcrAgentProtocolVersionSourceReload,
      messageId: "coordinator-source-changed-1",
      kind: hmkSourceChanged,
      sourceChanged: changed))

    check responses.len == 1
    let res = responses[0].sourceReloadResult
    check res.outcome == hsroApplied
    check res.reason == ""
    check res.appliedFiles.len == 1
    check res.appliedFiles[0].generation == 2'u32
    check res.appliedFiles[0].appliedDigest == sourceSnapshotDigest(content)
    # The handler really received the bytes — the acknowledgement is not the
    # only witness.
    check appliedContent == content

  test "advertising source-reload without a handler is refused at registration":
    var target = initFakeTarget(
      FunctionName, aarch64PatchableReturnBytes(11, sledNops = 4))
    var endpoint = initHcrAgentEndpoint(
      SupportProfile, runtimeOps(target), agentPid = 1234)
    expect ValueError:
      endpoint.withSourceReload(nil)
    check not endpoint.advertisesSourceReload()

# ---------------------------------------------------------------------------
# Endpoint negotiation rules and reply shapes that the cases above leave
# unasserted.
# ---------------------------------------------------------------------------

proc sourceChangedMessage(): HcrAgentMessage =
  let content = bytesOfString("extends Node\n\nfunc tick() -> int:\n\treturn 2\n")
  HcrAgentMessage(
    schemaId: HcrAgentProtocolSchemaId,
    transportScope: HcrAgentTransportScope,
    protocolVersion: HcrAgentProtocolVersionSourceReload,
    messageId: "coordinator-source-changed-1",
    kind: hmkSourceChanged,
    sourceChanged: HcrSourceChanged(
      reloadId: "r-0002",
      language: "gdscript",
      changedFiles: @[sourceChangedFile("res://probe.gd", 2'u32, content)]))

proc negotiatedEndpoint(target: var FakeTarget): HcrAgentEndpoint =
  result = initHcrAgentEndpoint(
    SupportProfile, runtimeOps(target), agentPid = 1234)
  discard result.handleCoordinatorMessage(coordinatorHelloAck())

suite "HCR agent endpoint negotiation rules":
  test "the hello names this process and the default capabilities":
    var target = initFakeTarget(
      FunctionName, aarch64PatchableReturnBytes(11, sledNops = 4))
    var endpoint = initHcrAgentEndpoint(
      SupportProfile, runtimeOps(target), agentPid = 4321)
    let hello = endpoint.agentHelloMessage()
    check hello.kind == hmkHello
    check hello.hello.agentPid == 4321
    check hello.hello.supportProfile == SupportProfile
    check hello.hello.capabilities == @DefaultAgentCapabilities

  test "a helloAck for another support profile is refused and does not negotiate":
    var target = initFakeTarget(
      FunctionName, aarch64PatchableReturnBytes(11, sledNops = 4))
    var endpoint = initHcrAgentEndpoint(
      SupportProfile, runtimeOps(target), agentPid = 1234)
    var ack = coordinatorHelloAck()
    ack.hello.supportProfile = HcrLinuxX86_64DirectSupportProfile
    expect ValueError:
      discard endpoint.handleCoordinatorMessage(ack)
    check not endpoint.negotiated

  test "a patch request before helloAck is refused and the target is untouched":
    var target = initFakeTarget(
      FunctionName, aarch64PatchableReturnBytes(11, sledNops = 4))
    var endpoint = initHcrAgentEndpoint(
      SupportProfile, runtimeOps(target), agentPid = 1234)
    expect ValueError:
      discard endpoint.handleCoordinatorMessage(
        patchRequest(aarch64ReturnImmediateBytes(77)))
    check target.callOriginalPointer(FunctionName) == 11

  test "a patch request for another support profile is refused and the target is untouched":
    var target = initFakeTarget(
      FunctionName, aarch64PatchableReturnBytes(11, sledNops = 4))
    var endpoint = negotiatedEndpoint(target)
    var request = patchRequest(aarch64ReturnImmediateBytes(77))
    request.patchRequest.supportProfile = HcrLinuxX86_64DirectSupportProfile
    expect ValueError:
      discard endpoint.handleCoordinatorMessage(request)
    check target.callOriginalPointer(FunctionName) == 11

  test "a sourceChanged before helloAck is refused":
    var target = initFakeTarget(
      FunctionName, aarch64PatchableReturnBytes(11, sledNops = 4))
    var endpoint = initHcrAgentEndpoint(
      SupportProfile, runtimeOps(target), agentPid = 1234)
    expect ValueError:
      discard endpoint.handleCoordinatorMessage(sourceChangedMessage())

  test "a message only an agent sends is refused by name":
    var target = initFakeTarget(
      FunctionName, aarch64PatchableReturnBytes(11, sledNops = 4))
    var endpoint = negotiatedEndpoint(target)
    try:
      discard endpoint.handleCoordinatorMessage(endpoint.agentHelloMessage())
      check false
    except ValueError as err:
      check "cannot handle coordinator message kind hello" in err.msg

  test "lifecycle events are numbered in the order they were sent":
    var target = initFakeTarget(
      FunctionName, aarch64PatchableReturnBytes(11, sledNops = 4))
    var endpoint = negotiatedEndpoint(target)
    let responses = endpoint.handleCoordinatorMessage(
      patchRequest(aarch64ReturnImmediateBytes(77)))
    check responses.len == 3
    check responses[0].lifecycleEvent.sequence > 0'u64
    check responses[1].lifecycleEvent.sequence >
      responses[0].lifecycleEvent.sequence
    # Every message id the endpoint issues is distinct.
    check responses[0].messageId != responses[1].messageId
    check responses[1].messageId != responses[2].messageId

  test "registering source-reload on a host that already lists it lists it once":
    var target = initFakeTarget(
      FunctionName, aarch64PatchableReturnBytes(11, sledNops = 4))
    var endpoint = initHcrAgentEndpoint(
      SupportProfile, runtimeOps(target), agentPid = 1234,
      capabilities = ["hcr-agent-protocol", HcrSourceReloadCapability])
    let handler = proc(changed: HcrSourceChanged): HcrSourceReloadResult {.
        gcsafe, raises: [CatchableError].} =
      HcrSourceReloadResult(reloadId: changed.reloadId, outcome: hsroRefused,
        reason: HcrReloadReasonWriterRefused)
    endpoint.withSourceReload(handler)
    endpoint.withSourceReload(handler)
    check endpoint.capabilities.count(HcrSourceReloadCapability) == 1

  test "a handler set on a host that did not advertise source-reload is not run":
    # The refusal is about what the hello said, not about whether a handler
    # happens to be installed: a coordinator that sent the notification anyway
    # must be told the capability was never negotiated.
    var target = initFakeTarget(
      FunctionName, aarch64PatchableReturnBytes(11, sledNops = 4))
    var endpoint = negotiatedEndpoint(target)
    var ran = false
    endpoint.sourceReload = proc(changed: HcrSourceChanged):
        HcrSourceReloadResult {.gcsafe, raises: [CatchableError].} =
      {.cast(gcsafe).}:
        ran = true
      HcrSourceReloadResult(reloadId: changed.reloadId, outcome: hsroApplied)
    check not endpoint.advertisesSourceReload()
    let responses = endpoint.handleCoordinatorMessage(sourceChangedMessage())
    check not ran
    check responses[0].sourceReloadResult.outcome == hsroFailed
    check responses[0].sourceReloadResult.reason ==
      HcrReloadReasonCapabilityNotNegotiated

  test "a handler that raises is reported as a parse-error refusal carrying its message":
    var target = initFakeTarget(
      FunctionName, aarch64PatchableReturnBytes(11, sledNops = 4))
    var endpoint = initHcrAgentEndpoint(
      SupportProfile, runtimeOps(target), agentPid = 1234)
    endpoint.withSourceReload(proc(changed: HcrSourceChanged):
        HcrSourceReloadResult {.gcsafe, raises: [CatchableError].} =
      raise newException(ValueError, "probe.gd:3: unexpected indent"))
    discard endpoint.handleCoordinatorMessage(coordinatorHelloAck())
    let responses = endpoint.handleCoordinatorMessage(sourceChangedMessage())
    check responses.len == 1
    let res = responses[0].sourceReloadResult
    check res.reloadId == "r-0002"
    check res.outcome == hsroFailed
    check res.reason == HcrReloadReasonParseError
    check res.refusedFiles.len == 1
    check res.refusedFiles[0].sourcePath == "res://probe.gd"
    check res.refusedFiles[0].reason == HcrReloadReasonParseError
    check res.refusedFiles[0].detail == "probe.gd:3: unexpected indent"

  test "a socket session stops after maxMessages even when more are waiting":
    when defined(posix):
      var target = initFakeTarget(
        FunctionName, aarch64PatchableReturnBytes(11, sledNops = 4))
      var endpoint = initHcrAgentEndpoint(
        SupportProfile, runtimeOps(target), agentPid = 1234)
      let socketPath = getTempDir() /
        ("repro-hcr-agent-endpoint-" & $getCurrentProcessId() & ".sock")
      var listener = listenHcrAgentUnixSocket(socketPath)
      defer: listener.close()
      var coordinatorConnection = connectHcrAgentUnixSocket(socketPath)
      defer: coordinatorConnection.close()
      var agentConnection = listener.acceptHcrAgentConnection()
      defer: agentConnection.close()

      # Three messages are already waiting; the session may consume two.
      for _ in 1 .. 3:
        discard coordinatorConnection.writeAgentMessage(coordinatorHelloAck())
      check endpoint.runAgentEndpointSession(
        agentConnection, maxMessages = 2) == 2
      # The third is still unread, and it is the next one the peer sees.
      check agentConnection.readAgentMessage().kind == hmkHelloAck
    else:
      skip()

# ---------------------------------------------------------------------------
# Windows direct-versus-DLL delivery selection (`windows_debugger`). The
# selector is pure, so the rule is asserted on every platform; only the
# debugger detection itself needs Windows.
# ---------------------------------------------------------------------------

suite "HCR Windows patch delivery selection":
  test "automatic mode delivers direct only when no native debugger is attached":
    let undebugged = selectWindowsPatchDelivery(hwpmAutomatic, hwdNone)
    check undebugged.accepted
    check undebugged.delivery == hwpdDirect
    for debugger in [hwdWinDbg, hwdVisualStudio, hwdUnknownNative]:
      let selection = selectWindowsPatchDelivery(hwpmAutomatic, debugger)
      checkpoint(debugger.debuggerName)
      check selection.accepted
      check selection.delivery == hwpdSharedLibrary
      check debugger.debuggerName in selection.detail

  test "explicit direct mode under any native debugger is refused by name":
    check selectWindowsPatchDelivery(hwpmDirect, hwdNone).accepted
    for debugger in [hwdWinDbg, hwdVisualStudio, hwdUnknownNative]:
      let selection = selectWindowsPatchDelivery(hwpmDirect, debugger)
      checkpoint(debugger.debuggerName)
      check not selection.accepted
      check selection.refusalReason == HcrWindowsDirectDebuggerRefusal

  test "explicit shared-library mode always delivers the DLL":
    for debugger in HcrWindowsDebuggerKind:
      let selection = selectWindowsPatchDelivery(hwpmSharedLibrary, debugger)
      checkpoint(debugger.debuggerName)
      check selection.accepted
      check selection.delivery == hwpdSharedLibrary
