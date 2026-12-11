## The development store daemon serves its protocol, and its client holds the
## daemon to it.
##
## THE DAEMON IS THE PRODUCT'S OWN. ``startDevDaemon`` self-spawns the image
## it is given as ``<image> store serve --dev --store-root <root> --endpoint
## <endpoint>`` in a working directory of its own. This test hands it ITS OWN
## binary as that image, and a copy started that way runs the production
## ``runDevDaemonForeground`` (see ``serveAsImage``), so every case below
## drives the real start-up, lock, dispatch, store and shutdown code without
## a ``repro`` build. ``tests/integration/t_store_daemon_m66_dev.nim`` covers
## the same daemon through the built ``repro`` CLI.
##
## WHAT IS ASSERTED, by the daemon's documented behaviour:
##
## * a started daemon reports its status, publishes a status file named after
##   its endpoint in the runtime directory, holds its store's lock, and a
##   relative store root or endpoint is anchored to the caller's directory;
## * a realize answers ``realized`` then ``already-realized`` and roots the
##   prefix per user, holder and root; releasing a root drops only that root;
## * a tarball realize is rooted the same way, publishes the holder's tool
##   identities under that root and reports the receipt's realization hash;
## * a request naming another store root, or a tarball request carrying a
##   relative closure manifest, is refused by name;
## * a frame with the wrong magic or protocol version, a first frame that is
##   not ``Hello``, a ``Hello`` of another version and an unsupported message
##   are each answered with an error naming the problem;
## * a second daemon on the same store root is refused while the first holds
##   the lock, and one on an endpoint another store root serves exits 2
##   without touching it;
## * shutdown stops the daemon and removes its endpoint, status file and
##   lockfile;
## * the client refuses a daemon that answers ``Hello`` with an error, with
##   another frame, with another profile or with another version, and sends a
##   Nix realize as Nix and a tarball realize as tarball;
## * with no daemon at the endpoint the synthetic realize falls back to a
##   direct, rooted realize.
##
## MOCK POLICY: the daemon under test is the production one. The fake
## daemons that answer the client are forked copies of this test serving
## scripted frames through the production frame codec; they stand for a
## daemon that does not speak the protocol, which is exactly what the client
## must refuse. Linux and macOS only: the self-spawn arm is POSIX ``fork`` +
## ``execv``.

import std/[os, strutils, tempfiles, unittest]

import repro_test_support/reasoned_skip

when defined(posix):
  import std/[osproc, posix]
  import repro_core/ambient_execution
  import repro_core/codec
  import repro_interface_artifacts
  import repro_local_store
  import repro_store_daemon
  import repro_tool_profiles

  const RealizationA =
    "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

  proc serveAsImage(): int =
    ## This binary run as the store daemon image: ``store serve --dev
    ## --store-root <root> --endpoint <endpoint>``, the command line
    ## ``repro store serve`` documents and ``startDevDaemon`` spawns.
    var config: DevDaemonConfig
    let args = commandLineParams()
    for i in 0 ..< args.len - 1:
      if args[i] == "--store-root":
        config.storeRoot = args[i + 1]
      elif args[i] == "--endpoint":
        config.endpoint = args[i + 1]
    runDevDaemonForeground(config)

  if paramCount() >= 2 and paramStr(1) == "store" and paramStr(2) == "serve":
    quit(serveAsImage())

  type
    Scratch = object
      dir: string            ## short, under /tmp, so endpoints fit sun_path
      runtime: string        ## XDG_RUNTIME_DIR for the case
      store: string
      endpoint: string
      saved: seq[(string, bool, string)]
      endpoints: seq[string] ## daemons to stop at the end
      children: seq[Pid]     ## forked helpers to kill at the end

  proc newScratch(): Scratch =
    result.dir = createTempDir("rsdd-", "", "/tmp")
    result.runtime = result.dir / "run"
    createDir(result.runtime)
    discard chmod(result.runtime.cstring, Mode(0o700))
    result.store = result.dir / "store"
    result.endpoint = result.runtime / "d.sock"
    for name in ["XDG_RUNTIME_DIR", "REPROSTORED_ENDPOINT"]:
      result.saved.add((name, existsEnv(name), getEnv(name)))
    putEnv("XDG_RUNTIME_DIR", result.runtime)
    delEnv("REPROSTORED_ENDPOINT")

  proc waitUntil(cond: proc (): bool; seconds = 15.0): bool =
    ## Poll ``cond`` until it holds or ``seconds`` pass. A bound on how long
    ## a daemon may take to react, not a measurement: every case that uses
    ## it passes in milliseconds.
    for _ in 0 ..< int(seconds * 40):
      if cond():
        return true
      sleep(25)
    cond()

  proc dispose(s: var Scratch) =
    for item in s.endpoints:
      let endpoint = item
      try:
        if queryDevStatus(endpoint).running:
          stopDevDaemon(endpoint)
          discard waitUntil(proc (): bool =
            not queryDevStatus(endpoint).running)
      except CatchableError:
        discard
    for pid in s.children:
      discard kill(pid, SIGKILL)
      var status: cint
      discard waitpid(pid, status, 0)
    for (name, wasSet, value) in s.saved:
      if wasSet: putEnv(name, value) else: delEnv(name)
    try: removeDir(s.dir) except OSError: discard

  proc start(s: var Scratch; endpoint, store: string): StoreDaemonStatus =
    s.endpoints.add(endpoint)
    startDevDaemon(getAppFilename(),
      DevDaemonConfig(endpoint: endpoint, storeRoot: store))

  proc start(s: var Scratch): StoreDaemonStatus =
    s.start(s.endpoint, s.store)

  proc syntheticReq(s: Scratch; holder, root: string;
                    store = ""): SyntheticRealizeRequest =
    SyntheticRealizeRequest(
      storeRoot: if store.len > 0: store else: s.store,
      realizationIdHex: RealizationA, packageName: "shared-synthetic",
      version: "1.0.0", payload: "shared payload\n", holderId: holder,
      rootId: root)

  proc errorOf(body: proc ()): string =
    ## The message ``body`` raised with, or "" when it returned.
    try:
      body()
    except CatchableError as err:
      return err.msg
    ""

  proc rootIds(store: string): seq[string] =
    var opened = openStore(store)
    defer: opened.close()
    for row in opened.listRoots():
      result.add(row.rootId)

  proc tarballFixture(root: string): tuple[url, sha256: string] =
    ## A one-tool ``tar.gz`` served from a ``file://`` URL: ``rsdd-tool-1.0/
    ## bin/rsdd-tool``. ``tar`` is the host's: the archive is test input, not
    ## a product action.
    let payload = root / "payload" / "rsdd-tool-1.0" / "bin"
    createDir(payload)
    writeFile(payload / "rsdd-tool", "#!/bin/sh\necho rsdd-tool\n")
    setFilePermissions(payload / "rsdd-tool", {fpUserRead, fpUserWrite,
      fpUserExec, fpGroupRead, fpGroupExec, fpOthersRead, fpOthersExec})
    let archive = root / "rsdd-tool-1.0.tar.gz"
    let tar = uncontrolledExecCmdEx(quoteShellCommand([
      uncontrolledFindExe("tar"), "-czf", archive, "-C", root / "payload",
      "rsdd-tool-1.0"]))
    doAssert tar.exitCode == 0, "tar failed: " & tar.output
    ("file://" & archive, fileSha256Hex(archive))

  proc tarballUse(url, sha256: string): InterfaceToolUse =
    result = InterfaceToolUse(rawConstraint: "rsdd-tool",
      packageSelector: "rsdd-tool@1.0", executableName: "rsdd-tool",
      location: SourceLocation(file: "fixture", line: 1))
    result.tarballProvisioning = @[InterfaceTarballProvisioning(
      packageName: "rsdd-tool", url: url, sha256: "sha256:" & sha256,
      archiveType: "tar.gz", executablePath: "bin/rsdd-tool",
      stripComponents: 1, packageId: "rsdd-tool@1.0",
      lockIdentity: "sha256:" & sha256,
      location: SourceLocation(file: "fixture", line: 2))]

  # --- raw frames, built here from the documented layout, not the codec ----

  proc rawFrame(magic: string; version, kind: uint16;
                body: openArray[byte]): string =
    ## ``magic`` (4 bytes), version (u16 LE), kind (u16 LE), body length
    ## (u32 LE), body.
    var bytes: seq[byte]
    for ch in magic: bytes.add(byte(ord(ch)))
    bytes.writeU16Le(version)
    bytes.writeU16Le(kind)
    bytes.writeU32Le(uint32(body.len))
    bytes.add(body)
    result = newString(bytes.len)
    for i, b in bytes: result[i] = char(b)

  proc helloWithVersion(version: uint16): seq[byte] =
    result.writeU16Le(version)
    result.writeString("raw-client")
    result.writeU64Le(uint64(getCurrentProcessId()))

  proc exchange(endpoint, frame: string):
      tuple[kind: StoreDaemonMessageKind; body: seq[byte]] =
    ## Send one raw frame on a fresh connection and read the daemon's answer.
    var conn = connectIpc(endpoint)
    defer: conn.closeIpcConn()
    conn.sendByteString(frame)
    conn.readFrame()

  proc errorText(reply: tuple[kind: StoreDaemonMessageKind;
                              body: seq[byte]]): string =
    if reply.kind != sdkError:
      return "<" & $reply.kind & ", not an error>"
    parseErrorBody(reply.body)

  # --- forked children ------------------------------------------------------

  proc runInChild(s: var Scratch; body: proc (): string): string =
    ## Run ``body`` in a forked child and return what it reported, or
    ## ``"still running"`` when it had not finished after 10 seconds (it is
    ## then killed). A child, so a daemon that wrongly starts serving cannot
    ## hang the test.
    let report = s.dir / ("child-" & $s.children.len & ".txt")
    let pid = fork()
    doAssert pid >= 0
    if pid == 0:
      var text = ""
      try:
        text = body()
      except CatchableError as err:
        text = "raised: " & err.msg
      writeFile(report, text)
      exitnow(0)
    s.children.add(pid)
    var status: cint
    for _ in 0 ..< 400:
      if waitpid(pid, status, WNOHANG) == pid:
        return readFile(report)
      sleep(25)
    "still running"

  type FakeAnswer = enum
    faError, faWrongFrame, faWrongProfile, faWrongVersion, faRecordRequest

  proc startFake(s: var Scratch; endpoint: string; answer: FakeAnswer) =
    ## Fork a daemon of this user that answers ``Hello`` as ``answer`` says.
    ## ``faRecordRequest`` acknowledges properly, then answers the request
    ## with an error naming the request's message kind.
    var ready: array[2, cint]
    doAssert pipe(ready) == 0
    let pid = fork()
    doAssert pid >= 0
    if pid == 0:
      discard posix.close(ready[0])
      try:
        var listener = bindIpcListener(endpoint)
        var token = 'r'
        discard posix.write(ready[1], addr token, 1)
        discard posix.close(ready[1])
        while true:
          var conn = listener.acceptIpc()
          try:
            discard conn.readFrame()
            case answer
            of faError:
              conn.writeFrame(sdkError, errorBody("fake daemon says go away"))
            of faWrongFrame:
              conn.writeFrame(sdkStatusResponse,
                statusBody(StoreDaemonStatus(running: true)))
            of faWrongProfile:
              conn.writeFrame(sdkHelloAck,
                helloAckBody("production-store", "/fake/store", 1))
            of faWrongVersion:
              var body: seq[byte]
              body.writeU16Le(StoreDaemonProtocolVersion - 1)
              body.writeString(StoreDaemonProfileDev)
              body.writeString("/fake/store")
              body.writeString(StoreDaemonCapabilities)
              body.writeU64Le(1'u64)
              conn.writeFrame(sdkHelloAck, body)
            of faRecordRequest:
              conn.writeFrame(sdkHelloAck,
                helloAckBody(StoreDaemonProfileDev, "/fake/store", 1))
              let request = conn.readFrame()
              conn.writeFrame(sdkError,
                errorBody("fake daemon received " & $request.kind))
          except CatchableError:
            discard
          conn.closeIpcConn()
      except CatchableError as err:
        stderr.writeLine("fake daemon failed: " & err.msg)
      exitnow(0)
    discard posix.close(ready[1])
    var token: char
    let n = posix.read(ready[0], addr token, 1)
    discard posix.close(ready[0])
    s.children.add(pid)
    doAssert n == 1, "the fake daemon never listened on " & endpoint

suite "the development store daemon serves its protocol":
  when defined(posix):
    test "a started daemon reports itself, its status file and its lock":
      var s = newScratch()
      defer: s.dispose()
      let status = s.start()
      check status.running
      check status.protocolVersion == StoreDaemonProtocolVersion
      check status.daemonProfile == StoreDaemonProfileDev
      check status.endpoint == s.endpoint
      check status.storeRoot == s.store
      check status.pid > 0 and status.pid != int64(getCurrentProcessId())
      check status.realizedPrefixCount == 0
      check status.rootCount == 0
      check status.pendingRealizationCount == 0
      # The status file: the endpoint's name with `.status`, in the runtime
      # directory (XDG_RUNTIME_DIR here).
      let statusFile = s.runtime / "d.sock.status"
      check fileExists(statusFile)
      if fileExists(statusFile):
        let text = readFile(statusFile)
        check ("profile=" & StoreDaemonProfileDev & "\n") in text
        check ("endpoint=" & s.endpoint & "\n") in text
        check ("storeRoot=" & s.store & "\n") in text
        check ("pid=" & $status.pid & "\n") in text
      # The store's lock, naming the daemon that holds it.
      check fileExists(devDaemonLockPath(s.store))
      if fileExists(devDaemonLockPath(s.store)):
        check ("pid=" & $status.pid & "\n") in
          readFile(devDaemonLockPath(s.store))
      # Starting it again for the same root returns the running daemon.
      check s.start().pid == status.pid

    test "a relative store root and endpoint are anchored to the caller's directory":
      var s = newScratch()
      defer: s.dispose()
      let saved = getCurrentDir()
      setCurrentDir(s.dir)
      try:
        s.endpoints.add(s.dir / "run" / "rel.sock")
        let status = startDevDaemon(getAppFilename(),
          DevDaemonConfig(endpoint: "run" / "rel.sock",
            storeRoot: "rel-store"))
        check status.running
        check status.storeRoot == s.dir / "rel-store"
        check status.endpoint == s.dir / "run" / "rel.sock"
        check dirExists(s.dir / "rel-store")
      finally:
        setCurrentDir(saved)

    test "realize, realize again, then release one root":
      var s = newScratch()
      defer: s.dispose()
      discard s.start()
      let first = realizeSyntheticViaDaemon(s.syntheticReq("holder-a",
        "root-a"), s.endpoint)
      check first.status == "realized"
      check first.writerMode == "daemon"
      check first.installMethod == "synthetic"
      check first.realizationHashHex == RealizationA
      check first.rootId == "dev/" & $currentUid() & "/holder-a/root-a"
      check first.selectedStorePath == first.realizedPrefixPath
      check first.realizedPrefixPath.startsWith(s.store)
      check readFile(first.realizedPrefixPath / "bin" / "tool") ==
        "shared payload\n"
      let second = realizeSyntheticViaDaemon(s.syntheticReq("holder-b",
        "root-b"), s.endpoint)
      check second.status == "already-realized"
      check second.realizedPrefixPath == first.realizedPrefixPath
      check second.rootId == "dev/" & $currentUid() & "/holder-b/root-b"
      # One prefix, held by two roots, nothing in flight.
      let after = queryDevStatus(s.endpoint)
      check after.realizedPrefixCount == 1
      check after.rootCount == 2
      check after.pendingRealizationCount == 0
      # Releasing holder-a's root leaves holder-b's.
      releaseDevRoot("holder-a", "root-a", s.endpoint)
      check queryDevStatus(s.endpoint).rootCount == 1
      check rootIds(s.store) == @[second.rootId]

    test "a request for another store root is refused by name":
      var s = newScratch()
      defer: s.dispose()
      discard s.start()
      let other = s.dir / "other-store"
      check "request store root does not match daemon store root" in
        errorOf(proc () =
        discard realizeSyntheticViaDaemon(
          s.syntheticReq("holder", "root", store = other), s.endpoint))
      let external = StoreDaemonExternalRealizeRequest(storeRoot: other,
        holderId: "holder", rootId: "root", packageSelector: "tool",
        executableName: "tool", declaredExecutablePath: "bin/tool")
      check "request store root does not match daemon store root" in
        errorOf(proc () =
        discard realizeTarballViaDaemon(external, s.endpoint))
      check "request store root does not match daemon store root" in
        errorOf(proc () = discard realizeNixViaDaemon(external, s.endpoint))
      check not dirExists(other)

    test "a tarball request with a relative closure manifest is refused by name":
      var s = newScratch()
      defer: s.dispose()
      discard s.start()
      let req = StoreDaemonExternalRealizeRequest(storeRoot: s.store,
        holderId: "holder", rootId: "root", packageSelector: "tool",
        executableName: "tool", declaredExecutablePath: "bin/tool",
        tarballUrl: "file://" & s.dir / "absent.tar.gz",
        tarballSha256: "sha256:" & repeat("ab", 32), archiveType: "tar.gz",
        closureManifest: "closure.manifest")
      let refusal = errorOf(proc () =
        discard realizeTarballViaDaemon(req, s.endpoint))
      check "relative closureManifest" in refusal
      check "closure.manifest" in refusal

    test "a tarball realize is rooted and reported with its realization hash":
      var s = newScratch()
      defer: s.dispose()
      discard s.start()
      let fixture = tarballFixture(s.dir)
      let req = requestFromTarballUse(tarballUse(fixture.url, fixture.sha256),
        s.store, "holder-t", "root-t")
      let res = realizeTarballViaDaemon(req, s.endpoint)
      check res.status == "realized"
      check res.writerMode == "daemon"
      check res.installMethod == "tarball"
      check res.rootId == "dev/" & $currentUid() & "/holder-t/root-t"
      check res.realizedPrefixPath.startsWith(s.store / "prefixes")
      check readFile(res.realizedPrefixPath / "bin" / "rsdd-tool") ==
        "#!/bin/sh\necho rsdd-tool\n"
      # The hash is the receipt's, as 64 lowercase hex characters.
      let receipt = readReceiptFile(res.realizedPrefixPath / ReceiptFileName)
      var expected = ""
      for b in receipt.realizationHash:
        expected.add(toHex(int(b), 2).toLowerAscii())
      check res.realizationHashHex == expected
      check res.realizationHashHex.len == 64
      # The holder's tool identities are published under its scoped root.
      check res.profileArtifactPath ==
        s.store / "profile-roots" / res.rootId / "tarball-tool-identities.rbtp"
      check fileExists(res.profileArtifactPath)
      let after = queryDevStatus(s.endpoint)
      check after.realizedPrefixCount == 1
      check after.rootCount == 1
      check after.pendingRealizationCount == 0

    test "malformed frames are answered with an error naming the problem":
      var s = newScratch()
      defer: s.dispose()
      let status = s.start()
      let hello = helloWithVersion(StoreDaemonProtocolVersion)
      check "bad store-daemon frame magic" in errorText(exchange(s.endpoint,
        rawFrame("XXXX", StoreDaemonProtocolVersion, uint16(ord(sdkHello)),
          hello)))
      check ("unsupported store-daemon protocol version: " &
        $(StoreDaemonProtocolVersion - 1)) in errorText(exchange(s.endpoint,
          rawFrame("RBSD", StoreDaemonProtocolVersion - 1,
            uint16(ord(sdkHello)), hello)))
      check "expected Hello" in errorText(exchange(s.endpoint,
        rawFrame("RBSD", StoreDaemonProtocolVersion, uint16(ord(sdkStatus)),
          newSeq[byte]())))
      check "unsupported protocol version: 1" in errorText(exchange(
        s.endpoint, rawFrame("RBSD", StoreDaemonProtocolVersion,
          uint16(ord(sdkHello)), helloWithVersion(1))))
      # A proper Hello is acknowledged with the daemon's own identity.
      let ack = exchange(s.endpoint, rawFrame("RBSD",
        StoreDaemonProtocolVersion, uint16(ord(sdkHello)), hello))
      check ack.kind == sdkHelloAck
      if ack.kind == sdkHelloAck:
        let parsed = parseHelloAck(ack.body)
        check parsed.version == StoreDaemonProtocolVersion
        check parsed.profile == StoreDaemonProfileDev
        check parsed.storeRoot == s.store
        check parsed.capabilities == StoreDaemonCapabilities
        check parsed.pid == status.pid
      # After the handshake, a message the daemon does not serve.
      var conn = connectIpc(s.endpoint)
      defer: conn.closeIpcConn()
      conn.writeFrame(sdkHello, helloBody("raw-client"))
      check conn.readFrame().kind == sdkHelloAck
      conn.writeFrame(sdkHelloAck)
      let unsupported = errorText(conn.readFrame())
      check "unsupported store-daemon message" in unsupported
      check $sdkHelloAck in unsupported
      # And the daemon still serves after all of it.
      check queryDevStatus(s.endpoint).running

    test "a second daemon on the same store root is refused while the first holds it":
      var s = newScratch()
      defer: s.dispose()
      let first = s.start()
      let second = s.runInChild(proc (): string =
        "returned " & $runDevDaemonForeground(DevDaemonConfig(
          endpoint: s.runtime / "second.sock", storeRoot: s.store)))
      check "daemon lock held by a live reprostored --dev" in second
      check ("pid=" & $first.pid) in second
      check not fileExists(s.runtime / "second.sock")
      check queryDevStatus(s.endpoint).pid == first.pid

    test "a daemon for another store root leaves a served endpoint alone":
      var s = newScratch()
      defer: s.dispose()
      let first = s.start()
      let other = s.dir / "other-store"
      check s.runInChild(proc (): string =
        "returned " & $runDevDaemonForeground(DevDaemonConfig(
          endpoint: s.endpoint, storeRoot: other))) == "returned 2"
      let still = queryDevStatus(s.endpoint)
      check still.running
      check still.pid == first.pid
      check still.storeRoot == s.store
      # startDevDaemon refuses it too, naming the root that is served.
      let refusal = errorOf(proc () =
        discard startDevDaemon(getAppFilename(),
          DevDaemonConfig(endpoint: s.endpoint, storeRoot: other)))
      check ("already running with store root " & s.store) in refusal

    test "shutdown stops the daemon and removes its endpoint, status file and lock":
      var s = newScratch()
      defer: s.dispose()
      discard s.start()
      let statusFile = s.runtime / "d.sock.status"
      check fileExists(statusFile)
      stopDevDaemon(s.endpoint)
      check waitUntil(proc (): bool =
        not fileExists(s.endpoint) and not fileExists(statusFile) and
          not fileExists(devDaemonLockPath(s.store)))
      check not queryDevStatus(s.endpoint).running
      check not fileExists(s.endpoint)
      check not fileExists(statusFile)
      check not fileExists(devDaemonLockPath(s.store))
  else:
    test "the dev daemon cases are POSIX-only":
      skip("the dev daemon's self-spawn under test is the POSIX arm")

suite "the dev store daemon client holds the daemon to the protocol":
  when defined(posix):
    test "a daemon that answers Hello wrongly is refused":
      var s = newScratch()
      defer: s.dispose()
      let refusedWith = proc (answer: FakeAnswer): string =
        let endpoint = s.runtime / ("fake-" & $ord(answer) & ".sock")
        s.startFake(endpoint, answer)
        errorOf(proc () =
          var conn = connectDevDaemon(endpoint)
          conn.closeIpcConn())
      check refusedWith(faError) == "fake daemon says go away"
      check "unexpected hello frame" in refusedWith(faWrongFrame)
      check "incompatible store daemon" in refusedWith(faWrongProfile)
      check "incompatible store daemon" in refusedWith(faWrongVersion)
      # The handshake the fakes got wrong is the one the client accepts.
      let good = s.runtime / "fake-good.sock"
      s.startFake(good, faRecordRequest)
      check errorOf(proc () =
        var conn = connectDevDaemon(good)
        conn.closeIpcConn()) == ""

    test "a nix realize is sent as nix and a tarball realize as tarball":
      var s = newScratch()
      defer: s.dispose()
      let endpoint = s.runtime / "fake-record.sock"
      s.startFake(endpoint, faRecordRequest)
      let req = StoreDaemonExternalRealizeRequest(storeRoot: s.store,
        packageSelector: "tool")
      check errorOf(proc () = discard realizeNixViaDaemon(req, endpoint)) ==
        "fake daemon received " & $sdkNixRealize
      check errorOf(proc () =
        discard realizeTarballViaDaemon(req, endpoint)) ==
          "fake daemon received " & $sdkTarballRealize
      check errorOf(proc () =
        releaseDevRoot("holder", "root", endpoint)) ==
          "fake daemon received " & $sdkReleaseRoot

    test "with no daemon the synthetic realize falls back to a direct, rooted one":
      var s = newScratch()
      defer: s.dispose()
      let absent = s.runtime / "absent.sock"
      let first = realizeSyntheticWithFallback(s.syntheticReq("holder-a",
        "root-a"), absent)
      check first.status == "realized"
      check first.writerMode == "direct"
      check readFile(first.realizedPrefixPath / "bin" / "tool") ==
        "shared payload\n"
      let again = realizeSyntheticWithFallback(s.syntheticReq("holder-b",
        "root-b"), absent)
      check again.status == "already-realized"
      check again.realizedPrefixPath == first.realizedPrefixPath
      check rootIds(s.store).len == 2
      check first.rootId in rootIds(s.store)
      check again.rootId in rootIds(s.store)

    test "a running daemon is used, and shut down, through the client":
      var s = newScratch()
      defer: s.dispose()
      discard s.start()
      let res = realizeSyntheticWithFallback(s.syntheticReq("holder",
        "root"), s.endpoint)
      check res.writerMode == "daemon"
      check errorOf(proc () = requestDevShutdown(s.endpoint)) == ""
      check waitUntil(proc (): bool = not queryDevStatus(s.endpoint).running)
  else:
    test "the dev daemon client cases are POSIX-only":
      skip("the fake daemons are forked, which is POSIX-only")
