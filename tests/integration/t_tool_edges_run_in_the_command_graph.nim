## M19 deliverable 5, part 5c-i, `t_tool_edges_run_in_the_command_graph`
## (Edge-Derived-Identities.md §5.4, the amendment "5c, the plan", items 2,
## 3 and 6).
##
## A `repro build` resolves the identity of every tool its targets use
## before it lowers the graph, because lowering consumes it: the
## executable's directory goes on an action's `PATH`, the tool's profile
## fingerprint into its key, and the resolved identity into the
## lowered-graph cache key. A Nix tool's identity is computed from what its
## `nix-eval` and `nix-realise` edges produce. Those edges used to run in a
## private nested engine run per tool, configured on its own: RunQuota
## bypassed, one action at a time, its trace dropped, its records in a cache
## of its own under the tool store. And the lookup key of the tool-identity
## cache was computed by realising the tool again.
##
## What this test asserts, through the real `repro build`:
##   * the tool's edges run in ONE graph of the command, the bootstrap tool
##     graph, under the command's own engine configuration: the build report
##     lists them (`toolProvisioningActions`) with the command's trace
##     (`toolProvisioningTrace`) and the same RunQuota backend as the
##     command's other actions;
##   * no private provisioning run starts: the private run's action cache
##     (`<tool store>/provisioning/cache`) never holds a record, in the cold
##     build or the warm one;
##   * nothing is realised while a cache key is computed: the warm build
##     launches neither edge's process again, and the private cache stays
##     empty (re-realising for a key went through that private run);
##   * the identity is the one the tool's receipt names: the action ran the
##     executable in the receipt's first output, and the warm build wrote no
##     tool-identity record under another key, so the identity and the key
##     did not move between the builds.
##
## MOCK POLICY -- NO MOCKS. The real graph-built `repro` builds a real recipe
## whose one Nix tool is a real expression, evaluated and realised by the
## host's Nix. Every other tool comes from PATH (`--tool-provisioning=path`,
## with a per-tool override naming the Nix one), so the test realises one
## small derivation of its own.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[json, os, osproc, strutils, tempfiles, unittest]

import repro_core/nix_receipt
import repro_tool_profiles
import repro_test_support/reasoned_skip

const
  StdlibNixRel = "libs/repro_dsl_stdlib/src/repro_dsl_stdlib/packages/nix"
  LinuxOnlyReason = "[platform N/A] M19's gates are specified on Linux"
  NoNixReason = "[host N/A] no nix on PATH; the tool is realised by Nix"

proc repoRoot(): string =
  currentSourcePath().parentDir.parentDir.parentDir

let reproBin = getEnv("REPROBUILD_REPRO",
  repoRoot() / "build" / "bin" / addFileExt("repro", ExeExt))

const Recipe = """
import repro_project_dsl
import repro_dsl_stdlib/packages/sh

package toolGraphProbe:
  uses:
    "sh"
    "mkdir"
    "realTool"

  build:
    let ran = shell(
      command = "mkdir -p build && real-tool > build/ran.txt",
      actionId = "tool-graph.ran",
      extraOutputs = @["build/ran.txt"])
    discard target("ran", ran)

package realTool:
  provisioning:
    nixPackage "realTool", executablePath = "bin/real-tool",
      expressionFile = "ci/real-tool.nix",
      lockIdentity = "tool-graph-probe-real-tool"
"""

proc expressionText(marker: string): string =
  ## A tool that prints the marker and the path it was run from, so the
  ## action's output names the executable the identity resolved.
  "let pkgs = import " & repoRoot() / StdlibNixRel / "nixpkgs.nix" &
    "; in pkgs.runCommand \"repro-t-tool-graph-" & marker & "\" { } ''\n" &
    "  mkdir -p $out/bin\n" &
    "  printf '#!/bin/sh\\necho " & marker & " \"$0\"\\n' > $out/bin/real-tool\n" &
    "  chmod +x $out/bin/real-tool\n''\n"

proc build(project, actionCacheRoot: string): tuple[output: string;
    exitCode: int] =
  ## One `repro build` of the probe, as a developer runs it: the command's
  ## own RunQuota configuration, no daemon (so this process's environment
  ## is the build's), and the report written.
  execCmdEx(quoteShellCommand([reproBin, "build", "ran",
    "--tool-provisioning=path", "--tool-provisioning-for=realTool=nix",
    "--daemon=off", "--progress=quiet", "--log=quiet",
    "--action-cache-root=" & actionCacheRoot, "--write-report"]),
    workingDir = project)

proc report(project: string): JsonNode =
  parseFile(project / ".repro" / "build" / "repro" / "build-report.json")

proc isEval(item: JsonNode): bool =
  item{"id"}.getStr().startsWith("nix-eval.")

proc isRealise(item: JsonNode): bool =
  ## The recipe's tool's realisation. Not the compilers that compile the
  ## recipe: their bootstrap graph runs before this one, through the same
  ## runner, and the report lists its edges too.
  let id = item{"id"}.getStr()
  id.startsWith("nix-tool-provision.") and
    not id.startsWith("nix-tool-provision.gcc.") and
    not id.startsWith("nix-tool-provision.nim.")

proc toolItems(report: JsonNode): seq[JsonNode] =
  ## The Nix tool's two edges (its `nix-eval` and its `nix-realise`) among
  ## the bootstrap tool graph's actions.
  for item in report{"toolProvisioningActions"}.getElems():
    if item.isEval or item.isRealise:
      result.add(item)

proc identityRecords(project: string): seq[(string, seq[string])] =
  ## The tool-identity cache's keyed records: each one's name (the key it
  ## was looked up under, which binds the realised identity) and, decoded,
  ## what identifies each tool in it (selector, resolved executable, its
  ## content digest, the profile fingerprint). Not the raw bytes: a cache
  ## hit refreshes the record's evidence stamp in place.
  let dir = project / ".repro" / "build" / "repro" / "tool-identity-cache"
  if dirExists(dir):
    for path in walkDirRec(dir, yieldFilter = {pcFile}):
      if not path.endsWith(".rbtp"):
        continue
      var tools: seq[string]
      for profile in readPathOnlyBuildIdentity(path).profiles:
        tools.add(profile.packageSelector & " " &
          profile.resolvedExecutablePath & " " &
          profile.resolvedExecutableDigest & " " &
          $profile.profileFingerprint)
      result.add((path.extractFilename, tools))

proc privateRunRecords(project: string): seq[string] =
  ## Every file in a private provisioning run's action cache
  ## (`<tool store>/provisioning/cache`), wherever the tool store is.
  for path in walkDirRec(project / ".repro", yieldFilter = {pcFile}):
    if "/provisioning/cache/" in path:
      result.add(path)

const FlakeRecipe = """
import repro_project_dsl
import repro_dsl_stdlib/packages/sh

package toolGraphProbe:
  uses:
    "sh"
    "mkdir"
    "splitTool"

  build:
    let ran = shell(
      command = "mkdir -p build && split-tool > build/ran.txt",
      actionId = "tool-graph.ran",
      extraOutputs = @["build/ran.txt"])
    discard target("ran", ran)

package splitTool:
  provisioning:
    nixPackage ".#default", executablePath = "bin/split-tool",
      lockIdentity = "tool-graph-probe-split-tool"
"""

proc splitFlakeText(marker: string): string =
  ## A local flake whose executable is in its `bin` output, which is not
  ## among the outputs `nix build` realises by default (`outputsToInstall`
  ## names `out`): its resolution realises every output after the default
  ## ones did not hold the executable.
  """
{
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/addf7cf5f383a3101ecfba091b98d0a1263dc9b8";
  outputs = { self, nixpkgs }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system:
        f (import nixpkgs { inherit system; config = { }; overlays = [ ]; }));
    in {
      packages = forAllSystems (pkgs: {
        default = (pkgs.runCommand "repro-t-split-MARKER"
          { outputs = [ "out" "bin" ]; } ''
          mkdir -p $out $bin/bin
          echo out > $out/README
          printf '#!/bin/sh\necho MARKER\n' > $bin/bin/split-tool
          chmod +x $bin/bin/split-tool
        '').overrideAttrs (old: {
          meta = (old.meta or { }) // { outputsToInstall = [ "out" ]; };
        });
      });
    };
}
""".replace("MARKER", marker)

suite "a Nix tool's edges run in the command's graph":
  test "one bootstrap graph, no private run, no realisation for a key":
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if findExe("nix").len == 0:
        skip(NoNixReason)
      elif not fileExists(reproBin):
        checkpoint("missing " & reproBin & "; run `just build` first")
        fail()
      else:
        let root = createTempDir("repro-t-tool-graph-", "")
        defer: removeDir(root)
        let project = root / "project"
        let actionCacheRoot = root / "action-cache"
        createDir(project / "ci")
        createDir(actionCacheRoot)
        writeFile(project / "repro.nim", Recipe)
        let marker = "tool-graph-" & $getCurrentProcessId()
        writeFile(project / "ci" / "real-tool.nix", expressionText(marker))

        # Cold.
        let cold = build(project, actionCacheRoot)
        checkpoint("cold: exit=" & $cold.exitCode & "\n" & cold.output)
        require cold.exitCode == 0
        let coldReport = report(project)
        let coldTool = toolItems(coldReport)
        # Both edges, in the command's bootstrap tool graph.
        var evaluated, realised = false
        var realiseItem: JsonNode
        for item in coldTool:
          checkpoint($item{"id"} & " " & $item{"status"} & " launched=" &
            $item{"launched"} & " publish skip: " &
            item{"cachePublishSkipReason"}.getStr())
          if item.isEval:
            evaluated = true
          elif item{"launched"}.getBool():
            realised = true
            realiseItem = item
        check evaluated
        check realised
        # Under the command's RunQuota configuration, not the private run's
        # forced bypass: the realisation holds a lease exactly when the
        # command's own action does, and launches through the same backend.
        var commandBackend, commandLease = ""
        var commandFound = false
        for item in coldReport{"actions"}.getElems():
          checkpoint("command action " & item{"id"}.getStr() & " backend=" &
            item{"runQuotaBackend"}.getStr() & " lease=" &
            item{"leaseId"}.getStr() & " launched=" & $item{"launched"})
          if item{"id"}.getStr() == "ran" or
              item{"id"}.getStr().endsWith("tool-graph.ran"):
            commandFound = true
            commandBackend = item{"runQuotaBackend"}.getStr()
            commandLease = item{"leaseId"}.getStr()
        check commandFound
        if not realiseItem.isNil:
          checkpoint("realisation backend=" &
            realiseItem{"runQuotaBackend"}.getStr() & " lease=" &
            realiseItem{"leaseId"}.getStr())
          check realiseItem{"runQuotaBackend"}.getStr() == commandBackend
          check (realiseItem{"leaseId"}.getStr().len > 0) ==
            (commandLease.len > 0)
          if commandLease.len == 0:
            # No lease on either: RunQuota granted none to the command on
            # this host, so this check cannot tell the command's
            # configuration from the private run's bypass. The trace check
            # below can: the private run kept none.
            checkpoint("RunQuota granted the command no lease on this host")
        # In the command's trace.
        var traced = false
        for event in coldReport{"toolProvisioningTrace"}.getElems():
          for item in coldTool:
            if event{"actionId"}.getStr() == item{"id"}.getStr():
              traced = true
        check traced
        # No private provisioning run.
        check privateRunRecords(project).len == 0
        # The identity is the receipt's: the action ran the executable in
        # the receipt's first output.
        var receiptPath = ""
        for path in walkDirRec(project / ".repro", yieldFilter = {pcFile}):
          if path.endsWith(".receipt") and "realTool" in path:
            receiptPath = path
        require receiptPath.len > 0
        let entries = parseNixReceipt(readFile(receiptPath))
        require entries.len >= 1
        let ran = readFile(project / "build" / "ran.txt").strip()
        check ran == marker & " " & entries[0].storePath / "bin" / "real-tool"
        let coldIdentities = identityRecords(project)
        check coldIdentities.len > 0

        # Warm: nothing realised again, for the tool or for a key.
        let warm = build(project, actionCacheRoot)
        checkpoint("warm: exit=" & $warm.exitCode & "\n" & warm.output)
        require warm.exitCode == 0
        let warmReport = report(project)
        var warmRealise = 0
        for item in toolItems(warmReport):
          checkpoint("warm " & $item{"id"} & " launched=" &
            $item{"launched"} & " decision=" &
            item{"cacheDecision"}.getStr() & " publish skip: " &
            item{"cachePublishSkipReason"}.getStr())
          if item.isRealise:
            inc warmRealise
            check not item{"launched"}.getBool()
        # The warm build still runs the bootstrap graph; its realisation is
        # served.
        check warmRealise == 1
        check privateRunRecords(project).len == 0
        # The identity and its key did not move: the warm build looked the
        # tool up under the same key, and wrote no record under another.
        # (The lowered-graph cache is not consulted by a build that writes a
        # report, so its route cannot be the witness here.)
        check identityRecords(project) == coldIdentities

  test "an executable outside the default outputs still resolves, cold " &
      "and warm":
    # The graph realises a tool's default outputs. A local flake whose
    # executable is in another output is realised again with every output
    # by its resolution, privately: the graph's receipt must not be read in
    # its place, and the build must not fail.
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if findExe("nix").len == 0:
        skip(NoNixReason)
      elif not fileExists(reproBin):
        checkpoint("missing " & reproBin & "; run `just build` first")
        fail()
      else:
        let root = createTempDir("repro-t-tool-graph-split-", "")
        defer: removeDir(root)
        let project = root / "project"
        let actionCacheRoot = root / "action-cache"
        createDir(project)
        createDir(actionCacheRoot)
        writeFile(project / "repro.nim", FlakeRecipe)
        copyFile(repoRoot() / StdlibNixRel / "appimagetool-1.9.1" /
          "flake.lock", project / "flake.lock")
        let marker = "split-" & $getCurrentProcessId()
        writeFile(project / "flake.nix", splitFlakeText(marker))
        for pass in ["cold", "warm"]:
          let run = execCmdEx(quoteShellCommand([reproBin, "build", "ran",
            "--tool-provisioning=path",
            "--tool-provisioning-for=splitTool=nix",
            "--daemon=off", "--progress=quiet", "--log=quiet",
            "--action-cache-root=" & actionCacheRoot]),
            workingDir = project)
          checkpoint(pass & ": exit=" & $run.exitCode & "\n" & run.output)
          check run.exitCode == 0
          check readFile(project / "build" / "ran.txt").strip() == marker
