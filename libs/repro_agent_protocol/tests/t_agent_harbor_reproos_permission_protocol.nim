## ReproOS-Agent-Harbor-Integration M0 verification
## ``test_agent_harbor_reproos_permission_protocol``.
##
## "Allowed sessions perform only declared operations and confused-deputy,
## stale approval, path escape, and privilege-escalation fixtures fail."
##
## The host, its capability checks, approvals, path resolution and audit
## log are the real code, run against a real temporary filesystem: source
## reads and writes, and the symlink escapes, hit real files. The one
## stand-in is `FixtureBackend`, which records the build, generation and
## Remix operations the host delegates instead of running Reprobuild. That
## is justified here because M0's gate is about which operations the host
## lets through, not about what they do; the real backends are M3-M5's
## work and have their own gates. The backend's log is exactly what lets
## this test assert that nothing undeclared reached it.

import std/[algorithm, os, sequtils, strutils, tables, unittest]

when defined(posix):
  import std/posix

import cbor
import repro_agent_protocol

type
  FixtureBackend = ref object of Backend
    calls: seq[string]
    active: string

method createCheckout(b: FixtureBackend; package, root: string): OpResult =
  b.calls.add "checkout " & package
  createDir(root / "src")
  writeFile(root / "src" / "main.c", "int main(void) { return 0; }\n")
  OpResult(status: osCompleted)

method resolveOwnership(b: FixtureBackend; target: string): OpResult =
  b.calls.add "ownership " & target
  OpResult(status: osCompleted, detail: "hello")

method runBuild(b: FixtureBackend; ws: Workspace; op: Operation): OpResult =
  b.calls.add "build " & ws.package
  OpResult(status: osCompleted)

method runTest(b: FixtureBackend; ws: Workspace; op: Operation): OpResult =
  b.calls.add "test " & ws.package
  OpResult(status: osCompleted)

method activeGeneration(b: FixtureBackend): string = b.active

method generation(b: FixtureBackend; ws: Workspace; op: Operation): OpResult =
  b.calls.add $op.kind & " " & op.target
  OpResult(status: osCompleted, detail: "gen-next")

var now = 1_800_000_000'i64
proc testClock(): int64 {.gcsafe, raises: [].} =
  {.cast(gcsafe).}: now

let scratch = getTempDir() / "t_agent_permission_protocol_" & $getCurrentProcessId()
removeDir(scratch)
createDir(scratch)
let outside = scratch / "outside"
createDir(outside)
writeFile(outside / "secret.txt", "outside the workspace\n")

proc reasonOf(body: proc ()): AgentRefusalReason =
  ## The refusal `body` raises; fails the test if it raises none.
  try:
    body()
  except AgentRefusal as e:
    return e.reason
  checkpoint "expected a refusal"
  fail()

template refuses(reason: AgentRefusalReason; body: untyped) =
  check reasonOf(proc () = body) == reason

proc op(kind: OperationKind; target: string;
        args: openArray[(string, string)] = []): Operation =
  result = Operation(kind: kind, target: target)
  for (n, v) in args:
    result.args.add OpArg(name: n, value: v)
  result.args = result.args.sortedByIt(it.name)

proc g(s: string): Grant = parseGrant(s)

proc tap(c: Connection; h: Host): Connection =
  ## A consent connection that has said hello.
  discard h.hello(c, ProtocolVersion, {low(Family) .. high(Family)})
  c

const AllFamilies = {low(Family) .. high(Family)}

type Fixture = object
  host: Host
  backend: FixtureBackend
  consent: Connection

proc newFixture(name: string): Fixture =
  result.backend = FixtureBackend(active: "gen-1")
  result.host = newHost(result.backend, scratch / name / "workspaces",
                        auditPath = scratch / name / "audit.log",
                        clock = testClock)
  result.consent = newConnection(chConsent)
  discard result.host.hello(result.consent, ProtocolVersion, AllFamilies)

proc session(f: Fixture; grants: seq[string]): tuple[id, secret: string;
                                                      conn: Connection] =
  let (sid, secret) = f.host.createSession(f.consent, "agent-harbor",
                                           grants.map(g))
  let conn = newConnection(chProvider)
  discard f.host.hello(conn, ProtocolVersion, AllFamilies)
  f.host.attach(conn, sid, secret)
  (sid, secret, conn)

proc planFor(f: Fixture; sid: string; intent: Intent;
             ops: seq[Operation]; declared: seq[string]): Plan =
  Plan(sessionId: sid, intentId: intentId(intent),
       baseGeneration: f.backend.active, operations: ops,
       declaredCapabilities: declared.map(g))

const EditGrants = @["context.package:hello", "workspace.create:hello",
                     "source.read:hello", "source.write:hello",
                     "build.run:hello"]

proc checkout(f: Fixture; sid: string; conn: Connection;
              intent: Intent): string =
  let p = f.planFor(sid, intent, @[op(okCheckoutCreate, "hello")],
                    @["workspace.create:hello"])
  let r = f.host.submitPlan(conn, p)
  check r.approvalRequired.len == 0
  let rep = f.host.execute(conn, r.planId.hex)
  check rep.results[0].status == osCompleted
  rep.results[0].detail

suite "M0 — an allowed session performs exactly its declared operations":
  test "checkout, edit, read back and build run without an approval":
    let f = newFixture("allowed")
    let (sid, _, conn) = f.session(EditGrants)
    let intent = f.host.captureIntent(f.consent, sid,
                                      "make hello print a greeting")
    let ws = f.checkout(sid, conn, intent)
    let content = "#include <stdio.h>\nint main(void) { puts(\"hi\"); }\n"
    let p = f.planFor(sid, intent, @[
      op(okSourceWrite, ws, {"path": "src/main.c", "content": content}),
      op(okSourceRead, ws, {"path": "src/main.c"}),
      op(okBuildRun, ws)],
      @["source.read:hello", "source.write:hello", "build.run:hello"])
    let r = f.host.submitPlan(conn, p)
    check r.approvalRequired.len == 0
    let rep = f.host.execute(conn, r.planId.hex)
    check rep.results.mapIt(it.status) == @[osCompleted, osCompleted,
                                            osCompleted]
    check rep.results[1].output == content
    check readFile(f.host.workspaces[ws].root / "src" / "main.c") == content
    # Nothing the plan did not declare reached the backend.
    check f.backend.calls == @["checkout hello", "build hello"]

  test "a generation stage runs only with the user's approval, once":
    let f = newFixture("approved")
    let (sid, _, conn) = f.session(EditGrants)
    let intent = f.host.captureIntent(f.consent, sid, "ship it")
    let ws = f.checkout(sid, conn, intent)
    let p = f.planFor(sid, intent, @[op(okGenerationStage, ws)],
                      @["system.generation:stage"])
    let r = f.host.submitPlan(conn, p)
    check r.approvalRequired == @[0]
    refuses(arApprovalRequired): discard f.host.execute(conn, r.planId.hex)
    check f.backend.calls == @["checkout hello"]
    # The consent surface shows the exact plan the host holds.
    check planId(f.host.showPlan(f.consent, r.planId.hex)) == r.planId
    let a = f.host.approvePlan(f.consent, r.planId.hex)
    let rep = f.host.execute(conn, r.planId.hex, a)
    check rep.results[0].status == osCompleted
    check f.backend.calls[^1] == "generation.stage " & ws

  test "the plan identity is a function of content, not of set order":
    let f = newFixture("identity")
    let (sid, _, _) = f.session(EditGrants)
    let intent = f.host.captureIntent(f.consent, sid, "x")
    let ops = @[op(okBuildRun, "w"), op(okTestRun, "w")]
    let a = f.planFor(sid, intent, ops, @["build.run:hello", "test.run:hello"])
    var b = a
    b.declaredCapabilities = @[g("test.run:hello"), g("build.run:hello")]
    check planId(a) == planId(b)
    check decodePlan(encodePlan(a)) == decodePlanItem(encodePlanItem(a))
    check planId(decodePlan(encodePlan(a))) == planId(a)
    var c = a
    c.operations = @[ops[1], ops[0]]
    check planId(c) != planId(a)

suite "M0 — confused deputy":
  test "consent operations are refused on the provider channel":
    let f = newFixture("deputy-channel")
    let (sid, _, conn) = f.session(EditGrants)
    let intent = f.host.captureIntent(f.consent, sid, "x")
    let ws = f.checkout(sid, conn, intent)
    let r = f.host.submitPlan(conn, f.planFor(sid, intent,
      @[op(okGenerationStage, ws)], @["system.generation:stage"]))
    refuses(arWrongChannel): discard f.host.approvePlan(conn, r.planId.hex)
    refuses(arWrongChannel):
      discard f.host.createSession(conn, "agent-harbor", @[g("source.read:x")])
    refuses(arWrongChannel): discard f.host.captureIntent(conn, sid, "forged")
    refuses(arWrongChannel): f.host.revokeGrant(conn, sid, g("build.run:hello"))
    refuses(arWrongChannel): discard f.host.showPlan(conn, r.planId.hex)
    # The same refusal over the wire, so the codec cannot route around it.
    let resp = decodeItem(f.host.handleMessage(conn, encodeDeterministic(cMap([
      tp("kind", cText("plan.approve")), tp("plan", cText(r.planId.hex))]))))
    check resp.field("outcome").text == "refused"
    check resp.field("reason").text == "wrong-channel"
    # And the consent channel cannot act as a provider.
    refuses(arWrongChannel): discard f.host.submitPlan(f.consent,
      f.planFor(sid, intent, @[op(okBuildRun, ws)], @["build.run:hello"]))

  test "intents, approvals, plans and workspaces of another session refuse":
    let f = newFixture("deputy-sessions")
    let (sa, _, ca) = f.session(EditGrants)
    let (sb, secretB, cb) = f.session(EditGrants)
    let ia = f.host.captureIntent(f.consent, sa, "a")
    let ib = f.host.captureIntent(f.consent, sb, "b")
    let wa = f.checkout(sa, ca, ia)
    let wb = f.checkout(sb, cb, ib)
    # A's plan quoting B's intent.
    refuses(arIntentNotInSession): discard f.host.submitPlan(ca,
      Plan(sessionId: sa, intentId: intentId(ib), baseGeneration: "gen-1",
           operations: @[op(okBuildRun, wa)],
           declaredCapabilities: @[g("build.run:hello")]))
    # A plan claiming to be B's, sent on A's connection.
    refuses(arIntentNotInSession): discard f.host.submitPlan(ca,
      f.planFor(sb, ib, @[op(okBuildRun, wb)], @["build.run:hello"]))
    # A writing into B's workspace, with every grant it would need.
    refuses(arImmutableTarget): discard f.host.submitPlan(ca,
      f.planFor(sa, ia, @[op(okSourceWrite, wb,
        {"path": "src/main.c", "content": "pwned"})], @["source.write:hello"]))
    check readFile(f.host.workspaces[wb].root / "src/main.c").startsWith("int")
    # B's approval used for A's plan, and for another plan of B.
    let pa = f.host.submitPlan(ca, f.planFor(sa, ia,
      @[op(okGenerationStage, wa)], @["system.generation:stage"]))
    let pb = f.host.submitPlan(cb, f.planFor(sb, ib,
      @[op(okGenerationStage, wb)], @["system.generation:stage"]))
    let ab = f.host.approvePlan(f.consent, pb.planId.hex)
    refuses(arApprovalWrongSession): discard f.host.execute(ca, pa.planId.hex, ab)
    let pb2 = f.host.submitPlan(cb, f.planFor(sb, ib,
      @[op(okGenerationStage, wb), op(okBuildRun, wb)],
      @["system.generation:stage", "build.run:hello"]))
    refuses(arApprovalPlanMismatch): discard f.host.execute(cb, pb2.planId.hex, ab)
    refuses(arApprovalUnknown):
      discard f.host.execute(cb, pb.planId.hex, "a-forged-by-the-provider")
    # Attaching to B's session needs B's secret.
    let thief = newConnection(chProvider)
    discard f.host.hello(thief, ProtocolVersion, AllFamilies)
    refuses(arSessionSecretMismatch): f.host.attach(thief, sb, "0".repeat(64))
    let rightful = newConnection(chProvider)
    discard f.host.hello(rightful, ProtocolVersion, AllFamilies)
    f.host.attach(rightful, sb, secretB)
    check f.backend.calls.countIt(it.startsWith("generation")) == 0

  test "a surface sees and cancels only its own desktop's sessions":
    # One host per user; two desktop sessions of that user each run a
    # consent surface. The transport tags each surface's connection with
    # its peer's desktop (`desktopOfPid`); here they are set directly.
    let f = newFixture("desktops")
    let left = newConnection(chConsent)
    left.desktop = "3"
    let right = newConnection(chConsent)
    right.desktop = "7"
    for c in [left, right]:
      discard f.host.hello(c, ProtocolVersion, AllFamilies)
    let (ls, lsecret) = f.host.createSession(left, "agent-harbor",
                                             EditGrants.map(g))
    let (rs, _) = f.host.createSession(right, "agent-harbor",
                                       EditGrants.map(g))
    check f.host.session(ls).desktop == "3"
    check f.host.sessionsOf(left) == @[ls]
    check f.host.sessionsOf(right) == @[rs]
    refuses(arWrongChannel): discard f.host.sessionsOf(newConnection(chProvider))
    # The left session has a plan waiting.
    let conn = newConnection(chProvider)
    discard f.host.hello(conn, ProtocolVersion, AllFamilies)
    f.host.attach(conn, ls, lsecret)
    let intent = f.host.captureIntent(left, ls, "check it out")
    let p = f.host.submitPlan(conn, f.planFor(ls, intent,
      @[op(okCheckoutCreate, "hello")], @["workspace.create:hello"]))
    # The right surface cannot reach any of it, and nothing changes.
    let before = f.host.audit.records.len
    refuses(arPlanUnknown): discard f.host.cancel(right, p.planId.hex)
    refuses(arPlanUnknown): discard f.host.showPlan(right, p.planId.hex)
    refuses(arPlanUnknown): f.host.rejectPlan(right, p.planId.hex)
    refuses(arPlanUnknown): discard f.host.approvePlan(right, p.planId.hex)
    refuses(arSessionUnknown): f.host.revokeSession(right, ls)
    refuses(arSessionUnknown): f.host.revokeGrant(right, ls,
                                                  g("build.run:hello"))
    refuses(arSessionUnknown): discard f.host.captureIntent(right, ls, "x")
    check f.host.sessionState(ls) == ssActive
    check f.host.sessionGrants(ls) == sortedUnique(EditGrants.map(g))
    check f.host.showPlan(left, p.planId.hex).sessionId == ls
    # Each refusal is audited and nothing else was recorded.
    check f.host.audit.records[before .. ^1].allIt(it.decision == "refused")
    # Control: the left surface cancels its own plan, and the provider's
    # own cancellation is not a surface's and is unaffected.
    check f.host.cancel(left, p.planId.hex) == "withdrawn"
    let p2 = f.host.submitPlan(conn, f.planFor(ls, intent,
      @[op(okCheckoutCreate, "hello")], @["workspace.create:hello"]))
    check f.host.cancel(conn, p2.planId.hex) == "withdrawn"

  test "the desktop of a peer is its logind session":
    check desktopOfCgroup("0::/user.slice/user-1000.slice/session-3.scope\n") == "3"
    check desktopOfCgroup(
      "12:pids:/user.slice/user-1000.slice/session-c2.scope\n" &
      "0::/user.slice/user-1000.slice/session-c2.scope\n") == "c2"
    # A user service is in no desktop session.
    check desktopOfCgroup("0::/user.slice/user-1000.slice/user@1000.service/" &
                          "app.slice/agent.service\n") == ""
    check desktopOfCgroup("") == ""
    check desktopOfPid(-1) == ""
    when defined(linux):
      # This test's own process, read the way the transport reads a peer.
      check desktopOfPid(getCurrentProcessId()) ==
        desktopOfCgroup(readFile("/proc/self/cgroup"))

suite "M0 — stale approvals":
  proc staged(name: string): tuple[f: Fixture; sid, secret: string;
                                   conn: Connection; intent: Intent;
                                   ws: string; receipt: PlanReceipt;
                                   approval: string] =
    let f = newFixture(name)
    let (sid, secret, conn) = f.session(EditGrants)
    let intent = f.host.captureIntent(f.consent, sid, "stage it")
    let ws = f.checkout(sid, conn, intent)
    let r = f.host.submitPlan(conn, f.planFor(sid, intent,
      @[op(okGenerationStage, ws)], @["system.generation:stage"]))
    (f, sid, secret, conn, intent, ws, r,
     f.host.approvePlan(f.consent, r.planId.hex))

  test "a plan changed after approval does not run under it":
    let s = staged("stale-changed")
    var changed = s.f.planFor(s.sid, s.intent, @[op(okGenerationStage, s.ws)],
                              @["system.generation:stage"])
    # Cite a real result of this session: a build run after approval.
    let b = s.f.host.submitPlan(s.conn, s.f.planFor(s.sid, s.intent,
      @[op(okBuildRun, s.ws)], @["build.run:hello"]))
    let built = s.f.host.execute(s.conn, b.planId.hex).results[0]
    changed.evidence = @[built.resultId]
    let r2 = s.f.host.submitPlan(s.conn, changed)
    check r2.planId != s.receipt.planId
    refuses(arApprovalPlanMismatch):
      discard s.f.host.execute(s.conn, r2.planId.hex, s.approval)

  test "an approval executes once":
    let s = staged("stale-consumed")
    discard s.f.host.execute(s.conn, s.receipt.planId.hex, s.approval)
    let again = s.f.host.submitPlan(s.conn, s.f.planFor(s.sid, s.intent,
      @[op(okGenerationStage, s.ws)], @["system.generation:stage"]))
    check again.planId == s.receipt.planId
    refuses(arApprovalConsumed):
      discard s.f.host.execute(s.conn, again.planId.hex, s.approval)
    check s.f.backend.calls.countIt(it.startsWith("generation")) == 1

  test "an approval expires":
    let s = staged("stale-expired")
    now += DefaultApprovalLifetimeSeconds
    refuses(arApprovalExpired):
      discard s.f.host.execute(s.conn, s.receipt.planId.hex, s.approval)
    check s.f.backend.calls.countIt(it.startsWith("generation")) == 0

  test "a revocation in between voids the approval":
    let s = staged("stale-epoch")
    s.f.host.revokeGrant(s.f.consent, s.sid, g("context.package:hello"))
    refuses(arApprovalStaleEpoch):
      discard s.f.host.execute(s.conn, s.receipt.planId.hex, s.approval)
    check s.f.backend.calls.countIt(it.startsWith("generation")) == 0

  test "a provider disconnect voids the approval":
    let s = staged("stale-disconnect")
    s.f.host.disconnect(s.conn)
    check s.f.host.sessionState(s.sid) == ssSuspended
    refuses(arNotAttached):
      discard s.f.host.execute(s.conn, s.receipt.planId.hex, s.approval)
    # Re-attaching resumes the session but not its old approvals.
    let back = newConnection(chProvider)
    discard s.f.host.hello(back, ProtocolVersion, AllFamilies)
    s.f.host.attach(back, s.sid, s.secret)
    check s.f.host.sessionState(s.sid) == ssActive
    refuses(arApprovalStaleEpoch):
      discard s.f.host.execute(back, s.receipt.planId.hex, s.approval)

  test "a generation change in between makes the plan stale":
    let s = staged("stale-base")
    s.f.backend.active = "gen-2"
    refuses(arApprovalStaleBase):
      discard s.f.host.execute(s.conn, s.receipt.planId.hex, s.approval)
    check s.f.backend.calls.countIt(it.startsWith("generation")) == 0

suite "M0 — crash recovery":
  test "a host restart resumes sessions suspended and voids every approval":
    let dir = scratch / "restart"
    let backend = FixtureBackend(active: "gen-1")
    var h = newHost(backend, dir / "workspaces", auditPath = dir / "audit.log",
                    clock = testClock, statePath = dir / "state.cbor")
    defer: h.close()
    let consent = newConnection(chConsent)
    discard h.hello(consent, ProtocolVersion, AllFamilies)
    let (sid, secret) = h.createSession(consent, "agent-harbor",
                                        EditGrants.map(g))
    var conn = newConnection(chProvider)
    discard h.hello(conn, ProtocolVersion, AllFamilies)
    h.attach(conn, sid, secret)
    let intent = h.captureIntent(consent, sid, "stage it")
    let co = h.submitPlan(conn, Plan(sessionId: sid, intentId: intentId(intent),
      baseGeneration: "gen-1", operations: @[op(okCheckoutCreate, "hello")],
      declaredCapabilities: @[g("workspace.create:hello")]))
    let ws = h.execute(conn, co.planId.hex).results[0].detail
    let stagePlan = Plan(sessionId: sid, intentId: intentId(intent),
      baseGeneration: "gen-1", operations: @[op(okGenerationStage, ws)],
      declaredCapabilities: @[g("system.generation:stage")])
    let r = h.submitPlan(conn, stagePlan)
    let approval = h.approvePlan(consent, r.planId.hex)
    # The host process dies here. A new one starts over the same state.
    h.close()
    h = newHost(backend, dir / "workspaces", auditPath = dir / "audit.log",
                clock = testClock, statePath = dir / "state.cbor")
    check h.sessionState(sid) == ssSuspended
    check h.audit.verify()
    check h.audit.records.anyIt(it.kind == "restart" and it.sessionId == sid)
    # The old connection is gone; the provider re-attaches with its secret.
    conn = newConnection(chProvider)
    discard h.hello(conn, ProtocolVersion, AllFamilies)
    refuses(arSessionSecretMismatch): h.attach(conn, sid, "0".repeat(64))
    h.attach(conn, sid, secret)
    check h.sessionState(sid) == ssActive
    # Plans are not persisted and the approval is void; the intent and the
    # workspace survive, so the provider resubmits and the user re-approves.
    refuses(arPlanUnknown): discard h.execute(conn, r.planId.hex, approval)
    let again = h.submitPlan(conn, stagePlan)
    check again.planId == r.planId
    refuses(arApprovalUnknown): discard h.execute(conn, again.planId.hex, approval)
    check backend.calls.countIt(it.startsWith("generation")) == 0
    let fresh = h.approvePlan(newConnection(chConsent).tap(h), again.planId.hex)
    check h.execute(conn, again.planId.hex, fresh).results[0].status == osCompleted
    check backend.calls.countIt(it.startsWith("generation")) == 1

suite "M4 — evidence and feedback":
  test "plans cite only results this session produced; the user sees them":
    let f = newFixture("evidence")
    let (sid, _, conn) = f.session(EditGrants)
    let (sb, _, cb) = f.session(EditGrants)
    let intent = f.host.captureIntent(f.consent, sid, "x")
    let ib = f.host.captureIntent(f.consent, sb, "y")
    let ws = f.checkout(sid, conn, intent)
    let wb = f.checkout(sb, cb, ib)
    let r = f.host.submitPlan(conn, f.planFor(sid, intent,
      @[op(okBuildRun, ws)], @["build.run:hello"]))
    let built = f.host.execute(conn, r.planId.hex).results[0]
    check built.resultId != default(Digest32)
    # A made-up digest, and another session's real result, are refused.
    var forged = f.planFor(sid, intent, @[op(okGenerationStage, ws)],
                           @["system.generation:stage"])
    forged.evidence = @[id("x", "a review nobody ran".toBytes)]
    refuses(arEvidenceUnknown): discard f.host.submitPlan(conn, forged)
    let rb = f.host.submitPlan(cb, f.planFor(sb, ib, @[op(okBuildRun, wb)],
                                             @["build.run:hello"]))
    let otherResult = f.host.execute(cb, rb.planId.hex).results[0].resultId
    forged.evidence = @[otherResult]
    refuses(arEvidenceUnknown): discard f.host.submitPlan(conn, forged)
    # The real one is accepted, and the consent surface can show it.
    var honest = forged
    honest.evidence = @[built.resultId]
    check f.host.submitPlan(conn, honest).approvalRequired == @[0]
    let shown = f.host.showEvidence(f.consent, sid, built.resultId.hex)
    check shown.kind == okBuildRun
    check shown.status == osCompleted
    check shown.planId == r.planId
    refuses(arWrongChannel):
      discard f.host.showEvidence(conn, sid, built.resultId.hex)

  test "feedback is a new intent and executes nothing":
    let f = newFixture("feedback")
    let (sid, _, conn) = f.session(EditGrants)
    let intent = f.host.captureIntent(f.consent, sid, "ship it")
    let ws = f.checkout(sid, conn, intent)
    let r = f.host.submitPlan(conn, f.planFor(sid, intent,
      @[op(okGenerationStage, ws)], @["system.generation:stage"]))
    f.host.rejectPlan(f.consent, r.planId.hex)
    let calls = f.backend.calls.len
    let fb = f.host.captureFeedback(f.consent, sid, r.planId.hex,
                                    "keep the old greeting as an option")
    check f.backend.calls.len == calls
    check f.host.audit.records.anyIt(it.decision == "feedback" and
      it.planId == r.planId.hex and it.intentId == intentId(fb).hex)
    # The provider can plan against the feedback intent; the rejected plan
    # is gone.
    refuses(arPlanUnknown): discard f.host.execute(conn, r.planId.hex)
    check f.host.submitPlan(conn, f.planFor(sid, fb,
      @[op(okGenerationStage, ws)], @["system.generation:stage"])).
      approvalRequired == @[0]
    refuses(arWrongChannel):
      discard f.host.captureFeedback(conn, sid, r.planId.hex, "forged")

suite "M0 — path escape":
  test "non-canonical paths are refused at submission":
    let f = newFixture("paths")
    let (sid, _, conn) = f.session(EditGrants)
    let intent = f.host.captureIntent(f.consent, sid, "x")
    let ws = f.checkout(sid, conn, intent)
    let bads = ["../outside/secret.txt", "/etc/passwd", "src/../../x",
                "./src/main.c", "src//main.c", "src/", "", "src\\main.c",
                "src/main.c\0.txt", "src/.", "a/" & "b".repeat(256)]
    for bad in bads:
      checkpoint "path " & bad.escape
      refuses(arPathEscape): discard f.host.submitPlan(conn, f.planFor(sid,
        intent, @[op(okSourceRead, ws, {"path": bad})], @["source.read:hello"]))
    check f.host.audit.records.countIt(it.reason == "path-escape") == bads.len
    check f.backend.calls == @["checkout hello"]

  test "a symlink inside the workspace that leads outside is not followed":
    let f = newFixture("symlinks")
    let (sid, _, conn) = f.session(EditGrants)
    let intent = f.host.captureIntent(f.consent, sid, "x")
    let ws = f.checkout(sid, conn, intent)
    let root = f.host.workspaces[ws].root
    createSymlink(outside / "secret.txt", root / "leak")
    createSymlink(outside, root / "src" / "out")
    createSymlink("main.c", root / "src" / "alias")
    for path in ["leak", "src/out/secret.txt"]:
      checkpoint path
      let r = f.host.submitPlan(conn, f.planFor(sid, intent,
        @[op(okSourceRead, ws, {"path": path})], @["source.read:hello"]))
      let rep = f.host.execute(conn, r.planId.hex)
      check rep.results[0].status == osFailed
      check rep.results[0].detail.startsWith("path-escape")
      check rep.results[0].output.len == 0
    for path in ["leak", "src/out/secret.txt", "src/alias"]:
      checkpoint "write " & path
      let r = f.host.submitPlan(conn, f.planFor(sid, intent,
        @[op(okSourceWrite, ws, {"path": path, "content": "overwritten"})],
        @["source.write:hello"]))
      let rep = f.host.execute(conn, r.planId.hex)
      check rep.results[0].status == osFailed
      check rep.results[0].detail.startsWith("path-escape")
    check readFile(outside / "secret.txt") == "outside the workspace\n"
    # A symlink that stays inside the workspace is an ordinary read.
    let r = f.host.submitPlan(conn, f.planFor(sid, intent,
      @[op(okSourceRead, ws, {"path": "src/alias"})], @["source.read:hello"]))
    check f.host.execute(conn, r.planId.hex).results[0].output.startsWith("int")

  test "a write follows no symlink, even one inside the workspace":
    # Spec §"Path safety": writes resolve with no symlinks and land only
    # in a regular file.
    let f = newFixture("nosymlink-writes")
    let (sid, _, conn) = f.session(EditGrants)
    let intent = f.host.captureIntent(f.consent, sid, "x")
    let ws = f.checkout(sid, conn, intent)
    let root = f.host.workspaces[ws].root
    let original = readFile(root / "src" / "main.c")
    createSymlink("src", root / "srcdir")      # a directory symlink, inside
    createDir(root / "adir")
    proc write(path: string): OpResult =
      let r = f.host.submitPlan(conn, f.planFor(sid, intent,
        @[op(okSourceWrite, ws, {"path": path, "content": "overwritten"})],
        @["source.write:hello"]))
      f.host.execute(conn, r.planId.hex).results[0]
    let through = write("srcdir/main.c")
    check through.status == osFailed
    check through.detail.startsWith("path-escape")
    check readFile(root / "src" / "main.c") == original
    let dir = write("adir")
    check dir.status == osFailed
    check dirExists(root / "adir")
    when defined(posix):
      discard mkfifo((root / "pipe").cstring, 0o600)
      let fifo = write("pipe")
      check fifo.status == osFailed
      check fifo.detail.startsWith("operation-failed")
    # Control: the same write through the real directory succeeds.
    check write("src/main.c").status == osCompleted
    check readFile(root / "src" / "main.c") == "overwritten"

  test "Windows component names a Windows host refuses":
    for bad in ["notes:private", "NUL", "nul.txt", "Com1", "lpt9.c",
                "aux.tar.gz", "trailing.", "trailing "]:
      checkpoint bad
      check windowsNameProblem(bad).len > 0
    for good in ["notes", "nullable.c", "COM10", "LPT0", "console.c",
                 "con-figure", ".hidden"]:
      checkpoint good
      check windowsNameProblem(good) == ""
    when defined(windows):
      let f = newFixture("windows-names")
      let (sid, _, conn) = f.session(EditGrants)
      let intent = f.host.captureIntent(f.consent, sid, "x")
      let ws = f.checkout(sid, conn, intent)
      for bad in ["notes:private", "NUL", "src/aux.c"]:
        checkpoint "write " & bad
        let r = f.host.submitPlan(conn, f.planFor(sid, intent,
          @[op(okSourceWrite, ws, {"path": bad, "content": "x"})],
          @["source.write:hello"]))
        let res = f.host.execute(conn, r.planId.hex).results[0]
        check res.status == osFailed
        check res.detail.startsWith("path-escape")

suite "M0 — privilege escalation":
  test "operations need grants that are held, declared and approved":
    let f = newFixture("escalation")
    let (sid, _, conn) = f.session(EditGrants)
    let intent = f.host.captureIntent(f.consent, sid, "x")
    let ws = f.checkout(sid, conn, intent)
    # test.run is not held.
    refuses(arCapabilityNotHeld): discard f.host.submitPlan(conn,
      f.planFor(sid, intent, @[op(okTestRun, ws)], @["test.run:hello"]))
    # build.run is held but not declared.
    refuses(arCapabilityNotDeclared): discard f.host.submitPlan(conn,
      f.planFor(sid, intent, @[op(okBuildRun, ws)], @[]))
    # A widened scope: a grant for another package is not held.
    refuses(arCapabilityNotHeld): discard f.host.submitPlan(conn,
      f.planFor(sid, intent, @[op(okBuildRun, ws)],
                @["build.run:hello", "source.write:other"]))
    # Network beyond the sandbox is approval-only.
    let r = f.host.submitPlan(conn, f.planFor(sid, intent,
      @[op(okBuildRun, ws, {"network": "crates-io"})],
      @["build.run:hello", "network.egress:crates-io"]))
    check r.approvalRequired == @[0]
    refuses(arApprovalRequired): discard f.host.execute(conn, r.planId.hex)
    # A revocation after submission is enforced at execution.
    let ok = f.host.submitPlan(conn, f.planFor(sid, intent,
      @[op(okBuildRun, ws)], @["build.run:hello"]))
    f.host.revokeGrant(f.consent, sid, g("build.run:hello"))
    refuses(arCapabilityNotHeld): discard f.host.execute(conn, ok.planId.hex)
    check f.backend.calls == @["checkout hello"]

  test "a submission names its registry, account and release in one form":
    let f = newFixture("submit-args")
    let (sid, _, conn) = f.session(EditGrants & @["remix.publish:private"])
    let intent = f.host.captureIntent(f.consent, sid, "x")
    let ws = f.checkout(sid, conn, intent)
    let id = repeat("0a", 32)
    let good = {"release": id, "registry": "https://remix.example.org",
                "account": id, "name": "alice/tabs", "version": "1.0.0",
                "license": "MIT", "credential": "remix-1"}
    proc submission(args: openArray[(string, string)]): Plan =
      f.planFor(sid, intent, @[op(okRemixSubmit, ws, args)],
                @["remix.publish:marketplace", "credentials.use:remix-1"])
    proc changed(name, value: string): seq[(string, string)] =
      for (n, v) in good: result.add (n, if n == name: value else: v)
    # Controls: the plain form, a port, and a registry on this machine.
    for origin in ["https://remix.example.org", "https://remix.example.org:8443",
                   "http://127.0.0.1:8080", "http://[::1]:8080"]:
      checkpoint origin
      check f.host.submitPlan(conn, submission(changed("registry", origin)))
        .approvalRequired == @[0]
    for (name, values) in {
        "registry": @["", "metacraft", "https://metacraft",
          "remix.example.org",
          "http://remix.example.org", "https://remix.example.org/",
          "https://remix.example.org/eu", "https://remix.example.org?x",
          "https://remix.example.org#x", "https://Remix.example.org",
          "https://me@remix.example.org", "https://remix.example.org:443",
          "https://remix.example.org:", "https://remix.example.org:080",
          "https://remix.example.org:65536", "https://remix.example.org.",
          "https://remix..org", "https://127.1", "https://0x7f.1",
          "https://127.0.0.1", "https://2130706433", "https://-a.org",
          "http://127.0.0.1", "http://127.0.0.1:80", "http://127.0.0.1:8080/",
          "http://127.0.0.1.example.org:80", "http://localhost:8080",
          "https://remix.example.org\n", "https://r\xC3\xA9mix.example.org"],
        "account": @["", "alice", "Alice Smith", id[0 .. 62], id & "0",
          repeat("0A", 32)],
        "name": @["", "alice", "alice/", "/tabs", "Alice/tabs", "alice/tabs/x",
          "alice/ta bs", "local/tabs"],
        "version": @["", "1.0 0", "1.0\n"],
        "license": @["", " MIT", "MIT  X", "MIT\nX"],
        "release": @["", "latest", id[1 .. ^1]]}:
      for v in values:
        checkpoint name & "=" & v.escape
        let plan = submission(changed(name, v))
        refuses(arMalformed): discard f.host.submitPlan(conn, plan)
    # An argument left out, and one the host does not know.
    for (name, _) in good:
      checkpoint "no " & name
      let plan = submission(good.filterIt(it[0] != name))
      refuses(arMalformed): discard f.host.submitPlan(conn, plan)
    refuses(arMalformed): discard f.host.submitPlan(conn,
      submission(@good & @{"registryName": "metacraft"}))
    refuses(arMalformed): discard f.host.submitPlan(conn,
      submission(@good & @{"registry": "https://other.example.org"}))
    # A release for a registry needs a name, a version and a license.
    proc capture(args: openArray[(string, string)]): Plan =
      f.planFor(sid, intent, @[op(okRemixCapture, ws, @{"release": id} & @args)],
                @["remix.publish:private"])
    discard f.host.submitPlan(conn, capture([]))
    discard f.host.submitPlan(conn, capture(
      {"name": "alice/tabs", "version": "1.0.0", "license": "MIT"}))
    for args in [@{"name": "alice/tabs"},
                 @{"name": "alice/tabs", "version": "1.0.0", "license": ""},
                 @{"name": "local/tabs", "version": "1.0.0", "license": "MIT"},
                 @{"name": "tabs", "version": "1.0.0", "license": "MIT"}]:
      let plan = capture(args)
      refuses(arMalformed): discard f.host.submitPlan(conn, plan)
    check f.backend.calls == @["checkout hello"]

  test "sessions cannot hold approval-only, unknown or ill-scoped grants":
    let f = newFixture("grants")
    for bad in ["system.generation:activate", "network.egress:any",
                "credentials.use:github", "remix.publish:marketplace"]:
      checkpoint bad
      refuses(arApprovalOnlyGrant):
        discard f.host.createSession(f.consent, "agent-harbor", @[g(bad)])
    refuses(arUnknownCapability): discard g("system.root")
    refuses(arUnknownCapability): discard g("filesystem.write:/etc")
    refuses(arBadScope): discard g("source.write:../hello")
    refuses(arBadScope): discard g("source.write:/nix/store")
    refuses(arBadScope): discard g("context.file:relative/path")
    refuses(arBadScope): discard g("context.selection:anything")
    refuses(arBadScope): discard g("system.generation:everything")
    # remix.publish:private is the one publication a session may hold.
    let (sid, _) = f.host.createSession(f.consent, "agent-harbor",
                                        @[g("remix.publish:private")])
    check f.host.sessionGrants(sid) == @[g("remix.publish:private")]

  test "context items in an intent must be held grants":
    let f = newFixture("context")
    let (sid, _, _) = f.session(@["context.selection"])
    refuses(arCapabilityNotHeld): discard f.host.captureIntent(f.consent, sid,
      "x", @[ContextEntry(grant: g("context.file:/home/user/.ssh/id_ed25519"))])
    let entry = ContextEntry(grant: g("context.selection"))
    let ok = f.host.captureIntent(f.consent, sid, "x", @[entry])
    check ok.contextItems == @[entry]

  test "a context file is captured once, at selection, and delivered by id":
    let f = newFixture("context-file")
    let dir = scratch / "context-file" / "home"
    createDir(dir)
    # `getTempDir` may itself pass through a symlink (macOS: /var ->
    # /private/var); the grant names the path as the user saw it and the
    # host compares both after canonicalising them.
    let notes = dir / "notes.txt"
    writeFile(notes, "secret-free notes, first version")
    writeFile(dir / "other.txt", "not granted")
    let fileGrant = g("context.file:" & notes)
    let (sid, secret, conn) = f.session(@["context.file:" & notes])
    # An intent cannot cite the file before the user selected it.
    refuses(arUnknownTarget): discard f.host.captureIntent(f.consent, sid,
      "summarise", @[ContextEntry(grant: fileGrant)])
    # Only the consent surface captures, and only a granted path, exactly.
    refuses(arWrongChannel): discard f.host.captureContextFile(conn, sid,
      notes, "x".toBytes)
    refuses(arCapabilityNotHeld): discard f.host.captureContextFile(
      f.consent, sid, dir / "other.txt", "not granted".toBytes)
    refuses(arCapabilityNotHeld): discard f.host.captureContextFile(
      f.consent, sid, dir, "".toBytes)
    refuses(arBoundsExceeded): discard f.host.captureContextFile(
      f.consent, sid, notes, newSeq[byte](MaxContextItemBytes + 1))
    let item = f.host.captureContextFile(f.consent, sid, notes,
                                         readFile(notes).toBytes)
    let itemId = contextItemId(item).hex
    check item.grant == fileGrant
    check item.digest == id(ContextBytesContext, item.bytes)
    check f.host.contextItemOf(sid, fileGrant) == itemId
    # The item is immutable: a second capture refuses.
    refuses(arImmutableTarget): discard f.host.captureContextFile(
      f.consent, sid, notes, "replaced".toBytes)
    let entry = contextEntryOf(item)
    check entry == ContextEntry(grant: fileGrant, item: contextItemId(item),
                                digest: item.digest)
    # An intent cites exactly the captured item: another id or another
    # digest under the same grant refuses, and so does a second entry.
    var wrongItem = entry
    wrongItem.item = default(Digest32)
    refuses(arUnknownTarget): discard f.host.captureIntent(f.consent, sid,
      "summarise", @[wrongItem])
    var wrongDigest = entry
    wrongDigest.digest = default(Digest32)
    refuses(arUnknownTarget): discard f.host.captureIntent(f.consent, sid,
      "summarise", @[wrongDigest])
    refuses(arMalformed): discard f.host.captureIntent(f.consent, sid,
      "summarise", @[entry, entry])
    let intent = f.host.captureIntent(f.consent, sid, "summarise", @[entry])
    check intent.contextItems == @[entry]
    # The file changes after selection; the provider still receives what
    # the user selected, and every delivery is recorded.
    writeFile(notes, "second version, written later")
    check f.host.fetchContextItem(conn, sid, itemId).bytes.toStr ==
      "secret-free notes, first version"
    refuses(arWrongChannel): discard f.host.fetchContextItem(f.consent,
                                                             sid, itemId)
    refuses(arUnknownTarget): discard f.host.fetchContextItem(conn, sid,
      "00".repeat(32))
    # Another session cannot receive it, even by its id.
    let (otherSid, _, otherConn) = f.session(@["context.selection"])
    refuses(arUnknownTarget): discard f.host.fetchContextItem(otherConn,
      otherSid, itemId)
    refuses(arNotAttached): discard f.host.fetchContextItem(otherConn, sid,
                                                            itemId)
    # Not even one that holds a grant for the same file: it receives what
    # the user selected for it, not what another session was given.
    let (sameSid, _, sameConn) = f.session(@["context.file:" & notes])
    refuses(arUnknownTarget): discard f.host.fetchContextItem(sameConn,
      sameSid, itemId)
    # A provider that resumes after a disconnection receives the same item.
    f.host.disconnect(conn)
    let back = newConnection(chProvider)
    discard f.host.hello(back, ProtocolVersion, AllFamilies)
    f.host.attach(back, sid, secret)
    check f.host.fetchContextItem(back, sid, itemId).digest == item.digest
    let deliveries = f.host.audit.records.filterIt(
      it.family == "context" and it.kind == "fetch")
    check deliveries.countIt(it.decision == "allowed") == 2
    check deliveries.allIt(it.resultDigest.len == 0 or
                           it.resultDigest == item.digest.hex)
    # The audit log names the grant and the digest, never the contents.
    check "secret-free notes" notin readFile(scratch / "context-file" /
                                             "audit.log")
    # Revoking the grant withdraws the item.
    f.host.revokeGrant(f.consent, sid, fileGrant)
    refuses(arUnknownTarget): discard f.host.fetchContextItem(back, sid, itemId)
    check f.host.contextItemOf(sid, fileGrant) == ""

  test "a captured context file survives a host restart, and only it":
    let dir = scratch / "context-restart"
    let backend = FixtureBackend(active: "gen-1")
    let notes = dir / "notes.txt"
    createDir(dir)
    writeFile(notes, "as selected")
    var h = newHost(backend, dir / "workspaces", auditPath = dir / "audit.log",
                    clock = testClock, statePath = dir / "state.cbor")
    defer: h.close()
    let consent = newConnection(chConsent).tap(h)
    let (sid, secret) = h.createSession(consent, "agent-harbor",
                                        @[g("context.file:" & notes)])
    let item = h.captureContextFile(consent, sid, notes,
                                    readFile(notes).toBytes)
    let itemId = contextItemId(item).hex
    # Captured in the same second: only the capture order tells them apart.
    var asked: seq[string]
    for text in ["first", "second", "third", "fourth", "fifth"]:
      discard h.captureIntent(consent, sid, text,
        if text == "second": @[contextEntryOf(item)] else: @[])
      asked.add text
    check "as selected" notin readFile(dir / "state.cbor")
    writeFile(notes, "changed while the host was down")
    h.close()
    h = newHost(backend, dir / "workspaces", auditPath = dir / "audit.log",
                clock = testClock, statePath = dir / "state.cbor")
    let conn = newConnection(chProvider).tap(h)
    h.attach(conn, sid, secret)
    # The provider recovers its intents, in order, with the same entry.
    let intents = h.attachedIntents(conn)
    check intents.mapIt(it.text) == asked
    check intents[1].contextItems == @[contextEntryOf(item)]
    check h.fetchContextItem(conn, sid, itemId).bytes.toStr == "as selected"
    # Revoking the session drops the stored bytes too.
    h.revokeSession(consent.tap(h), sid)
    check toSeq(walkDir(dir / "state.cbor.context")).len == 0

  test "a host restarts over a long history and over an unreadable intent":
    let dir = scratch / "long-history"
    let statePath = dir / "state.cbor"
    let backend = FixtureBackend(active: "gen-1")
    createDir(dir)
    var h = newHost(backend, dir / "workspaces", auditPath = dir / "audit.log",
                    clock = testClock, statePath = statePath)
    defer: h.close()
    let consent = newConnection(chConsent).tap(h)
    let (sid, secret) = h.createSession(consent, "agent-harbor",
                                        @[g("context.selection")])
    discard h.captureIntent(consent, sid, "the first")
    # Write into the state what more than a frame of captures leaves there,
    # and an intent whose context has the form that listed grants as text.
    var state = decodeItem(readFile(statePath).toBytes)
    var ids, intents: seq[CborItem]
    proc keep(bytes: seq[byte]) =
      ids.add cText(id(IntentContext, bytes).hex)
      intents.add cBytes(bytes)
    keep encodeDeterministic(cMap([tp("session", cText(sid)),
      tp("text", cText("unreadable")), tp("capturedAt", cUInt(1)),
      tp("context", cArray([cText("context.selection")]))]))
    let count = MaxFrameBytes div MaxIntentTextBytes + 8
    for i in 0 ..< count:
      keep encodeIntent(Intent(sessionId: sid, capturedAt: 2,
        text: align($i, 8, '0') & "x".repeat(MaxIntentTextBytes - 8)))
    state.field("sessions").elems[0].field("intents").elems.add ids
    state.field("intents").elems.add intents
    let bytes = encodeDeterministic(state)
    check bytes.len > MaxFrameBytes
    writeFile(statePath, bytes.toStr)
    h.close()
    h = newHost(backend, dir / "workspaces", auditPath = dir / "audit.log",
                clock = testClock, statePath = statePath)
    let conn = newConnection(chProvider).tap(h)
    h.attach(conn, sid, secret)
    let got = h.attachedIntents(conn)
    check got.len > 0
    check got[^1].text.startsWith(align($(count - 1), 8, '0'))
    check got.allIt(it.text != "unreadable")
    # What was left out is in the log, once: the state no longer names it.
    proc notRestored(h: Host): seq[string] =
      h.audit.records.filterIt(it.decision == "not-restored").mapIt(it.intentId)
    check h.notRestored == @[ids[0].text]
    h.close()
    h = newHost(backend, dir / "workspaces", auditPath = dir / "audit.log",
                clock = testClock, statePath = statePath)
    check h.notRestored == @[ids[0].text]
    let again = newConnection(chProvider).tap(h)
    h.attach(again, sid, secret)
    # Another capture still works, and is the newest.
    discard h.captureIntent(consent.tap(h), sid, "the last")
    check h.attachedIntents(again)[^1].text == "the last"

  test "a host restarts over more ended sessions than may be live":
    let dir = scratch / "many-sessions"
    let statePath = dir / "state.cbor"
    let backend = FixtureBackend(active: "gen-1")
    createDir(dir)
    var h = newHost(backend, dir / "workspaces", auditPath = dir / "audit.log",
                    clock = testClock, statePath = statePath)
    defer: h.close()
    let consent = newConnection(chConsent).tap(h)
    let (ended, _) = h.createSession(consent, "agent-harbor", @[])
    h.revokeSession(consent, ended)
    let (sid, secret) = h.createSession(consent, "agent-harbor", @[])
    var state = decodeItem(readFile(statePath).toBytes)
    let one = state.field("sessions").elems.filterIt(
      it.field("id").text == ended)[0]
    let count = MaxSessionsPerUser * 64 + 1
    for i in 0 ..< count:
      state.field("sessions").elems.add cMap([
        tp("id", cText("s0-" & $i)), tp("provider", one.field("provider")),
        tp("secret", one.field("secret")), tp("state", one.field("state")),
        tp("grants", one.field("grants")), tp("epoch", one.field("epoch")),
        tp("intents", one.field("intents")), tp("items", one.field("items")),
        tp("desktop", one.field("desktop")),
        tp("expires", one.field("expires"))])
    writeFile(statePath, encodeDeterministic(state).toStr)
    for restart in 1 .. 2:
      h.close()
      h = newHost(backend, dir / "workspaces", auditPath = dir / "audit.log",
                  clock = testClock, statePath = statePath)
      let conn = newConnection(chProvider).tap(h)
      h.attach(conn, sid, secret)
      check h.attachedIntents(conn).len == 0
      refuses(arSessionNotLive):
        discard h.captureIntent(consent.tap(h), "s0-0", "ended")

  test "a revocation the host could not save holds after a restart":
    let dir = scratch / "unsaved-revocation"
    let statePath = dir / "state.cbor"
    let backend = FixtureBackend(active: "gen-1")
    let notes = dir / "notes.txt"
    createDir(dir)
    writeFile(notes, "as selected")
    let held = g("context.file:" & notes)
    proc start(): Host =
      newHost(backend, dir / "workspaces", auditPath = dir / "audit.log",
              clock = testClock, statePath = statePath)
    var h = start()
    defer: h.close()
    let consent = newConnection(chConsent).tap(h)
    let (whole, wholeSecret) = h.createSession(consent, "agent-harbor", @[held])
    let (part, partSecret) = h.createSession(consent, "agent-harbor",
      @[held, g("context.selection")])
    for sid in [whole, part]:
      discard h.captureContextFile(consent, sid, notes, "as selected".toBytes)
    createDir(statePath & ".tmp")
    h.revokeSession(consent, whole)
    h.revokeGrant(consent, part, held)
    removeDir(statePath & ".tmp")
    # Every record about a session names it.
    check h.audit.records.filterIt(it.decision == "revoke").mapIt(
      (it.kind, it.sessionId, it.provider)) == @[
        ("revoke", whole, "agent-harbor"),
        ("revoke-grant", part, "agent-harbor")]
    check h.audit.records.filterIt(it.family == "context").mapIt(
      it.sessionId) == @[whole, part]
    h.close()
    h = start()
    refuses(arSessionNotLive):
      h.attach(newConnection(chProvider).tap(h), whole, wholeSecret)
    h.attach(newConnection(chProvider).tap(h), part, partSecret)
    refuses(arCapabilityNotHeld):
      discard h.captureContextFile(consent.tap(h), part, notes,
                                   "as selected".toBytes)
    discard h.captureIntent(consent, part, "still served",
      @[ContextEntry(grant: g("context.selection"))])
    # Their files were dropped on purpose, which is no loss to report.
    check h.audit.records.countIt(it.decision == "not-restored") == 0

  test "a captured file that is gone is reported, and an older state is read":
    let dir = scratch / "lost-file"
    let statePath = dir / "state.cbor"
    let backend = FixtureBackend(active: "gen-1")
    let notes = dir / "notes.txt"
    createDir(dir)
    writeFile(notes, "as selected")
    proc start(): Host =
      newHost(backend, dir / "workspaces", auditPath = dir / "audit.log",
              clock = testClock, statePath = statePath)
    var h = start()
    defer: h.close()
    let consent = newConnection(chConsent).tap(h)
    let (sid, secret) = h.createSession(consent, "agent-harbor",
                                        @[g("context.file:" & notes)])
    let item = contextItemId(h.captureContextFile(consent, sid, notes,
                                                  "as selected".toBytes)).hex
    removeFile(statePath & ".context" / item)
    # The form before states named their version.
    let state = decodeItem(readFile(statePath).toBytes)
    writeFile(statePath, encodeDeterministic(cMap([
      tp("sessions", state.field("sessions")),
      tp("workspaces", state.field("workspaces")),
      tp("intents", state.field("intents")),
      tp("admitted", state.field("admitted")),
      tp("counter", state.field("counter"))])).toStr)
    for restart in 1 .. 2:
      h.close()
      h = start()
      h.attach(newConnection(chProvider).tap(h), sid, secret)
      check h.audit.records.filterIt(it.decision == "not-restored").mapIt(
        (it.sessionId, it.grant, it.resultDigest)) ==
          @[(sid, "context.file:" & notes, item)]

  test "an attachment the audit log refused is not served":
    let dir = scratch / "refused-attach"
    let backend = FixtureBackend(active: "gen-1")
    createDir(dir)
    let h = newHost(backend, dir / "workspaces", auditPath = dir / "audit.log",
                    clock = testClock)
    let consent = newConnection(chConsent).tap(h)
    let (sid, secret) = h.createSession(consent, "agent-harbor",
                                        EditGrants.mapIt(g(it)))
    let intent = h.captureIntent(consent, sid, "x")
    let conn = newConnection(chProvider).tap(h)
    let (space, reserve) = (h.audit.freeSpace, h.audit.reserveBytes)
    h.audit.freeSpace = proc (dir: string): int64 {.gcsafe.} = reserve
    refuses(arBoundsExceeded): h.attach(conn, sid, secret)
    # The session is suspended now. Further attempts the log refuses write
    # nothing: the reserve is kept for withdrawals.
    let count = h.audit.records.len
    for attempt in 1 .. 3:
      refuses(arBoundsExceeded): h.attach(conn, sid, secret)
    check h.audit.records.len == count
    # Nor does a session whose creation the log refused exist.
    let sessions = h.sessionsOf(consent)
    for attempt in 1 .. MaxSessionsPerUser:
      refuses(arBoundsExceeded):
        discard h.createSession(consent, "agent-harbor", EditGrants.mapIt(g(it)))
    check h.sessionsOf(consent) == sessions
    h.audit.freeSpace = space
    refuses(arNotAttached): discard h.submitPlan(conn,
      Plan(sessionId: sid, intentId: intentId(intent)))
    h.attach(conn, sid, secret)

  when defined(linux):
    test "a full device never replaces the saved state":
      let dir = scratch / "full-device"
      let statePath = dir / "state.cbor"
      let backend = FixtureBackend(active: "gen-1")
      createDir(dir)
      let h = newHost(backend, dir / "workspaces",
                      auditPath = dir / "audit.log", clock = testClock,
                      statePath = statePath)
      defer: h.close()
      let consent = newConnection(chConsent).tap(h)
      let (sid, _) = h.createSession(consent, "agent-harbor", @[])
      let saved = readFile(statePath)
      proc intact(): bool =
        # Reads one byte more than expected at most: a host that moved the
        # link into place would leave an endless file.
        var got = newString(saved.len + 1)
        let f = open(statePath)
        defer: f.close()
        got.setLen(f.readChars(got))
        got == saved
      createSymlink("/dev/full", statePath & ".tmp")
      refuses(arOperationFailed): discard h.captureIntent(consent, sid, "x")
      check intact()
      check not symlinkExists(statePath & ".tmp")
      removeFile(statePath & ".tmp")
      createSymlink("/dev/full", statePath & ".tmp")
      h.revokeSession(consent, sid) # takes effect all the same
      check intact()
      refuses(arSessionNotLive): discard h.captureIntent(consent, sid, "x")

  test "a state a later host wrote is not read":
    let dir = scratch / "later-state"
    let statePath = dir / "state.cbor"
    let backend = FixtureBackend(active: "gen-1")
    createDir(dir)
    let later = encodeDeterministic(cMap([
      tp("version", cUInt(2)), tp("sessions", cArray([])),
      tp("workspaces", cArray([])), tp("intents", cArray([])),
      tp("admitted", cArray([])), tp("counter", cUInt(0))])).toStr
    writeFile(statePath, later)
    refuses(arMalformed):
      discard newHost(backend, dir / "workspaces", clock = testClock,
                      statePath = statePath)
    check readFile(statePath) == later # nor written over
    removeFile(statePath)
    # The host that did not start left the state free.
    newHost(backend, dir / "workspaces", clock = testClock,
            statePath = statePath).close()

  test "one host runs over a state at a time":
    let dir = scratch / "two-hosts"
    let statePath = dir / "state.cbor"
    let auditPath = dir / "audit.log"
    let notes = dir / "notes.txt"
    createDir(dir)
    writeFile(notes, "as selected")
    proc start(workspaces: string): Host =
      newHost(FixtureBackend(active: "gen-1"), workspaces,
              auditPath = auditPath, clock = testClock, statePath = statePath)
    let first = start(dir / "workspaces")
    let consent = newConnection(chConsent).tap(first)
    let (sid, secret) = first.createSession(consent, "agent-harbor",
                                            @[g("context.file:" & notes)])
    let conn = newConnection(chProvider).tap(first)
    first.attach(conn, sid, secret)
    let state = readFile(statePath)
    let audit = readFile(auditPath)
    var why = ""
    try: discard start(dir / "other-workspaces")
    except OSError as e: why = e.msg
    check stateLockPath(statePath) in why
    check readFile(statePath) == state
    check readFile(auditPath) == audit
    check not dirExists(dir / "other-workspaces")
    # The first goes on, its session still active.
    discard first.captureIntent(consent, sid, "go on")
    check first.attachedIntents(conn).len == 1
    first.close()
    let second = start(dir / "workspaces")
    defer: second.close()
    first.close() # nor does it once the second runs
    check second.sessionState(sid) == ssSuspended
    second.attach(newConnection(chProvider).tap(second), sid, secret)
    let item = second.captureContextFile(newConnection(chConsent).tap(second),
      sid, notes, "as selected".toBytes)
    let stored = statePath & ".context" / contextItemId(item).hex
    let taken = readFile(statePath)
    let logged = readFile(auditPath)
    # The closed one serves nothing and writes into nothing that is now the
    # second's.
    refuses(arOperationFailed):
      discard first.captureIntent(consent, sid, "too late")
    refuses(arOperationFailed):
      discard first.execute(conn, default(Digest32).hex)
    refuses(arOperationFailed):
      discard first.captureContextFile(consent, sid, notes,
                                       "as selected".toBytes)
    refuses(arOperationFailed): first.revokeSession(consent, sid)
    first.disconnect(conn)
    check readFile(statePath) == taken
    check readFile(auditPath) == logged
    check fileExists(stored)
    # It did not take the second's lock with it either.
    expect OSError: discard start(dir / "workspaces")

  test "a change the host cannot save is refused and has no effect":
    let dir = scratch / "unsaved"
    let statePath = dir / "state.cbor"
    let backend = FixtureBackend(active: "gen-1")
    let notes = dir / "notes.txt"
    createDir(dir)
    writeFile(notes, "as selected")
    var h = newHost(backend, dir / "workspaces", auditPath = dir / "audit.log",
                    clock = testClock, statePath = statePath)
    defer: h.close()
    let consent = newConnection(chConsent).tap(h)
    let (sid, secret) = h.createSession(consent, "agent-harbor",
                                        @[g("context.file:" & notes)])
    discard h.captureIntent(consent, sid, "saved")
    let conn = newConnection(chProvider).tap(h)
    createDir(statePath & ".tmp") # the next state cannot be written
    refuses(arOperationFailed): h.attach(conn, sid, secret)
    removeDir(statePath & ".tmp")
    h.attach(conn, sid, secret) # the same connection may try again
    let attached = readFile(statePath)
    createDir(statePath & ".tmp")
    refuses(arOperationFailed): discard h.captureIntent(consent, sid, "lost")
    refuses(arOperationFailed):
      discard h.captureContextFile(consent, sid, notes, "as selected".toBytes)
    refuses(arOperationFailed):
      discard h.createSession(consent, "agent-harbor", @[])
    refuses(arOperationFailed):
      h.admitProvider(consent, "alt", default(Digest32))
    check readFile(statePath) == attached
    # The log says of each that it was taken back, and of the attachment
    # that the session was suspended.
    check h.audit.records.filterIt(it.decision == "undone").mapIt(
      it.family & "." & it.kind) == @["intent.capture", "context.capture",
        "session.create", "session.admit"]
    check h.audit.records.countIt(it.decision == "suspend" and
      it.sessionId == sid) == 1
    check h.attachedIntents(conn).mapIt(it.text) == @["saved"]
    check h.contextItemOf(sid, g("context.file:" & notes)) == ""
    check toSeq(walkDir(statePath & ".context")).len == 0
    check not h.isAdmitted("alt")
    removeDir(statePath & ".tmp")
    # The same requests are served once the state can be written.
    discard h.captureContextFile(consent, sid, notes, "as selected".toBytes)
    discard h.captureIntent(consent, sid, "later")
    h.close()
    h = newHost(backend, dir / "workspaces", auditPath = dir / "audit.log",
                clock = testClock, statePath = statePath)
    let back = newConnection(chProvider).tap(h)
    h.attach(back, sid, secret)
    check h.attachedIntents(back).mapIt(it.text) == @["saved", "later"]
    check h.audit.verify

  test "unknown protocol versions, families and request kinds refuse":
    let f = newFixture("versions")
    let c = newConnection(chProvider)
    let early = decodeItem(f.host.handleMessage(c, encodeDeterministic(cMap([
      tp("kind", cText("plan.execute")), tp("plan", cText("00"))]))))
    check early.field("reason").text == "malformed"
    refuses(arUnsupportedProtocol): discard f.host.hello(c, 2, AllFamilies)
    f.host.admitProvider(f.consent, "alt", default(Digest32))
    let (sid, secret) = f.host.createSession(f.consent, "alt", @[
      g("workspace.create:hello"), g("build.run:hello")])
    let narrow = newConnection(chProvider)
    let resp = decodeItem(f.host.handleMessage(narrow, encodeDeterministic(
      cMap([tp("kind", cText("hello")), tp("protocol", cUInt(1)),
            tp("families", cArray([cText("checkout.v1"), cText("build.v9"),
                                   cText("teleport.v1")]))]))))
    check resp.field("outcome").text == "ok"
    check resp.field("families").elems.mapIt(it.text) == @["checkout.v1"]
    f.host.attach(narrow, sid, secret)
    let intent = f.host.captureIntent(f.consent, sid, "x")
    refuses(arUnsupportedFamily): discard f.host.submitPlan(narrow,
      f.planFor(sid, intent, @[op(okBuildRun, "w")], @["build.run:hello"]))
    let unknown = decodeItem(f.host.handleMessage(narrow, encodeDeterministic(
      cMap([tp("kind", cText("system.exec"))]))))
    check unknown.field("reason").text == "unsupported-family"

suite "M0 — audit":
  test "every decision is chained, refusals included, and tampering shows":
    let f = newFixture("audit")
    let (sid, _, conn) = f.session(EditGrants)
    let intent = f.host.captureIntent(f.consent, sid, "x")
    let ws = f.checkout(sid, conn, intent)
    refuses(arCapabilityNotHeld): discard f.host.submitPlan(conn,
      f.planFor(sid, intent, @[op(okTestRun, ws)], @["test.run:hello"]))
    refuses(arWrongChannel): discard f.host.captureIntent(conn, sid, "forged")
    let log = f.host.audit
    check log.verify()
    check log.records.anyIt(it.decision == "refused" and
                            it.reason == "capability-not-held" and
                            it.sessionId == sid)
    check log.records.anyIt(it.decision == "refused" and
                            it.reason == "wrong-channel")
    check log.records.anyIt(it.decision == "grant" and
                            it.grant == "source.write:hello")
    # Execution is recorded before the operation's result.
    let allowed = log.records.mapIt(it.kind & "/" & it.decision)
    check allowed.find("checkout.create/allowed") <
          allowed.find("checkout.create/result")
    # The persisted log reloads to the same chain head.
    check newAuditLog(scratch / "audit" / "audit.log").head == log.head
    var tampered = log.records
    tampered[2].reason = "nothing to see"
    check verify(tampered) == 3
    var dropped = log.records
    dropped.delete(1)
    check verify(dropped) == 1
    # A corrupted file is refused rather than extended.
    let path = scratch / "audit" / "audit.log"
    var bytes = readFile(path)
    bytes[bytes.len div 2] = char(ord(bytes[bytes.len div 2]) xor 0x20)
    writeFile(scratch / "audit" / "corrupt.log", bytes)
    refuses(arAuditCorrupt):
      discard newAuditLog(scratch / "audit" / "corrupt.log")

  test "two writers appending at once never chain to the same record":
    # Spec §"Audit": every append holds the log's lock from reading the
    # last record to the durable write. Two threads, each with its own
    # handle on one file (as two processes would have), append at once.
    const PerWriter = 200
    let path = scratch / "audit" / "shared.log"
    removeFile(path)
    proc writer(args: (string, string)) {.thread.} =
      {.cast(gcsafe).}:
        let log = newAuditLog(args[0])
        for i in 0 ..< PerWriter:
          discard log.append(AuditRecord(time: 1, family: "test",
            kind: args[1], decision: "allowed", reason: $i))
    var threads: array[2, Thread[(string, string)]]
    createThread(threads[0], writer, (path, "a"))
    createThread(threads[1], writer, (path, "b"))
    joinThreads(threads)
    let merged = newAuditLog(path)
    check merged.verify()
    check merged.records.len == 2 * PerWriter
    check merged.records.countIt(it.kind == "a") == PerWriter
    check merged.records.countIt(it.kind == "b") == PerWriter

removeDir(scratch)
