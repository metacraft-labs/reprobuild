## Campaign M17 (ReproOS-Campaign-Completion.milestones.org),
## `t_published_record_binds_passthrough_values`: Edge-Derived-Identities.md
## §3.4 item 5, its coordinator rider of 2026-10-27 (decision 13, C5) as
## superseded in part by the owner's decision 20 (rider of 2026-11-29) and,
## for the OS-essential values, by decision 24 (2026-12-02): a closed launch
## pins them, so only declared passthroughs are host values in the key. The
## pinning itself is `t_closed_launch_pins_its_environment`.
##
## A record that crosses checkouts binds the VALUE of every passthrough
## variable, in logical form, in its portable weak fingerprint; the local
## action-cache key keeps binding the NAME only (BuildXL's passthrough
## semantics). So:
##   * checkout A builds an edge with `FEATURE=a`;
##   * checkout B, at another absolute path sharing A's cache root, with
##     `FEATURE=b`, looks the edge up on the portable plane, misses and
##     executes it;
##   * checkout C, likewise, with `FEATURE=a`, is served A's record and
##     executes nothing;
##   * A again, with `FEATURE=b` and the portable lookup off, is a local hit:
##     the local key did not move.
## And the publication refusal (`environmentPublicationRefusal`): a process
## edge launched with an inherited, non-hermetic environment is refused,
## saying so; an isolated one is not.
##
## Falsifier: binding passthrough variables by name only in the portable key
## (`portablePassthroughEnvPairs` returning nothing) makes B a hit, and the
## first case fails.
##
## MOCK POLICY: NO MOCKS. The real `runBuild` scheduler, the real portable
## memo plane and output store, the graph-built io-monitor
## (`prepareMonitorTools`), a real `cp` over real files.

import std/[os, strutils, unittest]

import repro_build_engine
import repro_core
import repro_local_store
import repro_test_support

const RepoRootMarker = "repro.nim"

proc findRepoRoot(): string =
  var dir = currentSourcePath().parentDir
  while dir.len > 0:
    if fileExists(dir / RepoRootMarker) and fileExists(dir / "repro_tests.nim"):
      return dir
    let parent = dir.parentDir
    if parent == dir:
      break
    dir = parent
  raise newException(IOError,
    "cannot locate reprobuild repo root from " & currentSourcePath())

let TmpDir = absolutePath(
  "build/test-tmp/t_published_record_binds_passthrough_values-" &
  testCaseScratchSlug())

var cachedMonitorTools: MonitorTools
var cachedMonitorToolsReady = false

proc monitorTools(repoRoot: string): MonitorTools =
  if not cachedMonitorToolsReady:
    cachedMonitorTools = prepareMonitorTools(repoRoot,
      repoRoot / "build" / "test-monitor-passthrough-values",
      "passthrough-values")
    putEnv("REPRO_MONITOR_SHIM_LIB", cachedMonitorTools.shim)
    cachedMonitorToolsReady = true
  cachedMonitorTools

const EdgeId = "passthrough.copy"

proc copyEdge(project: string): BuildAction =
  ## `cp input.txt out/copy.txt`, monitored, content-checked, isolated (a
  ## closed environment: item 5's first condition), and allowed to see
  ## `FEATURE` by passthrough. No shell: a shell draws entropy at start-up,
  ## and an unblessed draw keeps the record off the portable plane.
  let cp = findExe("cp", followSymlinks = false)
  result = action(EdgeId, [cp, "input.txt", "out/copy.txt"], cwd = project,
    inputs = ["input.txt"], outputs = ["out/copy.txt"],
    governingLockIdentity = lockIdentityOutsideSolvedGraph(),
    # Monitored, so the record's evidence is the monitor's (Level 0): only
    # such a record has a portable form at all.
    dependencyPolicy = automaticMonitorGatheringPolicy())
  result.cacheable = true
  result.actionCachePolicy = ffpHybrid
  result.env = @["PATH=" & parentDir(cp)]
  result.envPassthrough = @["FEATURE"]
  result.isolateHostEnvironment = true

proc newCheckout(name: string): string =
  result = TmpDir / name / "proj"
  createDir(result / "out")
  writeFile(result / "input.txt", "payload\n")

proc build(repoRoot, project, shared: string; lookup: bool): BuildRunResult =
  let tools = monitorTools(repoRoot)
  var config = defaultBuildEngineConfig(project.parentDir / "cache")
  config.bypassRunQuota = true
  config.fallbackToRunQuotaBypass = true
  config.maxParallelism = 1'u32
  config.monitorCliPath = tools.monitorCliPath
  config.monitorCliArgs = tools.monitorCliArgs
  config.actionCacheRoot = shared
  # The Nix store is a root too: `cp` and its libraries are read from it,
  # and a read outside every root keeps a record off the portable plane.
  config.portableRoots = @[
    LogicalRoot(label: "project", path: project, kind: lrkTracked),
    LogicalRoot(label: "nix", path: "/nix/store", kind: lrkTracked)]
  config.portableContentCheckedOnly = true
  config.portableLookup = lookup
  result = runBuild(graph([copyEdge(project)]), config)
  for r in result.results:
    checkpoint(r.id & ": " & $r.status & " launched=" & $r.launched & " " &
      r.reason & " portable=" & $r.portable & " " & r.portableReason &
      (if r.stderr.len > 0: "\nstderr: " & r.stderr else: ""))
  for item in result.trace:
    if item.actionId == EdgeId:
      checkpoint(item.actionId & " " & item.event & ": " & item.detail)
  for r in result.results:
    require r.status in {asSucceeded, asCacheHit, asUpToDate}

proc edgeResult(run: BuildRunResult): ActionResult =
  for r in run.results:
    if r.id == EdgeId:
      return r
  raise newException(KeyError, "no result for " & EdgeId)

suite "t_published_record_binds_passthrough_values":

  setup:
    if dirExists(TmpDir):
      removeDir(extendedPath(TmpDir))
    createDir(TmpDir)

  test "a consumer with another passthrough value misses; the same value is served":
    let repoRoot = findRepoRoot()
    let shared = TmpDir / "shared"
    let a = newCheckout("a")
    putEnv("FEATURE", "a")
    let first = build(repoRoot, a, shared, lookup = false)
    require first.edgeResult.launched
    require first.edgeResult.portable

    let b = newCheckout("b")
    putEnv("FEATURE", "b")
    let second = build(repoRoot, b, shared, lookup = true)
    check second.edgeResult.launched

    let c = newCheckout("c")
    putEnv("FEATURE", "a")
    let third = build(repoRoot, c, shared, lookup = true)
    check not third.edgeResult.launched
    check readFile(c / "out" / "copy.txt") == "payload\n"

  test "the local key binds the passthrough name only":
    let repoRoot = findRepoRoot()
    let shared = TmpDir / "shared"
    let a = newCheckout("a")
    putEnv("FEATURE", "a")
    require build(repoRoot, a, shared, lookup = false).edgeResult.launched
    putEnv("FEATURE", "b")
    check not build(repoRoot, a, shared, lookup = false).edgeResult.launched

  test "the host's TZ, set or unset, changes nothing: the launch pins it":
    # Decision 24 (2026-12-02) supersedes the 2026-11-29 rider (A'), which
    # bound an unset essential as `unset`: a closed launch no longer takes
    # `TZ` from the host at all, it pins it (`PinnedEssentialEnv`). So a
    # record made with `TZ` unset is served to a checkout whose `TZ` is set.
    # POSIX only: `TZ` is pinned there. Falsifier: binding the host's `TZ`
    # makes the last build launch, and the case fails.
    when defined(posix):
      let repoRoot = findRepoRoot()
      let shared = TmpDir / "shared"
      let savedTz = getEnv("TZ")
      let hadTz = existsEnv("TZ")
      defer:
        if hadTz: putEnv("TZ", savedTz) else: delEnv("TZ")
      putEnv("FEATURE", "a")
      delEnv("TZ")
      let a = newCheckout("a")
      let first = build(repoRoot, a, shared, lookup = false)
      require first.edgeResult.launched
      check first.edgeResult.portable
      check environmentPublicationRefusal(copyEdge(a),
        hermeticEnv = true) == ""

      # Another checkout, TZ still unset: served.
      let b = newCheckout("b")
      check not build(repoRoot, b, shared, lookup = true).edgeResult.launched

      # Another checkout whose TZ is set: served too, because the launch
      # never passes the host's TZ.
      putEnv("TZ", "Europe/Sofia")
      let c = newCheckout("c")
      check not build(repoRoot, c, shared, lookup = true).edgeResult.launched

  test "publication refuses an inherited environment, not an isolated one":
    let project = newCheckout("refusal")
    var edge = copyEdge(project)
    check environmentPublicationRefusal(edge, hermeticEnv = false) == ""
    check environmentPublicationRefusal(edge, hermeticEnv = true) == ""
    edge.isolateHostEnvironment = false
    let inherited = environmentPublicationRefusal(edge, hermeticEnv = false)
    checkpoint(inherited)
    check "inherit" in inherited
    check environmentPublicationRefusal(edge, hermeticEnv = true) == ""
