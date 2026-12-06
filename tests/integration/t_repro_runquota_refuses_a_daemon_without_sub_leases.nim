## A build under a parent lease stops, naming the upgrade, against a RunQuota
## daemon that predates sub-leases; inside a jobserver bridge it only loses
## its report.
##
## WHY. A build started with `RUNQUOTA_PARENT_LEASE` takes its actions'
## leases as sub-leases of that parent. A daemon below the protocol minor
## that carries sub-leases cannot grant one. Taking host leases instead
## would queue them behind the reservation the build's own ancestor holds,
## for ever when the ancestor holds the whole budget. So the session the
## engine opens refuses: `openRunQuotaSession` raises
## `ReproRunQuotaUpgradeRequired`, naming the daemon's minor and the
## upgrade, the way every supervising RunQuota client exits 1 there. The
## engine lets that error stop the build; it is never the unleased fallback,
## which is for a daemon that is not there at all. A build that joined a
## jobserver bridge needs no sub-lease to run (its width is the bridge's
## tokens), so the same daemon costs it only the per-action report.
##
## WHAT IS GUARDED, with the mutation that breaks it:
##
## * a_parent_lease_against_an_old_daemon_is_refused: the session refuses,
##   and the message names the upgrade. Mutation: taking host leases
##   instead (the session opens).
## * a_parent_the_daemon_does_not_know_is_not_refused: the control. The
##   same parent against the same daemon without the knob opens a session
##   whose leases are sub-leases; the daemon decides later whether that
##   parent is usable (it falls back to host leases when it is not).
## * inside_a_bridge_only_the_report_is_lost: with no parent and a bridge
##   lease, the old daemon gives the build no reporter and refuses nothing;
##   the same daemon without the knob gives it one. This also shows the
##   knob was applied, so the first case cannot pass vacuously.
##
## THE OLD DAEMON IS A TEST KNOB. The daemon is the real `runquotad`, on a
## private endpoint; this binary is compiled with `-d:runquotaTestKnobs`,
## which makes RunQuota's client library read `RUNQUOTA_TEST_DAEMON_MINOR`
## after `Hello` and record that lower minor for the daemon, exactly as an
## older daemon's answer would have set it. RunQuota's own nested-client
## tests make an old daemon the same way, for the same reason: what is under
## test is the client's decision, which reads only its record of the
## daemon's minor, and the last daemon below that minor predates every
## fixture that starts a private daemon.
##
## * a_build_under_a_parent_against_an_old_daemon_stops (inline session)
##   and ..._on_the_helper_path (out-of-process helper): the BUILD, run
##   through the engine's `runBuild` with the unleased fallback enabled (as
##   `repro build` runs it), raises `ReproRunQuotaUpgradeRequired` once,
##   before any action runs. The CLI turns that error into exit 1 with its
##   message, as it does any error a build raises. Mutations: the engine
##   catching the refusal as a connection failure (the inline session's
##   `except ReproRunQuotaUpgradeRequired` re-raise deleted) runs both
##   actions unleased and the build succeeds; on the helper path, which has
##   no session of its own to refuse, each action used to fail in its helper
##   ("process launch failed") instead of the build stopping once.
##
## No other mocks: real `runquotad`, real client library, real sessions,
## and a real engine build whose actions are this binary (`fixture-action`),
## which also serves the RunQuota helper role the engine starts on the
## helper path, as `t_build_declares_its_pools_to_runquota` does.

# The RunQuota helper role of the image this test stands in for.
from repro_cli_support/runquota_helper_cli import runRunQuotaHelperArgs,
  selectsRunQuotaHelper
import std/[os, strutils, tempfiles, unittest]

import repro_build_engine
import repro_core
import repro_depfile
import repro_runquota
import nested_engine_fixture

proc fixtureMain(args: seq[string]) =
  # "fixture-action" <output> <depfile>: writes both and exits 0.
  if args.len != 3:
    quit 64
  createDir(args[1].parentDir)
  writeFile(args[1], "ran\n")
  createDir(args[2].parentDir)
  # A relative target: a drive-letter colon would read as the separator.
  writeFile(args[2], "out/" & args[1].extractFilename & ":\n")

when isMainModule:
  let params = commandLineParams()
  if params.len > 0 and params[0] == "fixture-action":
    fixtureMain(params)
    quit 0
  if selectsRunQuotaHelper(params):
    quit runRunQuotaHelperArgs(params)

when not defined(runquotaTestKnobs):
  {.error: "compile this test with -d:runquotaTestKnobs: its old daemon " &
    "is RunQuota's RUNQUOTA_TEST_DAEMON_MINOR knob".}

const
  OldMinor = "4"
    ## The minor before sub-leases (RunQuota's `SubLeaseMinor` is 5).
  UnknownParent = "999999"
    ## A parent lease no daemon run granted.

proc withKnob(on: bool) =
  if on: putEnv("RUNQUOTA_TEST_DAEMON_MINOR", OldMinor)
  else: delEnv("RUNQUOTA_TEST_DAEMON_MINOR")

suite "a build against a daemon without sub-leases":

  test "a_parent_lease_against_an_old_daemon_is_refused":
    scrubInheritedSupervisor()
    let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
    let daemon = startLoggedDaemon(repoRoot, 1000)
    defer: daemon.stop()
    defer: withKnob(false)
    putEnv("RUNQUOTA_PARENT_LEASE", UnknownParent)
    defer: delEnv("RUNQUOTA_PARENT_LEASE")
    withKnob(true)
    # Caught as the base RunQuota error and told apart by name, so the case
    # also compiles, and fails, against an engine that does not refuse.
    var message = ""
    var refused = false
    var errorName = ""
    try:
      let session = openRunQuotaSession()
      session.close()
    except ReproRunQuotaError as err:
      refused = true
      errorName = $err.name
      message = err.msg
    checkpoint errorName & ": " & message
    check refused
    # Not a connection failure, which a caller may answer by running
    # unleased: the daemon is there, only too old.
    check errorName == "ReproRunQuotaUpgradeRequired"
    check "predates sub-leases" in message
    check "RUNQUOTA_PARENT_LEASE=" & UnknownParent in message
    check "upgrade runquotad to protocol minor" in message

  test "a_parent_the_daemon_does_not_know_is_not_refused":
    scrubInheritedSupervisor()
    let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
    let daemon = startLoggedDaemon(repoRoot, 1000)
    defer: daemon.stop()
    putEnv("RUNQUOTA_PARENT_LEASE", UnknownParent)
    defer: delEnv("RUNQUOTA_PARENT_LEASE")
    withKnob(false)
    let session = openRunQuotaSession()
    defer: session.close()
    check session.subLeasing()

  test "inside_a_bridge_only_the_report_is_lost":
    scrubInheritedSupervisor()
    let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
    let daemon = startLoggedDaemon(repoRoot, 1000)
    defer: daemon.stop()
    defer: withKnob(false)
    # Inside a bridge there is no parent lease, only the bridge's.
    putEnv("RUNQUOTA_BRIDGE_LEASE", UnknownParent)
    defer: delEnv("RUNQUOTA_BRIDGE_LEASE")

    withKnob(true)
    let oldReporter = openBridgeReporter()
    check oldReporter.isNil
    oldReporter.close()
    # Nothing refuses the build: its session opens, and takes host leases
    # only if it ever asks for one (a joined build asks for none).
    let session = openRunQuotaSession()
    check not session.subLeasing()
    session.close()

    withKnob(false)
    let reporter = openBridgeReporter()
    check not reporter.isNil
    reporter.close()


proc twoActionGraph(app, workRoot: string): BuildGraph =
  ## Two independent actions, each this binary writing one output and the
  ## depfile that accounts for it (no monitor needed).
  var actions: seq[BuildAction] = @[]
  for i in 0 ..< 2:
    let depfile = "deps/" & $i & ".d"
    actions.add action("old-daemon-" & $i, [app, "fixture-action",
      workRoot / "out" / ($i & ".txt"), workRoot / depfile],
      cwd = workRoot, outputs = ["out/" & $i & ".txt"],
      commandStatsId = "old-daemon-" & $i,
      dependencyPolicy = DependencyGatheringPolicy(
        kind: dgRecognizedFormat,
        completeness: decComplete,
        recognizedReports: @[RecognizedDependencyReportSpec(
          formatName: DependencyFormatName(MakeDepfileFormatName),
          outputs: @[ExpectedDependencyFile(logicalName: "deps",
            path: depfile, required: true)],
          completeness: decComplete)]),
      governingLockIdentity = lockIdentityOutsideSolvedGraph())
  graph(actions)

type OldDaemonBuild = object
  errorName, message: string
  outputs: int
  failedActions: seq[string]

proc buildUnderParentAgainstOldDaemon(inline: bool): OldDaemonBuild =
  ## Runs the two-action graph under an inherited parent against a daemon
  ## that announces the minor before sub-leases. Returns what happened; the
  ## checks are in the test bodies.
  scrubInheritedSupervisor()
  let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
  let daemon = startLoggedDaemon(repoRoot, 1000)
  defer: daemon.stop()
  defer: withKnob(false)
  let root = createTempDir("repro-old-daemon-build-", "")
  defer: removeDir(root)
  let workRoot = root / "work"
  createDir(workRoot)
  putEnv("RUNQUOTA_PARENT_LEASE", UnknownParent)
  defer: delEnv("RUNQUOTA_PARENT_LEASE")
  withKnob(true)
  try:
    let run = runBuild(twoActionGraph(getAppFilename(), workRoot),
      BuildEngineConfig(
        cacheRoot: root / ".repro-cache",
        runQuotaCliPath: getAppFilename(),
        maxParallelism: 2'u32,
        stdoutLimit: 256 * 1024,
        stderrLimit: 256 * 1024,
        inlineRunQuota: inline,
        # As `repro build` runs: an endpoint that cannot be used is answered
        # by running unleased. The refusal must not be taken for one.
        fallbackToRunQuotaBypass: true))
    for item in run.results:
      if item.status == asFailed:
        result.failedActions.add(item.id & ": " & item.stderr)
  except CatchableError as err:
    result.errorName = $err.name
    result.message = err.msg
  for i in 0 ..< 2:
    if fileExists(workRoot / "out" / ($i & ".txt")):
      inc result.outputs

proc checkStopped(build: OldDaemonBuild): bool =
  checkpoint "raised " & build.errorName & ": " & build.message
  checkpoint "outputs: " & $build.outputs & ", failed actions: " &
    $build.failedActions
  build.errorName == "ReproRunQuotaUpgradeRequired" and
    "predates sub-leases" in build.message and
    "RUNQUOTA_PARENT_LEASE=" & UnknownParent in build.message and
    "upgrade runquotad to protocol minor" in build.message and
    build.outputs == 0 and build.failedActions.len == 0

suite "a build against a daemon without sub-leases stops once":

  test "a_build_under_a_parent_against_an_old_daemon_stops":
    check checkStopped(buildUnderParentAgainstOldDaemon(inline = true))

  test "a_build_under_a_parent_against_an_old_daemon_stops_on_the_helper_path":
    check checkStopped(buildUnderParentAgainstOldDaemon(inline = false))
