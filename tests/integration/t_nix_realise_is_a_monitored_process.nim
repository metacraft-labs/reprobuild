## M19 deliverable 5b, `t_nix_realise_is_a_monitored_process`
## (Edge-Derived-Identities.md §5.4, the amendment "5b, the realisation as a
## monitored process, and the Nix daemon's builds", approved by the operator
## on 2026-12-02).
##
## A Nix tool's realisation used to be a built-in that asked the `"nix"`
## helper over a socket, so nothing it did was observed. It is now a
## process: the graph helper image's `internal nix-realise`, which runs
## `nix build` for the derivation its evaluation wrote, then writes the
## receipt (each output with the NAR hash the store holds). That process runs
## under the monitor. It talks to the Nix daemon, and the daemon builds. The
## connection is trusted under a §Class 3 branch of its own ("a sandboxed
## derivation build, named by its derivation path in the key"), exactly
## when the store's realisation policy keeps a record:
##   * `sandbox = true`: the record is kept, is not host-bound, and may be
##     published (the operator's decision of 2026-12-02). It is not
##     published yet: the Nix client reads its system configuration, which
##     is under no logical root, so the record has no portable fingerprint
##     (`t_nix_realise_unsandboxed_not_publishable` asserts that state);
##   * `sandbox = false`: the record is kept, host-bound (the operator's
##     option (A));
##   * `relaxed`, or impure derivations: no record.
##
## What is asserted, against this host's Nix:
##   * the realisation is a monitored process. Its capture is graded, no loss
##     is left on it, and the record is kept: a second run is a cache hit;
##   * with the sandbox off, the record is kept and host-bound;
##   * under `relaxed`, no record is kept: a second run realises again;
##   * the receipt names every realised output with the NAR hash `nix
##     path-info` reports, the executable's output first.
##
## The falsifier, as the spec states it ("trusting the endpoint whatever
## the sandbox setting keeps a `relaxed` realisation's record"), is a case
## of its own: an edge built under `sandbox = true` and graded while the
## host's Nix reads `relaxed`, or `false`, grades the connection as a loss
## and keeps no record. A sandboxed realisation's daemon connection with the
## trust removed grades the same way (measured by mutation).
##
## MOCK POLICY -- NO MOCKS. The edges run through the real engine with the
## real monitor (the graph-built `repro` driver and shim), the real graph
## helper image beside the graph-built engine, and the host's Nix daemon.
## Only the store's sandbox SETTING is passed to the edge constructor, as the
## existing realisation tests pass it: one host's daemon has one setting,
## and the three policies are what is under test. Every case realises the
## same sandboxed build either way.

import std/[json, options, os, osproc, strutils, tempfiles, unittest]

import repro_build_engine
import repro_core/edge_determinism
import repro_core/nix_realise
import repro_core/nix_receipt
import repro_core/nix_store_roots
import repro_dev_env_engine
import repro_interface_artifacts
import repro_test_support
import repro_test_support/reasoned_skip
import repro_tool_profiles

const
  StdlibNixRel = "libs/repro_dsl_stdlib/src/repro_dsl_stdlib/packages/nix"
  LockSource = "appimagetool-1.9.1/flake.lock"
  LinuxOnlyReason = "[platform N/A] M19's gates are specified on Linux"
  NoNixReason = "[host N/A] no nix on PATH; the edges run the host's Nix"
  Executable = "bin/real-tool"

proc findRepoRoot(): string =
  var dir = parentDir(currentSourcePath())
  while dir.len > 1:
    if fileExists(dir / "repro.nim") and dirExists(dir / StdlibNixRel):
      return dir
    dir = parentDir(dir)
  raise newException(IOError, "cannot locate the reprobuild repo root")

let RepoRoot = findRepoRoot()

proc writeFlake(dir, marker: string) =
  ## A flake whose default package is a script printing `marker`, with a
  ## second output, so the receipt's order and NAR hashes are exercised.
  createDir(dir)
  copyFile(RepoRoot / StdlibNixRel / LockSource, dir / "flake.lock")
  writeFile(dir / "flake.nix", """
{
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/addf7cf5f383a3101ecfba091b98d0a1263dc9b8";
  outputs = { self, nixpkgs }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system:
        f (import nixpkgs { inherit system; config = { }; overlays = [ ]; }));
    in {
      packages = forAllSystems (pkgs: {
        default = pkgs.runCommand "repro-t-realise-MARKER"
          { outputs = [ "out" "doc" ]; } ''
          mkdir -p $out/bin $doc
          printf '#!/bin/sh\necho MARKER\n' > $out/bin/real-tool
          chmod +x $out/bin/real-tool
          echo doc > $doc/README
        '';
      });
    };
}
""".replace("MARKER", marker & "-" & $getCurrentProcessId()))

proc toolUse(): InterfaceToolUse =
  InterfaceToolUse(rawConstraint: "realTool", packageSelector: "realTool",
    executableName: "real-tool",
    nixProvisioning: @[InterfaceNixProvisioning(packageName: "realTool",
      # Both outputs, so the receipt names two.
      selector: ".#default^*", executablePath: Executable)])

var monitorReady = false
var tools: MonitorTools

proc monitoredConfig(cacheRoot: string): BuildEngineConfig =
  ## The engine as a build runs it, with the real monitor.
  if not monitorReady:
    tools = prepareMonitorTools(RepoRoot,
      RepoRoot / "build" / "test-monitor-nixrealise", "nixrealise-monitor")
    putEnv("REPRO_MONITOR_SHIM_LIB", tools.shim)
    monitorReady = true
  result = defaultBuildEngineConfig(cacheRoot)
  result.bypassRunQuota = true
  result.fallbackToRunQuotaBypass = true
  result.maxParallelism = 1'u32
  result.monitorCliPath = tools.monitorCliPath
  result.monitorCliArgs = tools.monitorCliArgs

proc setting(system: NixSandboxMode): NixRealiseSetting =
  NixRealiseSetting(systemSandbox: system, clientSandbox: system,
    daemonVersion: "measured")

type Ran = object
  realise: ActionResult
  edge: BuildAction
  receipt: string

proc run(flake, store, cacheRoot: string; sandbox: NixSandboxMode): Ran =
  ## Builds the tool's edges for `sandbox` and runs them through the
  ## monitored engine.
  let edges = nixToolProvisioningEdges(toolUse(), store, flake,
    realiseSetting = some(setting(sandbox)))
  result = Ran(edge: edges.actions[^1])
  registerNixEvaluationProvisioners()
  let built = runBuild(graph(edges.actions), monitoredConfig(cacheRoot))
  for item in built.results:
    if item.status notin {asSucceeded, asCacheHit, asUpToDate}:
      echo "edge ", item.id, ": ", item.status, " ", item.reason, "\n",
        item.stderr
    require item.status in {asSucceeded, asCacheHit, asUpToDate}
    if item.id == edges.rootId:
      result.realise = item
  result.receipt = readFile(edges.rootReceipt)

proc pathInfoNarHashes(paths: seq[string]): seq[(string, string)] =
  ## `nix path-info --json` for `paths`: each with the NAR hash this store
  ## holds.
  let (output, code) = execCmdEx(quoteShellCommand(@["nix",
    "--extra-experimental-features", "nix-command", "path-info", "--json"] &
    paths))
  doAssert code == 0, output
  let node = parseJson(output[output.find({'{', '['}) .. ^1])
  if node.kind == JArray:
    for item in node:
      result.add((item["path"].getStr(), item["narHash"].getStr()))
  else:
    for path, info in node:
      result.add((path, info["narHash"].getStr()))

suite "a Nix realisation is a monitored process":
  var root, flake, store, cacheRoot: string
  var savedCli: string

  setup:
    root = createTempDir("repro-t-realise-", "")
    flake = root / "flake"
    store = root / "tool-store"
    cacheRoot = root / "cache"
    savedCli = getEnv("REPRO_PUBLIC_CLI_PATH")
    # The edge's process is the graph helper image beside this engine.
    discard useGraphBuiltEngine()

  teardown:
    if savedCli.len > 0: putEnv("REPRO_PUBLIC_CLI_PATH", savedCli)
    else: delEnv("REPRO_PUBLIC_CLI_PATH")
    removeDir(root)

  test "sandboxed: a monitored process, trusted, and its record kept":
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if findExe("nix").len == 0:
        skip(NoNixReason)
      else:
        writeFlake(flake, "sandboxed")
        let first = run(flake, store, cacheRoot, nsmTrue)
        check first.edge.kind == bakProcess
        check first.realise.launched
        check evcMonitorCapture in first.realise.evidence.evidenceProvenance
        checkpoint first.realise.evidence.diagnostics.join("\n")
        # The capture names the Nix process: its image is among what the
        # monitored realisation read.
        let nixPackage = parentDir(parentDir(hostNixExecutable()))
        var readNix = false
        for path in first.realise.evidence.monitorReads.paths:
          if path.startsWith(nixPackage & "/"):
            readNix = true
        check readNix
        # A capture with a loss on it is withheld, and says so here.
        check first.realise.cachePublishSkipReason == ""
        check first.edge.determinism.isNone
        # The receipt: every output, each with the NAR hash the store holds,
        # the executable's output first.
        let entries = parseNixReceipt(first.receipt)
        check entries.len == 2
        check nixReceiptBindsEveryOutput(entries)
        if entries.len == 2:
          check fileExists(entries[0].storePath / Executable)
          var named: seq[string]
          for entry in entries:
            named.add(entry.storePath)
          for (path, narHash) in pathInfoNarHashes(named):
            for entry in entries:
              if entry.storePath == path:
                check entry.narHash == narHash
        # Kept: the second run is served.
        let second = run(flake, store, cacheRoot, nsmTrue)
        check second.realise.cacheDecision == cdHit
        check not second.realise.launched
        check second.receipt == first.receipt

  test "a dev-env activation's realisation writes the receipt it declares":
    # The dev-env runs a tool's edges as nodes of its own graph, into its
    # own tool store, with the receipt at the standard path there
    # (`devEnvNixProvisioningActions`; Edge-Derived-Identities.md §5.4, the
    # amendment "5c-ii, item 4"). As a process, the realisation writes the
    # receipt its argv names, so the argv must name that declared output:
    # otherwise the declared receipt is never written, and the engine,
    # which trusts the daemon connection only for the exact argv of the
    # edge's one output, grades the capture as a loss.
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if findExe("nix").len == 0:
        skip(NoNixReason)
      else:
        writeFlake(flake, "dev-env")
        let outDir = root / "dev-env"
        let actions = devEnvNixProvisioningActions([toolUse()], tpmNix,
          outDir, flake, projectRoot = flake)
        var at = -1
        for i, action in actions:
          if action.kind == bakProcess and "nix-realise" in action.argv:
            at = i
        require at >= 0
        let edge = actions[at]
        require edge.outputs.len == 1
        check ("--receipt=" & edge.outputs[0]) in edge.argv
        # The standard receipt path, in the activation's store.
        check edge.outputs[0].startsWith(
          outDir / "tool-store" / "provisioning" / "receipts" /
            "nix-tool-provision.")
        proc once(): ActionResult =
          registerNixEvaluationProvisioners()
          let built = runBuild(graph(actions), monitoredConfig(cacheRoot))
          for item in built.results:
            if item.id == edge.id:
              result = item
            elif item.status notin {asSucceeded, asCacheHit, asUpToDate}:
              checkpoint "edge " & item.id & ": " & $item.status & " " &
                item.reason
        let first = once()
        checkpoint first.reason & "\n" & first.stderr
        checkpoint first.evidence.diagnostics.join("\n")
        check first.status == asSucceeded
        check fileExists(edge.outputs[0])
        if fileExists(edge.outputs[0]):
          let entries = parseNixReceipt(readFile(edge.outputs[0]))
          check entries.len == 2
          check nixReceiptBindsEveryOutput(entries)
        # Trusted, so the record is kept, and the next activation is served.
        check first.cachePublishSkipReason == ""
        let second = once()
        check second.cacheDecision == cdHit
        check not second.launched

  test "sandbox off: the record is kept, host-bound":
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if findExe("nix").len == 0:
        skip(NoNixReason)
      else:
        writeFlake(flake, "unsandboxed")
        let first = run(flake, store, cacheRoot, nsmFalse)
        check first.edge.kind == bakProcess
        check first.edge.determinism == some(edHostBound)
        check evcMonitorCapture in first.realise.evidence.evidenceProvenance
        check first.realise.cachePublishSkipReason == ""
        let second = run(flake, store, cacheRoot, nsmFalse)
        check second.realise.cacheDecision == cdHit
        check not second.realise.launched

  test "falsifier: an edge built sandboxed is not trusted under another " &
      "setting":
    # The spec's falsifier: trusting the daemon connection whatever the
    # sandbox setting would keep a `relaxed` realisation's record. The edge
    # is built under `sandbox = true` (so it is cacheable and not
    # host-bound), and the host's Nix is then read under another setting
    # when the capture is graded (`NIX_CONFIG`, which the setting reading
    # keys on). The connection must grade as a loss, and no record be kept.
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if findExe("nix").len == 0:
        skip(NoNixReason)
      else:
        let had = existsEnv("NIX_CONFIG")
        let saved = getEnv("NIX_CONFIG")
        defer:
          if had: putEnv("NIX_CONFIG", saved)
          else: delEnv("NIX_CONFIG")
        for (marker, config) in [("live-relaxed", "sandbox = relaxed"),
                                 ("live-unsandboxed", "sandbox = false")]:
          checkpoint config
          writeFlake(flake, marker)
          if had: putEnv("NIX_CONFIG", saved)
          else: delEnv("NIX_CONFIG")
          let edges = nixToolProvisioningEdges(toolUse(), store, flake,
            realiseSetting = some(setting(nsmTrue)))
          check edges.actions[^1].cacheable
          check edges.actions[^1].determinism.isNone
          putEnv("NIX_CONFIG", config)
          let first = run(flake, store, cacheRoot, nsmTrue)
          checkpoint first.realise.cachePublishSkipReason
          check "monitor-loss" in first.realise.cachePublishSkipReason
          let second = run(flake, store, cacheRoot, nsmTrue)
          check second.realise.launched
          check second.realise.cacheDecision != cdHit

  test "relaxed: no record is kept":
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if findExe("nix").len == 0:
        skip(NoNixReason)
      else:
        writeFlake(flake, "relaxed")
        let first = run(flake, store, cacheRoot, nsmRelaxed)
        check first.edge.kind == bakProcess
        check not first.edge.cacheable
        let second = run(flake, store, cacheRoot, nsmRelaxed)
        check second.realise.launched
        check second.realise.cacheDecision != cdHit
        check second.receipt == first.receipt
