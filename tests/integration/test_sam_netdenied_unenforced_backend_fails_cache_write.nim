## A `netDenied` action that ran without run-time enforcement is reported
## unenforced, and its result is never written to the action cache.
##
## Sandbox-And-Monitoring.md, "Run-time enforcement of `netDenied` on Linux
## (SRE-M1)", "Consequences".
##
## THE CASES, one cacheable monitored `cp` edge each, built twice into one
## cache:
##
## 1. enforced (the positive control): the second build is a cache hit and
##    no `network-unenforced` event is traced;
## 2. a host whose user namespaces cannot be created: the build runs in a
##    child of this test inside a user namespace whose
##    `user.max_user_namespaces` is 0, so the monitor's unshare fails with
##    ENOSPC exactly as on a host that disables unprivileged user
##    namespaces. The edge succeeds, is traced `network-unenforced` naming
##    the cause, carries `network-unenforced` in its cache-skip reason, and
##    the second build runs it again;
## 3. a backend that cannot confine at all: hosting in the engine
##    (`mhmRequired`), whose process is multi-threaded and cannot enter
##    namespaces. Same outcome as 2;
## 4. the report reader: a missing, a headerless, an unended and an
##    `unenforced` report each read as not enforced, never as enforced.
##
## Falsifying mutation (applied, cases 2 and 3 observed to fail, reverted):
## not refusing the publish on `network-unenforced` (the second build is a
## hit).
##
## NO MOCKS: the real engine, monitor and `cp`; a real user namespace limit.

import std/[os, osproc, strutils, tempfiles, unittest]

import repro_build_engine
import repro_core
import repro_local_store
import repro_build_engine/net_confine
import repro_test_support

proc cpEdge(project: string): BuildAction =
  let cp = findExe("cp", followSymlinks = false)
  doAssert cp.len > 0
  result = action("copy", [cp, "input.txt", "out/copy.txt"], cwd = project,
    inputs = ["input.txt"], outputs = ["out/copy.txt"],
    governingLockIdentity = lockIdentityOutsideSolvedGraph(),
    dependencyPolicy = automaticMonitorGatheringPolicy())
  result.cacheable = true
  result.actionCachePolicy = ffpHybrid
  result.env = @["PATH=" & parentDir(cp)]
  result.isolateHostEnvironment = true

proc newProject(root: string): string =
  result = root / "project"
  createDir(result / "out")
  writeFile(result / "input.txt", "payload\n")

proc configFor(tools: MonitorTools; root: string;
               hosting = mhmNever): BuildEngineConfig =
  BuildEngineConfig(cacheRoot: root / "cache",
    runQuotaCliPath: tools.monitorCliPath,
    monitorCliPath: tools.monitorCliPath,
    monitorCliArgs: tools.monitorCliArgs, maxParallelism: 1'u32,
    stdoutLimit: 1024 * 1024, stderrLimit: 1024 * 1024,
    bypassRunQuota: true, monitorHosting: hosting)

proc unenforcedTrace(run: BuildRunResult): string =
  for t in run.trace:
    if t.event == "network-unenforced": return t.detail

proc buildTwice(tools: MonitorTools; root: string; hosting = mhmNever):
    tuple[first, second: BuildRunResult] =
  let project = newProject(root)
  let config = configFor(tools, root, hosting)
  result.first = runBuild(graph(@[cpEdge(project)]), config)
  result.second = runBuild(graph(@[cpEdge(project)]), config)

proc describe(run: BuildRunResult): string =
  for r in run.results:
    result.add r.id & ": " & $r.status & " " & r.reason & " skip=" &
      r.cachePublishSkipReason & "\n" & r.stderr & "\n"
  for t in run.trace:
    if "network" in t.event or "cache" in t.event:
      result.add "trace " & t.event & " " & t.detail & "\n"

let repoRoot = currentSourcePath().parentDir.parentDir.parentDir

when isMainModule:
  # Case 2's child: the two builds, run inside the restricted namespace; it
  # prints what the parent checks.
  let params = commandLineParams()
  if params.len == 2 and params[0] == "fixture-build-twice":
    let tools = prepareMonitorTools(repoRoot, params[1] / "monitor",
      "sam-unenforced")
    putEnv("REPRO_MONITOR_SHIM_LIB", tools.shim)
    let (first, second) = buildTwice(tools, params[1])
    echo "first-status=", first.results[0].status
    echo "first-skip=", first.results[0].cachePublishSkipReason
    echo "first-unenforced=", unenforcedTrace(first)
    echo "second-status=", second.results[0].status
    stderr.writeLine describe(first)
    stderr.writeLine describe(second)
    quit 0

suite "an unenforced netDenied action is never written to the cache":

  when defined(linux):
    test "test_sam_netdenied_unenforced_backend_fails_cache_write: " &
        "enforced, the edge is cached (positive control)":
      let root = createTempDir("sam-unenf-", "")
      defer: removeDir(root)
      let tools = prepareMonitorTools(repoRoot, root / "monitor",
        "sam-unenforced")
      putEnv("REPRO_MONITOR_SHIM_LIB", tools.shim)
      let (first, second) = buildTwice(tools, root)
      checkpoint describe(first)
      checkpoint describe(second)
      check first.results[0].status == asSucceeded
      check unenforcedTrace(first).len == 0
      check second.results[0].status == asCacheHit

    test "test_sam_netdenied_unenforced_backend_fails_cache_write: no " &
        "user namespaces, the edge runs unenforced and is not cached":
      let unshare = findExe("unshare")
      require unshare.len > 0
      let root = createTempDir("sam-unenf-", "")
      defer: removeDir(root)
      # `unshare -r` maps this user to root in a new user namespace, where
      # the limit is that namespace's own to set.
      let script = "echo 0 > /proc/sys/user/max_user_namespaces && " &
        "exec \"$0\" fixture-build-twice \"$1\""
      let (output, code) = execCmdEx(quoteShellCommand(
        [unshare, "-r", "/bin/sh", "-c", script, getAppFilename(), root]))
      checkpoint output
      require code == 0
      check "first-status=asSucceeded" in output
      check "network-unenforced" in output.split("first-skip=")[1].
        splitLines()[0]
      let cause = output.split("first-unenforced=")[1].splitLines()[0]
      check "unshare" in cause
      check "second-status=asSucceeded" in output

    test "test_sam_netdenied_unenforced_backend_fails_cache_write: " &
        "hosted in the engine, the edge runs unenforced and is not cached":
      let root = createTempDir("sam-unenf-", "")
      defer: removeDir(root)
      let tools = prepareMonitorTools(repoRoot, root / "monitor",
        "sam-unenforced")
      putEnv("REPRO_MONITOR_SHIM_LIB", tools.shim)
      let (first, second) = buildTwice(tools, root, mhmRequired)
      checkpoint describe(first)
      checkpoint describe(second)
      check first.results[0].status == asSucceeded
      check unenforcedTrace(first).len > 0
      check "network-unenforced" in first.results[0].cachePublishSkipReason
      check second.results[0].status == asSucceeded

  test "test_sam_netdenied_unenforced_backend_fails_cache_write: a report " &
      "that does not say enforced, from start to end, is not enforced":
    check readNetDeniedReport("/nonexistent/net-denied-report").kind ==
      ndrMissing
    check parseNetDeniedReport("").kind == ndrIncomplete
    check parseNetDeniedReport("enforced\thidden=1\tcover-failed=0\nend\n").
      kind == ndrIncomplete
    check parseNetDeniedReport(NetDeniedReportHeader &
      "\nenforced\thidden=1\tcover-failed=0\n").kind == ndrIncomplete
    let unenforced = parseNetDeniedReport(NetDeniedReportHeader &
      "\nunenforced\tunshare(user, net, mount): No space left on device\n")
    check unenforced.kind == ndrUnenforced
    check "No space left" in unenforced.cause
    let enforced = parseNetDeniedReport(NetDeniedReportHeader &
      "\nenforced\thidden=1\tcover-failed=0\n" &
      "refused\tconnect\t127.0.0.1:9\t42\t/bin/x\t/lib/a.so\x1f/lib/b.so\n" &
      "end\n")
    check enforced.kind == ndrEnforced
    check enforced.refusals.len == 1
    check enforced.refusals[0].objects == @["/lib/a.so", "/lib/b.so"]
    let reason = netDeniedFailureReason(enforced, ["/lib/b.so"])
    check "connect to 127.0.0.1:9 by /bin/x" in reason
    check "running code from /lib/b.so" in reason
    check "/lib/a.so" notin reason
