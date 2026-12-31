## A FAILED PROVIDER COMPILE MUST SAY HOW IT ENDED.
##
## A provider compile run under `repro exec` crashed before writing a byte (a
## hook library preloaded into every monitored process recursed until the
## stack overflowed), and the whole report `repro exec` gave was
##
##     repro exec: error: __repro_provider_compile asFailed
##
## The report is built from the action's captured output, and a process killed
## by a signal leaves none. It has to carry the signal or exit status the
## engine recorded, and say plainly that the action wrote nothing, so the
## failure can be read from the output the caller keeps. A blocked action
## names the action that blocked it.
##
## NO MOCKS. A real engine run (`runBuild`) of real `sh` actions, one of which
## kills itself with SIGSEGV without writing a byte, read through the shipped
## `providerCompileFailure` (repro_dev_env_engine) and `describeFailedAction`
## (repro_build_engine), which the dev-env and profile-compile edges share.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[os, strutils, tempfiles, unittest]
from std/unicode import validateUtf8
when defined(posix):
  import std/posix
import repro_test_support/reasoned_skip

import repro_build_engine
import repro_core
import repro_dev_env_engine

const NoShell = "no `sh` on PATH; the actions under test are shell scripts"

proc byId(res: BuildRunResult; id: string): ActionResult =
  for item in res.results:
    if item.id == id:
      return item
  raise newException(ValueError, "missing result " & id)

proc shellAction(sh, root, id, script: string;
                 deps: openArray[string] = []): BuildAction =
  action(id, [sh, "-c", script], cwd = root, deps = deps,
    weakFingerprint = weakFingerprintFromText("provider-failure." & id),
    governingLockIdentity = lockIdentityOutsideSolvedGraph())

proc build(root: string; actions: openArray[BuildAction]): BuildRunResult =
  var config = defaultBuildEngineConfig(root / "cache")
  config.bypassRunQuota = true
  config.maxParallelism = 1'u32
  runBuild(graph(actions), config)

suite "a failed provider compile says how it ended":

  test "a silent crash names the signal and its empty output":
    when not defined(posix):
      skip("a process killed by a signal is a POSIX outcome")
    else:
      let sh = findExe("sh")
      if sh.len == 0:
        skip(NoShell)
      else:
        let root = createTempDir("repro-provider-failure-", "")
        defer: removeDir(root)
        let res = build(root, [
          shellAction(sh, root, "__repro_provider_compile", "kill -SEGV $$"),
          shellAction(sh, root, "after", "true",
            deps = ["__repro_provider_compile"])])
        let crashed = res.byId("__repro_provider_compile")
        checkpoint("status=" & $crashed.status & " exit=" & $crashed.exitCode &
          " signal=" & $crashed.termSignal)
        require crashed.status == asFailed
        require crashed.launched
        require crashed.stdout.len == 0 and crashed.stderr.len == 0
        # The launch reports a signal death as exit code -1, so the signal is
        # the only part of the result that says the process crashed.
        require crashed.termSignal == int(SIGSEGV)

        let report = providerCompileFailure(res)
        checkpoint(report)
        # Before the fix the report was exactly this line and nothing else.
        check report != "__repro_provider_compile asFailed"
        check report.startsWith("__repro_provider_compile asFailed")
        check ("killed by signal " & $int(SIGSEGV)) in report
        check "wrote nothing to stdout or stderr" in report

        let blocked = describeFailedAction(res.byId("after"))
        checkpoint(blocked)
        check res.byId("after").status == asBlocked
        check "blocked by __repro_provider_compile" in blocked

  test "an action that wrote output is reported with that output":
    let sh = findExe("sh")
    if sh.len == 0:
      skip(NoShell)
    else:
      let root = createTempDir("repro-provider-failure-", "")
      defer: removeDir(root)
      let res = build(root, [shellAction(sh, root, "__repro_provider_compile",
        "echo 'Error: undeclared identifier' >&2; exit 3")])
      let report = providerCompileFailure(res)
      checkpoint(report)
      check "exit code 3" in report
      check "killed by signal" notin report
      check "Error: undeclared identifier" in report
      check "wrote nothing" notin report

suite "a failure that never launched still says why":

  test "an unlaunched failure reports its recorded cause, not just the id":
    # The shape of the reported `__repro_provider_compile asFailed`: the
    # engine failed the action before launching it, so there is no exit code
    # and no output; the cause lives in `missingOutputs`, the evidence
    # diagnostics or `reason`.
    let missing = ActionResult(id: "__repro_provider_compile",
      status: asFailed, missingOutputs: @["/o/provider"])
    check "/o/provider" in describeFailedAction(missing)
    var evidence = ActionResult(id: "__repro_provider_compile",
      status: asFailed)
    evidence.evidence.diagnostics.add("dependency report missing: /x.iomon")
    check "dependency report missing: /x.iomon" in describeFailedAction(evidence)
    let reasoned = ActionResult(id: "__repro_provider_compile",
      status: asFailed, reason: "monitor-plan-refused")
    check "monitor-plan-refused" in describeFailedAction(reasoned)
    let bare = describeFailedAction(ActionResult(
      id: "__repro_provider_compile", status: asFailed))
    check bare != "__repro_provider_compile asFailed"
    check "did not launch" in bare

  test "a failed edge leaves a log and the report names it":
    let root = createTempDir("repro-provider-failure-", "")
    defer: removeDir(root)
    let outDir = root / "dev-env"
    let report = recordEdgeFailure(outDir, "provider-compile-failure",
      "__repro_provider_compile asFailed (exit code 1)\nboom")
    let logPath = outDir / "provider-compile-failure.log"
    check fileExists(logPath)
    check "boom" in readFile(logPath)
    check ("full report: " & logPath) in report

  test "an unwritable log directory does not replace the failure":
    let root = createTempDir("repro-provider-failure-", "")
    defer: removeDir(root)
    writeFile(root / "file", "")
    let report = recordEdgeFailure(root / "file" / "sub", "x", "the failure")
    check report.startsWith("the failure")
    check "could not be written" in report

suite "every provider-compile failure site leaves a log":

  test "a real failed compile is logged beside the provider artifact":
    let sh = findExe("sh")
    if sh.len == 0:
      skip(NoShell)
    else:
      let root = createTempDir("repro-provider-failure-", "")
      defer: removeDir(root)
      let res = build(root, [shellAction(sh, root, "__repro_provider_compile",
        "echo 'Error: undeclared identifier' >&2; exit 3")])
      let artifact = root / "out" / "provider.artifact"
      let report = providerCompileFailureWithLog(res, artifact)
      let logPath = root / "out" / "provider-compile-failure.log"
      check fileExists(logPath)
      check "Error: undeclared identifier" in readFile(logPath)
      check "exit code 3" in report
      check ("full report: " & logPath) in report

suite "a blocked provider compile reports the edge that blocked it":
  # `repro exec`, `repro test` and dev-env preparation print this report on
  # stderr, and a CI job keeps nothing else: the `full report` file under
  # `.repro/dev-env/` is not uploaded. It printed only
  # `__repro_provider_compile asBlocked (blocked by nix-eval.rust-1.94.0.<id>)`,
  # so the cause could not be read from the job.

  test "a real run: the failing edge's own output follows the blocked one":
    let sh = findExe("sh")
    if sh.len == 0:
      skip(NoShell)
    else:
      let root = createTempDir("repro-provider-failure-", "")
      defer: removeDir(root)
      # The compile is listed first, as in the activation's graph, and is
      # blocked through a provisioning edge by the edge that failed.
      let res = build(root, [
        shellAction(sh, root, "__repro_provider_compile", "true",
          deps = ["nix-tool-provision.fixture"]),
        shellAction(sh, root, "nix-tool-provision.fixture", "true",
          deps = ["nix-eval.fixture"]),
        shellAction(sh, root, "nix-eval.fixture",
          "echo 'the edge s own reason: no flake output default' >&2; exit 4")])
      require res.byId("__repro_provider_compile").status == asBlocked
      require res.byId("nix-eval.fixture").status == asFailed
      let report = providerCompileFailure(res)
      checkpoint(report)
      check report.startsWith("__repro_provider_compile asBlocked")
      check "the edge that blocked it: " in report
      check "the edge s own reason: no flake output default" in report
      check "nix-eval.fixture asFailed (exit code 4)" in report

  test "an engine refusal is printed although the edge wrote a warning":
    # The container runners' case: the edge's process wrote Nix's ordinary
    # warning behind network isolation, and the engine refused the edge's
    # evidence. `describeFailedAction` leaves the diagnostics out when there
    # is output, so the refusal never reached the report.
    var edge = ActionResult(id: "nix-eval.fixture-tool.0123456789ab",
      status: asFailed, launched: true, exitCode: 0,
      stderr: "warning: you don't have Internet access; disabling some " &
        "network-dependent features\n")
    edge.evidence.diagnostics.add("action 'nix-eval.fixture-tool.0123456789ab' " &
      "declares nix-pure-flake evidence, which only the nix-eval edge of a " &
      "pure locked flake carries")
    let compile = ActionResult(id: "__repro_provider_compile",
      status: asBlocked, blockedBy: edge.id)
    let report = providerCompileFailure(BuildRunResult(
      results: @[compile, edge]))
    checkpoint(report)
    check "declares nix-pure-flake evidence" in report
    check "you don't have Internet access" in report
    # The cause comes before the output.
    check report.find("declares nix-pure-flake evidence") <
      report.find("you don't have Internet access")

  test "the bound keeps the end, where the error is, on a UTF-8 border":
    # A failing realisation writes its progress first, one line per path it
    # fetched, and its error last. Multi-byte characters everywhere, so any
    # cut that is not on a character's border shows.
    var progress = ""
    for i in 0 ..< 400:
      progress.add("copying " & repeat("→", 16) & " path " & $i &
        " from 'https://cache.example.invalid'...\n")
    let error = "error: builder for '/nix/store/x-tool.drv' failed with " &
      "exit code 2 →"
    let edge = ActionResult(id: "nix-eval.big", status: asFailed,
      launched: true, exitCode: 1, stderr: progress & error & "\n")
    let compile = ActionResult(id: "__repro_provider_compile",
      status: asBlocked, blockedBy: edge.id)
    let report = providerCompileFailure(BuildRunResult(
      results: @[compile, edge]))
    checkpoint(report)
    check report.len < 4096 + 512
    check "nix-eval.big asFailed (exit code 1)" in report
    check error in report
    check "bytes left out" in report
    # The first progress line is kept as well: the head says what started.
    check ("copying " & repeat("→", 4)) in report
    check validateUtf8(report) == -1
    # The bound itself, at every cut position near a multi-byte character.
    for limit in 200 .. 260:
      let cut = boundedText(progress & error, limit)
      check validateUtf8(cut) == -1
      check cut.len <= limit
      check cut.endsWith(error)

  test "long diagnostics do not push the edge's error out":
    var edge = ActionResult(id: "nix-eval.noisy", status: asFailed,
      launched: true, exitCode: 1,
      stderr: "error: the edge's own last word\n")
    for i in 0 ..< 200:
      edge.evidence.diagnostics.add("diagnostic " & $i &
        ": a monitored read outside the declared tree")
    let compile = ActionResult(id: "__repro_provider_compile",
      status: asBlocked, blockedBy: edge.id)
    let report = providerCompileFailure(BuildRunResult(
      results: @[compile, edge]))
    checkpoint(report)
    check "error: the edge's own last word" in report
    check "diagnostic 0:" in report
    check "bytes left out" in report
    check report.len < 4096 + 512

  test "a credential in a URL the edge printed is hidden":
    var edge = ActionResult(id: "nix-eval.fetching", status: asFailed,
      launched: true, exitCode: 1,
      stderr: "error: unable to download " &
        "'https://deploy:s3cr3t-T0KEN@git.example.invalid/org/repo.git'\n")
    edge.evidence.diagnostics.add("fetched https://ci:p4ss@cache.example.invalid/x")
    let compile = ActionResult(id: "__repro_provider_compile",
      status: asBlocked, blockedBy: edge.id)
    let report = providerCompileFailure(BuildRunResult(
      results: @[compile, edge]))
    checkpoint(report)
    check "s3cr3t-T0KEN" notin report
    check "p4ss" notin report
    # The address a reader needs stays.
    check "git.example.invalid/org/repo.git" in report
    check "cache.example.invalid/x" in report

  test "a real run names the blocking edge's whole log":
    let sh = findExe("sh")
    if sh.len == 0:
      skip(NoShell)
    else:
      let root = createTempDir("repro-provider-failure-", "")
      defer: removeDir(root)
      let res = build(root, [
        shellAction(sh, root, "__repro_provider_compile", "true",
          deps = ["nix-eval.fixture"]),
        shellAction(sh, root, "nix-eval.fixture",
          "echo 'the whole of it' >&2; exit 5")])
      let log = bypassActionStderrLogPath(root / "cache", "nix-eval.fixture")
      require fileExists(log)
      let report = providerCompileFailure(res, root / "cache")
      checkpoint(report)
      check ("this run's whole stderr: " & log) in report
      # Its stdout log is empty: it is not named.
      check bypassActionStdoutLogPath(root / "cache", "nix-eval.fixture") notin
        report
      # Without the cache root there is nothing to name, and nothing is.
      check "whole stderr:" notin providerCompileFailure(res)

  test "a limit too small for the marker cuts plainly, never past it":
    let text = repeat("progress line\n", 50) & "error: the cause"
    check boundedText(text, 0) == ""
    check boundedText(text, -5) == ""
    check boundedText("", 0) == ""
    # Below the marker's own size (28 bytes for this text, and 2 more): a
    # plain cut of the end.
    for limit in [1, 10]:
      let cut = boundedText(text, limit)
      checkpoint $limit & ": " & cut
      check cut.len <= limit
      check cut.len > 0
      check text.endsWith(cut)
      check "left out" notin cut
    # Large enough for the marker: still within the limit, the end kept.
    for limit in [40, 80]:
      let marked = boundedText(text, limit)
      checkpoint $limit & ": " & marked
      check marked.len <= limit
      check "bytes left out" in marked
      check marked.endsWith("the cause")

  test "a cut inside a run of continuation bytes stops after three":
    # Not UTF-8: a lead byte, then ten continuation bytes. Moving to a
    # character's border stops after three bytes instead of walking on.
    let junk = "a" & '\xE2' & repeat('\x82', 10) & "z"
    for limit in 1 .. junk.len - 1:
      let cut = boundedText(junk, limit)
      check cut.len <= limit
      check junk.endsWith(cut)
    # Valid UTF-8 at every cut.
    let arrows = repeat("→", 40)
    for limit in 1 .. 60:
      check validateUtf8(boundedText(arrows, limit)) == -1

  test "a used-up limit leaves the edge's text out, not in whole":
    let edge = ActionResult(id: "nix-eval.limited", status: asFailed,
      launched: true, exitCode: 1, reason: "a reason",
      stderr: repeat("e", 5000), stdout: repeat("o", 5000))
    let none = describeBlockingEdge(edge, limit = 0)
    checkpoint none
    check none.startsWith("nix-eval.limited asFailed (exit code 1)")
    check "eeee" notin none
    check "oooo" notin none
    check "a reason" notin none
    let small = describeBlockingEdge(edge, limit = 10)
    check "eeeeeeeeeee" notin small
    check "ooooooooooo" notin small

  test "a log this run did not write is not named, and the hint stays":
    let root = createTempDir("repro-provider-failure-", "")
    defer: removeDir(root)
    let cacheRoot = root / "cache"
    let log = bypassActionStderrLogPath(cacheRoot, "nix-eval.quiet")
    createDir(log.parentDir)
    # An empty log of this run: not named, and the edge said nothing.
    writeFile(log, "")
    let quiet = ActionResult(id: "nix-eval.quiet", status: asFailed,
      launched: true, exitCode: 1, runQuotaBackend: "runquota-bypass")
    let report = describeBlockingEdge(quiet, cacheRoot = cacheRoot)
    checkpoint report
    check log notin report
    check "recorded no reason" in report
    # A log with text an earlier run left, under an action this run did not
    # launch without a lease: not named either.
    writeFile(log, "an earlier run's error\n")
    let leased = ActionResult(id: "nix-eval.quiet", status: asFailed,
      launched: true, exitCode: 1, runQuotaBackend: "runquota-helper")
    check log notin describeBlockingEdge(leased, cacheRoot = cacheRoot)
    let hit = ActionResult(id: "nix-eval.quiet", status: asFailed)
    check log notin describeBlockingEdge(hit, cacheRoot = cacheRoot)
