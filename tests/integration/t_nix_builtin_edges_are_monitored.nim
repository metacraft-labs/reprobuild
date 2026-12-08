## M19 verification `t_nix_builtin_edges_are_monitored`
## (Edge-Derived-Identities.md §5.3, the amendment "the built-in Nix edges,
## monitored").
##
## Three Nix edges are built-ins: a mode-2 `nix-eval` of an expression file
## (no flake beside it), the `nix-eval` of a selector, and mode 1's
## `nix-flake-archive`. They ran unmonitored, so what Nix read was never
## evidence: the expression and the selector were never cached, and the
## archive was cached on its declared inputs alone. Each now names the one
## process its executor runs, the engine runs it under its own monitor, and
## what Nix read is the edge's key.
##
## What is pinned, each against the falsifier named in its case:
##
##   * MONITORED AND KEPT: a mode-2 expression importing a sibling file is
##     evaluated under the monitor, the sibling is in its evidence, and the
##     second build is a hit. Falsifier: before this change no record was
##     kept, so the second build evaluated again.
##   * BOUND BY WHAT IT READ: editing the sibling, which the edge does not
##     declare, makes the next build evaluate again.
##   * NO MONITOR, NO RECORD: run with no monitor wired, the expression edge
##     keeps no record: its declared inputs do not name what it reads.
##   * AN UNPINNED FETCH IS NEVER KEPT: an expression fetching a tarball by
##     URL alone reaches the network on every run, so no run is a hit. The
##     falsifier is the mutation that drops the edge's empty cache home:
##     Nix then serves the second fetch from its own cache with no
##     connection, and the run would be kept.
##   * AN INTERNET PEER COSTS THE EDGE, NOT THE SESSION (operator decision,
##     2026-12-07): the unpinned fetch's connection withholds the edge's own
##     record (level 1), and an unrelated edge run after it in the same
##     build is still a hit. Falsifier: graded level 2, the session's cache
##     is off and that edge misses.
##   * A PROXY THE EDGE'S OWN ENVIRONMENT NAMES IS AN INTERNET PEER
##     (operator decision, 2026-12-07, a follow-up): a fetch through a
##     proxy on 127.0.0.1 that the edge's own `env` names is level 1.
##     Falsifier: a check that reads no proxy, or only the engine's
##     environment, grades it level 2. A fetch from that same address with
##     no proxy in the edge's own environment, while ANOTHER edge's `env`
##     names it, stays level 2. Falsifier: a check that takes a proxy from
##     any action's environment grades it level 1. The parser takes an
##     exact address only (unit cases, which need no Nix).
##   * ONLY THE PROXY LIBCURL USES FOR A FETCHED URL (operator decision,
##     2026-12-08): the edge's Nix reports each URL it fetched, and a named
##     proxy counts only where libcurl would send one of them through it.
##     Three fetches Nix makes directly from a local server its own `env`
##     names as a proxy stay level 2, each level 1 before the change:
##     `HTTPS_PROXY` names it while `https_proxy` names another address and
##     the fetch is `http://`; `http_proxy` names it and the fetch is
##     `https://` (a TLS server with a certificate minted here); `no_proxy`
##     excludes the host. Falsifier: matching every named variable again
##     grades each level 1. Unit cases pin libcurl's choice, `no_proxy`, the
##     pairing rule and the log parsing.
##   * A PINNED FETCH IS KEPT once its path is in the store.
##   * THE ARCHIVE: its capture is its evidence, and its second run hits.
##   * ONLY ITS OWN PROCESS: an edge whose process argv is not the one its
##     text describes is refused by its executor.
##   * THE SELECTOR: monitored, and never cached (owner decision
##     2026-10-14). Its daemon socket is trusted by the realisation's rule
##     where the store's sandbox setting keeps a record of a realisation
##     (operator decision, 2026-12-07), so it costs the session nothing.
##
## MOCK POLICY -- NO MOCKS. The real engine, the real monitor driver and
## shim (`prepareMonitorTools`), the host's real Nix and daemon. The cases
## that fetch from the network skip, with the reason, where GitHub cannot be
## reached.

import std/[net, os, osproc, streams, strutils, tempfiles, unittest]

import repro_build_engine
import repro_cli_support
import repro_local_store/portable_fingerprint
import repro_core/nix_eval
import repro_core/nix_realise
import repro_core/nix_store_roots
import repro_test_support
import repro_test_support/reasoned_skip
import repro_tool_profiles
import repro_lock/identity

const
  RepoMarker = "repro.nim"
  StdlibNixRel = "libs/repro_dsl_stdlib/src/repro_dsl_stdlib/packages/nix"
  NoNixReason = "[host N/A] no nix on PATH; the edges run the host's Nix"
  LinuxOnlyReason = "[platform N/A] M19's gates are specified on Linux"
  UnpinnedUrl =
    "https://github.com/octocat/Hello-World/archive/refs/heads/master.tar.gz"
  PinnedNixpkgsUrl = "https://github.com/NixOS/nixpkgs/archive/" &
    "addf7cf5f383a3101ecfba091b98d0a1263dc9b8.tar.gz"
  PinnedNixpkgsSha256 = "1zv083l3n5n4s7x2hcqki29s5gyspn7f1y6xyl6avmd94sxv9kc4"
    ## The stdlib's own nixpkgs pin (`packages/nix/nixpkgs.nix`).

proc findRepoRoot(): string =
  var dir = parentDir(currentSourcePath())
  while dir.len > 1:
    if fileExists(dir / RepoMarker) and dirExists(dir / StdlibNixRel):
      return dir
    dir = parentDir(dir)
  raise newException(IOError,
    "cannot locate reprobuild repo root from " & currentSourcePath())

var cachedMonitorTools: MonitorTools
var cachedMonitorToolsReady = false

proc runWith(actions: seq[BuildAction]; cacheRoot: string;
             monitored = true): BuildRunResult =
  ## Run `actions` as `repro build` does: with the real monitor driver, or,
  ## with `monitored = false`, with none wired.
  var config = defaultBuildEngineConfig(cacheRoot)
  config.bypassRunQuota = true
  config.fallbackToRunQuotaBypass = true
  config.maxParallelism = 1'u32
  if monitored:
    if not cachedMonitorToolsReady:
      let repoRoot = findRepoRoot()
      cachedMonitorTools = prepareMonitorTools(repoRoot,
        repoRoot / "build" / "test-monitor-nix-builtins", "nix-builtins")
      putEnv("REPRO_MONITOR_SHIM_LIB", cachedMonitorTools.shim)
      cachedMonitorToolsReady = true
    config.monitorCliPath = cachedMonitorTools.monitorCliPath
    config.monitorCliArgs = cachedMonitorTools.monitorCliArgs
  registerNixEvaluationProvisioners()
  runBuild(graph(actions), config)

proc resultOf(run: BuildRunResult; id: string): ActionResult =
  for item in run.results:
    if item.id == id:
      return item
  raise newException(AssertionDefect, "missing result " & id)

proc explain(item: ActionResult) =
  checkpoint item.id & ": status=" & $item.status & " decision=" &
    $item.cacheDecision & " launched=" & $item.launched & " skip=" &
    item.cachePublishSkipReason & " stderr=" & item.stderr
  for line in item.evidence.diagnostics:
    checkpoint "  " & line

const ProxyVariables = ["http_proxy", "https_proxy", "all_proxy",
  "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "no_proxy", "NO_PROXY"]

proc clearProxies(): seq[(string, string)] =
  ## Remove the proxy variables from this process's environment, which the
  ## edges' Nix inherits, and return them for `restoreProxies`. The cases
  ## set the proxy they test in an edge's own `env`, and the others reach
  ## their peer directly: a proxy the engine's environment names is the
  ## edges' named proxy too, which would grade a local peer level 1.
  for name in ProxyVariables:
    if existsEnv(name):
      result.add((name, getEnv(name)))
      delEnv(name)

proc restoreProxies(saved: seq[(string, string)]) =
  for (name, value) in saved:
    putEnv(name, value)

proc githubReachable(): bool =
  ## Whether the network cases can run: Nix fetches the unpinned tarball.
  let nix = findExe("nix")
  if nix.len == 0:
    return false
  let (_, code) = execCmdEx(quoteShellCommand([nix,
    "--extra-experimental-features", "nix-command", "eval", "--raw",
    "--impure", "--expr", "builtins.toString (builtins.length " &
    "(builtins.attrNames (builtins.readDir (builtins.fetchTarball \"" &
    UnpinnedUrl & "\"))))"]))
  code == 0

type ServedFile = object
  ## What `serveFile` serves: one file's bytes, on a listening socket.
  server: Socket
  body: string
  requests: int
  answered: int
    ## How many requests asked for a URL ending in `/served.tar.gz`: the
    ## fetches, as opposed to the pokes that unblock the thread.
  answeredDirect: int
    ## Of those, how many were origin-form (`GET /…`): a client that came
    ## to this server directly, not through it as a proxy (`GET http://…`).

proc serveFile(served: ptr ServedFile) {.thread.} =
  ## A minimal HTTP/1.0 server on loopback, for `requests` requests: it
  ## answers every request with the one file, then closes the connection.
  ## It serves a proxy's request (`GET http://host/path`) the same way, so
  ## it stands in for a forward proxy too.
  for _ in 1 .. served.requests:
    var client: Socket
    try:
      served.server.accept(client)
      var line = ""
      var first = true
      while true:
        client.readLine(line, timeout = 10_000)
        if first:
          let words = line.split(' ')
          if words.len >= 2 and words[1].endsWith("/served.tar.gz"):
            atomicInc(served.answered)
            if words[1].startsWith("/"):
              atomicInc(served.answeredDirect)
        first = false
        if line.len == 0 or line == "\r\L" or line == "\c\L": break
      client.send("HTTP/1.0 200 OK\r\LContent-Type: application/gzip\r\L" &
        "Content-Length: " & $served.body.len & "\r\L\r\L" & served.body)
      client.close()
    except CatchableError:
      discard

proc stopServing(served: ptr ServedFile; port: Port;
                 thread: var Thread[ptr ServedFile]) =
  ## Unblock the server's remaining accepts, then wait for it.
  for _ in 1 .. served.requests:
    try:
      let poke = dial("127.0.0.1", port)
      poke.send("GET / HTTP/1.0\r\L\r\L")
      poke.close()
    except CatchableError:
      break
  joinThread(thread)

proc gradedLevels(item: ActionResult): tuple[edge, session: bool] =
  ## Whether `item`'s diagnostics name a level 1 loss of a built-in edge's
  ## internet peer, and whether they name a level 2 (unknown-scope) loss.
  for line in item.evidence.diagnostics:
    if "a level 1 loss" in line:
      result.edge = true
    if "unknown-scope loss" in line:
      result.session = true

proc derivationExpression(): string =
  ## A derivation that needs nothing fetched: its name comes from the
  ## sibling `helper.nix`, which the edge does not declare.
  "let h = import ./helper.nix; in derivation {\n" &
  "  name = \"repro-t-builtin-\" + h;\n" &
  "  system = builtins.currentSystem;\n" &
  "  builder = \"/bin/sh\";\n" &
  "  args = [ \"-c\" \"echo > $out\" ];\n}\n"

suite "the built-in Nix edges are monitored":
  var root, store: string
  setup:
    root = createTempDir("repro-t-nix-builtins-", "")
    store = root / "store"
  teardown:
    removeDir(root)

  template skipUnlessNix(body: untyped) =
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if findExe("nix").len == 0:
        skip(NoNixReason)
      else:
        body

  proc expressionEdges(name, text: string; helper = "one"): NixEvalEdges =
    let dir = root / name
    createDir(dir)
    writeFile(dir / "default.nix", text)
    writeFile(dir / "helper.nix", "\"" & helper & "\"\n")
    result = nixEvalEdges(dir / "default.nix", store)
    doAssert result.mode == nemReEvaluated

  test "a mode-2 expression is monitored, kept, and bound by what it read":
    skipUnlessNix:
      let edges = expressionEdges("expr", derivationExpression())
      let id = edges.actions[^1].id
      let cache = root / "cache"
      let first = runWith(edges.actions, cache).resultOf(id)
      explain(first)
      check first.status == asSucceeded
      check first.monitorDepfilePath.len > 0
      check first.cachePublishSkipReason == ""
      var sawHelper = false
      for read in first.evidence.monitorReads:
        if read.endsWith("helper.nix"):
          sawHelper = true
      check sawHelper
      let second = runWith(nixEvalEdges(root / "expr" / "default.nix",
        store).actions, cache).resultOf(id)
      explain(second)
      check second.status == asCacheHit
      # The sibling the edge does not declare.
      writeFile(root / "expr" / "helper.nix", "\"two\"\n")
      let third = runWith(nixEvalEdges(root / "expr" / "default.nix",
        store).actions, cache).resultOf(id)
      explain(third)
      check third.status == asSucceeded
      check third.launched
      check readFile(edges.drvPathFile).contains("repro-t-builtin-two")

  test "a variable Nix reads, and a NIX_PATH entry's target, are its key":
    skipUnlessNix:
      # `builtins.getEnv` and `<name>` resolve through the environment the
      # edge's process runs with; a changed value, or a NIX_PATH entry whose
      # link now names another directory, must not be served the old drvPath.
      createDir(root / "nixpath" / "a")
      createDir(root / "nixpath" / "b")
      writeFile(root / "nixpath" / "a" / "default.nix", "\"from-a\"\n")
      writeFile(root / "nixpath" / "b" / "default.nix", "\"from-b\"\n")
      createSymlink(root / "nixpath" / "a", root / "nixpath" / "link")
      let text = "derivation {\n" &
        "  name = \"repro-t-env-\" + builtins.getEnv \"REPRO_T_BUILTIN_VAR\"" &
        " + \"-\" + import <reprot>;\n" &
        "  system = builtins.currentSystem;\n" &
        "  builder = \"/bin/sh\";\n}\n"
      let edges = expressionEdges("env", text)
      let id = edges.actions[^1].id
      let cache = root / "cache-env"
      let savedPath = getEnv("NIX_PATH")
      defer: putEnv("NIX_PATH", savedPath)
      defer: delEnv("REPRO_T_BUILTIN_VAR")
      putEnv("NIX_PATH", "reprot=" & root / "nixpath" / "link")
      putEnv("REPRO_T_BUILTIN_VAR", "one")
      proc again(): ActionResult =
        result = runWith(nixEvalEdges(root / "env" / "default.nix",
          store).actions, cache).resultOf(id)
        explain(result)
      let first = again()
      check first.status == asSucceeded
      check first.cachePublishSkipReason == ""
      check again().status == asCacheHit
      putEnv("REPRO_T_BUILTIN_VAR", "two")
      let moved = again()
      check moved.status == asSucceeded
      check moved.launched
      check readFile(edges.drvPathFile).contains("repro-t-env-two-from-a")
      check again().status == asCacheHit
      removeFile(root / "nixpath" / "link")
      createSymlink(root / "nixpath" / "b", root / "nixpath" / "link")
      let retargeted = again()
      check retargeted.status == asSucceeded
      check retargeted.launched
      check readFile(edges.drvPathFile).contains("repro-t-env-two-from-b")

  test "with no monitor wired, the expression edge keeps no record":
    skipUnlessNix:
      let edges = expressionEdges("unmonitored", derivationExpression())
      let id = edges.actions[^1].id
      let cache = root / "cache-unmonitored"
      let first = runWith(edges.actions, cache, monitored = false).resultOf(id)
      explain(first)
      check first.status == asSucceeded
      let second = runWith(nixEvalEdges(root / "unmonitored" / "default.nix",
        store).actions, cache, monitored = false).resultOf(id)
      explain(second)
      check second.status == asSucceeded
      check second.launched

  test "an unpinned fetch is never kept; a pinned one present in the store is":
    skipUnlessNix:
      let proxies = clearProxies()
      defer: restoreProxies(proxies)
      if not githubReachable():
        skip("[host N/A] GitHub cannot be reached from this host without " &
          "a proxy, and this case needs Nix to reach an internet peer " &
          "directly (a proxy on this host is a local peer)")
      else:
        let unpinned = expressionEdges("unpinned",
          "let src = builtins.fetchTarball \"" & UnpinnedUrl & "\"; in " &
          "derivation { name = \"repro-t-unpinned-\" + builtins.toString " &
          "(builtins.length (builtins.attrNames (builtins.readDir src))); " &
          "system = builtins.currentSystem; builder = \"/bin/sh\"; }\n")
        let uid = unpinned.actions[^1].id
        let ucache = root / "cache-unpinned"
        # An unrelated edge, kept by an earlier build in the same cache.
        discard expressionEdges("bystander", derivationExpression())
        proc bystander(): seq[BuildAction] =
          nixEvalEdges(root / "bystander" / "default.nix", store).actions
        let bid = bystander()[^1].id
        let warmed = runWith(bystander(), ucache).resultOf(bid)
        explain(warmed)
        check warmed.status == asSucceeded
        check warmed.cachePublishSkipReason == ""
        for run in 1 .. 3:
          # The bystander runs after the fetch, in the same build, and
          # reads nothing the fetch wrote.
          let fetch = nixEvalEdges(root / "unpinned" / "default.nix",
            store).actions
          var after = bystander()
          for action in after.mitems:
            action.deps.add(uid)
          let run = runWith(fetch & after, ucache)
          let item = run.resultOf(uid)
          explain(item)
          check item.status == asSucceeded
          check item.launched
          # Withheld because the monitor saw Nix reach an internet peer (the
          # daemon socket is trusted for this edge). Operator decision,
          # 2026-12-07: for a recognised built-in Nix edge that withholds
          # this edge's own record only (level 1), never the session's cache.
          # Falsifier: graded level 2, the bystander is a miss with
          # "monitor-loss-session-disabled".
          var sawEdgeLoss, sawSessionLoss = false
          for line in item.evidence.diagnostics:
            if "known-scope loss" in line and "unknown-scope" notin line:
              sawEdgeLoss = true
            if "unknown-scope loss" in line:
              sawSessionLoss = true
          check sawEdgeLoss
          check not sawSessionLoss
          check "monitor-loss" in item.cachePublishSkipReason
          let kept = run.resultOf(bid)
          explain(kept)
          check kept.status == asCacheHit
        let pinned = expressionEdges("pinned",
          "let src = builtins.fetchTarball { url = \"" & PinnedNixpkgsUrl &
          "\"; sha256 = \"" & PinnedNixpkgsSha256 & "\"; }; in " &
          "derivation { name = \"repro-t-pinned-\" + builtins.substring 0 3 " &
          "(builtins.readFile (src + \"/.version\")); " &
          "system = builtins.currentSystem; builder = \"/bin/sh\"; }\n")
        let pid = pinned.actions[^1].id
        let pcache = root / "cache-pinned"
        # The first run may download the pin, and then keeps no record; the
        # second finds it in the store.
        for run in 1 .. 2:
          explain(runWith(nixEvalEdges(root / "pinned" / "default.nix",
            store).actions, pcache).resultOf(pid))
        let kept = runWith(nixEvalEdges(root / "pinned" / "default.nix",
          store).actions, pcache).resultOf(pid)
        explain(kept)
        check kept.status == asCacheHit

  test "the archive edge's capture is its evidence, and it hits":
    skipUnlessNix:
      let flake = root / "flake"
      copyDir(findRepoRoot() / StdlibNixRel / "stylus-0.64.0", flake)
      let edges = nixEvalEdges(flake / "default.nix", store)
      if edges.mode != nemPureFlake:
        echo "archive case skipped: ",
          hostNixEvalIsolator(hostNixExecutable()).reason
        skip("[host N/A] this host evaluates the flake in mode 2, so " &
          "there is no archive edge: " &
          hostNixEvalIsolator(hostNixExecutable()).reason)
      else:
        let archive = edges.actions[0]
        check archive.kind == bakForeignProvision
        let cache = root / "cache-archive"
        let first = runWith(@[archive], cache).resultOf(archive.id)
        explain(first)
        check first.status == asSucceeded
        check first.monitorDepfilePath.len > 0
        check first.cachePublishSkipReason == ""
        # What the monitor saw it read is its evidence: the flake it copied.
        var sawFlake = false
        for read in first.evidence.monitorReads:
          if read.endsWith("flake.nix") and read.startsWith(flake):
            sawFlake = true
        check sawFlake
        let second = runWith(@[nixEvalEdges(flake / "default.nix",
          store).actions[0]], cache).resultOf(archive.id)
        explain(second)
        check second.status == asCacheHit

  test "a peer on this host is not an internet peer: it costs the session":
    skipUnlessNix:
      # The negative control of the level 1 grading: a local server (a proxy
      # on loopback, a service that reads this host's files) is a process
      # on this host, so a fetch from it stays a level 2 loss.
      # Falsifier: a check that accepts any `a.b.c.d:port` grades it level 1.
      let proxies = clearProxies()
      defer: restoreProxies(proxies)
      let tree = root / "tarball-src" / "served"
      createDir(tree)
      writeFile(tree / "file", "from loopback\n")
      let tarball = root / "served.tar.gz"
      check execCmd(quoteShellCommand(["tar", "-C", root / "tarball-src",
        "-czf", tarball, "served"])) == 0
      let server = newSocket()
      server.setSockOpt(OptReuseAddr, true)
      server.bindAddr(Port(0), "127.0.0.1")
      server.listen()
      let port = server.getLocalAddr()[1]
      var served = ServedFile(server: server, body: readFile(tarball),
        requests: 4)
      var thread: Thread[ptr ServedFile]
      createThread(thread, serveFile, addr served)
      defer: server.close()
      # Runs first: the thread holds `addr served` until it is joined.
      defer: stopServing(addr served, port, thread)
      let local = expressionEdges("loopback",
        "let src = builtins.fetchTarball \"http://127.0.0.1:" & $port &
        "/served.tar.gz\"; in derivation { name = \"repro-t-loopback-\" + " &
        "builtins.substring 0 4 (builtins.readFile (src + \"/file\")); " &
        "system = builtins.currentSystem; builder = \"/bin/sh\"; }\n")
      let lid = local.actions[^1].id
      let item = runWith(local.actions, root / "cache-loopback").resultOf(lid)
      explain(item)
      check item.status == asSucceeded
      var sawSessionLoss, sawEdgeLoss = false
      for line in item.evidence.diagnostics:
        if "unknown-scope loss" in line:
          sawSessionLoss = true
        if "a level 1 loss" in line:
          sawEdgeLoss = true
      check sawSessionLoss
      check not sawEdgeLoss

  test "the proxy an edge's own environment names is an internet peer":
    skipUnlessNix:
      # Operator decision, 2026-12-07 (a follow-up): for a recognised
      # built-in Nix edge, a connection to the exact proxy address its own
      # environment names is level 1; any other local peer stays level 2.
      let proxies = clearProxies()
      defer: restoreProxies(proxies)
      let tree = root / "proxy-src" / "served"
      createDir(tree)
      writeFile(tree / "file", "via the proxy\n")
      let tarball = root / "proxied.tar.gz"
      check execCmd(quoteShellCommand(["tar", "-C", root / "proxy-src",
        "-czf", tarball, "served"])) == 0
      let server = newSocket()
      server.setSockOpt(OptReuseAddr, true)
      server.bindAddr(Port(0), "127.0.0.1")
      server.listen()
      let port = server.getLocalAddr()[1]
      var served = ServedFile(server: server, body: readFile(tarball),
        requests: 8)
      var thread: Thread[ptr ServedFile]
      createThread(thread, serveFile, addr served)
      defer: server.close()
      # Runs first: the thread holds `addr served` until it is joined.
      defer: stopServing(addr served, port, thread)
      let named = "http_proxy=http://127.0.0.1:" & $port
      proc fetching(name, url: string): string =
        "let src = builtins.fetchTarball \"" & url & "\"; in derivation " &
        "{ name = \"repro-t-" & name & "-\" + builtins.substring 0 3 " &
        "(builtins.readFile (src + \"/file\")); " &
        "system = builtins.currentSystem; builder = \"/bin/sh\"; }\n"
      # 1. Through the proxy its own `env` names (and nothing else does): a
      # host name only the proxy resolves, so the one peer is the proxy.
      var proxied = expressionEdges("proxied",
        fetching("proxied", "http://repro-t-proxied.invalid/served.tar.gz"))
      proxied.actions[^1].env.add(named)
      let pid = proxied.actions[^1].id
      let before = served.answered
      let viaProxy = runWith(proxied.actions,
        root / "cache-proxied").resultOf(pid)
      explain(viaProxy)
      check viaProxy.status == asSucceeded
      # Not vacuous: the fetch did go through the proxy.
      check served.answered > before
      let graded = gradedLevels(viaProxy)
      check graded.edge
      check not graded.session
      var namesProxy = false
      for line in viaProxy.evidence.diagnostics:
        if "a level 1 loss" in line and "http_proxy" in line:
          namesProxy = true
      check namesProxy
      check "monitor-loss" in viaProxy.cachePublishSkipReason
      # 2. The same address reached directly, its own environment naming no
      # proxy, while ANOTHER edge's `env` names it: still a local peer.
      var direct = expressionEdges("direct",
        fetching("direct", "http://127.0.0.1:" & $port & "/served.tar.gz"))
      var other = expressionEdges("other", derivationExpression())
      other.actions[^1].env.add(named)
      let did = direct.actions[^1].id
      let oid = other.actions[^1].id
      # The other edge is graded first, so a proxy remembered from it would
      # be there when the direct fetch is graded.
      direct.actions[^1].deps.add(oid)
      let beforeDirect = served.answered
      let run = runWith(other.actions & direct.actions, root / "cache-direct")
      let named2 = run.resultOf(oid)
      explain(named2)
      check named2.status == asSucceeded
      let unnamed = run.resultOf(did)
      explain(unnamed)
      check unnamed.status == asSucceeded
      check served.answered > beforeDirect
      let local = gradedLevels(unnamed)
      check local.session
      check not local.edge
      # 3. The same address reached directly while the edge's own `env`
      # names it only in upper-case `HTTP_PROXY`, which libcurl never reads
      # (operator decision, 2026-12-07, a second follow-up): a local peer
      # Nix reached directly, so still level 2. A file name of its own, so
      # Nix cannot reuse case 2's download and must connect.
      var upper = expressionEdges("upper",
        fetching("upper", "http://127.0.0.1:" & $port & "/u/served.tar.gz"))
      upper.actions[^1].env.add("HTTP_PROXY=http://127.0.0.1:" & $port)
      let uid = upper.actions[^1].id
      let beforeUpper = served.answered
      let beforeUpperDirect = served.answeredDirect
      let viaUpper = runWith(upper.actions, root / "cache-upper").resultOf(uid)
      explain(viaUpper)
      check viaUpper.status == asSucceeded
      check served.answered > beforeUpper
      # The premise: Nix ignored `HTTP_PROXY` and came directly.
      check served.answeredDirect > beforeUpperDirect
      let upperGraded = gradedLevels(viaUpper)
      check upperGraded.session
      check not upperGraded.edge

  test "a named proxy is an exact address in one of three variables":
    # Unit cases of the parser (no Nix): only an IP literal with an
    # explicit port names an exact address.
    proc one(value: string): seq[NamedProxy] =
      builtinEdgeNamedProxies(BuildAction(id: "u",
        kind: bakForeignProvision, provisionArgv: @["nix"],
        governingLockIdentity: lockIdentityOutsideSolvedGraph(),
        env: @["https_proxy=" & value]))
    let proxies = clearProxies()
    defer: restoreProxies(proxies)
    check one("http://127.0.0.1:3128").len == 1
    check one("127.0.0.1:3128").len == 1
    check one("http://user:secret@127.0.0.1:3128/").len == 1
    check one("http://[::1]:8080").len == 1
    check one("http://localhost:3128").len == 0
    check one("http://127.0.0.1").len == 0
    check one("http://127.0.0.1:99999").len == 0
    check one("http://127.0.0.1:0").len == 0
    check one("").len == 0
    let p = one("http://user:secret@127.0.0.1:3128/")
    check p.len == 1 and p[0].variable == "https_proxy"
    check isNamedProxyPeer("127.0.0.1:3128", p).len > 0
    check isNamedProxyPeer("127.0.0.1:3129", p).len == 0
    check isNamedProxyPeer("127.0.0.2:3128", p).len == 0
    check isNamedProxyPeer("[::1]:8080", one("http://[::1]:8080")).len > 0
    check isNamedProxyPeer("/tmp/127.0.0.1:3128", p).len == 0
    # Only the three variables libcurl honours count; `all_proxy` and
    # upper-case `HTTP_PROXY` (which libcurl never reads) name nothing here.
    for variable in ["http_proxy", "https_proxy", "HTTPS_PROXY"]:
      check builtinEdgeNamedProxies(BuildAction(id: "u",
        kind: bakForeignProvision, provisionArgv: @["nix"],
        governingLockIdentity: lockIdentityOutsideSolvedGraph(),
        env: @[variable & "=http://127.0.0.1:1"])).len == 1
    for variable in ["HTTP_PROXY", "all_proxy", "ALL_PROXY", "ftp_proxy"]:
      check builtinEdgeNamedProxies(BuildAction(id: "u",
        kind: bakForeignProvision, provisionArgv: @["nix"],
        governingLockIdentity: lockIdentityOutsideSolvedGraph(),
        env: @[variable & "=http://127.0.0.1:1"])).len == 0
    # The last of duplicated entries wins, as in the launch overlay.
    check builtinEdgeNamedProxies(BuildAction(id: "u",
      kind: bakForeignProvision, provisionArgv: @["nix"],
      governingLockIdentity: lockIdentityOutsideSolvedGraph(),
      env: @["https_proxy=http://127.0.0.1:3", "https_proxy=junk"])).len == 0
    check builtinEdgeNamedProxies(BuildAction(id: "u",
      kind: bakForeignProvision, provisionArgv: @["nix"],
      governingLockIdentity: lockIdentityOutsideSolvedGraph(),
      env: @["https_proxy=junk", "https_proxy=http://127.0.0.1:3"])).len == 1
    # Exact spellings only: no trimming, one `@` at most, and an
    # IPv4-mapped form is not the IPv4 address.
    check one(" http://127.0.0.1:3128").len == 0
    check one("http://127.0.0.1:3128\t").len == 0
    check one("1x://127.0.0.1:3128").len == 0
    check one("socks5h://127.0.0.1:1080").len == 1
    check one("http://a@b@127.0.0.1:3128").len == 0
    check isNamedProxyPeer("[::ffff:127.0.0.1]:3128", p).len == 0
    # The engine's environment is the base the edge's process inherits.
    putEnv("http_proxy", "http://127.0.0.1:2")
    check builtinEdgeNamedProxies(BuildAction(id: "u",
      kind: bakForeignProvision, provisionArgv: @["nix"],
      governingLockIdentity: lockIdentityOutsideSolvedGraph())).len == 1
    # And the edge's own `env` overrides it, as the process sees it.
    check builtinEdgeNamedProxies(BuildAction(id: "u",
      kind: bakForeignProvision, provisionArgv: @["nix"],
      governingLockIdentity: lockIdentityOutsideSolvedGraph(),
      env: @["http_proxy=http://localhost:2"])).len == 0
    delEnv("http_proxy")

  test "only the proxy libcurl uses for a fetched URL is an internet peer":
    skipUnlessNix:
      # Operator decision, 2026-12-08: the residual's three cases, each a
      # local server Nix fetches from directly while the edge's own `env`
      # names that server as a proxy. Each was level 1 before the engine
      # read the fetched URL; each is level 2 now.
      let proxies = clearProxies()
      defer: restoreProxies(proxies)
      let openssl = findExe("openssl")
      if openssl.len == 0:
        skip("[host N/A] no openssl on PATH; case 2 serves over TLS")
      else:
        let tree = root / "url-src" / "served"
        createDir(tree)
        writeFile(tree / "file", "directly\n")
        let tarball = root / "url.tar.gz"
        check execCmd(quoteShellCommand(["tar", "-C", root / "url-src",
          "-czf", tarball, "served"])) == 0
        let server = newSocket()
        server.setSockOpt(OptReuseAddr, true)
        server.bindAddr(Port(0), "127.0.0.1")
        server.listen()
        let port = server.getLocalAddr()[1]
        var served = ServedFile(server: server, body: readFile(tarball),
          requests: 8)
        var thread: Thread[ptr ServedFile]
        createThread(thread, serveFile, addr served)
        defer: server.close()
        # Runs first: the thread holds `addr served` until it is joined.
        defer: stopServing(addr served, port, thread)
        let proxyHere = "http://127.0.0.1:" & $port
        proc fetching(name, url: string): string =
          "let src = builtins.fetchTarball \"" & url & "\"; in derivation " &
          "{ name = \"repro-t-" & name & "-\" + builtins.substring 0 3 " &
          "(builtins.readFile (src + \"/file\")); " &
          "system = builtins.currentSystem; builder = \"/bin/sh\"; }\n"
        proc directLevels(name, url: string; env: seq[string];
                          plain = true): ActionResult =
          var edges = expressionEdges(name, fetching(name, url))
          edges.actions[^1].env.add(env)
          let id = edges.actions[^1].id
          let before = served.answered
          let beforeDirect = served.answeredDirect
          result = runWith(edges.actions, root / ("cache-" & name)).
            resultOf(id)
          explain(result)
          check result.status == asSucceeded
          # The premise: Nix came to the server directly, not through it.
          # Over TLS (`plain = false`) the fetch succeeding is the proof: a
          # proxy request would be a plaintext `CONNECT` the TLS server
          # cannot answer.
          if plain:
            check served.answered > before
            check served.answeredDirect > beforeDirect
          # Nix reported the URL, so the grading had it to read.
          check url in result.nixFetchedUrls
        # 1. `HTTPS_PROXY` names the server while `https_proxy` names
        # another address, and the fetch is `http://`: libcurl takes neither
        # for it (and would take `https_proxy` for an `https://` fetch).
        let precedence = directLevels("precedence",
          "http://127.0.0.1:" & $port & "/p/served.tar.gz",
          @["HTTPS_PROXY=" & proxyHere, "https_proxy=http://127.0.0.1:1"])
        check gradedLevels(precedence).session
        check not gradedLevels(precedence).edge
        # 3. `http_proxy` names the server and `no_proxy` excludes its host.
        let excluded = directLevels("excluded",
          "http://127.0.0.1:" & $port & "/n/served.tar.gz",
          @["http_proxy=" & proxyHere, "no_proxy=127.0.0.1"])
        check gradedLevels(excluded).session
        check not gradedLevels(excluded).edge
        # 2. `http_proxy` names the server and the fetch is `https://`:
        # libcurl uses `http_proxy` for `http://` only. A TLS server on its
        # own port, with a certificate minted for 127.0.0.1 and named in the
        # edge's `NIX_SSL_CERT_FILE`.
        let tls = root / "tls"
        createDir(tls / "www")
        copyFile(tarball, tls / "www" / "served.tar.gz")
        check execCmd(quoteShellCommand([openssl, "req", "-x509", "-newkey",
          "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes",
          "-keyout", tls / "key.pem", "-out", tls / "cert.pem", "-days", "2",
          "-subj", "/CN=127.0.0.1", "-addext", "subjectAltName=IP:127.0.0.1"]) &
          " 2>/dev/null") == 0
        let probe = newSocket()
        probe.bindAddr(Port(0), "127.0.0.1")
        let tlsPort = probe.getLocalAddr()[1]
        probe.close()
        let tlsServer = startProcess(openssl, workingDir = tls / "www",
          args = ["s_server", "-quiet", "-accept", "127.0.0.1:" & $tlsPort,
            "-cert", tls / "cert.pem", "-key", tls / "key.pem", "-WWW"],
          options = {poStdErrToStdOut})
        defer:
          tlsServer.terminate()
          discard tlsServer.waitForExit()
          tlsServer.close()
        var listening = false
        for _ in 1 .. 100:
          try:
            dial("127.0.0.1", tlsPort).close()
            listening = true
            break
          except CatchableError:
            sleep(50)
        check listening
        if listening:
          let tlsUrl = "https://127.0.0.1:" & $tlsPort & "/served.tar.gz"
          let scheme = directLevels("scheme", tlsUrl,
            @["http_proxy=http://127.0.0.1:" & $tlsPort,
              "NIX_SSL_CERT_FILE=" & tls / "cert.pem"], plain = false)
          check gradedLevels(scheme).session
          check not gradedLevels(scheme).edge

  test "libcurl's choice of proxy, no_proxy, and the pairing rule":
    # Unit cases (no Nix) of the selection the grading reads
    # (Edge-Derived-Identities.md §5.3, the amendment "the built-in Nix
    # edges, monitored", item 4, the decision of 2026-12-08).
    let env = @["http_proxy=http://127.0.0.1:1", "https_proxy=http://127.0.0.1:2",
      "HTTPS_PROXY=http://127.0.0.1:3"]
    check selectedProxyVariable("http://example.org/x", env) == "http_proxy"
    # `https_proxy` wins over `HTTPS_PROXY`; alone, `HTTPS_PROXY` applies.
    check selectedProxyVariable("https://example.org/x", env) == "https_proxy"
    check selectedProxyVariable("https://example.org/x",
      @["HTTPS_PROXY=http://127.0.0.1:3"]) == "HTTPS_PROXY"
    # An empty `https_proxy` selects nothing and passes nothing on.
    check selectedProxyVariable("https://example.org/x",
      @["https_proxy=", "HTTPS_PROXY=http://127.0.0.1:3"]) == ""
    # `http_proxy` serves `http://` only; other schemes take none.
    check selectedProxyVariable("https://example.org/x",
      @["http_proxy=http://127.0.0.1:1"]) == ""
    check selectedProxyVariable("ftp://example.org/x", env) == ""
    check selectedProxyVariable("not a url", env) == ""
    check selectedProxyVariable("HTTP://Example.ORG/x", env) == "http_proxy"
    # `no_proxy` and `NO_PROXY`.
    proc via(url, noProxy: string; variable = "no_proxy"): string =
      selectedProxyVariable(url, env & @[variable & "=" & noProxy])
    check via("http://example.org/x", "*") == ""
    check via("http://example.org/x", "example.org") == ""
    check via("http://a.example.org/x", "example.org") == ""
    check via("http://a.example.org/x", ".example.org") == ""
    check via("http://a.example.org/x", "EXAMPLE.org") == ""
    check via("http://example.org./x", "example.org") == ""
    check via("http://notexample.org/x", "example.org") == "http_proxy"
    check via("http://example.org/x", "other.org, example.org") == ""
    check via("http://example.org/x", "other.org example.org") == ""
    check via("http://example.org/x", "other.org") == "http_proxy"
    check via("http://example.org/x", "example.org", "NO_PROXY") == ""
    check via("http://127.0.0.1:8/x", "127.0.0.1") == ""
    check via("http://[::1]:8/x", "::1") == ""
    # IPv6 literals are compared as addresses, not as text, as libcurl does.
    check via("http://[::1]:8/x", "0:0::1") == ""
    check via("http://[0:0::1]:8/x", "::1") == ""
    check via("http://127.0.0.2:8/x", "127.0.0.1") == "http_proxy"
    # An entry it cannot read excludes every host.
    check via("http://example.org/x", "10.0.0.0/8") == ""
    check via("http://example.org/x", "example.org:80") == ""
    check via("http://example.org/x", "[::1]") == ""
    check via("http://example.org/x", ".") == ""
    check via("http://example.org/x", "") == "http_proxy"
    # A trailing dot is dropped from an entry, as libcurl does.
    check via("http://localhost:8/x", "localhost.") == ""
    # Spellings libcurl rewrites before it compares (review, 2026-12-08):
    # a URL host so spelled selects nothing, and an entry so spelled
    # excludes every host.
    for host in ["127.1", "0x7f.1", "2130706433", "0177.0.0.1", "%6cocalhost",
                 "l\xC3\xB6cal", "a..b", "under_score"]:
      check selectedProxyVariable("http://" & host & ":8/x", env) == ""
      check via("http://example.org/x", host) == ""
    # The pairing rule.
    let named = @[NamedProxy(variable: "http_proxy",
        address: parseIpAddress("127.0.0.1"), port: 1),
      NamedProxy(variable: "https_proxy",
        address: parseIpAddress("127.0.0.1"), port: 2),
      NamedProxy(variable: "HTTPS_PROXY",
        address: parseIpAddress("127.0.0.1"), port: 3)]
    proc graded(urls: seq[string]; extra: seq[string] = @[]): seq[string] =
      for proxy in gradedNamedProxies(named, env & extra, urls):
        result.add(proxy.variable)
    check graded(@[]).len == 0
    check graded(@["http://example.org/x"]) == @["http_proxy"]
    check graded(@["https://example.org/x"]) == @["https_proxy"]
    check graded(@["http://example.org/x", "https://example.org/y"]) ==
      @["http_proxy", "https_proxy"]
    check graded(@["https://example.org/x"], @["no_proxy=example.org"]).len == 0
    # (b): a URL fetched directly by name could have reached any address.
    check graded(@["http://example.org/x", "ftp://example.org/y"]).len == 0
    # (b): one fetched directly from the proxy's own address and port.
    check graded(@["http://example.org/x", "http://127.0.0.1:1/y"],
      @["no_proxy=127.0.0.1"]).len == 0
    check graded(@["http://example.org/x", "http://127.0.0.1:9/y"],
      @["no_proxy=127.0.0.1"]) == @["http_proxy"]
    # A host libcurl would rewrite to the proxy's address (`127.1`) counts
    # as fetched directly from any address.
    check graded(@["http://example.org/x", "http://127.1:1/y"],
      @["no_proxy=127.0.0.1"]).len == 0
    # Nix's structured log: the transfers' URLs, each once, and its
    # messages as text.
    let log = "@nix {\"action\":\"start\",\"fields\":[\"https://a.example/x\"]," &
      "\"id\":1,\"level\":4,\"parent\":0,\"text\":\"downloading\",\"type\":101}\n" &
      "@nix {\"action\":\"start\",\"fields\":[\"https://a.example/x\"]," &
      "\"id\":2,\"level\":4,\"parent\":0,\"text\":\"downloading\",\"type\":101}\n" &
      "@nix {\"action\":\"start\",\"fields\":[\"/nix/store/x\"]," &
      "\"id\":3,\"level\":4,\"parent\":0,\"text\":\"copying\",\"type\":100}\n" &
      "@nix {\"action\":\"msg\",\"level\":0,\"msg\":\"\\u001b[31;1merror:\\u001b[0m boom\"}\n" &
      "plain line\n" &
      "@nix {\"action\":\"start\",\"fields\":[\"http://b.example/y\"]," &
      "\"id\":4,\"level\":4,\"parent\":0,\"text\":\"downloading\",\"type\":101}\n"
    check nixFetchedUrls(log) == @["https://a.example/x", "http://b.example/y"]
    check nixFetchedUrls("{\"action\":\"start\",\"type\":101," &
      "\"fields\":[\"http://c.example/\"]}").len == 0
    check nixLogText(log) == "error: boom\nplain line"
    # The three edges run Nix with its structured log.
    check NixBuiltinLogFormatArgs == ["--log-format", "internal-json"]
    check nixFlakeArchiveArgv("nix", "/w", "").find("internal-json") > 0

  test "an edge runs only its own process":
    skipUnlessNix:
      let edges = expressionEdges("hijacked", derivationExpression())
      var edge = edges.actions[^1]
      check edge.provisionArgv.len > 0
      # A shell in front of Nix: not the process the edge's text describes.
      edge.provisionArgv = @["/bin/sh", "-c", "exec \"$@\"", "sh"] &
        edge.provisionArgv
      let item = runWith(@[edge], root / "cache-hijacked").resultOf(edge.id)
      explain(item)
      check item.status == asFailed
      check "not the process" in item.stderr

  test "a selector is monitored and never cached":
    skipUnlessNix:
      let flake = root / "selector-flake"
      copyDir(findRepoRoot() / StdlibNixRel / "stylus-0.64.0", flake)
      let selector = "path:" & flake & "#packages." & nixHostSystem() &
        ".default"
      let edges = nixSelectorEvalEdges(selector, root, store)
      let id = edges.actions[^1].id
      let cache = root / "cache-selector"
      let first = runWith(edges.actions, cache).resultOf(id)
      explain(first)
      check first.status == asSucceeded
      check first.monitorDepfilePath.len > 0
      # Its daemon may build (import-from-derivation stays on), so the
      # socket is trusted by the realisation's rule: where the store's
      # sandbox setting keeps a record of a realisation, the connection is
      # no loss (operator decision, 2026-12-07). Falsifier: untrusted, it is
      # an unknown-scope loss that turns the session's cache off.
      let policy = nixRealisePolicy(hostNixRealiseSetting())
      if policy.cacheable and not policy.hostBound:
        var sawSessionLoss, sawAttributed = false
        for line in first.evidence.diagnostics:
          if "unknown-scope loss" in line:
            sawSessionLoss = true
          if "ipc peer attributed to daemon" in line:
            sawAttributed = true
        check not sawSessionLoss
        # Not vacuous: the selector did reach the daemon, and that was trusted.
        check sawAttributed
      else:
        echo "selector daemon-trust check not applicable: this store's " &
          "sandbox setting keeps no portable record of a realisation"
      let second = runWith(nixSelectorEvalEdges(selector, root,
        store).actions, cache).resultOf(id)
      explain(second)
      check second.status == asSucceeded
      check second.launched

  test "the lowered-graph codec keeps what monitoring and credentials need":
    skipUnlessNix:
      # A graph read back from the lowered-graph cache must run these edges
      # exactly as built: without the process, the required monitor, the
      # blessing or the declared credentials, an expression edge would run
      # unmonitored and keep a record on its declared inputs.
      let edges = expressionEdges("codec", derivationExpression())
      var edge = edges.actions[^1]
      edge.configurationRoots = @[LogicalRoot(label: "nix-user-config.0",
        path: root / "u", kind: lrkTracked,
        credentials: @["access-tokens.conf"])]
      let decoded = decodeLoweredAction(encodeLoweredAction(edge))
      check edge.provisionArgv.len > 0
      check decoded.provisionArgv == edge.provisionArgv
      check decoded.provisionMonitorRequired
      check decoded.env == edge.env
      check decoded.entropyBlessedImages.len == 1
      check decoded.entropyBlessedImages[0].image == "nix"
      check decoded.configurationRoots.len == 1
      check decoded.configurationRoots[0].credentials ==
        @["access-tokens.conf"]
