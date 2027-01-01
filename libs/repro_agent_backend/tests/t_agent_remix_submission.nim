## A `remix.submit` operation sends exactly the approved release to exactly
## the registry its plan names, or nothing (`ReproOS-Agent-Integration-Protocol.md`
## §"Remix operations"; ReproOS-Agent-Harbor-Integration M5).
##
## Real: the host with its plan check and approvals, the backend, the signed
## releases, and the registry development double behind loopback HTTP. The
## staged change is written with the staging library, without the build that
## precedes it in the product; the change-to-Remix end-to-end test has that
## part. `Listener` is a real HTTP server that gives one fixed answer and
## counts what reached it, for the answers the double never gives.

import std/[atomics, net, os, sets, strutils, tables, tempfiles, times,
            unittest]
from std/asyncdispatch import hasPendingOperations, poll

import repro_agent_protocol
import repro_agent_backend
import repro_remix
import repro_remix_registry
import repro_remix_registry/submission
import repro_peer_cache/auth as peerAuth

const
  PatchText = "--- a/x\n+++ b/x\n@@ -1 +1 @@\n-a\n+b\n"
  OtherPatch = "--- a/x\n+++ b/x\n@@ -1 +1 @@\n-a\n+c\n"
  Capabilities = @["remix.publish:marketplace", "credentials.use:remix-1"]

type
  Listener = object
    socket: Socket
    port: int
    answers: seq[string]
      ## The answer to each request in turn, the last one for all others.
      ## "" is none: the connection is kept open and silent.
    requests: Atomic[int]
    stopping: Atomic[bool]
    thread: Thread[ptr Listener]

  Fixture = object
    root: string
    backend: ReprobuildBackend
    host: Host
    consent, provider: Connection
    session: string
    intent: Intent
    draft: string

proc serve(l: ptr Listener) {.thread.} =
  var silent: seq[Socket]
  while true:
    var c: Socket
    l.socket.accept(c)
    if l.stopping.load:
      c.close()
      break
    try:
      let first = c.recvLine(timeout = 5000)
      if first.len == 0:
        c.close()
        continue
      let answer = l.answers[min(l.requests.load, l.answers.high)]
      l.requests.atomicInc
      var length = 0
      while true:
        let line = c.recvLine(timeout = 5000)
        if line in ["", "\r\n"]: break
        if line.toLowerAscii.startsWith("content-length:"):
          length = parseInt(line.split(':')[1].strip)
      if length > 0: discard c.recv(length, timeout = 5000)
      if answer.len == 0:
        silent.add c
        continue
      c.send(answer)
    except CatchableError: discard
    c.close()
  for c in silent: c.close()

proc http(status: string; headers = ""): string =
  "HTTP/1.1 " & status & "\r\n" & headers &
    "Content-Length: 0\r\nConnection: close\r\n\r\n"

proc start(l: var Listener; answers: varargs[string]) =
  l.answers = @answers
  l.socket = newSocket()
  l.socket.setSockOpt(OptReuseAddr, true)
  l.socket.bindAddr(Port(0), "127.0.0.1")
  l.socket.listen()
  l.port = int(l.socket.getLocalAddr()[1])
  createThread(l.thread, serve, addr l)

proc stop(l: var Listener) =
  l.stopping.store(true)
  try:
    let c = dial("127.0.0.1", Port(l.port))
    c.close()
  except OSError: discard
  joinThread(l.thread)
  l.socket.close()

proc base(l: Listener): string = "http://127.0.0.1:" & $l.port

proc op(kind: OperationKind; target: string;
        args: openArray[(string, string)]): Operation =
  result = Operation(kind: kind, target: target)
  # Arguments are in the order of their names.
  for (n, v) in args:
    var at = 0
    while at < result.args.len and result.args[at].name < n: inc at
    result.args.insert(OpArg(name: n, value: v), at)

proc stageDraft(f: var Fixture; workspace: string;
                parents: seq[Digest32] = @[]; patch = PatchText): string =
  ## What staging leaves behind for a change made in `workspace`.
  var id: Digest32
  id[0] = 1
  let m = draftManifest(
    OwnershipRecord(recipeName: "greeter", catalogRoot: "/recipes",
      recipeTreeDigest: repeat("0a", 32)),
    InterfaceIdentity(fingerprint: id, artifactDigest: id), patch,
    "Greet.", "x86_64-linux", @[], keyIdOf(f.backend.remixKey), parents)
  let (rid, path) = writeOverlay(f.backend.overlayRoot, m, patch,
                                 f.backend.remixKey)
  result = toHex(rid)
  f.backend.staged[result] = StagedChange(package: "greeter",
    patch: patch, releaseId: rid, manifestPath: path,
    catalogRoot: "/recipes", workspaceRoots: @[workspace])

proc newFixture(): Fixture =
  result.root = createTempDir("remix-submission-", "")
  let b = newReprobuildBackend("", result.root / "store", @["/recipes"],
                               result.root / "preview")
  b.overlayRoot = result.root / "overlays"
  b.remixKey = generateKeypair()
  b.catalogSources["/recipes"] = CatalogSource(workspace: "reprobuild-packages",
    remote: "https://github.com/metacraft-labs/reprobuild-packages",
    revision: "0123456789abcdef0123456789abcdef01234567")
  result.backend = b
  result.host = newHost(b, result.root / "workspaces",
                        auditPath = result.root / "audit.log")
  result.consent = newConnection(chConsent)
  discard result.host.hello(result.consent, ProtocolVersion,
                            {low(Family) .. high(Family)})
  let (sid, secret) = result.host.createSession(result.consent, "agent-harbor",
    @[parseGrant("remix.publish:private")])
  result.session = sid
  result.provider = newConnection(chProvider)
  discard result.host.hello(result.provider, ProtocolVersion,
                            {low(Family) .. high(Family)})
  result.host.attach(result.provider, sid, secret)
  result.intent = result.host.captureIntent(result.consent, sid, "publish it")
  for ws in ["w1", "w2"]:
    result.host.workspaces[ws] = Workspace(id: ws, sessionId: sid,
      package: "greeter", root: result.root / "workspaces" / ws)
  result.draft = result.stageDraft(result.root / "workspaces" / "w1")

proc close(f: Fixture) = removeDir(f.root)

proc planOf(f: Fixture; o: Operation; declared: seq[string]): PlanReceipt =
  var gs: seq[Grant]
  for d in declared: gs.add parseGrant(d)
  f.host.submitPlan(f.provider, repro_agent_protocol.Plan(sessionId: f.session,
    intentId: intentId(f.intent), operations: @[o], declaredCapabilities: gs))

proc capture(f: Fixture; name = "alice/greeter"; draft = "";
             workspace = "w1"): OpResult =
  let r = f.planOf(op(okRemixCapture, workspace,
    {"release": (if draft.len > 0: draft else: f.draft), "name": name,
     "version": "1.0.0", "license": "MIT"}), @["remix.publish:private"])
  check r.approvalRequired.len == 0
  f.host.execute(f.provider, r.planId.hex).results[0]

proc account(f: Fixture): string = toHex(Digest32(keyIdOf(f.backend.remixKey)))

proc submission(f: Fixture; release, registry: string;
                changes: openArray[(string, string)] = [];
                workspace = "w1"): Operation =
  var args = @{"release": release, "registry": registry, "account": f.account,
    "name": "alice/greeter", "version": "1.0.0", "license": "MIT",
    "credential": "remix-1"}
  for (n, v) in changes:
    for a in args.mitems:
      if a[0] == n: a[1] = v
  op(okRemixSubmit, workspace, args)

proc run(f: Fixture; o: Operation;
         meanwhile: proc () = nil): OpResult =
  ## Submit the plan, have the user accept it, and execute it; `meanwhile`
  ## happens between the last two.
  let r = f.planOf(o, Capabilities)
  check r.approvalRequired == @[0]
  let approval = f.host.approvePlan(f.consent, r.planId.hex)
  if not meanwhile.isNil: meanwhile()
  f.host.execute(f.provider, r.planId.hex, approval).results[0]

proc waitFor200(fetch: Fetch; path: string): bool =
  let deadline = epochTime() + 20
  while epochTime() < deadline:
    if fetch(path)[0] == 200: return true
    sleep(20)

suite "M5 — remix.submit":

  test "the approved release reaches the registry the plan names, byte for byte":
    var f = newFixture()
    defer: f.close()
    let logKey = generateKeypair()
    var named = startDouble(f.root / "named", logKey)
    var other = startDouble(f.root / "other", logKey)
    defer:
      named.stopDouble()
      other.stopDouble()
    for d in [named, other]:
      check submit(d.intakeBase, "release", encodeEnvelope(entrySigned(
        KeyLogEntry(operation: klGenesis, algorithm: saEcdsaP256,
          publicKey: @(f.backend.remixKey.publicKey),
          roles: {roleAuthor, roleManage}), @[f.backend.remixKey])))[0] == 202
      check httpFetch(d.readBase).waitFor200("/v1/key-log/" & f.account)
    let captured = f.capture()
    checkpoint captured.detail
    check captured.status == osCompleted
    let release = captured.release
    check release.len == 64 and release != f.draft
    for shown in ["name=alice/greeter\n", "version=1.0.0\n", "license=MIT\n",
                  "intent=\"Greet.\"\n", PatchText]:
      check shown in captured.output
    let o = f.submission(release, named.intakeBase)
    # Without the user's approval nothing runs.
    let r = f.planOf(o, Capabilities)
    expect AgentRefusal:
      discard f.host.execute(f.provider, r.planId.hex)
    check httpFetch(named.readBase)("/v1/release/" & release)[0] == 404
    # What the user is asked shows where it goes, and as whom.
    let asked = surfaceViewOf(f.host, f.session).pending
    check asked.len == 1
    check asked[0].arguments == @[o.args]
    let sent = f.run(o)
    checkpoint sent.detail
    check sent.status == osCompleted
    check httpFetch(named.readBase).waitFor200("/v1/release/" & release)
    let (_, served) = httpFetch(named.readBase)("/v1/release/" & release)
    let v = decodeAndVerify(served)
    check toHex(Digest32(v.id)) == release
    check v.manifest.remixName == "alice/greeter"
    check v.manifest.version == "1.0.0"
    check v.manifest.license == "MIT"
    check v.manifest.targets[0].original.catalogRemote ==
      "https://github.com/metacraft-labs/reprobuild-packages"
    check httpFetch(other.readBase)("/v1/release/" & release)[0] == 404

  test "what differs from the approved release is not sent":
    var f = newFixture()
    defer: f.close()
    var l: Listener
    l.start(http("202 Accepted"))
    defer: l.stop()
    let release = f.capture().release
    let zero = repeat("00", 32)
    for o in [
        f.submission(release, l.base, {"account": repeat("0b", 32)}),
        f.submission(release, l.base, {"account": zero}),
        f.submission(release, l.base, {"name": "alice/other"}),
        f.submission(release, l.base, {"version": "1.0.1"}),
        f.submission(release, l.base, {"license": "Apache-2.0"}),
        f.submission(f.draft, l.base),   # a draft has no name for a registry
        f.submission(zero, l.base),
        f.submission(release, l.base, workspace = "w2")]:
      let r = f.run(o)
      checkpoint r.detail
      check r.status == osFailed
    f.backend.blocked.incl f.draft
    check f.run(f.submission(release, l.base)).status == osFailed
    f.backend.blocked.excl f.draft
    # Blocked after the approval, by its own id.
    check f.run(f.submission(release, l.base),
      proc () = f.backend.blocked.incl release).status == osFailed
    f.backend.blocked.excl release
    # The stored patch changed after the approval.
    var patches: seq[string]
    for _, p in walkDir(f.backend.overlayRoot / release / "blobs"):
      patches.add p
    check patches.len == 1
    let patchFile = patches[0]
    check f.run(f.submission(release, l.base),
      proc () = writeFile(patchFile, OtherPatch)).status == osFailed
    writeFile(patchFile, PatchText)
    # So did the stored release: a valid one with the same name, version and
    # license and another patch, under this one's id.
    let path = f.backend.overlayRoot / release / "manifest.rbsz"
    let was = readFile(path)
    let second = f.capture(draft = f.stageDraft(
      f.root / "workspaces" / "w1", patch = OtherPatch)).release
    check second.len == 64 and second != release
    let other = f.backend.overlayRoot / second
    proc swap() =
      writeFile(path, readFile(other / "manifest.rbsz"))
      for _, p in walkDir(other / "blobs"):
        writeFile(patchFile.parentDir / p.extractFilename, readFile(p))
    check f.run(f.submission(release, l.base), swap).status == osFailed
    writeFile(path, was)
    # The host's key changed since the release was signed.
    let key = f.backend.remixKey
    f.backend.remixKey = generateKeypair()
    let rekeyed = f.run(f.submission(release, l.base))
    check rekeyed.status == osFailed and "another key" in rekeyed.detail
    f.backend.remixKey = key
    check l.requests.load == 0
    # Control: the same release, unchanged, is sent: its patch and itself.
    check f.run(f.submission(release, l.base)).status == osCompleted
    check l.requests.load == 2
    # A key added to an older account submits as that account.
    var older: Digest32
    older[0] = 7
    f.backend.remixAccount = older
    check f.run(f.submission(release, l.base)).status == osFailed
    check l.requests.load == 2
    check f.run(f.submission(release, l.base,
      {"account": toHex(older)})).status == osCompleted
    check l.requests.load == 4

  test "an answer that points elsewhere is not followed":
    var f = newFixture()
    defer: f.close()
    let release = f.capture().release
    var elsewhere: Listener
    elsewhere.start(http("202 Accepted"))
    defer: elsewhere.stop()
    for status in ["301 Moved Permanently", "302 Found",
                   "307 Temporary Redirect", "308 Permanent Redirect"]:
      var l: Listener
      l.start(http(status,
        "Location: " & elsewhere.base & "/v1/submit/blob\r\n"))
      let r = f.run(f.submission(release, l.base))
      checkpoint status & ": " & r.detail
      check r.status == osFailed
      check "not followed" in r.detail
      check l.requests.load == 1
      l.stop()
    check elsewhere.requests.load == 0

  test "a registry's refusal and its silence are failures that say so":
    var f = newFixture()
    defer: f.close()
    let release = f.capture().release
    for (status, words) in {"401 Unauthorized": "credential",
                            "403 Forbidden": "credential",
                            "413 Content Too Large": "refused the blob",
                            "200 OK": "may have arrived",
                            "502 Bad Gateway": "may have arrived",
                            "999 Odd": "may have arrived"}:
      var l: Listener
      l.start(http(status))
      let r = f.run(f.submission(release, l.base))
      checkpoint status & ": " & r.detail
      check r.status == osFailed and words in r.detail
      # Nothing follows a record that was not taken.
      check l.requests.load == 1
      l.stop()
      let gone = f.run(f.submission(release, l.base))
      check gone.status == osFailed and "was not sent" in gone.detail
      check "may have arrived" notin gone.detail
    # What the registry has already is said too.
    var half: Listener
    half.start(http("202 Accepted"), http("502 Bad Gateway"))
    let r = f.run(f.submission(release, half.base))
    checkpoint r.detail
    check r.status == osFailed and "the release, which may have" in r.detail
    check "it had received 1 of 2 records before" in r.detail
    check half.requests.load == 2
    half.stop()
    for odd in ["\r\n", "HTTP/1.1\r\n\r\n", "HTTP/1.1 2x2 Accepted\r\n\r\n",
                "202 Accepted\r\n\r\n", repeat('H', 100_000)]:
      var l: Listener
      l.start(odd)
      let r = f.run(f.submission(release, l.base))
      checkpoint odd[0 .. min(30, odd.high)].escape & ": " & r.detail
      check r.status == osFailed and "may have arrived" in r.detail
      l.stop()
    if not defined(ssl):
      let r = f.run(f.submission(release, "https://remix.example.org"))
      check r.status == osFailed and "nothing was sent" in r.detail

  test "a silent registry does not stop the host, and its time is limited":
    var f = newFixture()
    defer: f.close()
    let release = f.capture().release
    var l: Listener
    l.start("")
    defer: l.stop()
    f.backend.submitSeconds = 1
    let o = f.submission(release, l.base)
    let plan = f.planOf(o, Capabilities).planId.hex
    var served = 0
    var late = ""
    f.host.pump = proc (ms: int) {.gcsafe.} =
      {.cast(gcsafe).}:
        poll(ms)
        inc served
        if l.requests.load == 1 and late.len == 0:
          try: late = f.host.cancel(f.consent, plan)
          except AgentRefusal as e: late = e.msg
    let began = epochTime()
    let r = f.run(o)
    checkpoint r.detail & " | " & late
    check r.status == osFailed and "may have arrived" in r.detail
    check epochTime() - began < 10
    check served > 5
    # An error of something else the host serves ends the attempt for good.
    let ended = openRegistry(l.base).sendRecord("blob", "x",
      proc (ms: int) = raise newException(IOError, "another connection"))
    check not ended.reached and ended.status == 0
    check "another connection" in ended.problem
    for _ in 1 .. 20:
      if hasPendingOperations(): poll(10)
    # A record on its way isn't called back, and the user isn't told it is.
    check "too-late" in late and "cannot be taken back" in late
    check l.requests.load == 1

  test "no release is made that a registry could not take":
    var f = newFixture()
    defer: f.close()
    check f.capture(workspace = "w2").status == osFailed
    check f.capture(draft = repeat("0c", 32)).status == osFailed
    # Composed from releases that exist on this machine only.
    let composed = f.stageDraft(f.root / "workspaces" / "w1",
      @[f.backend.staged[f.draft].releaseId])
    let r = f.capture(draft = composed)
    check r.status == osFailed and "which no registry has" in r.detail
    # A recipes directory without a public address, or with a secret in it.
    for remote in ["", "/recipes", "http://example.org/recipes",
                   "ssh://git@example.org/recipes",
                   "https://me:token@example.org/recipes"]:
      checkpoint remote
      f.backend.catalogSources["/recipes"].remote = remote
      check f.capture().status == osFailed
    f.backend.catalogSources.clear()
    let unknown = f.capture()
    check unknown.status == osFailed and "public address" in unknown.detail
    check f.backend.named.len == 0
