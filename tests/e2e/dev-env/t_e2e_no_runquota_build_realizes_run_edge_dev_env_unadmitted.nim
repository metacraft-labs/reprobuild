## `repro build --no-runquota` realizes the dev environment its run-edges need
## without asking RunQuota for anything.
##
## ## The defect this locks out
##
## A package that declares `devEnv:`
## gives that environment to its run-edges (the members of `test` / `bench`),
## and the build realizes it first, through the same tracked introspection
## edge `repro exec` uses (`applyRunEdgeDevEnv` -> `computePublicDevEnv`). That
## realization was handed nothing of the build's bypass, so its provider
## compile asked RunQuota for a lease of its own. Inside a heavy-slot step that
## RunQuota had admitted, the step's own lease was helping to hold the budget,
## and the build failed before any action ran:
##
##     repro build: error: repro: 1 run-edge(s) of ... need the dev environment
##     its recipe declares (devEnv:), and it could not be realized:
##     __repro_provider_compile asFailed (exit code 1)
##     gave up after 120s waiting for a RunQuota grant for
##     __repro_provider_compile ...
##
## `--no-runquota` is documented to bypass RunQuota entirely (`repro build
## --help`), and that covers every step the build drives.
##
## ## What this runs
##
## The conditions above, minus the heavy-slot step: a private `runquotad`
## whose whole budget a real `runquota acquire` lease holds
## (`saturated_runquota_helper`), so any lease the build asks for waits; and a
## cold project whose one `test` member needs the recipe's dev environment.
## `REPRO_RUNQUOTA_QUEUE_TIMEOUT` bounds a queued activation to a few seconds,
## so the defect fails the case quickly instead of after the two-minute
## default.
##
## 1. `repro build .#test --no-runquota` succeeds, never reports a RunQuota
##    wait, and its run-edge saw the dev environment's variable.
## 2. CONTROL: the same build of a second, equally cold project WITHOUT
##    `--no-runquota` queues at this daemon and gives up. So the first case's
##    green is the bypass, not a daemon that happened to grant.
##
## FALSIFYING MUTATIONS, each measured against this case:
##
## * drop `bypassRunQuota = bypassRunQuota` from `applyRunEdgeDevEnv`'s call
##   to `computePublicDevEnv` (or set `DevEnvEdgeConfig.bypassRunQuota` back
##   to `false` in the dev-env engine's `engineConfig`): case 1 fails with the
##   diagnostic above, `__repro_provider_compile` gave up waiting for a
##   grant;
## * drop the `bypassRunQuota` argument of the build's or the activation's
##   `ensureBootstrapToolchain` call: case 1 still exits 0 (that graph falls
##   back once its wait is bounded), but its `nix-tool-provision.*` edges
##   report `runquota.waiting` first, which the case refuses. A
##   `--no-runquota` build asks no daemon for anything, so a bounded wait is
##   still the defect.
##
## Mocking: none. Real `runquotad`, real `runquota acquire`, real `repro`.

import std/[os, strtabs, strutils, unittest]

import repro_test_support
import ./dev_env_export_helper
import ./saturated_runquota_helper

runSaturatedRunQuotaHolderRole()

const
  RunEdgeOutput = "build/run-edge.txt"
  DevEnvValue = "from-the-dev-env"

proc recipeText(): string =
  ## One `test` member that records a variable only the dev environment sets.
  "import repro_project_dsl\n\n" &
    "package noRunQuotaRunEdge:\n" &
    "  defaultToolProvisioning \"path\"\n" &
    "  devEnv:\n" &
    "    setEnv \"FIXTURE_RUN_EDGE_MARK\", \"" & DevEnvValue & "\"\n" &
    "  build:\n" &
    "    let probe = buildAction(\"fixture.run_edge_probe\",\n" &
    "      inlineExecCall([\"/bin/sh\", \"-c\", " &
      escape("mkdir -p build && printf 'mark=%s\\n' " &
        "\"$FIXTURE_RUN_EDGE_MARK\" > " & RunEdgeOutput) & "]),\n" &
    "      outputs = [\"" & RunEdgeOutput & "\"])\n" &
    "    discard collect(\"test\", [probe])\n"

proc prepareRunEdgeCase(prefix: string): M74Case =
  ## The shared fixture's scratch layout and environment, with its recipe
  ## replaced by the run-edge recipe. A fresh case is a cold project: no
  ## provider has been compiled for it, so its dev environment cannot be
  ## realized without a provider compile.
  result = prepareCase(prefix)
  writeFile(result.projectRoot / "reprobuild.nim", recipeText())

proc buildTest(c: M74Case; env: StringTableRef;
               extra: openArray[string]): tuple[code: int, output: string] =
  var args = @[c.reproBin, "build", ".#test", "--daemon=off",
    "--tool-provisioning=path", "--progress=quiet", "--log=summary"]
  for arg in extra:
    args.add(arg)
  # Bounded by the TEST as well: a wait with no end must fail the case, not
  # wedge the suite. Generous, because a cold project compiles its provider
  # twice (the graph's and the activation's).
  let res = runShell(shellCommand(args, overlayOf(env)), c.projectRoot,
    timeoutMs = 15 * 60 * 1000)
  checkpoint "repro " & args[1 .. ^1].join(" ") & " -> exit " & $res.code
  checkpoint res.output
  (code: res.code, output: res.output)

proc saturatedEnv(c: M74Case): StringTableRef =
  result = c.envFor()
  # A queued activation gives up after this long, instead of two minutes.
  result["REPRO_RUNQUOTA_QUEUE_TIMEOUT"] = "8000"
  # The ambient bypass would hide the defect: the CASE decides whether the
  # build bypasses RunQuota, through the flag alone.
  if result.hasKey("REPROBUILD_NO_RUNQUOTA"):
    result.del("REPROBUILD_NO_RUNQUOTA")

when isIoMonitorSupported and not defined(windows):
  suite "repro build --no-runquota realizes a run-edge's dev environment":

    test "without waiting on a daemon that grants nothing":
      let c = prepareRunEdgeCase("repro-no-rq-run-edge")
      defer: removeScratch(c.tempRoot)
      var env = c.saturatedEnv()
      var rq = startSaturatedRunQuota(c, env)
      defer: stop(rq)

      let run = c.buildTest(env, ["--no-runquota"])
      check run.code == 0
      # It never waited: no queue announcement, no give-up.
      check "runquota.waiting" notin run.output
      check "gave up after" notin run.output
      check "could not be realized" notin run.output
      # And the run-edge ran with the environment that was realized.
      let outputPath = c.projectRoot / RunEdgeOutput
      check fileExists(outputPath)
      if fileExists(outputPath):
        check ("mark=" & DevEnvValue) in readFile(outputPath).splitLines()

    test "control: the same build without --no-runquota queues and gives up":
      let c = prepareRunEdgeCase("repro-no-rq-run-edge-control")
      defer: removeScratch(c.tempRoot)
      var env = c.saturatedEnv()
      var rq = startSaturatedRunQuota(c, env)
      defer: stop(rq)

      let run = c.buildTest(env, [])
      check run.code != runShellTimedOutCode
      check run.code != 0
      check "gave up after" in run.output
      check HolderLabel in run.output
      check not fileExists(c.projectRoot / RunEdgeOutput)
