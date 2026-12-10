import std/[json, strutils, unittest]

import repro_hcr_agent

const SupportProfile = "macos-arm64-direct-hcr-in-codetracer-v1"

proc samplePatchRequest(): HcrPatchRequest =
  HcrPatchRequest(
    schemaId: HcrPatchRequestSchemaIdV1,
    patchId: "patch-0001",
    supportProfile: SupportProfile,
    mode: hpmDirect,
    changedFunctions: @["reprobuild_hcr_patchable_value"],
    targetSymbols: @["_reprobuild_hcr_patchable_value"],
    directPatchPayload: payload([byte 0x20, 0x00, 0x80, 0xd2]),
    debugObjectPayload: payload([byte 0x7f, 0x45, 0x4c, 0x46]),
    unwindMetadataPayload: payload([byte 0x10, 0x00, 0x00, 0x00]),
    sourceGenerationMap: @[
      HcrSourceGenerationEntry(
        sourcePath: "src/patchable.c",
        generation: 1,
        snapshotDigest: "blake3-256:source-generation-1",
        lineTableDigest: "blake3-256:line-table-1")
    ])

proc agentHello(): HcrAgentMessage =
  HcrAgentMessage(
    schemaId: HcrAgentProtocolSchemaId,
    transportScope: HcrAgentTransportScope,
    protocolVersion: HcrAgentProtocolVersion,
    messageId: "msg-hello",
    kind: hmkHello,
    hello: HcrHello(
      supportProfile: SupportProfile,
      agentPid: 1234,
      capabilities: @[
        "hcr-agent-protocol",
        "direct-patch-injection",
        "debug-object-payloads",
        "unwind-metadata-payloads"
      ]))

proc coordinatorHelloAck(): HcrAgentMessage =
  HcrAgentMessage(
    schemaId: HcrAgentProtocolSchemaId,
    transportScope: HcrAgentTransportScope,
    protocolVersion: HcrAgentProtocolVersion,
    messageId: "msg-hello-ack",
    kind: hmkHelloAck,
    hello: HcrHello(
      supportProfile: SupportProfile,
      agentPid: 0,
      capabilities: @["hcr-agent-protocol"]))

proc patchRequestMessage(): HcrAgentMessage =
  HcrAgentMessage(
    schemaId: HcrAgentProtocolSchemaId,
    transportScope: HcrAgentTransportScope,
    protocolVersion: HcrAgentProtocolVersion,
    messageId: "msg-patch-request",
    kind: hmkPatchRequest,
    patchRequest: samplePatchRequest())

proc lifecycleMessage(patchId: string; event: string): HcrAgentMessage =
  HcrAgentMessage(
    schemaId: HcrAgentProtocolSchemaId,
    transportScope: HcrAgentTransportScope,
    protocolVersion: HcrAgentProtocolVersion,
    messageId: "msg-lifecycle",
    kind: hmkLifecycleEvent,
    lifecycleEvent: HcrLifecycleEvent(
      patchId: patchId,
      event: event,
      sequence: 1))

proc patchAppliedMessage(sharedLibraryPositivePath = false): HcrAgentMessage =
  HcrAgentMessage(
    schemaId: HcrAgentProtocolSchemaId,
    transportScope: HcrAgentTransportScope,
    protocolVersion: HcrAgentProtocolVersion,
    messageId: "msg-patch-applied",
    kind: hmkPatchApplied,
    patchApplied: HcrPatchApplied(
      patchId: "patch-0001",
      changedFunctions: @["reprobuild_hcr_patchable_value"],
      symbolGeneration: 1,
      debugObjectDigest: "blake3-256:debug-object",
      unwindMetadataDigest: "blake3-256:unwind",
      sourceGenerationMapDigest: "blake3-256:source-map",
      oldCodeRetained: true,
      sharedLibraryPositivePath: sharedLibraryPositivePath))

suite "HCR agent protocol":
  test "patch request frames round-trip with payload digests":
    let request = samplePatchRequest()
    let message = HcrAgentMessage(
      schemaId: HcrAgentProtocolSchemaId,
      transportScope: HcrAgentTransportScope,
      protocolVersion: HcrAgentProtocolVersion,
      messageId: "msg-0001",
      kind: hmkPatchRequest,
      patchRequest: request)

    let frame = frameAgentMessage(message)
    check frame.startsWith("Content-Length: ")
    let decoded = parseFramedAgentMessage(frame)

    check decoded.schemaId == HcrAgentProtocolSchemaId
    check decoded.transportScope == HcrAgentTransportScope
    check decoded.protocolVersion == HcrAgentProtocolVersion
    check decoded.kind == hmkPatchRequest
    check decoded.patchRequest.schemaId == HcrPatchRequestSchemaIdV1
    check decoded.patchRequest.patchId == "patch-0001"
    check decoded.patchRequest.supportProfile == SupportProfile
    check decoded.patchRequest.mode == hpmDirect
    check decoded.patchRequest.changedFunctions ==
      @["reprobuild_hcr_patchable_value"]
    check decoded.patchRequest.directPatchPayload.bytes ==
      @[byte 0x20, 0x00, 0x80, 0xd2]
    check decoded.patchRequest.debugObjectPayload.digest ==
      payload([byte 0x7f, 0x45, 0x4c, 0x46]).digest
    check decoded.patchRequest.sourceGenerationMap[0].generation == 1'u32

  test "patch applied event carries debugger and replay evidence handles":
    let message = HcrAgentMessage(
      schemaId: HcrAgentProtocolSchemaId,
      transportScope: HcrAgentTransportScope,
      protocolVersion: HcrAgentProtocolVersion,
      messageId: "msg-0002",
      kind: hmkPatchApplied,
      patchApplied: HcrPatchApplied(
        patchId: "patch-0001",
        changedFunctions: @["reprobuild_hcr_patchable_value"],
        symbolGeneration: 1,
        debugObjectDigest: "blake3-256:debug-object",
        unwindMetadataDigest: "blake3-256:unwind",
        sourceGenerationMapDigest: "blake3-256:source-map",
        entryAddress: "0x10403c000",
        dispatchAddress: "0x104078000",
        oldCodeRetained: true,
        sharedLibraryPositivePath: false))

    let decoded = parseFramedAgentMessage(frameAgentMessage(message))

    check decoded.kind == hmkPatchApplied
    check decoded.patchApplied.patchId == "patch-0001"
    check decoded.patchApplied.symbolGeneration == 1'u64
    check decoded.patchApplied.entryAddress == "0x10403c000"
    check decoded.patchApplied.dispatchAddress == "0x104078000"
    check decoded.patchApplied.oldCodeRetained
    check not decoded.patchApplied.sharedLibraryPositivePath

  test "a v2 patch request names its target by SymbolRef and round-trips it":
    # HCR-Overview §4.3. Regression: the request used to carry bare names
    # only, so two same-named `static` targets could not be told apart.
    var request = samplePatchRequest()
    request.schemaId = HcrPatchRequestSchemaId
    request.targetSymbols = @["helper"]
    request.targetSymbolRefs = @[HcrSymbolRef(symbolName: "helper",
      binding: HcrSymbolBindingLocal, translationUnit: "src/a.c",
      image: "game", linkValue: 0x401136'u64)]
    let wire = patchRequestJson(request)
    check wire["schemaId"].getStr() == HcrPatchRequestSchemaId
    check wire["targetSymbolRefs"][0]["linkValue"].getStr() == "0x401136"
    let decoded = parsePatchRequest(parseJson($wire))
    check decoded.targetSymbolRefs == request.targetSymbolRefs

  test "a v2 patch request is refused when its SymbolRefs cannot name the target":
    proc refused(edit: proc(r: var HcrPatchRequest)): bool =
      var request = samplePatchRequest()
      request.schemaId = HcrPatchRequestSchemaId
      request.targetSymbols = @["helper"]
      request.targetSymbolRefs = @[HcrSymbolRef(symbolName: "helper",
        binding: HcrSymbolBindingLocal, translationUnit: "a.c")]
      edit(request)
      try:
        discard parsePatchRequest(patchRequestJson(request))
        false
      except ValueError:
        true
    check not refused(proc(r: var HcrPatchRequest) = discard)
    # No refs at all: v2 never falls back to the bare name.
    check refused(proc(r: var HcrPatchRequest) = r.targetSymbolRefs = @[])
    # A local without its translation unit.
    check refused(proc(r: var HcrPatchRequest) =
      r.targetSymbolRefs[0].translationUnit = "")
    # A global attributed to a source file.
    check refused(proc(r: var HcrPatchRequest) =
      r.targetSymbolRefs[0].binding = HcrSymbolBindingGlobal)
    # A ref that names a different symbol than targetSymbols.
    check refused(proc(r: var HcrPatchRequest) =
      r.targetSymbolRefs[0].symbolName = "other")
    check refused(proc(r: var HcrPatchRequest) =
      r.targetSymbolRefs[0].binding = "static")
    # v1 cannot smuggle refs it would then ignore.
    check refused(proc(r: var HcrPatchRequest) =
      r.schemaId = HcrPatchRequestSchemaIdV1)

  test "payload digest mismatches fail closed":
    let request = patchRequestJson(samplePatchRequest())
    request["directPatchPayload"]["digest"] =
      newJString("blake3-256:not-the-payload")

    expect ValueError:
      discard parsePatchRequest(request)

  test "unsupported patch modes are rejected by the direct profile codec":
    let request = patchRequestJson(samplePatchRequest())
    request["mode"] = newJString("shared-library")

    expect ValueError:
      discard parsePatchRequest(request)

  test "session accepts the negotiated direct patch lifecycle":
    var session = initHcrAgentSession(SupportProfile)

    session.observeAgentProtocolMessage(hmdAgentToCoordinator, agentHello())
    check session.state == hssAgentHelloReceived
    session.observeAgentProtocolMessage(
      hmdCoordinatorToAgent, coordinatorHelloAck())
    check session.state == hssNegotiated
    session.observeAgentProtocolMessage(
      hmdCoordinatorToAgent, patchRequestMessage())
    check session.state == hssPatchRequested
    session.observeAgentProtocolMessage(
      hmdAgentToCoordinator,
      lifecycleMessage("patch-0001", "hcr/patchApplied"))
    session.observeAgentProtocolMessage(
      hmdAgentToCoordinator, patchAppliedMessage())

    check session.state == hssPatchFinished
    check session.activePatchId == "patch-0001"
    check session.lifecycleEvents == @["hcr/patchApplied"]

  test "a session serves more than one patch, and tells them apart":
    ## H5 — the live-edit loop's protocol precondition.
    ##
    ## This used to be impossible from the coordinator side:
    ## `observePatchRequest` required `hssNegotiated`, so a second direct patch
    ## on one connection raised "patch request is invalid in HCR session state
    ## hssPatchFinished". Both of the other two layers had already lifted the
    ## limit — GDH-M4 gave the agent a frame loop that runs until the peer
    ## closes, and the Linux provider's per-site bookkeeping bumps
    ## `site->generation` rather than refusing a window it already owns — so
    ## the only component with no re-patch machinery was vetoing the two that
    ## had it. The flame cannot be edited as you type without this.
    var session = initHcrAgentSession(SupportProfile)
    session.observeAgentProtocolMessage(hmdAgentToCoordinator, agentHello())
    session.observeAgentProtocolMessage(
      hmdCoordinatorToAgent, coordinatorHelloAck())

    for generation in 1 .. 3:
      var request = patchRequestMessage()
      request.patchRequest.patchId = "patch-000" & $generation
      session.observeAgentProtocolMessage(hmdCoordinatorToAgent, request)
      check session.state == hssPatchRequested
      session.observeAgentProtocolMessage(
        hmdAgentToCoordinator,
        lifecycleMessage("patch-000" & $generation, "hcr/patchApplied"))
      var applied = patchAppliedMessage()
      applied.patchApplied.patchId = "patch-000" & $generation
      applied.patchApplied.symbolGeneration = uint64(generation)
      session.observeAgentProtocolMessage(hmdAgentToCoordinator, applied)
      check session.state == hssPatchFinished

    check session.patchesRequested == 3
    check session.seenPatchIds == @["patch-0001", "patch-0002", "patch-0003"]
    # The lifecycle events are the CURRENT patch's, not an accumulation. A
    # session whose event list grew across patches would let a later patch
    # satisfy `observePatchApplied`'s "hcr/patchApplied was seen" precondition
    # with an event belonging to an earlier one.
    check session.lifecycleEvents == @["hcr/patchApplied"]

  test "a session refuses a reused patchId":
    ## `seenReloadIds`' rule, one protocol over. Two patches sharing an id are
    ## indistinguishable in the agent's report and in the recorded
    ## `evCodePatch`, so a second patch that never landed is indistinguishable
    ## from one that did.
    var session = initHcrAgentSession(SupportProfile)
    session.observeAgentProtocolMessage(hmdAgentToCoordinator, agentHello())
    session.observeAgentProtocolMessage(
      hmdCoordinatorToAgent, coordinatorHelloAck())
    session.observeAgentProtocolMessage(
      hmdCoordinatorToAgent, patchRequestMessage())
    session.observeAgentProtocolMessage(
      hmdAgentToCoordinator,
      lifecycleMessage("patch-0001", "hcr/patchApplied"))
    session.observeAgentProtocolMessage(
      hmdAgentToCoordinator, patchAppliedMessage())
    check session.state == hssPatchFinished

    expect ValueError:
      session.observeAgentProtocolMessage(
        hmdCoordinatorToAgent, patchRequestMessage())

  test "a REFUSED patch does not end the session":
    ## The edit-as-you-type property: typing a value the product declines must
    ## leave the flame still patchable. The agent does not close the socket on
    ## a `patchFailed`, so the coordinator must not treat one as terminal
    ## either.
    var session = initHcrAgentSession(SupportProfile)
    session.observeAgentProtocolMessage(hmdAgentToCoordinator, agentHello())
    session.observeAgentProtocolMessage(
      hmdCoordinatorToAgent, coordinatorHelloAck())
    session.observeAgentProtocolMessage(
      hmdCoordinatorToAgent, patchRequestMessage())
    session.observeAgentProtocolMessage(
      hmdAgentToCoordinator,
      HcrAgentMessage(
        schemaId: HcrAgentProtocolSchemaId,
        transportScope: HcrAgentTransportScope,
        protocolVersion: HcrAgentProtocolVersion,
        messageId: "msg-patch-failed",
        kind: hmkPatchFailed,
        patchFailed: HcrPatchFailed(
          patchId: "patch-0001",
          stage: "applyDirectPatchRequest",
          message: "direct patch refused: quiescence-failed")))
    check session.state == hssFailed

    var second = patchRequestMessage()
    second.patchRequest.patchId = "patch-0002"
    session.observeAgentProtocolMessage(hmdCoordinatorToAgent, second)
    check session.state == hssPatchRequested
    check session.patchesRequested == 2

  test "session rejects patch requests before capability negotiation":
    var session = initHcrAgentSession(SupportProfile)

    expect ValueError:
      session.observeAgentProtocolMessage(
        hmdCoordinatorToAgent, patchRequestMessage())

  test "session rejects empty patch ids":
    var session = initHcrAgentSession(SupportProfile)
    session.observeAgentProtocolMessage(hmdAgentToCoordinator, agentHello())
    session.observeAgentProtocolMessage(
      hmdCoordinatorToAgent, coordinatorHelloAck())

    var message = patchRequestMessage()
    message.patchRequest.patchId = ""
    expect ValueError:
      session.observeAgentProtocolMessage(hmdCoordinatorToAgent, message)

  test "session rejects mismatched patch ids and shared-library success":
    var session = initHcrAgentSession(SupportProfile)
    session.observeAgentProtocolMessage(hmdAgentToCoordinator, agentHello())
    session.observeAgentProtocolMessage(
      hmdCoordinatorToAgent, coordinatorHelloAck())
    session.observeAgentProtocolMessage(
      hmdCoordinatorToAgent, patchRequestMessage())

    expect ValueError:
      session.observeAgentProtocolMessage(
        hmdAgentToCoordinator,
        lifecycleMessage("patch-9999", "hcr/patchApplied"))

    session.observeAgentProtocolMessage(
      hmdAgentToCoordinator,
      lifecycleMessage("patch-0001", "hcr/patchApplied"))
    expect ValueError:
      session.observeAgentProtocolMessage(
        hmdAgentToCoordinator,
        patchAppliedMessage(sharedLibraryPositivePath = true))

  test "Windows direct session accepts a loaded-DLL positive path":
    var session = initHcrAgentSession(
      HcrWindowsX86_64DirectSupportProfile)
    var hello = agentHello()
    hello.hello.supportProfile = HcrWindowsX86_64DirectSupportProfile
    session.observeAgentProtocolMessage(hmdAgentToCoordinator, hello)
    var ack = coordinatorHelloAck()
    ack.hello.supportProfile = HcrWindowsX86_64DirectSupportProfile
    session.observeAgentProtocolMessage(hmdCoordinatorToAgent, ack)
    var request = patchRequestMessage()
    request.patchRequest.supportProfile =
      HcrWindowsX86_64DirectSupportProfile
    session.observeAgentProtocolMessage(hmdCoordinatorToAgent, request)
    session.observeAgentProtocolMessage(
      hmdAgentToCoordinator,
      lifecycleMessage("patch-0001", "hcr/patchApplied"))
    session.observeAgentProtocolMessage(
      hmdAgentToCoordinator,
      patchAppliedMessage(sharedLibraryPositivePath = true))
    check session.state == hssPatchFinished

  # --- HLX-M7 -------------------------------------------------------------
  # Design: `reprobuild-specs/HCR/Linux-ELF-Provider.md` §10.3; protocol
  # `Hot-Code-Reloading-High-Level-Interfaces.md` §7.2 / §7.3.
  #
  # `allowed_mocks: none`. These drive the production codec and the production
  # session rules; nothing is stubbed.

  test "replay refuses a patch bundle whose supportProfile is not this host's":
    # §7.3 applies a stored bundle to a REPLAY process. The bundle's wire format
    # carries no architecture or ABI tag, so on a foreign host it would be
    # applied blindly — a linux-x86_64 `E9 rel32` published into an arm64
    # process is not a wrong patch, it is arbitrary code. `observeHello`
    # already refuses a mismatch during a live session; replay reads its profile
    # out of the recorded CodePatchEvent instead of off a socket, so the check
    # has to be callable without one.
    verifyBundleSupportProfile(HcrLinuxX86_64DirectSupportProfile,
                               HcrLinuxX86_64DirectSupportProfile)

    expect ValueError:
      verifyBundleSupportProfile(HcrMacosArm64DirectSupportProfile,
                                 HcrLinuxX86_64DirectSupportProfile)
    expect ValueError:
      verifyBundleSupportProfile(HcrLinuxX86_64DirectSupportProfile,
                                 HcrMacosArm64DirectSupportProfile)

  test "a bundle that names no supportProfile is refused, not waved through":
    # "Cannot be shown to match this host" must not be spelled "matches". An
    # empty profile is the shape a trace recorded by an agent that never
    # reported one would have, and applying its bundle would be the §7.3
    # equivalent of patching on faith.
    expect ValueError:
      verifyBundleSupportProfile("", HcrLinuxX86_64DirectSupportProfile)
    expect ValueError:
      verifyBundleSupportProfile(HcrLinuxX86_64DirectSupportProfile, "")

  test "the codePatchEvent report survives a protocol round trip":
    # The agent's report of what it recorded has to reach the coordinator
    # intact: it is the client's only way to learn whether the recording it is
    # inside carries the code-version boundary, and it is a gate's second,
    # independently transported copy of the digests.
    var applied = HcrPatchApplied(
      patchId: "patch-0001",
      changedFunctions: @["hcr_target"],
      symbolGeneration: 3'u64,
      debugObjectDigest: "blake3-256:debug",
      unwindMetadataDigest: "blake3-256:unwind",
      sourceGenerationMapDigest: "blake3-256:map",
      entryAddress: "0x1000",
      dispatchAddress: "0x2000",
      oldCodeRetained: true,
      sharedLibraryPositivePath: false)
    applied.codePatchEvent = HcrCodePatchEvent(
      present: true,
      recorded: true,
      bridgePresent: true,
      bridgeResult: 1,
      hashSelfTest: true,
      publicationTier: 1'u32,
      codeHashBefore: "sha256:" & repeat('a', 64),
      codeHashAfter: "sha256:" & repeat('b', 64),
      patchBundle: "sha256:" & repeat('c', 64),
      claimHeld: true)

    let message = HcrAgentMessage(
      schemaId: HcrAgentProtocolSchemaId,
      transportScope: HcrAgentTransportScope,
      protocolVersion: HcrAgentProtocolVersion,
      messageId: "agent-patch-applied-1",
      kind: hmkPatchApplied,
      patchApplied: applied)
    let restored = parseFramedAgentMessage(frameAgentMessage(message))
    check restored.patchApplied.codePatchEvent == applied.codePatchEvent
    check restored.patchApplied.symbolGeneration == 3'u64

  test "a claim conflict is reported as a named skipped function":
    # §10.1: the claim map's rule ends "never to a silent skip". A refusal that
    # reached the client as a bare message string would satisfy the letter and
    # not the point — the client could not tell a contested function from a
    # broken one without parsing prose.
    var failed = HcrPatchFailed(
      patchId: "patch-0001",
      stage: "applyDirectPatchRequest",
      message: "direct patch refused: claimed-by-recorder")
    failed.skippedFunctions = @[HcrSkippedFunction(
      function: "hcr_target",
      reason: "claimed-by-recorder",
      holder: 1'u32,
      windowAddress: "0x7f0000001000")]

    let message = HcrAgentMessage(
      schemaId: HcrAgentProtocolSchemaId,
      transportScope: HcrAgentTransportScope,
      protocolVersion: HcrAgentProtocolVersion,
      messageId: "agent-patch-failed-1",
      kind: hmkPatchFailed,
      patchFailed: failed)
    let restored = parseFramedAgentMessage(frameAgentMessage(message))
    check restored.patchFailed.skippedFunctions.len == 1
    check restored.patchFailed.skippedFunctions[0].reason ==
      "claimed-by-recorder"
    check restored.patchFailed.skippedFunctions[0].holder == 1'u32

  test "an absent codePatchEvent is not the same as an unrecorded one":
    # A non-Linux agent emits no `codePatchEvent` at all, and that must decode
    # to "not attempted" rather than to "attempted and not recorded". Only the
    # second is ever a defect, and collapsing them would hide it.
    let applied = HcrPatchApplied(
      patchId: "patch-0001",
      changedFunctions: @["hcr_target"],
      symbolGeneration: 1'u64,
      debugObjectDigest: "d",
      unwindMetadataDigest: "u",
      sourceGenerationMapDigest: "m",
      oldCodeRetained: true,
      sharedLibraryPositivePath: false)
    let message = HcrAgentMessage(
      schemaId: HcrAgentProtocolSchemaId,
      transportScope: HcrAgentTransportScope,
      protocolVersion: HcrAgentProtocolVersion,
      messageId: "agent-patch-applied-1",
      kind: hmkPatchApplied,
      patchApplied: applied)
    let restored = parseFramedAgentMessage(frameAgentMessage(message))
    check not restored.patchApplied.codePatchEvent.present
    check not restored.patchApplied.codePatchEvent.recorded

# ---------------------------------------------------------------------------
# GDH-M4 — the `sourceChanged` / `sourceReloadResult` pair (design §4.3/§4.4).
# ---------------------------------------------------------------------------

const
  GdhPath = "res://gdh4/probe.gd"
  GdhV2 = "extends Node\n\nfunc tick() -> int:\n\treturn 2\n"
  GdhV3 = "extends Node\n\nfunc tick() -> int:\n\treturn 3\n"

proc gdhSourceChanged(reloadId: string; generation: uint32;
                      text: string): HcrAgentMessage =
  HcrAgentMessage(
    schemaId: HcrAgentProtocolSchemaId,
    transportScope: HcrAgentTransportScope,
    protocolVersion: HcrAgentProtocolVersionSourceReload,
    messageId: "coordinator-source-changed-1",
    kind: hmkSourceChanged,
    sourceChanged: HcrSourceChanged(
      reloadId: reloadId,
      language: "gdscript",
      changedFiles: @[
        sourceChangedFile(GdhPath, generation, bytesOfString(text))]))

proc gdhAppliedResult(reloadId: string;
                      generation: uint32): HcrAgentMessage =
  HcrAgentMessage(
    schemaId: HcrAgentProtocolSchemaId,
    transportScope: HcrAgentTransportScope,
    protocolVersion: HcrAgentProtocolVersionSourceReload,
    messageId: "agent-source-reload-result-1",
    kind: hmkSourceReloadResult,
    sourceReloadResult: HcrSourceReloadResult(
      reloadId: reloadId,
      outcome: hsroApplied,
      appliedFiles: @[
        HcrSourceReloadAppliedFile(
          sourcePath: GdhPath,
          generation: generation,
          pathIndex: 7'u64,
          stepIndex: 481230'u64,
          appliedDigest: sourceSnapshotDigest(bytesOfString(GdhV2)),
          appliedLineCount: sourceLineCount(bytesOfString(GdhV2)))]))

suite "GDH-M4 source reload protocol":
  test "the digest both ends must agree on is SHA-256, pinned to FIPS 180-4":
    # The C agent recomputes these with `repro_hcr_sha256.h` and the
    # coordinator with `source_digest.nim`. Two independent implementations
    # agreeing is only evidence if both are pinned to the published vectors —
    # otherwise they could agree on being wrong together.
    check sha256Hex("") ==
      "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    check sha256Hex("abc") ==
      "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    check sha256Hex(
      "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq") ==
      "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
    check sourceSnapshotDigest(bytesOfString("abc")).startsWith("sha256:")
    check digestAlgorithmOf(sourceSnapshotDigest(bytesOfString("abc"))) ==
      "sha256"
    # An untagged digest must NOT be read as this algorithm. A host that
    # guessed would report a verification it did not perform.
    check digestAlgorithmOf("deadbeef") == ""

  test "the line table and the line count agree on the same convention":
    # They have to: a file could otherwise pass `lineCount` and fail
    # `lineTableDigest` for a reason no reader could act on.
    check sourceLineCount(bytesOfString("a\nb\nc\n")) == 3'u32
    check sourceLineCount(bytesOfString("a\nb\nc")) == 3'u32
    check sourceLineCount(bytesOfString("")) == 0'u32
    check sourceLineStartOffsets(bytesOfString("a\nb\nc\n")) == @[0'u32, 2'u32, 4'u32]
    check uint32(sourceLineStartOffsets(bytesOfString("a\nbb\nc")).len) ==
      sourceLineCount(bytesOfString("a\nbb\nc"))
    # Same line count, different bytes: the case §4.3 says `lineTableDigest`
    # exists for, where an index- or count-keyed scheme looks right.
    check sourceLineCount(bytesOfString(GdhV2)) ==
      sourceLineCount(bytesOfString(GdhV3))
    check sourceSnapshotDigest(bytesOfString(GdhV2)) !=
      sourceSnapshotDigest(bytesOfString(GdhV3))

  test "a sourceChanged frame round-trips with its content intact":
    let message = gdhSourceChanged("gdh4-r-0002", 2'u32, GdhV2)
    let restored = parseFramedAgentMessage(frameAgentMessage(message))
    check restored.kind == hmkSourceChanged
    check restored.protocolVersion == HcrAgentProtocolVersionSourceReload
    check restored.sourceChanged.reloadId == "gdh4-r-0002"
    check restored.sourceChanged.changedFiles.len == 1
    let file = restored.sourceChanged.changedFiles[0]
    check file.sourcePath == GdhPath
    check file.generation == 2'u32
    check file.contentEncoding == hsceInline
    check file.content == bytesOfString(GdhV2)
    check file.snapshotDigest == sourceSnapshotDigest(bytesOfString(GdhV2))
    check file.lineCount == sourceLineCount(bytesOfString(GdhV2))

  test "generation 1 is refused by name on BOTH directions of the wire":
    # §4.3 numbered generations so that 1 — the content the process started
    # with — is never a valid notification value. That is what turns the
    # shipping `symbolGeneration: 1` hardcode into a protocol error here
    # instead of a plausible one.
    expect ValueError:
      discard parseFramedAgentMessage(
        frameAgentMessage(gdhSourceChanged("gdh4-r-0002", 1'u32, GdhV2)))
    expect ValueError:
      discard parseFramedAgentMessage(
        frameAgentMessage(gdhAppliedResult("gdh4-r-0002", 1'u32)))
    # …and 2 is accepted, so the refusal above is about the value and not
    # about the shape of the message.
    let ok = parseFramedAgentMessage(
      frameAgentMessage(gdhAppliedResult("gdh4-r-0002", 2'u32)))
    check ok.sourceReloadResult.appliedFiles[0].generation == 2'u32

  test "the source-reload messages exist only on protocolVersion 2":
    var message = gdhSourceChanged("gdh4-r-0002", 2'u32, GdhV2)
    message.protocolVersion = HcrAgentProtocolVersion
    expect ValueError:
      discard parseFramedAgentMessage(frameAgentMessage(message))

  test "\"applied\" with nothing applied is refused":
    # Trap 2: a chain of `success: true` is not a result. The parser refuses
    # the shape so that no consumer has to remember to check it.
    var message = gdhAppliedResult("gdh4-r-0002", 2'u32)
    message.sourceReloadResult.appliedFiles = @[]
    expect ValueError:
      discard parseFramedAgentMessage(frameAgentMessage(message))
    # `reason` is non-empty iff the outcome is not applied — both halves.
    var withReason = gdhAppliedResult("gdh4-r-0002", 2'u32)
    withReason.sourceReloadResult.reason = "something"
    expect ValueError:
      discard parseFramedAgentMessage(frameAgentMessage(withReason))
    var refusedNoReason = gdhAppliedResult("gdh4-r-0002", 2'u32)
    refusedNoReason.sourceReloadResult.outcome = hsroFailed
    refusedNoReason.sourceReloadResult.appliedFiles = @[]
    refusedNoReason.sourceReloadResult.reason = ""
    expect ValueError:
      discard parseFramedAgentMessage(frameAgentMessage(refusedNoReason))

  test "an applied file with no recomputed digest is refused":
    # ADDED AT REVIEW. `appliedLineCount == 0` and `appliedFiles == []` were
    # already refused; an empty `appliedDigest` was not, which left one shape
    # representable: a host whose digest computation failed answering
    # `applied` with the evidence field blank and everything else intact.
    var noDigest = gdhAppliedResult("gdh4-r-0002", 2'u32)
    noDigest.sourceReloadResult.appliedFiles[0].appliedDigest = ""
    expect ValueError:
      discard parseFramedAgentMessage(frameAgentMessage(noDigest))
    # An UNTAGGED digest is refused too: a reader cannot recompute a bare hex
    # string without knowing the algorithm, so it is not a digest.
    var untagged = gdhAppliedResult("gdh4-r-0002", 2'u32)
    untagged.sourceReloadResult.appliedFiles[0].appliedDigest =
      sha256Hex(GdhV2)
    expect ValueError:
      discard parseFramedAgentMessage(frameAgentMessage(untagged))
    # …and the tagged one is accepted, so the refusals above are about the
    # field's content and not about the message's shape.
    let ok = parseFramedAgentMessage(
      frameAgentMessage(gdhAppliedResult("gdh4-r-0002", 2'u32)))
    check ok.sourceReloadResult.appliedFiles[0].appliedDigest ==
      sourceSnapshotDigest(bytesOfString(GdhV2))

  test "a mandatory lineCount of zero is refused":
    var message = gdhSourceChanged("gdh4-r-0002", 2'u32, GdhV2)
    message.sourceChanged.changedFiles[0].lineCount = 0'u32
    expect ValueError:
      discard parseFramedAgentMessage(frameAgentMessage(message))

  test "an empty changedFiles list is refused":
    var message = gdhSourceChanged("gdh4-r-0002", 2'u32, GdhV2)
    message.sourceChanged.changedFiles = @[]
    expect ValueError:
      discard parseFramedAgentMessage(frameAgentMessage(message))

  test "a refused file must carry a named reason":
    let message = HcrAgentMessage(
      schemaId: HcrAgentProtocolSchemaId,
      transportScope: HcrAgentTransportScope,
      protocolVersion: HcrAgentProtocolVersionSourceReload,
      messageId: "agent-source-reload-result-1",
      kind: hmkSourceReloadResult,
      sourceReloadResult: HcrSourceReloadResult(
        reloadId: "gdh4-r-0002",
        outcome: hsroFailed,
        reason: HcrReloadReasonCapabilityNotNegotiated,
        refusedFiles: @[
          HcrSourceReloadRefusedFile(
            sourcePath: GdhPath, generation: 2'u32, reason: "")]))
    expect ValueError:
      discard parseFramedAgentMessage(frameAgentMessage(message))

  test "a session refuses a reused reloadId and a mismatched acknowledgement":
    var session = initHcrAgentSession(SupportProfile)
    session.observeAgentProtocolMessage(hmdAgentToCoordinator,
      HcrAgentMessage(
        schemaId: HcrAgentProtocolSchemaId,
        transportScope: HcrAgentTransportScope,
        protocolVersion: HcrAgentProtocolVersion,
        messageId: "agent-hello-1",
        kind: hmkHello,
        hello: HcrHello(
          supportProfile: SupportProfile, agentPid: 1,
          capabilities: @["hcr-agent-protocol", HcrSourceReloadCapability])))
    check session.hostAdvertisedSourceReload()
    session.observeAgentProtocolMessage(hmdCoordinatorToAgent,
      HcrAgentMessage(
        schemaId: HcrAgentProtocolSchemaId,
        transportScope: HcrAgentTransportScope,
        protocolVersion: HcrAgentProtocolVersion,
        messageId: "coordinator-hello-ack-1",
        kind: hmkHelloAck,
        hello: HcrHello(supportProfile: SupportProfile, agentPid: 0,
          capabilities: @["hcr-agent-protocol"])))
    check session.state == hssNegotiated

    session.observeAgentProtocolMessage(hmdCoordinatorToAgent,
      gdhSourceChanged("gdh4-r-0002", 2'u32, GdhV2))
    check session.state == hssSourceReloadRequested
    # An acknowledgement for a different reload is refused: without this, two
    # notifications in flight could be answered once and counted twice.
    expect ValueError:
      session.observeAgentProtocolMessage(hmdAgentToCoordinator,
        gdhAppliedResult("gdh4-r-9999", 2'u32))
    session.observeAgentProtocolMessage(hmdAgentToCoordinator,
      gdhAppliedResult("gdh4-r-0002", 2'u32))
    check session.state == hssNegotiated
    check session.sourceReloadResults.len == 1
    # §4.3 requires the id to be unique per notification.
    expect ValueError:
      session.observeAgentProtocolMessage(hmdCoordinatorToAgent,
        gdhSourceChanged("gdh4-r-0002", 3'u32, GdhV3))

# ---------------------------------------------------------------------------
# Session negotiation and patch-lifecycle rules that the cases above leave
# unasserted. Each case drives the production `HcrAgentSession`; nothing is
# stubbed.
# ---------------------------------------------------------------------------

proc negotiatedSession(): HcrAgentSession =
  result = initHcrAgentSession(SupportProfile)
  result.observeAgentProtocolMessage(hmdAgentToCoordinator, agentHello())
  result.observeAgentProtocolMessage(
    hmdCoordinatorToAgent, coordinatorHelloAck())

proc patchFailedMessage(patchId, stage, text: string): HcrAgentMessage =
  HcrAgentMessage(
    schemaId: HcrAgentProtocolSchemaId,
    transportScope: HcrAgentTransportScope,
    protocolVersion: HcrAgentProtocolVersion,
    messageId: "msg-patch-failed",
    kind: hmkPatchFailed,
    patchFailed: HcrPatchFailed(patchId: patchId, stage: stage,
      message: text))

proc helloRefusal(session: var HcrAgentSession;
                  hello: HcrAgentMessage): string =
  ## The refusal's text, or "" when the hello was accepted.
  try:
    session.observeAgentProtocolMessage(hmdAgentToCoordinator, hello)
    ""
  except ValueError as err:
    err.msg

suite "HCR agent session negotiation and patch rules":
  test "a hello from an agent built for another support profile is refused":
    var session = initHcrAgentSession(SupportProfile)
    var hello = agentHello()
    hello.hello.supportProfile = HcrLinuxX86_64DirectSupportProfile
    let refusal = session.helloRefusal(hello)
    check "support profile mismatch" in refusal
    check HcrLinuxX86_64DirectSupportProfile in refusal
    check session.state == hssNew

  test "a hello that does not speak hcr-agent-protocol is refused":
    var session = initHcrAgentSession(SupportProfile)
    var hello = agentHello()
    hello.hello.capabilities = @["direct-patch-injection"]
    check "hcr-agent-protocol" in session.helloRefusal(hello)
    check session.state == hssNew

  test "a host that reports it cannot be patched is refused at negotiation, by its reason":
    # The agent's own diagnostic names the blocking policy, so the refusal
    # must carry it rather than a generic "unsupported".
    var unsupported = agentHello()
    unsupported.hello.patchingSupportedReported = true
    unsupported.hello.patchingSupported = false
    unsupported.hello.unsupportedReason =
      "host-text-replacement-refused: PR_SET_MDWE"
    var session = initHcrAgentSession(SupportProfile)
    let refusal = session.helloRefusal(unsupported)
    check "cannot be patched" in refusal
    check "host-text-replacement-refused: PR_SET_MDWE" in refusal
    check session.state == hssNew

    # The same refusal is reached through the wire, not only from an object.
    var overWire = initHcrAgentSession(SupportProfile)
    check "host-text-replacement-refused" in overWire.helloRefusal(
      parseFramedAgentMessage(frameAgentMessage(unsupported)))

    # An explicit `false` with no reason is still refused, and says so.
    var unnamed = unsupported
    unnamed.hello.unsupportedReason = ""
    var unnamedSession = initHcrAgentSession(SupportProfile)
    check "named no reason" in unnamedSession.helloRefusal(unnamed)

    # The control: an explicit `true` negotiates.
    var supported = unsupported
    supported.hello.patchingSupported = true
    var supportedSession = initHcrAgentSession(SupportProfile)
    check supportedSession.helloRefusal(supported) == ""
    check supportedSession.state == hssAgentHelloReceived

  test "a helloAck before the agent's hello is refused":
    var session = initHcrAgentSession(SupportProfile)
    expect ValueError:
      session.observeAgentProtocolMessage(
        hmdCoordinatorToAgent, coordinatorHelloAck())
    check session.state == hssNew

  test "a patch request between the hello and the helloAck is refused":
    var session = initHcrAgentSession(SupportProfile)
    session.observeAgentProtocolMessage(hmdAgentToCoordinator, agentHello())
    check session.state == hssAgentHelloReceived
    expect ValueError:
      session.observeAgentProtocolMessage(
        hmdCoordinatorToAgent, patchRequestMessage())
    check session.state == hssAgentHelloReceived
    check session.patchesRequested == 0

  test "a patch request for another support profile is refused":
    var session = negotiatedSession()
    var request = patchRequestMessage()
    request.patchRequest.supportProfile = HcrLinuxX86_64DirectSupportProfile
    expect ValueError:
      session.observeAgentProtocolMessage(hmdCoordinatorToAgent, request)
    check session.state == hssNegotiated
    check session.patchesRequested == 0

  test "a patch request that changes no function is refused":
    var session = negotiatedSession()
    var request = patchRequestMessage()
    request.patchRequest.changedFunctions = @[]
    expect ValueError:
      session.observeAgentProtocolMessage(hmdCoordinatorToAgent, request)
    check session.state == hssNegotiated

  test "a patchApplied that did not retain the old code is refused":
    # The direct profile's debugger/replay identity depends on the old code
    # staying mapped; an agent that dropped it has not applied this profile.
    var session = negotiatedSession()
    session.observeAgentProtocolMessage(
      hmdCoordinatorToAgent, patchRequestMessage())
    session.observeAgentProtocolMessage(hmdAgentToCoordinator,
      lifecycleMessage("patch-0001", "hcr/patchApplied"))
    var applied = patchAppliedMessage()
    applied.patchApplied.oldCodeRetained = false
    expect ValueError:
      session.observeAgentProtocolMessage(hmdAgentToCoordinator, applied)
    check session.state == hssPatchRequested

  test "a patchApplied before its hcr/patchApplied lifecycle event is refused":
    var session = negotiatedSession()
    session.observeAgentProtocolMessage(
      hmdCoordinatorToAgent, patchRequestMessage())
    session.observeAgentProtocolMessage(hmdAgentToCoordinator,
      lifecycleMessage("patch-0001", "hcr/patchApplying"))
    expect ValueError:
      session.observeAgentProtocolMessage(
        hmdAgentToCoordinator, patchAppliedMessage())
    check session.state == hssPatchRequested
    # The control: once the event arrives the same response is accepted.
    session.observeAgentProtocolMessage(hmdAgentToCoordinator,
      lifecycleMessage("patch-0001", "hcr/patchApplied"))
    session.observeAgentProtocolMessage(
      hmdAgentToCoordinator, patchAppliedMessage())
    check session.state == hssPatchFinished

  test "a patchFailed must name both its stage and its message":
    for (stage, text) in [("applyDirectPatchRequest", ""),
                          ("", "direct patch refused")]:
      var session = negotiatedSession()
      session.observeAgentProtocolMessage(
        hmdCoordinatorToAgent, patchRequestMessage())
      expect ValueError:
        session.observeAgentProtocolMessage(hmdAgentToCoordinator,
          patchFailedMessage("patch-0001", stage, text))
      check session.state == hssPatchRequested

  test "sourceChanged is refused before negotiation and while a patch is in flight":
    var fresh = initHcrAgentSession(SupportProfile)
    expect ValueError:
      fresh.observeAgentProtocolMessage(hmdCoordinatorToAgent,
        gdhSourceChanged("gdh4-r-0002", 2'u32, GdhV2))
    check fresh.state == hssNew

    var busy = negotiatedSession()
    busy.observeAgentProtocolMessage(
      hmdCoordinatorToAgent, patchRequestMessage())
    expect ValueError:
      busy.observeAgentProtocolMessage(hmdCoordinatorToAgent,
        gdhSourceChanged("gdh4-r-0002", 2'u32, GdhV2))
    check busy.state == hssPatchRequested
    check busy.activeReloadId == ""

  test "a source reload returns the session to the state it interrupted":
    var session = negotiatedSession()
    session.observeAgentProtocolMessage(
      hmdCoordinatorToAgent, patchRequestMessage())
    session.observeAgentProtocolMessage(hmdAgentToCoordinator,
      lifecycleMessage("patch-0001", "hcr/patchApplied"))
    session.observeAgentProtocolMessage(
      hmdAgentToCoordinator, patchAppliedMessage())
    check session.state == hssPatchFinished

    session.observeAgentProtocolMessage(hmdCoordinatorToAgent,
      gdhSourceChanged("gdh4-r-0002", 2'u32, GdhV2))
    session.observeAgentProtocolMessage(hmdAgentToCoordinator,
      gdhAppliedResult("gdh4-r-0002", 2'u32))
    check session.state == hssPatchFinished
    # …and the session still serves the next patch.
    var next = patchRequestMessage()
    next.patchRequest.patchId = "patch-0002"
    session.observeAgentProtocolMessage(hmdCoordinatorToAgent, next)
    check session.state == hssPatchRequested

  test "replay names a host with no support profile as such, not as a mismatch":
    try:
      verifyBundleSupportProfile(HcrLinuxX86_64DirectSupportProfile, "")
      check false
    except ValueError as err:
      check "advertises no direct-patch support profile" in err.msg
      check HcrLinuxX86_64DirectSupportProfile in err.msg

# ---------------------------------------------------------------------------
# Wire-codec fields and refusals that the round trips above do not reach.
# ---------------------------------------------------------------------------

proc helloMessage(hello: HcrHello): HcrAgentMessage =
  HcrAgentMessage(
    schemaId: HcrAgentProtocolSchemaId,
    transportScope: HcrAgentTransportScope,
    protocolVersion: HcrAgentProtocolVersion,
    messageId: "msg-hello",
    kind: hmkHello,
    hello: hello)

proc roundTrip(message: HcrAgentMessage): HcrAgentMessage =
  parseFramedAgentMessage(frameAgentMessage(message))

proc refusedAsProtocolError(wire: JsonNode): bool =
  ## Whether the codec refuses `wire` with a ValueError (and not by accepting
  ## it, nor by tripping over it with some other exception).
  try:
    discard parseAgentMessage(wire)
    false
  except ValueError:
    true

proc sourceChangedWire(): JsonNode =
  agentMessageJson(gdhSourceChanged("gdh4-r-0002", 2'u32, GdhV2))

proc sourceReloadResultWire(): JsonNode =
  agentMessageJson(gdhAppliedResult("gdh4-r-0002", 2'u32))

suite "HCR agent wire codec":
  test "patchingSupported and its reason survive the wire, and absence stays absence":
    let refused = roundTrip(helloMessage(HcrHello(
      supportProfile: SupportProfile, agentPid: 7,
      capabilities: @["hcr-agent-protocol"],
      patchingSupported: false, patchingSupportedReported: true,
      unsupportedReason: "host-text-replacement-refused: selinux execmem")))
    check refused.hello.patchingSupportedReported
    check not refused.hello.patchingSupported
    check refused.hello.unsupportedReason ==
      "host-text-replacement-refused: selinux execmem"

    let supported = roundTrip(helloMessage(HcrHello(
      supportProfile: SupportProfile, agentPid: 7,
      capabilities: @["hcr-agent-protocol"],
      patchingSupported: true, patchingSupportedReported: true)))
    check supported.hello.patchingSupportedReported
    check supported.hello.patchingSupported

    let silent = roundTrip(helloMessage(HcrHello(
      supportProfile: SupportProfile, agentPid: 7,
      capabilities: @["hcr-agent-protocol"])))
    check not silent.hello.patchingSupportedReported

  test "a patch request with no schemaId is framed and parsed by what it carries":
    var withRefs = samplePatchRequest()
    withRefs.schemaId = ""
    withRefs.targetSymbols = @["helper"]
    withRefs.targetSymbolRefs = @[HcrSymbolRef(symbolName: "helper",
      binding: HcrSymbolBindingGlobal)]
    check patchRequestJson(withRefs)["schemaId"].getStr() ==
      HcrPatchRequestSchemaId
    check parsePatchRequest(patchRequestJson(withRefs)).targetSymbolRefs ==
      withRefs.targetSymbolRefs

    var bare = samplePatchRequest()
    bare.schemaId = ""
    check patchRequestJson(bare)["schemaId"].getStr() ==
      HcrPatchRequestSchemaIdV1
    # A producer that predates the field sends none at all; it is a v1 request.
    var legacy = patchRequestJson(samplePatchRequest())
    legacy.delete("schemaId")
    check parsePatchRequest(legacy).schemaId == HcrPatchRequestSchemaIdV1

  test "changedFiles and changedTypes survive the wire":
    var request = samplePatchRequest()
    request.changedFiles = @["src/patchable.c", "src/layout.h"]
    request.changedTypes = @[HcrTypeLayoutChange(typeName: "Particle",
      oldSize: 24'u32, newSize: 32'u32)]
    let decoded = parsePatchRequest(parseJson($patchRequestJson(request)))
    check decoded.changedFiles == request.changedFiles
    check decoded.changedTypes == request.changedTypes

  test "every reported patchApplied field survives the wire":
    var applied = patchAppliedMessage()
    applied.patchApplied.textLeftWritable = true
    applied.patchApplied.textLeftWritableReported = true
    applied.patchApplied.registrationDegraded = true
    applied.patchApplied.registrationDegradedReported = true
    applied.patchApplied.registrationDiagnostic =
      "__register_frame refused the eh_frame"
    applied.patchApplied.windowsEvidence = HcrWindowsPatchEvidence(
      present: true, publicationTier: 2'u32, suspendedThreads: 3,
      capturedContexts: 3, quiescenceHeldAtStore: true,
      cacheFlushSucceeded: true, firstInstructionLength: 5'u32)
    let decoded = roundTrip(applied).patchApplied
    check decoded.textLeftWritableReported
    check decoded.textLeftWritable
    check decoded.registrationDegradedReported
    check decoded.registrationDegraded
    check decoded.registrationDiagnostic ==
      "__register_frame refused the eh_frame"
    check decoded.windowsEvidence == applied.patchApplied.windowsEvidence

    # Unreported stays unreported: "not measured" must not decode as "false".
    let plain = roundTrip(patchAppliedMessage()).patchApplied
    check not plain.textLeftWritableReported
    check not plain.registrationDegradedReported
    check not plain.windowsEvidence.present

  test "a payload whose byteCount disagrees with its bytes is refused":
    let request = patchRequestJson(samplePatchRequest())
    request["directPatchPayload"]["byteCount"] = newJInt(5)
    expect ValueError:
      discard parsePatchRequest(request)

  test "a payload spelled in uppercase hex decodes to the same bytes":
    let request = patchRequestJson(samplePatchRequest())
    request["directPatchPayload"]["bytesHex"] = newJString(
      request["directPatchPayload"]["bytesHex"].getStr().toUpperAscii())
    check parsePatchRequest(request).directPatchPayload.bytes ==
      @[byte 0x20, 0x00, 0x80, 0xd2]
    check bytesFromHex("0A0b") == @[byte 0x0a, 0x0b]

  test "an odd-length hex payload is a protocol error":
    expect ValueError:
      discard bytesFromHex("abc")

  test "a SymbolRef linkValue that is not 0x-prefixed hex is refused":
    var request = samplePatchRequest()
    request.schemaId = HcrPatchRequestSchemaId
    request.targetSymbols = @["helper"]
    request.targetSymbolRefs = @[HcrSymbolRef(symbolName: "helper",
      binding: HcrSymbolBindingGlobal, linkValue: 0x401136'u64)]
    let wire = patchRequestJson(request)
    check parsePatchRequest(wire).targetSymbolRefs[0].linkValue ==
      0x401136'u64
    wire["targetSymbolRefs"][0]["linkValue"] = newJString("401136")
    expect ValueError:
      discard parsePatchRequest(wire)
    wire["targetSymbolRefs"].elems[0] = newJString("helper")
    expect ValueError:
      discard parsePatchRequest(wire)

  test "a sourceChanged file is refused when it cannot be applied as sent":
    var noPath = sourceChangedWire()
    noPath["sourceChanged"]["changedFiles"][0]["sourcePath"] = newJString("")
    check refusedAsProtocolError(noPath)

    var numericContent = sourceChangedWire()
    numericContent["sourceChanged"]["changedFiles"][0]["content"] = newJInt(1)
    check refusedAsProtocolError(numericContent)

    var negativeGeneration = sourceChangedWire()
    negativeGeneration["sourceChanged"]["changedFiles"][0]["generation"] =
      newJInt(-1)
    check refusedAsProtocolError(negativeGeneration)

    var noReloadId = sourceChangedWire()
    noReloadId["sourceChanged"]["reloadId"] = newJString("")
    check refusedAsProtocolError(noReloadId)

  test "a path-encoded sourceChanged file carries no content bytes":
    var byPath = gdhSourceChanged("gdh4-r-0002", 2'u32, GdhV2)
    byPath.sourceChanged.changedFiles[0].contentEncoding = hscePath
    let decoded = roundTrip(byPath)
    check decoded.sourceChanged.changedFiles[0].contentEncoding == hscePath
    check decoded.sourceChanged.changedFiles[0].content.len == 0

    var smuggled = agentMessageJson(byPath)
    smuggled["sourceChanged"]["changedFiles"][0]["content"] =
      newJString("ZXh0ZW5kcw==")
    check refusedAsProtocolError(smuggled)

  test "a sourceReloadResult that cannot be attributed or believed is refused":
    var noReloadId = sourceReloadResultWire()
    noReloadId["sourceReloadResult"]["reloadId"] = newJString("")
    check refusedAsProtocolError(noReloadId)

    var noLines = sourceReloadResultWire()
    noLines["sourceReloadResult"]["appliedFiles"][0]["appliedLineCount"] =
      newJInt(0)
    check refusedAsProtocolError(noLines)

    # Refusal is per file and atomic, so "applied" with a refused file in it
    # is not a result anyone can act on.
    var mixed = gdhAppliedResult("gdh4-r-0002", 2'u32)
    mixed.sourceReloadResult.refusedFiles = @[HcrSourceReloadRefusedFile(
      sourcePath: "res://gdh4/other.gd", generation: 2'u32,
      reason: HcrReloadReasonParseError)]
    check refusedAsProtocolError(agentMessageJson(mixed))

  test "a message from another schema, transport or protocol version is refused":
    for (field, value) in [
        ("schemaId", newJString("reprobuild.hcr.agent-protocol.message.v0")),
        ("transportScope", newJString("dap")),
        ("protocolVersion", newJInt(3))]:
      var wire = agentMessageJson(patchRequestMessage())
      wire[field] = value
      checkpoint(field)
      check refusedAsProtocolError(wire)
    # The control: the unmodified message parses.
    check not refusedAsProtocolError(agentMessageJson(patchRequestMessage()))

  test "a frame whose Content-Length disagrees with its body is refused":
    let body = $agentMessageJson(patchRequestMessage())
    expect ValueError:
      discard parseFramedAgentMessage(
        "Content-Length: " & $(body.len - 1) & "\r\n\r\n" & body)
    check parseFramedAgentMessage(
      "Content-Length: " & $body.len & "\r\n\r\n" & body).kind ==
      hmkPatchRequest

  test "a field of the wrong JSON type is refused, not defaulted":
    var numericPatchId = agentMessageJson(patchRequestMessage())
    numericPatchId["patch"]["patchId"] = newJInt(1)
    check refusedAsProtocolError(numericPatchId)

    var textualPid = agentMessageJson(agentHello())
    textualPid["hello"]["agentPid"] = newJString("1234")
    check refusedAsProtocolError(textualPid)

    var numericCapability = agentMessageJson(agentHello())
    numericCapability["hello"]["capabilities"].add newJInt(1)
    check refusedAsProtocolError(numericCapability)

    var textualRetained = agentMessageJson(patchAppliedMessage())
    textualRetained["patchApplied"]["oldCodeRetained"] = newJString("true")
    check refusedAsProtocolError(textualRetained)

  test "the line-table digest is SHA-256 over the comma-joined line starts":
    # The C agent recomputes this value independently, so its exact input
    # is the contract: the decimal start offsets, comma-separated.
    check sourceLineTableDigest(bytesOfString("a\nb\nc\n")) ==
      "sha256:" & sha256Hex("0,2,4")
    check sourceLineTableDigest(bytesOfString("x")) ==
      "sha256:" & sha256Hex("0")
