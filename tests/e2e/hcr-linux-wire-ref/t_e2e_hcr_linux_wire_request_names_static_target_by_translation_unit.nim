## Gate `e2e_hcr_linux_wire_request_names_static_target_by_translation_unit`.
##
## The property: a patch to one of two same-named `static` functions in a live
## Linux process reaches exactly the definition it was compiled from, because
## the coordinator's wire request names the target by HCR-Overview §4.3's
## `SymbolRef` (binding + governing `STT_FILE`, Linux-ELF-Provider §7.4) and the
## agent runs a QUALIFIED lookup whose miss is final.
##
## The defect it guards against: the request carried `targetSymbols` only, so the agent's bare-name lookup
## refused this patch with `elf-symbol-ambiguous` although its resolver could
## select the definition, and a qualified miss would have been retried by
## `changedFunctions[0]`.
##
## Arms, each in its own target process:
##   1. the production path (`elfTargetSymbolRef` reading the recompiled
##      object, `directPatchRequest` building a v2 request): alpha's helper
##      goes 11 -> 77, beta's stays 22, the decoy stays 33;
##   2. the same patch as a v1 bare-name request: refused
##      `elf-symbol-ambiguous`, nothing changes (the pre-fix behaviour, kept
##      as the refusal a bare name must still get);
##   3. a v2 local `SymbolRef` with no translation unit: refused
##      `target-ref-unqualified-local`, never resolved by name;
##   4. a v2 `SymbolRef` naming a translation unit that defines no helper,
##      with `changedFunctions` naming the real global decoy: refused, and the
##      decoy is NOT patched (no bare-name retry);
##   5. a translation unit that is a suffix of the real one but not on a path
##      boundary (`ref_alpha.c` vs `hcr_wire_ref_alpha.c`): refused, not matched.
##
## And without a process: a coordinator refuses to send a v2 request to an
## agent that did not advertise `patch-target-symbol-refs`.
##
## `allowed_mocks: none`. Real gcc with the real patchable profile, the
## production C agent linked into a real process, the real Unix-socket wire
## driven by the production `HcrCoordinatorClient`, and patch bytes and the
## `SymbolRef` read from a real recompiled relocatable object.

import std/[json, options, os, osproc, streams, strtabs, strutils, unittest]
import repro_test_support/reasoned_skip
when defined(posix):
  from repro_test_support/process_fixtures import shortSocketDirAtProcessExit

when defined(linux) and defined(amd64):
  import repro_hcr_agent
  import repro_hcr_linkgraph
  import repro_project_dsl
  from repro_core/process_streams import drainStream

  let PatchableCompileFlags = patchableCompileFlags(ReproHcr())
  let PatchableLinkFlags = patchableLinkFlags(ReproHcr())

  const
    SupportProfile = HcrLinuxX86_64DirectSupportProfile
    Helper = "hcr_wire_ref_helper"
    Decoy = "hcr_wire_ref_decoy"

  proc q(value: string): string = quoteShell(value)

  proc shellCommand(args: openArray[string]): string =
    for index, arg in args:
      if index > 0:
        result.add(" ")
      result.add(q(arg))

  proc runSuccess(command: string; cwd: string): string =
    let res = execCmdEx(command, workingDir = cwd)
    if res.exitCode != 0:
      checkpoint("command failed (exit " & $res.exitCode & "): " & command)
      checkpoint(res.output)
    require res.exitCode == 0
    res.output

  type ArmResult = object
    delivery: HcrCoordinatorDelivery
    values: JsonNode

  proc runArm(targetBin, repoRoot, name: string;
              request: HcrPatchRequest): ArmResult =
    let socketPath = shortSocketDirAtProcessExit("hcr-") / ("wr-" & name & ".sock")
    removeFile(socketPath)
    var listener = listenHcrAgentUnixSocket(socketPath)
    defer: listener.close()
    var env = newStringTable()
    for key, value in envPairs():
      env[key] = value
    env[ReproHcrAgentSocketEnv] = socketPath
    let process = startProcess(targetBin, workingDir = repoRoot,
      env = env, options = {poStdErrToStdOut})
    var connection = acceptHcrAgentConnection(listener)
    var client = initHcrCoordinatorClient(SupportProfile)
    result.delivery = client.deliverPatchRequest(connection, request)
    connection.close()
    let output = drainStream(process.outputStream)
    let exitCode = process.waitForExit()
    process.close()
    if exitCode != 0:
      checkpoint(name & ": target output: " & output)
    require exitCode == 0
    var line = ""
    for candidate in output.splitLines():
      if candidate.startsWith("{\"alphaBefore\""):
        line = candidate
    if line.len == 0:
      checkpoint(name & ": target output: " & output)
    require line.len > 0
    result.values = parseJson(line)
    check result.values["startRc"].getInt() == 0
    check result.values["alphaBefore"].getInt() == 11
    check result.values["betaBefore"].getInt() == 22
    check result.values["decoyBefore"].getInt() == 33

  proc refusalOf(arm: ArmResult): string =
    if arm.delivery.patchApplied.isSome:
      return ""
    require arm.delivery.patchFailed.isSome
    arm.delivery.patchFailed.get().message

  proc checkUnchanged(arm: ArmResult) =
    check arm.values["alphaAfter"].getInt() == 11
    check arm.values["betaAfter"].getInt() == 22
    check arm.values["decoyAfter"].getInt() == 33

  suite "e2e_hcr_linux_wire_request_names_static_target_by_translation_unit":
    test "a static target is patched in its own translation unit, by SymbolRef":
      require findExe("gcc").len > 0
      let repoRoot = getCurrentDir()
      let caseDir = repoRoot / "tests" / "e2e" / "hcr-linux-wire-ref"
      let workDir = repoRoot / "build" / "hcr-linux-wire-ref"
      let srcDir = workDir / "src"
      let binDir = repoRoot / "build" / "test-bin"
      removeDir(workDir)
      createDir(srcDir)
      createDir(binDir)
      let alphaSrc = srcDir / "hcr_wire_ref_alpha.c"
      let betaSrc = srcDir / "hcr_wire_ref_beta.c"
      copyFile(caseDir / "hcr_wire_ref_alpha.c", alphaSrc)
      copyFile(caseDir / "hcr_wire_ref_beta.c", betaSrc)

      # 1. The target: both translation units, patchable profile, real agent.
      let targetBin = binDir / "hcr_wire_ref_target"
      discard runSuccess(shellCommand(
        @["gcc", "-O2", "-g"] & PatchableCompileFlags &
        @["-fcf-protection=full",
        "-I", repoRoot / "libs" / "repro_hcr_agent" / "c",
        "-o", targetBin, caseDir / "hcr_wire_ref_main.c", alphaSrc, betaSrc,
        repoRoot / "libs" / "repro_hcr_agent" / "c" / "repro_hcr_agent.c"] &
        PatchableLinkFlags & @["-lpthread"]), repoRoot)
      # Two local definitions of the name really are in the image.
      let nmOut = runSuccess(shellCommand(["nm", targetBin]), repoRoot)
      var localHelpers = 0
      for line in nmOut.splitLines():
        if line.endsWith(" t " & Helper):
          inc localHelpers
      check localHelpers == 2

      # 2. The edit: alpha's helper now returns 77, recompiled from the same
      #    path, so the patch object's STT_FILE is the target's own.
      writeFile(alphaSrc, readFile(alphaSrc).replace("return 11;", "return 77;"))
      let patchObj = workDir / "hcr_wire_ref_alpha.o"
      discard runSuccess(shellCommand([
        "gcc", "-c", "-O2", "-fcf-protection=full", "-ffunction-sections",
        alphaSrc, "-o", patchObj]), repoRoot)
      let graph = parseElfX86_64Object(patchObj)
      let patchBytes = graph.functionBytes(graph.findSymbol(Helper))
      check patchBytes.len > 0

      # The production derivation of the target's SymbolRef.
      let targetRef = elfTargetSymbolRef(patchObj, Helper)
      check targetRef.symbolName == Helper
      check targetRef.binding == HcrSymbolBindingLocal
      check targetRef.translationUnit.endsWith("hcr_wire_ref_alpha.c")

      proc v1Request(id: string; changed = Helper): HcrPatchRequest =
        directPatchRequest(
          patchId = id, supportProfile = SupportProfile,
          changedFunctions = [changed], targetSymbols = [Helper],
          directPatchBytes = patchBytes, debugObjectBytes = [],
          unwindMetadataBytes = [], sourceGenerationMap = [])

      # --- arm 1: the production v2 request -------------------------------
      let request = directPatchRequest(
        patchId = "wire-ref-1", supportProfile = SupportProfile,
        changedFunctions = [Helper], targetSymbols = [Helper],
        directPatchBytes = patchBytes, debugObjectBytes = [],
        unwindMetadataBytes = [], sourceGenerationMap = [],
        targetSymbolRefs = [targetRef])
      check request.schemaId == HcrPatchRequestSchemaId
      let wire = patchRequestJson(request)
      check wire["schemaId"].getStr() == HcrPatchRequestSchemaId
      check wire["targetSymbolRefs"][0]["translationUnit"].getStr() ==
        targetRef.translationUnit
      # A coordinator never sends v2 to an agent that has not advertised it:
      # an older agent would ignore the refs and resolve the bare name.
      var unnegotiated = initHcrCoordinatorClient(SupportProfile)
      expect ValueError:
        discard unnegotiated.coordinatorPatchRequestMessage(request)
      let arm1 = runArm(targetBin, repoRoot, "v2", request)
      check arm1.delivery.session.agentCapabilities.contains(
        HcrPatchTargetSymbolRefsCapability)
      if arm1.delivery.patchFailed.isSome:
        checkpoint("v2 request refused: " &
          arm1.delivery.patchFailed.get().message)
      check arm1.delivery.patchApplied.isSome
      check arm1.values["alphaAfter"].getInt() == 77
      check arm1.values["betaAfter"].getInt() == 22
      check arm1.values["decoyAfter"].getInt() == 33

      # --- arm 2: the same patch named by bare name -------------------------
      let arm2 = runArm(targetBin, repoRoot, "v1", v1Request("wire-ref-2"))
      check arm2.refusalOf().contains("elf-symbol-ambiguous")
      checkUnchanged(arm2)

      # --- arm 3: a local SymbolRef without its translation unit ------------
      var unqualified = v1Request("wire-ref-3")
      unqualified.schemaId = HcrPatchRequestSchemaId
      unqualified.targetSymbolRefs = @[HcrSymbolRef(symbolName: Helper,
        binding: HcrSymbolBindingLocal)]
      expect ValueError:
        unqualified.validateTargetSymbolRefs()
      let arm3 = runArm(targetBin, repoRoot, "unq", unqualified)
      check arm3.refusalOf().contains("target-ref-unqualified-local")
      checkUnchanged(arm3)

      # --- arm 4: a qualified miss is final ---------------------------------
      let miss = directPatchRequest(
        patchId = "wire-ref-4", supportProfile = SupportProfile,
        changedFunctions = [Decoy], targetSymbols = [Helper],
        directPatchBytes = patchBytes, debugObjectBytes = [],
        unwindMetadataBytes = [], sourceGenerationMap = [],
        targetSymbolRefs = [HcrSymbolRef(symbolName: Helper,
          binding: HcrSymbolBindingLocal,
          translationUnit: "hcr_wire_ref_gamma.c")])
      let arm4 = runArm(targetBin, repoRoot, "miss", miss)
      check arm4.refusalOf().contains("elf-symbol-not-found")
      checkUnchanged(arm4)

      # --- arm 5: a suffix that is not a path component ---------------------
      let partial = directPatchRequest(
        patchId = "wire-ref-5", supportProfile = SupportProfile,
        changedFunctions = [Helper], targetSymbols = [Helper],
        directPatchBytes = patchBytes, debugObjectBytes = [],
        unwindMetadataBytes = [], sourceGenerationMap = [],
        targetSymbolRefs = [HcrSymbolRef(symbolName: Helper,
          binding: HcrSymbolBindingLocal, translationUnit: "ref_alpha.c")])
      let arm5 = runArm(targetBin, repoRoot, "part", partial)
      check arm5.refusalOf().contains("elf-symbol-not-found")
      checkUnchanged(arm5)

else:
  suite "e2e_hcr_linux_wire_request_names_static_target_by_translation_unit":
    test "the wire-request SymbolRef gate is linux-x86_64-only":
      skip("the gate drives the Linux x86_64 ELF provider; this host is not linux-amd64")
