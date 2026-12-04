## M19 verification `t_impure_nix_expression_reevaluates_every_build`
## (Edge-Derived-Identities.md §5.2 and §5.3 mode 2): a Nix expression that is
## not a pure locked flake is evaluated on every build and its evaluation is
## never served from any cache, while its `nix-realise` edge is a cache hit
## for an unchanged `drvPath`, and runs again when the `drvPath` moves.
##
## The expression is a real one, evaluated and realised by this host's Nix:
## a `runCommand` over the stdlib's own nixpkgs pin (`nix/nixpkgs.nix`),
## imported by absolute path, which only an impure (mode 2) evaluation may
## read. A marker in a file the expression imports is what an edit changes.
##
## It also covers a record that outlived its store path: a realisation of
## `drvPath` A, then of B (whose run lets A's GC root go), a collection of
## A's output, and A again. The record of A is found and must not be
## served, because the paths it names are gone; the edge runs again. Only
## this test's own output is deleted from the store: its name carries the
## marker and this process's id.
##
## MOCK POLICY -- NO MOCKS. The edges run through the real provisioning
## engine, the real Nix helper (`tools/reprobuild-nix-daemon`) and the host's
## Nix daemon. A private helper is started for this test (its socket is keyed
## by `USER`) and stopped through its socket at the end, never by pattern.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[options, os, osproc, strutils, tempfiles, unittest]

import repro_build_engine
import repro_core/host_nix_calls
import repro_core/nix_eval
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
  ## A derivation whose `drvPath` moves with the marker in `./marker.nix`,
  ## a file the expression imports, and with nothing else the test changes.
  "let pkgs = import " & findRepoRoot() / StdlibNixRel / "nixpkgs.nix" &
    "; marker = import ./marker.nix; in " &
    "pkgs.runCommand \"repro-t-impure-realise-${marker}\" { } ''\n" &
    "  mkdir -p $out/bin\n" &
    "  printf '#!/bin/sh\\necho ${marker}\\n' > $out/bin/t\n" &
    "  chmod +x $out/bin/t\n''\n"

proc writeMarker(expression, marker: string) =
  ## The marker is also in the store path's name, so each marker's output
  ## is this test's own and may be deleted from the store.
  writeFile(expression.parentDir / "marker.nix",
    "\"" & marker & "-" & $getCurrentProcessId() & "\"\n")

proc toolUse(expression: string): InterfaceToolUse =
  InterfaceToolUse(rawConstraint: "impureRealise",
    packageSelector: "impureRealise", executableName: "t",
    nixProvisioning: @[InterfaceNixProvisioning(packageName: "impureRealise",
      selector: "repro-t-impure-realise", executablePath: "bin/t",
      expressionFile: expression)])

proc resultOf(run: BuildRunResult; id: string): ActionResult =
  for item in run.results:
    if item.id == id:
      return item
  raise newException(AssertionDefect, "missing result " & id)

const Sandboxed = NixRealiseSetting(systemSandbox: nsmTrue,
  clientSandbox: nsmTrue, daemonVersion: "measured")

suite "an impure Nix expression re-evaluates every build":
  var root, store: string
  setup:
    root = createTempDir("repro-t-impure-realise-", "")
    store = root / "store"
    # A private helper: its socket is keyed by the user name.
    putEnv("USER", "repro-t-impure-realise-" & $getCurrentProcessId())
    let helper = findRepoRoot() / "tools" / "reprobuild-nix-daemon" /
      "reprobuild-nix-daemon"
    putEnv("REPROBUILD_NIX_DAEMON_BIN", helper)
    # The realisation's process is the graph helper beside this engine,
    # run under the monitor that engine names.
    discard useGraphBuiltEngine()
  teardown:
    when not defined(windows):
      discard stopUnixSocketServer(nixDaemonSocketPath(nixDaemonHelperKey(
        getEnv("REPROBUILD_NIX_DAEMON_BIN"))))
    removeDir(root)

  test "the evaluation always runs; the realisation is a hit until the " &
      "drvPath moves":
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if findExe("nix").len == 0:
        skip(NoNixReason)
      else:
        let expression = root / "tool" / "default.nix"
        createDir(expression.parentDir)
        writeFile(expression, expressionText())
        writeMarker(expression, "first")
        let edges = nixToolProvisioningEdges(toolUse(expression), store,
          root, realiseSetting = some(Sandboxed))
        # Mode 2: no flake beside the expression.
        require edges.actions.len == 2
        let eval = edges.actions[0]
        let realise = edges.actions[^1]
        check eval.argv[0] == NixEvalProvisionerName
        check not eval.cacheable
        check realise.cacheable
        # The realisation is keyed by the `drvPath` the evaluation writes,
        # not by the expression it read.
        check eval.outputs[0] in realise.inputs
        check expression notin realise.inputs

        let first = runProvisioningEdges(edges, store)
        let evalFirst = first.resultOf(eval.id)
        let realiseFirst = first.resultOf(realise.id)
        check evalFirst.status == asSucceeded
        check evalFirst.cacheDecision == cdNotCacheable
        check realiseFirst.status == asSucceeded
        check realiseFirst.cacheDecision == cdMiss
        # A withheld record says why here, so the second run's miss is
        # attributable.
        checkpoint "first realisation's publish skip: " &
          realiseFirst.cachePublishSkipReason
        check realiseFirst.cachePublishSkipReason == ""
        let drvFirst = readFile(eval.outputs[0]).strip()
        let receiptFirst = readFile(realise.outputs[0])
        check drvFirst.endsWith(".drv")

        # Unchanged: the evaluation runs again, the realisation is served.
        let second = runProvisioningEdges(edges, store)
        let evalSecond = second.resultOf(eval.id)
        check evalSecond.status == asSucceeded
        check evalSecond.cacheDecision == cdNotCacheable
        check readFile(eval.outputs[0]).strip() == drvFirst
        let realiseSecond = second.resultOf(realise.id)
        check realiseSecond.status == asCacheHit
        check realiseSecond.cacheDecision == cdHit
        check readFile(realise.outputs[0]) == receiptFirst

        # An edit of a file the expression imports moves the `drvPath`, and
        # the realisation runs again and names another output.
        writeMarker(expression, "second")
        let third = runProvisioningEdges(edges, store)
        check third.resultOf(eval.id).cacheDecision == cdNotCacheable
        let drvThird = readFile(eval.outputs[0]).strip()
        check drvThird != drvFirst
        let realiseThird = third.resultOf(realise.id)
        check realiseThird.status == asSucceeded
        check realiseThird.cacheDecision == cdMiss
        let receiptThird = readFile(realise.outputs[0])
        check receiptThird != receiptFirst
        let executable = readNixReceiptPaths(realise.outputs[0])[0] / "bin" /
          "t"
        check execProcess(executable).strip().startsWith("second-")

        # The first output, no longer rooted by this edge (its record now
        # names the second), is collected. Back at the first marker, the
        # first `drvPath`'s record is found, and it names a store path that
        # is gone: it must not be served. The realisation runs again and
        # produces the path again.
        let firstOut = parseNixReceipt(receiptFirst)[0].storePath
        # Bounded: `--delete` takes Nix's GC lock, and waits for any other
        # collection holding it.
        let deleted = runHostNixOrRaise(
          findExe("nix-store", followSymlinks = false), ["--delete", firstOut])
        checkpoint deleted.output
        require deleted.exitCode == 0
        require not dirExists(firstOut)
        writeMarker(expression, "first")
        # The provisioning engine as `runProvisioningEdges` configures it,
        # with the trace kept: a declined restore says why only there.
        registerNixEvaluationProvisioners()
        var traced = provisioningEngineConfig(store)
        traced.suppressTrace = false
        let fourth = runBuild(graph(edges.actions), traced)
        check readFile(eval.outputs[0]).strip() == drvFirst
        let realiseFourth = fourth.resultOf(realise.id)
        check realiseFourth.status == asSucceeded
        check realiseFourth.launched
        var declined = false
        for event in fourth.trace:
          if event.actionId == realise.id:
            checkpoint "realise event " & event.event & ": " & event.detail
          if event.actionId == realise.id and
              event.event == "cache-restore-declined":
            if "no longer in the store" in event.detail and
                firstOut in event.detail:
              declined = true
        checkpoint "fourth realisation: " & $realiseFourth.cacheDecision
        check declined
        check readFile(realise.outputs[0]) == receiptFirst
        check execProcess(firstOut / "bin" / "t").strip().startsWith("first-")
