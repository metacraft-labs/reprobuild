## M19 verification `t_nix_realise_unsandboxed_not_publishable`
## (Edge-Derived-Identities.md §5.2; §3.4): with `sandbox = false` the
## builder can read this host, so a `nix-realise` result is recorded and
## served locally, is host-bound, and is never published. Under
## `sandbox = true` the same realisation is not host-bound, and the
## operator's decision of 2026-12-02 on Edge-Derived-Identities.md §5.2
## item 4 lets its record be published; it is not published yet, because
## the Nix client reads `/etc/nix/nix.conf`, a file under no logical root,
## and a record whose reads cannot all be named portably has no portable
## fingerprint. The control asserts that state: kept and served here, not
## host-bound, not published, and the unrooted read named. Under `relaxed`,
## or with impure derivations enabled, no record is kept.
##
## "Published" is observed where the engine does it: the remote memo
## publisher (`BuildEngineConfig.portableMemoPublisher`), which the engine
## hands every record it may serve to another host. This host's own memo
## store keeps a host-bound record too (`ActionResult.portable` is true for
## it), and the engine refuses to serve it to another host or checkout. The
## peer and binary caches refuse by the same class (`crossHostRefusal`),
## so the publisher stands for all three.
##
## MOCK POLICY -- NO MOCKS. The edges run through the real provisioning
## engine, the real Nix helper and the host's Nix daemon. The unsandboxed
## case is real: this process's `NIX_CONFIG` says `sandbox = false`, the
## edge reads it from Nix itself, and the daemon applies it to a trusted
## user (an untrusted one ignores it; the edge is host-bound either way).
## The other settings are given to the edge directly, as plain values,
## because a test must not reconfigure the host's daemon.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[options, os, strutils, tempfiles, unittest]

import repro_build_engine
import repro_core/edge_determinism
import repro_core/nix_realise
import repro_interface_artifacts
import repro_local_store
import repro_local_store/nix_store_resolver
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

proc expressionText(marker: string): string =
  "let pkgs = import " & findRepoRoot() / StdlibNixRel / "nixpkgs.nix" &
    "; in pkgs.runCommand \"repro-t-unsandboxed-realise\" { } ''\n" &
    "  mkdir -p $out/bin\n" &
    "  printf '#!/bin/sh\\necho " & marker & "\\n' > $out/bin/t\n" &
    "  chmod +x $out/bin/t\n''\n"

proc toolUse(expression: string): InterfaceToolUse =
  InterfaceToolUse(rawConstraint: "unsandboxedRealise",
    packageSelector: "unsandboxedRealise", executableName: "t",
    nixProvisioning: @[InterfaceNixProvisioning(
      packageName: "unsandboxedRealise",
      selector: "repro-t-unsandboxed-realise", executablePath: "bin/t",
      expressionFile: expression)])

proc resultOf(run: BuildRunResult; id: string): ActionResult =
  for item in run.results:
    if item.id == id:
      return item
  raise newException(AssertionDefect, "missing result " & id)

proc traced(run: BuildRunResult; id, event: string): bool =
  ## Whether the engine traced `event` for action `id`.
  for item in run.trace:
    if item.actionId == id and item.event == event:
      return true

proc unrootedNixConf(run: BuildRunResult; id: string): bool =
  ## Whether the engine withheld `id`'s portable fingerprint because the
  ## realisation read Nix's system configuration file (`nix.conf` in the
  ## directory Nix reads it from), a file under no logical root.
  let dir = getEnv("NIX_CONF_DIR")
  let conf = normalizedPath(
    (if dir.len > 0: absolutePath(dir) else: "/etc/nix") / "nix.conf")
  for item in run.trace:
    if item.actionId == id and
        item.event == "portable-fingerprint-unavailable" and
        item.detail.endsWith("outside every logical root: " & conf):
      return true

proc setting(sandbox: NixSandboxMode; impure = false): NixRealiseSetting =
  NixRealiseSetting(systemSandbox: sandbox, clientSandbox: sandbox,
    impureDerivations: impure, daemonVersion: "measured")

var published: seq[string]
  ## The weak fingerprints the remote memo publisher was handed.

proc recordPublished(roots: seq[LogicalRoot]; record: PortableMemoRecord;
                     withOutputs: bool): string {.gcsafe.} =
  ## Stands in for the remote memoization plane, which this test does not
  ## run: it only notes what the engine sent there. Justified: the engine's
  ## decision to send is what is under test, not the plane.
  {.cast(gcsafe).}:
    published.add(record.weakHex)
  ""

proc portableRun(edges: ProvisioningEdges; store, shared: string):
    BuildRunResult =
  ## The provisioning engine as `runProvisioningEdges` configures it, with
  ## portable recording into `shared` and the remote memo publisher wired.
  registerNixEvaluationProvisioners()
  var config = provisioningEngineConfig(store)
  config.actionCacheRoot = shared
  config.portableRoots = @[
    LogicalRoot(label: "tool-store", path: store, kind: lrkTracked)]
  let resolution = hostNixStoreResolution()
  config.portableNixStore = resolution.resolver
  config.portableNixStorePrefetch = resolution.prefetch
  config.portableMemoPublisher = recordPublished
  config.suppressTrace = false
  result = runBuild(graph(edges.actions), config)
  for event in result.trace:
    let line = $event
    if "portable" in line or "publish" in line:
      checkpoint line


# A Nix tool's realisation is the graph helper image's `internal
# nix-realise` process, run under the monitor the engine names; both sit
# beside the graph-built engine, which this process therefore names as the
# running one.
discard useGraphBuiltEngine()

suite "an unsandboxed nix-realise is never published":
  var root, store, shared, expression: string
  setup:
    published = @[]
    root = createTempDir("repro-t-unsandboxed-realise-", "")
    store = root / "store"
    shared = root / "shared"
    expression = root / "tool" / "default.nix"
    createDir(expression.parentDir)
    putEnv("USER", "repro-t-unsandboxed-" & $getCurrentProcessId())
    putEnv("REPROBUILD_NIX_DAEMON_BIN", findRepoRoot() / "tools" /
      "reprobuild-nix-daemon" / "reprobuild-nix-daemon")
  teardown:
    when not defined(windows):
      discard stopUnixSocketServer(nixDaemonSocketPath(nixDaemonHelperKey(
        getEnv("REPROBUILD_NIX_DAEMON_BIN"))))
    removeDir(root)

  test "sandboxed: the realisation is cacheable, kept, not host-bound, " &
      "and not yet published (control)":
    # Not host-bound: the operator lifted §5.2 item 4 on 2026-12-02 ("a
    # sandboxed realisation's record may be published"), so no rule refuses
    # it. It is still not published, because the Nix client reads
    # `/etc/nix/nix.conf`, which is under no logical root: a record that
    # names a host file it cannot bind portably gets no portable
    # fingerprint. When Nix's configuration is bound by content into the
    # portable key, this case asserts publication again.
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if findExe("nix").len == 0:
        skip(NoNixReason)
      else:
        writeFile(expression, expressionText("sandboxed"))
        let edges = nixToolProvisioningEdges(toolUse(expression), store,
          root, realiseSetting = some(setting(nsmTrue)))
        let realise = edges.actions[^1]
        check realise.cacheable
        check realise.crossHostRefusal() == ""
        let run = portableRun(edges, store, shared)
        let made = run.resultOf(realise.id)
        check made.status == asSucceeded
        check made.cacheDecision == cdMiss
        # A withheld record says why, so a missing one is attributable.
        checkpoint "publish skip: " & made.cachePublishSkipReason
        check made.cachePublishSkipReason == ""
        check made.portableWeakHex.len > 0
        # Refused by no rule, and not host-bound.
        for event in run.trace:
          if event.actionId == realise.id and
              event.event == "portable-memo-publish-refused":
            checkpoint "refused: " & event.detail
        check not run.traced(realise.id, "portable-memo-publish-refused")
        check not run.traced(realise.id, "portable-memo-host-bound")
        # Not published, and the reason is the unrooted configuration read.
        check run.unrootedNixConf(realise.id)
        check made.portableWeakHex notin published
        check published.len == 0
        # Kept on this host: the next build is served from the record.
        let second = portableRun(edges, store, shared)
        check second.resultOf(realise.id).cacheDecision == cdHit
        check published.len == 0

  test "sandbox = false, read from Nix: recorded and served here, " &
      "never published":
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if findExe("nix").len == 0:
        skip(NoNixReason)
      else:
        let saved = getEnv("NIX_CONFIG")
        let had = existsEnv("NIX_CONFIG")
        defer:
          if had: putEnv("NIX_CONFIG", saved)
          else: delEnv("NIX_CONFIG")
        putEnv("NIX_CONFIG", "sandbox = false")
        let read = hostNixRealiseSetting()
        checkpoint read.detail
        check read.clientSandbox == nsmFalse
        writeFile(expression, expressionText("unsandboxed"))
        # No setting given: the edge asks Nix, as a build does.
        let edges = nixToolProvisioningEdges(toolUse(expression), store,
          root)
        let realise = edges.actions[^1]
        check realise.cacheable
        check realise.determinismClass == edHostBound
        check "HostBound" in realise.crossHostRefusal()
        let first = portableRun(edges, store, shared)
        let made = first.resultOf(realise.id)
        check made.status == asSucceeded
        check made.cacheDecision == cdMiss
        checkpoint "publish skip: " & made.cachePublishSkipReason
        check made.cachePublishSkipReason == ""
        checkpoint made.portableReason
        # Never handed to another host. Host-bound is the edge's class
        # (checked above). Today the engine stops before that refusal, at
        # the unrooted read of Nix's configuration, so that is what the
        # trace names; once that read is bound, this case asserts the
        # host-bound refusal instead.
        check made.portableWeakHex.len > 0
        check made.portableWeakHex notin published
        check first.unrootedNixConf(realise.id)
        # Kept on this host: the next build is served from the record, and
        # still nothing is sent.
        let second = portableRun(edges, store, shared)
        let served = second.resultOf(realise.id)
        check served.status == asCacheHit
        check served.cacheDecision == cdHit
        # Nothing at all was sent in either build: the evaluation in front
        # of it is uncacheable, so the realisation is the only candidate.
        check published.len == 0

  test "relaxed, or impure derivations enabled: no record is kept":
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if findExe("nix").len == 0:
        skip(NoNixReason)
      else:
        writeFile(expression, expressionText("relaxed"))
        for s in [setting(nsmRelaxed), setting(nsmTrue, impure = true)]:
          checkpoint $s
          let edges = nixToolProvisioningEdges(toolUse(expression), store,
            root, realiseSetting = some(s))
          let realise = edges.actions[^1]
          check not realise.cacheable
          check realise.determinismClass == edHostBound
          for _ in 0 .. 1:
            let run = portableRun(edges, store, shared)
            let r = run.resultOf(realise.id)
            check r.status == asSucceeded
            check r.cacheDecision == cdNotCacheable
            check not r.portable
        check published.len == 0
