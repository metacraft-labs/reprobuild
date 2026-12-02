## Campaign M17 (ReproOS-Campaign-Completion.milestones.org),
## `t_closed_launch_pins_its_environment`: Edge-Derived-Identities.md §3.4,
## the owner's decision 24 (2026-12-02, "variables need to be pinned by the
## builds") and its implementing rider.
##
## A closed launch (here an isolated action; an allowlisted environment
## composes the same way) no longer hands the action the host's values for
## the account, its home, the temporary directory or the locale. It pins
## them, and only what the edge declares is a host value in the key:
##
##   1. THE FALSIFIER. Two checkouts at different absolute paths, sharing an
##      action-cache root, whose hosts differ in every such variable --
##      `HOME`, `USER`, `LOGNAME`, `TMPDIR`, `LANG`, `LC_ALL`, `TZ`, `TERM`,
##      `SSL_CERT_FILE`, `NIX_SSL_CERT_FILE`. The second is served the first's
##      published record and executes nothing. Binding any of those host
##      values (as the 2026-11-29 rider did) makes the second launch, and the
##      case fails.
##   2. A DECLARED variable is bound. An edge that declares `HOME` as a
##      passthrough sees the host's `HOME`, and a consumer with another `HOME`
##      misses while one with the same `HOME` is served. Pinning a declared
##      name over the declaration makes the first check fail.
##   3. An UNDECLARED read sees the pinned values: a shell edge writes what it
##      received, and finds `HOME=/homeless-shelter`, `USER` and `LOGNAME`
##      `reprobuild`, `LANG=C.UTF-8`, `TZ=UTC`, `TERM=dumb`, no `LC_ALL` and
##      no certificate variables, and a `TMPDIR` that is the engine's scratch
##      directory for the action, never the host's.
##
## The observed-read half (a monitored read of `HOME` keyed by the pinned
## value, and unmoved by the host's) is `t_hermetic_action_env`'s key case.
##
## MOCK POLICY: NO MOCKS. The real `runBuild` scheduler, the real portable
## memo plane and output store, the graph-built io-monitor
## (`prepareMonitorTools`), real `cp` and `sh` over real files.

import std/[os, strutils, unittest]
import repro_test_support/reasoned_skip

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
  "build/test-tmp/t_closed_launch_pins_its_environment-" &
  testCaseScratchSlug())

var cachedMonitorTools: MonitorTools
var cachedMonitorToolsReady = false

proc monitorTools(repoRoot: string): MonitorTools =
  if not cachedMonitorToolsReady:
    cachedMonitorTools = prepareMonitorTools(repoRoot,
      repoRoot / "build" / "test-monitor-closed-launch-env",
      "closed-launch-env")
    putEnv("REPRO_MONITOR_SHIM_LIB", cachedMonitorTools.shim)
    cachedMonitorToolsReady = true
  cachedMonitorTools

const
  CopyId = "closed-launch.copy"
  ProbeId = "closed-launch.probe"
  HostVariables = ["HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "LC_ALL",
    "TZ", "TERM", "SSL_CERT_FILE", "NIX_SSL_CERT_FILE"]
    ## Every variable whose host value a closed launch used to pass and now
    ## does not (decision 24's pinned table and its dropped names).

proc copyEdge(project: string; passthrough: openArray[string] = []):
    BuildAction =
  ## `cp input.txt out/copy.txt`, monitored, content-checked and isolated.
  ## No shell: a shell draws entropy at start-up, and an unblessed draw keeps
  ## the record off the portable plane.
  let cp = findExe("cp", followSymlinks = false)
  result = action(CopyId, [cp, "input.txt", "out/copy.txt"], cwd = project,
    inputs = ["input.txt"], outputs = ["out/copy.txt"],
    governingLockIdentity = lockIdentityOutsideSolvedGraph(),
    dependencyPolicy = automaticMonitorGatheringPolicy())
  result.cacheable = true
  result.actionCachePolicy = ffpHybrid
  result.env = @["PATH=" & parentDir(cp)]
  result.envPassthrough = @passthrough
  result.isolateHostEnvironment = true

proc probeEdge(project: string): BuildAction =
  ## A shell that writes what it received for each host variable, `<unset>`
  ## for an absent one. Not monitored and not cached: it only reports.
  let sh = findExe("sh", followSymlinks = false)
  var script = ""
  for name in HostVariables:
    script.add("printf '%s=%s\\n' " & name & " \"${" & name &
      "-<unset>}\" >> out/seen.txt; ")
  result = action(ProbeId, [sh, "-c", script], cwd = project,
    outputs = ["out/seen.txt"],
    governingLockIdentity = lockIdentityOutsideSolvedGraph())
  result.cacheable = false
  result.env = @["PATH=" & parentDir(sh)]
  result.isolateHostEnvironment = true

proc newCheckout(name: string): string =
  result = TmpDir / name / "proj"
  createDir(result / "out")
  writeFile(result / "input.txt", "payload\n")

template withHost(values: openArray[(string, string)]; body: untyped) =
  ## Run `body` with this process's environment set to `values` for the
  ## named variables (an empty value unsets one), restoring them after.
  var saved: seq[(string, bool, string)] = @[]
  for (name, value) in values:
    saved.add((name, existsEnv(name), getEnv(name)))
    if value.len == 0: delEnv(name) else: putEnv(name, value)
  try:
    body
  finally:
    for (name, had, value) in saved:
      if had: putEnv(name, value) else: delEnv(name)

proc build(repoRoot, project, shared: string; edges: openArray[BuildAction];
           lookup: bool): BuildRunResult =
  let tools = monitorTools(repoRoot)
  var config = defaultBuildEngineConfig(project.parentDir / "cache")
  config.bypassRunQuota = true
  config.fallbackToRunQuotaBypass = true
  config.maxParallelism = 1'u32
  config.monitorCliPath = tools.monitorCliPath
  config.monitorCliArgs = tools.monitorCliArgs
  config.actionCacheRoot = shared
  # The Nix store is a root too: `cp` and its libraries are read from it.
  config.portableRoots = @[
    LogicalRoot(label: "project", path: project, kind: lrkTracked),
    LogicalRoot(label: "nix", path: "/nix/store", kind: lrkTracked)]
  config.portableContentCheckedOnly = true
  config.portableLookup = lookup
  result = runBuild(graph(edges), config)
  for r in result.results:
    checkpoint(r.id & ": " & $r.status & " launched=" & $r.launched & " " &
      r.reason & " portable=" & $r.portable & " " & r.portableReason &
      " weak=" & r.portableWeakHex &
      (if r.stderr.len > 0: "\nstderr: " & r.stderr else: ""))
  for item in result.trace:
    if item.event.startsWith("portable"):
      checkpoint(item.actionId & " " & item.event & ": " & item.detail)
  for r in result.results:
    require r.status in {asSucceeded, asCacheHit, asUpToDate}

proc resultOf(run: BuildRunResult; id: string): ActionResult =
  for r in run.results:
    if r.id == id:
      return r
  raise newException(KeyError, "no result for " & id)

proc hostA(): seq[(string, string)] =
  @[("HOME", TmpDir / "home-a"), ("USER", "alice"), ("LOGNAME", "alice"),
    ("TMPDIR", TmpDir / "tmp-a"), ("LANG", "en_US.UTF-8"),
    ("LC_ALL", "en_US.UTF-8"), ("TZ", "Europe/Sofia"), ("TERM", "xterm"),
    ("SSL_CERT_FILE", TmpDir / "certs-a.pem"),
    ("NIX_SSL_CERT_FILE", TmpDir / "certs-a.pem")]

proc hostB(): seq[(string, string)] =
  @[("HOME", TmpDir / "home-b"), ("USER", "bob"), ("LOGNAME", "bob"),
    ("TMPDIR", TmpDir / "tmp-b"), ("LANG", "de_DE.UTF-8"), ("LC_ALL", ""),
    ("TZ", ""), ("TERM", "screen"), ("SSL_CERT_FILE", ""),
    ("NIX_SSL_CERT_FILE", TmpDir / "certs-b.pem")]

suite "t_closed_launch_pins_its_environment":

  setup:
    if dirExists(TmpDir):
      removeDir(extendedPath(TmpDir))
    createDir(TmpDir)
    for dir in ["home-a", "home-b", "tmp-a", "tmp-b"]:
      createDir(TmpDir / dir)

  test "1. a host value the launch does not pass changes no key":
    when defined(posix):
      let repoRoot = findRepoRoot()
      discard monitorTools(repoRoot)
      let shared = TmpDir / "shared"
      let a = newCheckout("a")
      var first: BuildRunResult
      withHost(hostA()):
        first = build(repoRoot, a, shared, [copyEdge(a)], lookup = false)
      require first.resultOf(CopyId).launched
      require first.resultOf(CopyId).portable

      let b = newCheckout("deeper" / "b")
      var second: BuildRunResult
      withHost(hostB()):
        second = build(repoRoot, b, shared, [copyEdge(b)], lookup = true)
      check not second.resultOf(CopyId).launched
      check readFile(b / "out" / "copy.txt") == "payload\n"
    else:
      skip("POSIX only: these cases drive `cp`, `sh` and the POSIX pinned " &
        "table; Windows pins its own names")

  test "2. a declared variable is bound by its host value":
    when defined(posix):
      let repoRoot = findRepoRoot()
      discard monitorTools(repoRoot)
      let shared = TmpDir / "shared"
      let a = newCheckout("a")
      withHost([("HOME", TmpDir / "home-a")]):
        let first = build(repoRoot, a, shared, [copyEdge(a, ["HOME"])],
          lookup = false)
        require first.resultOf(CopyId).launched
        require first.resultOf(CopyId).portable
      let b = newCheckout("b")
      withHost([("HOME", TmpDir / "home-b")]):
        check build(repoRoot, b, shared, [copyEdge(b, ["HOME"])],
          lookup = true).resultOf(CopyId).launched
      let c = newCheckout("c")
      withHost([("HOME", TmpDir / "home-a")]):
        check not build(repoRoot, c, shared, [copyEdge(c, ["HOME"])],
          lookup = true).resultOf(CopyId).launched
    else:
      skip("POSIX only: these cases drive `cp`, `sh` and the POSIX pinned " &
        "table; Windows pins its own names")

  test "3. an undeclared read sees the pinned values and a scratch TMPDIR":
    when defined(posix):
      let repoRoot = findRepoRoot()
      let shared = TmpDir / "shared"
      let p = newCheckout("probe")
      withHost(hostA()):
        discard build(repoRoot, p, shared, [probeEdge(p)], lookup = false)
      var seen: seq[(string, string)] = @[]
      for line in readFile(p / "out" / "seen.txt").splitLines():
        let eq = line.find('=')
        if eq > 0:
          seen.add((line[0 ..< eq], line[eq + 1 .. ^1]))
      checkpoint($seen)
      proc value(name: string): string =
        for (n, v) in seen:
          if n == name: return v
        "<missing>"
      check value("HOME") == PinnedHome
      check value("USER") == "reprobuild"
      check value("LOGNAME") == "reprobuild"
      check value("LANG") == "C.UTF-8"
      check value("TZ") == "UTC"
      check value("TERM") == "dumb"
      check value("LC_ALL") == "<unset>"
      check value("SSL_CERT_FILE") == "<unset>"
      check value("NIX_SSL_CERT_FILE") == "<unset>"
      # The engine's scratch directory for the action, under the engine's
      # cache root (`prepareScratchEnvDirs`), never the host's.
      let tmp = value("TMPDIR")
      check tmp != TmpDir / "tmp-a"
      check tmp.startsWith(p.parentDir / "cache" / "scratch-env")
    else:
      skip("POSIX only: these cases drive `cp`, `sh` and the POSIX pinned " &
        "table; Windows pins its own names")
