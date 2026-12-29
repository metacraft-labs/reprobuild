## ReproOS-Agent-Harbor-Integration M0: the channel separation of
## ``test_agent_harbor_reproos_permission_protocol`` holds over the real
## transport, not only through the in-process `Connection` handle.
##
## Real Unix domain sockets (on Windows, the named pipes of spec §"The
## Windows transport"), real peer-credential checks and the real frame
## codec. The Windows refusals of foreign peers are
## `tests/windows/windows_agent_protocol_peer_identity.nim`. Nothing is mocked; the backend is an empty `Backend`
## (checkout is the only delegated operation used, and it writes a real
## directory), because the subject is the transport.

import std/[asyncdispatch, os, strutils, tables, unittest]

import cbor
import repro_agent_protocol
import repro_agent_protocol/transport
when defined(windows):
  import repro_agent_protocol/named_pipe

type DirBackend = ref object of Backend

method createCheckout(b: DirBackend; package, root: string): OpResult =
  writeFile(root / "README", package)
  if package == "huge":
    # An answer that does not fit in a frame.
    return OpResult(status: osCompleted,
                    output: repeat('x', MaxFrameBytes + 1))
  OpResult(status: osCompleted)

# Socket paths are bounded (104 bytes on macOS), so keep the directory short.
let dir =
  when defined(windows): getTempDir() / "rap-" & $getCurrentProcessId()
  else: "/tmp/rap-" & $getCurrentProcessId()
removeDir(dir)

proc call(c: HostClient; entries: openArray[CborPair]): CborItem =
  let resp = waitFor c.request(encodeDeterministic(cMap(entries)))
  if resp.len == 0: nil else: decodeItem(resp)

proc hello(c: HostClient): CborItem =
  c.call([tp("kind", cText("hello")), tp("protocol", cUInt(1)),
          tp("families", cArray([cText("checkout.v1"), cText("source.v1"),
                                 cText("generation.v1")]))])

suite "M0 — the channels are separate sockets":
  let h = newHost(DirBackend(), dir / "workspaces")
  let server = startServer(h, dir / "run")

  test "the channels are private to the user":
    when defined(windows):
      # The pipes are created first-instance under an owner-only DACL:
      # nobody, the host's own user included, can stand up a second
      # server under the same names.
      let nonce = server.providerPath.split('-')[^2]
      let dup = newHost(DirBackend(), dir / "dup-workspaces")
      expect OSError:
        discard startServer(dup, dir / "dup", pipeNonce = nonce)
      check server.providerPath.startsWith(
        "\\\\.\\pipe\\reproos-agent-" & currentUserSid() & "-")
    else:
      check getFilePermissions(dir / "run") ==
        {fpUserRead, fpUserWrite, fpUserExec}

  test "a session created on consent.sock is used on provider.sock":
    let consent = waitFor connectHost(server.consentPath)
    let provider = waitFor connectHost(server.providerPath)
    check consent.hello().field("outcome").text == "ok"
    check provider.hello().field("outcome").text == "ok"
    let created = consent.call([tp("kind", cText("session.create")),
      tp("provider", cText("agent-harbor")),
      tp("grants", cArray([cText("workspace.create:hello")]))])
    check created.field("outcome").text == "ok"
    let sid = created.field("session").text
    let secret = created.field("secret").text
    # The provider socket cannot create sessions, capture intents or
    # approve, whatever the request says.
    for kind in ["session.create", "intent.capture", "plan.approve"]:
      checkpoint kind
      let r = provider.call([tp("kind", cText(kind)),
        tp("provider", cText("x")), tp("grants", cArray([])),
        tp("session", cText(sid)), tp("text", cText("forged")),
        tp("plan", cText("00"))])
      check r.field("reason").text == "wrong-channel"
    check provider.call([tp("kind", cText("session.attach")),
      tp("session", cText(sid)), tp("secret", cText(secret))]).
      field("outcome").text == "ok"
    let intent = consent.call([tp("kind", cText("intent.capture")),
      tp("session", cText(sid)), tp("text", cText("check it out"))])
    let plan = Plan(sessionId: sid,
      intentId: asDigest(intent.field("intent"), "intent"),
      baseGeneration: "",
      operations: @[Operation(kind: okCheckoutCreate, target: "hello")],
      declaredCapabilities: @[parseGrant("workspace.create:hello")])
    let submitted = provider.call([tp("kind", cText("plan.submit")),
                                   tp("plan", encodePlanItem(plan))])
    check submitted.field("outcome").text == "ok"
    let pid = asDigest(submitted.field("plan"), "plan").hex
    let ran = provider.call([tp("kind", cText("plan.execute")),
                             tp("plan", cText(pid))])
    check ran.field("outcome").text == "ok"
    let ws = ran.field("results").elems[0].field("detail").text
    check readFile(h.workspaces[ws].root / "README") == "hello"
    # Closing the provider connection suspends the session.
    provider.close()
    for _ in 0 ..< 200:
      if h.sessionState(sid) == ssSuspended: break
      poll(10)
    check h.sessionState(sid) == ssSuspended
    consent.close()

  test "a second attachment replaces the first, and only its loss suspends":
    # Spec §"Session states": a session has at most one attachment; a
    # connection that proves the secret replaces the attached one, which
    # the host closes, and the close of a replaced connection changes
    # nothing.
    let consent = waitFor connectHost(server.consentPath)
    check consent.hello().field("outcome").text == "ok"
    let before = systemClock()
    let created = consent.call([tp("kind", cText("session.create")),
      tp("provider", cText("agent-harbor")),
      tp("grants", cArray([cText("workspace.create:hello")]))])
    let sid = created.field("session").text
    let secret = created.field("secret").text
    # The expiry comes back with the secret, on the host's clock: 8 hours.
    let expiresAt = int64(asUInt(created.field("expiresAt"), "expiresAt"))
    check expiresAt >= before + 8 * 3600
    check expiresAt <= systemClock() + 8 * 3600
    proc attached(): HostClient =
      result = waitFor connectHost(server.providerPath)
      check result.hello().field("outcome").text == "ok"
      check result.call([tp("kind", cText("session.attach")),
        tp("session", cText(sid)), tp("secret", cText(secret))]).
        field("outcome").text == "ok"
    let a = attached()
    let b = attached()
    check h.session(sid).attachGen == 2
    # The host closed A: its next request gets no answer.
    check a.hello().isNil
    a.close()
    for _ in 0 ..< 20: poll(10)
    check h.sessionState(sid) == ssActive
    # B is served.
    let intent = consent.call([tp("kind", cText("intent.capture")),
      tp("session", cText(sid)), tp("text", cText("check it out"))])
    let plan = Plan(sessionId: sid,
      intentId: asDigest(intent.field("intent"), "intent"),
      baseGeneration: "",
      operations: @[Operation(kind: okCheckoutCreate, target: "hello")],
      declaredCapabilities: @[parseGrant("workspace.create:hello")])
    check b.call([tp("kind", cText("plan.submit")),
      tp("plan", encodePlanItem(plan))]).field("outcome").text == "ok"
    # The capture also reached B, the current attachment, as an event: a
    # frame with `kind` and no `outcome`, which the client kept aside while
    # it waited for the submission's response.
    check b.pendingEvents == 1
    let ev = decodeItem(waitFor b.receiveEvent())
    check ev.field("kind").text == "intent.captured"
    check ev.field("outcome").isNil
    check asDigest(ev.field("intent"), "intent") ==
      asDigest(intent.field("intent"), "intent")
    check ev.field("text").text == "check it out"
    # Control: closing B, the current attachment, suspends the session.
    b.close()
    for _ in 0 ..< 200:
      if h.sessionState(sid) == ssSuspended: break
      poll(10)
    check h.sessionState(sid) == ssSuspended
    consent.close()

  test "a second host for the same endpoint refuses to start":
    # Spec §"Encoding and transport": one live host per endpoint. The
    # second host refuses while the first holds host.lock, and the first
    # still answers on the sockets it created.
    let second = newHost(DirBackend(), dir / "second-workspaces")
    expect OSError:
      discard startServer(second, dir / "run")
    let c = waitFor connectHost(server.providerPath)
    check c.hello().field("outcome").text == "ok"
    c.close()
    # Control: once the first host has stopped, a host starts on the same
    # endpoint and serves.
    let otherDir = dir / "other"
    let first = startServer(newHost(DirBackend(), dir / "other-ws"), otherDir)
    first.stop()
    let next = startServer(second, otherDir)
    let d = waitFor connectHost(next.providerPath)
    check d.hello().field("outcome").text == "ok"
    d.close()
    next.stop()

  test "a consent peer the policy does not accept gets no response":
    let strictDir = dir / "strict"
    let strict = startServer(h, strictDir,
      consentPeer = proc (pid: int): bool {.gcsafe.} = false)
    let c = waitFor connectHost(strict.consentPath)
    let r = waitFor c.request(encodeDeterministic(cMap([
      tp("kind", cText("hello")), tp("protocol", cUInt(1)),
      tp("families", cArray([]))])))
    check r.len == 0
    c.close()
    # The provider socket of the same server is unaffected by that policy.
    let p = waitFor connectHost(strict.providerPath)
    check p.hello().field("outcome").text == "ok"
    p.close()
    strict.stop()

  test "a frame that is not CBOR is refused and the connection stays open":
    let c = waitFor connectHost(server.providerPath)
    check c.hello().field("outcome").text == "ok"
    let r = waitFor c.request(@[0xff'u8, 0x00])
    check decodeItem(r).field("reason").text == "malformed"
    check c.call([tp("kind", cText("session.attach")),
      tp("session", cText("s0")), tp("secret", cText("x"))]).
      field("reason").text == "session-unknown"
    c.close()

  test "answers a provider does not read are bounded, and none is lost":
    let consent = waitFor connectHost(server.consentPath)
    let provider = waitFor connectHost(server.providerPath)
    check consent.hello().field("outcome").text == "ok"
    check provider.hello().field("outcome").text == "ok"
    let big = dir / "big.bin"
    writeFile(big, "")
    let created = consent.call([tp("kind", cText("session.create")),
      tp("provider", cText("agent-harbor")),
      tp("grants", cArray([cText("context.file:" & big)]))])
    let sid = created.field("session")
    check provider.call([tp("kind", cText("session.attach")),
      tp("session", sid), tp("secret", created.field("secret"))]).
      field("outcome").text == "ok"
    let item = consent.call([tp("kind", cText("context.capture")),
      tp("session", sid), tp("path", cText(big)),
      tp("bytes", cBytes(newSeq[byte](MaxContextItemBytes)))]).field("item")
    proc fetched(): int =
      for r in h.audit.records:
        if r.kind == "fetch" and r.decision == "allowed": inc result
    # Many small requests, each for a large answer, and nothing is read.
    const asked = 24
    for i in 1 .. asked:
      waitFor provider.send(encodeDeterministic(cMap([
        tp("kind", cText("context.fetch")), tp("session", sid),
        tp("item", item), tp("requestId", cUInt(uint64(i)))])))
    for _ in 0 ..< 100: poll(5)
    # What is served is what fits the bound, and the one that passed it.
    check fetched() > 0
    check fetched() <= MaxPendingBytes div MaxContextItemBytes + 2
    # Another connection is served meanwhile.
    check consent.hello().field("outcome").text == "ok"
    # Once the provider reads, every answer arrives, in order.
    for i in 1 .. asked:
      let r = decodeItem(waitFor provider.receive())
      check r.field("outcome").text == "ok"
      check r.field("requestId").asUInt("requestId") == uint64(i)
    check fetched() == asked
    # A provider that leaves without reading ends its attachment.
    for i in 1 .. asked:
      waitFor provider.send(encodeDeterministic(cMap([
        tp("kind", cText("context.fetch")), tp("session", sid),
        tp("item", item)])))
    provider.close()
    for _ in 0 ..< 400:
      if h.sessionState(sid.text) == ssSuspended: break
      poll(10)
    check h.sessionState(sid.text) == ssSuspended
    consent.close()

  test "an answer that does not fit in a frame ends the connection":
    let consent = waitFor connectHost(server.consentPath)
    let provider = waitFor connectHost(server.providerPath)
    check consent.hello().field("outcome").text == "ok"
    check provider.hello().field("outcome").text == "ok"
    let created = consent.call([tp("kind", cText("session.create")),
      tp("provider", cText("agent-harbor")),
      tp("grants", cArray([cText("workspace.create:huge")]))])
    let sid = created.field("session").text
    check provider.call([tp("kind", cText("session.attach")),
      tp("session", cText(sid)), tp("secret", created.field("secret"))]).
      field("outcome").text == "ok"
    let intent = consent.call([tp("kind", cText("intent.capture")),
      tp("session", cText(sid)), tp("text", cText("check it out"))])
    let submitted = provider.call([tp("kind", cText("plan.submit")),
      tp("plan", encodePlanItem(Plan(sessionId: sid,
        intentId: asDigest(intent.field("intent"), "intent"),
        baseGeneration: "",
        operations: @[Operation(kind: okCheckoutCreate, target: "huge")],
        declaredCapabilities: @[parseGrant("workspace.create:huge")])))])
    # The provider waits for the answer and closes nothing itself.
    let ran = provider.request(encodeDeterministic(cMap([
      tp("kind", cText("plan.execute")),
      tp("plan", cText(asDigest(submitted.field("plan"), "plan").hex))])))
    check waitFor ran.withTimeout(10_000)
    if ran.finished:
      check ran.read.len == 0
    # Control: the plan did run, so the answer existed.
    var completed = 0
    for r in h.audit.records:
      if r.sessionId == sid and r.kind == "checkout.create" and
          r.decision == "result" and r.reason == "completed": inc completed
    check completed == 1
    for _ in 0 ..< 200:
      if h.sessionState(sid) == ssSuspended: break
      poll(10)
    check h.sessionState(sid) == ssSuspended
    provider.close()
    consent.close()

  test "answers that do not wait are bounded too":
    # `plan.cancel` is answered at once, whatever else is pending.
    let provider = waitFor connectHost(server.providerPath)
    check provider.hello().field("outcome").text == "ok"
    let cancel = encodeDeterministic(cMap([tp("kind", cText("plan.cancel")),
      tp("plan", cText(repeat("00", 32)))]))
    # A send to a closed connection fails on Windows and does not on POSIX,
    # so what tells is the end of the answers. The margin is what the
    # channel's own buffers take.
    const asked = 2 * MaxPendingBytes div PendingItemCost + 20_000
    proc flood() {.async.} =
      try:
        for _ in 1 .. asked:
          await provider.send(cancel)
      except CatchableError:
        discard
    check waitFor flood().withTimeout(60_000)
    var answered = 0
    proc readToTheEnd() {.async.} =
      while answered < asked:
        if (await provider.receive()).len == 0: return
        inc answered
    check waitFor readToTheEnd().withTimeout(60_000)
    check answered in 1 ..< asked
    # Control: other connections are served.
    let other = waitFor connectHost(server.providerPath)
    check other.hello().field("outcome").text == "ok"
    other.close()
    provider.close()

  server.stop()

removeDir(dir)
