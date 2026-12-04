import std/[json, options]

import repro_hcr_agent/debug_unwind
import repro_hcr_agent/protocol
import repro_hcr_linker
import repro_hcr_linkgraph

type
  ResolveTargetSymbolProc* = proc(ctx: pointer; symbolName: string): uint64
  ResolveTargetSymbolRefProc* =
    proc(ctx: pointer; target: HcrSymbolRef): uint64
    ## HCR-Overview §4.3: resolve a qualified target. A miss returns 0 and is
    ## final; the runtime never retries it by bare name.

  HcrAgentRuntimeOps* = object
    ctx*: pointer
    targetEnv*: TargetEnvironmentOps
    resolveTargetSymbol*: ResolveTargetSymbolProc
    resolveTargetSymbolRef*: ResolveTargetSymbolRefProc
      ## Optional. Without it the runtime can still resolve a global or weak
      ## `SymbolRef` by name (its identity IS its name), but it refuses a local
      ## one rather than drop the translation unit.

  HcrAgentApplyResult* = object
    patchApplied*: HcrPatchApplied
    transactionEvidence*: PatchTransactionEvidence
    jitRegistration*: Option[JitRegistrationEvidence]
    unwindRegistration*: Option[UnwindRegistrationEvidence]

const DefaultRegisterDebugUnwind = defined(macosx) and defined(arm64)

proc bytesOf(text: string): seq[byte] =
  result = newSeq[byte](text.len)
  for i, ch in text:
    result[i] = byte(ord(ch))

proc digestSourceGenerationMap*(entries: openArray[HcrSourceGenerationEntry]):
    string =
  var serialized = newJArray()
  for entry in entries:
    serialized.add %*{
      "sourcePath": entry.sourcePath,
      "generation": entry.generation,
      "snapshotDigest": entry.snapshotDigest,
      "lineTableDigest": entry.lineTableDigest
    }
  byteDigest(bytesOf($serialized))

proc requirePayloadDigest(name: string; payload: HcrProtocolPayload) =
  if payload.bytes.len == 0:
    raise newException(ValueError, name & " payload is empty")
  let actual = byteDigest(payload.bytes)
  if payload.digest != actual:
    raise newException(ValueError,
      name & " payload digest mismatch: expected " & payload.digest &
        ", got " & actual)

proc requireRuntime(runtime: HcrAgentRuntimeOps) =
  if runtime.resolveTargetSymbol.isNil:
    raise newException(ValueError, "HCR agent runtime has no symbol resolver")
  if runtime.targetEnv.readTargetBytes.isNil or
      runtime.targetEnv.allocatePatchMemory.isNil or
      runtime.targetEnv.writePatchBytes.isNil or
      runtime.targetEnv.setExecutableProtection.isNil or
      runtime.targetEnv.flushInstructionCache.isNil or
      runtime.targetEnv.installTrampoline.isNil or
      runtime.targetEnv.publishSymbolGeneration.isNil or
      runtime.targetEnv.retainOldPatchRegion.isNil:
    raise newException(ValueError, "HCR agent runtime has incomplete target ops")

proc applyDirectPatchRequest*(runtime: HcrAgentRuntimeOps;
                              request: HcrPatchRequest;
                              nopSledBytes = 16'u32;
                              registerDebugUnwind = DefaultRegisterDebugUnwind):
                              HcrAgentApplyResult =
  runtime.requireRuntime()
  if request.schemaId.len > 0 and request.schemaId != HcrPatchRequestSchemaId and
      request.schemaId != HcrPatchRequestSchemaIdV1:
    raise newException(ValueError,
      "unsupported HCR patch request schema: " & request.schemaId)
  request.validateTargetSymbolRefs()
  if request.mode != hpmDirect:
    raise newException(ValueError, "only direct HCR patch requests are accepted")
  if request.patchId.len == 0:
    raise newException(ValueError, "HCR patch request has empty patch id")
  if request.supportProfile.len == 0:
    raise newException(ValueError, "HCR patch request has empty support profile")
  if request.changedFunctions.len != 1:
    raise newException(ValueError,
      "direct HCR runtime currently requires exactly one changed function")
  requirePayloadDigest("directPatchPayload", request.directPatchPayload)
  requirePayloadDigest("debugObjectPayload", request.debugObjectPayload)
  requirePayloadDigest("unwindMetadataPayload", request.unwindMetadataPayload)
  if request.sourceGenerationMap.len == 0:
    raise newException(ValueError, "HCR patch request has no source generations")

  let functionName = request.changedFunctions[0]
  let targetSymbol =
    if request.targetSymbols.len > 0:
      request.targetSymbols[0]
    else:
      functionName
  let targetEntryAddress =
    if request.targetSymbolRefs.len > 0:
      # v2: the target is the qualified `SymbolRef`. A miss is final -- there is
      # no retry by `functionName` or by bare name (HCR-Overview §4.3).
      let target = request.targetSymbolRefs[0]
      if not runtime.resolveTargetSymbolRef.isNil:
        runtime.resolveTargetSymbolRef(runtime.ctx, target)
      elif target.binding == HcrSymbolBindingLocal or target.image.len > 0 or
          target.linkValue != 0:
        raise newException(ValueError,
          "target-ref-unresolvable: this agent runtime has no qualified " &
            "resolver, and resolving local/qualified target '" &
            target.symbolName & "' by bare name could select the wrong " &
            "definition")
      else:
        runtime.resolveTargetSymbol(runtime.ctx, target.symbolName)
    else:
      runtime.resolveTargetSymbol(runtime.ctx, targetSymbol)
  if targetEntryAddress == 0:
    raise newException(ValueError, "target symbol resolved to address 0: " &
      targetSymbol)

  let plan = directPatchPlanFromBytes(functionName,
    request.directPatchPayload.bytes,
    supportProfile = request.supportProfile,
    snapshotId = request.patchId)
  let tx = patchTransactionFromPlan(plan, functionName,
    targetEntryAddress, nopSledBytes)
  result.transactionEvidence = applyPatchTransaction(runtime.targetEnv, tx)

  if registerDebugUnwind:
    result.jitRegistration =
      some(registerJitDebugObject(request.debugObjectPayload.bytes,
        result.transactionEvidence.patchAddress, functionName))
    result.unwindRegistration =
      some(registerDynamicEhFrame(request.unwindMetadataPayload.bytes,
        result.transactionEvidence.patchAddress,
        result.transactionEvidence.patchSize))
    result.transactionEvidence.debuggerUnwindRegistered =
      result.jitRegistration.get().success and result.unwindRegistration.get().called

  result.patchApplied = HcrPatchApplied(
    patchId: request.patchId,
    changedFunctions: request.changedFunctions,
    symbolGeneration: result.transactionEvidence.symbolGeneration,
    debugObjectDigest: request.debugObjectPayload.digest,
    unwindMetadataDigest: request.unwindMetadataPayload.digest,
    sourceGenerationMapDigest:
      digestSourceGenerationMap(request.sourceGenerationMap),
    oldCodeRetained: result.transactionEvidence.retainedRegionAddresses.len > 0,
    sharedLibraryPositivePath:
      result.transactionEvidence.sharedLibraryPositivePath)
