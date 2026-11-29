## Each stdlib Nix flake is evaluated by its `nix-eval` edge in pure mode,
## with its lock, and the user's Nix and nixpkgs configuration changes
## nothing.
##
## Edge-Derived-Identities.md §5.3 mode 1 and the amendment "the `nix-eval`
## edge as built". The `nix-eval` edge of a stdlib package whose expression
## file has a flake and a lock beside it:
##
##   * runs the host's Nix in pure mode on the flake's `path:` reference,
##     and writes the same `drvPath` that the test's own `nix eval` gives
##     in a clean environment (§8 V8), and the same as its `default.nix`;
##   * gives that `drvPath` with the environment made hostile: a
##     `NIXPKGS_CONFIG` and a `~/.config/nixpkgs` whose config and overlays
##     throw when read, a user `nix.conf` and a `NIX_CONFIG` that load a
##     plugin that does not exist. Any of them reaching the evaluation
##     fails it;
##   * is a cache hit on the second run, and runs again when a file is
##     added to the flake's tree (directory membership is evidence) or a
##     file in it changes;
##   * under the real monitor, finds nothing outside the tree, the store
##     and Nix's own reads; and the same edge, made to read a file outside
##     first, still gives this build its result but keeps no record, with a
##     diagnostic naming the file (fail closed).
##
## Not asserted: a monitored pure evaluation is not kept today, for two
## reasons other than its reads. Its connection to the Nix daemon socket is a
## monitor loss, and Nix's `getrandom` is unblessed entropy. Nix is the
## action's root process, which the capture attributes to no image, so a
## per-image blessing cannot reach it. Unmonitored, as in the provisioning
## subgraph, it is kept.
##
## Linux only: M19's gates are specified on Linux.
##
## MOCK POLICY -- NO MOCKS. The edges are the real ones (`nixEvalEdges`,
## which `nixToolProvisioningEdges` puts first), run by the real engine
## (`runProvisioningEdges`, or `runBuild` with the real monitor driver)
## against the host's real Nix and the stdlib's real flakes. The cases that
## write into a tree evaluate a copy of one stdlib flake, so the checkout is
## never written. The impure run is the real edge with a shell put in front
## of Nix to read one file: the only way to make a pure evaluation read
## outside, which Nix itself forbids.

import std/[os, osproc, streams, strtabs, strutils, tempfiles, times,
  unittest]

import repro_build_engine
import repro_core/nix_eval
import repro_core/process_streams
import repro_test_support
import repro_test_support/reasoned_skip
import repro_tool_profiles
import io_mon/[capabilities, types, writer]

const RepoMarker = "repro.nim"
const StdlibNixRel = "libs/repro_dsl_stdlib/src/repro_dsl_stdlib/packages/nix"
const PureFlakes = ["appimagetool-1.9.1", "appimage-runtime-20251108",
  "python3-with-modules-1.0.0", "stylus-0.64.0"]
const NoNixReason = "[host N/A] no nix on PATH; the edge runs the host's Nix"
const LinuxOnlyReason = "[platform N/A] M19's gates are specified on Linux"

proc findRepoRoot(): string =
  var dir = parentDir(currentSourcePath())
  while dir.len > 1:
    if fileExists(dir / RepoMarker) and dirExists(dir / StdlibNixRel):
      return dir
    dir = parentDir(dir)
  raise newException(IOError,
    "cannot locate reprobuild repo root from " & currentSourcePath())

proc oracleDrvPath(args: openArray[string]): string =
  ## `nix eval --raw` as the test runs it: a clean environment holding only
  ## `PATH` (the directory of `nix`) and an empty `HOME`.
  let nix = findExe("nix")
  let home = createTempDir("repro-nix-eval-oracle-home-", "")
  defer: removeDir(home)
  let env = newStringTable({"PATH": parentDir(nix), "HOME": home},
    modeCaseSensitive)
  let p = startProcess(nix, args = @["--extra-experimental-features",
    "nix-command flakes", "eval", "--raw"] & @args, env = env,
    options = {poStdErrToStdOut})
  let output = drainStream(p.outputStream)
  let code = p.waitForExit()
  p.close()
  if code != 0:
    raise newException(OSError, "oracle nix eval failed: " & output)
  output.strip()

proc runEval(edges: NixEvalEdges; store: string): ActionResult =
  ## Run the edges and return the `nix-eval` edge's result.
  let last = edges.actions[^1]
  let run = runProvisioningEdges(ProvisioningEdges(actions: edges.actions,
    rootId: last.id), store)
  for item in run.results:
    if item.id == last.id:
      return item
  raise newException(AssertionDefect, "the edge left no result")

var cachedMonitorTools: MonitorTools
var cachedMonitorToolsReady = false

proc monitoredRun(actions: seq[BuildAction]; cacheRoot: string):
    BuildRunResult =
  ## Run `actions` with the real monitor driver, as `repro build` does.
  if not cachedMonitorToolsReady:
    let repoRoot = findRepoRoot()
    cachedMonitorTools = prepareMonitorTools(repoRoot,
      repoRoot / "build" / "test-monitor-nix-eval", "nix-eval")
    putEnv("REPRO_MONITOR_SHIM_LIB", cachedMonitorTools.shim)
    cachedMonitorToolsReady = true
  var config = defaultBuildEngineConfig(cacheRoot)
  config.bypassRunQuota = true
  config.fallbackToRunQuotaBypass = true
  config.maxParallelism = 1'u32
  config.monitorCliPath = cachedMonitorTools.monitorCliPath
  config.monitorCliArgs = cachedMonitorTools.monitorCliArgs
  registerNixEvaluationProvisioners()
  runBuild(graph(actions), config)

proc resultOf(run: BuildRunResult; id: string): ActionResult =
  for item in run.results:
    if item.id == id:
      return item
  raise newException(AssertionDefect, "missing result " & id)

proc writeCapture(path: string; reads: seq[string]) =
  ## An io-mon capture in io-mon's own encoding: the host's backend profile
  ## records (without them the edge fails closed on the entropy
  ## observability policy instead) and one read per path.
  var records = profileRecords(defaultHooksMonitorProfile())
  for read in reads:
    records.add(MonitorRecord(kind: mrFileRead, observationKind: moFileRead,
      osPid: 4242, threadId: 4242, path: read, detail: ""))
  let raw = encodeCanonical(records)
  var text = newString(raw.len)
  if raw.len > 0:
    copyMem(addr text[0], unsafeAddr raw[0], raw.len)
  writeFile(path, text)

proc copyStdlibFlake(root: string): string =
  ## A copy of one stdlib flake, so a case may write into its tree.
  let source = findRepoRoot() / StdlibNixRel / "appimagetool-1.9.1"
  result = root / "flake"
  createDir(result)
  for file in ["flake.nix", "flake.lock", "package.nix"]:
    copyFile(source / file, result / file)
  writeFile(result / "default.nix", "throw \"mode 1 never reads me\"\n")

proc hostileEnvironment(root: string): seq[(string, string)] =
  ## Each value, if it reached the evaluation, would fail it.
  let home = root / "hostile-home"
  createDir(home / ".config/nixpkgs/overlays")
  createDir(home / ".config/nix")
  writeFile(home / ".config/nixpkgs/config.nix",
    "throw \"the user's nixpkgs config was read\"\n")
  writeFile(home / ".config/nixpkgs/overlays/x.nix",
    "throw \"the user's nixpkgs overlay was read\"\n")
  writeFile(root / "nixpkgs-config.nix",
    "throw \"NIXPKGS_CONFIG was read\"\n")
  writeFile(home / ".config/nix/nix.conf",
    "plugin-files = " & root / "no-such-plugin.so" & "\n")
  @[("HOME", home), ("XDG_CONFIG_HOME", home / ".config"),
    ("NIXPKGS_CONFIG", root / "nixpkgs-config.nix"),
    ("NIX_CONFIG", "plugin-files = " & root / "no-such-plugin-either.so")]

suite "the stdlib Nix flakes evaluate pure":
  var root, store: string
  setup:
    root = createTempDir("repro-nix-eval-pure-", "")
    store = root / "store"
  teardown:
    removeDir(root)

  test "each stdlib flake is mode 1 and evaluates to the oracle's drvPath":
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if findExe("nix").len == 0:
        skip(NoNixReason)
      else:
        let nixDir = findRepoRoot() / StdlibNixRel
        for name in PureFlakes:
          let expression = nixDir / name / "default.nix"
          let edges = nixEvalEdges(expression, store)
          check edges.mode == nemPureFlake
          check edges.actions.len == 2
          let archive = edges.actions[0]
          let eval = edges.actions[1]
          check archive.kind == bakForeignProvision
          check archive.argv[0] == NixFlakeArchiveProvisionerName
          check archive.networkMode == netFetch
          check eval.kind == bakProcess
          check eval.networkMode == netDenied
          check eval.cacheable
          check archive.outputs[0] in eval.inputs
          check "pure-eval" in eval.argv
          check "--impure" notin eval.argv
          let res = runEval(edges, store)
          check res.status == asSucceeded
          if res.status != asSucceeded:
            echo res.stderr
          let got = readFile(edges.drvPathFile)
          # The archive receipt names the stdlib's one locked input, nixpkgs.
          let receipt = readFile(archive.outputs[0]).splitLines()
          check receipt.len == 2 and receipt[1] == ""
          check receipt[0].startsWith("/nix/store/") and
            receipt[0].endsWith("-source")
          check got == oracleDrvPath([
            "path:" & nixDir / name & "#packages." & nixHostSystem() &
              ".default.drvPath"])
          check got == oracleDrvPath(["--file", expression, "drvPath"])
          check got.startsWith("/nix/store/") and got.endsWith(".drv")

  test "the user's Nix and nixpkgs configuration change nothing":
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if findExe("nix").len == 0:
        skip(NoNixReason)
      else:
        let nixDir = findRepoRoot() / StdlibNixRel
        var want: seq[string]
        for name in PureFlakes:
          want.add(oracleDrvPath(["path:" & nixDir / name & "#packages." &
            nixHostSystem() & ".default.drvPath"]))
        let hostile = hostileEnvironment(root)
        var saved: seq[(string, string, bool)]
        for (key, value) in hostile:
          saved.add((key, getEnv(key), existsEnv(key)))
          putEnv(key, value)
        defer:
          for (key, value, existed) in saved:
            if existed: putEnv(key, value) else: delEnv(key)
        for i, name in PureFlakes:
          let edges = nixEvalEdges(nixDir / name / "default.nix", store)
          let res = runEval(edges, store)
          check res.status == asSucceeded
          if res.status != asSucceeded:
            echo res.stderr
          else:
            check readFile(edges.drvPathFile) == want[i]

  test "a second run is a hit; a new or changed tree file runs again":
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if findExe("nix").len == 0:
        skip(NoNixReason)
      else:
        let source = findRepoRoot() / StdlibNixRel / "appimagetool-1.9.1"
        let flake = root / "flake"
        createDir(flake)
        for file in ["flake.nix", "flake.lock", "package.nix"]:
          copyFile(source / file, flake / file)
        writeFile(flake / "default.nix", "throw \"mode 1 never reads me\"\n")
        let expression = flake / "default.nix"
        let edges = nixEvalEdges(expression, store)
        let first = runEval(edges, store)
        check first.status == asSucceeded
        check first.launched
        if first.status != asSucceeded:
          echo first.stderr
        let drv = readFile(edges.drvPathFile)
        let second = runEval(nixEvalEdges(expression, store), store)
        check second.status == asCacheHit
        check not second.launched
        writeFile(flake / "NOTES", "a new file in the tree\n")
        let added = runEval(nixEvalEdges(expression, store), store)
        check added.launched
        check added.status == asSucceeded
        if added.status != asSucceeded:
          echo added.stderr
        check readFile(edges.drvPathFile) == drv
        let again = runEval(nixEvalEdges(expression, store), store)
        check again.status == asCacheHit
        writeFile(flake / "package.nix",
          readFile(flake / "package.nix") & "\n# edited\n")
        let edited = runEval(nixEvalEdges(expression, store), store)
        check edited.launched
        check edited.status == asSucceeded
        # The evaluation can see the tree's `lastModified` (its latest mtime,
        # a directory's included) and its files' executable bits, which no
        # content changes with. Each runs it again.
        check runEval(nixEvalEdges(expression, store), store).status ==
          asCacheHit
        setLastModificationTime(flake, getTime() + initDuration(hours = 1))
        let touched = runEval(nixEvalEdges(expression, store), store)
        check touched.launched
        check touched.status == asSucceeded
        setFilePermissions(flake / "package.nix",
          getFilePermissions(flake / "package.nix") + {fpUserExec})
        setLastModificationTime(flake, getTime() + initDuration(hours = 1))
        let executable = runEval(nixEvalEdges(expression, store), store)
        check executable.launched
        check executable.status == asSucceeded

  test "monitored, a pure evaluation passes the read check and a read outside fails closed":
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if findExe("nix").len == 0:
        skip(NoNixReason)
      else:
        let flake = copyStdlibFlake(root)
        let expression = flake / "default.nix"
        # Control: the real evaluation, under the real monitor. Everything
        # Nix reads is in the tree, the store or Nix's own list, so the
        # read check finds nothing to refuse. (Whether the record is then
        # kept is decided by two other gates, not asserted here. The
        # monitor counts Nix's connection to its daemon socket as a loss,
        # and Nix's `getrandom` as unblessed entropy, so a monitored pure
        # evaluation is re-run today. Unmonitored, as in the provisioning
        # subgraph, it is kept; see the case above.)
        let edges = nixEvalEdges(expression, store)
        let evalId = edges.actions[^1].id
        let cache = root / "monitored-cache"
        let first = monitoredRun(edges.actions, cache).resultOf(evalId)
        check first.status == asSucceeded
        check first.launched
        check first.monitorDepfilePath.len > 0
        check first.evidence.monitorReads.len > 0
        for line in first.evidence.diagnostics:
          check "nix-pure-flake" notin line
        check "impure-nix-evaluation" notin first.cachePublishSkipReason

  test "a monitored read outside the tree fails closed":
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if findExe("nix").len == 0:
        skip(NoNixReason)
      else:
        # The edge exactly as built, with its monitor evidence handed to the
        # engine as a capture (`monitorDepfile`), which the engine folds in
        # place of wrapping the command. A capture is the only way to show
        # the check a read outside: Nix in pure mode refuses to make one, and
        # an argv changed to make one is no longer this edge (the case
        # below). The build still gets its result. Reads in the tree and
        # Nix's own keep the record; one read outside keeps none, with the
        # refusal class and a diagnostic naming the file.
        let flake = copyStdlibFlake(root)
        let expression = flake / "default.nix"
        let outside = root / "outside-the-flake.txt"
        writeFile(outside, "not an input of a pure evaluation\n")
        proc runWithCapture(reads: seq[string]; cache: string): ActionResult =
          var edges = nixEvalEdges(expression, store)
          var eval = edges.actions[^1]
          eval.monitorDepfile = root / (lastPathPart(cache) & ".iomon")
          writeCapture(eval.monitorDepfile, reads)
          edges.actions[^1] = eval
          monitoredRun(edges.actions, cache).resultOf(eval.id)
        let treeReads = @[flake / "flake.nix", flake / "flake.lock",
          flake / "package.nix", "/etc/nix/nix.conf"]
        let pure = runWithCapture(treeReads, root / "pure-capture-cache")
        check pure.status == asSucceeded
        check "impure-nix-evaluation" notin pure.cachePublishSkipReason
        let impure = runWithCapture(treeReads & @[outside],
          root / "impure-capture-cache")
        check impure.status == asSucceeded
        check "impure-nix-evaluation" in impure.cachePublishSkipReason
        var named = false
        for line in impure.evidence.diagnostics:
          if "nix-pure-flake" in line and outside in line:
            named = true
        check named

  test "only the Nix edge itself may carry nix-pure-flake evidence":
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if findExe("nix").len == 0:
        skip(NoNixReason)
      else:
        # The real edge with a shell put in front of Nix: it names the same
        # format and the same tree, but it is not the pure evaluation, so the
        # tree says nothing about what it read. It fails, with no monitor
        # (no unmonitored exception) and with one (its evidence is refused).
        let expression = copyStdlibFlake(root) / "default.nix"
        var edges = nixEvalEdges(expression, store)
        var eval = edges.actions[^1]
        # A store-path shell, declared by content like the Nix image is, so
        # that only the comparison of the whole argv can tell it apart.
        let sh = expandFilename(findExe("sh"))
        check sh.startsWith("/nix/store/")
        eval.argv = @[sh, "-c", "exec \"$@\"", "sh"] & eval.argv
        eval.inputs.add(sh)
        edges.actions[^1] = eval
        let unmonitored = runEval(edges, store)
        check unmonitored.status == asFailed
        let monitored = monitoredRun(edges.actions,
          root / "wrapped-cache").resultOf(eval.id)
        check monitored.status == asFailed
        var refused = false
        for line in monitored.evidence.diagnostics:
          if "only the nix-eval edge" in line:
            refused = true
        check refused or "only the nix-eval edge" in monitored.stderr

  test "symbolic links in the tree are evidence, and a lock edit runs again":
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if findExe("nix").len == 0:
        skip(NoNixReason)
      else:
        let flake = copyStdlibFlake(root)
        let expression = flake / "default.nix"
        createDir(root / "elsewhere")
        createSymlink(root / "elsewhere", flake / "link-to-dir")
        createSymlink(root / "no-such-target", flake / "dangling")
        let first = runEval(nixEvalEdges(expression, store), store)
        check first.status == asSucceeded
        if first.status != asSucceeded:
          echo first.stderr
        check runEval(nixEvalEdges(expression, store), store).status ==
          asCacheHit
        # Repointing a link changes the tree Nix copies.
        removeFile(flake / "dangling")
        createSymlink(root / "another-missing-target", flake / "dangling")
        let relinked = runEval(nixEvalEdges(expression, store), store)
        check relinked.launched
        check relinked.status == asSucceeded
        # The lock is the archive edge's key and an input of the evaluation.
        # A formatting-only edit keeps what it locks.
        let lock = flake / "flake.lock"
        writeFile(lock, readFile(lock) & "\n")
        let relocked = runEval(nixEvalEdges(expression, store), store)
        check relocked.launched
        check relocked.status == asSucceeded
