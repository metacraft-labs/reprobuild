## Wire message fields an independent provider reads.
##
## A provider written from the protocol's message schemas alone must find what it needs
## in named keys of the host's responses, never by parsing the free text of
## `detail`: the session's expiry in the `session.create` answer, and the
## workspace a `checkout.create` made under the result's `workspace` key.
##
## The host, its codec and its workspace handling are the real code, driven
## through `handleMessage` with deterministic CBOR, exactly the bytes a
## provider would send. The one stand-in is `FixtureBackend`, which makes a
## checkout without running Reprobuild; this test is about the message
## shape, not about what a checkout contains.
##
## Each case carries a control: the same request, checked for what the host
## answered before these fields existed. The other assertions encode the
## specified fields (spec §"Messages"): `expiresAt`; the result keys
## `workspace`, `release`, `generation` and `previous`; and the events
## `plan.decided` and `intent.captured`, sent to the session's current
## attachment only and told from responses by having no `outcome`.

import std/[os, sequtils, strutils, unittest]

import cbor
import repro_agent_protocol
import repro_agent_protocol/transport

type FixtureBackend = ref object of Backend

method createCheckout(b: FixtureBackend; package, root: string): OpResult =
  createDir(root / "src")
  writeFile(root / "src" / "main.c", "int main(void) { return 0; }\n")
  OpResult(status: osCompleted)

method activeGeneration(b: FixtureBackend): string = "gen-1"

method generation(b: FixtureBackend; ws: Workspace; op: Operation): OpResult =
  # What `repro_agent_backend` answers, without building anything.
  case op.kind
  of okGenerationStage:
    OpResult(status: osCompleted, detail: "release=r-1 prefix=p",
             release: "r-1")
  of okGenerationActivate:
    OpResult(status: osCompleted, detail: "generation=gen-2 previous=gen-1",
             generation: "gen-2", previous: "gen-1")
  else:
    OpResult(status: osCompleted, detail: "generation=" & op.target,
             generation: op.target, previous: "gen-2")

let scratch = getTempDir() / "t_agent_wire_message_fields_" &
  $getCurrentProcessId()
removeDir(scratch)
createDir(scratch)

const AllFamilies = {low(Family) .. high(Family)}

proc send(h: Host; c: Connection; entries: openArray[CborPair]): CborItem =
  decodeItem(h.handleMessage(c, encodeDeterministic(cMap(entries))))

proc helloed(h: Host; channel: AgentChannel): Connection =
  result = newConnection(channel)
  let r = h.send(result, [tp("kind", cText("hello")),
                          tp("protocol", cUInt(ProtocolVersion)),
                          tp("families", cArray([cText("checkout.v1"),
                                                 cText("generation.v1")]))])
  doAssert r.field("outcome").text == "ok"

suite "wire message fields":
  let host = newHost(FixtureBackend(), scratch / "workspaces",
                     auditPath = scratch / "audit.log")
  let consent = host.helloed(chConsent)

  proc createSession(): CborItem =
    host.send(consent, [
      tp("kind", cText("session.create")),
      tp("provider", cText("agent-harbor")),
      tp("grants", cArray([encodeGrant(parseGrant("workspace.create:hello"))]))])

  test "session.create answers the session's expiry":
    let r = createSession()
    # Control: the session and its secret are answered today.
    check r.field("outcome").text == "ok"
    check not r.field("session").isNil
    check not r.field("secret").isNil
    # Specified: `expiresAt`, measured on the host's clock.
    check not r.field("expiresAt").isNil

  test "a checkout result names its workspace under `workspace`":
    let s = createSession()
    let sid = s.field("session").text
    let provider = host.helloed(chProvider)
    check host.send(provider, [tp("kind", cText("session.attach")),
                               tp("session", cText(sid)),
                               tp("secret", s.field("secret"))]).
      field("outcome").text == "ok"
    let intent = host.send(consent, [tp("kind", cText("intent.capture")),
                                     tp("session", cText(sid)),
                                     tp("text", cText("edit hello"))])
    let plan = Plan(sessionId: sid,
                    intentId: intent.field("intent").asDigest("intent"),
                    baseGeneration: "gen-1",
                    operations: @[Operation(kind: okCheckoutCreate,
                                            target: "hello")],
                    declaredCapabilities: @[parseGrant("workspace.create:hello")])
    let sub = host.send(provider, [tp("kind", cText("plan.submit")),
                                   tp("plan", encodePlanItem(plan))])
    check sub.field("outcome").text == "ok"
    let pid = sub.field("plan").asDigest("plan").hex
    let ex = host.send(provider, [tp("kind", cText("plan.execute")),
                                  tp("plan", cText(pid))])
    check ex.field("outcome").text == "ok"
    let res = ex.field("results").asArray("results", 64)[0]
    # Control: today the workspace id is the result's `detail` text.
    let ws = res.field("detail").text
    check ws.len > 0
    # Specified: the same id under its own key.
    check not res.field("workspace").isNil
    if not res.field("workspace").isNil:
      check res.field("workspace").text == ws


  proc attachedSession(grants: seq[string]): tuple[sid, secret: string;
      provider: Connection; events: ref seq[HostEvent]] =
    let s = host.send(consent, [
      tp("kind", cText("session.create")),
      tp("provider", cText("agent-harbor")),
      tp("grants", cArray(grants.mapIt(encodeGrant(parseGrant(it)))))])
    let sid = s.field("session").text
    let provider = host.helloed(chProvider)
    let events = new seq[HostEvent]
    provider.onEvent = proc (e: HostEvent) {.gcsafe.} =
      {.cast(gcsafe).}: events[].add e
    doAssert host.send(provider, [tp("kind", cText("session.attach")),
                                  tp("session", cText(sid)),
                                  tp("secret", s.field("secret"))]).
      field("outcome").text == "ok"
    (sid, s.field("secret").text, provider, events)

  proc capture(sid, text: string): Digest32 =
    host.send(consent, [tp("kind", cText("intent.capture")),
                        tp("session", cText(sid)), tp("text", cText(text))]).
      field("intent").asDigest("intent")

  proc submit(provider: Connection; sid: string; iid: Digest32;
              kind: OperationKind; target, grant: string): CborItem =
    host.send(provider, [tp("kind", cText("plan.submit")),
      tp("plan", encodePlanItem(Plan(sessionId: sid, intentId: iid,
        baseGeneration: "gen-1",
        operations: @[Operation(kind: kind, target: target)],
        declaredCapabilities: @[parseGrant(grant)])))])

  test "generation results name the release, the generation and the previous":
    let (sid, _, provider, events) = attachedSession(@["workspace.create:hello"])
    let iid = capture(sid, "ship it")
    let co = provider.submit(sid, iid, okCheckoutCreate, "hello",
                             "workspace.create:hello")
    let ws = host.send(provider, [tp("kind", cText("plan.execute")),
      tp("plan", cText(co.field("plan").asDigest("plan").hex))]).
      field("results").asArray("results", 64)[0].field("workspace").text
    proc approvedRun(kind: OperationKind; target, scope: string): CborItem =
      let sub = provider.submit(sid, iid, kind, target,
                                "system.generation:" & scope)
      let pid = sub.field("plan").asDigest("plan").hex
      let a = host.send(consent, [tp("kind", cText("plan.approve")),
                                  tp("plan", cText(pid))])
      host.send(provider, [tp("kind", cText("plan.execute")),
        tp("plan", cText(pid)), tp("approval", a.field("approval"))]).
        field("results").asArray("results", 64)[0]
    let staged = approvedRun(okGenerationStage, ws, "stage")
    check staged.field("detail").text.startsWith("release=") # control
    check staged.field("release").text == "r-1"
    check staged.field("workspace").isNil
    let active = approvedRun(okGenerationActivate, "r-1", "activate")
    check active.field("generation").text == "gen-2"
    check active.field("previous").text == "gen-1"
    let back = approvedRun(okGenerationRollback, "gen-1", "rollback")
    check back.field("generation").text == "gen-1"
    check back.field("previous").text == "gen-2"
    # Each approval reached the provider as `plan.decided`.
    check events[].countIt(it.kind == hePlanDecided and it.approved) == 3

  test "a client tells an event from a response by its missing outcome":
    let ev = encodeEvent(HostEvent(kind: heIntentCaptured,
                                   intent: default(Digest32), text: "t"))
    check decodeItem(ev).field("outcome").isNil
    check decodeItem(ev).field("kind").text == "intent.captured"
    check isEventFrame(ev)
    let decided = encodeEvent(HostEvent(kind: hePlanDecided,
      plan: default(Digest32), approved: true, approval: "a-1"))
    check isEventFrame(decided)
    check decodeItem(decided).field("decision").text == "approved"
    # A response, ok or refused, is not an event.
    check not isEventFrame(encodeDeterministic(cMap([
      tp("outcome", cText("ok")), tp("auditSeq", cUInt(0))])))
    check not isEventFrame(encodeDeterministic(cMap([
      tp("outcome", cText("refused")), tp("reason", cText("malformed")),
      tp("detail", cText("")), tp("auditSeq", cUInt(0))])))

  test "plan.decided and intent.captured reach the current attachment only":
    let (sid, secret, provider, events) =
      attachedSession(@["workspace.create:hello"])
    let iid = capture(sid, "make it blue")
    check events[].len == 1
    check events[0].kind == heIntentCaptured
    check events[0].intent == iid
    check events[0].text == "make it blue"
    # The encoded event: `kind`, its fields, and no `outcome`.
    let enc = decodeItem(encodeEvent(events[0]))
    check enc.field("kind").text == "intent.captured"
    check enc.field("outcome").isNil
    check enc.field("intent").asDigest("intent") == iid
    check enc.field("text").text == "make it blue"
    # A plan that needs the user is approved; another is rejected.
    proc rollbackPlan(target: string): string =
      let sub = provider.submit(sid, iid, okGenerationRollback, target,
                                "system.generation:rollback")
      check sub.field("approvalRequired").asArray("a", 64).len == 1
      sub.field("plan").asDigest("plan").hex
    let p1 = rollbackPlan("gen-0")
    let a = host.send(consent, [tp("kind", cText("plan.approve")),
                                tp("plan", cText(p1))]).field("approval").text
    check events[^1].kind == hePlanDecided
    check events[^1].plan.hex == p1
    check events[^1].approved
    check events[^1].approval == a
    let ev = decodeItem(encodeEvent(events[^1]))
    check ev.field("decision").text == "approved"
    check ev.field("approval").text == a
    check ev.field("outcome").isNil
    let p2 = rollbackPlan("gen-00")
    check host.send(consent, [tp("kind", cText("plan.reject")),
                              tp("plan", cText(p2))]).
      field("outcome").text == "ok"
    check events[^1].plan.hex == p2
    check not events[^1].approved
    let rej = decodeItem(encodeEvent(events[^1]))
    check rej.field("decision").text == "rejected"
    check rej.field("approval").isNil
    # A second connection proves the secret and replaces the first: the
    # replaced one receives nothing more, its replacement everything.
    let n = events[].len
    let next = host.helloed(chProvider)
    let nextEvents = new seq[HostEvent]
    next.onEvent = proc (e: HostEvent) {.gcsafe.} =
      {.cast(gcsafe).}: nextEvents[].add e
    check host.send(next, [tp("kind", cText("session.attach")),
                           tp("session", cText(sid)),
                           tp("secret", cText(secret))]).
      field("outcome").text == "ok"
    discard capture(sid, "and green")
    check events[].len == n
    check nextEvents[].len == 1
    check nextEvents[0].text == "and green"

removeDir(scratch)
