## A Nix-realized tool is realized by a provisioning edge, and an edge that
## uses it declares that edge's receipt as an input.
##
## Dependency-Provisioning-In-Build-Graph.md section 2 (every package
## materialization is a `bakForeignProvision` edge routed by its provisioner)
## and section 3, step 5 (an edge that uses a provisioned tool declares a
## dependency on the provisioning action's output). reprobuild-pm issue
## 2026-10-07 "from-source and out-of-dev-env Nix realizations are not
## provisioning edges": `resolveNixTool` realized a `nixPackage` inline,
## through the `reprobuild-nix-daemon` helper, and set no
## `provisioningReceipt`, so `withProvisioningReceiptInputs` found nothing to
## add for the tool's consumers and a re-realization to a different store
## path reached them only through the tool identity.
##
## What is asserted, through the real tool resolver (`toolBuildIdentity`
## with `tpmNix`), the real CLI projection of the tool identity
## (`mkToolIdentityResolver`) and the real engine:
##
##   * the resolved profile, and the action identity built from it, carry a
##     receipt that exists and names the realized store path;
##   * that receipt is the output of a `bakForeignProvision` edge whose
##     provisioner (`argv[0]`) is `"nix"`;
##   * a consumer whose `toolIdentityRefs` name the tool has the receipt among
##     its declared inputs; a repeat is not re-executed; a realization to a
##     different store path keeps the receipt's path, changes its content,
##     and re-executes the consumer;
##   * explicit local sources are re-evaluated while immutable remote
##     realizations remain cache hits; a collected store path is realized
##     again rather than served.
##
## MOCK POLICY -- NO MOCKS. The tool is realized by the real
## `reprobuild-nix-daemon` helper running the host's real `nix build` over the
## repository's local fixture flake (`tests/fixtures/nix-daemon-local-flake`,
## the fixture `t_nix_daemon_provisioner.nim` and
## `t_nix_tool_realizations_are_gc_rooted.nim` use). Each case copies the
## fixture and makes its one line of shell text unique, so every realized
## output is a store path private to this process: that is what lets the
## re-realization case delete it with `nix-store --delete` (never a garbage
## collection) without touching anything else on the host. The consumer is a
## real process -- this test binary, re-entered in its `fixture-consumer`
## mode -- that copies its input and writes a Make depfile naming it.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[json, os, osproc, strutils, tempfiles, times, unittest]

import repro_build_engine
import repro_cli_support
import repro_core
import repro_core/host_nix_calls
import repro_depfile
import repro_interface_artifacts
import repro_test_support
import repro_test_support/owned_processes
import repro_test_support/process_fixtures
import repro_test_support/reasoned_skip
import repro_tool_profiles
import repro_dsl_stdlib/nixpkgs_pin

const RepoMarker = "repro.nim"
const FixtureRelRoot = "tests/fixtures/nix-daemon-local-flake"
const FixtureSelector = ".#hello-sh"
const FixtureExecutable = "bin/reprobuild-nix-daemon-fixture"
const FixtureText = "printf '%s\\n' reprobuild-nix-daemon-fixture"
const ToolName = "reprobuild-nix-daemon-fixture"

const HostRunsGate = not defined(windows)

const PlatformSkipReason =
  "[platform N/A] t_nix_tool_resolution_is_a_provisioning_edge: " &
    "Nix does not run natively on Windows, where `resolveNixTool` refuses"
  ## A runtime guard on a compile-time constant, so each body is still
  ## type-checked on a host that skips it.

when isMainModule:
  let params = commandLineParams()
  if params.len == 4 and params[0] == "fixture-consumer":
    # <source> <output> <depfile>
    createDir(params[2].parentDir)
    writeFile(params[2], readFile(params[1]))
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

proc findRepoRoot(): string =
  var dir = currentSourcePath().parentDir
  while dir.len > 0:
    if fileExists(dir / RepoMarker) and fileExists(dir / "repro_tests.nim"):
      return dir
    let parent = dir.parentDir
    if parent == dir:
      break
    dir = parent
  raise newException(IOError,
    "cannot locate reprobuild repo root from " & currentSourcePath())

proc findNixDaemon(repoRoot: string): string =
  for candidate in [
    getEnv("REPROBUILD_NIX_DAEMON_BIN"),
    repoRoot / "build" / "bin" / "reprobuild-nix-daemon",
    repoRoot / "tools" / "reprobuild-nix-daemon" / "reprobuild-nix-daemon"
  ]:
    if candidate.len > 0 and fileExists(candidate):
      return candidate
  raise newException(IOError,
    "reprobuild-nix-daemon missing; set REPROBUILD_NIX_DAEMON_BIN")

proc nixStore(args: openArray[string]): tuple[output: string; code: int] =
  ## `followSymlinks = false`: `nix-store` is a symlink to the multi-call
  ## `nix`, which dispatches on `argv[0]`.
  ##
  ## Bounded (`host_nix_calls`): on a host below Nix's `min-free`, or while
  ## another collection holds the GC lock, an unbounded call waited for that
  ## collection with no report; past the GC-wait bound this fails the case
  ## with the diagnostic naming the wait.
  let exe = findExe("nix-store", followSymlinks = false)
  doAssert exe.len > 0, "nix-store is not on PATH; this test needs real Nix"
  let r = runHostNixOrRaise(exe, args)
  (output: r.output, code: r.exitCode)

proc receiptPaths(receipt: string): seq[string] =
  ## The store paths the receipt names, read as its own reader reads them
  ## (each line also carries the output's NAR hash).
  doAssert fileExists(receipt), "no receipt at " & receipt
  readNixReceiptPaths(receipt)

type Fixture = object
  ## One case's private world: a tool store, a scratch root and, per
  ## realization, a private copy of the fixture flake.
  root: string
  storeRoot: string
  realized: seq[string]   ## private store paths to delete at the end
  tag: string

var fixtureCounter = 0

proc gitIndex(dir: string; files: openArray[string]) =
  ## A flake inside a git work tree sees only tracked files; an edit to a
  ## tracked file is seen as a dirty tree, which is the case under test.
  var args = @["init -q", "add"]
  for file in files:
    args[1].add(" " & quoteShell(file))
  for arg in args:
    let (output, code) = execCmdEx("git -C " & quoteShell(dir) & " " & arg)
    doAssert code == 0, "failed to prepare fixture git index: " & output

proc privateFlake(f: var Fixture; variant: string): string =
  ## The fixture flake with its shell text made unique to this process and
  ## `variant`, so the realized output is a store path nothing else on the
  ## host references.
  let sourceRoot = findRepoRoot() / FixtureRelRoot
  result = f.root / ("flake-" & variant)
  createDir(result)
  let flake = readFile(sourceRoot / "flake.nix")
  doAssert FixtureText in flake,
    "fixture flake no longer carries the line this test makes unique"
  writeFile(result / "flake.nix", flake.replace(FixtureText,
    "printf '%s\\n' reprobuild-nix-tool-edge-" & f.tag & "-" & variant))
  copyFile(sourceRoot / "flake.lock", result / "flake.lock")
  gitIndex(result, ["flake.nix", "flake.lock"])

proc importingFlake(f: var Fixture; variant, flakeText: string;
                    files: openArray[(string, string)]): string =
  ## A private flake whose package is built from files ``flake.nix``
  ## imports or copies, not from ``flake.nix`` itself: ``flakeText`` as its
  ## ``flake.nix``, the fixture's ``flake.lock`` (so nothing new is
  ## fetched) and ``files`` written relative to it.
  let sourceRoot = findRepoRoot() / FixtureRelRoot
  result = f.root / ("flake-" & variant)
  createDir(result)
  writeFile(result / "flake.nix", flakeText)
  copyFile(sourceRoot / "flake.lock", result / "flake.lock")
  var tracked = @["flake.nix", "flake.lock"]
  for (rel, text) in files:
    createDir((result / rel).parentDir)
    writeFile(result / rel, text)
    tracked.add(rel)
  gitIndex(result, tracked)

const FlakeSystems = """
      systems = [ "x86_64-linux" "aarch64-linux" "x86_64-darwin" "aarch64-darwin" ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f system);"""

const OverlayFlake = """{
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  outputs = { self, nixpkgs }:
    let""" & FlakeSystems & """
    in {
      packages = forAllSystems (system:
        let pkgs = import nixpkgs {
              inherit system;
              overlays = [ (import ./nix/overlay.nix) ];
            };
        in { hello-sh = pkgs.reprobuildNixToolEdgeFixture; });
    };
}
"""

proc overlayText(marker: string): string =
  "final: prev: {\n" &
  "  reprobuildNixToolEdgeFixture = final.writeShellApplication {\n" &
  "    name = \"" & ToolName & "\";\n" &
  "    text = \"printf '%s\\\\n' " & marker & "\";\n" &
  "  };\n}\n"

const SourceTreeFlake = """{
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  outputs = { self, nixpkgs }:
    let""" & FlakeSystems & """
    in {
      packages = forAllSystems (system:
        let pkgs = import nixpkgs { inherit system; };
        in {
          hello-sh = pkgs.runCommand "reprobuild-nix-tool-edge-src" {
            src = ./.;
          } ''
            install -Dm755 $src/tool/run.sh $out/bin/""" & ToolName & """
          '';
        });
    };
}
"""

proc toolScript(marker: string): string =
  "#!/bin/sh\nprintf '%s\\n' " & marker & "\n"

proc openFixture(): Fixture =
  inc fixtureCounter
  result.tag = $getCurrentProcessId() & "-" & $int64(epochTime() * 1000) &
    "-" & $fixtureCounter
  result.root = createTempDir("repro-nix-tool-edge-", "")
  releaseDirAtProcessExit(result.root)
  result.storeRoot = result.root / "store"
  let daemonPath = findNixDaemon(findRepoRoot())
  putEnv("REPROBUILD_NIX_DAEMON_BIN", daemonPath)
  # A private helper (its socket is keyed by user and helper identity), so no
  # other test's helper -- or its response cache -- answers these requests.
  putEnv("USER", "repro-nix-tool-edge-" & $getCurrentProcessId())
  putEnv("REPRO_CACHE_DISABLE", "1")

proc dropRoots(f: Fixture) =
  ## The GC roots that hold this case's private outputs: the resolver's
  ## (`<store>/nix-gc-roots`) and the provisioning engine's ledger, which
  ## roots the store paths an edge's receipt names
  ## (`<store>/provisioning/scratch/nix-gc-roots`).
  removeDir(f.storeRoot / "nix-gc-roots")
  removeDir(provisioningStateRoot(f.storeRoot) / "scratch" / "nix-gc-roots")

proc close(f: Fixture) =
  setCurrentDir(f.root.parentDir)
  # The helper's socket naming exists only where the helper does; on Windows
  # no case gets this far (see `PlatformSkipReason`), but the file still
  # compiles there.
  when not defined(windows):
    let socketPath = nixDaemonSocketPath(nixDaemonHelperKey(
      getEnv("REPROBUILD_NIX_DAEMON_BIN")))
    # The private helper these cases' resolutions started, found through its
    # socket (never by pattern, which would reach other runs' helpers).
    discard stopUnixSocketServer(socketPath)
  f.dropRoots()
  for path in f.realized:
    if path.len > 0 and dirExists(path):
      discard nixStore(["--delete", path])
  removeDir(f.root)

proc fixtureUse(lockTag: string): InterfaceToolUse =
  result = InterfaceToolUse(
    rawConstraint: "nix-tool-edge-fixture",
    packageSelector: "nix-tool-edge-fixture@1.0.0",
    executableName: ToolName,
    location: SourceLocation(file: "fixture", line: 1))
  result.nixProvisioning = @[InterfaceNixProvisioning(
    packageName: "nix-tool-edge-fixture",
    selector: FixtureSelector,
    executablePath: FixtureExecutable,
    packageId: "nix-tool-edge-fixture.1.0.0",
    lockIdentity: "fixture#nix-tool-edge-" & lockTag,
    location: SourceLocation(file: "fixture", line: 2))]

proc identityFor(use: InterfaceToolUse; storeRoot: string):
    PathOnlyBuildIdentity =
  let artifact = ProjectInterfaceArtifact(projectInterface: ProjectInterface(
    projectName: "nix-receipt-consumer", packageName: "nix-receipt-consumer",
    toolUses: @[use]))
  toolBuildIdentity(artifact, tpmNix, storeRoot = storeRoot)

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

proc consumerGraph(f: Fixture; id: string; refs: seq[string]): BuildGraph =
  let source = f.root / "src" / "input.txt"
  if not fileExists(source):
    createDir(source.parentDir)
    writeFile(source, "consumer input\n")
  let output = f.root / "out" / (id & ".txt")
  let depfile = f.root / "out" / (id & ".d")
  var consumer = action(id,
    [getAppFilename(), "fixture-consumer", source, output, depfile],
    governingLockIdentity = lockIdentityOutsideSolvedGraph(),
    cwd = f.root, inputs = [source], outputs = [output],
    cacheable = true, dependencyPolicy = depfilePolicy(depfile))
  consumer.toolIdentityRefs = refs
  graph(@[consumer])

proc runConsumer(f: Fixture; g: BuildGraph;
                 identity: PathOnlyBuildIdentity): BuildRunResult =
  var config = defaultBuildEngineConfig(f.root / "scratch", f.root / "cache")
  config.bypassRunQuota = true
  config.maxParallelism = 1
  config.suppressTrace = true
  config.toolIdentityResolver = mkToolIdentityResolver(identity)
  runBuild(g, config)


# A Nix tool's realisation is the graph helper image's `internal
# nix-realise` process, run under the monitor the engine names; both sit
# beside the graph-built engine, which this process therefore names as the
# running one.
discard useGraphBuiltEngine()

suite "a Nix-realized tool is a provisioning edge with a receipt":

  test "the profile carries the receipt of a nix bakForeignProvision edge":
    if not HostRunsGate:
      skip(PlatformSkipReason)
    else:
      var f = openFixture()
      defer: f.close()
      let flake = f.privateFlake("a")
      setCurrentDir(flake)
      let use = fixtureUse(f.tag & "-a")
      let identity = identityFor(use, f.storeRoot)
      require identity.profiles.len == 1
      let profile = identity.profiles[0]
      f.realized.add(profile.selectedStorePath)
      checkpoint("realized: " & profile.selectedStorePath)
      checkpoint("receipt: " & profile.provisioningReceipt)
      check profile.selectedStorePath.startsWith("/nix/store/")
      check fileExists(profile.resolvedExecutablePath)
      # The unfixed resolver left this empty: no provisioning edge realized the
      # tool, so there was no receipt to name.
      check profile.provisioningReceipt.len > 0
      check fileExists(profile.provisioningReceipt)
      if fileExists(profile.provisioningReceipt):
        check profile.selectedStorePath in
          receiptPaths(profile.provisioningReceipt)
      check identity.actionIdentities[0].provisioningReceipt ==
        profile.provisioningReceipt

      # The receipt is the output of the edge, and the edge is a Nix
      # provisioning edge the engine's own "nix" provisioner executes.
      # `getCurrentDir()`, not `flake`: the resolver resolves against the working
      # directory as the OS reports it (`/private/tmp/…` on macOS).
      let edges = nixToolProvisioningEdges(use, f.storeRoot, getCurrentDir())
      # The selector's `nix-eval` edge, then the `nix-realise` edge of the
      # `drvPath` it writes (campaign M19 deliverable 5a).
      require edges.actions.len == 2
      let evaluation = edges.actions[0]
      let edge = edges.actions[^1]
      # The realisation is the graph helper's `internal nix-realise` process,
      # run under the monitor (campaign M19 deliverable 5b).
      check edge.kind == bakProcess
      check "nix-realise" in edge.argv
      check "--drv-path-file=" & evaluation.outputs[0] in edge.argv
      check edge.outputs == @[profile.provisioningReceipt]
      check edges.rootReceipt == profile.provisioningReceipt
      check edge.cwd == f.storeRoot
      check parseJson(edge.builtinText){"drvPathFile"}.getStr() ==
        evaluation.outputs[0]
      # The selector is resolved against the project directory, run from the
      # tool store (the engine's GC-root ledger keys an action by id and
      # `cwd`, so a per-store `cwd` is what lets a re-pin release the
      # superseded realization).
      check evaluation.argv[0] == NixEvalProvisionerName
      check parseJson(evaluation.builtinText){"workspaceRoot"}.getStr() ==
        getCurrentDir()
      check evaluation.cwd == f.storeRoot
      # A `.#…` selector is evaluated on every build, so an edit to the flake
      # it names moves its `drvPath`; nothing keys on the flake's files.
      check not evaluation.cacheable

  test "a consumer declares the receipt and is re-run by a new realization":
    if not HostRunsGate:
      skip(PlatformSkipReason)
    else:
      var f = openFixture()
      defer: f.close()
      let flakeA = f.privateFlake("a")
      setCurrentDir(flakeA)
      let identityA = identityFor(fixtureUse(f.tag & "-a"), f.storeRoot)
      let profileA = identityA.profiles[0]
      f.realized.add(profileA.selectedStorePath)
      let receipt = profileA.provisioningReceipt
      check receipt.len > 0

      let first = f.runConsumer(f.consumerGraph("consumer", @[ToolName]),
        identityA)
      let item = first.resultFor("consumer")
      check item.status == asSucceeded
      checkpoint("consumer inputs: " & $item.evidence.declaredInputs)
      # The unfixed resolver gave the consumer nothing to declare.
      check receipt.len > 0 and receipt in item.evidence.declaredInputs

      let again = f.runConsumer(f.consumerGraph("consumer", @[ToolName]),
        identityA)
      check again.resultFor("consumer").status in {asUpToDate, asCacheHit}
      check not again.resultFor("consumer").launched

      # A new realization of the SAME tool request (a bumped pin): a different
      # store path, the same receipt path, different receipt content.
      let flakeB = f.privateFlake("b")
      setCurrentDir(flakeB)
      let identityB = identityFor(fixtureUse(f.tag & "-b"), f.storeRoot)
      let profileB = identityB.profiles[0]
      f.realized.add(profileB.selectedStorePath)
      require profileB.selectedStorePath != profileA.selectedStorePath
      check profileB.provisioningReceipt == receipt
      if receipt.len > 0 and fileExists(receipt):
        check profileB.selectedStorePath in receiptPaths(receipt)
        check profileA.selectedStorePath notin receiptPaths(receipt)
      let repinned = f.runConsumer(f.consumerGraph("consumer", @[ToolName]),
        identityB)
      check repinned.resultFor("consumer").status == asSucceeded
      check repinned.resultFor("consumer").launched

      # An edge that names no provisioned tool declares no receipt.
      let plain = f.runConsumer(f.consumerGraph("plain", @[]), identityB)
      check plain.resultFor("plain").status == asSucceeded
      check receipt notin plain.resultFor("plain").evidence.declaredInputs

  test "a mutable local repeat re-evaluates; a collected realization is redone":
    if not HostRunsGate:
      skip(PlatformSkipReason)
    else:
      var f = openFixture()
      defer: f.close()
      let flake = f.privateFlake("a")
      setCurrentDir(flake)
      let use = fixtureUse(f.tag & "-a")
      let profile = resolveNixTool(use, f.storeRoot)
      let realized = profile.selectedStorePath
      f.realized.add(realized)
      check profile.provisioningReceipt.len > 0
      let edges = nixToolProvisioningEdges(use, f.storeRoot, getCurrentDir())

      # Local source has no complete evaluator-owned identity, so running
      # its acquisition again must evaluate rather than reuse a cache entry.
      # Since campaign M19 deliverable 5a the evaluation is its own edge; the
      # realisation of an unchanged `drvPath` may be served.
      let repeat = runProvisioningEdges(edges, f.storeRoot)
      let evaluated = repeat.resultFor(edges.actions[0].id)
      let edgeResult = repeat.resultFor(edges.rootId)
      checkpoint("repeat edge status: " & $evaluated.status & " / " &
        $edgeResult.status)
      check not edges.actions[0].cacheable
      check evaluated.status == asSucceeded
      check evaluated.launched
      check edgeResult.status in {asSucceeded, asCacheHit, asUpToDate}
      check realized in receiptPaths(profile.provisioningReceipt)

      # The realization is collected (its tool-store roots dropped, then the
      # private output deleted). The action cache still holds a receipt naming
      # it; resolving must realize it again rather than serve that receipt.
      f.dropRoots()
      let deleted = nixStore(["--delete", realized])
      checkpoint("nix-store --delete -> " & $deleted.code & "\n" &
        deleted.output)
      require deleted.code == 0
      require not dirExists(realized)
      let again = resolveNixTool(use, f.storeRoot)
      check again.selectedStorePath == realized
      check dirExists(again.selectedStorePath)
      check fileExists(again.resolvedExecutablePath)
      check again.provisioningReceipt == profile.provisioningReceipt
      check realized in receiptPaths(again.provisioningReceipt)

  # reprobuild-pm issue 2026-11-16 "the Nix tool-provisioning edge may serve
  # a local flake tool from the action cache, keyed only on flake.nix /
  # flake.lock" (Edge-Derived-Identities.md section 7, clarification of
  # 2026-10-23; Dependency-Provisioning-In-Build-Graph.md section 3). The
  # edge declares the top-level flake files only, so an edit of a file the
  # flake IMPORTS, or of the source tree a derivation COPIES, moves no
  # declared input. Were the edge cacheable for a `.#…` selector, the second
  # resolution below would be an up-to-date / action-cache hit serving the
  # receipt of the first realization. Each case edits only that file, so the
  # output store path changes while `flake.nix` and `flake.lock` do not.
  proc editOnlyImportedFile(f: var Fixture; flake, rel, text: string) =
    let flakeNix = readFile(flake / "flake.nix")
    let flakeLock = readFile(flake / "flake.lock")
    writeFile(flake / rel, text)
    # The precondition the issue names: no declared input moved.
    doAssert readFile(flake / "flake.nix") == flakeNix
    doAssert readFile(flake / "flake.lock") == flakeLock

  proc checkReResolvesAfterEdit(f: var Fixture; flake, rel, editedText: string) =
    setCurrentDir(flake)
    let use = fixtureUse(f.tag & "-edit")
    let first = resolveNixTool(use, f.storeRoot)
    f.realized.add(first.selectedStorePath)
    checkpoint("first realization: " & first.selectedStorePath)
    require first.provisioningReceipt.len > 0
    require first.selectedStorePath in receiptPaths(first.provisioningReceipt)
    let edges = nixToolProvisioningEdges(use, f.storeRoot, getCurrentDir())
    # The imported file is not a declared input: this is what makes a
    # cacheable edge stale rather than merely slow.
    check flake / rel notin edges.actions[0].inputs
    check getCurrentDir() / rel notin edges.actions[0].inputs

    f.editOnlyImportedFile(flake, rel, editedText)

    # The edge itself, through the real engine, against the same tool store
    # and action cache the first resolution used.
    let rerun = runProvisioningEdges(edges, f.storeRoot)
    let edgeResult = rerun.resultFor(edges.rootId)
    checkpoint("edge after edit: " & $edgeResult.status &
      " launched=" & $edgeResult.launched)
    check edgeResult.status == asSucceeded
    check edgeResult.launched
    let named = receiptPaths(first.provisioningReceipt)
    checkpoint("receipt after edit: " & $named)
    check first.selectedStorePath notin named

    # And the resolver as a consumer sees it: a new realization, named by
    # the same receipt path.
    let second = resolveNixTool(use, f.storeRoot)
    f.realized.add(second.selectedStorePath)
    checkpoint("second realization: " & second.selectedStorePath)
    check second.selectedStorePath != first.selectedStorePath
    check second.provisioningReceipt == first.provisioningReceipt
    check second.selectedStorePath in receiptPaths(second.provisioningReceipt)
    check first.selectedStorePath notin receiptPaths(second.provisioningReceipt)
    check fileExists(second.resolvedExecutablePath)
    let (output, code) = execCmdEx(quoteShell(second.resolvedExecutablePath))
    check code == 0
    check output.strip() == f.tag & "-after"

  test "editing an overlay the flake imports re-realizes a local flake tool":
    if not HostRunsGate:
      skip(PlatformSkipReason)
    else:
      var f = openFixture()
      defer: f.close()
      let flake = f.importingFlake("overlay", OverlayFlake,
        [("nix/overlay.nix", overlayText(f.tag & "-before"))])
      f.checkReResolvesAfterEdit(flake, "nix/overlay.nix",
        overlayText(f.tag & "-after"))

  test "editing a file of a `src = ./.` tree re-realizes a local flake tool":
    if not HostRunsGate:
      skip(PlatformSkipReason)
    else:
      var f = openFixture()
      defer: f.close()
      let flake = f.importingFlake("srctree", SourceTreeFlake,
        [("tool/run.sh", toolScript(f.tag & "-before"))])
      f.checkReResolvesAfterEdit(flake, "tool/run.sh",
        toolScript(f.tag & "-after"))

  test "an immutable remote pin retains a cached realisation and helper-free warm resolution":
    if not HostRunsGate:
      skip(PlatformSkipReason)
    else:
      var f = openFixture()
      defer: f.close()
      setCurrentDir(f.root)
      let use = InterfaceToolUse(rawConstraint: "bash", packageSelector: "bash",
        executableName: "bash", nixProvisioning: @[InterfaceNixProvisioning(
          selector: "nixpkgs#bash", executablePath: "bin/bash",
          nixpkgsRev: CanonicalNixpkgsRev, nixpkgsNarHash: CanonicalNixpkgsNarHash)])
      let cold = resolveNixTool(use, f.storeRoot)
      let edges = nixToolProvisioningEdges(use, f.storeRoot, f.root)
      # Since campaign M19 deliverable 5a a selector's evaluation runs on
      # every build, with the host's Nix and not the helper; the realisation
      # of its unchanged derivation is what is served.
      require edges.actions.len == 2
      check not edges.actions[0].cacheable
      require edges.actions[^1].cacheable
      let repeat = runProvisioningEdges(edges, f.storeRoot)
      check repeat.resultFor(edges.actions[0].id).launched
      # A realisation that ran again says why it kept no record.
      checkpoint "realisation's publish skip: " &
        repeat.resultFor(edges.rootId).cachePublishSkipReason
      check repeat.resultFor(edges.rootId).status in {asUpToDate, asCacheHit}
      check not repeat.resultFor(edges.rootId).launched
      # A real non-executable file makes helper access fail. Warm resolution
      # must still return the exact profile without calling that boundary;
      # no replacement helper or Nix implementation is installed.
      let unavailable = f.root / "non-executable-helper"
      writeFile(unavailable, "not executable")
      let previous = getEnv("REPROBUILD_NIX_DAEMON_BIN")
      putEnv("REPROBUILD_NIX_DAEMON_BIN", unavailable)
      defer: putEnv("REPROBUILD_NIX_DAEMON_BIN", previous)
      let warm = resolveNixTool(use, f.storeRoot)
      check warm.selectedStorePath == cold.selectedStorePath
      check warm.resolvedExecutablePath == cold.resolvedExecutablePath
      check warm.provisioningReceipt == cold.provisioningReceipt

  test "a resolution with no tool store has no receipt":
    if not HostRunsGate:
      skip(PlatformSkipReason)
    else:
      # A receipt is a consumer's declared input and must outlive the
      # resolution; with no tool store there is nowhere stable to keep it (see
      # `resolveNixTool`). The CLI always passes a store.
      var f = openFixture()
      defer: f.close()
      let flake = f.privateFlake("a")
      setCurrentDir(flake)
      let profile = resolveNixTool(fixtureUse(f.tag & "-a"))
      f.realized.add(profile.selectedStorePath)
      check profile.selectedStorePath.startsWith("/nix/store/")
      check fileExists(profile.resolvedExecutablePath)
      check profile.provisioningReceipt.len == 0
