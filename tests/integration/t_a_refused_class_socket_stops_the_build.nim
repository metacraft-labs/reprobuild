## A build whose class socket refuses it stops; it never runs unleased.
##
## WHY. `RUNQUOTA_CLASS` names the class a build's work claims, and the
## RunQuota client connects to that class's socket beside the endpoint
## (`runquota_client.connectForClass`). Who may claim a class is decided by
## the operating system's access check on that socket, which the host file
## sets. A refusal there means the work asked for a reservation it may not
## have; running it unleased instead puts it outside every budget, which is
## what the refusal exists to prevent. So, unlike a refused shared endpoint
## (a warning, then the unleased fallback), a refused class socket stops the
## build with exit 1, strict mode or not, as RunQuota's own launchers do
## (`tryConnectDefault`, `unleasedFallback`).
##
## Before this case the engine classified the client's
## `ClassSocketRefusedError` as an unclassified failure (`refOther`) at the
## shared endpoint's path, and its fallback warned and ran every action
## unleased, on the inline path (`openRunQuotaSession`) and on the helper
## path (`probeRunQuotaEndpoint`) alike.
##
## THE SETUP, as the defect was reproduced: a private daemon serving class
## `ci` beside its endpoint, the class socket's mode set to 0000 so that its
## owner, this process, is refused (`EACCES`), the shared socket served and
## named by `RUNQUOTA_SOCKET`, and `RUNQUOTA_CLASS=ci`.
##
## WHAT IS GUARDED, with the mutation that breaks it:
##
## * the_probe_names_the_class_socket_and_refuses_to_run_unleased: the
##   helper path's probe classifies the failure as a class refusal, names
##   the class socket (not the shared endpoint), and the fallback decision
##   is not to run. It is NOT a refusal of this process's credentials: the
##   client's own trust check refused the 0000 socket before any connect,
##   although `access(2)` on it says EACCES. Mutations: the class refusal
##   classified as `refOther` (kind, path and decision all fail);
##   `byCredentials` taken from `access(2)` on the class socket, as the
##   engine did before (the credentials check fails). The kernel's own
##   denial is in `t_a_class_refusal_is_judged_by_the_connect_that_failed`.
## * an_undeclared_class_stops_the_helper_build_at_its_probe: a class with no
##   socket, which the daemon refuses only at the session's registration on
##   the shared socket. The helper path's probe registers a session when a
##   class is named, so the build stops once, before any action. Mutation,
##   and the engine before: the probe stopped at the Hello, answered
##   "reachable", and each helper failed its own action.
## * a_failure_after_the_connect_is_a_class_refusal_once_a_class_is_named:
##   `runQuotaFailureUnderClass`, the engine's classification of a failure
##   the session open did not classify, with a class named: a class
##   refusal, by credentials when it was the kernel's `EACCES`. A unit check
##   of the classification: no such failure can be made on demand.
## * a_refused_class_socket_stops_the_inline_build and
##   ..._helper_build: the engine's `runBuild`, with the unleased fallback
##   enabled as `repro build` runs it, raises once, before any action runs,
##   naming the class socket. Mutation: `runQuotaUnleasedFallback` answering
##   `run: true` for the class refusal: both actions run unleased and the
##   build succeeds.
## * repro_build_exits_1_on_a_refused_class_socket: the shipped `repro
##   build` (`--daemon=off`) exits 1, names the class socket, and runs no
##   action. Same mutation.
## * a_path_too_long_under_a_class_says_to_shorten_it: `RUNQUOTA_SOCKET`
##   names a path that does not fit the platform's socket address, with a
##   class named. The client raises before any connect, and the probe
##   classifies it as a class refusal whose cause is `crcPathTooLong`; the
##   hint says to shorten the endpoint's directory and never to start a
##   daemon, which can never listen there. Without the class it is no class
##   refusal, and its error is named `ENAMETOOLONG`. Mutation (the engine
##   built against the runquota that predates `crcPathTooLong`): the error
##   read as "no answer", and the hint said `runquota daemon start`.
## * with_no_class_the_same_daemon_builds: the control. With
##   `RUNQUOTA_CLASS` unset, the same daemon on the same shared socket
##   leases both actions and the build succeeds, inline, on the helper path
##   and through `repro build`; so the cases above test the class refusal
##   and nothing else.
##
## No mocks: a real `runquotad` on a private endpoint, the real client
## library, a real engine build whose actions and RunQuota helpers are this
## binary (`fixture-action`, the helper role, as
## `t_repro_runquota_refuses_a_daemon_without_sub_leases` does), and the
## real `repro` binary.
##
## Linux only: a daemon serves class sockets only where its platform leg has
## switched them on (`runquota_protocol.ClassSocketsServed`), which is Linux.

# The RunQuota helper role of the image this test stands in for.
from repro_cli_support/runquota_helper_cli import runRunQuotaHelperArgs,
  selectsRunQuotaHelper
import std/[os, osproc, posix, strutils, tempfiles, unittest]

import repro_build_engine
import repro_core
import repro_depfile
import repro_runquota
import repro_test_support
import nested_engine_fixture

proc fixtureMain(args: seq[string]) =
  # "fixture-action" <output> <depfile>: writes both and exits 0.
  if args.len != 3:
    quit 64
  createDir(args[1].parentDir)
  writeFile(args[1], "ran\n")
  createDir(args[2].parentDir)
  writeFile(args[2], "out/" & args[1].extractFilename & ":\n")

when isMainModule:
  let params = commandLineParams()
  if params.len > 0 and params[0] == "fixture-action":
    fixtureMain(params)
    quit 0
  if selectsRunQuotaHelper(params):
    quit runRunQuotaHelperArgs(params)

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

proc twoActionGraph(app, workRoot: string): BuildGraph =
  var actions: seq[BuildAction] = @[]
  for i in 0 ..< 2:
    let depfile = "deps/" & $i & ".d"
    actions.add depfileAction("class-refused-" & $i, [app, "fixture-action",
      workRoot / "out" / ($i & ".txt"), workRoot / depfile], workRoot,
      "out/" & $i & ".txt", depfile)
  graph(actions)

proc engineConfig(root: string; inline: bool): BuildEngineConfig =
  ## As `repro build` runs: an endpoint that cannot be used is answered by
  ## running unleased. A class refusal must not be taken for one.
  BuildEngineConfig(
    cacheRoot: root / ".repro-cache",
    runQuotaCliPath: getAppFilename(),
    maxParallelism: 2'u32,
    stdoutLimit: 256 * 1024,
    stderrLimit: 256 * 1024,
    inlineRunQuota: inline,
    fallbackToRunQuotaBypass: true)

const
  ClassName = "ci"
  BoundSeconds = 600
    ## Far above a cold one-action `repro build` on a loaded host.

proc present(path: string): bool =
  try:
    discard getFileInfo(path, followSymlink = false)
    true
  except OSError:
    false

type ClassCase = object
  daemon: LoggedDaemon
  root, classSocket: string

proc startRefusingClassDaemon(prefix: string; claim = ClassName;
                              refuseClassSocket = true): ClassCase =
  ## A private daemon serving class `ci` beside its shared socket, whose
  ## class socket refuses this process (mode 0000) unless
  ## `refuseClassSocket` is false. `RUNQUOTA_SOCKET` names the served shared
  ## socket and `RUNQUOTA_CLASS` the class `claim`. The caller stops the
  ## daemon, removes `root` and unsets `RUNQUOTA_CLASS`.
  doAssert geteuid() != 0, "root bypasses the socket's mode"
  scrubInheritedSupervisor()
  delEnv("RUNQUOTA_CLASS")
  let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
  result.root = createTempDir(prefix, "")
  let hostFile = result.root / "host.toml"
  writeFile(hostFile, "schema = \"runquota.host-config.v1\"\n" &
    "[reservation." & ClassName & "]\ncpu-milli = 1000\nlend = false\n")
  result.daemon = startLoggedDaemon(repoRoot, 2000,
    ["--host-config", hostFile])
  result.classSocket = result.daemon.socket.parentDir /
    ("class-" & ClassName & ".sock")
  for _ in 0 ..< 1200:
    if present(result.classSocket):
      break
    sleep(25)
  doAssert present(result.classSocket),
    "the daemon did not create " & result.classSocket
  if refuseClassSocket:
    doAssert chmod(result.classSocket.cstring, Mode(0)) == 0
  # The premise, measured: the shared socket serves this process.
  doAssert probeRunQuotaEndpoint().kind == refNone,
    "the shared socket does not serve this process"
  putEnv("RUNQUOTA_CLASS", claim)

proc finish(c: ClassCase) =
  delEnv("RUNQUOTA_CLASS")
  c.daemon.stop()
  removeDir(c.root)

type EngineBuild = object
  errorName, message: string
  outputs: int
  failedActions: seq[string]

proc engineBuild(root: string; inline: bool): EngineBuild =
  ## The two-action graph, built by `runBuild` in `root / work`.
  let workRoot = root / (if inline: "work-inline" else: "work-helper")
  createDir(workRoot)
  try:
    let run = runBuild(twoActionGraph(getAppFilename(), workRoot),
      engineConfig(workRoot, inline))
    for item in run.results:
      if item.status == asFailed:
        result.failedActions.add(item.id & ": " & item.stderr)
  except CatchableError as err:
    result.errorName = $err.name
    result.message = err.msg
  for i in 0 ..< 2:
    if fileExists(workRoot / "out" / ($i & ".txt")):
      inc result.outputs
  checkpoint "raised " & result.errorName & ": " & result.message
  checkpoint "outputs: " & $result.outputs & ", failed actions: " &
    $result.failedActions

proc stopped(build: EngineBuild; classSocket: string): bool =
  build.errorName.len > 0 and classSocket in build.message and
    ("class " & ClassName & " refused") in build.message and
    "not running the command" in build.message and
    build.outputs == 0 and build.failedActions.len == 0

proc built(build: EngineBuild): bool =
  build.errorName.len == 0 and build.outputs == 2 and
    build.failedActions.len == 0

proc reproBuild(c: ClassCase; name: string): tuple[code: int; output: string;
                                                  ran: bool] =
  ## `repro build` of a one-action project in `c.root / name`.
  let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
  let reproBin = requireBinary(reproBinaryPath(repoRoot),
    "reprobuild.apps.repro")
  let project = c.root / name / "recipe"
  writeOneActionProject(project, "#!/bin/sh\nmkdir -p out\n" &
    "touch out/$1.done\n")
  let run = c.daemon.runBounded(requireRunQuotaCliBin(repoRoot),
    reproBuildArgs(reproBin, project, c.root / name), project, BoundSeconds)
  checkpoint "repro build exit " & $run.code &
    (if run.timedOut: " (timed out)" else: "") & ":\n" & run.output
  (run.code, run.output, fileExists(project / "out" / "0.done"))

suite "a refused class socket stops the build":

  test "the_probe_names_the_class_socket_and_refuses_to_run_unleased":
    let c = startRefusingClassDaemon("repro-class-refused-probe-")
    defer: c.finish()
    let probe = probeRunQuotaEndpoint()
    checkpoint "probe: " & $probe
    check $probe.kind == "refClassRefused"
    check probe.endpoint == c.classSocket
    # NOT A REFUSAL OF THIS PROCESS'S CREDENTIALS: under the private policy
    # the client's own trust check refuses a socket of mode 0000 before any
    # connect is made, so the kernel was never asked. `access(2)` on the
    # path says EACCES all the same, which is why the engine must not ask
    # it. The kernel's own denial, which is by credentials, is in
    # `t_a_class_refusal_is_judged_by_the_connect_that_failed`.
    var errnoOfAccess = 0'i32
    if access(c.classSocket.cstring, W_OK) != 0:
      errnoOfAccess = errno
    check errnoOfAccess == EACCES
    check "refusing mode 0000" in probe.detail
    check not runQuotaRefusedByCredentials(probe)
    let decision = runQuotaUnleasedFallback(probe, strict = false)
    checkpoint "decision: " & $decision
    check not decision.run
    check c.classSocket in decision.message

  test "a_refused_class_socket_stops_the_inline_build":
    let c = startRefusingClassDaemon("repro-class-refused-inline-")
    defer: c.finish()
    check engineBuild(c.root, inline = true).stopped(c.classSocket)

  test "a_refused_class_socket_stops_the_helper_build":
    let c = startRefusingClassDaemon("repro-class-refused-helper-")
    defer: c.finish()
    check engineBuild(c.root, inline = false).stopped(c.classSocket)

  test "repro_build_exits_1_on_a_refused_class_socket":
    let c = startRefusingClassDaemon("repro-class-refused-cli-")
    defer: c.finish()
    let run = c.reproBuild("refused")
    check run.code == 1
    check c.classSocket in run.output
    check ("class " & ClassName & " refused") in run.output
    check "running the command without a lease" notin run.output
    check not run.ran

  test "an_undeclared_class_stops_the_helper_build_at_its_probe":
    # No socket for `gpu`: the client goes to the shared socket, whose
    # daemon accepts the Hello and refuses only the session's registration
    # for a class the host does not declare. The helper path's probe must
    # see that refusal once, before any action launches; a probe that
    # stopped at the Hello answered "reachable", and each helper then failed
    # its own action.
    let c = startRefusingClassDaemon("repro-class-undeclared-",
      claim = "gpu", refuseClassSocket = false)
    defer: c.finish()
    let probe = probeRunQuotaEndpoint()
    checkpoint "probe: " & $probe
    check $probe.kind == "refClassRefused"
    check not runQuotaUnleasedFallback(probe, strict = false).run
    let build = engineBuild(c.root, inline = false)
    check build.errorName.len > 0
    check "class gpu refused" in build.message
    check "not running the command" in build.message
    check build.outputs == 0
    check build.failedActions.len == 0

  test "a_failure_after_the_connect_is_a_class_refusal_once_a_class_is_named":
    # The session open classifies every failure of the connect and the
    # registration; a failure after it (the engine's own steps before the
    # first lease) reaches the fallback unclassified. With a class named it
    # is a class refusal all the same, and a refusal of this process's
    # credentials keeps saying so. This is the engine's classification
    # itself (`runQuotaFailureUnderClass`): no such failure can be made to
    # happen on demand against a real daemon.
    putEnv("RUNQUOTA_CLASS", ClassName)
    defer: delEnv("RUNQUOTA_CLASS")
    when compiles(runQuotaFailureUnderClass(RunQuotaEndpointFailure())):
      let after = runQuotaFailureUnderClass(RunQuotaEndpointFailure(
        kind: refOther, errorName: "error", detail: "a step failed"))
      check $after.kind == "refClassRefused"
      check not after.byCredentials
      check not runQuotaUnleasedFallback(after, strict = false).run
      let refused = runQuotaFailureUnderClass(RunQuotaEndpointFailure(
        kind: refRefused, endpoint: "/run/runquota/runquotad.sock",
        errorName: "EACCES", detail: "Permission denied"))
      check $refused.kind == "refClassRefused"
      check refused.byCredentials
      check runQuotaRefusedByCredentials(refused)
    else:
      checkpoint "this engine does not classify a failure after the " &
        "connect under the class"
      fail()

  test "the_hint_follows_the_cause_of_the_refusal":
    # Each refusal is told what its own cause calls for, read from the
    # connect that failed: a daemon that is running is never "start it",
    # and a daemon that is not there is never "ask the operator". One hint
    # for every class refusal, as the engine gave before, fails every line.
    #
    # The client's own trust check refused the class socket (mode 0000):
    # nothing to start, ask the operator.
    block:
      let c = startRefusingClassDaemon("repro-class-hint-untrusted-")
      defer: c.finish()
      let probe = probeRunQuotaEndpoint()
      let hint = runQuotaFailureHint(probe)
      checkpoint "probe: " & $probe & "\nhint: " & hint
      check "This client refused " & c.classSocket & " before connecting" in
        hint
      check "runquota daemon start" notin hint
    # A class the host does not declare: no socket for it, and the daemon
    # on the shared socket refuses the registration. It is serving, so the
    # hint is the host file's operator, not starting a daemon.
    block:
      let c = startRefusingClassDaemon("repro-class-hint-undeclared-",
        claim = "gpu", refuseClassSocket = false)
      defer: c.finish()
      let probe = probeRunQuotaEndpoint()
      let hint = runQuotaFailureHint(probe)
      checkpoint "probe: " & $probe & "\nhint: " & hint
      check $probe.kind == "refClassRefused"
      check "answered and refused this client" in hint
      check "runquota daemon start" notin hint
    # A daemon that crashed, its sockets left behind with nobody listening
    # (`ECONNREFUSED`): the hint is starting the daemon, and nothing about
    # the operator.
    block:
      let c = startRefusingClassDaemon("repro-class-hint-gone-",
        refuseClassSocket = false)
      defer: c.finish()
      c.daemon.crash()
      doAssert present(c.classSocket), "the crashed daemon's class socket"
      let probe = probeRunQuotaEndpoint()
      let hint = runQuotaFailureHint(probe)
      checkpoint "probe: " & $probe & "\nhint: " & hint
      check $probe.kind == "refClassRefused"
      check probe.endpoint == c.classSocket
      check "No daemon answered at " & c.classSocket in hint
      check "runquota daemon start" in hint
      check "ask its operator" notin hint

  test "a_path_too_long_under_a_class_says_to_shorten_it":
    # No daemon: none can listen at a path that does not fit `sun_path`,
    # which is what the hint must not hide by suggesting to start one.
    let savedSocket = getEnv("RUNQUOTA_SOCKET")
    let savedScope = getEnv("RUNQUOTA_ENDPOINT_SCOPE")
    defer:
      putEnv("RUNQUOTA_SOCKET", savedSocket)
      putEnv("RUNQUOTA_ENDPOINT_SCOPE", savedScope)
      delEnv("RUNQUOTA_CLASS")
    let tooLong = getTempDir() / repeat('d', 200) / "runquotad.sock"
    putEnv("RUNQUOTA_SOCKET", tooLong)
    putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
    putEnv("RUNQUOTA_CLASS", ClassName)
    let probe = probeRunQuotaEndpoint()
    let hint = runQuotaFailureHint(probe)
    checkpoint "probe: " & $probe & "\nhint: " & hint
    check $probe.kind == "refClassRefused"
    check $probe.classCause == "crcPathTooLong"
    check not probe.byCredentials
    check not runQuotaUnleasedFallback(probe, strict = false).run
    check "shorten the endpoint's directory" in hint
    check "runquota daemon start" notin hint
    # The same path with no class: not a class refusal, and named.
    delEnv("RUNQUOTA_CLASS")
    let bare = probeRunQuotaEndpoint()
    checkpoint "probe without a class: " & $bare
    check $bare.kind != "refClassRefused"
    check bare.kind != refNone
    check bare.errorName == "ENAMETOOLONG"

  test "with_no_class_the_same_daemon_builds":
    let c = startRefusingClassDaemon("repro-class-refused-control-")
    defer: c.finish()
    delEnv("RUNQUOTA_CLASS")
    check probeRunQuotaEndpoint().kind == refNone
    check engineBuild(c.root, inline = true).built
    check engineBuild(c.root, inline = false).built
    let run = c.reproBuild("control")
    check run.code == 0
    check "without a lease" notin run.output
    check run.ran
