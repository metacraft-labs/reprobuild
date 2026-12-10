## A consumer's published record never keys another project's provisioning
## receipt.
##
## Under tarball tool provisioning a tool is realized by a provisioning edge
## whose output is a receipt; the receipt's path is keyed by the provisioner,
## the package selector, the declared executable and the host -- not by the
## pin -- and it lives in the user-level tool store every project of the user
## shares. An edge that uses the tool declares the receipt as an input, and
## the engine puts the tool's directory on the edge's PATH from the tool
## identity the resolution produced. Resolution and consumption are two
## separate runs, so another project that pins the same package differently
## can rewrite the shared receipt between them.
##
## A cache record must identify what its output was built from. The
## consumer's record therefore has to key the receipt of the realization
## whose PATH the consumer ran with; it must never key bytes another project
## wrote to the shared receipt while the consumer ran with this project's
## tool. (Refusing such a run, or re-resolving it, also satisfies this.)
##
## What is asserted, through the real tool resolver (`toolBuildIdentity`
## under tarball provisioning), the real CLI projection of the tool identity
## (`mkToolIdentityResolver`), the real engine (`runBuild`) and the record the
## engine writes for the execution:
##
##   * project A resolves its pin, project B resolves another pin of the same
##     package into the same tool store, then A's consuming run executes:
##     the consumer ran with A's tool, and its record keys A's receipt, not
##     the bytes B left in the shared receipt;
##   * control: the same sequence without B keys A's receipt, so a red first
##     case cannot come from the fixture or from how the record is read.
##
## The interleaving is driven by the order of library calls -- the same two
## calls `repro build` makes (`toolBuildIdentity`, then `runBuild` with
## `mkToolIdentityResolver`) -- with B's resolution between them. Nothing
## depends on timing.
##
## No mocks: the tool archives are real local files (`file://`, `raw`
## archives, so no extractor is involved), realized into a real temporary
## tool store. The consumer is a real process -- this test binary, re-entered
## in its `fixture-consumer` mode -- that copies the tool it finds on its PATH
## into its output and writes a Make depfile naming its input, so its read
## set is reported rather than monitored. The record is the one the engine
## writes beside the execution (its dependency-evidence file), decoded with
## the production decoder.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[os, strutils, tempfiles, unittest]

import repro_build_engine
import repro_cli_support
import repro_core
import repro_depfile
import repro_interface_artifacts
import repro_hash
import repro_local_store
import repro_tool_profiles

const
  ToolName = "receiptpin"
  Selector = "receiptpin"

proc writeRawTool(dir, body: string): tuple[url, sha256: string] =
  createDir(dir)
  let path = dir / ToolName
  writeFile(path, body)
  (url: "file://" & path.replace('\\', '/'), sha256: fileSha256Hex(path))

proc pinnedUse(version, url, sha256: string): InterfaceToolUse =
  ## One package, one selector and one executable; only the pin differs
  ## between the two projects.
  result = InterfaceToolUse(rawConstraint: Selector,
    packageSelector: Selector, executableName: ToolName)
  result.tarballProvisioning = @[InterfaceTarballProvisioning(
    packageName: Selector, url: url, sha256: sha256,
    archiveType: "raw", executablePath: "bin/" & ToolName,
    packageId: Selector & "@" & version,
    lockIdentity: "tarball:" & Selector & "@" & version & ":" & sha256)]

proc identityFor(project: string; use: InterfaceToolUse; storeRoot: string):
    PathOnlyBuildIdentity =
  ## The project's tool resolution: realizes the tool through its
  ## provisioning edge in the shared tool store.
  let artifact = ProjectInterfaceArtifact(projectInterface: ProjectInterface(
    projectName: project, packageName: project, toolUses: @[use]))
  toolBuildIdentity(artifact, tpmTarball, storeRoot = storeRoot)

when isMainModule:
  let params = commandLineParams()
  if params.len == 4 and params[0] == "fixture-consumer":
    # <source> <output> <depfile>: the output records the bytes of the tool
    # this process finds first on its PATH, i.e. what it was built with.
    var tool = ""
    for dir in getEnv("PATH").split(PathSep):
      if dir.len > 0 and fileExists(dir / ToolName):
        tool = readFile(dir / ToolName)
        break
    createDir(params[2].parentDir)
    writeFile(params[2], readFile(params[1]) & "tool: " & tool)
    proc escaped(path: string): string =
      for ch in path:
        case ch
        of ' ': result.add("\\ ")
        of '\\': result.add("\\\\")
        of ':': result.add("\\:")
        else: result.add(ch)
    writeFile(params[3], escaped(params[2]) & ": " & escaped(params[1]) &
      "\n")
    quit 0

proc depfilePolicy(depfile: string): DependencyGatheringPolicy =
  DependencyGatheringPolicy(
    kind: dgRecognizedFormat,
    completeness: decComplete,
    recognizedReports: @[
      RecognizedDependencyReportSpec(
        formatName: DependencyFormatName(MakeDepfileFormatName),
        outputs: @[ExpectedDependencyFile(logicalName: "deps",
          path: depfile, required: true)],
        completeness: decComplete)])

proc resultFor(run: BuildRunResult; id: string): ActionResult =
  for item in run.results:
    if item.id == id:
      return item
  raise newException(KeyError, "no result for " & id)

proc contentHash(scratch, name, text: string): LocalInvalidationHash =
  ## The local hash the record frame carries for a plain file holding
  ## ``text`` (content-keyed: a non-executable regular file's local hash is
  ## its content digest).
  let path = scratch / name
  createDir(scratch)
  writeFile(path, text)
  let observed = observeFile(path, ffpHybrid)
  doAssert observed.hasLocalHash, "no local hash for " & path
  observed.localHash

suite "a consumer's record never keys another project's receipt":
  putEnv("REPRO_CACHE_DISABLE", "1")
  let tempRoot = createTempDir("repro-receipt-across-projects-", "")
  # The user-level tool store both projects share.
  let storeRoot = tempRoot / "tool-store"
  let projectA = tempRoot / "project-a"
  let source = projectA / "input.txt"
  createDir(projectA)
  writeFile(source, "project A input\n")
  let pinA = writeRawTool(tempRoot / "pin-a", "#!/bin/sh\necho tool-A\n")
  let pinB = writeRawTool(tempRoot / "pin-b", "#!/bin/sh\necho tool-B\n")
  let useA = pinnedUse("1.0", pinA.url, pinA.sha256)
  let useB = pinnedUse("2.0", pinB.url, pinB.sha256)
  let receipt = tarballProvisioningEdges(useA, storeRoot).rootReceipt

  proc consumerGraph(id: string): BuildGraph =
    let output = projectA / "out" / (id & ".txt")
    let depfile = projectA / "out" / (id & ".d")
    var consumer = action(id,
      [getAppFilename(), "fixture-consumer", source, output, depfile],
      governingLockIdentity = lockIdentityOutsideSolvedGraph(),
      cwd = projectA, inputs = [source], outputs = [output],
      cacheable = true, dependencyPolicy = depfilePolicy(depfile))
    consumer.toolIdentityRefs = @[ToolName]
    # Content-keyed inputs, so the record carries each input's digest.
    consumer.actionCachePolicy = ffpHybrid
    graph(@[consumer])

  proc consume(id: string; identity: PathOnlyBuildIdentity;
               cacheRoot: string): BuildRunResult =
    ## Project A's consuming run, with A's resolved tool identity.
    var config = defaultBuildEngineConfig(cacheRoot,
      cacheRoot / "action-cache")
    config.bypassRunQuota = true
    config.maxParallelism = 1
    config.suppressTrace = true
    config.toolIdentityResolver = mkToolIdentityResolver(identity)
    runBuild(consumerGraph(id), config)

  proc recordedReceipt(cacheRoot, id: string): FileFingerprint =
    ## The receipt's entry in the record the engine wrote for ``id``.
    let evidence = dependencyEvidencePath(cacheRoot, id)
    doAssert fileExists(evidence), "no record written at " & evidence
    let raw = readFile(evidence)
    let record = decodeActionResultRecord(raw.toOpenArrayByte(0, raw.high))
    for input in record.inputs:
      if input.path == receipt:
        return input
    raise newException(KeyError, "the record names no input " & receipt)

  test "B re-pins between A's resolution and A's consuming run":
    let identityA = identityFor("project-a", useA, storeRoot)
    check identityA.profiles.len == 1
    check identityA.profiles[0].provisioningReceipt == receipt
    let receiptA = readFile(receipt)
    # Project B, another pin of the same package, resolves into the same
    # user-level tool store: same receipt path, other bytes.
    let identityB = identityFor("project-b", useB, storeRoot)
    check identityB.profiles[0].provisioningReceipt == receipt
    let receiptB = readFile(receipt)
    check receiptA != receiptB

    let cacheRoot = tempRoot / "cache-repinned"
    let run = consume("consumer", identityA, cacheRoot)
    let item = run.resultFor("consumer")
    check item.status == asSucceeded
    check receipt in item.evidence.declaredInputs
    # The consumer ran with A's tool on its PATH.
    let output = readFile(projectA / "out" / "consumer.txt")
    checkpoint "consumer output: " & output
    check "tool-A" in output

    let keyed = recordedReceipt(cacheRoot, "consumer")
    check keyed.hasLocalHash
    let hashA = contentHash(tempRoot / "copies", "receipt-a", receiptA)
    let hashB = contentHash(tempRoot / "copies", "receipt-b", receiptB)
    checkpoint "the record keys " & (if keyed.localHash == hashB:
      "project B's receipt" elif keyed.localHash == hashA:
      "project A's receipt" else: "neither receipt")
    check keyed.localHash != hashB
    check keyed.localHash == hashA

  test "control: without B the record keys A's receipt":
    let identityA = identityFor("project-a", useA, storeRoot)
    let receiptA = readFile(receipt)
    let cacheRoot = tempRoot / "cache-control"
    let run = consume("control", identityA, cacheRoot)
    check run.resultFor("control").status == asSucceeded
    check "tool-A" in readFile(projectA / "out" / "control.txt")
    let keyed = recordedReceipt(cacheRoot, "control")
    check keyed.hasLocalHash
    check keyed.localHash ==
      contentHash(tempRoot / "copies", "receipt-a", receiptA)

  removeDir(tempRoot)
