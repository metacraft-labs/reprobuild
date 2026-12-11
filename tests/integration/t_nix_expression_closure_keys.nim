{.define: reproDaemonParentPrewarmTest.}
# For ``warmToolIdentityCountForTest`` (the warm table is module-private).

## ``t_nix_expression_closure_keys`` -- a Nix ``expressionFile`` tool use is
## NEVER served from a cache keyed by a prediction of what it reads; only
## from one keyed by what it realised.
##
## ## History
##
## ReproOS-Campaign-Completion M7, sibling (6), first pinned that an
## ``expressionFile`` was keyed by its PATH in the CLI tool-identity key and
## by the top-level file's bytes alone in the Nix materialization key, so a
## nixpkgs-pin bump or an edit of an imported ``.nix`` file was served the
## stale realization. The campaign closed that with an expression-closure
## SCANNER (``nix_expression_closure``), which predicted what the Nix
## evaluator reads. The owner decided on 2026-10-14, at the reprobuild
## landing of the campaign, to DROP that scanner before its replacement --
## the ``nix-eval`` / ``nix-realise`` edges of campaign M19
## (Edge-Derived-Identities.md §5) -- exists. So that dropping it does not
## reopen the false accept, every Nix tool use with an ``expressionFile`` is
## now UNCACHEABLE, exactly as the scanner already treated an expression it
## could not key: the tool-identity key (v7) and the Nix materialization key
## (v3) carry a fresh nonce, no keyed cache file is written, no warm entry
## is kept, and the identity is re-resolved on every call.
##
## Campaign M19 (deliverable 4) replaced the nonce with the realised output:
## the tool-identity key v8 is a PRE-key for such a use, completed by the
## receipts of what the resolution realised, and the materialization key v4
## is computed only after the realisation, from its receipt. Before the
## realisation nothing keys the expression: the materialization key is
## still a nonce, and the tool-identity pre-key is never looked up by
## itself. ``t_e2e_nix_tool_identity_binds_realised_output`` covers the
## binding against real Nix.
##
## ## What is asserted
##
##   * before anything is realised, no key serves an expression, whatever
##     it holds -- every stdlib expression, and the adversarial shapes the
##     scanner catalogued (search paths, impure builtins, computed paths,
##     fetchers): the tool-identity key in every provisioning mode is an
##     unbound pre-key, and the Nix materialization key is uncacheable and
##     never equals itself recomputed;
##   * in path mode, which never reaches Nix, the identity binds no
##     realisation, and is resolved once and then served;
##   * a remote selector-only use (no ``expressionFile``) stays cacheable and is
##     keyed deterministically -- the same key every call -- and its key
##     moves with the selector and the nixpkgs pin it names.
##   * a selector whose text looks remote but that Nix reads as a path in
##     the workspace (``github:o#…`` with ``<workspace>/github:o`` present)
##     is uncacheable in every layer, and cacheable without that entry; the
##     shared corpus ``tests/fixtures/nix-evaluation-policy.json`` carries
##     such workspace entries per case.
##   * the provisioning edges of an ``expressionFile``: its ``nix-eval``
##     edge is uncacheable, and its ``nix-realise`` edge (M19 deliverable 3,
##     Edge-Derived-Identities.md §5.2) is keyed by the ``drvPath`` the
##     evaluation writes, never by the expression or a file it imports, with
##     no nonce.
##
## No Nix realization is run here: the keys are measured directly, the edges are inspected as built, and the identity
## is resolved in path mode, which reaches the tool through ``$PATH`` while
## the use still carries the Nix expression. The same property against real
## Nix -- an edited imported file moves the ``drvPath``, the output and the
## identity, and an unrelated sibling file moves none -- is
## ``t_e2e_nix_tool_identity_binds_realised_output``. The cases that build
## provisioning edges are skipped on Windows, where Nix provisions nothing.
##
## This file replaced the scanner's key test rather than being deleted with
## it: it no longer asserts that a predicted key moves, only that none
## serves.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[algorithm, json, options, os, sequtils, strutils, tempfiles,
  unittest]

import repro_cli_support
import repro_core/nix_evaluation_policy
import repro_core/nix_realise
import repro_interface_artifacts
import repro_project_dsl
import repro_tool_profiles
import repro_dsl_stdlib/packages/appimage_runtime
import repro_dsl_stdlib/packages/appimagetool
import repro_dsl_stdlib/packages/python3_with_modules
import repro_dsl_stdlib/packages/stylus

const AllModes = [tpmPathOnly, tpmNix, tpmTarball, tpmScoop, tpmFromSource]

proc writeText(path, text: string) =
  createDir(parentDir(path))
  writeFile(path, text)

const
  NixpkgsText = """
import (builtins.fetchTarball {
  url = "https://example.invalid/nixpkgs.tar.gz";
  sha256 = "0000000000000000000000000000000000000000000000000000";
}) {}
"""
  ToolText = """
let
  pkgs = import ../nixpkgs.nix;
in pkgs.buildNpmPackage {
  pname = "expr-tool";
  version = "1.0.0";
  src = ./.;
  npmDepsHash = "sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";
}
"""
  # The shapes the dropped scanner catalogued as what the evaluator really
  # reads (Edge-Derived-Identities.md §7.2, "what the deleted test suites
  # leave behind"). Uncacheable now regardless of shape.
  AdversarialTexts = [
    "import <nixpkgs> {}\n",
    "let x = builtins.getEnv \"HOME\"; in import (x + \"/a.nix\")\n",
    "import (./. + \"/computed.nix\")\n",
    "builtins.readFile ./data.txt\n",
    "import (builtins.fetchTarball \"https://example.invalid/x.tar.gz\")\n",
    "{ }\n"]

proc makeProject(): string =
  ## A project root (``.git``) holding ``nix/nixpkgs.nix`` and the tool
  ## expression ``nix/tool/default.nix`` (imports ``../nixpkgs.nix``,
  ## ``src = ./.``) with its lock files.
  result = createTempDir("repro-nix-uncacheable-", "")
  createDir(result / ".git")
  writeText(result / "nix" / "nixpkgs.nix", NixpkgsText)
  writeText(result / "nix" / "tool" / "default.nix", ToolText)
  writeText(result / "nix" / "tool" / "package.json", "{\"name\": \"t\"}\n")
  writeText(result / "nix" / "tool" / "package-lock.json",
    "{\"lockfileVersion\": 3}\n")

proc toolExpr(project: string): string =
  project / "nix" / "tool" / "default.nix"

proc exprUse(expr: string; selector = "reprobuild-test-expr-tool";
             nixpkgsRev = ""): InterfaceToolUse =
  InterfaceToolUse(rawConstraint: "exprTool", packageSelector: "exprTool",
    executableName: "expr-tool",
    nixProvisioning: @[InterfaceNixProvisioning(packageName: "exprTool",
      selector: selector, executablePath: "bin/expr-tool",
      expressionFile: expr, nixpkgsRev: nixpkgsRev)])

proc consumer(expr: string; selector = "reprobuild-test-expr-tool";
              nixpkgsRev = ""): ProjectInterfaceArtifact =
  artifactFor(ProjectInterface(projectName: "uncacheableConsumer",
    packageName: "uncacheableConsumer", defaultToolProvisioning: "nix",
    toolUses: @[exprUse(expr, selector, nixpkgsRev)]))

proc planOf(useDef: InterfaceToolUse): NixAcquisitionPlan =
  ## The plan's key-relevant fields, built directly: ``nixAcquisitionPlan``
  ## refuses a Nix realization for a Windows host, and the key is what is
  ## under test, not the selection.
  let entry = useDef.nixProvisioning[0]
  NixAcquisitionPlan(packageSelector: useDef.packageSelector,
    packageId: entry.selector, nixSelector: entry.selector,
    declaredExecutablePath: entry.executablePath,
    nixExpressionFile: entry.expressionFile, nixpkgsRev: entry.nixpkgsRev,
    lockIdentity: entry.selector)

proc materializationKey(expr, workspace: string;
                        selector = "reprobuild-test-expr-tool";
                        nixpkgsRev = ""): NixMaterializationKey =
  let useDef = exprUse(expr, selector, nixpkgsRev)
  nixMaterializationCacheKey(useDef, planOf(useDef), workspace)

proc emptyWorkspace(): string =
  ## A workspace root holding nothing Nix could read a selector as.
  createTempDir("repro-nix-workspace-", "")

proc populateWorkspace(root, outside: string; entries: JsonNode) =
  ## The corpus's ``workspaceEntries`` (see
  ## tests/unit/test_nix_evaluation_policy.py for the format): each entry is
  ## created under ``root``; symlinks point into ``outside``.
  for entry in entries:
    let path = root / entry["path"].getStr()
    createDir(parentDir(path))
    case entry["kind"].getStr()
    of "dir":
      createDir(path)
    of "file":
      writeFile(path, "entry\n")
    of "symlink":
      createDir(outside / "target")
      createSymlink(outside / "target", path)
    of "dangling-symlink":
      createSymlink(outside / "absent", path)
    else:
      raise newException(ValueError,
        "unknown workspace entry kind: " & entry["kind"].getStr())

template checkNeverServed(expr, workspace: string;
                          selector: string = "reprobuild-test-expr-tool") =
  ## Before anything is realised, no key serves an identity or a
  ## realization for ``expr``: the tool-identity key is a pre-key, unbound
  ## (``ToolIdentityKeyInfo``: it is looked up only once completed by the
  ## receipts), and the materialization key is a nonce. The tool-identity
  ## key classifies selectors against the process's working directory (see
  ## ``toolIdentityCacheKeyInfo``), so it is measured from ``workspace``.
  let savedDir = getCurrentDir()
  setCurrentDir(workspace)
  defer: setCurrentDir(savedDir)
  let artifact = consumer(expr, selector)
  for mode in AllModes:
    checkpoint("mode " & $mode)
    let first = toolIdentityCacheKeyInfo(artifact, mode, pathValue = "")
    let second = toolIdentityCacheKeyInfo(artifact, mode, pathValue = "")
    check first.preKey.len > 0
    check first.preKey == first.key
    check not first.bound
    # Deterministic, with no nonce: what binds it is the realisation.
    check first.key == second.key
  # The lowered-graph key binds the pre-key and the resolved identity,
  # which names the realisation; it carries no nonce either.
  check loweredGraphCacheKey(artifact, tpmNix, "p", "", "") ==
    loweredGraphCacheKey(artifact, tpmNix, "p", "", "")
  let m1 = materializationKey(expr, workspace, selector)
  let m2 = materializationKey(expr, workspace, selector)
  check not m1.cacheable
  check not m2.cacheable
  check m1.key != m2.key

suite "a Nix expressionFile tool use is served only under what it realised":

  test "local selectors share the helper policy, and no unlocked selector reuses a predicted key":
    let corpus = currentSourcePath().parentDir.parentDir / "fixtures" /
      "nix-evaluation-policy.json"
    var withEntries = 0
    for item in parseFile(corpus):
      let selector = item["selector"].getStr()
      let entries =
        if item.hasKey("workspaceEntries"): item["workspaceEntries"]
        else: newJArray()
      if entries.len > 0:
        when defined(windows):
          # Entry names such as ``github:o`` cannot exist on Windows, where
          # Nix does not run.
          continue
        inc withEntries
      checkpoint(selector & " with " & $entries)
      # A fresh workspace per case, holding exactly the case's entries.
      let scratch = createTempDir("repro-nix-policy-", "")
      defer: removeDir(scratch)
      let workspace = scratch / "workspace"
      createDir(workspace)
      createDir(scratch / "outside")
      populateWorkspace(workspace, scratch / "outside", entries)
      check isMutableLocalNixSelector(selector, workspace) ==
        item["local"].getBool()
      # Local or not, only a content-locked selector keeps a predicted key
      # (campaign M19 deliverable 5a).
      if isContentLockedNixSelector(selector):
        check materializationKey("", workspace, selector).cacheable
      else:
        checkNeverServed("", workspace, selector)
    when not defined(windows):
      check withEntries > 0

  test "no key serves an expression before it is realised, in every mode, whatever it holds":
    let project = makeProject()
    defer: removeDir(project)
    let expr = toolExpr(project)
    check fileExists(expr)
    checkNeverServed(expr, project)
    for text in AdversarialTexts:
      checkpoint(text)
      writeText(expr, text)
      checkNeverServed(expr, project)
    # A path that does not exist is no different: there is nothing to key.
    checkNeverServed(project / "nix" / "absent" / "default.nix", project)

  test "in path mode the identity binds no realisation and is served":
    # Path mode resolves the tool from $PATH, so this runs on any host. The
    # use still carries a Nix expression, so the key is a pre-key; path mode
    # never reaches Nix, so the resolution realises nothing, and the key
    # bound to its (empty) set of realisations is kept and served. Under
    # v7 this identity was resolved on every call.
    let project = makeProject()
    defer: removeDir(project)
    let expr = toolExpr(project)
    let binDir = project / "bin"
    createDir(binDir)
    when defined(windows):
      writeFile(binDir / "expr-tool.exe", "fake executable\n")
    else:
      writeFile(binDir / "expr-tool", "#!/bin/sh\n")
      setFilePermissions(binDir / "expr-tool", {fpUserRead, fpUserExec})
    let savedPath = getEnv("PATH")
    putEnv("PATH", binDir)
    defer: putEnv("PATH", savedPath)
    let outDir = project / "out"
    forgetWarmBuildCaches()
    let artifact = consumer(expr)
    let f0 = warmBuildCacheCounters.toolIdentityFullResolutions
    var key = ""
    for round in 1 .. 3:
      let resolved = warmResolveAndWriteIdentityKeyed(artifact, outDir,
        tpmPathOnly)
      check resolved.resolved.identity.profiles.len == 1
      check resolved.resolved.identity.profiles[0].installMethod != "nix"
      check resolved.keyInfo.cacheable
      check resolved.keyInfo.bound
      if round == 1:
        key = resolved.keyInfo.key
      check resolved.keyInfo.key == key
      check resolved.keyInfo.key != resolved.keyInfo.preKey
      check warmBuildCacheCounters.toolIdentityFullResolutions - f0 == 1
      check warmToolIdentityCountForTest() == 1
    forgetWarmBuildCaches()
    discard warmResolveAndWriteIdentity(artifact, outDir, tpmPathOnly)
    check warmBuildCacheCounters.toolIdentityFullResolutions - f0 == 1
    check fileExists(outDir / "tool-identity-cache" / (key & ".rbtp"))
    # The pre-key itself names no served entry.
    let pre = toolIdentityCacheKeyInfo(artifact, tpmPathOnly)
    check not fileExists(outDir / "tool-identity-cache" /
      (pre.key & ".rbtp"))

  test "a content-locked selector-only use stays cacheable, keyed by what it names":
    # The control: a selector whose flake reference carries a `narHash`
    # names its content, so the key is complete before resolution, and the
    # pre-key above is the expressionFile's doing, not the fixture's. An
    # unlocked remote selector is not (campaign M19 deliverable 5a): it
    # resolves through the flake registry, or to a branch tip, so it is keyed
    # by its realisation, like an expressionFile.
    const
      lockedHash = "sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
      locked = "github:NixOS/nixpkgs/" & "0123456789abcdef0123456789abcdef01234567" &
        "?narHash=" & lockedHash & "#hello"
      lockedOther = "github:NixOS/nixpkgs/" &
        "0123456789abcdef0123456789abcdef01234567" &
        "?narHash=" & lockedHash & "#other"
    let workspace = emptyWorkspace()
    defer: removeDir(workspace)
    let savedDir = getCurrentDir()
    setCurrentDir(workspace)
    defer: setCurrentDir(savedDir)
    check isContentLockedNixSelector(locked)
    check not requiresFreshNixEvaluation(locked, "", workspace)
    let artifact = consumer("", selector = locked)
    for mode in AllModes:
      checkpoint("mode " & $mode)
      let first = toolIdentityCacheKeyInfo(artifact, mode, pathValue = "")
      check first.cacheable
      check first.preKey.len == 0
      check first.key == toolIdentityCacheKeyInfo(artifact, mode,
        pathValue = "").key
    check loweredGraphCacheKey(artifact, tpmNix, "p", "", "") ==
      loweredGraphCacheKey(artifact, tpmNix, "p", "", "")
    let m1 = materializationKey("", workspace, selector = locked)
    check m1.cacheable
    check m1.key == materializationKey("", workspace, selector = locked).key
    check materializationKey("", workspace,
      selector = lockedOther).key != m1.key
    check materializationKey("", workspace, selector = locked,
      nixpkgsRev = repeat('a', 40)).key != m1.key
    check toolIdentityCacheKey(consumer("", selector = lockedOther),
      tpmNix, pathValue = "") != toolIdentityCacheKey(artifact, tpmNix,
        pathValue = "")
    # Unlocked: a registry name, and a URL with a revision but no `narHash`.
    for unlocked in ["nixpkgs#hello",
        "github:NixOS/nixpkgs/0123456789abcdef0123456789abcdef01234567#hello"]:
      checkpoint(unlocked)
      check not isContentLockedNixSelector(unlocked)
      checkNeverServed("", workspace, unlocked)

  when not defined(windows):
    test "a selector Nix reads as a workspace path is never served from a predicted key":
      # Regression: the cache layers used to decide "remote" from the
      # selector text alone, so a fallback path in the workspace was
      # cached and served stale after it changed. ``github:o#x`` reads as
      # a remote URL, but Nix 2.34's fetcher rejects it (no repository)
      # and Nix then reads ``github:o`` as a path relative
      # to its working directory -- the workspace. With that entry present
      # every cache layer must re-evaluate; without it they stay cacheable.
      # Measured by the helper against real Nix in
      # tests/integration/test_nix_daemon_cache.py.
      #
      # Since campaign M19 deliverable 5a no unlocked selector is keyed by
      # its text, so the fallback no longer decides caching: the selector is
      # evaluated on every build with or without the entry, from the
      # workspace it is resolved against, and only its realisation is served
      # (`t_nix_selector_tool_is_keyed_by_its_derivation`). What remains to
      # pin here is that the classification still sees the fallback, and
      # that neither workspace serves a predicted key.
      const selector = "github:o#packages.x86_64-linux.default"
      let workspace = emptyWorkspace()
      defer: removeDir(workspace)
      let savedDir = getCurrentDir()
      setCurrentDir(workspace)
      defer: setCurrentDir(savedDir)
      let useDef = exprUse("", selector = selector)
      let store = workspace / ".store"

      # An empty workspace: nothing Nix could fall back to, and still not
      # keyed by its text, since the selector is not content-locked.
      check isMutableLocalNixSelectorText(selector) == false
      check not isMutableLocalNixSelector(selector, workspace)
      check requiresFreshNixEvaluation(selector, "", workspace)
      checkNeverServed("", workspace, selector)
      let remoteEdges = nixToolProvisioningEdges(useDef, store, workspace,
        allOutputs = true)
      check remoteEdges.actions.len == 2
      check not remoteEdges.actions[0].cacheable

      createDir(workspace / "github:o")
      writeFile(workspace / "github:o" / "flake.nix", "{ outputs = _: {}; }\n")
      check isMutableLocalNixSelector(selector, workspace)
      check requiresFreshNixEvaluation(selector, "", workspace)
      checkNeverServed("", workspace, selector)
      # The edge appends ``^*`` for every output; the evaluation drops it.
      let localEdges = nixToolProvisioningEdges(useDef, store, workspace,
        allOutputs = true)
      check localEdges.actions.len == 2
      check not localEdges.actions[0].cacheable
      # An unlocked selector's evaluation is identified with the workspace
      # it is resolved against, so the two workspaces never share one.
      let other = emptyWorkspace()
      defer: removeDir(other)
      let otherEdges = nixToolProvisioningEdges(useDef, store, other,
        allOutputs = true)
      check otherEdges.actions[0].id != localEdges.actions[0].id

    # ``nixAcquisitionPlan`` plans Nix only for a host Nix runs on.
    test "an expressionFile is evaluated every time and realised by drvPath":
      # The expression (no flake beside it) is evaluated by its own
      # `nix-eval` edge, which is never cacheable (Edge-Derived-Identities.md
      # §5.3 mode 2). The provision edge is its `nix-realise` edge (§5.2):
      # keyed by the `drvPath` the evaluation writes, never by the
      # expression or a file it imports, and cacheable as the store's
      # sandbox setting allows. Its key carries no nonce; the tool identity
      # and the materialization record above it are keyed by the receipt it
      # writes (`t_e2e_nix_tool_identity_binds_realised_output`). A selector
      # is evaluated and realised the same way (below).
      let project = makeProject()
      defer: removeDir(project)
      let store = project / "store"
      let sandboxed = some(NixRealiseSetting(systemSandbox: nsmTrue,
        clientSandbox: nsmTrue, daemonVersion: "measured"))
      let withExpression = nixToolProvisioningEdges(
        exprUse(toolExpr(project)), store, project,
        realiseSetting = sandboxed)
      check withExpression.actions.len == 2
      check withExpression.actions[0].argv[0] == NixEvalProvisionerName
      check not withExpression.actions[0].cacheable
      let realise = withExpression.actions[^1]
      check realise.cacheable
      check withExpression.actions[0].outputs[0] in realise.inputs
      check toolExpr(project) notin realise.inputs
      for imported in [project / "nix" / "nixpkgs.nix",
                       project / "nix" / "tool" / "package.json"]:
        check imported notin realise.inputs
      let again = nixToolProvisioningEdges(
        exprUse(toolExpr(project)), store, project,
        realiseSetting = sandboxed)
      check again.actions[^1].weakFingerprint == realise.weakFingerprint
      # Under `relaxed` no record is kept.
      let relaxed = nixToolProvisioningEdges(
        exprUse(toolExpr(project)), store, project,
        realiseSetting = some(NixRealiseSetting(systemSandbox: nsmRelaxed,
          clientSandbox: nsmTrue)))
      check not relaxed.actions[^1].cacheable
      # A selector takes the same pair (campaign M19 deliverable 5a): its own
      # `nix-eval` edge, never cacheable for an unlocked selector, and the
      # `nix-realise` edge of the `drvPath` it writes, as cacheable as the
      # expression's.
      let selectorOnly = nixToolProvisioningEdges(
        exprUse("", selector = "nixpkgs#hello"), store, project,
        realiseSetting = sandboxed)
      check selectorOnly.actions.len == 2
      check selectorOnly.actions[0].argv[0] == NixEvalProvisionerName
      check not selectorOnly.actions[0].cacheable
      check selectorOnly.actions[0].outputs[0] in
        selectorOnly.actions[^1].inputs
      check selectorOnly.actions[^1].cacheable
      # Each evaluation's realisation is its own record: a record found by
      # this fingerprint is judged on the files IT lists, so two evaluations
      # sharing one would answer each other.
      check selectorOnly.actions[^1].weakFingerprint !=
        realise.weakFingerprint

suite "every workspace expressionFile is keyed only by its realisation":

  proc stdlibExpressionFiles(): seq[string] =
    ## Every ``expressionFile = "..."`` literal in the stdlib package
    ## sources, resolved the way the DSL macro resolves it (against the
    ## declaring file's directory). Read from the SOURCE, independently of
    ## the macro.
    let packagesDir = currentSourcePath().parentDir.parentDir.parentDir /
      "libs" / "repro_dsl_stdlib" / "src" / "repro_dsl_stdlib" / "packages"
    for path in walkFiles(packagesDir / "*.nim"):
      for line in readFile(path).splitLines:
        let stripped = line.strip()
        if stripped.startsWith("expressionFile = \""):
          let value = stripped["expressionFile = \"".len .. ^1].split('"')[0]
          result.add(absolutePath(parentDir(path) / value))
    result.sort()

  proc norm(path: string): string =
    absolutePath(path).replace('\\', '/').toLowerAscii

  test "no stdlib expression is served before it is realised":
    let exprs = stdlibExpressionFiles()
    # `rustc` and `cargo` declare the same expression per release, so each
    # appears twice.
    check exprs.mapIt(it.parentDir.extractFilename) == @[
      "appimage-runtime-20251108", "appimagetool-1.9.1", "go-1.25.4",
      "python3-opentelemetry-1.34.0", "python3-with-modules-1.0.0",
      "rust-1.94.0", "rust-1.94.0", "rust-1.97.1", "rust-1.97.1",
      "rust-1.98.1", "rust-1.98.1", "stylus-0.64.0"]
    let workspace = emptyWorkspace()
    defer: removeDir(workspace)
    for expr in exprs:
      checkpoint(expr)
      check fileExists(expr)
      checkNeverServed(expr, workspace)

  test "the DSL resolves each stdlib expressionFile to the same file":
    var declared: seq[string] = @[]
    for pkg in registeredPackages():
      for nix in pkg.nixProvisioning:
        if nix.expressionFile.len > 0:
          declared.add(norm(nix.expressionFile))
    declared.sort()
    check declared == stdlibExpressionFiles().mapIt(norm(it))
