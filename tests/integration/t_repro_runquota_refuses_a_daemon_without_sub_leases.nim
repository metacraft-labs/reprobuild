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
## AN INNER BUILD IN A LEASED ACTION, AGAINST THE SAME OLD DAEMON. The
## engine names an action's lease in its environment
## (`RUNQUOTA_PARENT_LEASE`, with `REPROBUILD_NO_RUNQUOTA=0`) so that a build
## nested in the action takes sub-leases of it. A daemon below the sub-lease
## minor cannot grant those, and the nested build would then stop, as above,
## failing the outer action: a fleet host whose `runquotad` predates
## sub-leases could no longer run a build that runs `repro build` inside an
## action. So the engine names the parent only when the daemon that granted
## the lease speaks sub-leases, and otherwise gives the action the
## environment it always had: `REPROBUILD_NO_RUNQUOTA=1` and no parent, under
## which a nested build runs its actions unmanaged inside the outer lease.
##
## * an_inner_build_in_a_leased_action_runs_unmanaged_against_an_old_daemon
##   (inline session) and ..._on_the_helper_path: an outer build whose one
##   action records its RunQuota variables and runs an inner build. The
##   outer build succeeds, the inner build finished, and the action was
##   given `REPROBUILD_NO_RUNQUOTA=1` and no parent. Mutation: the engine's
##   state before this case, which named the parent on every leased launch:
##   the inner build stops with `ReproRunQuotaUpgradeRequired` and the outer
##   action fails.
## * an_inner_build_in_a_leased_action_sub_leases_against_a_current_daemon:
##   the control. The same build without the knob gives the action
##   `REPROBUILD_NO_RUNQUOTA=0` and its lease as the parent, so the cases
##   above test the daemon's minor and nothing else.
##
## THE INNER BUILD IS THIS BINARY (`inner-build`), running the engine's
## `runBuild` with the unleased fallback enabled, as `repro build` runs it.
## It has to read the knob, and the shipped `repro` is never compiled with
## it, so a real `repro` nested here would meet the daemon's true minor and
## pass whatever the outer engine did. Every decision under test is the
## engine's (`runBuild` honours `REPROBUILD_NO_RUNQUOTA` and
## `RUNQUOTA_PARENT_LEASE` itself), not the command-line parser's.
##
## THE HELPER PATH'S PROBE CONNECTS AS THE HELPERS DO. On the helper path the
## engine asks the daemon once whether the helpers' leases will be
## sub-leases (`helperLeasesAreSubLeases`). The helpers connect through the
## class socket `RUNQUOTA_CLASS` names (`connectDefault`); a probe that
## connected to the shared endpoint instead answered "no daemon" where only
## the class socket is reachable, as in a CI container that is given that
## socket alone, so the build kept no local pool gate and skipped the
## old-daemon refusal (and, through the reachability probe, ran unleased). The daemon in these cases serves a class `ci`, and
## `RUNQUOTA_SOCKET` names a path beside its class socket where nothing
## listens.
##
## * the_probe_reaches_a_daemon_through_its_class_socket: under a parent,
##   the probe answers true; an inline session opened the same way sub-leases
##   (the control: the class socket is where the session's daemon is).
##   Mutation: the probe connecting to `RUNQUOTA_SOCKET` answers false.
## * the_probe_refuses_an_old_daemon_behind_its_class_socket: with the knob,
##   the probe raises `ReproRunQuotaUpgradeRequired`. Mutation: as above, it
##   answers false and refuses nothing.
## * a_build_under_a_parent_against_an_old_daemon_behind_a_class_socket_stops_on_the_helper_path:
##   the helper-path build stops once, as in the second suite. The helper
##   path's reachability probe (`probeRunQuotaEndpoint`), which decides
##   whether its actions are leased at all, must connect the same way.
##   Mutation: either probe connecting to `RUNQUOTA_SOCKET`. Measured with
##   both doing so: the build took the daemon for absent and ran both
##   actions unleased.
##
## No other mocks: real `runquotad`, real client library, real sessions,
## and a real engine build whose actions are this binary (`fixture-action`,
## `outer-action`), which also serves the RunQuota helper role the engine
## starts on the helper path, as `t_build_declares_its_pools_to_runquota`
## does.

# The RunQuota helper role of the image this test stands in for.
from repro_cli_support/runquota_helper_cli import runRunQuotaHelperArgs,
  selectsRunQuotaHelper
import std/[os, osproc, strutils, tempfiles, unittest]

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

proc depfileAction(id: string; argv: openArray[string];
                   workRoot, output, depfile: string): BuildAction =
  ## One action whose command writes `output` (relative to `workRoot`) and
  ## the make-style `depfile` that accounts for it (no monitor needed).
  action(id, argv, cwd = workRoot, outputs = [output],
    commandStatsId = id,
    dependencyPolicy = DependencyGatheringPolicy(
      kind: dgRecognizedFormat,
      completeness: decComplete,
      recognizedReports: @[RecognizedDependencyReportSpec(
        formatName: DependencyFormatName(MakeDepfileFormatName),
        outputs: @[ExpectedDependencyFile(logicalName: "deps",
          path: depfile, required: true)],
        completeness: decComplete)]),
    governingLockIdentity = lockIdentityOutsideSolvedGraph())

proc engineConfig(root: string; inline: bool): BuildEngineConfig =
  ## As `repro build` runs: an endpoint that cannot be used is answered by
  ## running unleased. A refusal must not be taken for one.
  BuildEngineConfig(
    cacheRoot: root / ".repro-cache",
    runQuotaCliPath: getAppFilename(),
    maxParallelism: 2'u32,
    stdoutLimit: 256 * 1024,
    stderrLimit: 256 * 1024,
    inlineRunQuota: inline,
    fallbackToRunQuotaBypass: true)

const RecordedVariables = ["REPROBUILD_NO_RUNQUOTA", "RUNQUOTA_PARENT_LEASE",
  "RUNQUOTA_PARENT_CPU_MILLI"]

proc innerBuildMain(args: seq[string]): int =
  ## "inner-build" <work root>: a one-action build in that root, run by the
  ## engine with this process's environment, as a `repro build` nested in
  ## an action would be. 0 when it finished, 1 when it raised, 2 when its
  ## action failed; what went wrong is on stderr.
  if args.len != 2:
    return 64
  let workRoot = args[1]
  createDir(workRoot)
  let app = getAppFilename()
  try:
    let run = runBuild(graph([depfileAction("inner-action",
      [app, "fixture-action", workRoot / "out" / "inner.txt",
        workRoot / "deps" / "inner.d"], workRoot, "out/inner.txt",
      "deps/inner.d")]), engineConfig(workRoot, inline = true))
    for item in run.results:
      if item.status == asFailed:
        stderr.writeLine "inner action " & item.id & " failed: " & item.stderr
        return 2
  except CatchableError as err:
    stderr.writeLine "inner build raised " & $err.name & ": " & err.msg
    return 1
  0

proc outerActionMain(args: seq[string]): int =
  ## "outer-action" <record> <inner work root> <output> <depfile>: records
  ## the RunQuota variables this action was given in <record>, runs an inner
  ## build (`inner-build`) and keeps its output in <record>.inner.log, then
  ## writes <output> and <depfile>. Fails when the inner build does.
  if args.len != 5:
    return 64
  var text = ""
  for name in RecordedVariables:
    text.add name & "=" & (if existsEnv(name): getEnv(name) else: "<unset>") &
      "\n"
  writeFile(args[1], text)
  let (output, code) = execCmdEx(quoteShell(getAppFilename()) &
    " inner-build " & quoteShell(args[2]))
  writeFile(args[1] & ".inner.log", output)
  if code != 0:
    stderr.write output
    return 1
  fixtureMain(@["fixture-action", args[3], args[4]])
  0

when isMainModule:
  let params = commandLineParams()
  if params.len > 0 and params[0] == "fixture-action":
    fixtureMain(params)
    quit 0
  if params.len > 0 and params[0] == "inner-build":
    quit innerBuildMain(params)
  if params.len > 0 and params[0] == "outer-action":
    quit outerActionMain(params)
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
    actions.add depfileAction("old-daemon-" & $i, [app, "fixture-action",
      workRoot / "out" / ($i & ".txt"), workRoot / depfile], workRoot,
      "out/" & $i & ".txt", depfile)
  graph(actions)

proc readOr(path, missing: string): string =
  ## `path`'s contents, or `missing` when it cannot be read.
  try: readFile(path) except IOError: missing

const ClassName = "ci"

proc startClassOnlyDaemon(repoRoot, root: string): LoggedDaemon =
  ## A private daemon that serves the class `ci` beside its endpoint, with
  ## `RUNQUOTA_CLASS=ci` and `RUNQUOTA_SOCKET` naming a path in the same
  ## directory where nothing listens: only the class socket is reachable, as
  ## in a container given that socket alone. The class's defaults (mode
  ## 0600, this user) admit this process. The caller stops the daemon and
  ## removes `RUNQUOTA_CLASS`.
  let hostFile = root / "host.toml"
  writeFile(hostFile, "schema = \"runquota.host-config.v1\"\n" &
    "[reservation." & ClassName & "]\ncpu-milli = 1000\nlend = false\n")
  result = startLoggedDaemon(repoRoot, 2000, ["--host-config", hostFile])
  let dir = result.socket.parentDir
  let classSocket = dir / ("class-" & ClassName & ".sock")
  proc present(path: string): bool =
    try:
      discard getFileInfo(path, followSymlink = false)
      true
    except OSError:
      false
  for _ in 0 ..< 1200:
    if present(classSocket):
      break
    sleep(25)
  doAssert present(classSocket), "the daemon did not create " & classSocket
  let unserved = dir / "nothing-listens-here.sock"
  doAssert not present(unserved)
  putEnv("RUNQUOTA_SOCKET", unserved)
  putEnv("RUNQUOTA_CLASS", ClassName)

type OldDaemonBuild = object
  errorName, message: string
  outputs: int
  failedActions: seq[string]

proc buildUnderParentAgainstOldDaemon(inline: bool;
                                      classOnly = false): OldDaemonBuild =
  ## Runs the two-action graph under an inherited parent against a daemon
  ## that announces the minor before sub-leases. Returns what happened; the
  ## checks are in the test bodies. `classOnly`: the daemon is reachable
  ## only through its class socket (`startClassOnlyDaemon`).
  scrubInheritedSupervisor()
  let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
  let root = createTempDir("repro-old-daemon-build-", "")
  defer: removeDir(root)
  let daemon =
    if classOnly: startClassOnlyDaemon(repoRoot, root)
    else: startLoggedDaemon(repoRoot, 1000)
  defer: daemon.stop()
  defer: delEnv("RUNQUOTA_CLASS")
  defer: withKnob(false)
  let workRoot = root / "work"
  createDir(workRoot)
  putEnv("RUNQUOTA_PARENT_LEASE", UnknownParent)
  defer: delEnv("RUNQUOTA_PARENT_LEASE")
  withKnob(true)
  try:
    let run = runBuild(twoActionGraph(getAppFilename(), workRoot),
      engineConfig(root, inline))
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


type NestedBuild = object
  errorName, message: string
  failedActions: seq[string]
  record, innerLog: string
  innerFinished: bool

proc outerBuildRunsAnInnerBuild(inline, oldDaemon: bool): NestedBuild =
  ## An outer build whose one action records its RunQuota variables and runs
  ## an inner build (`outer-action`), against a daemon that announces the
  ## minor before sub-leases when `oldDaemon`. The outer build has no parent
  ## of its own, so it opens its session and takes a host lease for the
  ## action on either daemon. Returns what happened; the checks are in the
  ## test bodies.
  scrubInheritedSupervisor()
  let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
  let daemon = startLoggedDaemon(repoRoot, 1000)
  defer: daemon.stop()
  defer: withKnob(false)
  let root = createTempDir("repro-old-daemon-nested-", "")
  defer: removeDir(root)
  let workRoot = root / "work"
  createDir(workRoot)
  let record = root / "outer-action.env"
  let innerWork = root / "inner"
  withKnob(oldDaemon)
  try:
    let run = runBuild(graph([depfileAction("outer-action",
      [getAppFilename(), "outer-action", record, innerWork,
        workRoot / "out" / "outer.txt", workRoot / "deps" / "outer.d"],
      workRoot, "out/outer.txt", "deps/outer.d")]),
      engineConfig(root, inline))
    for item in run.results:
      if item.status == asFailed:
        result.failedActions.add(item.id & ": " & item.stderr)
  except CatchableError as err:
    result.errorName = $err.name
    result.message = err.msg
  result.record = readOr(record, "")
  result.innerLog = readOr(record & ".inner.log", "")
  result.innerFinished = fileExists(innerWork / "out" / "inner.txt")
  checkpoint "outer build raised " & result.errorName & ": " & result.message
  checkpoint "failed actions: " & $result.failedActions
  checkpoint "the action's RunQuota variables:\n" & result.record
  checkpoint "inner build output:\n" & result.innerLog

proc ranUnmanaged(build: NestedBuild): bool =
  ## The outer build succeeded, the inner one finished, and the action got
  ## the environment of an action whose daemon cannot sub-lease.
  build.errorName.len == 0 and build.failedActions.len == 0 and
    build.innerFinished and
    "REPROBUILD_NO_RUNQUOTA=1\n" in build.record and
    "RUNQUOTA_PARENT_LEASE=<unset>\n" in build.record and
    "RUNQUOTA_PARENT_CPU_MILLI=<unset>\n" in build.record

suite "an inner build in a leased action, against a daemon without sub-leases":

  test "an_inner_build_in_a_leased_action_runs_unmanaged_against_an_old_daemon":
    check ranUnmanaged(outerBuildRunsAnInnerBuild(inline = true,
      oldDaemon = true))

  test "an_inner_build_in_a_leased_action_runs_unmanaged_against_an_old_daemon_on_the_helper_path":
    check ranUnmanaged(outerBuildRunsAnInnerBuild(inline = false,
      oldDaemon = true))

  test "an_inner_build_in_a_leased_action_sub_leases_against_a_current_daemon":
    let build = outerBuildRunsAnInnerBuild(inline = true, oldDaemon = false)
    check build.errorName.len == 0
    check build.failedActions.len == 0
    check build.innerFinished
    check "REPROBUILD_NO_RUNQUOTA=0\n" in build.record
    check "RUNQUOTA_PARENT_LEASE=<unset>" notin build.record
    check "RUNQUOTA_PARENT_CPU_MILLI=<unset>" notin build.record

suite "the helper path's probe connects as the helpers do":

  test "the_probe_reaches_a_daemon_through_its_class_socket":
    scrubInheritedSupervisor()
    let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
    let root = createTempDir("repro-class-probe-", "")
    defer: removeDir(root)
    let daemon = startClassOnlyDaemon(repoRoot, root)
    defer: daemon.stop()
    defer: delEnv("RUNQUOTA_CLASS")
    putEnv("RUNQUOTA_PARENT_LEASE", UnknownParent)
    defer: delEnv("RUNQUOTA_PARENT_LEASE")
    withKnob(false)
    check helperLeasesAreSubLeases()
    # The control: the inline session, which connects as the helpers do,
    # finds the daemon there and sub-leases.
    let session = openRunQuotaSession()
    defer: session.close()
    check session.subLeasing()

  test "the_probe_refuses_an_old_daemon_behind_its_class_socket":
    scrubInheritedSupervisor()
    let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
    let root = createTempDir("repro-class-probe-old-", "")
    defer: removeDir(root)
    let daemon = startClassOnlyDaemon(repoRoot, root)
    defer: daemon.stop()
    defer: delEnv("RUNQUOTA_CLASS")
    defer: withKnob(false)
    putEnv("RUNQUOTA_PARENT_LEASE", UnknownParent)
    defer: delEnv("RUNQUOTA_PARENT_LEASE")
    withKnob(true)
    var answered = false
    var errorName = ""
    var message = ""
    try:
      answered = helperLeasesAreSubLeases()
    except ReproRunQuotaError as err:
      errorName = $err.name
      message = err.msg
    checkpoint "answered " & $answered & ", raised " & errorName & ": " &
      message
    check errorName == "ReproRunQuotaUpgradeRequired"
    check "predates sub-leases" in message

  test "a_build_under_a_parent_against_an_old_daemon_behind_a_class_socket_stops_on_the_helper_path":
    check checkStopped(buildUnderParentAgainstOldDaemon(inline = false,
      classOnly = true))
