## Tool provisioning never quotes the credentials a URL carries.
##
## The URLs tool provisioning reaches -- an archive and its mirrors, a closure
## entry or a gem, and the binary cache a realized prefix is published to --
## may carry credentials in their userinfo
## (`https://<user>:<token>@<host>/<path>`): that is how a private mirror, gem
## server or cache is commonly reached. When a fetch or a publish fails, the
## diagnostic names the URL, because its host and path are what an operator
## has to go and check. It names them WITHOUT the userinfo. An error travels
## further than the process that raised it -- a terminal, a CI log, the build
## report -- and none of their readers needs the credential to act on it.
##
## NO MOCKS. The downloader is the real host curl that `downloadUrlToFile`
## resolves; the server is this binary re-executed as a plain HTTP/1.1
## fixture on 127.0.0.1 that serves one payload and answers 404 to anything
## else, credentials or not; the path under test is the real
## `resolveTarballTool` -> provisioning edge -> `verifiedDownload` ->
## `downloadUrlToFile`, and for the publish case a child process that
## realizes a tool with a publishing binary cache configured. No network.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
from repro_core/process_streams import drainStream
import std/[net, os, osproc, streams, strtabs, strutils, tempfiles, unittest]

import repro_interface_artifacts
import repro_tool_profiles
import repro_tool_profiles/archive_steps
import repro_core/paths
import repro_peer_cache/auth as peerAuth

const
  ServeFlag = "--serve-credentials-fixture"
  RealizeFlag = "--realize-with-a-credentialed-cache"
  PayloadRoute = "/credtool"
  FakeUser = "fixture-user-5e1c"
  FakeSecret = "fixture-secret-9b7f04d2c61a"
    ## Values no diagnostic contains by accident: either one in an error was
    ## copied there out of a URL.
  SubDelimSecret = "sub;delim,(pw)'c0ffee51"
    ## A password holding bytes RFC 3986 permits in userinfo unencoded
    ## (``; , ( ) '``) that also end a URL in running text.
  QueryToken = "query-token-5a1d7e"
  QuerySignature = "query-signature-e2b9c4"
    ## A private archive's token and a presigned URL's signature: credentials
    ## a URL carries in its query rather than in its userinfo.
  CacheEnvVars = [
    "REPRO_CACHES_CONFIG", "REPRO_BINARY_CACHE_URL",
    "REPRO_BINARY_CACHE_KEY_PATH", "REPRO_BINARY_CACHE_CERT_PATH",
    "REPRO_BINARY_CACHE_SCOPE", "REPRO_BINARY_CACHE_AUTO_CRED_DIR",
    "REPRO_CACHE_DISABLE", "REPRO_APPLY_PUBLISH"]

# ---------------------------------------------------------------------------
# The HTTP fixture: this binary, re-executed. Serves one file at
# `PayloadRoute` and 404 for anything else (a publish included), one request
# per connection, until it is killed. It never asks for credentials, so the
# userinfo a client sends changes nothing it answers.
# ---------------------------------------------------------------------------

proc serveFixture(payloadPath, portFile: string) =
  let payload = readFile(payloadPath)
  let server = newSocket()
  server.setSockOpt(OptReuseAddr, true)
  server.bindAddr(Port(0), "127.0.0.1")
  server.listen()
  let (_, port) = server.getLocalAddr()
  writeFile(portFile & ".tmp", $port.int)
  moveFile(portFile & ".tmp", portFile)
  while true:
    var client: Socket
    server.accept(client)
    try:
      let requestLine = client.recvLine(timeout = 10_000)
      var bodyLength = 0
      while true:
        let header = client.recvLine(timeout = 10_000)
        if header.len == 0 or header == "\r\n":
          break
        let colon = header.find(':')
        if colon > 0 and
            header[0 ..< colon].strip().toLowerAscii() == "content-length":
          bodyLength = parseInt(header[colon + 1 .. ^1].strip())
      # A publish's body is read to its end before the answer, so the client
      # sees the 404 rather than a connection dropped under its upload.
      if bodyLength > 0:
        discard client.recv(bodyLength, timeout = 10_000)
      let parts = requestLine.splitWhitespace()
      if parts.len >= 2 and parts[0] == "GET" and parts[1] == PayloadRoute:
        client.send("HTTP/1.1 200 OK\r\nContent-Type: " &
          "application/octet-stream\r\nContent-Length: " & $payload.len &
          "\r\nConnection: close\r\n\r\n" & payload)
      else:
        client.send("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n" &
          "Connection: close\r\n\r\n")
    except CatchableError:
      discard
    finally:
      client.close()

proc rawUse(url, sha256: string; mirrors: seq[string] = @[]): InterfaceToolUse =
  result = InterfaceToolUse(rawConstraint: "credtool",
    packageSelector: "credtool", executableName: "credtool")
  result.tarballProvisioning = @[InterfaceTarballProvisioning(
    url: url, mirrors: mirrors, sha256: sha256, archiveType: "raw",
    executablePath: "credtool" & (when defined(windows): ".exe" else: ""),
    packageId: "credtool@1.0.0", cpu: "any", os: "any",
    lockIdentity: "fixture:credtool@1.0.0:" & sha256)]

if paramCount() == 3 and paramStr(1) == ServeFlag:
  serveFixture(paramStr(2), paramStr(3))
  quit(0)

if paramCount() == 4 and paramStr(1) == RealizeFlag:
  # A host realizing a tool with the binary cache its environment names:
  # the parent reads everything this process writes.
  let profile = resolveTarballTool(rawUse(paramStr(2), paramStr(3)),
    paramStr(4))
  echo "REALIZED ", profile.resolvedExecutablePath
  quit(0)

# The loopback fixture is reached directly, never through a proxy the
# caller's environment names; a child realizer inherits this.
putEnv("NO_PROXY", "127.0.0.1")
putEnv("no_proxy", "127.0.0.1")

type Fixture = object
  root: string
  payload: string
  sha256: string
  server: Process
  hostPort: string
    ## ``127.0.0.1:<port>``: what a diagnostic must still name.
  plainBase: string
    ## ``http://127.0.0.1:<port>``.
  credentialedBase: string
    ## The same base with ``<FakeUser>:<FakeSecret>@`` as its userinfo.

proc startFixture(prefix: string): Fixture =
  result.root = createTempDir(prefix, "")
  # A nonce in the payload gives every case its own digest, so no case can
  # be satisfied from a download another case left in a shared cache.
  result.payload = result.root / "credtool-payload"
  writeFile(result.payload, "#!/bin/sh\n# " & prefix & $getCurrentProcessId() &
    "\necho credtool 1.0.0\n")
  setFilePermissions(result.payload, {fpUserRead, fpUserWrite, fpUserExec})
  result.sha256 = fileSha256Hex(result.payload)
  let portFile = result.root / "port"
  result.server = startProcess(getAppFilename(),
    args = [ServeFlag, result.payload, portFile], options = {poParentStreams})
  var waited = 0
  while not fileExists(portFile) and waited < 20_000:
    sleep(20)
    waited += 20
  doAssert fileExists(portFile), "credentials fixture server did not start"
  result.hostPort = "127.0.0.1:" & readFile(portFile).strip()
  result.plainBase = "http://" & result.hostPort
  result.credentialedBase = "http://" & FakeUser & ":" & FakeSecret & "@" &
    result.hostPort

proc stop(fixture: Fixture) =
  terminate(fixture.server)
  discard waitForExit(fixture.server)
  close(fixture.server)
  let root = extendedPath(fixture.root)
  for path in walkDirRec(root, yieldFilter = {pcFile, pcDir}):
    try:
      setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})
    except OSError:
      discard
  removeDir(root)

template checkNamedWithoutCredentials(text, location: string) =
  ## ``text`` still names ``location`` -- the host and path a reader acts
  ## on -- and holds no byte of the userinfo the URL carried.
  check text.len > 0
  check location in text
  check FakeSecret notin text
  check FakeUser notin text

suite "tool provisioning keeps a URL's credentials out of what it reports":

  test "a failed download names its archive URL without the credentials":
    ## A 404 makes the real curl fail with `--fail --show-error`. The error
    ## still carries the aggregate failure, curl's exit status and the URL's
    ## host and path -- everything that makes it actionable -- and nothing of
    ## the userinfo the URL was given with.
    let fixture = startFixture("cred-download-")
    defer: stop(fixture)
    let missing = fixture.credentialedBase & "/no-such-archive"
    var raised = ""
    try:
      discard resolveTarballTool(rawUse(missing, fixture.sha256),
        fixture.root / "store")
    except CatchableError as err:
      raised = err.msg
    check "all tarball archive URLs failed" in raised
    check "exit 22" in raised
    checkNamedWithoutCredentials(raised, fixture.hostPort & "/no-such-archive")

  test "a digest mismatch and a failed mirror name neither URL's credentials":
    ## The primary URL serves bytes that are not the pinned ones and the
    ## mirror serves none: both are reported, the mismatch as the structured
    ## failure it is, and neither with its userinfo.
    let fixture = startFixture("cred-mirror-")
    defer: stop(fixture)
    let primary = fixture.credentialedBase & PayloadRoute
    let mirror = fixture.credentialedBase & "/no-such-mirror-archive"
    var raised = ""
    var structured = false
    try:
      discard resolveTarballTool(rawUse(primary, repeat('0', 64), @[mirror]),
        fixture.root / "store")
    except EBuiltinDigestMismatch as err:
      structured = true
      raised = err.msg
    except CatchableError as err:
      raised = err.msg
    check structured
    check "mismatch" in raised
    check (fixture.hostPort & "/no-such-mirror-archive") in raised
    checkNamedWithoutCredentials(raised, fixture.hostPort & PayloadRoute)

  test "a missing file URL is named without its credentials":
    ## The downloader's other branch: a `file://` URL is copied, not fetched,
    ## and its refusal names the URL too.
    let root = createTempDir("cred-file-", "")
    defer: removeDir(root)
    let missing = root / "no-such-archive"
    let url = "file://" & FakeUser & ":" & FakeSecret & "@" & missing
    var raised = ""
    try:
      discard resolveTarballTool(rawUse(url, repeat('0', 64)), root / "store")
    except CatchableError as err:
      raised = err.msg
    check "all tarball archive URLs failed" in raised
    checkNamedWithoutCredentials(raised, missing)

  test "a password holding sub-delims is redacted whole":
    ## `;`, `,`, `(`, `)` and `'` are legal in a password and also end a URL
    ## quoted in prose: the password still goes whole, the host and path stay.
    let fixture = startFixture("cred-subdelim-")
    defer: stop(fixture)
    let missing = "http://" & FakeUser & ":" & SubDelimSecret & "@" &
      fixture.hostPort & "/no-such-archive"
    var raised = ""
    try:
      discard resolveTarballTool(rawUse(missing, fixture.sha256),
        fixture.root / "store")
    except CatchableError as err:
      raised = err.msg
    check "all tarball archive URLs failed" in raised
    check "c0ffee51" notin raised
    check "delim" notin raised
    checkNamedWithoutCredentials(raised, fixture.hostPort & "/no-such-archive")

  test "a token in the query is redacted and its name kept":
    ## A private archive's `private_token` and a presigned URL's signature
    ## travel in the query: their values go, their names and the path stay.
    let fixture = startFixture("cred-query-")
    defer: stop(fixture)
    let missing = fixture.plainBase & "/no-such-archive?private_token=" &
      QueryToken & "&X-Amz-Signature=" & QuerySignature
    var raised = ""
    try:
      discard resolveTarballTool(rawUse(missing, fixture.sha256),
        fixture.root / "store")
    except CatchableError as err:
      raised = err.msg
    check "all tarball archive URLs failed" in raised
    check (fixture.hostPort & "/no-such-archive?private_token=") in raised
    check "X-Amz-Signature=" in raised
    check QueryToken notin raised
    check QuerySignature notin raised

  test "the receipt sealed into the prefix records URLs without credentials":
    ## The receipt is sealed into the prefix and published to the shared
    ## cache with it, and the profile reports the same URLs: both name the
    ## archive and its mirror by host and path only.
    let fixture = startFixture("cred-receipt-")
    defer: stop(fixture)
    let primary = fixture.credentialedBase & PayloadRoute
    let mirror = fixture.credentialedBase & "/mirror-archive?private_token=" &
      QueryToken
    let profile = resolveTarballTool(rawUse(primary, fixture.sha256, @[mirror]),
      fixture.root / "store")
    let receiptPath = profile.selectedStorePath /
      ".reprobuild-tarball-receipt.json"
    check fileExists(receiptPath)
    let receipt = readFile(receiptPath)
    checkpoint("receipt:\n" & receipt)
    checkNamedWithoutCredentials(receipt, fixture.hostPort & PayloadRoute)
    check (fixture.hostPort & "/mirror-archive?private_token=") in receipt
    check QueryToken notin receipt
    let reported = profile.tarballUrl & "\n" & profile.tarballSelectedUrl &
      "\n" & profile.tarballMirrors.join("\n")
    checkNamedWithoutCredentials(reported, fixture.hostPort & PayloadRoute)
    check QueryToken notin reported

  test "a failed publish names the binary cache without its credentials":
    ## A host holding the publish key realizes a tool and publishes it to the
    ## cache `REPRO_BINARY_CACHE_URL` names, a URL with credentials. The
    ## fixture refuses the publish; the warning that says so names the cache
    ## by host and port, and the realization itself still succeeds.
    let fixture = startFixture("cred-publish-")
    defer: stop(fixture)
    let keys = fixture.root / "producer"
    createDir(keys)
    let keyPath = keys / "producer.key"
    let certPath = keys / "producer.cert"
    discard peerAuth.loadOrGenerateKeypair(certPath, keyPath)
    let env = newStringTable(modeCaseSensitive)
    for key, value in envPairs():
      if key notin CacheEnvVars:
        env[key] = value
    env["REPRO_BINARY_CACHE_URL"] = fixture.credentialedBase
    env["REPRO_BINARY_CACHE_KEY_PATH"] = keyPath
    env["REPRO_BINARY_CACHE_CERT_PATH"] = certPath
    let process = startProcess(getAppFilename(),
      args = [RealizeFlag, fixture.plainBase & PayloadRoute, fixture.sha256,
        fixture.root / "store"],
      env = env, options = {poStdErrToStdOut})
    let output = drainStream(process.outputStream)
    let exitCode = waitForExit(process)
    close(process)
    checkpoint("realizer output:\n" & output)
    check exitCode == 0
    check "REALIZED " in output
    check "repro cache: warning: publishing " in output
    checkNamedWithoutCredentials(output, fixture.hostPort)
