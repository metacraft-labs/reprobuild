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
##   the CPU leaves the variable unset (or the run's value).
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
##
## NO MOCKS: real `repro`, real `runquota` and `runquotad`, a private daemon.
## Observation: `nested_engine_fixture` (a poller plus the action's own
## snapshot).

import std/[json, os, strutils, tempfiles, unittest]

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
  "RUNQUOTA_SOCKET=" & quoteShell(socket) &
    " RUNQUOTA_ENDPOINT_SCOPE=private " & quoteShell(runquotaCli) &
    " leases --json > out/leases.json\n" &
  "touch out/$1.done\n"

proc readEnv(project: string): tuple[lease, cpu: string] =
  ## `lease` is the lease id `RUNQUOTA_PARENT_LEASE` names: the variable
  ## is spelled `<lease id>@<daemon run>`, and the run is not compared here.
  if not fileExists(project / "out" / "env.txt"):
    return ("missing", "missing")
  for line in readFile(project / "out" / "env.txt").splitLines:
    if line.startsWith("lease="): result.lease = line[6 .. ^1].split('@')[0]
    elif line.startsWith("cpu="): result.cpu = line[4 .. ^1]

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

    let run = daemon.runBounded(s.runquotaCli,
      @[s.runquotaCli, "run", "--width", "1", "--stats-key", "outer-run",
        "--"] & reproBuildArgs(s.reproBin, s.project, s.scratch),
      s.project, BoundSeconds, maxHostLeases = 1)
    report(run)
    check not run.sawExtraHostLease
    check not run.timedOut
    check run.code == 0
    # The run's is the only lease the host ledger ever held.
    check run.maxHostLeases == 1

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
