## Campaign M17 (ReproOS-Campaign-Completion.milestones.org),
## `t_portable_record_untrusted_signature_refused`: Edge-Derived-Identities.md
## §3.5 and its rider of 2026-10-27 (§10 decision 12): "Also add the missing
## negative test, a tampered or untrusted signature on a portable record."
##
## A consumer that looks a portable record up on the remote plane
## (`lookupRemoteMemo`) uses it only when its manifest's signature verifies
## AND the signing producer key is one the consumer trusts for that cache
## (`closure_walk.fetchAndVerifyManifest` / `isTrustedSigner`; endpoints
## default to `enforceTrust`). Each refusal is a miss: the action runs.
##
## Cases, each against the same published record:
##   * control: a consumer trusting the producer's key finds it (so a miss
##     below is the refusal, not a record that was never there);
##   * a consumer trusting ANOTHER key misses;
##   * a consumer trusting no key at all misses (default-untrusted);
##   * after one byte of the stored manifest's signature is changed on the
##     server, a consumer trusting the producer misses too.
##
## Falsifiers: making `isTrustedSigner` return true turns the two untrusted
## cases red; skipping the signature check in `decodeAndVerify` turns the
## tampered case red.
##
## MOCK POLICY: none. A real `repro_binary_cache` server process, the real
## publisher and lookup the CLI wires (`portable_memo_cache`), ECDSA-signed
## manifests, real files.

import std/[net, options, os, osproc, strutils, times, unittest]

import repro_core/paths
import repro_hash
import repro_local_store

import ../src/repro_binary_cache_client
import ../src/repro_binary_cache_client/portable_memo_cache
import ../../repro_peer_cache/src/repro_peer_cache/auth as peerAuth

const ServerBinary = "build/test-bin" / addFileExt("repro_binary_cache", ExeExt)

let TmpDir = absolutePath(
  "build/test-tmp/t_portable_record_untrusted_signature_refused-" &
  $getCurrentProcessId())

proc pickPort(): int =
  var sock = newSocket()
  sock.bindAddr(Port(0), "127.0.0.1")
  let local = sock.getLocalAddr()
  sock.close()
  int(local[1])

proc waitForListener(srvProc: Process; port: int): bool =
  for _ in 0 ..< 2400:
    if not srvProc.running():
      checkpoint("server exited before listening; exit=" &
        $srvProc.peekExitCode())
      return false
    var sock: Socket
    try:
      sock = newSocket()
      sock.connect("127.0.0.1", Port(port))
      return true
    except CatchableError:
      sleep(50)
    finally:
      if not sock.isNil:
        try: sock.close() except CatchableError: discard
  false

proc stopServer(p: Process) =
  try:
    if p.peekExitCode() == -1:
      try: p.terminate() except CatchableError: discard
      let deadline = epochTime() + 5.0
      while p.peekExitCode() == -1 and epochTime() < deadline:
        sleep(20)
      if p.peekExitCode() == -1:
        try: p.kill() except CatchableError: discard
    discard p.waitForExit()
  finally:
    try: p.close() except CatchableError: discard

proc rootsOf(project: string): seq[LogicalRoot] =
  @[LogicalRoot(label: "project", path: project, kind: lrkTracked)]

let producer = peerAuth.generateKeypair()
let stranger = peerAuth.generateKeypair()

type PublicKey = typeof(producer.publicKey)

proc remoteTrusting(baseUrl: string; trusted: seq[PublicKey];
                    label: string): MemoRemote =
  MemoRemote(
    endpoints: @[SubstituteEndpoint(baseUrl: baseUrl,
      trustedSigners: trusted, priority: 30, enforceTrust: true)],
    publishEndpoint: baseUrl, keypair: producer, canPublish: true,
    scratchRoot: TmpDir / ("scratch-" & label))

proc manifestPathOf(serverRoot, entryKeyHex: string): string =
  ## Where the server keeps an entry's signed manifest
  ## (`repro_binary_cache_server/index.manifestPathFor`).
  let lower = entryKeyHex.toLowerAscii()
  serverRoot / "manifests" / lower[0 .. 1] / (lower & ".manifest")

suite "t_portable_record_untrusted_signature_refused":
  test "a portable record whose signature is untrusted or tampered is a miss":
    if dirExists(TmpDir):
      removeDir(extendedPath(TmpDir))
    createDir(TmpDir)
    defer: removeDir(extendedPath(TmpDir))
    let serverRoot = TmpDir / "server"
    let port = pickPort()
    let srv = startProcess(absolutePath(ServerBinary),
      args = @["--root=" & serverRoot, "--listen=127.0.0.1:" & $port],
      options = {poStdErrToStdOut})
    defer: stopServer(srv)
    require waitForListener(srv, port)
    let baseUrl = "http://127.0.0.1:" & $port

    # One record, produced and signed by `producer`, for a project whose
    # one input is `src/main.c`.
    let project = TmpDir / "proj"
    createDir(project / "src")
    createDir(project / "out")
    writeFile(project / "src" / "main.c", "int main;\n")
    writeFile(project / "out" / "result.txt", "built\n")
    let roots = rootsOf(project)
    let weakHex = "a1".repeat(32)
    let inputs = @[PortableInput(kind: pikRead, path: "project:src/main.c",
      digest: readIdentity(roots, project / "src" / "main.c"))]
    let pathSet = pathSetOf(inputs)
    let strong = strongForPathSet(roots, weakHex, pathSet).get()
    let outs = portableOutputs(roots, [project / "out" / "result.txt"])
    require outs.portable
    let record = newPortableMemoRecord(weakHex, inputs, strong, outs.outputs,
      ffpChecksum, elComplete, MonitoredEvidence)
    let publishing = remoteTrusting(baseUrl, @[producer.publicKey], "pub")
    let published = publishMemo(publishing, roots, record,
      withOutputs = false)
    checkpoint(published.reason)
    require published.ok

    # Control: trusting the producer, the record is found.
    let trusting = lookupRemoteMemo(
      remoteTrusting(baseUrl, @[producer.publicKey], "trusting"), roots,
      weakHex)
    checkpoint("trusting: " & trusting.reason)
    require trusting.hit.isSome
    check trusting.hit.get().strongHex == strong

    # A consumer trusting another producer's key does not use it.
    let other = lookupRemoteMemo(
      remoteTrusting(baseUrl, @[stranger.publicKey], "other"), roots,
      weakHex)
    checkpoint("other: " & other.reason)
    check other.hit.isNone

    # A consumer trusting no key trusts nobody (default-untrusted).
    let nobody = lookupRemoteMemo(
      remoteTrusting(baseUrl, newSeq[PublicKey](), "nobody"), roots, weakHex)
    checkpoint("nobody: " & nobody.reason)
    check nobody.hit.isNone

    # One byte of the stored record manifest changed: its signature no
    # longer verifies, and even the trusting consumer misses.
    let entryKeyHex = deriveCacheEntryKeyHex(memoRecordIdentity(publishing,
      weakHex, pathSetHash(pathSet), strong))
    let manifest = manifestPathOf(serverRoot, entryKeyHex)
    require fileExists(manifest)
    var bytes = readFile(manifest)
    require bytes.len > 8
    let at = bytes.len - 8
    bytes[at] = char(ord(bytes[at]) xor 0x01)
    writeFile(manifest, bytes)
    let tampered = lookupRemoteMemo(
      remoteTrusting(baseUrl, @[producer.publicKey], "tampered"), roots,
      weakHex)
    checkpoint("tampered: " & tampered.reason)
    check tampered.hit.isNone
