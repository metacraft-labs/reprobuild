## A consumer's published record never keys another project's provisioning
## receipt.
##
## Under tarball tool provisioning a tool is realized by a provisioning edge
## whose output is a receipt, and an edge that uses the tool declares that
## receipt as an input. The engine puts the tool's directory on the edge's
## PATH from the tool identity the resolution produced. Resolution and
## consumption are two separate runs, and the tool store is shared by every
## project of the user, so another project that pins the same package
## differently can provision into that store between the two runs.
##
## The property: whatever the consumer's record keys must describe the tool
## the consumer actually ran with. Concretely, the receipt bytes the record
## carries a digest of must name the same pin (archive digest) as the tool
## the consumer found on its PATH. A run that is refused instead -- it fails
## and writes no record and no cache entry -- also satisfies the property.
## The test does not prescribe how: separate receipts per pin or per project,
## a refusal or re-resolution when the receipt moved, or a PATH built from
## the receipt the consumer hashes all pass it.
##
## What is driven, through the real tool resolver (`toolBuildIdentity` under
## tarball provisioning), the real CLI projection of the tool identity
## (`mkToolIdentityResolver`), the real engine (`runBuild`) and the record
## the engine writes for the execution:
##
##   * project A resolves its pin, project B resolves another pin of the same
##     package into the same tool store, then A's consuming run executes;
##     the pin its record keys must equal the pin it ran with;
##   * control: the same with no project B, in a tool store of its own; the
##     record keys A's receipt, which names A's pin, so a red first case
##     cannot come from the fixture or from how the record is read.
##
## The interleaving is driven by the order of library calls -- the same two
## calls `repro build` makes (`toolBuildIdentity`, then `runBuild` with
## `mkToolIdentityResolver`) -- with B's resolution between them. Nothing
## depends on timing.
##
## No mocks: the tool archives are real local files (`file://`, `raw`
## archives, so no extractor is involved), realized into real temporary tool
## stores. The consumer is a real process -- this test binary, re-entered in
## its `fixture-consumer` mode -- that copies the tool it finds on its PATH
## into its output and writes a Make depfile naming its input, so its read
## set is reported rather than monitored. The record is the one the engine
## writes beside the execution (its dependency-evidence file), decoded with
## the production decoder.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[json, options, os, strutils, tempfiles, unittest]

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
  ## provisioning edge in the given tool store.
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

proc cleanup(root: string) =
  ## Remove a tree that may hold read-only sealed prefixes.
  if not dirExists(root):
    return
  for p in walkDirRec(root, yieldFilter = {pcFile, pcDir}):
    try: setFilePermissions(p, {fpUserRead, fpUserWrite, fpUserExec})
    except OSError: discard
  removeDir(root)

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

proc resultFor(run: BuildRunResult; id: string): Option[ActionResult] =
  for item in run.results:
    if item.id == id:
      return some(item)
  none(ActionResult)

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

proc recordFiles(root: string): seq[string] =
  ## Every action record under ``root``: the engine's dependency-evidence
  ## files and the action cache's published records.
  if not dirExists(root):
    return
  for path in walkDirRec(root):
    if path.endsWith(".rbar") or path.endsWith(".rec"):
      result.add(path)

suite "a consumer's record never keys another project's receipt":
  putEnv("REPRO_CACHE_DISABLE", "1")
  let tempRoot = createTempDir("repro-receipt-across-projects-", "")
  let projectA = tempRoot / "project-a"
  let source = projectA / "input.txt"
  createDir(projectA)
  writeFile(source, "project A input\n")
  let pinA = writeRawTool(tempRoot / "pin-a", "#!/bin/sh\necho tool-A\n")
  let pinB = writeRawTool(tempRoot / "pin-b", "#!/bin/sh\necho tool-B\n")
  let useA = pinnedUse("1.0", pinA.url, pinA.sha256)
  let useB = pinnedUse("2.0", pinB.url, pinB.sha256)

  proc pinName(digest: string): string =
    if digest == pinA.sha256: "tool-A"
    elif digest == pinB.sha256: "tool-B"
    else: "unknown pin " & digest

  proc ranWith(output: string): string =
    if "echo tool-A" in output: "tool-A"
    elif "echo tool-B" in output: "tool-B"
    else: "no tool on PATH"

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
               cacheRoot: string): tuple[ok: bool; why: string] =
    ## Project A's consuming run, with A's resolved tool identity. ``ok`` is
    ## false when the engine refused or failed the consumer.
    var config = defaultBuildEngineConfig(cacheRoot,
      cacheRoot / "action-cache")
    config.bypassRunQuota = true
    config.maxParallelism = 1
    config.suppressTrace = true
    config.toolIdentityResolver = mkToolIdentityResolver(identity)
    try:
      let item = runBuild(consumerGraph(id), config).resultFor(id)
      if item.isNone:
        return (false, "no result for " & id)
      if item.get().status != asSucceeded:
        return (false, "status " & $item.get().status)
      (true, "")
    except CatchableError as error:
      (false, error.msg)

  proc keyedReceiptPin(cacheRoot, id, receiptPath: string;
                       snapshots: openArray[string]): string =
    ## The pin named by the receipt bytes whose digest the record for ``id``
    ## carries: the bytes at ``receiptPath`` now, if they are the ones,
    ## else whichever snapshot is.
    let evidence = dependencyEvidencePath(cacheRoot, id)
    if not fileExists(evidence):
      return "no record at " & evidence
    let raw = readFile(evidence)
    let record = decodeActionResultRecord(raw.toOpenArrayByte(0, raw.high))
    var found = false
    var keyed: FileFingerprint
    for input in record.inputs:
      if input.path == receiptPath:
        keyed = input
        found = true
    if not found:
      return "the record keys no receipt at " & receiptPath
    if not keyed.hasLocalHash:
      return "the record keys the receipt without a content digest"
    var candidates: seq[string] = @[]
    if fileExists(receiptPath):
      candidates.add(readFile(receiptPath))
    for snapshot in snapshots:
      candidates.add(snapshot)
    for i, text in candidates:
      if contentHash(tempRoot / "copies", id & "-" & $i, text) ==
          keyed.localHash:
        return pinName(parseJson(text){"digestValue"}.getStr())
    "receipt bytes matching none of the known receipts"

  test "B provisions another pin between A's resolution and A's consumer":
    let storeRoot = tempRoot / "tool-store"
    let identityA = identityFor("project-a", useA, storeRoot)
    check identityA.profiles.len == 1
    let receiptA = identityA.profiles[0].provisioningReceipt
    check receiptA.len > 0
    let snapshotA = readFile(receiptA)
    # Project B, another pin of the same package, resolves into the same
    # user-level tool store.
    let identityB = identityFor("project-b", useB, storeRoot)
    let receiptB = identityB.profiles[0].provisioningReceipt
    let snapshotB = readFile(receiptB)
    checkpoint "A's receipt " & receiptA & "; B's receipt " & receiptB &
      (if receiptA == receiptB: " (one shared path)" else: " (separate)")
    checkpoint "B's provisioning " & (if readFile(receiptA) == snapshotA:
      "left A's receipt as it was" else: "rewrote A's receipt")

    let cacheRoot = tempRoot / "cache-repinned"
    let outcome = consume("consumer", identityA, cacheRoot)
    if not outcome.ok:
      # A refusal satisfies the property, provided it published nothing.
      checkpoint "the consumer was refused: " & outcome.why
      check recordFiles(cacheRoot).len == 0
    else:
      let ran = ranWith(readFile(projectA / "out" / "consumer.txt"))
      let keyed = keyedReceiptPin(cacheRoot, "consumer", receiptA,
        [snapshotA, snapshotB])
      checkpoint "the consumer ran with " & ran & "; its record keys " &
        "the receipt of " & keyed
      check ran in ["tool-A", "tool-B"]
      check keyed == ran

  test "control: with no other project the record keys A's pin":
    let storeRoot = tempRoot / "tool-store-control"
    let identityA = identityFor("project-a", useA, storeRoot)
    let receiptA = identityA.profiles[0].provisioningReceipt
    check parseJson(readFile(receiptA)){"digestValue"}.getStr() == pinA.sha256
    let cacheRoot = tempRoot / "cache-control"
    let outcome = consume("control", identityA, cacheRoot)
    checkpoint "control outcome: " & (if outcome.ok: "ran" else: outcome.why)
    check outcome.ok
    let ran = ranWith(readFile(projectA / "out" / "control.txt"))
    check ran == "tool-A"
    check keyedReceiptPin(cacheRoot, "control", receiptA, []) == "tool-A"

  cleanup(tempRoot)
