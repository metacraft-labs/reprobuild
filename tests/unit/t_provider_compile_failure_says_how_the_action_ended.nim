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
    var edge = ActionResult(id: "nix-eval.rust-1.94.0.973004000755",
      status: asFailed, launched: true, exitCode: 0,
      stderr: "warning: you don't have Internet access; disabling some " &
        "network-dependent features\n")
    edge.evidence.diagnostics.add("action 'nix-eval.rust-1.94.0.973004000755' " &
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

  test "the blocking edge's report is bounded":
    let edge = ActionResult(id: "nix-eval.big", status: asFailed,
      launched: true, exitCode: 1, stderr: repeat("x", 200_000))
    let compile = ActionResult(id: "__repro_provider_compile",
      status: asBlocked, blockedBy: edge.id)
    let report = providerCompileFailure(BuildRunResult(
      results: @[compile, edge]))
    check report.len < 4096 + 512
    check "more bytes)" in report
    check "nix-eval.big asFailed (exit code 1)" in report
