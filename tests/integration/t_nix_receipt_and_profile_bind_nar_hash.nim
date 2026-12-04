## M19 verification `t_nix_receipt_and_profile_bind_nar_hash`
## (Edge-Derived-Identities.md §3.2 item 1 and §10 decision 13 C6;
## Dependency-Provisioning-In-Build-Graph.md §"Implementation status";
## External-Package-Catalog-Adapters.md §"M21 Nix Profile Slice"):
##
## * a realised Nix tool's provisioning receipt names every output by store
##   path plus the NAR hash the store registered for it;
## * the tool's profile reads back `cachePortability = portable` when every
##   output carries its NAR hash, and `local-only` when one does not;
## * a store that holds other bytes under the same store path writes another
##   receipt, so a consumer that declares the receipt (as every consumer of a
##   tool does) misses instead of being served the first store's record;
## * a receipt recorded against such a store (on disk and in the edge's
##   cache) is not served by this store's next build: the edge realises
##   again and writes this store's hashes.
##
## Falsifiers, run as mutations of the source rather than as cases: a
## receipt written without NAR hashes serves the consumer in the third case,
## and an engine that does not check a receipt's hashes serves the fourth.
##
## MOCK POLICY. The tool is realised by the real helper and the host's Nix
## daemon, and its hashes come from the real store. "Another store holding
## other bytes under the same path" is played by a `nix` wrapper
## (`REPRO_FOREIGN_ENV_NIX`) that answers `nix path-info` with a different
## NAR hash and passes every other command to the real Nix: building a
## second store whose path differs only in its bytes would mean subverting
## a store, which a test must not do. The wrapper is justified because the
## thing under test is what the receipt and the consumer do with the answer.

import std/[options, os, osproc, strutils, tempfiles, unittest]

import repro_build_engine
import repro_core/nix_receipt
import repro_core/nix_store_roots
import repro_hash
import repro_interface_artifacts
import repro_local_store
import repro_test_support
import repro_test_support/owned_processes
import repro_test_support/reasoned_skip
import repro_tool_profiles

const
  StdlibNixRel = "libs/repro_dsl_stdlib/src/repro_dsl_stdlib/packages/nix"
  LinuxOnlyReason = "[platform N/A] M19's gates are specified on Linux"
  NoNixReason = "[host N/A] no nix on PATH; the tool is realised by Nix"
  OtherNarHash = "sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="

proc findRepoRoot(): string =
  var dir = parentDir(currentSourcePath())
  while dir.len > 1:
    if fileExists(dir / "repro.nim") and dirExists(dir / StdlibNixRel):
      return dir
    dir = parentDir(dir)
  raise newException(IOError, "cannot locate the reprobuild repo root")

proc expressionText(): string =
  ## A tool with two outputs, so the receipt names more than one.
  "let pkgs = import " & findRepoRoot() / StdlibNixRel / "nixpkgs.nix" &
    "; in pkgs.runCommand \"repro-t-receipt-nar-" & $getCurrentProcessId() &
    "\" { outputs = [ \"out\" \"dev\" ]; } ''\n" &
    "  mkdir -p $out/bin $dev/include\n" &
    "  printf '#!/bin/sh\\necho receipt\\n' > $out/bin/t\n" &
    "  chmod +x $out/bin/t\n" &
    "  echo '#define T 1' > $dev/include/t.h\n''\n"

proc toolUse(expression: string): InterfaceToolUse =
  InterfaceToolUse(rawConstraint: "receiptNar",
    packageSelector: "receiptNar", executableName: "t",
    nixProvisioning: @[InterfaceNixProvisioning(packageName: "receiptNar",
      selector: "repro-t-receipt-nar", executablePath: "bin/t",
      expressionFile: expression)])

proc oracleNarHash(storePath: string): string =
  let (b32, c1) = execCmdEx("nix-store --query --hash " &
    quoteShell(storePath))
  doAssert c1 == 0, b32
  let (sri, c2) = execCmdEx("nix hash convert --hash-algo sha256 --to sri " &
    quoteShell(b32.strip()))
  doAssert c2 == 0, sri
  sri.strip()

proc otherStoreMarker(root: string): string =
  ## While this file exists, `otherStoreNix` answers as the other store.
  root / "other-store-on"

proc otherStoreNix(root: string): string =
  ## A `nix` that, while `otherStoreMarker` exists, answers `nix path-info`
  ## as another store holding other bytes under the same paths would: every
  ## `narHash` is replaced. Otherwise, and for every other command, it is
  ## the host's `nix`.
  ##
  ## One fixed path for the whole case, switched by the marker: a Nix tool's
  ## realisation names the `nix` it runs in its argv when its edge is built,
  ## so swapping the executable afterwards would make another edge, not
  ## another store under the same edge.
  let real = hostNixExecutable()
  doAssert getEnv("REPRO_FOREIGN_ENV_NIX").len == 0,
    "the wrapper must wrap the host's nix, not itself"
  result = root / "other-store-nix"
  writeFile(result, "#!/bin/sh\n" &
    "if [ -e " & quoteShell(otherStoreMarker(root)) & " ]; then\n" &
    "case \" $* \" in *\" path-info \"*) \"" & real & "\" \"$@\" | " &
    "sed -e 's#\"narHash\":\"[^\"]*\"#\"narHash\":\"" & OtherNarHash &
    "\"#g'; exit;; esac\n" &
    "fi\n" &
    "exec \"" & real & "\" \"$@\"\n")
  setFilePermissions(result, {fpUserRead, fpUserWrite, fpUserExec})

proc consumerRun(receipt, root: string): ActionResult =
  ## One consumer of the tool: it declares the receipt as an input, as
  ## `withProvisioningReceiptInputs` makes every consumer do.
  let action = BuildAction(
    governingLockIdentity: lockIdentityOutsideSolvedGraph(),
    kind: bakWriteText, id: "t-receipt-consumer", deps: @[],
    inputs: @[receipt], outputs: @[root / "consumer" / "out.txt"],
    cwd: root / "consumer", cacheable: true, actionCachePolicy: ffpChecksum,
    weakFingerprint: weakFingerprintFromText("t-receipt-consumer"),
    builtinText: "consumed\n")
  var config = defaultBuildEngineConfig(root / "consumer-cache")
  config.maxParallelism = 1
  let run = runBuild(graph(@[action], newSeq[BuildPool]()), config)
  run.results[0]


# A Nix tool's realisation is the graph helper image's `internal
# nix-realise` process, run under the monitor the engine names; both sit
# beside the graph-built engine, which this process therefore names as the
# running one.
discard useGraphBuiltEngine()

suite "a Nix receipt and profile bind each output's NAR hash":
  var root, store, expression: string
  setup:
    root = createTempDir("repro-t-receipt-nar-", "")
    store = root / "store"
    expression = root / "tool" / "default.nix"
    createDir(expression.parentDir)
    createDir(root / "consumer")
    writeFile(expression, expressionText())
    putEnv("USER", "repro-t-receipt-nar-" & $getCurrentProcessId())
    putEnv("REPROBUILD_NIX_DAEMON_BIN", findRepoRoot() / "tools" /
      "reprobuild-nix-daemon" / "reprobuild-nix-daemon")
  teardown:
    delEnv("REPRO_FOREIGN_ENV_NIX")
    when not defined(windows):
      discard stopUnixSocketServer(nixDaemonSocketPath(nixDaemonHelperKey(
        getEnv("REPROBUILD_NIX_DAEMON_BIN"))))
    removeDir(root)

  test "the receipt names every output by store path and NAR hash, and " &
      "the profile reads back portable":
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if findExe("nix").len == 0:
        skip(NoNixReason)
      else:
        let edges = nixToolProvisioningEdges(toolUse(expression), store, root)
        let run = runProvisioningEdges(edges, store)
        for item in run.results:
          checkpoint item.id & ": " & $item.status & " " & item.stderr
        let entries = parseNixReceipt(readFile(edges.rootReceipt))
        require entries.len == 2
        for entry in entries:
          checkpoint entry.storePath
          check dirExists(entry.storePath)
          check entry.narHash == oracleNarHash(entry.storePath)
        # The executable's output first, as before.
        check fileExists(entries[0].storePath / "bin" / "t")
        check readNixReceiptPaths(edges.rootReceipt) ==
          @[entries[0].storePath, entries[1].storePath]
        check nixReceiptPortability(edges.rootReceipt) == cpPortable
        # The profile a resolution builds, read back.
        let profile = resolveNixTool(toolUse(expression), store)
        check profile.cachePortability == cpPortable
        check entries[0].storePath in profile.realizedStorePaths

  test "a receipt with an output that carries no NAR hash is local-only":
    let receipt = root / "receipt"
    writeFile(receipt, formatNixReceipt([
      NixReceiptEntry(storePath: "/nix/store/" & repeat('0', 32) & "-a",
        narHash: OtherNarHash),
      NixReceiptEntry(storePath: "/nix/store/" & repeat('1', 32) & "-a-dev",
        narHash: "")]))
    check nixReceiptPortability(receipt) == cpLocalOnly
    # A receipt written before NAR hashes, and a missing one.
    writeFile(receipt, "/nix/store/" & repeat('0', 32) & "-a")
    check nixReceiptPortability(receipt) == cpLocalOnly
    check nixReceiptPortability(root / "absent") == cpLocalOnly

  test "other bytes under the same store paths move the consumer's key":
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if findExe("nix").len == 0:
        skip(NoNixReason)
      else:
        # The wrapper is this case's Nix from the start, answering as this
        # store until the marker is written.
        putEnv("REPRO_FOREIGN_ENV_NIX", otherStoreNix(root))
        defer: delEnv("REPRO_FOREIGN_ENV_NIX")
        let edges = nixToolProvisioningEdges(toolUse(expression), store, root)
        discard runProvisioningEdges(edges, store)
        let first = readFile(edges.rootReceipt)
        let firstPaths = readNixReceiptPaths(edges.rootReceipt)
        require firstPaths.len == 2
        check consumerRun(edges.rootReceipt, root).cacheDecision == cdMiss
        check consumerRun(edges.rootReceipt, root).cacheDecision == cdHit
        # The same derivation realised against a store that registered
        # other bytes under the same paths.
        writeFile(otherStoreMarker(root), "")
        discard runProvisioningEdges(edges, store, forceRebuild = true)
        removeFile(otherStoreMarker(root))
        let second = readFile(edges.rootReceipt)
        check readNixReceiptPaths(edges.rootReceipt) == firstPaths
        check second != first
        for entry in parseNixReceipt(second):
          check entry.narHash == OtherNarHash
        # The consumer is not served the first store's record.
        let moved = consumerRun(edges.rootReceipt, root)
        checkpoint moved.reason
        check moved.cacheDecision == cdMiss

  test "a recorded receipt whose hashes this store does not hold is " &
      "realised again, not served":
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if findExe("nix").len == 0:
        skip(NoNixReason)
      else:
        putEnv("REPRO_FOREIGN_ENV_NIX", otherStoreNix(root))
        defer: delEnv("REPRO_FOREIGN_ENV_NIX")
        let edges = nixToolProvisioningEdges(toolUse(expression), store, root)
        # A record written against a store that holds other bytes under the
        # same paths: on disk and in the edge's cache.
        writeFile(otherStoreMarker(root), "")
        discard runProvisioningEdges(edges, store)
        removeFile(otherStoreMarker(root))
        for entry in parseNixReceipt(readFile(edges.rootReceipt)):
          require entry.narHash == OtherNarHash
        # This store's next build must not serve it. The provisioning engine
        # as `runProvisioningEdges` configures it, with the trace kept: why
        # the record was not served is said only there.
        registerNixEvaluationProvisioners()
        var traced = provisioningEngineConfig(store)
        traced.suppressTrace = false
        let run = runBuild(graph(edges.actions), traced)
        var realise: ActionResult
        for item in run.results:
          if item.id == edges.rootId:
            realise = item
        check realise.status == asSucceeded
        check realise.launched
        # The re-realisation's record is what the next build is served from;
        # a withheld one says why here.
        checkpoint "re-realisation's publish skip: " &
          realise.cachePublishSkipReason
        check realise.cachePublishSkipReason == ""
        var refused = false
        for event in run.trace:
          if event.actionId == edges.rootId and
              event.event == "cache-skipped":
            checkpoint event.detail
            if "does not hold" in event.detail:
              refused = true
        check refused
        for entry in parseNixReceipt(readFile(edges.rootReceipt)):
          checkpoint entry.storePath
          check entry.narHash == oracleNarHash(entry.storePath)
        # And now the record is this store's: the next build serves it.
        let again = runProvisioningEdges(edges, store)
        for item in again.results:
          if item.id == edges.rootId:
            check item.cacheDecision == cdHit
