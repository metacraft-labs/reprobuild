## `repro build` started inside a `runquota jobserver` bridge takes its width
## as tokens from that bridge, never as a host lease.
##
## WHY. A bridge hands its whole width out as GNU make jobserver tokens and
## removes `RUNQUOTA_PARENT_LEASE` from its command's environment, so a build
## in its tree sees no parent. Asking the host instead, it waits behind its
## own ancestor for ever when the bridge holds the budget, and counts the same
## slots twice when it does not. A recursive make in the same place takes
## tokens from the jobserver it inherited, and so does the engine.
##
## THE RULE. The engine finds the bridge through `MAKEFLAGS` /
## `CARGO_MAKEFLAGS` naming the bridge's FIFO. Its minimum is the implicit
## token its own process holds; it takes further tokens only while they are
## free, up to its preferred width (its action concurrency) less one, and
## starts with what it got within a short wait. That width is its action
## concurrency. The tokens go back when the build ends.
##
## WHAT IS GUARDED, with the mutation that breaks it:
##
## * joins_the_bridge_with_no_host_lease: an 8-CPU budget is held whole by
##   `runquota jobserver --width 1:8`, whose command runs `repro build` of a
##   one-action project. The build finishes from the bridge's tokens; the
##   bridge's is the only host lease any snapshot shows. Afterwards a
##   `runquota run --width 1:8` in the same bridge, whose command takes the
##   width as a flag (a stand-in `nim`), gets width 8, so every token the
##   build took came back. Mutations: the engine ignores the
##   bridge (it asks the host, a second host lease appears and the bound
##   ends it); the engine keeps its tokens (the later run gets less than 8).
##   The build's report says it was bound to the bridge, not that it
##   bypassed RunQuota (`runQuota.bridgeBound`, `bypassed: false`).
##   Mutation: the engine's state before that field, which recorded every
##   launch inside a bridge as a bypass. Nor does the report call it safe for
##   concurrent invocations (`concurrentInvocationsSafe: false`): its named
##   pools are gated by the build alone. Mutation: that field computed from
##   `bypassed` alone.
## * action_concurrency_is_the_width_it_got: a bridge of width 3 serves two
##   tokens; the engine takes both and runs six one-second actions at most
##   three at a time, and at least two at a time. Mutation: the engine's
##   concurrency left at its configured 8: six run at once.
## * the_implicit_token_is_enough: inside a bridge of width 2 whose only
##   token is held by an enclosing `runquota run` for the whole build, the
##   engine gets no token, runs at width 1 on its implicit one and finishes.
##   Mutation: the engine waiting for a token before it starts: it waits for
##   a token only its own ancestor can return, and the bound ends it.
## * each_action_reports_under_the_bridge_lease: the engine has no
##   statistics key of its own, so inside a bridge it reports each action as
##   a reporting-only sub-lease of the bridge's lease
##   (`RUNQUOTA_BRIDGE_LEASE`) under that action's command stats id: one
##   thousandth of a slot and no memory, which the host ledger never sees. The
##   action finds its own sub-lease while it runs, and the host ledger's held
##   CPU and memory are the same before the build and while the action runs.
##   Mutations: the engine not reporting, or reporting under the action's
##   id instead of its stats id (the recipe makes the two differ): no
##   sub-lease carries the action's stats id.
## * a_case_out_of_time_leaves_nothing_for_the_next: the first case, bounded
##   at three seconds so that it runs out of time with its build still
##   running, and then the first case again at the full bound, which must
##   pass: its bridge is the only host lease. Between them, the first
##   daemon's lease ledger (`<socket>.leases`) is gone, the outer command's
##   process group is empty, and the second daemon's socket is in another
##   directory. Mutations, each the fixture before this case: every daemon
##   of the file in one directory named after the test process, `stop`
##   leaving the ledger, and the bound killing only the outer command --
##   the second daemon then reloads the ledger and recharges the first
##   bridge's lease, whose build still runs, and the second bridge queues
##   behind it. It also sets `RUNQUOTA_CLASS` and
##   `RUNQUOTA_PARENT_MEMORY_BYTES` as an enclosing runner would and checks
##   the scrub removes them; a class the private daemon does not declare
##   would refuse every bridge here. Whether the group was empty is read
##   before its leader is reaped (`BoundedRun.survivors`).
## * an_ignored_sigchld_does_not_break_the_bound (POSIX): with `SIGCHLD`
##   ignored, as a runner can leave it, a command that ends on its own
##   still reads as ended, with its status. Mutation: the fixture without
##   `reapChildrenByDefault`, whose `waitid` then answers `ECHILD` and
##   raises.
##
## NO MOCKS: real `repro`, real `runquota` and `runquotad`, a private daemon,
## and `/bin/sh` scripts standing in for the build step the bridge runs.

import std/[json, os, strutils, tempfiles, unittest]
when defined(posix):
  from std/posix import signal, SIGCHLD, SIG_IGN

import repro_test_support
import repro_test_support/reasoned_skip
import nested_engine_fixture

const BoundSeconds = 600
  ## Far above a cold `repro build` of a small recipe on a loaded host. A
  ## build that waits behind the bridge never finishes; the bound turns that
  ## into a failure.

const ShortBoundSeconds = 3
  ## Far below any cold `repro build`: the bound of the case that must run
  ## out of time (`a_case_out_of_time_leaves_nothing_for_the_next`).

type Setup = object
  repoRoot, reproBin, runquotaCli, scratch, project: string

proc setUp(prefix, actionScript: string; actionCount = 1;
           statsIdPrefix = ""): Setup =
  result.repoRoot = currentSourcePath().parentDir.parentDir.parentDir
  result.reproBin = requireBinary(reproBinaryPath(result.repoRoot),
    "reprobuild.apps.repro")
  result.runquotaCli = requireRunQuotaCliBin(result.repoRoot)
  result.scratch = createTempDir(prefix, "")
  result.project = result.scratch / "recipe"
  writeOneActionProject(result.project, actionScript, actionCount,
    statsIdPrefix)

proc writeScript(path, body: string) =
  writeFile(path, "#!/bin/sh\n" & body)
  setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})

proc writeFakeNim(s: Setup): string =
  ## A stand-in `nim` that `runquota run`'s `nim` adapter recognises, so the
  ## width reaches it explicitly as `--parallelBuild:N`: a client inside a
  ## bridge takes tokens beyond its implicit one only for a command it gives
  ## the width to. It prints `TAG width=<RUNQUOTA_RUN_WIDTH> parallelBuild=N`
  ## and then runs the script given after TAG, if any.
  ##
  ## JUSTIFIED STAND-IN: what is observed is the width a `runquota run` in
  ## the bridge can take, which tells whether the build returned its tokens
  ## and whether an enclosing client holds the bridge's only token; a real
  ## compile would add minutes and nothing else.
  createDir(s.scratch / "bin")
  result = s.scratch / "bin" / "nim"
  writeScript(result, "[ \"$1\" = c ] && shift\n" &
    "pb=none\n" &
    "case \"$1\" in --parallelBuild:*) pb=${1#--parallelBuild:}; shift ;; esac\n" &
    "tag=$1; shift\n" &
    "echo \"$tag width=$RUNQUOTA_RUN_WIDTH parallelBuild=$pb\"\n" &
    "if [ $# -gt 0 ]; then exec sh \"$@\"; fi\n")

proc bridgeScript(s: Setup; body: string): string =
  ## A `/bin/sh` script for the bridge to run; `$REPRO_BUILD` is the build,
  ## `$NIM` the stand-in `nim` (`writeFakeNim`), `$DIR` the scratch
  ## directory.
  result = s.scratch / "bridge.sh"
  writeFile(result, "#!/bin/sh\n" &
    "RQ=" & quoteShell(s.runquotaCli) & "\n" &
    "NIM=" & quoteShell(writeFakeNim(s)) & "\n" &
    "DIR=" & quoteShell(s.scratch) & "\n" &
    "REPRO_BUILD=" & quoteShell(reproBuildArgs(s.reproBin, s.project,
      s.scratch).quoteShellCommand) & "\n" & body)
  setFilePermissions(result, {fpUserRead, fpUserWrite, fpUserExec})

proc report(run: BoundedRun) =
  checkpoint "exit " & $run.code & (if run.timedOut: " (timed out)" else: "") &
    (if run.sawExtraHostLease: " (ended: a second host lease)" else: "") &
    " after " & $run.elapsedMillis & " ms, " & $run.snapshots.len &
    " snapshots, host lease labels " & $run.hostLeaseLabels &
    "\n" & run.output

const loggingAction = "#!/bin/sh\n" &
  "mkdir -p out\n" &
  "echo \"S $$ $(date +%s%N)\" >> out/log\n" &
  "sleep 1\n" &
  "echo \"E $$ $(date +%s%N)\" >> out/log\n" &
  "touch out/$1.done\n"

suite "repro build inside a jobserver bridge":

  test "joins_the_bridge_with_no_host_lease":
    scrubInheritedSupervisor()
    let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
    let daemon = startLoggedDaemon(repoRoot, 8000)
    defer: daemon.stop()
    let s = setUp("m26-bridge-",
      "#!/bin/sh\nmkdir -p out\necho ran > out/$1.done\n")
    defer: removeDir(s.scratch)
    let script = s.bridgeScript("""
echo "bridge-width=$RUNQUOTA_RUN_WIDTH"
eval "$REPRO_BUILD --write-report=$DIR/build-report.json" || exit 1
echo "build-done"
"$RQ" run --width 1:8 -- "$NIM" c after
""")
    let run = daemon.runBounded(s.runquotaCli,
      @[s.runquotaCli, "jobserver", "--width", "1:8", "--stats-key", "bridge",
        "--", script], s.project, BoundSeconds, maxHostLeases = 1)
    report(run)
    check not run.sawExtraHostLease
    check not run.timedOut
    check run.code == 0
    # The bridge held the whole budget.
    check "bridge-width=8" in run.output
    check "build-done" in run.output
    check fileExists(s.project / "out" / "0.done")
    # The bridge's is the only host lease there ever was.
    check run.maxHostLeases == 1
    check run.hostLeaseLabels.len == 1
    # Every token the build took is back.
    check "after width=8 parallelBuild=8" in run.output
    # Reported as bound to the bridge, not as a build that bypassed
    # RunQuota: its width came from the bridge's lease.
    let reportPath = s.scratch / "build-report.json"
    check fileExists(reportPath)
    if fileExists(reportPath):
      let runQuota = parseFile(reportPath){"runQuota"}
      checkpoint "report runQuota: " & $runQuota
      check not runQuota.isNil
      if not runQuota.isNil:
        check runQuota{"bridgeBound"}.getBool(false)
        check not runQuota{"bypassed"}.getBool(true)
        check runQuota{"authority"}.getStr() == "runquota-jobserver-bridge"
        # Its named pools are gated by the build alone, so concurrent
        # invocations are not made safe (RA-13). Mutation: the field
        # computed from `bypassed` alone reads true here.
        check not runQuota{"concurrentInvocationsSafe"}.getBool(true)

  test "action_concurrency_is_the_width_it_got":
    scrubInheritedSupervisor()
    let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
    let daemon = startLoggedDaemon(repoRoot, 8000)
    defer: daemon.stop()
    let s = setUp("m26-width-", loggingAction, actionCount = 6)
    defer: removeDir(s.scratch)
    let script = s.bridgeScript("""
echo "bridge-width=$RUNQUOTA_RUN_WIDTH"
eval "$REPRO_BUILD" || exit 1
echo "build-done"
""")
    let run = daemon.runBounded(s.runquotaCli,
      @[s.runquotaCli, "jobserver", "--width", "3", "--stats-key", "bridge",
        "--", script], s.project, BoundSeconds, maxHostLeases = 1)
    report(run)
    check not run.sawExtraHostLease
    check not run.timedOut
    check run.code == 0
    check "bridge-width=3" in run.output
    let peak = peakConcurrency(s.project / "out" / "log")
    checkpoint "actions: " & $peak
    echo "      measured, actions inside a width-3 bridge: ", peak
    check peak.started == 6
    check peak.ended == 6
    # The width it got: two tokens and its implicit one.
    check peak.peak <= 3
    check peak.peak >= 2

  test "the_implicit_token_is_enough":
    scrubInheritedSupervisor()
    let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
    let daemon = startLoggedDaemon(repoRoot, 8000)
    defer: daemon.stop()
    let s = setUp("m26-implicit-", loggingAction, actionCount = 2)
    defer: removeDir(s.scratch)
    # The enclosing `run` joins the bridge and takes its one free token (its
    # command takes the width explicitly); the build inside it finds none
    # left.
    writeScript(s.scratch / "build.sh", "eval " &
      quoteShell(reproBuildArgs(s.reproBin, s.project,
        s.scratch).quoteShellCommand) & "\n")
    let script = s.bridgeScript("""
echo "bridge-width=$RUNQUOTA_RUN_WIDTH"
"$RQ" run --width 2:2 -- "$NIM" c holder "$DIR/build.sh" || exit 1
echo "build-done"
""")
    let run = daemon.runBounded(s.runquotaCli,
      @[s.runquotaCli, "jobserver", "--width", "2", "--stats-key", "bridge",
        "--", script], s.project, BoundSeconds, maxHostLeases = 1)
    report(run)
    check not run.sawExtraHostLease
    check not run.timedOut
    check run.code == 0
    check "bridge-width=2" in run.output
    check "holder width=2 parallelBuild=2" in run.output
    check "build-done" in run.output
    let peak = peakConcurrency(s.project / "out" / "log")
    checkpoint "actions: " & $peak
    check peak.started == 2
    # Width 1: the implicit token only.
    check peak.peak == 1

  test "each_action_reports_under_the_bridge_lease":
    scrubInheritedSupervisor()
    let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
    let daemon = startLoggedDaemon(repoRoot, 8000)
    defer: daemon.stop()
    let cli = requireRunQuotaCliBin(repoRoot)
    # The action records the daemon's leases and status while it runs: its
    # reporting sub-lease exists exactly then.
    let rq = "RUNQUOTA_SOCKET=" & quoteShell(daemon.socket) &
      " RUNQUOTA_ENDPOINT_SCOPE=private " & quoteShell(cli)
    let s = setUp("m26-report-", "#!/bin/sh\nmkdir -p out\n" &
      rq & " leases --json > out/leases.json\n" &
      rq & " status --json > out/status-during.json\n" &
      "touch out/$1.done\n", statsIdPrefix = "m26.stats.")
    defer: removeDir(s.scratch)
    let script = s.bridgeScript("""
"$RQ" status --json > "$DIR/status-before.json"
eval "$REPRO_BUILD" || exit 1
echo "build-done"
""")
    let run = daemon.runBounded(s.runquotaCli,
      @[s.runquotaCli, "jobserver", "--width", "1:8", "--stats-key", "bridge",
        "--", script], s.project, BoundSeconds, maxHostLeases = 1)
    report(run)
    check not run.sawExtraHostLease
    check not run.timedOut
    check run.code == 0
    check "build-done" in run.output

    proc readJson(path: string): JsonNode =
      try:
        let text = readFile(path)
        parseJson(text[text.find('{') .. ^1])
      except CatchableError:
        nil
    let leases = readJson(s.project / "out" / "leases.json")
    checkpoint "action's leases: " & (if leases.isNil: "none" else: $leases)
    check not leases.isNil
    if leases.isNil: return
    let hosts = leases.hostLeases
    check hosts.len == 1
    if hosts.len != 1: return
    let bridge = hosts[0]
    check bridge{"command_stats_id"}.getStr() == "bridge"
    # Under the action's command stats id, which this recipe makes differ
    # from its id (the label).
    var mine: JsonNode = nil
    for lease in leases["leases"]:
      if lease{"command_stats_id"}.getStr() == "m26.stats.0":
        mine = lease
    check not mine.isNil
    if mine.isNil: return
    check mine{"label"}.getStr() == "m26.action.0"
    check mine{"parent_lease_id"}.getBiggestInt() ==
      bridge{"id"}.getBiggestInt()
    check mine{"resources"}{"cpu_milli"}.getBiggestInt() == 1
    # No memory of its own: it runs inside the bridge's reservation.
    check mine{"resources"}{"memory_bytes"}.getBiggestInt() == 0

    # Nothing reached the host ledger: what it holds is the bridge's alone,
    # before the build and while the action runs.
    proc held(path: string): tuple[cpu, memory: int64] =
      let status = readJson(path)
      if status.isNil or not status.hasKey("reserved"):
        return (-1'i64, -1'i64)
      (status["reserved"]{"cpu_milli"}.getBiggestInt(),
       status["reserved"]{"memory_bytes"}.getBiggestInt())
    let before = held(s.scratch / "status-before.json")
    let during = held(s.project / "out" / "status-during.json")
    checkpoint "host ledger before " & $before & ", during " & $during
    check before.cpu > 0
    check during == before

  test "a_case_out_of_time_leaves_nothing_for_the_next":
    # An enclosing runner's class and parent memory are scrubbed with the
    # rest: under them every case here would measure its runner (a class
    # the private daemon does not declare refuses the bridge outright).
    putEnv("RUNQUOTA_CLASS", "m26-runner-class")
    putEnv("RUNQUOTA_PARENT_MEMORY_BYTES", "1048576")
    scrubInheritedSupervisor()
    check not existsEnv("RUNQUOTA_CLASS")
    check not existsEnv("RUNQUOTA_PARENT_MEMORY_BYTES")
    let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
    const quick = "#!/bin/sh\nmkdir -p out\necho ran > out/$1.done\n"
    const body = """
echo "bridge-width=$RUNQUOTA_RUN_WIDTH"
eval "$REPRO_BUILD" || exit 1
echo "build-done"
"$RQ" run --width 1:8 -- "$NIM" c after
"""
    # The first case of this file, bounded at a few seconds: the build is
    # still running under the bridge when the bound ends the case.
    let first = startLoggedDaemon(repoRoot, 8000)
    let s1 = setUp("m26-short-", quick)
    defer: removeDir(s1.scratch)
    let short = first.runBounded(s1.runquotaCli,
      @[s1.runquotaCli, "jobserver", "--width", "1:8", "--stats-key",
        "bridge", "--", s1.bridgeScript(body)], s1.project,
      ShortBoundSeconds)
    first.stop()
    report(short)
    check short.timedOut
    # Its daemon's lease ledger is gone with its socket.
    check not fileExists(first.socket & ".leases")
    # Nothing the outer command started was still running when the case
    # ended. Read by `runBounded` before it reaped the group's leader, so
    # the group id was still the command's (after the reap it may name
    # somebody else's group). Process groups are POSIX's.
    when defined(posix):
      check short.group > 1
      checkpoint "still running in the group: " & $short.survivors
      check short.survivors.len == 0
    # The next case: a daemon of its own, in a directory of its own, and a
    # bridge that is the only host lease there is.
    let second = startLoggedDaemon(repoRoot, 8000)
    defer: second.stop()
    check second.socket.parentDir != first.socket.parentDir
    let s2 = setUp("m26-next-", quick)
    defer: removeDir(s2.scratch)
    let run = second.runBounded(s2.runquotaCli,
      @[s2.runquotaCli, "jobserver", "--width", "1:8", "--stats-key",
        "bridge", "--", s2.bridgeScript(body)], s2.project, BoundSeconds,
      maxHostLeases = 1)
    report(run)
    check not run.sawExtraHostLease
    check not run.timedOut
    check run.code == 0
    check "bridge-width=8" in run.output
    check "build-done" in run.output
    check "after width=8 parallelBuild=8" in run.output

  test "an_ignored_sigchld_does_not_break_the_bound":
    # A runner that ignores SIGCHLD passes that on through `exec`. The
    # kernel then reaps every child as it exits, and a command that simply
    # finished read as a leader this process had already reaped (an
    # `AssertionDefect` from `leaderExited`). Set here as a runner would
    # leave it; the fixture puts the default back before it starts a child.
    when defined(posix):
      discard signal(SIGCHLD, SIG_IGN)
      let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
      let daemon = startLoggedDaemon(repoRoot, 8000)
      defer: daemon.stop()
      let s = setUp("m26-sigchld-", "#!/bin/sh\nmkdir -p out\n")
      defer: removeDir(s.scratch)
      let run = daemon.runBounded(s.runquotaCli,
        @["/bin/sh", "-c", "echo ended-on-its-own"], s.project, BoundSeconds)
      report(run)
      check not run.timedOut
      check run.code == 0
      check "ended-on-its-own" in run.output
      check run.survivors.len == 0
    else:
      skip("SIGCHLD and process groups are POSIX's; this platform has neither")
