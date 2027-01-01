## The user daemon lists the runnables of a project the user allowed, and of
## no other, and starts no hot-reload session at all, nor a watch with a
## hot-reload option
## (Shell-Direnv-Hook.md §"Directory Trust Gate").
##
## A real `runUserDaemonForeground` process on a socket, a state directory and
## a home of its own; never the user's daemon. The lister is a stand-in that
## writes a marker file into every project it evaluates, where a real one
## compiles and runs the recipe; the real one is under test in
## `tests/integration/t_daemon_lists_only_allowed_recipes.nim`.
##
## Every case asks on the three ways there are: HTTP with the control token,
## HTTP with the read token, and the plain request on the local socket. The
## daemon is started with `REPRO_DEV_ENV_AUTO_ALLOW=1`, which allows every
## project to the shell hook and none to the daemon; two cases are about that
## alone, and first show that the daemon has the variable.

when not defined(posix):
  import std/unittest, repro_test_support/reasoned_skip
  suite "the user daemon lists only allowed projects":
    test "the live cases need a Unix socket":
      skip("this platform has no Unix socket; the live cases need one")
else:
  import std/[json, net, os, osproc, strtabs, strutils, times, unittest]

  import repro_core/ambient_execution
  import repro_daemon_core
  import repro_dev_env_engine/directory_trust

  const
    Marker = "evaluated"
    NoHotReload = "repro-daemon does not start hot-reload sessions"
    AutoAllow = "REPRO_DEV_ENV_AUTO_ALLOW"

  proc evaluate(dir: string) =
    writeFile(dir / Marker, "")

  proc serveTestDaemon(endpoint, stateDir, otherConfig: string): int =
    setUserDaemonBuildExecutor(proc(request: UserDaemonBuildRequest;
        emit: UserDaemonBuildEmit;
        cancelCheck: UserDaemonBuildCancelCheck): int =
      for item in request.environment:
        let split = item.find('=')
        putEnv(item[0 ..< split], item[split + 1 .. ^1])
      emit(bekFinished, "built", true, 0, "info", "")
      0)

    setUserDaemonHcrWatchExecutor(proc(request: DaemonHcrWatchStartRequest;
        sessionId: string; emit: UserDaemonWatchEmit;
        cancelCheck: UserDaemonWatchCancelCheck;
        ready: UserDaemonHcrWatchReady): int =
      evaluate(request.projectRoot)
      ready(true, @[])
      0)

    setUserDaemonWatchExecutor(proc(request: UserDaemonWatchRequest;
        emit: UserDaemonWatchEmit;
        cancelCheck: UserDaemonWatchCancelCheck;
        admitted: UserDaemonWatchAdmitted): int =
      evaluate(request.projectRoot)
      admitted()
      0)

    # Files beside the recipe say what happens while it is evaluated:
    #   needs          a sibling whose recipe the list needs too
    #   hides-refusal  the lister carries on when that sibling is refused
    #   edits          the recipe is edited meanwhile
    #   fails          part of the project cannot be read
    #   environment    the daemon's own environment changes
    #   variable       the list names the daemon's REPRO_DEV_ENV_AUTO_ALLOW
    setUserDaemonRunnablesResolver(proc(projectRoot: string;
        requireAllowed: UserDaemonRequireAllowed): DaemonRunnablesDocument =
      evaluate(projectRoot)
      result.runnables.add(DaemonRunnableEntry(
        name: readFile(projectRoot / "repro.nim").strip(), kind: "build"))
      if fileExists(projectRoot / "needs"):
        let sibling = projectRoot.parentDir /
          readFile(projectRoot / "needs").strip()
        try:
          requireAllowed(sibling)
          evaluate(sibling)
        except CatchableError:
          if not fileExists(projectRoot / "hides-refusal"):
            raise
      if fileExists(projectRoot / "edits"):
        writeFile(projectRoot / "repro.nim", "edited\n")
      if fileExists(projectRoot / "fails"):
        result.incomplete = true
      if fileExists(projectRoot / "environment"):
        putEnv("XDG_CONFIG_HOME", otherConfig)
        putEnv("HOME", otherConfig.parentDir)
      if fileExists(projectRoot / "variable"):
        result.runnables.add(DaemonRunnableEntry(kind: "build",
          name: "variable=" & getEnv(AutoAllow))))

    var cfg = defaultUserDaemonConfig(foreground = true)
    cfg.endpoint = endpoint
    cfg.stateDir = stateDir
    cfg.logPath = stateDir / "logs" / "repro-daemon.log"
    runUserDaemonForeground(cfg)

  if paramCount() == 4 and paramStr(1) == "--serve-test-daemon":
    quit(serveTestDaemon(paramStr(2), paramStr(3), paramStr(4)))

  type
    Way = enum
      wayControl = "control token"
      wayRead = "read token"
      wayPlain = "local socket"

    Answer = object
      status: int       ## HTTP status; 200 or 0 (refused) on the local socket
      reason: string
      names: seq[string]

    Fixture = object
      root: string
      endpoint: string
      config: string
      otherConfig: string
      controlToken: string
      readToken: string
      runningHash: string
      daemon: Process

  proc names(body: string): seq[string] =
    for item in parseJson(body)["runnables"]:
      result.add(item["name"].getStr())

  proc http(endpoint, target, token: string; httpMethod = "GET";
            content = ""; contentType = "application/json"):
      tuple[status: int; body: string] =
    var sock = newSocket(AF_UNIX, SOCK_STREAM, IPPROTO_NONE)
    defer: sock.close()
    sock.connectUnix(endpoint)
    sock.send(httpMethod & " " & target & " HTTP/1.1\r\nHost: localhost\r\n" &
      "Authorization: Bearer " & token & "\r\n" &
      "Content-Type: " & contentType & "\r\n" &
      "Content-Length: " & $content.len & "\r\n" &
      "Connection: close\r\n\r\n" & content)
    result.status = parseInt(sock.recvLine(timeout = 10_000).splitWhitespace()[1])
    var length = 0
    while true:
      let line = sock.recvLine(timeout = 10_000)
      if line.len == 0 or line == "\r\n":
        break
      if line.toLowerAscii().startsWith("content-length:"):
        length = parseInt(line.split(':')[1].strip())
    result.body = sock.recv(length, timeout = 10_000)

  proc urlEncodeQuery(s: string): string =
    for ch in s:
      if ch in {'a'..'z', 'A'..'Z', '0'..'9', '-', '_', '.', '~'}:
        result.add(ch)
      else:
        result.add("%" & toHex(ord(ch), 2))

  proc ask(f: Fixture; way: Way; project: string): Answer =
    case way
    of wayControl, wayRead:
      # The variables a request could name open nothing.
      let resp = http(f.endpoint, "/v1/projects/runnables?projectRoot=" &
        urlEncodeQuery(project) & "&REPRO_DEV_ENV_AUTO_ALLOW=1" &
        "&XDG_CONFIG_HOME=" & urlEncodeQuery(f.otherConfig),
        if way == wayControl: f.controlToken else: f.readToken)
      result.status = resp.status
      if resp.status == 200: result.names = names(resp.body)
      else: result.reason = parseJson(resp.body)["error"].getStr()
    of wayPlain:
      let resp = requestUserDaemonRunnables(project, endpoint = f.endpoint)
      if resp.ok:
        result.status = 200
        result.names = names(resp.runnablesJson)
      else: result.reason = resp.reason

  proc startHotReloadHttp(f: Fixture; token, contentType, content: string):
      Answer =
    let resp = http(f.endpoint, "/v1/sessions/hcr-watch", token, "POST",
      content, contentType)
    result.status = resp.status
    if resp.status != 201:
      result.reason = parseJson(resp.body)["error"].getStr()

  proc startHotReloadPlain(f: Fixture; body: seq[byte]): Answer =
    ## The frame itself, so that a body no client would write can be sent.
    let socket = connectUserDaemon(f.endpoint,
      commandMode = "hcr-watch-start",
      requiredFeatures = ["hcr-watch-routing"])
    defer: socket.closeIpcConn()
    socket.writeFrame(udkHcrWatchStartRequest, body)
    let frame = socket.readFrame()
    if frame.kind != udkHcrWatchStartAck:
      return Answer(status: -1, reason: $frame.kind)
    let resp = parseHcrWatchStartResponseBody(frame.body)
    Answer(status: if resp.ok: 201 else: 0, reason: resp.reason)

  proc startWatch(f: Fixture; project: string; rawArgs: seq[string]): Answer =
    ## ``status`` is 200 when the watch ran.
    try:
      let resp = requestUserDaemonWatchStart(UserDaemonWatchRequest(
          target: "x", workingDir: project, projectRoot: project,
          publicCliPath: getAppFilename(), engineDigest: f.runningHash,
          rawArgs: rawArgs, attached: true), endpoint = f.endpoint)
      Answer(status: if resp.supported and resp.exitCode == 0: 200 else: -1,
        reason: resp.message)
    except UserDaemonClientError as err:
      Answer(status: 0, reason: err.msg)

  proc project(f: Fixture; name: string; recipe = "first";
               settings: openArray[(string, string)] = []): string =
    result = f.root / "projects" / name
    createDir(result)
    writeFile(result / "repro.nim", recipe & "\n")
    for (file, content) in settings:
      writeFile(result / file, content)

  proc allow(config, project: string) =
    ## What `repro allow` does in a shell with this configuration directory.
    let before = getEnv("XDG_CONFIG_HOME")
    putEnv("XDG_CONFIG_HOME", config)
    defer: putEnv("XDG_CONFIG_HOME", before)
    writeAllowRecord(project)

  proc allow(f: Fixture; project: string) =
    allow(f.config, project)

  proc deny(f: Fixture; project: string) =
    ## What `repro deny` does in a shell with the daemon's configuration.
    let before = getEnv("XDG_CONFIG_HOME")
    putEnv("XDG_CONFIG_HOME", f.config)
    defer: putEnv("XDG_CONFIG_HOME", before)
    let record = allowRecordPath(project)
    doAssert fileExists(record)
    removeFile(record)

  proc variableAllows(f: Fixture; project: string): bool =
    ## Whether REPRO_DEV_ENV_AUTO_ALLOW=1 opens the gate of an unasked
    ## command, such as the shell hook, for ``project``, and nothing else does.
    let before = getEnv("XDG_CONFIG_HOME")
    putEnv("XDG_CONFIG_HOME", f.config)
    defer: putEnv("XDG_CONFIG_HOME", before)
    delEnv(AutoAllow)
    let without = implicitActivationAllowed(project)
    putEnv(AutoAllow, "1")
    defer: delEnv(AutoAllow)
    implicitActivationAllowed(project) and not without

  proc evaluated(project: string): bool =
    ## Whether the project was evaluated since the last question.
    result = fileExists(project / Marker)
    removeFile(project / Marker)

  proc refused(answer: Answer; way: Way; project: string): bool =
    ## Refused for want of permission, naming the directory and the command.
    checkpoint($way & ": " & $answer)
    answer.status == (if way == wayPlain: 0 else: 403) and
      project in answer.reason and "repro allow" in answer.reason

  proc start(): Fixture =
    let base = getTempDir() / ("rblist-" & $getCurrentProcessId())
    result.root =
      if ipcEndpointFits(base / "d.sock"): base
      else: "/tmp" / ("rblist-" & $getCurrentProcessId())
    removeDir(result.root)
    createDir(result.root)
    result.root = canonicalizeProjectRoot(result.root)
    result.endpoint = result.root / "d.sock"
    result.config = result.root / "home" / ".config"
    result.otherConfig = result.root / "other" / ".config"
    createDir(result.config)
    createDir(result.otherConfig)
    var env = newStringTable(modeCaseSensitive)
    for key, value in envPairs(): env[key] = value
    env["HOME"] = result.root / "home"
    env["XDG_CONFIG_HOME"] = result.config
    env[AutoAllow] = "1"
    result.daemon = uncontrolledStartProcess(getAppFilename(),
      args = ["--serve-test-daemon", result.endpoint, result.root / "state",
        result.otherConfig], env = env, options = {poParentStreams})
    let deadline = epochTime() + 60.0
    while true:
      try:
        let status = queryUserDaemonStatus(result.endpoint)
        if status.running:
          result.controlToken = readFile(status.httpTokenPath).strip()
          result.readToken = readFile(status.httpReadTokenPath).strip()
          result.runningHash = status.runningHash
          return
      except CatchableError: discard
      doAssert epochTime() < deadline, "the test daemon did not start"
      sleep(50)

  proc stop(f: Fixture) =
    try: requestUserDaemonShutdown(f.endpoint)
    except CatchableError: f.daemon.terminate()
    discard f.daemon.waitForExit()
    f.daemon.close()
    removeDir(f.root)

  template withDaemon(f, body: untyped) =
    let f = start()
    try: body
    finally: stop(f)

  suite "the user daemon lists only allowed projects":

    test "a project nobody allowed is refused on every way and not evaluated":
      withDaemon(f):
        let p = f.project("unknown")
        for way in Way:
          check f.ask(way, p).refused(way, p)
          check not evaluated(p)

    test "REPRO_DEV_ENV_AUTO_ALLOW in the daemon's environment opens nothing":
      withDaemon(f):
        # The daemon does have the variable, and it does open the other gate.
        let witness = f.project("witness", settings = {"variable": ""})
        f.allow(witness)
        check "variable=1" in f.ask(wayControl, witness).names
        let p = f.project("unknown")
        check f.variableAllows(p)
        for way in Way:
          check f.ask(way, p).refused(way, p)
          check not evaluated(p)

    test "repro deny wins over REPRO_DEV_ENV_AUTO_ALLOW and a stored list":
      withDaemon(f):
        let p = f.project("denied", settings = {"variable": ""})
        f.allow(p)
        check f.ask(wayControl, p).names == @["first", "variable=1"]
        check f.ask(wayRead, p).names == @["first", "variable=1"]
        check evaluated(p)
        f.deny(p)
        check f.variableAllows(p)
        for way in Way:
          check f.ask(way, p).refused(way, p)
          check not evaluated(p)
        # The refusals come from the missing record: with it the list is back.
        f.allow(p)
        check f.ask(wayPlain, p).names == @["first", "variable=1"]

    test "an allowed project is listed":
      withDaemon(f):
        let p = f.project("allowed")
        f.allow(p)
        for way in [wayControl, wayPlain]:
          check f.ask(way, p).names == @["first"]
          check evaluated(p)

    test "an allowed project whose recipe changed is refused on every way":
      withDaemon(f):
        let p = f.project("changed")
        f.allow(p)
        check f.ask(wayControl, p).names == @["first"]
        check evaluated(p)
        writeFile(p / "repro.nim", "second\n")
        for way in Way:
          check f.ask(way, p).refused(way, p)
          check not evaluated(p)

    test "a project that cannot be checked is refused":
      withDaemon(f):
        let p = f.project("unchecked")
        f.allow(p)
        # No regular file where the closure's lock slice is read.
        createDir(p / ".repro" / "dev-env.lock")
        for way in Way:
          check f.ask(way, p).refused(way, p)
          check not evaluated(p)

    test "allowing a project does not allow its sibling":
      withDaemon(f):
        let p = f.project("one")
        let sibling = f.project("two")
        f.allow(p)
        check f.ask(wayControl, p).names == @["first"]
        for way in Way:
          check f.ask(way, sibling).refused(way, sibling)
          check not evaluated(sibling)

    test "a list that needs a sibling's recipe needs the sibling allowed":
      withDaemon(f):
        let p = f.project("base", settings = {"needs": "extension"})
        let sibling = f.project("extension")
        f.allow(p)
        for way in [wayControl, wayPlain]:
          check f.ask(way, p).refused(way, sibling)
          check not evaluated(sibling)
        f.allow(sibling)
        check f.ask(wayControl, p).names == @["first"]
        check evaluated(sibling)
        check f.ask(wayRead, p).names == @["first"]
        writeFile(sibling / "repro.nim", "second\n")
        for way in Way:
          check f.ask(way, p).refused(way, sibling)
          check not evaluated(sibling)

    test "a refused sibling refuses the list even when the lister carries on":
      withDaemon(f):
        let p = f.project("base", settings = {"needs": "extension",
          "hides-refusal": ""})
        let sibling = f.project("extension")
        f.allow(p)
        for way in [wayControl, wayPlain]:
          check f.ask(way, p).refused(way, sibling)
        check f.ask(wayRead, p).status == 404

    test "the read token starts nothing":
      withDaemon(f):
        let p = f.project("allowed")
        f.allow(p)
        let answer = f.ask(wayRead, p)
        check answer.status == 404
        check p in answer.reason
        check "read-only token" in answer.reason
        check not evaluated(p)
        check f.ask(wayPlain, p).names == @["first"]
        check evaluated(p)
        check f.ask(wayRead, p).names == @["first"]
        check not evaluated(p)

    test "a stored list ends with the recipe it was made from":
      withDaemon(f):
        let p = f.project("allowed")
        f.allow(p)
        check f.ask(wayControl, p).names == @["first"]
        writeFile(p / "repro.nim", "second\n")
        f.allow(p)
        check f.ask(wayRead, p).status == 404
        check f.ask(wayControl, p).names == @["second"]
        check f.ask(wayRead, p).names == @["second"]

    test "a recipe edited while it is listed gives no list":
      withDaemon(f):
        let p = f.project("allowed", settings = {"edits": ""})
        f.allow(p)
        check f.ask(wayControl, p).refused(wayControl, p)
        writeFile(p / "repro.nim", "first\n")
        check f.ask(wayRead, p).status == 404

    test "a list with a part missing is not stored":
      withDaemon(f):
        let p = f.project("allowed", settings = {"fails": ""})
        f.allow(p)
        check f.ask(wayControl, p).names == @["first"]
        check f.ask(wayRead, p).status == 404

    test "a request's environment does not choose the allow records":
      withDaemon(f):
        let p = f.project("allowed", settings = {"environment": ""})
        let elsewhere = f.project("elsewhere")
        f.allow(p)
        allow(f.otherConfig, elsewhere)
        # A hosted build that carries the variables, then a listing during
        # which the daemon process's own variables change.
        check requestUserDaemonBuild(UserDaemonBuildRequest(
            runId: "environment", target: "x", workingDir: elsewhere,
            projectRoot: elsewhere, publicCliPath: getAppFilename(),
            engineDigest: f.runningHash, attached: true,
            environment: @["REPRO_DEV_ENV_AUTO_ALLOW=1",
              "XDG_CONFIG_HOME=" & f.otherConfig,
              "HOME=" & f.otherConfig.parentDir]),
          endpoint = f.endpoint).exitCode == 0
        check f.ask(wayControl, p).names == @["first"]
        for way in Way:
          check f.ask(way, elsewhere).refused(way, elsewhere)
          check not evaluated(elsewhere)
        # ... and the user's own records are still the ones that count.
        check f.ask(wayControl, p).names == @["first"]

    test "no hot-reload session starts over HTTP":
      withDaemon(f):
        let unknown = f.project("unknown")
        let allowed = f.project("allowed")
        f.allow(allowed)
        for p in [unknown, allowed, "relative"]:
          let answer = f.startHotReloadHttp(f.controlToken, "application/json",
            $(%*{"projectRoot": p, "target": "x",
              "hcrSocketPath": f.root / "target.sock"}))
          checkpoint(p & ": " & $answer)
          check answer == Answer(status: 403, reason: NoHotReload)
        # The answer does not depend on what the request holds.
        for (contentType, content) in [("application/json", "{"),
            ("application/json", ""), ("text/plain", "{}")]:
          let answer = f.startHotReloadHttp(f.controlToken, contentType, content)
          checkpoint(contentType & " " & content & ": " & $answer)
          check answer == Answer(status: 403, reason: NoHotReload)
        # The read token is turned away before that, as on every such route.
        check f.startHotReloadHttp(f.readToken, "application/json", "{}") ==
          Answer(status: 403, reason: "read-only token")
        for p in [unknown, allowed]:
          check not evaluated(p)
        check requestUserDaemonSessions(endpoint = f.endpoint).len == 0

    test "no hot-reload session starts over the local socket":
      withDaemon(f):
        let unknown = f.project("unknown")
        let allowed = f.project("allowed")
        f.allow(allowed)
        for p in [unknown, allowed, "relative"]:
          let request = DaemonHcrWatchStartRequest(projectRoot: p, target: "x",
            hcrSocketPath: f.root / "target.sock")
          let answer = f.startHotReloadPlain(hcrWatchStartRequestBody(request))
          checkpoint(p & ": " & $answer)
          check answer == Answer(status: 0, reason: NoHotReload)
          # The client library reports the same.
          let resp = requestUserDaemonHcrWatchStart(request,
            endpoint = f.endpoint)
          check resp == DaemonHcrWatchStartResponse(ok: false,
            reason: NoHotReload)
        # The answer does not depend on what the request holds.
        for content in [newSeq[byte](), @[255'u8]]:
          let answer = f.startHotReloadPlain(content)
          checkpoint($content & ": " & $answer)
          check answer == Answer(status: 0, reason: NoHotReload)
        for p in [unknown, allowed]:
          check not evaluated(p)
        check requestUserDaemonSessions(endpoint = f.endpoint).len == 0

    test "no watch with a hot-reload option starts on the local socket":
      withDaemon(f):
        let unknown = f.project("unknown")
        let allowed = f.project("allowed")
        f.allow(allowed)
        for rawArgs in [
            @["x", "--hcr-target=x:sock:out"],
            @["--hcr-mode", "direct", "x"],
            @["--debounce-ms=10", "x", "--hcr-debug:none", "--max-cycles=1"],
            @["x", "--hcr"],
            @["x", "--HCR_-Agent-Socket=sock"],
            @["x", " --\"hcr-artifacts\"=out"]]:
          for p in [unknown, allowed]:
            let answer = f.startWatch(p, rawArgs)
            checkpoint(p & " " & $rawArgs & ": " & $answer)
            check answer == Answer(status: 0, reason: NoHotReload)
            check not evaluated(p)
        # Neither a session record nor anything else is left behind.
        check requestUserDaemonSessions(endpoint = f.endpoint).len == 0
        # A watch without such an option is as it was.
        for p in [unknown, allowed]:
          check f.startWatch(p, @["x", "--max-cycles=1"]).status == 200
          check evaluated(p)
        check requestUserDaemonSessions(endpoint = f.endpoint).len > 0
