## M19 verification `e2e_nix_tool_identity_binds_realised_output`
## (Edge-Derived-Identities.md §5.2, "the provisioning identity a consumer
## binds is the `nix-realise` output: store path plus NAR hash"; §7.1, the
## tool-identity key v8 and the `.rbnm` key v4).
##
## A Nix tool declared by an `expressionFile` is evaluated on every build
## (§5.3 mode 2), so nothing predicted from the expression may key a cache.
## Until this deliverable the tool-identity key and the Nix materialization
## key carried a fresh nonce for such a tool, so its identity was resolved,
## probed and its graph lowered again on every build. Now both are keyed by
## what the evaluation and the realisation produced: the receipt, which
## names every realised output by store path and NAR hash.
##
## What is asserted, against this host's Nix:
##   * the identity is resolved once and then served, warm and from disk;
##   * editing a file the expression imports moves the `drvPath`, the
##     realised output and the tool identity, and the identity is resolved
##     again;
##   * an unrelated file beside the expression moves none of them;
##   * going back to the first content is served the first identity again;
##   * every `drvPath` the evaluation edge wrote equals the one `nix eval`
##     reports for the expression in a clean environment;
##   * the materialization key binds the receipt: it moves with the receipt
##     and is uncacheable for a receipt that names an output without its
##     NAR hash, and the tool identity is then not kept either.
##
## Falsifiers this test catches (each was applied and seen to fail it):
##   * the final tool-identity key without the receipts (the pre-key alone):
##     the edited expression is served the first identity;
##   * the v7 nonce kept: the identity is resolved on every call.
##
## MOCK POLICY -- NO MOCKS. The tool is realised through the real
## provisioning engine, the real Nix helper (`tools/reprobuild-nix-daemon`)
## and the host's Nix daemon. A private helper is started for this test (its
## socket is keyed by `USER`) and stopped through its socket at the end,
## never by pattern. The last case writes a receipt by hand to show the key
## refuses one without NAR hashes; it runs no Nix.

{.define: reproDaemonParentPrewarmTest.}
# For ``warmToolIdentityCountForTest`` (the warm table is module-private).

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[options, os, osproc, strutils, tempfiles, unittest]

import repro_build_engine
import repro_cli_support
import repro_core/nix_realise
import repro_core/nix_receipt
import repro_interface_artifacts
import repro_test_support
import repro_test_support/owned_processes
import repro_test_support/reasoned_skip
import repro_tool_profiles

const
  StdlibNixRel = "libs/repro_dsl_stdlib/src/repro_dsl_stdlib/packages/nix"
  LinuxOnlyReason = "[platform N/A] M19's gates are specified on Linux"
  NoNixReason = "[host N/A] no nix on PATH; the edges run the host's Nix"

proc findRepoRoot(): string =
  var dir = parentDir(currentSourcePath())
  while dir.len > 1:
    if fileExists(dir / "repro.nim") and dirExists(dir / StdlibNixRel):
      return dir
    dir = parentDir(dir)
  raise newException(IOError, "cannot locate the reprobuild repo root")

proc expressionText(): string =
  ## A derivation whose `drvPath` moves with the marker in `./marker.nix`, a
  ## file the expression imports, and with nothing else the test changes.
  "let pkgs = import " & findRepoRoot() / StdlibNixRel / "nixpkgs.nix" &
    "; marker = import ./marker.nix; in " &
    "pkgs.runCommand \"repro-t-bind-realised-${marker}\" { } ''\n" &
    "  mkdir -p $out/bin\n" &
    "  printf '#!/bin/sh\\necho ${marker}\\n' > $out/bin/bound-tool\n" &
    "  chmod +x $out/bin/bound-tool\n''\n"

proc writeMarker(expression, marker: string) =
  writeFile(expression.parentDir / "marker.nix",
    "\"" & marker & "-" & $getCurrentProcessId() & "\"\n")

proc toolUse(expression: string): InterfaceToolUse =
  InterfaceToolUse(rawConstraint: "boundTool", packageSelector: "boundTool",
    executableName: "bound-tool",
    nixProvisioning: @[InterfaceNixProvisioning(packageName: "boundTool",
      selector: "repro-t-bind-realised", executablePath: "bin/bound-tool",
      expressionFile: expression)])

proc consumer(expression: string): ProjectInterfaceArtifact =
  artifactFor(ProjectInterface(projectName: "boundConsumer",
    packageName: "boundConsumer", defaultToolProvisioning: "nix",
    toolUses: @[toolUse(expression)]))

proc cleanEnvDrvPath(expression: string): string =
  ## `nix eval` of the expression's `drvPath` in a clean environment: no
  ## variable of this process, a fresh `HOME`, the host's `nix` by path.
  let home = createTempDir("repro-t-bind-realised-home-", "")
  defer: removeDir(home)
  let nix = findExe("nix")
  let (output, code) = execCmdEx("env -i HOME=" & quoteShell(home) &
    " PATH=" & quoteShell(nix.parentDir) & " " & quoteShell(nix) &
    " --extra-experimental-features nix-command eval --raw --impure" &
    " --file " & quoteShell(expression) & " drvPath",
    options = {poUsePath})
  checkpoint output
  doAssert code == 0, "nix eval failed: " & output
  output.strip().splitLines()[^1]

type Resolution = object
  key: string
  cacheable: bool
  identityDigest: string
  storePath: string
  receiptText: string
  drvPath: string
  fullResolutions: int

suite "the tool identity binds the realised Nix output":
  var root, project, outDir, savedDir: string
  setup:
    root = createTempDir("repro-t-bind-realised-", "")
    project = root / "project"
    outDir = root / "out"
    createDir(project / ".git")
    savedDir = getCurrentDir()
    putEnv("USER", "repro-t-bind-realised-" & $getCurrentProcessId())
    putEnv("REPROBUILD_NIX_DAEMON_BIN", findRepoRoot() / "tools" /
      "reprobuild-nix-daemon" / "reprobuild-nix-daemon")
    forgetWarmBuildCaches()
    # The realisation's process is the graph helper beside this engine,
    # run under the monitor that engine names.
    discard useGraphBuiltEngine()
  teardown:
    setCurrentDir(savedDir)
    forgetWarmBuildCaches()
    when not defined(windows):
      discard stopUnixSocketServer(nixDaemonSocketPath(nixDaemonHelperKey(
        getEnv("REPROBUILD_NIX_DAEMON_BIN"))))
    removeDir(root)

  test "an expression tool is served under its realised output and " &
      "resolved again when it moves":
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if findExe("nix").len == 0:
        skip(NoNixReason)
      else:
        let expression = project / "nix" / "bound-tool" / "default.nix"
        createDir(expression.parentDir)
        writeFile(expression, expressionText())
        writeMarker(expression, "first")
        # The selector is resolved against the working directory, as for a
        # project's own build.
        setCurrentDir(project)
        let artifact = consumer(expression)
        let store = absolutePath(outDir / "tool-store")
        let edges = nixToolProvisioningEdges(toolUse(expression), store,
          project)
        let drvPathFile = edges.actions[0].outputs[0]

        proc resolve(): Resolution =
          let before = warmBuildCacheCounters.toolIdentityFullResolutions
          let keyed = warmResolveAndWriteIdentityKeyed(artifact, outDir,
            tpmNix)
          let identity = keyed.resolved.identity
          require identity.profiles.len == 1
          let profile = identity.profiles[0]
          result.key = keyed.keyInfo.key
          result.cacheable = keyed.keyInfo.cacheable
          result.identityDigest = resolvedToolIdentityDigest(identity)
          result.storePath = profile.selectedStorePath
          result.receiptText = readFile(profile.provisioningReceipt)
          result.drvPath = readFile(drvPathFile).strip()
          result.fullResolutions =
            warmBuildCacheCounters.toolIdentityFullResolutions - before

        # Cold: resolved, and kept under a key that binds the receipt.
        let first = resolve()
        check first.fullResolutions == 1
        check first.cacheable
        check nixReceiptBindsEveryOutput(parseNixReceipt(first.receiptText))
        check fileExists(outDir / "tool-identity-cache" /
          (first.key & ".rbtp"))
        check first.drvPath == cleanEnvDrvPath(expression)
        check execProcess(first.storePath / "bin" / "bound-tool").strip().
          startsWith("first-")

        # Warm, then from disk: the evaluation runs again, the realisation
        # is a hit, and the identity is served, not resolved.
        let warm = resolve()
        check warm.fullResolutions == 0
        check warm.key == first.key
        check warm.identityDigest == first.identityDigest
        forgetWarmBuildCaches()
        let fromDisk = resolve()
        check fromDisk.fullResolutions == 0
        check fromDisk.key == first.key
        check fromDisk.identityDigest == first.identityDigest

        # An unrelated file beside the expression moves nothing.
        writeFile(expression.parentDir / "NOTES.txt", "not imported\n")
        let unrelated = resolve()
        check unrelated.fullResolutions == 0
        check unrelated.drvPath == first.drvPath
        check unrelated.key == first.key
        check unrelated.storePath == first.storePath

        # An edit of a file the expression imports moves the `drvPath`, the
        # realised output, the key and the identity.
        writeMarker(expression, "second")
        let second = resolve()
        check second.fullResolutions == 1
        check second.cacheable
        check second.drvPath != first.drvPath
        check second.drvPath == cleanEnvDrvPath(expression)
        check second.storePath != first.storePath
        check second.key != first.key
        check second.identityDigest != first.identityDigest
        check execProcess(second.storePath / "bin" / "bound-tool").strip().
          startsWith("second-")
        forgetWarmBuildCaches()
        let secondAgain = resolve()
        check secondAgain.fullResolutions == 0
        check secondAgain.key == second.key

        # Back to the first content: its identity is still kept, and served.
        writeMarker(expression, "first")
        forgetWarmBuildCaches()
        let back = resolve()
        check back.fullResolutions == 0
        check back.key == first.key
        check back.storePath == first.storePath
        check back.identityDigest == first.identityDigest

        # The lowered-graph key is deterministic again (it carried the
        # nonce), and moves with the identity it is lowered against.
        let resolvedFirst = warmResolveAndWriteIdentity(artifact, outDir,
          tpmNix).identity
        check loweredGraphCacheKey(artifact, tpmNix, "p", "", "",
            resolvedIdentity = resolvedFirst) ==
          loweredGraphCacheKey(artifact, tpmNix, "p", "", "",
            resolvedIdentity = resolvedFirst)
        writeMarker(expression, "second")
        let resolvedSecond = warmResolveAndWriteIdentity(artifact, outDir,
          tpmNix).identity
        check loweredGraphCacheKey(artifact, tpmNix, "p", "", "",
            resolvedIdentity = resolvedSecond) !=
          loweredGraphCacheKey(artifact, tpmNix, "p", "", "",
            resolvedIdentity = resolvedFirst)

        # The materialization record is kept under the receipt it was
        # realised with.
        let plan = nixAcquisitionPlan(toolUse(expression))
        let materialization = nixRealisedMaterializationKey(
          toolUse(expression), plan, first.receiptText)
        check materialization.cacheable
        check materialization.key != nixRealisedMaterializationKey(
          toolUse(expression), plan, second.receiptText).key
        # The file is named `<prefix>-<key>.rbnm`.
        var records = 0
        for path in walkFiles(store / "nix-materialization-cache" / "*.rbnm"):
          if path.extractFilename.endsWith("-" & materialization.key &
              ".rbnm"):
            inc records
        check records == 1

  test "a receipt without NAR hashes keys nothing":
    # Written by hand: no Nix is run. A receipt that names an output by its
    # store path alone does not bind the bytes (§10 decision 13 C6), so no
    # materialization record and no tool identity may be keyed by it.
    let useDef = toolUse(root / "absent.nix")
    let plan = NixAcquisitionPlan(packageSelector: "boundTool",
      packageId: "repro-t-bind-realised",
      nixSelector: "repro-t-bind-realised",
      declaredExecutablePath: "bin/bound-tool",
      nixExpressionFile: root / "absent.nix",
      lockIdentity: "repro-t-bind-realised")
    const
      PathA = "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-bound-tool"
      NarA = "sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
      NarB = "sha256-BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB="
    let bound = nixRealisedMaterializationKey(useDef, plan,
      PathA & " nar:" & NarA)
    check bound.cacheable
    check bound.key == nixRealisedMaterializationKey(useDef, plan,
      PathA & " nar:" & NarA).key
    # The same path with other bytes is another key.
    check bound.key != nixRealisedMaterializationKey(useDef, plan,
      PathA & " nar:" & NarB).key
    let unbound = nixRealisedMaterializationKey(useDef, plan, PathA)
    check not unbound.cacheable
    check unbound.key != nixRealisedMaterializationKey(useDef, plan,
      PathA).key
    check not nixRealisedMaterializationKey(useDef, plan, "").cacheable

    # The tool identity: a resolved profile whose receipt names its output
    # by path alone is not bound, so it is not kept.
    # Where the store keeps this tool's receipt; the sandbox setting is
    # given, so building the edges asks no Nix.
    let receipt = nixToolProvisioningEdges(useDef, root / "store", root,
      realiseSetting = some(NixRealiseSetting(systemSandbox: nsmTrue,
        clientSandbox: nsmTrue, daemonVersion: "stated"))).rootReceipt
    createDir(receipt.parentDir)
    writeFile(receipt, PathA)
    let artifact = consumer(root / "absent.nix")
    let identity = PathOnlyBuildIdentity(projectName: "boundConsumer",
      interfaceFingerprint: artifact.interfaceFingerprint,
      profiles: @[PathOnlyToolProfile(installMethod: "nix",
        packageSelector: "boundTool", executableName: "bound-tool",
        nixExpressionFile: root / "absent.nix", selectedStorePath: PathA,
        realizedStorePaths: @[PathA], provisioningReceipt: receipt)])
    let unboundBinding = nixRealisationBinding(artifact, identity,
      realiseAgain = false, workspaceRoot = root)
    check not unboundBinding.ok
    checkpoint unboundBinding.reason
    check "NAR" in unboundBinding.reason
    # ... and the tool-identity key is then a nonce, never written under.
    let pre = toolIdentityCacheKeyInfo(artifact, tpmNix, pathValue = "")
    check pre.preKey.len > 0
    let unboundKey = bindToolIdentityKey(pre, artifact, identity,
      realiseAgain = false)
    check not unboundKey.cacheable
    check not unboundKey.bound
    check unboundKey.key != bindToolIdentityKey(pre, artifact, identity,
      realiseAgain = false).key
    writeFile(receipt, PathA & " nar:" & NarA)
    let boundBinding = nixRealisationBinding(artifact, identity,
      realiseAgain = false, workspaceRoot = root)
    check boundBinding.ok
    check NarA in boundBinding.text
    let boundKey = bindToolIdentityKey(pre, artifact, identity,
      realiseAgain = false)
    check boundKey.cacheable
    check boundKey.bound
    check boundKey.key != pre.key
    # Another bytes' hash under the same path is another key.
    writeFile(receipt, PathA & " nar:" & NarB)
    check bindToolIdentityKey(pre, artifact, identity,
      realiseAgain = false).key != boundKey.key

    # A receipt another resolution sharing the store rewrote, naming
    # another realisation, binds nothing.
    writeFile(receipt, PathA.replace("aaaa", "bbbb") & " nar:" & NarA)
    check not nixRealisationBinding(artifact, identity,
      realiseAgain = false, workspaceRoot = root).ok

    # Nix mode realised the tool and then took its tarball arm (a version
    # range refusal): what decided that is in no profile, so nothing is kept.
    # A tarball profile names no Nix receipt or store path.
    var fallback = identity
    fallback.profiles[0].installMethod = "tarball"
    fallback.profiles[0].kind = "nix"
    fallback.profiles[0].provisioningReceipt = ""
    fallback.profiles[0].selectedStorePath = ""
    fallback.profiles[0].realizedStorePaths = @[]
    let fellBack = nixRealisationBinding(artifact, fallback,
      realiseAgain = false, workspaceRoot = root)
    check not fellBack.ok
    checkpoint fellBack.reason
    check "tarball arm" in fellBack.reason
    # The same arm chosen by tarball mode never reached Nix: bound, empty.
    fallback.profiles[0].kind = "tarball"
    let tarballMode = nixRealisationBinding(artifact, fallback,
      realiseAgain = false, workspaceRoot = root)
    check tarballMode.ok
    check tarballMode.text.len == 0
