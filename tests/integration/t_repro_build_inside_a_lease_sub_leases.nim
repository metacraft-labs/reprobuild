## `repro build` started inside a RunQuota lease takes its actions' leases as
## SUB-LEASES of that lease, never as host leases.
##
## WHY. A supervising client (`runquota run`, `runquota acquire`, the engine
## itself) exports `RUNQUOTA_PARENT_LEASE` to the tree it launches. A build in
## that tree that asks the HOST for its actions' leases asks for slots on top
## of the ones its parent already holds. When the parent holds the whole
## budget the request queues behind its own ancestor for ever; when it does
## not, the same work is counted twice. Taken as a sub-lease, the action's
## width comes out of the parent's grant, which the host ledger never sees.
##
## THE TERMS. The sub-lease holds no memory of its own. Its minimum is clamped
## to the parent's granted CPU when the parent's supervisor said what that was
## (`RUNQUOTA_PARENT_CPU_MILLI`); without it the minimum is sent as asked, and
## a minimum the parent can never hold is DENIED, which fails the build at
## once. Every action still gets its own lease in `RUNQUOTA_PARENT_LEASE`, and
## the engine sets `RUNQUOTA_PARENT_CPU_MILLI` beside it.
##
## WHAT IS GUARDED, with the mutation that breaks it:
##
## * sub_leases_under_run: a 1-slot budget is held whole by
##   `runquota run --width 1`, whose command is `repro build` of a one-action
##   project. The build finishes; the action's lease is a sub-lease of the
##   run's; no snapshot ever shows a second host lease. Mutation: the engine
##   ignores the inherited parent (asks the host): its first lease queues
##   behind the run, a second host lease appears, and the bound ends it.
## * the_action_names_its_own_lease_and_width: the action sees its own lease
##   id (not the run's) in `RUNQUOTA_PARENT_LEASE` and that lease's granted
##   CPU in `RUNQUOTA_PARENT_CPU_MILLI`. Mutation: the engine not exporting
##   the CPU leaves the variable unset (or the run's value). The build's
##   report says its leases were sub-leases (`runQuota.subLeased`) and does
##   not call it safe for concurrent invocations: a sub-lease carries no
##   named pool, so the build gates its named pools alone. Mutation: the
##   report computing `concurrentInvocationsSafe` from `bypassed` alone.
## * the_action_names_its_own_memory_over_an_inherited_one: under a
##   `runquota run` whose environment carries a parent's memory
##   (`RUNQUOTA_PARENT_MEMORY_BYTES`, 128 MiB), the action sees its own
##   sub-lease's granted memory (0) there instead. Mutation: the engine not
##   writing the variable lets the inherited 128 MiB through.
## * minimum_clamped_to_the_parent: under `runquota acquire --cpu 500` (half a
##   slot) the one-slot minimum of every action is clamped to 500 and the
##   build finishes on 500-milli sub-leases. Mutation: no clamp: the daemon
##   denies the first sub-lease and the build fails.
## * a_denied_sub_lease_fails_the_build: the same, with
##   `RUNQUOTA_PARENT_CPU_MILLI` removed, so the minimum is sent unclamped and
##   denied. The build fails at once, saying a sub-lease its parent can never
##   hold fails the build, and asks the host for nothing. Mutations: retrying
##   the denial as a host denial (it is retried until the static-capacity
##   deadlock deadline, 34 s here, and the build fails with that diagnostic
##   instead), or falling back to a host lease (a second host lease appears,
##   queued behind the acquire's half of the budget).
## * an_unusable_parent_falls_back_to_a_host_lease: `RUNQUOTA_PARENT_LEASE`
##   names a lease the daemon does not know (left over from another tree, or
##   from another daemon). There is no reservation to wait behind, so the
##   build says so once and takes host leases; its action runs on one.
##   Mutation: treating the daemon's `invalid argument` decision as a denial
##   fails the build.
## * an_inner_build_in_a_leased_action_sub_leases: an outer `repro build`
##   whose one action runs an inner `repro build`. The inner build finds the
##   outer action's lease in `RUNQUOTA_PARENT_LEASE` and takes its own
##   action's lease as a sub-lease of it. Mutation (the engine's state
##   before this case): the outer engine told every action to bypass
##   RunQuota (`REPROBUILD_NO_RUNQUOTA=1`), so the inner build ran its action
##   with no lease at all and the action saw only the outer action's lease.
## * a_queued_sub_lease_whose_parent_ends_takes_a_host_lease: two actions
##   under a one-slot parent, so one sub-lease is granted and the other
##   queues; the parent then ends. The daemon refuses the queued sub-lease
##   with `invalid argument`, and the build offers that action to the host,
##   as it does when the parent is refused at once, and finishes. Mutation:
##   treating that decision as a denial failed the action ("runquota denied
##   queued lease").
## * a_cached_build_under_a_parent_reports_its_sub_leases: a build under
##   `runquota run`'s lease that is served entirely from the cache launches
##   nothing, and its report still says its leases are sub-leases
##   (`subLeased`) and that it is not safe for concurrent invocations: the
##   statement is about the mode the build ran in, which an inherited parent
##   and a daemon that speaks sub-leases decide. Mutation (the engine's state
##   before this case): `runQuotaSubLeased` set only at a launch site, so
##   the cached build reported `subLeased: false` and
##   `concurrentInvocationsSafe: true`.
## * a_fresh_provider_compile_under_a_parent_is_a_sub_lease: the shape of
##   the defect this case guards: a gate run inside a heavy-slot lease
##   queued its provider compiles as new top-level RunQuota sessions. A
##   1-slot budget is held whole by `runquota run --width 1`, and the
##   `repro` it starts must compile its recipe's provider first: the recipe
##   carries a nonce, and its caches are the case's own, so nothing can
##   serve the compile. The provider compile (`__repro_provider_compile`)
##   asks for its lease while the run holds the whole budget. Every
##   snapshot that shows that lease shows it as a sub-lease of the run's,
##   the host ledger never holds a second lease, and the build finishes.
##   Mutation (reprobuild `agents` `e20ba19db`, before this change): the
##   provider-compile graph asked the HOST for its leases, which queued
##   behind the run that was waiting for them. The first to show is that
##   graph's tool provisioning (`nix-tool-provision.gcc.*` and `.nim.*`,
##   which run beside the compile in one `runBuild`), so the poller sees
##   three host leases and ends the case before the compile is reached;
##   on a host the build would have waited until its cap.
##
## NO MOCKS: real `repro`, real `runquota` and `runquotad`, a private daemon.
## Observation: `nested_engine_fixture` (a poller plus the action's own
## snapshot).

import std/[json, os, osproc, sequtils, strutils, tempfiles, times, unittest]

import repro_test_support
import nested_engine_fixture

const
  BoundSeconds = 600
    ## Far above a cold one-action `repro build` on a loaded host (the
    ## recipe's provider compile dominates). A build that waits behind its
    ## parent never finishes, and the bound turns that into a failure.
  DeniedBoundSeconds = 300
    ## A denial must fail the build without waiting for anything; this only
    ## has to be shorter than the wait a retried denial would make.

proc actionScript(runquotaCli, socket: string): string =
  ## What the action runs: record the RunQuota variables it was given and
  ## the daemon's leases while it holds its own.
  "#!/bin/sh\n" &
  "mkdir -p out\n" &
  "echo \"lease=${RUNQUOTA_PARENT_LEASE:-unset}\" > out/env.txt\n" &
  "echo \"cpu=${RUNQUOTA_PARENT_CPU_MILLI:-unset}\" >> out/env.txt\n" &
  "echo \"mem=${RUNQUOTA_PARENT_MEMORY_BYTES:-unset}\" >> out/env.txt\n" &
  "RUNQUOTA_SOCKET=" & quoteShell(socket) &
    " RUNQUOTA_ENDPOINT_SCOPE=private " & quoteShell(runquotaCli) &
    " leases --json > out/leases.json\n" &
  "touch out/$1.done\n"

proc readEnv(project: string): tuple[lease, cpu, mem: string] =
  ## `lease` is the lease id `RUNQUOTA_PARENT_LEASE` names: the variable
  ## is spelled `<lease id>@<daemon run>`, and the run is not compared here.
  if not fileExists(project / "out" / "env.txt"):
    return ("missing", "missing", "missing")
  for line in readFile(project / "out" / "env.txt").splitLines:
    if line.startsWith("lease="): result.lease = line[6 .. ^1].split('@')[0]
    elif line.startsWith("cpu="): result.cpu = line[4 .. ^1]
    elif line.startsWith("mem="): result.mem = line[4 .. ^1]

proc readOr(path, missing: string): string =
  ## `path`'s contents, or `missing` when it cannot be read.
  try: readFile(path) except IOError: missing

proc readSnapshot(project: string): JsonNode =
  let path = project / "out" / "leases.json"
  if not fileExists(path):
    return nil
  try:
    let text = readFile(path)
    parseJson(text[text.find('{') .. ^1])
  except CatchableError:
    nil

type Setup = object
  repoRoot, reproBin, runquotaCli, scratch, project: string

proc setUp(prefix: string; daemon: LoggedDaemon): Setup =
  result.repoRoot = currentSourcePath().parentDir.parentDir.parentDir
  result.reproBin = requireBinary(reproBinaryPath(result.repoRoot),
    "reprobuild.apps.repro")
  result.runquotaCli = requireRunQuotaCliBin(result.repoRoot)
  result.scratch = createTempDir(prefix, "")
  result.project = result.scratch / "recipe"
  writeOneActionProject(result.project,
    actionScript(result.runquotaCli, daemon.socket))

proc report(run: BoundedRun) =
  checkpoint "exit " & $run.code & (if run.timedOut: " (timed out)" else: "") &
    (if run.sawExtraHostLease: " (ended: a second host lease)" else: "") &
    " after " & $run.elapsedMillis & " ms, " & $run.snapshots.len &
    " snapshots, host lease labels " & $run.hostLeaseLabels &
    "\n" & run.output

suite "repro build inside a RunQuota lease":

  test "sub_leases_under_run and the_action_names_its_own_lease_and_width":
    scrubInheritedSupervisor()
    let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
    let daemon = startLoggedDaemon(repoRoot, 1000)
    defer: daemon.stop()
    let s = setUp("m26-run-", daemon)
    defer: removeDir(s.scratch)

    let reportPath = s.scratch / "build-report.json"
    let run = daemon.runBounded(s.runquotaCli,
      @[s.runquotaCli, "run", "--width", "1", "--stats-key", "outer-run",
        "--"] & reproBuildArgs(s.reproBin, s.project, s.scratch) &
        @["--write-report=" & reportPath],
      s.project, BoundSeconds, maxHostLeases = 1)
    report(run)
    check not run.sawExtraHostLease
    check not run.timedOut
    check run.code == 0
    # The run's is the only lease the host ledger ever held.
    check run.maxHostLeases == 1
    # The report says the build sub-leased, and not that it was safe for
    # concurrent invocations: it gated its named pools itself.
    check fileExists(reportPath)
    if fileExists(reportPath):
      let runQuota = parseFile(reportPath){"runQuota"}
      checkpoint "report runQuota: " & $runQuota
      check not runQuota.isNil
      if not runQuota.isNil:
        check not runQuota{"bypassed"}.getBool(true)
        check runQuota{"subLeased"}.getBool(false)
        check not runQuota{"concurrentInvocationsSafe"}.getBool(true)

    let snapshot = readSnapshot(s.project)
    checkpoint "action snapshot: " &
      (if snapshot.isNil: "none" else: $snapshot)
    check not snapshot.isNil
    if snapshot.isNil: return
    let hosts = snapshot.hostLeases
    check hosts.len == 1
    if not (hosts.len == 1): return
    let outer = hosts[0]
    check outer{"command_stats_id"}.getStr() == "outer-run"
    let env = readEnv(s.project)
    checkpoint "action env: " & $env
    check env.lease.allCharsInSet(Digits) and env.lease.len > 0
    if not (env.lease.allCharsInSet(Digits) and env.lease.len > 0): return
    let mine = snapshot.leaseById(parseBiggestInt(env.lease))
    check not mine.isNil
    if mine.isNil: return
    # Its own lease, a sub-lease of the run's.
    check mine{"id"}.getBiggestInt() != outer{"id"}.getBiggestInt()
    check mine{"parent_lease_id"}.getBiggestInt() ==
      outer{"id"}.getBiggestInt()
    check mine{"command_stats_id"}.getStr() != "outer-run"
    # No memory of its own.
    check mine{"resources"}{"memory_bytes"}.getBiggestInt() == 0
    # The engine said what that lease was granted.
    check env.cpu == $mine{"resources"}{"cpu_milli"}.getBiggestInt()

  test "the_action_names_its_own_memory_over_an_inherited_one":
    # Under `runquota run` whose tree already carries a parent's memory
    # (128 MiB here, as a supervisor that exports it would), the action sees
    # the memory ITS OWN lease was granted, which a sub-lease holds none of:
    # the engine writes `RUNQUOTA_PARENT_MEMORY_BYTES` beside the lease and
    # CPU it names, replacing the inherited value. Mutation (the engine
    # before): the variable was not written, so the run's 128 MiB reached
    # the action beside the action's own lease.
    scrubInheritedSupervisor()
    let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
    let daemon = startLoggedDaemon(repoRoot, 1000)
    defer: daemon.stop()
    let s = setUp("m26-mem-", daemon)
    defer: removeDir(s.scratch)
    const inherited = "134217728"
    let run = daemon.runBounded(s.runquotaCli,
      @[s.runquotaCli, "run", "--width", "1", "--stats-key", "outer-run",
        "--", "env", "RUNQUOTA_PARENT_MEMORY_BYTES=" & inherited] &
        reproBuildArgs(s.reproBin, s.project, s.scratch),
      s.project, BoundSeconds, maxHostLeases = 1)
    report(run)
    check run.code == 0
    let snapshot = readSnapshot(s.project)
    check not snapshot.isNil
    if snapshot.isNil: return
    let env = readEnv(s.project)
    checkpoint "action env: " & $env
    check env.lease.allCharsInSet(Digits) and env.lease.len > 0
    if not (env.lease.allCharsInSet(Digits) and env.lease.len > 0): return
    let mine = snapshot.leaseById(parseBiggestInt(env.lease))
    check not mine.isNil
    if mine.isNil: return
    check mine{"parent_lease_id"}.getBiggestInt() > 0
    check env.mem != inherited
    check env.mem == $mine{"resources"}{"memory_bytes"}.getBiggestInt()

  test "minimum_clamped_to_the_parent":
    scrubInheritedSupervisor()
    let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
    let daemon = startLoggedDaemon(repoRoot, 1000)
    defer: daemon.stop()
    let s = setUp("m26-clamp-", daemon)
    defer: removeDir(s.scratch)

    let run = daemon.runBounded(s.runquotaCli,
      @[s.runquotaCli, "acquire", "--cpu", "500", "--stats-key", "outer",
        "--"] & reproBuildArgs(s.reproBin, s.project, s.scratch),
      s.project, BoundSeconds, maxHostLeases = 1)
    report(run)
    check not run.sawExtraHostLease
    check not run.timedOut
    check run.code == 0
    check run.maxHostLeases == 1

    let snapshot = readSnapshot(s.project)
    checkpoint "action snapshot: " &
      (if snapshot.isNil: "none" else: $snapshot)
    check not snapshot.isNil
    if snapshot.isNil: return
    let env = readEnv(s.project)
    checkpoint "action env: " & $env
    check env.lease.allCharsInSet(Digits) and env.lease.len > 0
    if not (env.lease.allCharsInSet(Digits) and env.lease.len > 0): return
    let mine = snapshot.leaseById(parseBiggestInt(env.lease))
    check not mine.isNil
    if mine.isNil: return
    let outer = snapshot.hostLeases
    check outer.len == 1
    if not (outer.len == 1): return
    check mine{"parent_lease_id"}.getBiggestInt() ==
      outer[0]{"id"}.getBiggestInt()
    # The one-slot minimum, clamped to the half slot the parent holds.
    check mine{"resources"}{"cpu_milli"}.getBiggestInt() == 500
    check env.cpu == "500"

  test "a_denied_sub_lease_fails_the_build":
    scrubInheritedSupervisor()
    let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
    let daemon = startLoggedDaemon(repoRoot, 1000)
    defer: daemon.stop()
    let s = setUp("m26-denied-", daemon)
    defer: removeDir(s.scratch)

    # The acquire exports its granted CPU; removing it before `repro` starts
    # leaves the minimum unclamped, and one slot does not fit half of one.
    let script = s.scratch / "unclamped.sh"
    writeFile(script, "#!/bin/sh\nunset RUNQUOTA_PARENT_CPU_MILLI\n" &
      "exec \"$@\"\n")
    setFilePermissions(script, {fpUserRead, fpUserWrite, fpUserExec})
    let run = daemon.runBounded(s.runquotaCli,
      @[s.runquotaCli, "acquire", "--cpu", "500", "--stats-key", "outer",
        "--", script] & reproBuildArgs(s.reproBin, s.project, s.scratch),
      s.project, DeniedBoundSeconds, maxHostLeases = 1)
    report(run)
    check not run.sawExtraHostLease
    check not run.timedOut
    check run.code != 0
    check "denied" in run.output.toLowerAscii
    # Final at once: the sub-lease rule says so, and the denial was never
    # retried until the static-capacity deadline.
    check "can never hold fails the build" in run.output
    check "static-capacity deadlock" notin run.output
    # It asked the host for nothing: the acquire's is the only host lease.
    check run.maxHostLeases == 1
    # And the action never ran.
    check not fileExists(s.project / "out" / "0.done")

  test "an_unusable_parent_falls_back_to_a_host_lease":
    scrubInheritedSupervisor()
    let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
    let daemon = startLoggedDaemon(repoRoot, 1000)
    defer: daemon.stop()
    let s = setUp("m26-unusable-", daemon)
    defer: removeDir(s.scratch)

    # A parent no daemon run ever granted: the daemon refuses it with
    # `invalid argument`, in the sub-lease's decision.
    let script = s.scratch / "stale-parent.sh"
    writeFile(script, "#!/bin/sh\nRUNQUOTA_PARENT_LEASE=999999\n" &
      "RUNQUOTA_PARENT_CPU_MILLI=1000\n" &
      "export RUNQUOTA_PARENT_LEASE RUNQUOTA_PARENT_CPU_MILLI\n" &
      "exec \"$@\"\n")
    setFilePermissions(script, {fpUserRead, fpUserWrite, fpUserExec})
    # Several host leases may be held at once here: with no parent, every
    # edge of the build (its tool provisioning too) takes one of its own.
    let run = daemon.runBounded(s.runquotaCli,
      @[script] & reproBuildArgs(s.reproBin, s.project, s.scratch),
      s.project, BoundSeconds)
    report(run)
    check not run.sawExtraHostLease
    check not run.timedOut
    check run.code == 0
    check "cannot be used" in run.output
    check fileExists(s.project / "out" / "0.done")

    # The action ran on a host lease of its own.
    let snapshot = readSnapshot(s.project)
    checkpoint "action snapshot: " &
      (if snapshot.isNil: "none" else: $snapshot)
    check not snapshot.isNil
    if snapshot.isNil: return
    let env = readEnv(s.project)
    checkpoint "action env: " & $env
    check env.lease.allCharsInSet(Digits) and env.lease.len > 0
    if not (env.lease.allCharsInSet(Digits) and env.lease.len > 0): return
    let mine = snapshot.leaseById(parseBiggestInt(env.lease))
    check not mine.isNil
    if mine.isNil: return
    check mine{"parent_lease_id"}.getBiggestInt() == 0


  test "an_inner_build_in_a_leased_action_sub_leases":
    scrubInheritedSupervisor()
    let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
    let daemon = startLoggedDaemon(repoRoot, 1000)
    defer: daemon.stop()
    let s = setUp("m26-nested-", daemon)
    defer: removeDir(s.scratch)
    # The outer project's one action records the lease it was given and runs
    # the inner build, `s.project`, on the case's daemon.
    let outer = s.scratch / "outer"
    let innerScratch = s.scratch / "inner"
    createDir(innerScratch)
    let innerBuild = reproBuildArgs(s.reproBin, s.project, innerScratch)
    var innerCommand = ""
    for arg in innerBuild:
      innerCommand.add " " & quoteShell(arg)
    writeOneActionProject(outer, "#!/bin/sh\n" &
      "mkdir -p out\n" &
      "echo \"${RUNQUOTA_PARENT_LEASE:-unset}\" > out/outer-lease.txt\n" &
      "RUNQUOTA_SOCKET=" & quoteShell(daemon.socket) &
        " RUNQUOTA_ENDPOINT_SCOPE=private" & innerCommand &
        " > out/inner.log 2>&1 || { cat out/inner.log; exit 1; }\n" &
      "touch out/$1.done\n")
    let run = daemon.runBounded(s.runquotaCli,
      reproBuildArgs(s.reproBin, outer, s.scratch / "outer-work"),
      outer, 2 * BoundSeconds)
    report(run)
    checkpoint "inner build output:\n" &
      readOr(outer / "out" / "inner.log", "none")
    check not run.timedOut
    check run.code == 0
    check fileExists(s.project / "out" / "0.done")

    let outerLeaseText = readOr(outer / "out" / "outer-lease.txt",
      "missing").strip().split('@')[0]
    checkpoint "outer action lease: " & outerLeaseText
    check outerLeaseText.allCharsInSet(Digits) and outerLeaseText.len > 0
    if not (outerLeaseText.allCharsInSet(Digits) and outerLeaseText.len > 0):
      return
    let snapshot = readSnapshot(s.project)
    checkpoint "inner action snapshot: " &
      (if snapshot.isNil: "none" else: $snapshot)
    check not snapshot.isNil
    if snapshot.isNil: return
    let env = readEnv(s.project)
    checkpoint "inner action env: " & $env
    # The inner action has a lease of its own, not the outer action's.
    check env.lease != outerLeaseText
    check env.lease.allCharsInSet(Digits) and env.lease.len > 0
    if not (env.lease.allCharsInSet(Digits) and env.lease.len > 0): return
    let mine = snapshot.leaseById(parseBiggestInt(env.lease))
    check not mine.isNil
    if mine.isNil: return
    # A sub-lease of the outer action's lease, holding no memory.
    check mine{"parent_lease_id"}.getBiggestInt() ==
      parseBiggestInt(outerLeaseText)
    check mine{"resources"}{"memory_bytes"}.getBiggestInt() == 0

  test "a_queued_sub_lease_whose_parent_ends_takes_a_host_lease":
    scrubInheritedSupervisor()
    let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
    let daemon = startLoggedDaemon(repoRoot, 1000)
    defer: daemon.stop()
    let s = setUp("m26-parent-ends-", daemon)
    defer: removeDir(s.scratch)
    # Two actions: each records that it started, the lease it was given and
    # the daemon's leases, then holds its lease long enough for the parent
    # to end while the other one is queued.
    writeOneActionProject(s.project, "#!/bin/sh\n" &
      "mkdir -p out\n" &
      "echo \"${RUNQUOTA_PARENT_LEASE:-unset}\" > out/$1.lease\n" &
      "RUNQUOTA_SOCKET=" & quoteShell(daemon.socket) &
        " RUNQUOTA_ENDPOINT_SCOPE=private " & quoteShell(s.runquotaCli) &
        " leases --json > out/$1.leases.json\n" &
      "touch out/$1.started\n" &
      "sleep 4\n" &
      "touch out/$1.done\n", actionCount = 2)
    # The parent: a one-slot lease whose command ends two seconds after the
    # first action started, while the second one's sub-lease is queued.
    let parentEnv = s.scratch / "parent.env"
    let parentLog = s.scratch / "parent.log"
    let parentScript = "echo \"$RUNQUOTA_PARENT_LEASE\" > " &
      quoteShell(parentEnv & ".tmp") & "; echo \"$RUNQUOTA_PARENT_CPU_MILLI\"" &
      " >> " & quoteShell(parentEnv & ".tmp") & "; mv " &
      quoteShell(parentEnv & ".tmp") & " " & quoteShell(parentEnv) &
      "; i=0; until ls " & quoteShell(s.project / "out") &
      " 2>/dev/null | grep -q started; do sleep 0.1; i=$((i+1));" &
      " [ $i -gt 6000 ] && exit 3; done; sleep 2"
    var parent = startProcess("/bin/sh", args = ["-c",
      "exec \"$0\" \"$@\" >> " & quoteShell(parentLog) & " 2>&1",
      s.runquotaCli, "acquire", "--cpu", "1000", "--mem", "67108864",
      "--stats-key", "ending-parent", "--", "/bin/sh", "-c", parentScript],
      options = {})
    defer:
      if parent.running:
        parent.terminate()
      discard parent.waitForExit()
      parent.close()
    var parentRef, parentCpu = ""
    for _ in 0 ..< 1200:
      if fileExists(parentEnv):
        let lines = readFile(parentEnv).splitLines()
        if lines.len >= 2:
          parentRef = lines[0]
          parentCpu = lines[1]
          break
      if not parent.running: break
      sleep(25)
    checkpoint "parent " & parentRef & " cpu " & parentCpu & "; acquire log: " &
      readOr(parentLog, "")
    check parentRef.len > 0
    if parentRef.len == 0: return
    let script = s.scratch / "under-parent.sh"
    writeFile(script, "#!/bin/sh\nRUNQUOTA_PARENT_LEASE=" & parentRef &
      "\nRUNQUOTA_PARENT_CPU_MILLI=" & parentCpu &
      "\nexport RUNQUOTA_PARENT_LEASE RUNQUOTA_PARENT_CPU_MILLI\n" &
      "exec \"$@\"\n")
    setFilePermissions(script, {fpUserRead, fpUserWrite, fpUserExec})
    let run = daemon.runBounded(s.runquotaCli,
      @[script] & reproBuildArgs(s.reproBin, s.project, s.scratch),
      s.project, BoundSeconds)
    report(run)
    let parentCode = parent.waitForExit()
    checkpoint "acquire exit " & $parentCode & ": " &
      readOr(parentLog, "")
    # The parent ended while the build ran, as the case needs.
    check parentCode == 0
    check not run.timedOut
    check run.code == 0
    check "denied queued lease" notin run.output
    check "cannot be used" in run.output
    check fileExists(s.project / "out" / "0.done")
    check fileExists(s.project / "out" / "1.done")
    # One action ran on a sub-lease of the parent, the other on a host
    # lease taken after the parent ended.
    var parents: seq[int64] = @[]
    for i in 0 ..< 2:
      let lease = readOr(s.project / "out" / ($i & ".lease"),
        "missing").strip().split('@')[0]
      let text = readOr(s.project / "out" / ($i & ".leases.json"), "")
      checkpoint "action " & $i & " lease " & lease & ": " & text
      if not (lease.allCharsInSet(Digits) and lease.len > 0) or
          text.find('{') < 0:
        continue
      let mine = parseJson(text[text.find('{') .. ^1]).leaseById(
        parseBiggestInt(lease))
      if not mine.isNil:
        parents.add mine{"parent_lease_id"}.getBiggestInt()
    checkpoint "parent ids: " & $parents
    check parents.len == 2
    check parents.count(0'i64) == 1

  test "a_cached_build_under_a_parent_reports_its_sub_leases":
    scrubInheritedSupervisor()
    let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
    let daemon = startLoggedDaemon(repoRoot, 1000)
    defer: daemon.stop()
    let s = setUp("m26-cached-", daemon)
    defer: removeDir(s.scratch)
    # A cacheable action that writes only its declared output, so the
    # second build is served from the cache and launches nothing.
    writeOneActionProject(s.project, "#!/bin/sh\n" &
      "mkdir -p out\n" &
      "touch out/$1.done\n", cacheable = true)
    proc projectAction(reportPath: string): JsonNode =
      ## The report's entry for the project's one action, or an empty
      ## object when the report or the entry is missing.
      result = newJObject()
      if not fileExists(reportPath): return
      for item in parseFile(reportPath){"actions"}.getElems():
        if item{"id"}.getStr() == "m26.action.0":
          return item
    # The first build fills the cache. It has no parent: what it reports
    # is not under test.
    let firstReport = s.scratch / "first-report.json"
    let first = daemon.runBounded(s.runquotaCli,
      reproBuildArgs(s.reproBin, s.project, s.scratch) &
        @["--write-report=" & firstReport],
      s.project, BoundSeconds)
    report(first)
    check first.code == 0
    let firstAction = projectAction(firstReport)
    checkpoint "first build's action: " & $firstAction
    check firstAction{"launched"}.getBool(false)
    # The second runs under `runquota run`'s lease, as the first case's
    # build does, and is served entirely from the cache.
    let secondReport = s.scratch / "second-report.json"
    let second = daemon.runBounded(s.runquotaCli,
      @[s.runquotaCli, "run", "--width", "1", "--stats-key", "outer-run",
        "--"] & reproBuildArgs(s.reproBin, s.project, s.scratch) &
        @["--write-report=" & secondReport],
      s.project, BoundSeconds, maxHostLeases = 1)
    report(second)
    check second.code == 0
    check not second.timedOut
    check fileExists(secondReport)
    if not fileExists(secondReport): return
    let secondAction = projectAction(secondReport)
    checkpoint "second build's action: " & $secondAction
    check secondAction{"id"}.getStr() == "m26.action.0"
    check not secondAction{"launched"}.getBool(true)
    let runQuota = parseFile(secondReport){"runQuota"}
    checkpoint "second report runQuota: " & $runQuota
    check not runQuota.isNil
    if runQuota.isNil: return
    # Nothing was launched, yet any launch would have been a sub-lease of
    # the run's lease: the build is not safe for concurrent invocations.
    check not runQuota{"bypassed"}.getBool(true)
    check runQuota{"subLeased"}.getBool(false)
    check not runQuota{"concurrentInvocationsSafe"}.getBool(true)

  test "a_fresh_provider_compile_under_a_parent_is_a_sub_lease":
    scrubInheritedSupervisor()
    let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
    let daemon = startLoggedDaemon(repoRoot, 1000)
    defer: daemon.stop()
    let s = setUp("m26-provider-", daemon)
    defer: removeDir(s.scratch)
    # A recipe no cache can have seen: its provider is compiled by this
    # build, under the run's lease, before the action runs.
    let nonce = $getCurrentProcessId() & "-" & $epochTime()
    writeFile(s.project / "repro.nim", readFile(s.project / "repro.nim") &
      "# provider-compile nonce " & nonce & "\n")
    let run = daemon.runBounded(s.runquotaCli,
      @[s.runquotaCli, "run", "--width", "1", "--stats-key", "outer-run",
        "--", "env", "REPRO_PROVIDER_COMPILE_CACHE=off"] &
        reproBuildArgs(s.reproBin, s.project, s.scratch),
      s.project, BoundSeconds, maxHostLeases = 1)
    report(run)
    check not run.sawExtraHostLease
    check not run.timedOut
    check run.code == 0
    check run.maxHostLeases == 1
    check fileExists(s.project / "out" / "0.done")

    # Every snapshot that shows the provider compile's lease shows it as a
    # sub-lease of the run's one host lease.
    proc isProviderCompile(lease: JsonNode): bool =
      lease{"label"}.getStr() == "__repro_provider_compile" or
        lease{"command_stats_id"}.getStr().startsWith(
          "repro provider compile edge")
    var seen = 0
    for snapshot in run.snapshots:
      let hosts = snapshot.hostLeases
      if hosts.len != 1 or not snapshot.hasKey("leases"):
        continue
      let outerId = hosts[0]{"id"}.getBiggestInt()
      for lease in snapshot["leases"]:
        if lease.isProviderCompile:
          inc seen
          checkpoint "provider compile lease: " & $lease &
            "; run's lease: " & $hosts[0]
          check hosts[0]{"command_stats_id"}.getStr() == "outer-run"
          check lease{"parent_lease_id"}.getBiggestInt() == outerId
          check lease{"resources"}{"memory_bytes"}.getBiggestInt() == 0
    checkpoint "snapshots showing the provider compile's lease: " & $seen
    # The compile ran (a fresh recipe), and asked for its lease while the
    # run held the budget.
    check seen > 0
