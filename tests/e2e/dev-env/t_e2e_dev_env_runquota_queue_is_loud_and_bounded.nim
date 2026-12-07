## `repro exec` waiting behind somebody else's RunQuota leases says so, says
## who, and gives up with a diagnosis instead of hanging.
##
## ## The defect this locks out
##
## 2026-09-24, from ~10:54: `repro exec -- echo hi` in `D:\ah\dev\agent-harbor`
## hung -- and with it every `just` recipe of that repository, whose Justfile
## runs recipes through `repro exec`. Another workspace had started a
## seventy-minute `repro build` through the per-user daemon. `repro exec`
## compiles the recipe's provider as an engine action, the engine offered that
## action to the host's one `runquotad`, and the daemon QUEUED it: "waiting for
## resource budget". The engine's inline-RunQuota wait loop then polled for a
## grant with no output and no bound, for as long as the other build held the
## budget. Two leases whose supervisors had died were also pinning 8.7 GiB of
## the daemon's 16 GiB, which nothing on screen could have told anyone.
##
## Reproduced here the same way, minus the other workspace: a private
## `runquotad` whose whole CPU budget is held by a `runquota acquire` lease,
## and a cold `repro exec` whose provider compile therefore cannot be admitted.
## Before the fix this case never returned. After it:
##
## * the wait is announced on stderr, naming the queued action, the daemon's
##   reason, the endpoint, and the lease that holds the budget -- and repeated
##   while it lasts;
## * with a bound (`REPRO_RUNQUOTA_QUEUE_TIMEOUT`; the dev-env default is two
##   minutes, shortened here) the command fails, non-zero, with the same facts
##   and the remedies, and does not start the user's command.
##
## Mocking: none. Real `runquotad`, real `runquota acquire`, real `repro`.

import std/[os, strtabs, strutils, times, unittest]

import repro_test_support
import ./dev_env_export_helper
import ./saturated_runquota_helper

const printFlag = "--repro-test-print"

# Two helper roles, both played by this very test binary re-executed with a
# flag, so they are the same program on every platform and need no shell:
# the lease holder `runquota acquire` keeps running
# (`saturated_runquota_helper`), and the user command `repro exec` must never
# get to start.
runSaturatedRunQuotaHolderRole()
block:
  let params = commandLineParams()
  if params.len == 2 and params[0] == printFlag:
    echo params[1]
    quit(0)

proc prepareExecCase(prefix: string): M74Case =
  ## The shared M74 fixture, with its recipe replaced by the smallest one that
  ## still needs a provider compile: no tool uses, so nothing but the recipe
  ## compile itself runs before the user's command (the M74 recipe declares a
  ## Nix-provisioned ``nim``, which a Windows host cannot realise).
  result = prepareCase(prefix)
  writeFile(result.projectRoot / "reprobuild.nim", """
import repro_project_dsl

package fixture:
  defaultToolProvisioning "path"
  devEnv:
    activity "default"
    setEnv "FIXTURE_MODE", "dev"
""")

when isIoMonitorSupported:
  suite "a dev-env activation blocked at RunQuota":

    test "is announced, names the holder, and is bounded":
      let c = prepareExecCase("repro-queue-bounded")
      defer: removeScratch(c.tempRoot)
      var env = c.envFor()
      env["REPROBUILD_PROGRESS"] = "quiet"
      env["REPRO_RUNQUOTA_QUEUE_TIMEOUT"] = "8000"
      if env.hasKey("REPROBUILD_NO_RUNQUOTA"):
        env.del("REPROBUILD_NO_RUNQUOTA")
      var rq = startSaturatedRunQuota(c, env)
      defer: stop(rq)

      let marker = "USER-COMMAND-RAN"
      let overlay = overlayOf(env)
      let started = epochTime()
      # Bounded by the TEST as well, so that the regression this case exists
      # for -- a wait with no end -- fails it instead of wedging the suite.
      # Generous, because the recipe's interface is extracted (a real
      # compile) before the provider compile gets as far as queueing.
      let res = runShell(shellCommand(@[c.reproBin, "exec", c.projectRoot,
        "--", getAppFilename(), printFlag, marker], overlay), c.repoRoot,
        timeoutMs = 15 * 60 * 1000)
      let elapsed = epochTime() - started
      let logPath = getTempDir() / ("t_e2e_dev_env_runquota_queue-" &
        $getCurrentProcessId() & ".log")
      writeFile(logPath, res.output)
      checkpoint "elapsed " & $elapsed & "s; full output: " & logPath &
        " (" & $res.output.len & " bytes)"
      let stderrText = res.output
      let stdoutText = res.output

      # Bounded: it RETURNED, and as a failure.
      check res.code != runShellTimedOutCode
      check res.code != 0
      # Announced while waiting, before giving up.
      check "runquota.waiting __repro_provider_compile" in stderrText
      # What it waited on: the daemon's reason and WHO holds the budget.
      check "waiting for resource budget" in stderrText
      check HolderLabel in stderrText
      check "state=running" in stderrText
      # The give-up, with the remedies.
      check "gave up after" in stderrText
      check "REPRO_RUNQUOTA_QUEUE_TIMEOUT" in stderrText
      check "REPROBUILD_NO_RUNQUOTA=1" in stderrText
      # And the user's command never started.
      check marker notin stdoutText
