## The user daemon compiles and runs a recipe for a runnables list only when
## the user allowed the project (Shell-Direnv-Hook.md §"Directory Trust
## Gate").
##
## NO STAND-INS. The built engine serves as the daemon, on a socket, a state
## directory and a home of its own, and `repro allow` writes the records. Each
## recipe leaves one marker when it is compiled and one when it runs, so "was
## not evaluated" is read from the file system.
##
## `libs/repro_daemon_core/tests/t_daemon_lists_only_allowed_projects.nim` has
## the same rules, and the ones about stored lists, without the engine.

import repro_test_support/binary_cache_route
import std/[json, net, os, osproc, strtabs, strutils, times, unittest]

import repro_core/cli_images
import repro_daemon_core
import repro_test_support

const RepoRoot = currentSourcePath().parentDir().parentDir().parentDir()

proc engine(): string =
  RepoRoot / "build" / "bin" / reprobuildEngineExeName()

proc markerLines(dir: string): string =
  ## Compile time and run time each leave their own file. The engine compiles
  ## a recipe with the folders of the two compilers as its whole PATH, and
  ## `staticExec` hides that a command isn't found, so the shell itself leaves
  ## the first file: a `touch` there would never do it, and "not compiled"
  ## would hold whatever happens.
  "import std/os\n" &
    "static: discard staticExec(\": >'" & dir & "/compiled'\")\n" &
    "writeFile(\"" & dir & "/ran\", \"\")\n"

proc baseRecipe(dir: string; target = "base-target"): string =
  "import repro_project_dsl\n" & markerLines(dir) & """

package listedProject:
  build:
    discard aggregate("$1", actions = @[])
""" % target

proc extensionRecipe(dir: string): string =
  "import repro_project_dsl\n" & markerLines(dir) & """

projectExtension listedExtension, listedProject:
  build:
    discard aggregate("extension-target", actions = @[])
"""

type
  Way = enum
    wayControl = "control token"
    wayRead = "read token"
    wayPlain = "local socket"

  Answer = object
    status: int
    reason: string
    names: seq[string]

  Fixture = object
    root, endpoint: string
    env: StringTableRef
    daemon: Process
    controlToken, readToken: string

const Nothing: seq[string] = @[]

proc evaluated(dir: string): seq[string] =
  ## The markers left since the last question.
  for marker in ["compiled", "ran"]:
    if fileExists(dir / marker):
      result.add(marker)
      removeFile(dir / marker)

proc names(body: string): seq[string] =
  for item in parseJson(body)["runnables"]:
    result.add(item["name"].getStr())

when defined(posix):
  proc ask(f: Fixture; way: Way; project: string): Answer =
    if way == wayPlain:
      let resp = requestUserDaemonRunnables(project, endpoint = f.endpoint)
      if resp.ok:
        return Answer(status: 200, names: names(resp.runnablesJson))
      return Answer(reason: resp.reason)
    const WaitMs = 600_000 # a listing compiles a recipe
    var sock = newSocket(AF_UNIX, SOCK_STREAM, IPPROTO_NONE)
    defer: sock.close()
    sock.connectUnix(f.endpoint)
    sock.send("GET /v1/projects/runnables?projectRoot=" & project &
      " HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer " &
      (if way == wayControl: f.controlToken else: f.readToken) &
      "\r\nConnection: close\r\n\r\n")
    result.status = parseInt(sock.recvLine(timeout = WaitMs).splitWhitespace()[1])
    var length = 0
    while true:
      let line = sock.recvLine(timeout = WaitMs)
      if line.len == 0 or line == "\r\n": break
      if line.toLowerAscii().startsWith("content-length:"):
        length = parseInt(line.split(':')[1].strip())
    let body = sock.recv(length, timeout = WaitMs)
    if result.status == 200: result.names = names(body)
    else: result.reason = parseJson(body)["error"].getStr()

  proc refused(answer: Answer; way: Way; project: string): bool =
    checkpoint($way & ": " & $answer)
    answer.status == (if way == wayPlain: 0 else: 403) and
      project in answer.reason and "repro allow" in answer.reason

  proc record(f: Fixture; verb, project: string) =
    ## `repro allow` or `repro deny`, in the daemon's own environment.
    let process = startProcess(engine(), args = [verb, project],
      env = f.env, options = {poParentStreams})
    defer: process.close()
    doAssert process.waitForExit() == 0

  proc allow(f: Fixture; project: string) =
    f.record("allow", project)

  proc start(): Fixture =
    let name = "rblist-e2e-" & $getCurrentProcessId()
    result.root = canonicalizeProjectRoot(getTempDir()) / name
    if not ipcEndpointFits(result.root / "d.sock"):
      result.root = canonicalizeProjectRoot("/tmp") / name
    removeDir(result.root)
    createDir(result.root / "home" / ".config")
    result.endpoint = result.root / "d.sock"
    result.env = newStringTable(modeCaseSensitive)
    for key, value in envPairs(): result.env[key] = value
    result.env["HOME"] = result.root / "home"
    result.env["XDG_CONFIG_HOME"] = result.root / "home" / ".config"
    result.env["XDG_CACHE_HOME"] = result.root / "home" / ".cache"
    result.env["XDG_STATE_HOME"] = result.root / "home" / ".state"
    result.env["REPROBUILD_STORE_ROOT"] = result.root / "store"
    result.env["REPROBUILD_NO_RUNQUOTA"] = "1"
    # The variable that opens the shell hook's gate does not open this one.
    result.env["REPRO_DEV_ENV_AUTO_ALLOW"] = "1"
    result.daemon = startProcess(engine(), args = ["daemon", "serve",
      "--foreground", "--endpoint", result.endpoint, "--state-dir",
      result.root / "state", "--log", result.root / "daemon.log"],
      env = result.env, options = {poParentStreams})
    let deadline = epochTime() + 120.0
    while true:
      try:
        let status = queryUserDaemonStatus(result.endpoint)
        if status.running:
          result.controlToken = readFile(status.httpTokenPath).strip()
          result.readToken = readFile(status.httpReadTokenPath).strip()
          return
      except CatchableError: discard
      doAssert epochTime() < deadline, "the test daemon did not start"
      sleep(100)

  proc stop(f: Fixture) =
    try: requestUserDaemonShutdown(f.endpoint)
    except CatchableError: f.daemon.terminate()
    discard f.daemon.waitForExit()
    f.daemon.close()
    removeDirEventually(f.root)

  suite "the user daemon evaluates only allowed recipes":
    test "integration_runnables_are_listed_for_allowed_recipes_only":
      require fileExists(engine())
      let f = start()
      defer: stop(f)
      let project = f.root / "ws" / "listed"
      let extension = f.root / "ws" / "listed-extension"
      createDir(project)
      writeFile(project / "repro.nim", baseRecipe(project))

      # Nobody allowed it.
      for way in Way:
        check f.ask(way, project).refused(way, project)
        check evaluated(project) == Nothing

      # Allowed: the read token starts nothing, the others list.
      f.allow(project)
      check f.ask(wayRead, project).status == 404
      check evaluated(project) == Nothing

      # A hot-reload session starts for no project, allowed or not.
      let session = requestUserDaemonHcrWatchStart(DaemonHcrWatchStartRequest(
        projectRoot: project, target: "base-target",
        hcrSocketPath: f.root / "target.sock"), endpoint = f.endpoint)
      check not session.ok
      check session.reason == "repro-daemon does not start hot-reload sessions"
      check evaluated(project) == Nothing

      let listed = f.ask(wayControl, project)
      checkpoint(listed.reason)
      check "base-target" in listed.names
      # The markers do appear when a recipe is evaluated.
      check evaluated(project) == @["compiled", "ran"]
      check "base-target" in f.ask(wayPlain, project).names
      discard evaluated(project)
      check f.ask(wayRead, project).names == listed.names
      check evaluated(project) == Nothing

      # An extension beside it that nobody allowed is not evaluated, and
      # neither is it when it is asked for itself.
      createDir(extension)
      writeFile(extension / "repro.nim", extensionRecipe(extension))
      for way in [wayControl, wayPlain]:
        check f.ask(way, project).refused(way, extension)
        check evaluated(extension) == Nothing
      for way in Way:
        check f.ask(way, extension).refused(way, extension)
        check evaluated(extension) == Nothing
      f.allow(extension)
      check "extension-target" in f.ask(wayControl, project).names
      check evaluated(extension) == @["compiled", "ran"]
      discard evaluated(project)

      # Changed since it was allowed.
      writeFile(project / "repro.nim", baseRecipe(project, "changed-target"))
      for way in Way:
        check f.ask(way, project).refused(way, project)
        check evaluated(project) == Nothing
      f.allow(project)
      check f.ask(wayRead, project).status == 404
      check "changed-target" in f.ask(wayControl, project).names
      check evaluated(project) == @["compiled", "ran"]

      # `repro deny` ends it, stored list included, although the daemon and
      # the command have REPRO_DEV_ENV_AUTO_ALLOW=1.
      check "changed-target" in f.ask(wayRead, project).names
      f.record("deny", project)
      for way in Way:
        check f.ask(way, project).refused(way, project)
        check evaluated(project) == Nothing
