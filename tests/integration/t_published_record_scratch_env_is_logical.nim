## Campaign M17 (ReproOS-Campaign-Completion.milestones.org),
## `t_published_record_scratch_env_is_logical`: Edge-Derived-Identities.md
## §3.2 and §3.4, the owner's decision 20 (2026-10-28) and the coordinator's
## specification under it.
##
## An edge that declares `HOME` a scratch-directory variable
## (`BuildAction.scratchEnv`) is given a fresh, empty directory as `HOME` for
## each run; every key binds `scratch:HOME`; nothing observed under the
## directory is evidence; and content found there at launch makes the record
## non-portable. Every case runs with an allowlisted environment
## (`BuildEngineConfig.hermeticEnv`), so EDI §3.4 item 5's closed
## environment holds and nothing else keeps a record local.
##
## The tool is THIS test binary, re-invoked with `--scratch-env-tool`: it
## lists `$HOME` into its output, writes `$HOME/.cache/t/x`, reads it back
## and derives the rest of its output from it. No shell: a shell draws
## entropy at start-up, and an unblessed draw keeps a record off the
## portable plane. The binary's directory is a tracked root, so the tool's
## image is named the same in every checkout.
##
## Cases (the gate's numbering):
##   (1) the declaration in a tool PROFILE reaches the edge: covered by the
##       DSL lowering test `t_cli_scratch_env_directive` (the profile's
##       names land on every edge the typed wrapper records, through the
##       payload codec); this file drives the engine with the lowered field.
##   (2) the edge sees the engine's directory, not the host's `HOME`: the
##       listing it writes at start is empty although the host `HOME` holds
##       a file.
##   (3) the producer (`HOME=<a>`) builds; a consumer at another checkout
##       path with `HOME=<b>` is served the record and executes nothing,
##       byte-identical to a fresh build. A hit across two different
##       scratch directories shows the record holds no observation under the
##       root (it is under no logical root, and would make it non-portable).
##   (4) a file planted in the root after emptying and before launch (the
##       `scratchEnvLaunchSeam` test seam) makes the record non-portable:
##       the refusal names `HOME` and the file, another checkout executes,
##       and the edge still serves this checkout locally.
##   (5) the same name in `envPassthrough` and in `scratchEnv` fails graph
##       construction, naming both.
##   (6) control: without the declaration the edge's `HOME` is the pinned
##       home, which does not exist (decision 24, EDI §3.4 rider of
##       2026-12-02; it replaced decision 20's "bound by value"), so this
##       npm-like tool fails, naming it, and never writes the host's home.
##
## Falsifiers, each of which turns a case red: binding the scratch variable
## by its literal path (the consumer of (3) misses); dropping the emptiness
## check before launch ((4) publishes). The edge declares a second scratch
## variable, `REPRO_T_TOOL_CACHE`, that is not an OS-essential name. When
## it was added, an allowlisted launch keyed no observed read of an
## OS-essential name such as `HOME`, so without it the first falsifier had
## nothing to bind (measured: it survived with `HOME` alone). It is kept as
## a second, non-essential scratch name.
##
## MOCK POLICY: NO MOCKS. The real `runBuild` scheduler, the real portable
## memo plane and output store, the graph-built io-monitor
## (`prepareMonitorTools`), a real process over real files. The one seam,
## `scratchEnvLaunchSeam`, exists so (4) can plant a file at the only moment
## that matters, between the engine emptying the root and the launch.

import std/[algorithm, os, strutils, unittest]

import repro_build_engine
import repro_core
import repro_local_store
import repro_test_support

const ToolFlag = "--scratch-env-tool"
const ToolCacheVar = "REPRO_T_TOOL_CACHE"

proc runAsTool(output: string) =
  ## The tool: what an `npm`-like program does with `HOME`.
  let home = getEnv("HOME")
  # Resolve it, as many tools do (`realpath`): that probes every ancestor of
  # the engine's directory, which must not make the record non-portable.
  discard expandFilename(home)
  var listing: seq[string] = @[]
  for _, entry in walkDir(home, relative = true):
    listing.add(entry)
  listing.sort()
  createDir(home / ".cache" / "t")
  writeFile(home / ".cache" / "t" / "x", "cached by the tool\n")
  let back = readFile(home / ".cache" / "t" / "x")
  # A second scratch variable that is NOT an OS-essential name, so the keys'
  # binding of the logical `scratch:<NAME>` (rather than the directory's
  # physical path) is shown on a name of no special standing.
  var cached = ""
  let cacheDir = getEnv(ToolCacheVar)
  if cacheDir.len > 0:
    writeFile(cacheDir / "c", "tool cache\n")
    cached = readFile(cacheDir / "c")
  writeFile(output, "listing=" & listing.join(",") & "\nderived=" & back &
    "cached=" & cached)

if paramCount() >= 2 and paramStr(1) == ToolFlag:
  runAsTool(paramStr(2))
  quit(0)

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
  "build/test-tmp/t_published_record_scratch_env_is_logical-" &
  testCaseScratchSlug())

var cachedMonitorTools: MonitorTools
var cachedMonitorToolsReady = false

proc monitorTools(repoRoot: string): MonitorTools =
  if not cachedMonitorToolsReady:
    cachedMonitorTools = prepareMonitorTools(repoRoot,
      repoRoot / "build" / "test-monitor-scratch-env", "scratch-env")
    putEnv("REPRO_MONITOR_SHIM_LIB", cachedMonitorTools.shim)
    cachedMonitorToolsReady = true
  cachedMonitorTools

const EdgeId = "scratch.tool"

proc toolEdge(project: string; scratch: bool;
              passthroughHome = false): BuildAction =
  result = action(EdgeId, [getAppFilename(), ToolFlag, "out/result.txt"],
    cwd = project, outputs = ["out/result.txt"],
    governingLockIdentity = lockIdentityOutsideSolvedGraph(),
    # Monitored, so the record's evidence is the monitor's (Level 0): only
    # such a record has a portable form at all.
    dependencyPolicy = automaticMonitorGatheringPolicy(),
    scratchEnv = (if scratch: @["HOME", ToolCacheVar] else: newSeq[string]()),
    envPassthrough = (if passthroughHome: @["HOME"] else: newSeq[string]()))
  result.cacheable = true
  result.actionCachePolicy = ffpHybrid

proc newCheckout(name: string): string =
  result = TmpDir / name / "proj"
  createDir(result / "out")

proc homesRoot(): string = TmpDir / "homes"

proc hostHome(name: string): string =
  ## A host `HOME` holding a file, so (2) can tell whose `HOME` the edge saw.
  ## Under a tracked root (`homes`): in the control (6) the edge reads and
  ## lists its host `HOME`, and a read under no root would keep the record
  ## off the portable plane for a reason that is not the one (6) is about.
  ## Two hosts' homes still differ (`${homes}/home-a` and `${homes}/home-b`),
  ## so a `HOME` bound by value still tells them apart.
  result = homesRoot() / ("home-" & name)
  createDir(result)
  writeFile(result / "host-file", "the host's\n")

proc build(repoRoot, project, shared: string; scratch: bool; lookup: bool;
           seam: proc (actionId, name, dir: string) {.closure.} = nil;
           requireSuccess = true):
    BuildRunResult =
  let tools = monitorTools(repoRoot)
  var config = defaultBuildEngineConfig(project.parentDir / "cache")
  config.bypassRunQuota = true
  config.fallbackToRunQuotaBypass = true
  config.maxParallelism = 1'u32
  config.monitorCliPath = tools.monitorCliPath
  config.monitorCliArgs = tools.monitorCliArgs
  config.actionCacheRoot = shared
  config.hermeticEnv = true
  config.scratchEnvLaunchSeam = seam
  config.portableRoots = @[
    LogicalRoot(label: "project", path: project, kind: lrkTracked),
    LogicalRoot(label: "tool", path: getAppFilename().parentDir,
      kind: lrkTracked),
    LogicalRoot(label: "homes", path: homesRoot(), kind: lrkTracked),
    LogicalRoot(label: "nix", path: "/nix/store", kind: lrkTracked)]
  config.portableContentCheckedOnly = true
  config.portableLookup = lookup
  result = runBuild(graph([toolEdge(project, scratch)]), config)
  for r in result.results:
    checkpoint(r.id & ": " & $r.status & " launched=" & $r.launched & " " &
      r.reason & " portable=" & $r.portable & " " & r.portableReason &
      (if r.stderr.len > 0: "\nstderr: " & r.stderr else: ""))
  for item in result.trace:
    if item.actionId == EdgeId:
      checkpoint(item.actionId & " " & item.event & ": " & item.detail)
  if requireSuccess:
    for r in result.results:
      require r.status in {asSucceeded, asCacheHit, asUpToDate}

proc edgeResult(run: BuildRunResult): ActionResult =
  for r in run.results:
    if r.id == EdgeId:
      return r
  raise newException(KeyError, "no result for " & EdgeId)

proc traced(run: BuildRunResult; event: string): string =
  for item in run.trace:
    if item.actionId == EdgeId and item.event == event:
      return item.detail
  ""

suite "t_published_record_scratch_env_is_logical":

  setup:
    if dirExists(TmpDir):
      removeDir(extendedPath(TmpDir))
    createDir(TmpDir)

  test "(2)(3) the edge sees its own HOME, and another checkout is served":
    let repoRoot = findRepoRoot()
    let shared = TmpDir / "shared"
    let savedHome = getEnv("HOME")
    defer: putEnv("HOME", savedHome)

    putEnv("HOME", hostHome("a"))
    let a = newCheckout("a")
    let first = build(repoRoot, a, shared, scratch = true, lookup = false)
    require first.edgeResult.launched
    check first.edgeResult.portable
    let produced = readFile(a / "out" / "result.txt")
    # (2): the host HOME held `host-file`; the edge's HOME was empty.
    check produced.startsWith("listing=\n")
    check "host-file" notin produced
    check "cached by the tool" in produced
    # The non-essential scratch variable reached the tool too.
    check "cached=tool cache" in produced

    putEnv("HOME", hostHome("b"))
    let b = newCheckout("b/at/another/depth")
    let second = build(repoRoot, b, shared, scratch = true, lookup = true)
    check not second.edgeResult.launched
    check readFile(b / "out" / "result.txt") == produced

    # Byte-identical to a fresh build with no cache to be served from.
    let fresh = newCheckout("fresh")
    discard build(repoRoot, fresh, TmpDir / "fresh-cache", scratch = true,
      lookup = false)
    check readFile(fresh / "out" / "result.txt") == produced

  test "(4) content in the root at launch makes the record non-portable":
    let repoRoot = findRepoRoot()
    let shared = TmpDir / "shared"
    let a = newCheckout("a")
    let plant = proc (actionId, name, dir: string) {.closure.} =
      writeFile(dir / "planted", "left by an earlier run\n")
    let first = build(repoRoot, a, shared, scratch = true, lookup = false,
      seam = plant)
    require first.edgeResult.launched
    let found = first.traced("scratch-env-not-empty")
    checkpoint(found)
    check "HOME" in found and "planted" in found
    # The record is kept local, with a reason naming the variable and the
    # entry: as the portable reason, or as the publication refusal.
    var reasons = first.edgeResult.portableReason
    for item in first.trace:
      if item.actionId == EdgeId and item.event.startsWith("portable"):
        reasons.add("\n" & item.detail)
    checkpoint(reasons)
    check not first.edgeResult.portable or
      first.traced("portable-outputs-not-stored").len > 0
    check "HOME" in reasons and "planted" in reasons

    let b = newCheckout("b")
    check build(repoRoot, b, shared, scratch = true,
      lookup = true).edgeResult.launched
    # Still served on this checkout -- and the portable record derived from
    # that local hit stays local too, with the same reason: the fact travels
    # with the record (the access sidecar), not only with the launch.
    let again = build(repoRoot, a, shared, scratch = true, lookup = false)
    check not again.edgeResult.launched
    check not again.edgeResult.portable
    checkpoint(again.edgeResult.portableReason)
    check "HOME" in again.edgeResult.portableReason and
      "planted" in again.edgeResult.portableReason

  test "(5) a name in both envPassthrough and scratchEnv fails the graph":
    let project = newCheckout("both")
    expect CatchableError:
      discard runBuild(graph([toolEdge(project, scratch = true,
        passthroughHome = true)]), defaultBuildEngineConfig(TmpDir / "c5"))
    check "envPassthrough" in toolEdge(project, scratch = true,
      passthroughHome = true).scratchEnvProblem()
    check "scratchEnv" in toolEdge(project, scratch = true,
      passthroughHome = true).scratchEnvProblem()
    # An elevated edge is launched by the elevation broker before any
    # scratch directory exists, so the declaration is refused for it.
    var elevated = toolEdge(project, scratch = true)
    elevated.requiresElevation = true
    check "elevated" in elevated.scratchEnvProblem()

  test "(6) control: without the declaration HOME is the pinned home":
    # Decision 24 (2026-12-02): a closed launch pins `HOME` to a directory
    # that does not exist (`PinnedHome`). So this npm-like tool, which
    # resolves and writes under `$HOME`, fails without the declaration, and
    # the failure names the pinned home; it never reaches the host's.
    # Falsifier: passing the host's `HOME` makes the edge succeed and write
    # into the host home, and the case fails.
    let repoRoot = findRepoRoot()
    let shared = TmpDir / "shared"
    let savedHome = getEnv("HOME")
    defer: putEnv("HOME", savedHome)
    putEnv("HOME", hostHome("a"))
    let a = newCheckout("a")
    let run = build(repoRoot, a, shared, scratch = false, lookup = false,
      requireSuccess = false)
    check run.edgeResult.status == asFailed
    check PinnedHome in run.edgeResult.stderr
    check not fileExists(hostHome("a") / ".cache" / "t" / "x")
