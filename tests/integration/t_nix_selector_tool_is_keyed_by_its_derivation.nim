## M19 deliverable 5a, `t_nix_selector_tool_is_keyed_by_its_derivation`
## (Edge-Derived-Identities.md §5.1, §5.3 and §5.4; campaign M7 open item
## (vii)).
##
## A Nix tool declared by a flake selector (`nixpkgs#…`, `<registry id>#…`,
## a flake URL) used to be realised by one edge keyed on the selector's TEXT.
## What a selector names is not in its text. An unlocked one resolves through
## the flake registry and the content of the flake it reaches. So a registry
## that points elsewhere, or a flake that changed, was served the previous
## realisation. Now a selector goes through the same pair an expression
## file does:
##   * a `nix-eval` edge writes the selector's derivation path, and the
##     outputs a realisation of it takes. It runs on every build: a `narHash`
##     on the reference fixes the flake's own tree, not the inputs it may
##     leave unlocked, so nothing keys it;
##   * the `nix-realise` edge is keyed by that derivation path and those
##     outputs.
##
## What is asserted, against this host's Nix:
##   * a registry alias pointed at another flake is realised again, from the
##     other flake, under the same selector text;
##   * editing the flake a selector reaches is realised again;
##   * one `.#…` selector resolved from two workspaces into one tool store is
##     realised from each: a realisation is keyed by WHICH evaluation's files
##     it reads, not only by their content;
##   * with nothing changed, the evaluation runs again and the realisation is
##     served from the action cache;
##   * a reference with a `narHash` is evaluated on every build too, and its
##     realisation equals the alias's; only a pinned nixpkgs reference is
##     content-locked by its text;
##   * a selector realises the outputs `nix build` would (here `out`, not a
##     `doc` output), or exactly the ones its `^…` names;
##   * every derivation path the evaluation wrote equals the one `nix` reports
##     for the selector.
##
## The falsifier this test names: keying the realisation by the selector's
## text instead of the derivation path serves the repointed selector, and the
## edited flake, the first output.
##
## MOCK POLICY -- NO MOCKS. The tool is realised through the real
## provisioning engine, the real Nix helper (`tools/reprobuild-nix-daemon`)
## and the host's Nix daemon. The flakes are local directories whose only
## input is nixpkgs, locked at the stdlib's canonical revision, which the
## host's store already holds, so nothing is fetched from the network. The
## registry is a file named by `NIX_CONFIG`, the configuration a request
## carries to Nix. A private helper is started for this test (its socket is
## keyed by `USER`) and stopped through its socket at the end, never by
## pattern.

import std/[json, os, osproc, strutils, tempfiles, unittest]

import repro_build_engine
import repro_cli_support
import repro_core/nix_evaluation_policy
import repro_interface_artifacts
import repro_test_support
import repro_test_support/owned_processes
import repro_test_support/reasoned_skip
import repro_tool_profiles

const
  StdlibNixRel = "libs/repro_dsl_stdlib/src/repro_dsl_stdlib/packages/nix"
  LockSource = "appimagetool-1.9.1/flake.lock"
    ## A stdlib flake's lock: nixpkgs at the canonical revision.
  LinuxOnlyReason = "[platform N/A] M19's gates are specified on Linux"
  NoNixReason = "[host N/A] no nix on PATH; the edges run the host's Nix"
  Alias = "m19sel"
  Executable = "bin/sel-tool"

proc findRepoRoot(): string =
  var dir = parentDir(currentSourcePath())
  while dir.len > 1:
    if fileExists(dir / "repro.nim") and dirExists(dir / StdlibNixRel):
      return dir
    dir = parentDir(dir)
  raise newException(IOError, "cannot locate the reprobuild repo root")

proc setMarker(dir, marker: string) =
  writeFile(dir / "marker.nix",
    "\"" & marker & "-" & $getCurrentProcessId() & "\"\n")

proc writeFlake(dir, marker: string) =
  ## A flake whose default package is a script printing `marker`, read from
  ## `marker.nix` inside the flake so that editing it moves the derivation.
  createDir(dir)
  copyFile(findRepoRoot() / StdlibNixRel / LockSource, dir / "flake.lock")
  writeFile(dir / "flake.nix", """
{
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/addf7cf5f383a3101ecfba091b98d0a1263dc9b8";
  outputs = { self, nixpkgs }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system:
        f (import nixpkgs { inherit system; config = { }; overlays = [ ]; }));
      marker = import ./marker.nix;
    in {
      packages = forAllSystems (pkgs: {
        default = pkgs.runCommand "repro-t-sel-${marker}" { } ''
          mkdir -p $out/bin
          printf '#!/bin/sh\necho ${marker}\n' > $out/bin/sel-tool
          chmod +x $out/bin/sel-tool
        '';
        # Two outputs; `meta.outputsToInstall` is `[ "out" ]`, so a plain
        # `nix build` realises `out` alone.
        multi = pkgs.runCommand "repro-t-sel-multi-${marker}"
          { outputs = [ "out" "doc" ]; } ''
          mkdir -p $out/bin $doc
          printf '#!/bin/sh\necho ${marker}\n' > $out/bin/sel-tool
          chmod +x $out/bin/sel-tool
          echo doc > $doc/README
        '';
      });
    };
}
""")
  setMarker(dir, marker)

proc pointRegistry(registry, flakeDir: string) =
  ## The registry `NIX_CONFIG` names, mapping `Alias` to `flakeDir`.
  writeFile(registry, $(%*{"version": 2, "flakes": [{
    "from": {"type": "indirect", "id": Alias},
    "to": {"type": "path", "path": flakeDir}}]}))

proc toolUse(selector: string): InterfaceToolUse =
  InterfaceToolUse(rawConstraint: "selTool", packageSelector: "selTool",
    executableName: "sel-tool",
    nixProvisioning: @[InterfaceNixProvisioning(packageName: "selTool",
      selector: selector, executablePath: Executable)])

proc lockedRef(flakeDir: string): string =
  ## `path:<flakeDir>?narHash=<SRI>`: the flake locked by its content, as
  ## `nix flake metadata` reports it.
  let (output, code) = execCmdEx(quoteShellCommand(["nix",
    "--extra-experimental-features", "nix-command flakes", "flake",
    "metadata", "--json", "path:" & flakeDir]))
  doAssert code == 0, "nix flake metadata failed: " & output
  let start = output.find('{')
  let narHash = parseJson(output[start .. ^1])["locked"]["narHash"].getStr()
  doAssert narHash.startsWith("sha256-")
  "path:" & flakeDir & "?narHash=" & narHash

proc nixDrvPath(selector, cwd: string): string =
  ## The derivation path `nix` reports for `selector`, run from `cwd` with
  ## this process's Nix configuration.
  let (output, code) = execCmdEx(quoteShellCommand(["nix",
    "--extra-experimental-features", "nix-command flakes", "path-info",
    "--derivation", selector]), workingDir = cwd)
  doAssert code == 0, "nix path-info --derivation failed: " & output
  output.strip().splitLines()[^1]

type Realised = object
  storePath: string
  outputs: seq[string]
    ## Every store path the receipt names, the executable's output first.
  drvPath: string
  evalDecision: CacheDecision
  evalLaunched: bool
  realiseDecision: CacheDecision
  ran: int

proc realise(selector, store, workspace: string): Realised =
  ## Runs `selector`'s provisioning edges in `store`, and reports what was
  ## realised and how the evaluation and the realisation were decided.
  let edges = nixToolProvisioningEdges(toolUse(selector), store, workspace)
  # The evaluation before the realisation, which is last. (A single edge is
  # the selector-keyed shape this deliverable replaces: it is run as it is,
  # so a failure shows what it realised, not that the shape differs.)
  checkpoint "edges: " & $edges.actions.len
  let run = runProvisioningEdges(edges, store)
  for item in run.results:
    if item.status notin {asSucceeded, asCacheHit, asUpToDate}:
      echo "edge failed: ", item.id, ": ", item.reason, "\n", item.stderr
    require item.status in {asSucceeded, asCacheHit, asUpToDate}
    if item.launched:
      inc result.ran
    if edges.actions.len >= 2 and item.id == edges.actions[^2].id:
      result.evalDecision = item.cacheDecision
      result.evalLaunched = item.launched
    if item.id == edges.rootId:
      result.realiseDecision = item.cacheDecision
      # A withheld record says why, so a later miss is attributable.
      if item.cachePublishSkipReason.len > 0:
        checkpoint "realisation's publish skip: " &
          item.cachePublishSkipReason
  let receipt = readFile(edges.rootReceipt)
  for line in receipt.splitLines():
    if line.strip().len > 0:
      result.outputs.add(line.split(' ')[0])
  result.storePath = result.outputs[0]
  # The realisation's first input is the derivation-path file its evaluation
  # wrote; a selector-keyed edge has none.
  let realiseInputs = edges.actions[^1].inputs
  if edges.actions.len >= 2 and realiseInputs.len > 0 and
      fileExists(realiseInputs[0]):
    result.drvPath = readFile(realiseInputs[0]).strip()

proc prints(r: Realised): string =
  execProcess(r.storePath / Executable).strip()


# A Nix tool's realisation is the graph helper image's `internal
# nix-realise` process, run under the monitor the engine names; both sit
# beside the graph-built engine, which this process therefore names as the
# running one.
discard useGraphBuiltEngine()

suite "a Nix selector tool is keyed by its derivation, not its text":
  var root, workspace, store, registry, flakeA, flakeB: string
  var savedConfig, savedUser: string

  setup:
    root = createTempDir("repro-t-sel-", "")
    workspace = root / "workspace"
    store = root / "tool-store"
    registry = root / "registry.json"
    flakeA = root / "flake-a"
    flakeB = root / "flake-b"
    createDir(workspace)
    savedConfig = getEnv("NIX_CONFIG")
    savedUser = getEnv("USER")
    putEnv("NIX_CONFIG", "flake-registry = " & registry)
    putEnv("USER", "repro-t-sel-" & $getCurrentProcessId())
    putEnv("REPROBUILD_NIX_DAEMON_BIN", findRepoRoot() / "tools" /
      "reprobuild-nix-daemon" / "reprobuild-nix-daemon")

  teardown:
    when not defined(windows):
      discard stopUnixSocketServer(nixDaemonSocketPath(nixDaemonHelperKey(
        getEnv("REPROBUILD_NIX_DAEMON_BIN"))))
    if savedConfig.len > 0: putEnv("NIX_CONFIG", savedConfig)
    else: delEnv("NIX_CONFIG")
    putEnv("USER", savedUser)
    removeDir(root)

  test "a registry alias pointed at another flake is realised again":
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if findExe("nix").len == 0:
        skip(NoNixReason)
      else:
        writeFlake(flakeA, "a")
        writeFlake(flakeB, "b")
        pointRegistry(registry, flakeA)
        let selector = Alias & "#default"
        let first = realise(selector, store, workspace)
        check prints(first).startsWith("a-")
        check first.drvPath == nixDrvPath(selector, workspace)
        # The same selector text, the alias now pointing at the other flake.
        pointRegistry(registry, flakeB)
        let second = realise(selector, store, workspace)
        checkpoint "first=" & first.storePath & " second=" & second.storePath
        check second.drvPath != first.drvPath
        check second.drvPath == nixDrvPath(selector, workspace)
        check second.storePath != first.storePath
        check prints(second).startsWith("b-")

  test "editing the flake a selector reaches is realised again":
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if findExe("nix").len == 0:
        skip(NoNixReason)
      else:
        writeFlake(flakeA, "first")
        pointRegistry(registry, flakeA)
        let selector = Alias & "#default"
        let first = realise(selector, store, workspace)
        check prints(first).startsWith("first-")
        setMarker(flakeA, "edited")
        let second = realise(selector, store, workspace)
        check second.drvPath != first.drvPath
        check second.storePath != first.storePath
        check prints(second).startsWith("edited-")

  test "one selector from two workspaces is realised from each":
    # `.#default` names the flake of the workspace it is resolved from, so
    # the same text from two workspaces, into one tool store, is two
    # evaluations; neither realisation may answer for the other.
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if findExe("nix").len == 0:
        skip(NoNixReason)
      else:
        writeFlake(flakeA, "from-a")
        writeFlake(flakeB, "from-b")
        let fromA = realise(".#default", store, flakeA)
        let fromB = realise(".#default", store, flakeB)
        checkpoint "a=" & fromA.storePath & " b=" & fromB.storePath
        check prints(fromA).startsWith("from-a-")
        check fromB.drvPath != fromA.drvPath
        check fromB.storePath != fromA.storePath
        check prints(fromB).startsWith("from-b-")

  test "nothing changed: evaluated again, and the realisation is served":
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if findExe("nix").len == 0:
        skip(NoNixReason)
      else:
        writeFlake(flakeA, "same")
        pointRegistry(registry, flakeA)
        let selector = Alias & "#default"
        let first = realise(selector, store, workspace)
        check first.realiseDecision != cdHit
        let second = realise(selector, store, workspace)
        check second.storePath == first.storePath
        check second.drvPath == first.drvPath
        # A selector is evaluated on every build.
        check second.evalLaunched
        check second.evalDecision != cdHit
        check second.realiseDecision == cdHit

  test "a reference with a narHash is evaluated on every build too":
    # A `narHash` fixes the flake's own tree, not the inputs it may leave
    # unlocked, so only a pinned nixpkgs reference keeps a predicted key.
    check not isContentLockedNixSelector("path:/x?narHash=sha256-AAAA#tool")
    check not isContentLockedNixSelector("nixpkgs?narHash=sha256-AAAA#hello")
    check not isContentLockedNixSelector(
      "github:NixOS/nixpkgs/0123456789abcdef0123456789abcdef01234567#hello")
    check isContentLockedNixSelector("github:NixOS/nixpkgs/" &
      "0123456789abcdef0123456789abcdef01234567?narHash=sha256-AAAA#hello")
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if findExe("nix").len == 0:
        skip(NoNixReason)
      else:
        writeFlake(flakeA, "locked")
        pointRegistry(registry, flakeA)
        let locked = lockedRef(flakeA) & "#default"
        let first = realise(locked, store, workspace)
        check prints(first).startsWith("locked-")
        check first.drvPath == nixDrvPath(locked, workspace)
        let second = realise(locked, store, workspace)
        check second.evalLaunched
        check second.evalDecision != cdHit
        check second.realiseDecision == cdHit
        check second.storePath == first.storePath
        # The same flake through the alias: the same derivation, so the
        # same realisation.
        let viaAlias = realise(Alias & "#default", store, workspace)
        check viaAlias.drvPath == first.drvPath
        check viaAlias.storePath == first.storePath

  test "a selector realises the outputs `nix build` would, or the ones it names":
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if findExe("nix").len == 0:
        skip(NoNixReason)
      else:
        writeFlake(flakeA, "outputs")
        pointRegistry(registry, flakeA)
        # No specification: `meta.outputsToInstall`, here `out` alone. A
        # `doc` output must not join the tool's realisation.
        let plain = realise(Alias & "#multi", store, workspace)
        checkpoint "plain: " & $plain.outputs
        check plain.outputs.len == 1
        check not plain.outputs[0].endsWith("-doc")
        check prints(plain).startsWith("outputs-")
        # Every output, when the selector asks for them.
        let every = realise(Alias & "#multi^*", store, workspace)
        checkpoint "every: " & $every.outputs
        check every.outputs.len == 2
        check every.drvPath == plain.drvPath
        var hasDoc = false
        for path in every.outputs:
          if path.endsWith("-doc"):
            hasDoc = true
        check hasDoc
        # One named output.
        let named = realise(Alias & "#multi^doc", store, workspace)
        check named.outputs.len == 1
        check named.outputs[0].endsWith("-doc")
