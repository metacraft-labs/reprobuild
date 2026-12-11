## The dev store daemon's frame bodies, per-user paths, client requests and
## rendered status, checked without a daemon.
##
## Every frame body is positional: a field written into the wrong slot, or
## left out, does not fail to decode -- it decodes into a DIFFERENT value. So
## each round trip below uses values that differ from their neighbours, and a
## swapped pair of fields cannot pass unnoticed.
##
## The per-user paths are the ones ``repro_store_daemon/protocol`` documents:
## an explicit store root wins over ``XDG_CACHE_HOME``, which wins over
## ``~/.cache``; the status file is the endpoint's last component with
## ``.status`` in the runtime directory; and only an endpoint inside the
## product-created private directory makes a client admit that directory --
## and a client refuses an endpoint whose private directory is not private,
## which it never reports as a daemon that is merely not running.
##
## The live daemon side (dispatch, store-root checks, lock, shutdown) is in
## ``tests/integration/t_store_daemon_dev_daemon_serves_its_protocol.nim``.
##
## MOCK POLICY: no mocks. The codecs, path derivations and request builders
## are the production ones, reading the real process environment, which each
## case sets and restores.

import std/[os, strutils, tempfiles, unittest]

import repro_interface_artifacts
import repro_tool_profiles
import repro_test_support/reasoned_skip
import repro_store_daemon/client as daemonClient
import repro_store_daemon/protocol as daemonProtocol
import repro_store_daemon/runtime as daemonRuntime

when defined(posix):
  import std/posix

const RealizationId =
  "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

proc withEnv(name, value: string; body: proc ()) =
  ## Run ``body`` with ``name`` set to ``value`` ("" unsets it), then put
  ## the variable back as it was.
  let wasSet = existsEnv(name)
  let saved = getEnv(name)
  if value.len > 0: putEnv(name, value) else: delEnv(name)
  try:
    body()
  finally:
    if wasSet: putEnv(name, saved) else: delEnv(name)

proc legacyRealizeResponse(res: StoreDaemonRealizeResult): seq[byte] =
  ## A realize response as a daemon that predates the install-method,
  ## selected-store-path and profile-artifact fields writes it: the first
  ## five strings of today's body and nothing after them.
  var full = realizeResponseBody(StoreDaemonRealizeResult(
    status: res.status, realizedPrefixPath: res.realizedPrefixPath,
    realizationHashHex: res.realizationHashHex, rootId: res.rootId,
    writerMode: res.writerMode))
  # Today's body ends with three empty strings (a 4-byte length each).
  full.setLen(full.len - 3 * 4)
  full

proc toolUse(record: InterfaceTarballProvisioning): InterfaceToolUse =
  result = InterfaceToolUse(rawConstraint: "tool", packageSelector: "tool",
    executableName: "tool", location: SourceLocation(file: "fixture", line: 1))
  result.tarballProvisioning = @[record]

proc plainRecord(): InterfaceTarballProvisioning =
  InterfaceTarballProvisioning(packageName: "tool",
    url: "https://example.invalid/tool.tar.gz",
    sha256: "sha256:" & repeat("ab", 32), archiveType: "tar.gz",
    executablePath: "bin/tool", location: SourceLocation(file: "fixture",
      line: 2))

suite "the dev store daemon's frame bodies round-trip field for field":
  test "a status body keeps every field in its own slot":
    let status = StoreDaemonStatus(running: true, protocolVersion: 7,
      daemonProfile: "profile-x", endpoint: "/run/e.sock",
      storeRoot: "/store/x", pid: 4242, uptimeSeconds: 99,
      realizedPrefixCount: 3, rootCount: 5, pendingRealizationCount: 2)
    let back = parseStatusBody(statusBody(status))
    check back == status

  test "a status body says not running when the daemon is not":
    let status = StoreDaemonStatus(running: false, pid: 1, uptimeSeconds: 2)
    let back = parseStatusBody(statusBody(status))
    check not back.running
    check back.pid == 1
    check back.uptimeSeconds == 2

  test "a truncated status body is refused, not read past its end":
    expect ValueError:
      discard parseStatusBody(newSeq[byte]())

  test "a synthetic realize body keeps holder, root and delay apart":
    let req = SyntheticRealizeRequest(storeRoot: "/store/x",
      realizationIdHex: RealizationId, packageName: "pkg", version: "1.2.3",
      payload: "payload\n", holderId: "holder-a", rootId: "root-b",
      delayMs: 250)
    check parseSyntheticBody(syntheticBody(req)) == req

  test "a realize response keeps every field in its own slot":
    let res = StoreDaemonRealizeResult(status: "realized",
      realizedPrefixPath: "/store/prefixes/a", realizationHashHex: "ab",
      rootId: "dev/1/h/r", writerMode: "daemon", installMethod: "tarball",
      selectedStorePath: "/store/prefixes/b",
      profileArtifactPath: "/store/profile-roots/p.rbtp")
    check parseRealizeResponseBody(realizeResponseBody(res)) == res

  test "a realize response without the trailing fields still parses":
    # An older daemon's response stops after ``writerMode``; the fields it
    # does not carry read as empty rather than failing the realize.
    let res = StoreDaemonRealizeResult(status: "already-realized",
      realizedPrefixPath: "/store/prefixes/a", realizationHashHex: "ab",
      rootId: "dev/1/h/r", writerMode: "daemon")
    let back = parseRealizeResponseBody(legacyRealizeResponse(res))
    check back == res
    check back.installMethod == ""

  test "a release-root body keeps the holder and the root apart":
    let back = parseReleaseRootBody(releaseRootBody("holder-a", "root-b"))
    check back.holderId == "holder-a"
    check back.rootId == "root-b"

  test "an error body carries its message":
    check parseErrorBody(errorBody("the daemon said no")) ==
      "the daemon said no"

  test "Hello announces this build's protocol version and client name":
    let hello = parseHello(helloBody("client-x"))
    check hello.version == StoreDaemonProtocolVersion
    check hello.clientName == "client-x"
    check hello.pid == int64(getCurrentProcessId())

  test "HelloAck carries profile, store root, capabilities and pid":
    let ack = parseHelloAck(helloAckBody("profile-x", "/store/x", 77))
    check ack.version == StoreDaemonProtocolVersion
    check ack.profile == "profile-x"
    check ack.storeRoot == "/store/x"
    check ack.capabilities == StoreDaemonCapabilities
    check ack.capabilities.split(',') ==
      @["realize", "register_root", "query", "gc", "status"]
    check ack.pid == 77

  test "an external realize body keeps every listed field in its own slot":
    let req = StoreDaemonExternalRealizeRequest(storeRoot: "/store/x",
      holderId: "holder", rootId: "root", rawConstraint: "tool >= 1",
      packageSelector: "tool", executableName: "tool-exe",
      packageId: "pkg-id", declaredExecutablePath: "bin/tool",
      lockIdentity: "lock", nixSelector: "nixpkgs#tool",
      nixExpressionFile: "default.nix", nixRequesterDir: "/work/project",
      nixpkgsRef: "ref", nixpkgsRev: "rev", nixpkgsNarHash: "nar",
      tarballUrl: "https://example.invalid/t.tgz",
      tarballMirrors: @["https://mirror-a.invalid/t.tgz",
        "https://mirror-b.invalid/t.tgz"],
      tarballSha256: "sha", archiveType: "tar.gz", executableAlias: "alias",
      prunePaths: @["share/doc", "share/man"], nonRedistributable: true,
      launcher: "python3", closureManifest: "/abs/closure.manifest",
      stripComponents: 2)
    let back = parseExternalRealizeBody(externalRealizeBody(req))
    check back.nixExpressionFile == "default.nix"
    check back.nixRequesterDir == "/work/project"
    check back.tarballMirrors == req.tarballMirrors
    check back.prunePaths == req.prunePaths
    check back.nonRedistributable
    check back.stripComponents == 2
    check back == req

  test "a negative strip count crosses as zero":
    let req = StoreDaemonExternalRealizeRequest(stripComponents: -3)
    check parseExternalRealizeBody(externalRealizeBody(req)).stripComponents ==
      0

suite "the dev store daemon's identifiers and per-user paths":
  test "a realization id is exactly 64 hex characters":
    let id = parsePrefixIdHex(RealizationId)
    check id[0] == 0x01'u8
    check id[31] == 0xef'u8
    expect ValueError:
      discard parsePrefixIdHex(RealizationId[0 ..< 63])
    expect ValueError:
      discard parsePrefixIdHex(RealizationId & "0")
    expect ValueError:
      discard parsePrefixIdHex("")

  test "a root is scoped by user, then holder, then root":
    check scopedRootId("holder-a", "root-b") ==
      "dev/" & $currentUid() & "/holder-a/root-b"

  test "an explicit store root wins over the default":
    check devStoreRoot("/explicit/store") == "/explicit/store"
    check devStoreRoot("") == defaultDevStoreRoot()

  when defined(linux):
    test "the default store root follows XDG_CACHE_HOME, else ~/.cache":
      withEnv("XDG_CACHE_HOME", "/xdg/cache", proc () =
        check defaultDevStoreRoot() ==
          "/xdg/cache" / "repro" / "reprostored-dev" / "store")
      withEnv("XDG_CACHE_HOME", "", proc () =
        check defaultDevStoreRoot() ==
          getEnv("HOME") / ".cache" / "repro" / "reprostored-dev" / "store")
  else:
    test "the XDG cache layout of the default store root is Linux-only":
      skip("the XDG cache layout is the Linux arm of " &
        "defaultDevStoreRoot; macOS and Windows use their own caches")

  when defined(posix):
    test "the status file is the endpoint's name with .status, in the runtime directory":
      let runtime = createTempDir("rsdp-", "")
      defer: removeDir(runtime)
      withEnv("XDG_RUNTIME_DIR", runtime, proc () =
        check devRuntimeDir() == runtime
        check statusFileForEndpoint("/elsewhere/dir/d.sock") ==
          runtime / "d.sock.status")

    test "only an endpoint in the private directory is treated as in it":
      let tmp = createTempDir("rsdp-", "", "/tmp")
      defer: removeDir(tmp)
      withEnv("TMPDIR", tmp, proc () =
        withEnv("XDG_RUNTIME_DIR", "", proc () =
          let privateDir = privateDevRuntimeDir()
          check endpointIsInPrivateDevRuntimeDir(privateDir / "x.sock")
          check not endpointIsInPrivateDevRuntimeDir(tmp / "x.sock")
          check not endpointIsInPrivateDevRuntimeDir("/elsewhere/x.sock"))
        # Under XDG_RUNTIME_DIR the private directory is not in use at all.
        withEnv("XDG_RUNTIME_DIR", tmp, proc () =
          check not endpointIsInPrivateDevRuntimeDir(
            privateDevRuntimeDir() / "x.sock")))

    test "admitting a default endpoint creates its private directory 0700":
      let tmp = createTempDir("rsdp-", "", "/tmp")
      defer: removeDir(tmp)
      withEnv("TMPDIR", tmp, proc () =
        withEnv("XDG_RUNTIME_DIR", "", proc () =
          let privateDir = privateDevRuntimeDir()
          check not dirExists(privateDir)
          # An endpoint elsewhere is the caller's choice: nothing is created.
          admitDevEndpointDir(tmp / "explicit.sock")
          check not dirExists(privateDir)
          admitDevEndpointDir(privateDir / "x.sock")
          check dirExists(privateDir)
          var info: Stat
          check lstat(privateDir.cstring, info) == 0
          check (int(info.st_mode) and 0o777) == 0o700))

    test "a private directory that is not private refuses the endpoint, never 'not running'":
      # The directory exists, is ours, but is readable by others: a client
      # refuses the endpoint in it rather than reporting an absent daemon.
      let tmp = createTempDir("rsdp-", "", "/tmp")
      defer: removeDir(tmp)
      withEnv("TMPDIR", tmp, proc () =
        withEnv("XDG_RUNTIME_DIR", "", proc () =
          let privateDir = privateDevRuntimeDir()
          createDir(privateDir)
          check chmod(privateDir.cstring, Mode(0o755)) == 0
          let endpoint = privateDir / "x.sock"
          var refused = false
          try:
            discard queryDevStatus(endpoint)
          except StoreDaemonEndpointRefused as err:
            refused = privateDir in err.msg
          check refused
          expect StoreDaemonEndpointRefused:
            var conn = connectDevDaemon(endpoint)
            conn.closeIpcConn()
          # Nothing was repaired: the directory keeps the mode it had.
          var info: Stat
          check lstat(privateDir.cstring, info) == 0
          check (int(info.st_mode) and 0o777) == 0o755))
  else:
    test "the runtime and private endpoint directories are POSIX-only":
      skip("XDG_RUNTIME_DIR and the private endpoint directory are the " &
        "POSIX arm; Windows uses a per-user named pipe")

suite "the client's realize requests":
  test "a nix request carries the client's working directory":
    # The daemon runs in a directory of its own: a relative expression file
    # and a `.#` selector are resolved against the requester's directory.
    var use = InterfaceToolUse(rawConstraint: "hello", packageSelector: "hello",
      executableName: "hello", location: SourceLocation(file: "fixture",
        line: 1))
    use.nixProvisioning = @[InterfaceNixProvisioning(packageName: "hello",
      selector: ".#hello", executablePath: "bin/hello",
      expressionFile: "nix/default.nix",
      location: SourceLocation(file: "fixture", line: 2))]
    let req = requestFromNixUse(use, "/store", "holder", "root")
    check req.nixRequesterDir == getCurrentDir()
    check req.nixExpressionFile == "nix/default.nix"
    check req.storeRoot == "/store"
    check (req.holderId, req.rootId) == ("holder", "root")

  test "a tarball package with a post-extraction step is not sent to the daemon":
    # The frame carries no step, so the daemon would realize a different
    # prefix than the declaration names: the client refuses, by name.
    const Provider = "t-store-daemon-frames-step"
    registerPostExtractDeclProvider(Provider,
      proc (use: InterfaceToolUse; record: InterfaceTarballProvisioning):
          PostExtractStepDecl {.gcsafe, closure.} =
      PostExtractStepDecl(kind: "t-step"))
    defer: unregisterPostExtractDeclProvider(Provider)
    var raised = ""
    try:
      discard requestFromTarballUse(toolUse(plainRecord()), "/store",
        "holder", "root")
    except StoreDaemonClientError as err:
      raised = err.msg
    check "post-extraction step" in raised
    check "t-step" in raised
    check "tool" in raised

suite "the rendered daemon status":
  test "a running daemon's status names every field":
    let text = renderStatus(StoreDaemonStatus(running: true,
      protocolVersion: 9, daemonProfile: "development-store",
      endpoint: "/run/e.sock", storeRoot: "/store/x", pid: 4242,
      uptimeSeconds: 12, realizedPrefixCount: 3, rootCount: 5,
      pendingRealizationCount: 1))
    check text.splitLines() == @[
      "repro store daemon: running",
      "profile: development-store",
      "endpoint: /run/e.sock",
      "store-root: /store/x",
      "protocol-version: 9",
      "pid: 4242",
      "uptime-seconds: 12",
      "realized-prefix-count: 3",
      "root-count: 5",
      "pending-realizations: 1"]

  test "a daemon that is not running is reported as not-running with its endpoint":
    let endpoint = getTempDir() / ("rsdp-absent-" & $getCurrentProcessId() &
      ".sock")
    let status = queryDevStatus(endpoint)
    check not status.running
    check status.endpoint == endpoint
    check renderStatus(status) ==
      "repro store daemon: not-running\nendpoint: " & endpoint

  test "a refused endpoint is reported as refused, with the reason":
    check renderRefusedStatus("/run/e.sock", "held by uid 1") ==
      "repro store daemon: refused (the endpoint is not this user's)\n" &
      "endpoint: /run/e.sock\nreason: held by uid 1"
