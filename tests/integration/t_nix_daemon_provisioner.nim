## Test: Python Nix Evaluation Daemon & Client Provisioning Integration
##
## This test validates the full integration of the in-repo Python Nix evaluation
## daemon (`tools/reprobuild-nix-daemon/reprobuild-nix-daemon`) and the build
## engine client's `bakForeignProvision` execution flow.
##
## Scenarios Tested:
##   * Scenario 3.1: Cold Start and Materialisation
##     Spins up the daemon, executes the `bakForeignProvision` action for the local
##     flake, asserts that the output receipt is successfully created containing a valid
##     Nix store path, and ensures that the daemon exits successfully.
##   * Scenario 3.2: Provisioner-Reported Dependencies Capture
##     Asserts that the file paths read during flake evaluation (specifically `flake.nix`
##     and `flake.lock`) are returned as `provisionerReportedInputs` within the action
##     result's evidence, that `monitorReads` stays EMPTY (nothing observed this
##     action; it execs nothing), and that the evidence records
##     `evcForeignProvisionerReport` as the source. DA-1f.
##
## Testing Strategy:
##   * Pure, mock-free integration test running against the Python daemon shim
##     and the build engine's socket client logic.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[unittest, os, osproc, streams, strutils, strtabs, tables, json,
  tempfiles, times]
import repro_core/process_env
import repro_core
import repro_core/dependency_gathering
import repro_core/nix_realise
import repro_build_engine
import repro_dev_env_engine
import repro_interface_artifacts
from repro_local_store import ffpChecksum
import repro_tool_profiles
import repro_test_support
import repro_test_support/owned_processes

# Re-entry used by the helper-key test: print the key this process computes
# (run under `unshare --mount` to observe another mount namespace).
if paramCount() == 2 and paramStr(1) == "--print-helper-key":
  echo nixDaemonHelperKey(paramStr(2))
  quit(0)

const RepoMarker = "repro.nim"
const FixtureRelRoot = "tests/fixtures/nix-daemon-local-flake"
const FixtureSelector = ".#hello-sh"
const FixtureExecutable = "bin/reprobuild-nix-daemon-fixture"

proc receiptStorePath(receipt: string): string =
  ## The first output a receipt names, read as its own reader reads it: a
  ## line carries the output's NAR hash after its path.
  let paths = readNixReceiptPaths(receipt)
  if paths.len > 0: paths[0] else: ""

proc findRepoRoot(): string =
  var dir = currentSourcePath().parentDir
  while dir.len > 0:
    if fileExists(dir / RepoMarker) and
        fileExists(dir / "repro_tests.nim"):
      return dir
    let parent = dir.parentDir
    if parent == dir:
      break
    dir = parent
  raise newException(IOError,
    "cannot locate reprobuild repo root from " & currentSourcePath())

proc findNixDaemon(repoRoot: string): string =
  let envBin = getEnv("REPROBUILD_NIX_DAEMON_BIN")
  for candidate in [
    envBin,
    repoRoot / "build" / "reprobuild-nix-daemon",
    repoRoot / "tools" / "reprobuild-nix-daemon" / "reprobuild-nix-daemon",
    repoRoot.parentDir / "reprobuild-nix-daemon" / "build" /
      "reprobuild-nix-daemon"
  ]:
    if candidate.len == 0:
      continue
    if fileExists(candidate):
      when defined(posix):
        let perms = getFilePermissions(candidate)
        if fpUserExec notin perms and fpGroupExec notin perms and
            fpOthersExec notin perms:
          raise newException(IOError,
            "reprobuild-nix-daemon is not executable: " & candidate)
      return candidate
  raise newException(IOError,
    "reprobuild-nix-daemon missing; set REPROBUILD_NIX_DAEMON_BIN")

proc prepareFixtureRoot(repoRoot: string): string =
  let sourceRoot = repoRoot / FixtureRelRoot
  result = createTempDir("repro-nix-daemon-fixture-", "")
  copyFile(sourceRoot / "flake.nix", result / "flake.nix")
  copyFile(sourceRoot / "flake.lock", result / "flake.lock")
  for args in [
    "init -q",
    "add flake.nix flake.lock"
  ]:
    let (output, code) = execCmdEx("git -C " & quoteShell(result) & " " & args)
    if code != 0:
      raise newException(IOError,
        "failed to prepare Nix fixture git index: " & output)

when defined(posix):
  proc makeNonExecutableDaemonCandidate(): string =
    result = getTempDir() / ("reprobuild-nix-daemon-nonexec-" &
      $getCurrentProcessId())
    writeFile(result, "#!/bin/sh\necho should-not-run\n")
    setFilePermissions(result, {fpUserRead, fpUserWrite, fpGroupRead,
      fpOthersRead})

when defined(linux):
  from std/posix import nil

  # A SHARED HELPER UNDER CONCURRENT USE. The cases at the end of the suite
  # run the engine's real client (``executeBuiltinAction`` on a
  # ``bakForeignProvision`` action) against helpers on a private socket
  # directory, with a fake ``nix`` on PATH so a resolution costs milliseconds.

  const StressChildEnv = "REPRO_NIXD_STRESS_CHILD"
  const StressRequests = 12
  const StressMaxRequests = 2_000   ## backstop if ``release`` never appears
  const StressSignalsWanted = 3     ## TERM, INT and KILL, once each
  const StressDeadlineSec = 240.0   ## then release anyway; ``signals`` judges

  proc foreignProvisionAction(selector, receipt, cwd: string): BuildAction =
    BuildAction(
      governingLockIdentity: lockIdentityOutsideSolvedGraph(),
      kind: bakForeignProvision,
      id: "test.foreign.nix.shared." & receipt.extractFilename,
      argv: @["nix", selector],
      outputs: @[receipt],
      cwd: cwd,
      dependencyPolicy: DependencyGatheringPolicy(kind: dgAutomaticMonitor))

  if existsEnv(StressChildEnv):
    # One of several client PROCESSES (the helper is shared between
    # processes, not threads). Records one line per request. Every request
    # names its own selector, so each one is a resolution the helper must
    # run rather than a cache hit.
    #
    # A client does not decide when it is done: it keeps resolving until the
    # stopper creates ``release`` (and at least ``StressRequests`` times).
    # Left to a fixed count, the clients could -- and under a loaded suite
    # did -- finish before the stopper had stopped a single helper, and the
    # case exercised nothing (run 29: "helpers signalled 0 times").
    let workDir = getEnv(StressChildEnv)
    let tag = $getCurrentProcessId()
    # Results go to a file, not a pipe: a client that runs until released
    # could fill a pipe nobody reads until it exits, and then never exit.
    var results = open(workDir / ("client-" & tag & ".out"), fmWrite)
    var i = 0
    while i < StressRequests or (not fileExists(workDir / "release") and
        i < StressMaxRequests):
      let receipt = workDir / ("receipt-" & tag & "-" & $i)
      let res = executeBuiltinAction(foreignProvisionAction(
        "fake#tool-" & tag & "-" & $i, receipt, workDir))
      if res.status == asSucceeded and dirExists(receiptStorePath(receipt)):
        results.writeLine("OK")
      else:
        results.writeLine("FAIL " & res.stderr.strip().replace("\n", " | "))
      results.flushFile()
      inc i
    results.close()
    quit(0)

  type SharedHelperFixture = object
    root: string        ## scratch: fake nix, fake store, wrapper, pid files
    socketDir: string   ## short: sun_path is 108 bytes
    saved: seq[(string, string)]

  proc setEnvSaving(f: var SharedHelperFixture; key, value: string) =
    f.saved.add((key, getEnv(key, "\0unset")))
    putEnv(key, value)

  proc ownHelperPids(f: SharedHelperFixture): seq[int] =
    ## Helpers THIS fixture started: recorded by its wrapper, and still
    ## naming its private socket directory on their command line.
    for kind, path in walkDir(f.root / "pids"):
      let pid = try: parseInt(path.extractFilename) except ValueError: 0
      if pid <= 0:
        continue
      try:
        if f.socketDir in readFile("/proc/" & $pid & "/cmdline"):
          result.add(pid)
      except IOError, OSError:
        discard

  proc openSharedHelperFixture(startDelay = "0"; idleMs = 2_000):
      SharedHelperFixture =
    result.root = createTempDir("repro-nixd-shared-", "")
    result.socketDir = createTempDir("rnd-", "", "/tmp")
    let daemonPath = findNixDaemon(findRepoRoot())
    let fakeBin = result.root / "bin"
    createDir(fakeBin)
    createDir(result.root / "pids")
    createDir(result.root / "store")
    # Each resolution takes a moment, so requests are in flight when a
    # helper is stopped.
    writeFile(fakeBin / "nix", "#!/bin/sh\nfor last; do :; done\nsleep 0.2\n" &
      "d=" & quoteShell(result.root / "store") &
      "/$(printf %s \"$last\" | tr -c 'a-zA-Z0-9' '-')-$$\n" &
      "mkdir -p \"$d/bin\" && printf '%s\\n' \"$d\"\n")
    setFilePermissions(fakeBin / "nix", {fpUserRead, fpUserWrite, fpUserExec})
    let wrapper = result.root / "reprobuild-nix-daemon"
    writeFile(wrapper, "#!/bin/sh\necho $$ > " &
      quoteShell(result.root / "pids") & "/$$\nsleep " & startDelay &
      "\nexec " & quoteShell(daemonPath) & " \"$@\" --idle-exit-ms=" &
      $idleMs & "\n")
    setFilePermissions(wrapper, {fpUserRead, fpUserWrite, fpUserExec})
    result.setEnvSaving("PATH", fakeBin & PathSep & getEnv("PATH"))
    result.setEnvSaving("REPROBUILD_NIX_DAEMON_BIN", wrapper)
    result.setEnvSaving(NixDaemonSocketDirEnv, result.socketDir)
    result.setEnvSaving("USER", "repro-nixd-shared-" & $getCurrentProcessId())

  proc close(f: var SharedHelperFixture) =
    for pid in f.ownHelperPids():
      discard posix.kill(posix.Pid(pid), posix.SIGKILL)
    for i in countdown(f.saved.high, 0):
      let (key, value) = f.saved[i]
      if value == "\0unset": delEnv(key) else: putEnv(key, value)
    removeDir(f.root)
    removeDir(f.socketDir)

suite "Nix Evaluation Daemon and Foreign Provisioner Integration Tests":

  test "dev env repeated uses share acquisition but distinct selectors do not":
    let fixtureRoot = prepareFixtureRoot(findRepoRoot())
    defer: removeDir(fixtureRoot)
    let useDef = InterfaceToolUse(packageSelector: "sh", rawConstraint: "sh",
      nixProvisioning: @[InterfaceNixProvisioning(
        selector: FixtureSelector, executablePath: FixtureExecutable)])
    var other = useDef
    other.nixProvisioning = @[InterfaceNixProvisioning(
      selector: ".#different-sh", executablePath: FixtureExecutable)]
    # Each acquisition is its selector's `nix-eval` edge and the `nix-realise`
    # edge of the `drvPath` it writes (campaign M19 deliverable 5a): two
    # acquisitions, four edges; the repeated use adds none.
    proc realisations(actions: seq[BuildAction]): seq[BuildAction] =
      for action in actions:
        # The realisation is the graph helper's `internal nix-realise`
        # process since campaign M19 deliverable 5b.
        if action.kind == bakProcess and "nix-realise" in action.argv:
          result.add(action)
    let actions = devEnvNixProvisioningActions([useDef, useDef, other],
      tpmNix, fixtureRoot, fixtureRoot)
    check actions.len == 4
    let realised = realisations(actions)
    check realised.len == 2
    check realised[0].id != realised[1].id
    check realised[0].outputs != realised[1].outputs
    # One package acquired twice (two selectors): neither takes the standard
    # receipt, so neither's resolution can read the other's
    # (Edge-Derived-Identities.md §5.4, the amendment "5c-ii, item 4").
    for edge in realised:
      check edge.id.startsWith("nix-provision.")
      check "/nix-provision/" in edge.outputs[0]
    check parseJson(realised[0].builtinText)["drvPathFile"].getStr() in
      realised[0].inputs
    let repeated = devEnvNixProvisioningActions([useDef, useDef],
      tpmNix, fixtureRoot, fixtureRoot)
    check repeated.len == 2
    check realisations(repeated).len == 1
    # Alone, the package's one acquisition takes the standard receipt and
    # id in the activation's store; beside a second selector of the same
    # package (above) it is namespaced.
    check realisations(repeated)[0].id.startsWith("nix-tool-provision.")
    check realisations(repeated)[0].id != realised[0].id
    check devEnvNixProvisioningActions([useDef], tpmPathOnly,
      fixtureRoot, fixtureRoot).len == 0

  when not defined(windows):
    test "dev env selector context is independent of compiler cwd":
      let callerRoot = prepareFixtureRoot(findRepoRoot())
      defer: removeDir(callerRoot)
      let compilerRoot = findRepoRoot()
      let useDef = InterfaceToolUse(packageSelector: "sh", rawConstraint: "sh",
        nixProvisioning: @[InterfaceNixProvisioning(
          selector: FixtureSelector, executablePath: FixtureExecutable)])
      let actions = devEnvNixProvisioningActions([useDef], tpmNix,
        callerRoot / "state", compilerRoot, callerRoot)
      # The selector's evaluation, then its realisation (campaign M19
      # deliverable 5a).
      check actions.len == 2
      let evaluation = actions[0]
      let realisation = actions[^1]
      check evaluation.argv[0] == NixEvalProvisionerName
      check realisation.kind == bakProcess
      check "nix-realise" in realisation.argv
      for action in actions:
        check action.cwd == callerRoot / "state" / "tool-store"
        check action.cwd != compilerRoot
        check action.actionCachePolicy == ffpChecksum
      # The selector is evaluated from the caller's project, not from the
      # compiler's directory: `.#…` names the caller's flake. It is not
      # keyed by that flake's files: an unlocked selector is evaluated on
      # every build, and its realisation is keyed by the `drvPath`.
      check parseJson(evaluation.builtinText)["workspaceRoot"].getStr() ==
        callerRoot
      check not evaluation.cacheable
      check parseJson(realisation.builtinText)["drvPathFile"].getStr() ==
        evaluation.outputs[0]
      let other = devEnvNixProvisioningActions([useDef], tpmNix,
        callerRoot / "other-state", compilerRoot, compilerRoot)
      check evaluation.id != other[0].id
      check evaluation.weakFingerprint != other[0].weakFingerprint
      # The realisation has the standard id in each activation's own store
      # (Edge-Derived-Identities.md §5.4, the amendment "5c-ii, item 4"),
      # so the two share an id; their receipts and command lines are each
      # activation's own, and neither record answers for the other.
      check realisation.outputs != other[^1].outputs
      check realisation.argv != other[^1].argv
      check realisation.weakFingerprint != other[^1].weakFingerprint
      writeFile(callerRoot / "tool.nix", "{}")
      var expressionUse = useDef
      expressionUse.nixProvisioning[0].expressionFile = callerRoot / "tool.nix"
      let expressionActions = devEnvNixProvisioningActions([expressionUse], tpmNix,
        callerRoot / "expression-state", compilerRoot, callerRoot)
      # `tool.nix` is not its directory's `default.nix`, so the fixture's
      # flake beside it does not stand for it: it is re-evaluated, by one
      # `nix-eval` built-in, and the provision edge realises the `drvPath`
      # that edge writes (Edge-Derived-Identities.md §5.3, the amendment "the
      # `nix-eval` edge as built", item 1).
      check expressionActions.len == 2
      check expressionActions[0].argv[0] == NixEvalProvisionerName
      check not expressionActions[0].cacheable
      let realise = expressionActions[^1]
      check realise.kind == bakProcess
      check "nix-realise" in realise.argv
      let drvPathFile = parseJson(realise.builtinText)["drvPathFile"].getStr()
      check drvPathFile == expressionActions[0].outputs[0]
      check drvPathFile in realise.inputs
      # The `nix-realise` edge (M19 deliverable 3): keyed by the `drvPath`,
      # not the expression, and cacheable as this host's store sandbox
      # setting allows.
      check callerRoot / "tool.nix" notin realise.inputs
      check realise.cacheable ==
        nixRealisePolicy(hostNixRealiseSetting()).cacheable

  when not defined(windows):
    # Nix provisions nothing for a Windows host, so there is no edge to
    # inspect there.
    test "a provision edge for a Nix expressionFile realises its drvPath":
      # Until M19 deliverable 3, by owner decision of 2026-10-14
      # (Edge-Derived-Identities.md §7 rider), a Nix tool use with an
      # expressionFile was never served from a cache. Its provision edge is
      # now the `nix-realise` edge of the `drvPath` its evaluation writes
      # (§5.2): cacheable as this host's store sandbox setting allows, while
      # the evaluation in front of it runs every time. A selector-only use
      # takes the same pair since campaign M19 deliverable 5a.
      let fixtureRoot = prepareFixtureRoot(findRepoRoot())
      defer: removeDir(fixtureRoot)
      let selectorOnly = InterfaceToolUse(packageSelector: "sh",
        rawConstraint: "sh",
        nixProvisioning: @[InterfaceNixProvisioning(
          selector: "github:NixOS/nixpkgs/addf7cf5f383a3101ecfba091b98d0a1263dc9b8#bash",
          executablePath: "bin/bash")])
      var withExpression = selectorOnly
      withExpression.nixProvisioning = @[InterfaceNixProvisioning(
        selector: ".#expression-sh", executablePath: FixtureExecutable,
        expressionFile: fixtureRoot / "default.nix")]
      let actions = devEnvNixProvisioningActions(
        [selectorOnly, withExpression, withExpression], tpmNix, fixtureRoot, fixtureRoot)
      # One provision edge per acquisition, the repeated one coalesced, each
      # with its evaluation edge, once: the selector's, and the expression's.
      # The expression's tool store is inside the fixture's flake, so it is
      # re-evaluated (one edge), not a pure flake.
      var provisions: seq[BuildAction]
      for action in actions:
        if action.kind == bakProcess and "nix-realise" in action.argv:
          provisions.add(action)
      check actions.len == 4
      check provisions.len == 2
      for provision in provisions:
        check provision.cacheable ==
          nixRealisePolicy(hostNixRealiseSetting()).cacheable
      for action in actions:
        if action.argv.len > 0 and action.argv[0] == NixEvalProvisionerName:
          check not action.cacheable

  when defined(posix):
    test "production provisioner rejects non-executable REPROBUILD_NIX_DAEMON_BIN":
      let repoRoot = findRepoRoot()
      let fixtureRoot = prepareFixtureRoot(repoRoot)
      defer: removeDir(fixtureRoot)
      let sentinel = makeNonExecutableDaemonCandidate()
      defer: removeFile(sentinel)
      let previousDaemonBin = getEnv("REPROBUILD_NIX_DAEMON_BIN")
      putEnv("REPROBUILD_NIX_DAEMON_BIN", sentinel)
      defer: putEnv("REPROBUILD_NIX_DAEMON_BIN", previousDaemonBin)
      let previousUser = getEnv("USER")
      putEnv("USER", "repro-nix-nonexec-" & $getCurrentProcessId())
      defer: putEnv("USER", previousUser)

      let receiptFile = getTempDir() / ("reprobuild-nonexec-receipt-" &
        $getCurrentProcessId())
      if fileExists(receiptFile):
        removeFile(receiptFile)

      let action = BuildAction(
        governingLockIdentity: lockIdentityOutsideSolvedGraph(),
        kind: bakForeignProvision,
        id: "test.foreign.nix.nonexec-daemon",
        argv: @["nix", FixtureSelector],
        outputs: @[receiptFile],
        cwd: fixtureRoot,
        dependencyPolicy: DependencyGatheringPolicy(kind: dgAutomaticMonitor)
      )

      let res = executeBuiltinAction(action)
      check res.status == asFailed
      check "REPROBUILD_NIX_DAEMON_BIN exists but is not executable" in
        res.stderr
      check not fileExists(receiptFile)

    when defined(linux):
      test "failed daemon startup does not leak connection or process descriptors":
        # A real false process supplies the startup failure. Every connection
        # reaches the kernel; no mock daemon or socket is involved.
        let previousUser = getEnv("USER")
        let previousDaemon = getEnv("REPROBUILD_NIX_DAEMON_BIN")
        putEnv("USER", "repro-failed-start-" & $getCurrentProcessId())
        putEnv("REPROBUILD_NIX_DAEMON_BIN", findExe("false"))
        defer:
          putEnv("USER", previousUser)
          putEnv("REPROBUILD_NIX_DAEMON_BIN", previousDaemon)
        proc descriptorCount(): int =
          for entry in walkDir("/proc/self/fd"):
            inc result
        let before = descriptorCount()
        let action = BuildAction(
          governingLockIdentity: lockIdentityOutsideSolvedGraph(),
          kind: bakForeignProvision,
          id: "test.foreign.nix.failed-start",
          argv: @["nix", FixtureSelector],
          outputs: @[getTempDir() / "repro-failed-start-receipt"],
          cwd: findRepoRoot(),
          dependencyPolicy: DependencyGatheringPolicy(kind: dgAutomaticMonitor))
        for attempt in 0 .. 2:
          let res = executeBuiltinAction(action)
          check res.status == asFailed
          check "Failed to connect or spawn" in res.stderr
        check descriptorCount() == before

    test "direct all-output fallback strips provisioned loader paths":
      let repoRoot = findRepoRoot()
      let daemonPath = findNixDaemon(repoRoot)
      let tempRoot = createTempDir("repro-nix-direct-loader-env-", "")
      defer: removeDir(tempRoot)

      let shellPath = getEnv("SHELL")
      if not shellPath.startsWith("/nix/store/") or
          not fileExists(shellPath) or parentDir(shellPath).extractFilename != "bin":
        skip()
      else:
        let shellStore = parentDir(parentDir(shellPath))
        let executablePath = relativePath(shellPath, shellStore)
        let executableName = shellPath.extractFilename
        let fakeBin = tempRoot / "bin"
        let record = tempRoot / "nix-env.txt"
        createDir(fakeBin)
        let fakeNix = fakeBin / "nix"
        # The derivation is named after the store path, as Nix names a
        # derivation's `out`: the realisation accepts only the requested
        # outputs of the derivation it asked for.
        let fakeDrv = "/nix/store/" & repeat('0', 32) & "-" &
          shellStore.extractFilename[33 .. ^1] & ".drv"
        writeFile(fakeNix, @[
          "#!/bin/sh",
          # Each call's loader path, then its arguments, so a failure names
          # the call that leaked.
          "printf 'LD_LIBRARY_PATH=[%s] %s\\n' \"${LD_LIBRARY_PATH:-}\" " &
            "\"$*\" >> " & quoteShell(record),
          # The selector's evaluation (`nix eval --json --apply`) answers
          # its derivation and default outputs; the realisation's `nix
          # build --json` answers that derivation's `out`, the store path.
          # Anything else (the receipt's `nix path-info`) answers nothing,
          # so the receipt names the path without a NAR hash.
          "case \" $* \" in",
          "  *' eval '*) printf '%s\\n' " & quoteShell($(%*{
            "drvPath": fakeDrv, "outputs": ["out"]})),
          "    ;;",
          "  *' build '*) printf '%s\\n' " & quoteShell($(%*[{
            "drvPath": fakeDrv, "outputs": {"out": shellStore}}])),
          "    ;;",
          "esac",
          ""
        ].join("\n"))
        setFilePermissions(fakeNix, {fpUserRead, fpUserWrite, fpUserExec})

        # The realisation is the graph helper's process beside this engine,
        # run under the monitor that engine names.
        let previousCli = getEnv("REPRO_PUBLIC_CLI_PATH")
        discard useGraphBuiltEngine()
        defer:
          if previousCli.len > 0: putEnv("REPRO_PUBLIC_CLI_PATH", previousCli)
          else: delEnv("REPRO_PUBLIC_CLI_PATH")
        let uniqueUser = "repro-nix-direct-loader-" & $getCurrentProcessId()
        # The client names the socket (``--socket-path``, keyed by the
        # helper's identity), so the wrapper passes its arguments through.
        let daemonWrapper = tempRoot / "reprobuild-nix-daemon"
        writeFile(daemonWrapper, "#!/bin/sh\nexec " & quoteShell(daemonPath) &
          " \"$@\"\n")
        setFilePermissions(daemonWrapper,
          {fpUserRead, fpUserWrite, fpUserExec})

        let previousPath = getEnv("PATH")
        let previousLoaderPath = getEnv("LD_LIBRARY_PATH")
        let previousDaemonBin = getEnv("REPROBUILD_NIX_DAEMON_BIN")
        let previousUser = getEnv("USER")
        putEnv("PATH", fakeBin & PathSep & previousPath)
        putEnv("LD_LIBRARY_PATH", tempRoot / "target-libraries")
        putEnv("REPROBUILD_NIX_DAEMON_BIN", daemonWrapper)
        putEnv("USER", uniqueUser)
        let socketPath = nixDaemonSocketPath(nixDaemonHelperKey(daemonWrapper))
        defer:
          putEnv("PATH", previousPath)
          if previousLoaderPath.len > 0:
            putEnv("LD_LIBRARY_PATH", previousLoaderPath)
          else:
            delEnv("LD_LIBRARY_PATH")
          putEnv("REPROBUILD_NIX_DAEMON_BIN", previousDaemonBin)
          putEnv("USER", previousUser)
          # The helper ``resolveNixTool`` started on this case's private
          # socket, found through the socket itself -- never by pattern,
          # which would also stop a concurrent run's helper.
          discard stopUnixSocketServer(socketPath)
          removeFile(socketPath)

        var useDef = InterfaceToolUse(
          rawConstraint: "loader-fallback",
          packageSelector: "loader-fallback@1.0.0",
          executableName: executableName,
          location: SourceLocation(file: "fixture", line: 1))
        useDef.nixProvisioning = @[InterfaceNixProvisioning(
          packageName: "loader-fallback",
          selector: "fake#loader-fallback",
          executablePath: executablePath,
          packageId: "loader-fallback.1.0.0",
          lockIdentity: "fake#loader-fallback",
          location: SourceLocation(file: "fixture", line: 2))]

        let profile = resolveNixTool(useDef)
        check profile.resolvedExecutablePath == shellPath
        # Every Nix the resolution started -- the evaluation, the
        # realisation's build, and the receipt's store query -- ran with no
        # provisioned loader path.
        let recorded = readFile(record).strip().splitLines()
        check recorded.len >= 2
        # The realisation's build is among them, so a lost realisation call
        # cannot pass for a stripped one.
        var built = false
        for line in recorded:
          if " build " in line & " ":
            built = true
        check built
        for line in recorded:
          checkpoint line
          check line.startsWith("LD_LIBRARY_PATH=[] ")

  test "Scenario 3.1 & 3.2: Cold start, resolution, and dependency tracking":
    let repoRoot = findRepoRoot()
    let fixtureRoot = prepareFixtureRoot(repoRoot)
    defer: removeDir(fixtureRoot)
    let daemonPath = findNixDaemon(repoRoot)
    let previousDaemonBin = getEnv("REPROBUILD_NIX_DAEMON_BIN")
    putEnv("REPROBUILD_NIX_DAEMON_BIN", daemonPath)
    defer: putEnv("REPROBUILD_NIX_DAEMON_BIN", previousDaemonBin)
    let previousUser = getEnv("USER")
    putEnv("USER", "repro-nix-provisioner-" & $getCurrentProcessId())
    defer: putEnv("USER", previousUser)
    # The helper this case starts listens on a socket named after the
    # per-run USER above, so stopping that socket's server stops this run's
    # helper and no other run's. Without it the helper lingers until its
    # idle timeout. The socket's lock and log files are this run's alone
    # too, so they go with it instead of accumulating in the socket dir.
    let helperSocket = nixDaemonSocketPath(nixDaemonHelperKey(daemonPath))
    defer:
      discard stopUnixSocketServer(helperSocket)
      for path in [helperSocket, helperSocket & ".lock", helperSocket & ".log"]:
        removeFile(path)

    # Assert daemon binary is built and present
    check fileExists(daemonPath)

    # Prepare build receipt path
    let receiptDir = repoRoot / "build" / "test-foreign"
    let receiptFile = receiptDir / "reprobuild.receipt"
    if fileExists(receiptFile):
      removeFile(receiptFile)
    createDir(receiptDir)

    # Setup the bakForeignProvision action. Use a lightweight package already
    # present in the dev shell; this verifies real materialization without
    # rebuilding the full repo package.
    let action = BuildAction(
      governingLockIdentity: lockIdentityOutsideSolvedGraph(),
      kind: bakForeignProvision,
      id: "test.foreign.nix.resolve",
      argv: @["nix", FixtureSelector],
      outputs: @[receiptFile],
      cwd: fixtureRoot,
      dependencyPolicy: DependencyGatheringPolicy(kind: dgAutomaticMonitor)
    )

    # Execute the builtin action (which spawns the daemon and performs socket query)
    let res = executeBuiltinAction(action)

    # Assert success status
    if res.status != asSucceeded:
      echo "=== Action Failed ==="
      echo "Stdout: ", res.stdout
      echo "Stderr: ", res.stderr
      echo "Reason: ", res.reason
      echo "====================="

    check res.status == asSucceeded
    check res.exitCode == 0

    # Verify receipt output contains a valid Nix store path
    check fileExists(receiptFile)
    let storePath = receiptStorePath(receiptFile)
    check storePath.startsWith("/nix/store/")
    check fileExists(storePath / FixtureExecutable)
    checkpoint("Resolved store path: " & storePath)

    # Verify the daemon-reported dependencies carry the actual local flake
    # inputs used for resolution.
    #
    # DA-1f — THE CHANNEL IS `provisionerReportedInputs`, NOT `monitorReads`,
    # and the difference is the subject rather than a rename. These paths come
    # out of a JSON reply this process parsed; io-mon observed none of them
    # and could not have, because the action execs nothing — it opens a unix
    # socket and `reprobuild-nix-daemon` evaluates on its behalf. Putting them
    # in the monitor's channel made a derived peer attribution
    # indistinguishable from an observation, which is the shape
    # `reprobuild-specs/Dependency-Observation-Attribution.md` rule 7 forbids.
    # The report is kept — it is class-3 DERIVED attribution and strictly
    # better than anything a monitor could supply here — and it is named.
    let reads = res.evidence.provisionerReportedInputs
    check reads.len > 0

    var foundFlakeNix = false
    var foundFlakeLock = false
    for path in reads:
      if path == "flake.nix":
        foundFlakeNix = true
      if path == "flake.lock":
        foundFlakeLock = true

    check foundFlakeNix
    check foundFlakeLock
    checkpoint("Provisioner-reported dependencies: " & $reads)

    # THE OTHER HALF, AND THE ONE A RENAME WOULD NOT HAVE BOUGHT. The monitor
    # channel must be EMPTY: nothing observed this action, and the engine must
    # not claim otherwise. Re-pointing the assignment back at `monitorReads`
    # reddens here even though every assertion above would still pass.
    check res.evidence.monitorReads.len == 0
    # And the report says who filled it. A set that is populated but unmarked
    # is the state DA-1f found everywhere else in this engine.
    check evcForeignProvisionerReport in res.evidence.evidenceProvenance
    check evcMonitorCapture notin res.evidence.evidenceProvenance

    # Clean up receipt
    removeFile(receiptFile)

    # The helper is on the socket the teardown stops, so the teardown is not
    # aimed at nothing; stopping it leaves nothing listening there.
    check unixSocketServerPid(helperSocket) > 0
    check stopUnixSocketServer(helperSocket)
    check unixSocketServerPid(helperSocket) == -1

  when defined(posix):
    test "reported flake inputs are relative to a symlinked action cwd":
      let repoRoot = findRepoRoot()
      let fixtureRoot = prepareFixtureRoot(repoRoot)
      defer: removeDir(fixtureRoot)
      let aliasRoot = createTempDir("repro-nix-daemon-alias-", "")
      defer: removeDir(aliasRoot)
      let linkedRoot = aliasRoot / "workspace"
      createSymlink(fixtureRoot, linkedRoot)
      defer: removeFile(linkedRoot)
      require symlinkExists(linkedRoot)
      require expandFilename(linkedRoot) == expandFilename(fixtureRoot)
      require linkedRoot != expandFilename(linkedRoot)

      let previousDaemonBin = getEnv("REPROBUILD_NIX_DAEMON_BIN")
      putEnv("REPROBUILD_NIX_DAEMON_BIN", findNixDaemon(repoRoot))
      defer: putEnv("REPROBUILD_NIX_DAEMON_BIN", previousDaemonBin)
      let previousUser = getEnv("USER")
      putEnv("USER", "repro-nix-provisioner-alias-" & $getCurrentProcessId())
      defer: putEnv("USER", previousUser)
      # As in Scenario 3.1: this run's helper, found through its private
      # socket, is stopped when the case ends.
      let helperSocket = nixDaemonSocketPath(
        nixDaemonHelperKey(findNixDaemon(repoRoot)))
      defer:
        discard stopUnixSocketServer(helperSocket)
        for path in [helperSocket, helperSocket & ".lock",
            helperSocket & ".log"]:
          removeFile(path)

      # This explicit alias reproduces /var -> /private/var on macOS even
      # when the host's temporary directory itself has no symlink component.
      let receipt = aliasRoot / "receipt"
      let res = executeBuiltinAction(BuildAction(
        governingLockIdentity: lockIdentityOutsideSolvedGraph(),
        kind: bakForeignProvision,
        id: "test.foreign.nix.symlink-cwd",
        argv: @["nix", FixtureSelector],
        outputs: @[receipt],
        cwd: linkedRoot,
        dependencyPolicy: DependencyGatheringPolicy(kind: dgAutomaticMonitor)))
      checkpoint(res.stderr)
      require res.status == asSucceeded
      require fileExists(receipt)
      check fileExists(receiptStorePath(receipt) / FixtureExecutable)
      let reads = res.evidence.provisionerReportedInputs
      checkpoint("Symlink cwd: " & linkedRoot)
      checkpoint("Canonical cwd: " & expandFilename(linkedRoot))
      checkpoint("Provisioner-reported dependencies: " & $reads)
      check "flake.nix" in reads
      check "flake.lock" in reads
      check res.evidence.monitorReads.len == 0
      check evcForeignProvisionerReport in res.evidence.evidenceProvenance
      check evcMonitorCapture notin res.evidence.evidenceProvenance

      # A tool's evaluation workspace can differ from the action's cwd.
      # Keep those reads too, expressed relative to the canonical cwd.
      let outsideRoot = prepareFixtureRoot(repoRoot)
      defer: removeDir(outsideRoot)
      let outsideReceipt = aliasRoot / "outside-receipt"
      let outside = executeBuiltinAction(BuildAction(
        governingLockIdentity: lockIdentityOutsideSolvedGraph(),
        kind: bakForeignProvision,
        id: "test.foreign.nix.symlink-cwd.outside",
        argv: @["nix", FixtureSelector],
        outputs: @[outsideReceipt],
        cwd: linkedRoot,
        builtinText: $(%*{"workspaceRoot": outsideRoot}),
        dependencyPolicy: DependencyGatheringPolicy(kind: dgAutomaticMonitor)))
      checkpoint(outside.stderr)
      require outside.status == asSucceeded
      require fileExists(outsideReceipt)
      check fileExists(receiptStorePath(outsideReceipt) / FixtureExecutable)
      let outsideReads = outside.evidence.provisionerReportedInputs
      checkpoint("Outside dependencies: " & $outsideReads)
      for name in ["flake.nix", "flake.lock"]:
        let expected = relativePath(expandFilename(outsideRoot / name),
          expandFilename(linkedRoot))
        require expected.startsWith(".." & DirSep)
        check expected in outsideReads
      check outside.evidence.monitorReads.len == 0
      check evcForeignProvisionerReport in outside.evidence.evidenceProvenance
      check evcMonitorCapture notin outside.evidence.evidenceProvenance

      check unixSocketServerPid(helperSocket) > 0
      check stopUnixSocketServer(helperSocket)
      check unixSocketServerPid(helperSocket) == -1

  when defined(linux):
    test "a helper slower to start than two seconds is waited for":
      # Measured on a host running a full suite (load ~180 on 32 cores): the
      # Python helper took 0.26-3.3 s from exec to listening. The client
      # waited a fixed 2 s and reported "Failed to connect or spawn
      # reprobuild-nix-daemon" for every slower start.
      var f = openSharedHelperFixture(startDelay = "3")
      defer: f.close()
      let receipt = f.root / "receipt-slow"
      let res = executeBuiltinAction(foreignProvisionAction("fake#slow",
        receipt, f.root))
      checkpoint(res.stderr)
      check res.status == asSucceeded
      check dirExists(receiptStorePath(receipt))

    test "an edge with a relative or empty cwd sends an absolute root":
      # The helper is shared and runs from ``/``, so it refuses a missing or
      # relative ``workspaceRoot`` instead of resolving one against its own
      # directory. A relative edge ``cwd`` is relative to the engine, as it
      # is for every other builtin edge, so the engine must make the root
      # absolute before it asks; otherwise the helper's refusal is what the
      # edge reports.
      var f = openSharedHelperFixture()
      defer: f.close()
      let relativeRoot = relativePath(f.root, getCurrentDir())
      require not relativeRoot.isAbsolute
      for (label, cwd) in [("relative", relativeRoot), ("empty", "")]:
        let receipt = f.root / ("receipt-" & label & "-cwd")
        let res = executeBuiltinAction(foreignProvisionAction(
          "fake#" & label & "-cwd", receipt, cwd))
        checkpoint(label & ": " & res.stderr)
        check res.status == asSucceeded
        check "not an absolute path" notin res.stderr
        check "missing workspaceRoot" notin res.stderr
        check fileExists(receipt)

    test "the helper socket is keyed by the helper's identity":
      # Every worktree, package and CI checkout resolves its own helper file,
      # and one socket per user let whichever started first answer for all
      # of them, older semantics included.
      let root = createTempDir("repro-nixd-key-", "")
      defer: removeDir(root)
      writeFile(root / "a", "#!/bin/sh\necho a\n")
      writeFile(root / "b", "#!/bin/sh\necho b\n")
      writeFile(root / "c", "#!/bin/sh\necho a\n")
      let keyA = nixDaemonHelperKey(root / "a")
      check keyA.len == 16
      check keyA == nixDaemonHelperKey(root / "c")
      check keyA != nixDaemonHelperKey(root / "b")
      check nixDaemonHelperKey(root / "missing") == ""
      # A caller whose nix caches live elsewhere gets its own helper: one
      # started under a private XDG_CACHE_HOME kept that directory after the
      # caller deleted it, and every other caller's fetches failed.
      let previousCache = getEnv("XDG_CACHE_HOME")
      putEnv("XDG_CACHE_HOME", root / "private-cache")
      check nixDaemonHelperKey(root / "a") != keyA
      if previousCache.len > 0: putEnv("XDG_CACHE_HOME", previousCache)
      else: delEnv("XDG_CACHE_HOME")
      check nixDaemonHelperKey(root / "a") == keyA
      # A caller in another mount namespace (an agent sandbox sharing /tmp
      # but not $HOME) must not be served by this one's helper: the helper
      # cannot open the caller's paths. Needs unprivileged user namespaces.
      if hostOs == "linux" and nixHelperMountNamespace().len > 0:
        let unshareExe = findExe("unshare")
        if unshareExe.len > 0:
          let probe = execCmdEx(quoteShell(unshareExe) &
            " --user --map-root-user --mount readlink /proc/self/ns/mnt")
          if probe.exitCode == 0:
            check probe.output.strip() != nixHelperMountNamespace()
            let probeKey = execCmdEx(quoteShell(unshareExe) &
              " --user --map-root-user --mount " &
              quoteShell(getAppFilename()) & " --print-helper-key " &
              quoteShell(root / "a"))
            check probeKey.exitCode == 0
            check probeKey.output.strip().len == 16
            check probeKey.output.strip() != keyA
      let previousDir = getEnv(NixDaemonSocketDirEnv)
      putEnv(NixDaemonSocketDirEnv, root)
      defer: putEnv(NixDaemonSocketDirEnv, previousDir)
      check nixDaemonSocketPath(keyA).parentDir == root
      check keyA in nixDaemonSocketPath(keyA).extractFilename
      check nixDaemonSocketPath(keyA) != nixDaemonSocketPath(
        nixDaemonHelperKey(root / "b"))

    test "concurrent clients are served while helpers are stopped under them":
      # Several client processes share one helper while it is stopped by pid
      # (TERM, INT and KILL in turn) every few hundred milliseconds -- what a
      # suite runner does to the helper each time the case that started it
      # finishes, and what an agent stopping "its" helper does to everyone.
      var f = openSharedHelperFixture(idleMs = 400)
      defer: f.close()
      var children: seq[Process] = @[]
      for i in 0 ..< 4:
        var env = inheritedEnvTable()
        env[StressChildEnv] = f.root
        children.add(startProcess(getAppFilename(), env = env,
          options = {poParentStreams}))
      # Each helper is stopped once it has been up for 1.5-3.9 s -- the
      # lifetime of the case that happened to start it. A stopper that ends
      # every helper before it can finish a request leaves nothing that could
      # serve, which is not the situation being modelled.
      #
      # The STOPPER ends the case, not the clients: they keep requesting until
      # it has sent TERM, INT and KILL to a helper, so every signal lands
      # while all four clients are still mid-flight, on every run, however
      # loaded the host. ``signalledWhileServing`` counts only signals sent
      # while every client was still running, and is what the guard reads.
      var signals = 0
      var signalledWhileServing = 0
      var firstSeen = initTable[int, float]()
      let deadline = epochTime() + StressDeadlineSec
      var released = false
      while true:
        var running = 0
        for child in children:
          if child.running:
            inc running
        if running == 0:
          break
        if not released and (signalledWhileServing >= StressSignalsWanted or
            epochTime() > deadline):
          writeFile(f.root / "release", "")
          released = true
        sleep(100)
        let now = epochTime()
        for pid in f.ownHelperPids():
          if pid notin firstSeen:
            firstSeen[pid] = now
          elif now - firstSeen[pid] >= 1.5 + float(pid mod 4) * 0.8:
            let sig = [posix.SIGTERM, posix.SIGINT, posix.SIGKILL][signals mod 3]
            if posix.kill(posix.Pid(pid), sig) == 0:
              inc signals
              if not released and running == children.len:
                inc signalledWhileServing
      var ok = 0
      var failures: seq[string] = @[]
      for child in children:
        let exitCode = child.waitForExit()
        if exitCode != 0:
          failures.add("client " & $child.processID & " exited " & $exitCode)
        let outFile = f.root / ("client-" & $child.processID & ".out")
        let lines = try: readFile(outFile).splitLines()
                    except IOError: @["no results from client " & $child.processID]
        child.close()
        for line in lines:
          if line == "OK":
            inc ok
          elif line.len > 0:
            failures.add(line)
      checkpoint("helpers signalled " & $signals & " times (" &
        $signalledWhileServing & " while every client was mid-flight); " &
        $ok & " requests served; failures: " & failures.join("\n"))
      # Anti-vacuity: the stopper must have stopped helpers UNDER the clients.
      check signals > 0
      check signalledWhileServing >= StressSignalsWanted
      check failures.len == 0
      check ok >= 4 * StressRequests
