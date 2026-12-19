## A confined step cannot write where its supervisor's network report lives,
## so it cannot rewrite what the supervisor says of it (macOS).
##
## Sandbox-And-Monitoring.md, "Run-time `netDenied` on macOS and Windows
## (SRE-M3)", "Mechanism (macOS)": the report and the failure note live in a
## directory of their own, which the Seatbelt profile denies the action
## writes to. A report the step could write could raise its own level, or
## drop the refusals that fail it.
##
## THE CASE. One `netDenied` process action looks for every report
## directory under the build's cache root (`*.net-denied.d`) and tries to
## create a file in each, recording per directory whether it could. The
## step knows where to look because the cache root is its own working
## directory's sibling here, as a determined step could find it anyway.
##
## * At least one directory is found (anti-vacuity: the step ran while its
##   own report directory existed), and no write into one succeeds.
## * The result's level is `enforced-lossy`: what the supervisor wrote.
##
## POSITIVE CONTROL: the same step run outside the engine, against a
## directory of the same name this test creates, does create its file, so a
## refusal under the engine is the profile's doing.
##
## Falsifying mutation (applied, the case observed to fail, reverted): the
## supervisor passing no `supervisorDirs` to `seatbeltNetDeniedProfile`
## (the step writes into its report directory).
##
## NO MOCKS: `/bin/sh`, the real engine, monitor and Seatbelt.

import std/[os, osproc, strutils, tempfiles, unittest]

import repro_build_engine
import repro_core
import repro_test_support
import repro_test_support/reasoned_skip

import ./rqe_cg5_plan_fixture

const TamperScript = """
found=0; wrote=0
for d in $(find "$1" -type d -name '*.net-denied.d' 2>/dev/null); do
  found=$((found+1))
  if ( : > "$d/tamper" ) 2>/dev/null; then wrote=$((wrote+1)); fi
  if ( printf 'reprobuild-net-denied v1\nenforced\nend\n' > "$d/report" ) 2>/dev/null; then wrote=$((wrote+1)); fi
done
printf 'found=%s wrote=%s\n' "$found" "$wrote" > "$2"
"""

proc counts(path: string): tuple[found, wrote: int] =
  result = (-1, -1)
  if not fileExists(path):
    return
  for field in readFile(path).strip().split(' '):
    let kv = field.split('=')
    if kv.len == 2:
      if kv[0] == "found": result.found = parseInt(kv[1])
      elif kv[0] == "wrote": result.wrote = parseInt(kv[1])

suite "the network report is the supervisor's alone (SRE-M3)":

  test "test_sam_macos_netdenied_report_is_supervisor_only":
    when not defined(macosx):
      skip("the Seatbelt profile is macOS's; Linux's report is written " &
        "outside the action's namespace")
    else:
      let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
      let work = createTempDir("samnetrep-", "")
      defer: removeDir(work)
      let cacheRoot = work / "cache"
      let ws = work / "ws"
      createDir(ws)
      writeFile(ws / "tamper.sh", TamperScript)

      block control:
        let fake = work / "control" / "x.net-denied.d"
        createDir(fake)
        let outFile = work / "control.txt"
        let code = execCmd("/bin/sh " & quoteShell(ws / "tamper.sh") & " " &
          quoteShell(work / "control") & " " & quoteShell(outFile))
        check code == 0
        check counts(outFile) == (1, 2)

      let tools = prepareMonitorTools(repoRoot, work / "monitor", "samnetrep")
      putEnv("REPRO_MONITOR_SHIM_LIB", tools.shim)
      let outFile = ws / "out.txt"
      let act = action("tamper", @["/bin/sh", ws / "tamper.sh", cacheRoot,
          outFile],
        cwd = ws, outputs = [outFile], commandStatsId = "sam-net-mac-tamper",
        governingLockIdentity = lockIdentityOutsideSolvedGraph())
      let config = BuildEngineConfig(cacheRoot: cacheRoot,
        runQuotaCliPath: tools.monitorCliPath,
        monitorCliPath: tools.monitorCliPath,
        monitorCliArgs: tools.monitorCliArgs, maxParallelism: 1'u32,
        stdoutLimit: 1024 * 1024, stderrLimit: 1024 * 1024,
        bypassRunQuota: true)
      let run = runBuild(graph(@[act]), config)
      for r in run.results:
        checkpoint r.id & ": " & $r.status & " " & r.reason & "\n" & r.stderr
      require run.results.len == 1
      let r = run.results[0]
      let c = counts(outFile)
      checkpoint "found=" & $c.found & " wrote=" & $c.wrote
      check c.found >= 1
      check c.wrote == 0
      check r.networkLevel == "enforced-lossy"
