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

import std/[os, osproc, random, streams, strtabs, strutils, tempfiles, times,
  unittest]

import repro_build_engine
import repro_core/nix_eval
import repro_core/nix_store_roots
import repro_core/process_env
import repro_core/process_streams
import repro_test_support
import repro_test_support/reasoned_skip
import repro_tool_profiles
import io_mon/[capabilities, types, writer]

const RepoMarker = "repro.nim"
const StdlibNixRel = "libs/repro_dsl_stdlib/src/repro_dsl_stdlib/packages/nix"
const PureFlakes = ["appimagetool-1.9.1", "appimage-runtime-20251108",
  "python3-with-modules-1.0.0", "stylus-0.64.0", "go-1.25.4",
  "python3-opentelemetry-1.34.0", "rust-1.94.0", "rust-1.97.1",
  "rust-1.98.1", "nim-2.2.10"]
  ## Every stdlib expression (the stdlib audit, `t_smoke_catalog_audit_m29`,
  ## holds that list to the catalog's declarations).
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

proc processRecord(kind: MonitorRecordKind; pid: int; path: string;
                   detail = ""): MonitorRecord =
  ## One process-tree record, as io-mon writes it.
  let observation =
    case kind
    of mrProcessExec: moExecute
    of mrProcessStart, mrProcessSpawn: moProcessStart
    else: moFileRead
  MonitorRecord(kind: kind, observationKind: observation,
    osPid: uint64(pid), threadId: uint64(pid), path: path, detail: detail)

proc writeCapture(path: string; reads: seq[string];
                  processes: seq[MonitorRecord] = @[]) =
  ## An io-mon capture in io-mon's own encoding: the host's backend profile
  ## records (without them the edge fails closed on the entropy
  ## observability policy instead), the given process-tree records and one
  ## read per path.
  var records = profileRecords(defaultHooksMonitorProfile())
  records.add(processes)
  for read in reads:
    records.add(MonitorRecord(kind: mrFileRead, observationKind: moFileRead,
      osPid: 4242, threadId: 4242, path: read, detail: ""))
  let raw = encodeCanonical(records)
  var text = newString(raw.len)
  if raw.len > 0:
    copyMem(addr text[0], unsafeAddr raw[0], raw.len)
  writeFile(path, text)

const
  EmptyFlakeLock = """{"nodes":{"root":{}},"root":"root","version":7}""" & "\n"
    ## The lock of a flake with no inputs, which mode 1 requires to exist.
  NoNetworkReason = "[host N/A] the open evaluation's request got no " &
    "answer from the server, so there is no network to show the falsifier with"

proc writeProbeFlake(dir, flakeText: string): string =
  ## A mode-1 probe flake: its `flake.nix`, the lock of no inputs and a
  ## `default.nix` that mode 1 never reads.
  createDir(dir)
  writeFile(dir / "flake.nix", flakeText)
  writeFile(dir / "flake.lock", EmptyFlakeLock)
  writeFile(dir / "default.nix", "throw \"mode 1 never reads me\"\n")
  dir

const NoGitReason = "[host N/A] no git on PATH to make the local repository"

var pureFlakeSkipChecked = false
var pureFlakeSkip = ""

proc pureFlakeSkipReason(): string =
  ## Why this host cannot run a pure flake's `nix-eval` edge at all, or "":
  ## no Nix, or no way to run Nix with no network (unprivileged user
  ## namespaces disabled, an `unshare` older than `--map-current-user`), in
  ## which case every pure flake is re-evaluated (mode 2) and nothing here
  ## applies. Asked once.
  if not pureFlakeSkipChecked:
    pureFlakeSkipChecked = true
    if findExe("nix").len == 0:
      pureFlakeSkip = NoNixReason
    else:
      let probe = hostNixEvalIsolator(hostNixExecutable())
      if probe.executable.len == 0:
        pureFlakeSkip = "[host N/A] " & probe.reason
  pureFlakeSkip

proc unreachableFetchFlake(): string =
  ## A flake whose evaluation fetches, locked by a hash, a GitHub archive
  ## that does not exist, at a commit id new on every call, so no cache can
  ## answer for it and the server answers 404. The id is drawn from the
  ## letters `a`-`f` only, so the digits `404` never appear in the URL that
  ## Nix's error text repeats.
  var commit = ""
  for i in 0 ..< 40:
    commit.add("abcdef"[rand(5)])
  let system = nixHostSystem()
  "{\n  outputs = { self }: {\n" &
    "    packages." & system & ".default = builtins.derivation {\n" &
    "      name = \"reprobuild-unreachable-fetch-probe\";\n" &
    "      system = \"" & system & "\";\n      builder = \"/bin/sh\";\n" &
    "      args = [ \"-c\" \"cat ${builtins.fetchTarball {\n" &
    "        url = \"https://github.com/octocat/Hello-World/archive/" &
    commit & ".tar.gz\";\n" &
    "        sha256 = \"0000000000000000000000000000000000000000000000000000\";\n" &
    "      }}/README > $out\" ];\n    };\n  };\n}\n"

proc runOpenEval(edge: BuildAction; output: string):
    tuple[output: string; code: int] =
  ## The edge's own Nix command without its isolation prefix, writing to
  ## `output`: the falsifier, with the network.
  let parts = nixPureFlakeEvalArgvParts(edge.argv)
  let start = nixEvalIsolationPrefix(parts.isolator).len
  var argv = edge.argv[start .. ^1]
  for i in 0 ..< argv.len - 1:
    if argv[i] == "--write-to":
      argv[i + 1] = output
  let env = inheritedEnvTable()
  for entry in edge.env:
    let eq = entry.find('=')
    env[entry[0 ..< eq]] = entry[eq + 1 .. ^1]
  createDir(env["NIX_DATA_HOME"])
  let p = startProcess(argv[0], args = argv[1 .. ^1], env = env,
    options = {poStdErrToStdOut})
  let text = drainStream(p.outputStream)
  let code = p.waitForExit()
  p.close()
  (text, code)

proc git(repo: string; args: openArray[string]): string =
  ## Run `git -C repo args...` with no shell, and return its output.
  let p = startProcess(findExe("git"), args = @["-C", repo] & @args,
    options = {poStdErrToStdOut})
  let output = drainStream(p.outputStream)
  let code = p.waitForExit()
  p.close()
  doAssert code == 0, "git " & $args & ": " & output
  output.strip()

proc commitFile(repo, text: string): string =
  ## Commit `text` as `f` in `repo`, creating it, and return the commit.
  createDir(repo)
  if not dirExists(repo / ".git"):
    discard git(repo, ["init", "-q"])
  writeFile(repo / "f", text)
  discard git(repo, ["add", "f"])
  discard git(repo, ["-c", "user.name=t", "-c", "user.email=t@t", "commit",
    "-qm", "t"])
  git(repo, ["rev-parse", "HEAD"])

proc localGitFlake(repo, rev: string): string =
  let system = nixHostSystem()
  "{\n  outputs = { self }: {\n" &
    "    packages." & system & ".default = builtins.derivation {\n" &
    "      name = \"reprobuild-local-fetchgit-probe\";\n" &
    "      system = \"" & system & "\";\n      builder = \"/bin/sh\";\n" &
    "      args = [ \"-c\" \"cat ${builtins.fetchGit {\n" &
    "        url = \"file://" & repo & "\";\n" &
    "        rev = \"" & rev & "\";\n" &
    "      }}/f > $out\" ];\n    };\n  };\n}\n"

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

# The unreachable-fetch probe needs a URL no earlier run has asked for.
randomize()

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
      if pureFlakeSkipReason().len > 0:
        skip(pureFlakeSkipReason())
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
          # Run behind the host's network isolation, Nix exec'd in its pid.
          check eval.argv[0] == hostNixEvalIsolatorPath()
          check eval.argv[0] in eval.inputs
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

  test "the edge pins the evaluation options no configuration may change":
    # A pinned option on the command line overrides the same setting in any
    # configuration file, so each pin is asserted on the edge's exact argv.
    # `allow-unsafe-native-code-during-evaluation` gives `builtins.exec`, and
    # `plugin-files` loads native code into the evaluator: either would let
    # the evaluation run code that nothing this edge binds names (SEC-762).
    let nixDir = findRepoRoot() / StdlibNixRel
    let edges = nixEvalEdges(nixDir / PureFlakes[0] / "default.nix", store)
    let argv = edges.actions[^1].argv
    proc pinned(name, value: string): bool =
      ## Exactly one `--option <name>` on the argv, and it carries `value`:
      ## a second one for the same name would override the pin.
      var seen = 0
      for i in 0 .. argv.len - 3:
        if argv[i] == "--option" and argv[i + 1] == name:
          inc seen
          if argv[i + 2] != value:
            return false
      seen == 1
    checkpoint($argv)
    check pinned("pure-eval", "true")
    check pinned("allow-import-from-derivation", "false")
    check pinned("accept-flake-config", "false")
    check pinned("allow-unsafe-native-code-during-evaluation", "false")
    check pinned("plugin-files", "")
    check pinned("eval-cache", "false")

  test "the user's Nix and nixpkgs configuration change nothing":
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if pureFlakeSkipReason().len > 0:
        skip(pureFlakeSkipReason())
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
      if pureFlakeSkipReason().len > 0:
        skip(pureFlakeSkipReason())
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

  test "monitored, a pure evaluation is kept and is a hit":
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if pureFlakeSkipReason().len > 0:
        skip(pureFlakeSkipReason())
      else:
        # The real evaluation, under the real monitor. Only the process tree
        # decides: Nix runs alone, its connection to the daemon socket is
        # trusted for this edge, and its entropy is blessed for it, so the
        # record is kept and the second run is a hit.
        let flake = copyStdlibFlake(root)
        let expression = flake / "default.nix"
        let edges = nixEvalEdges(expression, store)
        let evalId = edges.actions[^1].id
        let cache = root / "monitored-cache"
        let first = monitoredRun(edges.actions, cache).resultOf(evalId)
        check first.status == asSucceeded
        check first.launched
        check first.monitorDepfilePath.len > 0
        check first.cachePublishSkipReason == ""
        if first.cachePublishSkipReason.len > 0:
          echo first.cachePublishSkipReason
          echo first.evidence.diagnostics
        let second = monitoredRun(nixEvalEdges(expression, store).actions,
          cache).resultOf(evalId)
        check second.status == asCacheHit
        check not second.launched

  test "a hash-locked remote fetch fails with no network, and only then":
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if pureFlakeSkipReason().len > 0:
        skip(pureFlakeSkipReason())
      else:
        # A flake whose evaluation fetches a tarball locked by its hash, from
        # a URL that is new on every run: no binary cache and no download
        # cache can hold it, so only the network can answer. Behind the
        # edge's isolation it cannot be reached at all, and the edge fails.
        # The falsifier is the same evaluation without the isolation: the
        # server answers it (an HTTP 404, since the archive does not exist),
        # which shows the request went out. Nothing is stored either way. (A
        # path a binary cache does hold still arrives behind the isolation,
        # through the daemon, by the hash written in the tree; that is sound,
        # and measured in Edge-Derived-Identities.md §5.3.)
        let flake = writeProbeFlake(root / "remote", unreachableFetchFlake())
        let edges = nixEvalEdges(flake / "default.nix", store)
        check edges.mode == nemPureFlake
        let isolated = runEval(edges, store)
        check isolated.status == asFailed
        let open = runOpenEval(edges.actions[^1], root / "open.drv")
        check open.code != 0
        if "404" notin open.output:
          echo open.output
          skip(NoNetworkReason)
        else:
          # The server answered the open run; the isolated one never reached
          # it.
          check "404" notin isolated.stderr

  test "a local fetch pinned by its hash is cached, and moves with the hash":
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if pureFlakeSkipReason().len > 0:
        skip(pureFlakeSkipReason())
      elif findExe("git").len == 0:
        skip(NoGitReason)
      else:
        # Pure mode allows a `fetchGit` pinned to a revision, from a
        # repository outside the tree: the revision written in the tree fixes
        # the content. It needs no network, so it evaluates behind the
        # isolation; it is cached, and changing the pinned revision misses.
        let repo = root / "gitrepo"
        let first = commitFile(repo, "one\n")
        let flake = writeProbeFlake(root / "localgit",
          localGitFlake(repo, first))
        let one = runEval(nixEvalEdges(flake / "default.nix", store), store)
        check one.status == asSucceeded
        if one.status != asSucceeded:
          echo one.stderr
        let edges = nixEvalEdges(flake / "default.nix", store)
        let drvOne = readFile(edges.drvPathFile)
        check runEval(nixEvalEdges(flake / "default.nix", store),
          store).status == asCacheHit
        let second = commitFile(repo, "two\n")
        writeFile(flake / "flake.nix", localGitFlake(repo, second))
        let two = runEval(nixEvalEdges(flake / "default.nix", store), store)
        check two.launched
        check two.status == asSucceeded
        check readFile(edges.drvPathFile) != drvOne

  test "monitored, any process but nix keeps no record":
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if pureFlakeSkipReason().len > 0:
        skip(pureFlakeSkipReason())
      else:
        # The edge exactly as built, with its monitor evidence handed to the
        # engine as a capture (`monitorDepfile`), which the engine folds in
        # place of wrapping the command. A capture is the only way to show
        # the process-tree rule a stranger: a pure evaluation spawns nothing
        # (measured), and an argv changed to spawn one is no longer this edge
        # (the case below). The isolator's exec of Nix keeps the record; a
        # second process keeps none, with the refusal class and a diagnostic
        # naming it. The build gets its result either way.
        let flake = copyStdlibFlake(root)
        let expression = flake / "default.nix"
        let nix = hostNixExecutable()
        let isolator = hostNixEvalIsolatorPath()
        proc runWithCapture(processes: seq[MonitorRecord]; cache: string):
            ActionResult =
          var edges = nixEvalEdges(expression, store)
          var eval = edges.actions[^1]
          eval.monitorDepfile = root / (lastPathPart(cache) & ".iomon")
          writeCapture(eval.monitorDepfile, @[flake / "flake.nix"],
            processes)
          edges.actions[^1] = eval
          monitoredRun(edges.actions, cache).resultOf(eval.id)
        # Alone, as measured on a real monitored run: the monitor's root
        # spawn, then in one pid a start of the isolator, a start of Nix and
        # Nix's one exec. The record is kept.
        let rootSpawn = processRecord(mrProcessSpawn, 0, "",
          "io-mon-root-spawn launcher-expected-root")
        let aloneTree = @[rootSpawn,
          processRecord(mrProcessStart, 4242, isolator),
          processRecord(mrProcessStart, 4242, nix),
          processRecord(mrProcessExec, 4242, nix)]
        let alone = runWithCapture(aloneTree, root / "alone-cache")
        check alone.status == asSucceeded
        check alone.cachePublishSkipReason == ""
        # Each of these adds one stranger to that tree, and keeps no record.
        let git = "/nix/store/0000000000000000000000000000000-git/bin/git"
        let strangers = [
          ("a second process's exec", processRecord(mrProcessExec, 4243, git)),
          ("a spawn by a relative name",
            processRecord(mrProcessSpawn, 4242, "git")),
          ("a second process's start",
            processRecord(mrProcessStart, 4243, "")),
          ("a failed exec", processRecord(mrProcessExec, 4242, git,
            "execstatus=failed")),
          ("a second exec of nix", processRecord(mrProcessExec, 4242, nix))]
        # And a capture with no process tree at all says nothing about
        # whether Nix ran alone, so it keeps no record either.
        let empty = runWithCapture(@[], root / "empty-tree-cache")
        check empty.status == asSucceeded
        check "nix-eval-child-process" in empty.cachePublishSkipReason
        for i, (label, stranger) in strangers:
          let crowded = runWithCapture(aloneTree & @[stranger],
            root / ("crowded-cache-" & $i))
          checkpoint(label)
          check crowded.status == asSucceeded
          check "nix-eval-child-process" in crowded.cachePublishSkipReason
          var named = false
          for line in crowded.evidence.diagnostics:
            if "ran more than nix alone" in line:
              named = true
          check named

  test "only the Nix edge itself may carry nix-pure-flake evidence":
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if pureFlakeSkipReason().len > 0:
        skip(pureFlakeSkipReason())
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
        # A program shaped like the monitor's own wrapper in front of the
        # exact argv: `executedImageArgvIndex` finds the payload, but the
        # wrapper is not this engine's monitor driver, so it would run
        # unseen. Not the edge either: it fails unmonitored, where the
        # exception would otherwise have let it run.
        # A real program, so that only the wrapper check can refuse it: it
        # skips the wrapper-shaped arguments and execs the rest.
        let wrapper = root / "not-the-monitor"
        writeFile(wrapper, "#!" & sh & "\n" &
          "while [ \"$1\" != \"--\" ]; do shift; done\nshift\nexec \"$@\"\n")
        setFilePermissions(wrapper, {fpUserRead, fpUserWrite, fpUserExec})
        var disguised = nixEvalEdges(expression, store)
        var fake = disguised.actions[^1]
        fake.argv = @[wrapper, "internal", "io", "monitor", "--depfile",
          root / "fake.iomon", "--"] & fake.argv
        fake.inputs.add(wrapper)
        disguised.actions[^1] = fake
        check runEval(disguised, store).status == asFailed

  test "symbolic links in the tree are evidence, and a lock edit runs again":
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if pureFlakeSkipReason().len > 0:
        skip(pureFlakeSkipReason())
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

  test "a host Nix reached through a linked profile directory is still the edge":
    # A multi-user install puts `/nix/var/nix/profiles/default/bin` on PATH.
    # Where the default profile links to the Nix PACKAGE DIRECTORY (the
    # Determinate installer's layout, measured on the fleet's Linux host),
    # `bin/nix` is a regular file reached through directory links, so only
    # resolving the whole path reaches `/nix/store`. Named outside the store,
    # the stdlib rust flake's `nix-eval` edge was refused by the engine as
    # "not the pure-flake edge" on every cold build: `repro build` and
    # `repro test` failed in tool provisioning, before any action of the
    # project ran. Built here in a temporary directory from the host's real
    # Nix, so the case does not depend on how this host installed it.
    if pureFlakeSkipReason().len > 0:
      skip(pureFlakeSkipReason())
    else:
      let real = expandFilename(findExe("nix"))
      check real.startsWith("/nix/store/")
      let profile = root / "profiles" / "default"
      createDir(parentDir(profile))
      createSymlink(parentDir(parentDir(real)), profile)
      let onPath = profile / "bin" / lastPathPart(real)
      # The shape the defect needs: the name on PATH is not itself a link.
      check fileExists(onPath)
      check not symlinkExists(onPath)
      let savedPath = getEnv("PATH")
      let hadForeign = existsEnv("REPRO_FOREIGN_ENV_NIX")
      let savedForeign = getEnv("REPRO_FOREIGN_ENV_NIX")
      putEnv("PATH", parentDir(onPath) & $PathSep & savedPath)
      delEnv("REPRO_FOREIGN_ENV_NIX")
      try:
        check hostNixExecutable() == real
        # The stdlib flake the observed builds provisioned, evaluated from a
        # copy so that the checkout is never written.
        let source = findRepoRoot() / StdlibNixRel / "rust-1.94.0"
        let flake = root / "rust-flake"
        createDir(flake)
        for kind, path in walkDir(source):
          if kind == pcFile:
            copyFile(path, flake / lastPathPart(path))
        let edges = nixEvalEdges(flake / "default.nix", store)
        check edges.mode == nemPureFlake
        let eval = edges.actions[^1]
        check real in eval.argv
        check real in eval.inputs
        # Unmonitored, the engine runs a monitored-policy edge only when it
        # IS the pure-flake edge; any other is refused.
        let unmonitored = runEval(edges, store)
        check unmonitored.status == asSucceeded
        if unmonitored.status != asSucceeded:
          echo unmonitored.stderr
          for line in unmonitored.evidence.diagnostics:
            echo line
        when defined(linux):
          # Under the real monitor its tree evidence is accepted: no refusal.
          let monitored = monitoredRun(edges.actions,
            root / "profile-monitored-cache").resultOf(eval.id)
          check monitored.status == asSucceeded
          for line in monitored.evidence.diagnostics:
            check "only the nix-eval edge" notin line
          check "only the nix-eval edge" notin monitored.stderr
      finally:
        putEnv("PATH", savedPath)
        if hadForeign:
          putEnv("REPRO_FOREIGN_ENV_NIX", savedForeign)
