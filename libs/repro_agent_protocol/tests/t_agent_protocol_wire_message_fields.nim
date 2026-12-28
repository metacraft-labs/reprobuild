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

  test "a context item crosses the wire by id, and a resume recovers it":
    let dir = scratch / "home"
    createDir(dir)
    let notes = dir / "notes.txt"
    writeFile(notes, "as selected")
    let grant = "context.file:" & notes
    let (sid, secret, provider, events) =
      attachedSession(@[grant, "context.selection"])
    proc ok(r: CborItem): CborItem =
      check r.field("outcome").text == "ok"
      r
    proc reason(r: CborItem): string =
      if r.field("reason").isNil: "none" else: r.field("reason").text
    let captured = ok host.send(consent, [tp("kind", cText("context.capture")),
      tp("session", cText(sid)), tp("path", cText(notes)),
      tp("bytes", cBytes("as selected".toBytes))])
    check captured.field("grant").text == grant
    let item = captured.field("item")
    let digest = captured.field("digest")
    check digest.asDigest("digest") ==
      id(ContextBytesContext, "as selected".toBytes)
    # A provider cannot hand the host a file.
    check host.send(provider, [tp("kind", cText("context.capture")),
      tp("session", cText(sid)), tp("path", cText(notes)),
      tp("bytes", cBytes("x".toBytes))]).reason == "wrong-channel"
    let entry = cMap([tp("grant", cText(grant)), tp("item", item),
                      tp("digest", digest)])
    let selection = cMap([tp("grant", cText("context.selection"))])
    proc cite(entries: openArray[CborItem]): CborItem =
      host.send(consent, [tp("kind", cText("intent.capture")),
        tp("session", cText(sid)), tp("text", cText("summarise")),
        tp("context", cArray(entries))])
    # Entries that do not have the specified shape, or name another item.
    check cite([cText(grant)]).reason == "malformed"
    check cite([cMap([tp("grant", cText(grant))])]).reason == "malformed"
    check cite([cMap([tp("grant", cText("context.selection")),
      tp("item", item), tp("digest", digest)])]).reason == "malformed"
    check cite([cMap([tp("grant", cText(grant)), tp("item", digest),
      tp("digest", digest)])]).reason == "unknown-target"
    check cite([selection, selection]).reason == "malformed"
    check events[].len == 0 # none of the refused ones reached the provider
    # The order of a request's entries does not matter.
    let iid = ok(cite([selection, entry])).field("intent").asDigest("intent")
    let expected = encodeDeterministic(cArray([entry, selection]))
    check events[].len == 1
    let ev = decodeItem(encodeEvent(events[0]))
    check encodeDeterministic(ev.field("context")) == expected
    # The event carries a reference, never the contents.
    check "as selected" notin encodeEvent(events[0]).toStr

    proc fetch(c: Connection; session: string; item: CborItem): CborItem =
      host.send(c, [tp("kind", cText("context.fetch")),
                    tp("session", cText(session)), tp("item", item)])
    proc fetches(): seq[AuditRecord] =
      host.audit.records.filterIt(it.family == "context" and
                                  it.kind == "fetch" and it.sessionId == sid)
    writeFile(notes, "changed after the selection")
    let got = ok fetch(provider, sid, item)
    check got.field("bytes").asBytes("bytes") == "as selected"
    check got.field("digest").asDigest("digest") == digest.asDigest("digest")
    # The response cites the one record of this delivery.
    check fetches().len == 1
    check fetches()[0].seq == got.field("auditSeq").asUInt("auditSeq")
    check fetches()[0].grant == grant
    check fetches()[0].resultDigest == digest.asDigest("digest").hex
    check fetch(provider, sid, digest).reason == "unknown-target"
    # A malformed fetch is refused and recorded like any other, and its
    # answer cites its own record.
    for bad in [cText("x"), cBytes(newSeq[byte](31))]:
      let before = fetches().len
      let r = fetch(provider, sid, bad)
      check r.reason == "malformed"
      check fetches().len == before + 1
      check fetches()[^1].decision == "refused"
      check fetches()[^1].seq == r.field("auditSeq").asUInt("auditSeq")
    check fetch(consent, sid, item).reason == "wrong-channel"
    # Another session's provider learns nothing from the id.
    let (otherSid, _, other, _) = attachedSession(@["context.selection"])
    check fetch(other, otherSid, item).reason == "unknown-target"
    check fetch(other, sid, item).reason == "not-attached"

    # The provider comes back without its state.
    host.disconnect(provider)
    let back = host.helloed(chProvider)
    let at = ok host.send(back, [tp("kind", cText("session.attach")),
      tp("session", cText(sid)), tp("secret", cText(secret))])
    let intents = at.field("intents").asArray("intents", 64)
    check intents.len == 1
    check intents[0].field("intent").asDigest("intent") == iid
    check intents[0].field("text").text == "summarise"
    check encodeDeterministic(intents[0].field("context")) == expected
    let again = intents[0].field("context").elems[0].field("item")
    check ok(fetch(back, sid, again)).field("bytes").asBytes("bytes") ==
      "as selected"
    check fetches().countIt(it.decision == "allowed") == 2
    # Revoking the grant withdraws the item; the intent stays listed.
    check host.send(consent, [tp("kind", cText("grant.revoke")),
      tp("session", cText(sid)), tp("grant", cText(grant))]).
      field("outcome").text == "ok"
    check fetch(back, sid, item).reason == "unknown-target"
    check host.attachedIntents(back).len == 1

  test "an intent the audit log refused never reaches the provider":
    let (sid, secret, provider, events) = attachedSession(@["context.selection"])
    let before = host.audit.freeSpace
    let reserve = host.audit.reserveBytes
    host.audit.freeSpace = proc (dir: string): int64 {.gcsafe.} = reserve
    let refused = host.send(consent, [tp("kind", cText("intent.capture")),
      tp("session", cText(sid)), tp("text", cText("not accepted"))])
    host.audit.freeSpace = before
    check refused.field("reason").text == "bounds-exceeded"
    check events[].len == 0
    discard capture(sid, "accepted") # control: the next one is
    host.disconnect(provider)
    let back = host.helloed(chProvider)
    let at = host.send(back, [tp("kind", cText("session.attach")),
      tp("session", cText(sid)), tp("secret", cText(secret))])
    check at.field("intents").elems.mapIt(it.field("text").text) ==
      @["accepted"]

  test "a session with a long history still resumes in one frame":
    let (sid, secret, provider, _) = attachedSession(@["context.selection"])
    let text = "x".repeat(MaxIntentTextBytes - 8)
    let count = MaxFrameBytes div MaxIntentTextBytes + 8
    for i in 0 ..< count:
      discard capture(sid, align($i, 8, '0') & text)
    host.disconnect(provider)
    let back = host.helloed(chProvider)
    let raw = host.handleMessage(back, encodeDeterministic(cMap([
      tp("kind", cText("session.attach")), tp("session", cText(sid)),
      tp("secret", cText(secret))])))
    check raw.len <= MaxAttachIntentsBytes + 1024
    let r = decodeItem(raw)
    check r.field("outcome").text == "ok"
    let intents = r.field("intents").elems
    # The newest are kept, in order; the oldest are left out, and only
    # because one more would not have fitted.
    check intents.len < count
    let listed = encodeDeterministic(r.field("intents")).len
    check listed <= MaxAttachIntentsBytes
    check listed + encodeDeterministic(intents[0]).len > MaxAttachIntentsBytes
    for i, e in intents:
      check e.field("text").text.startsWith(
        align($(count - intents.len + i), 8, '0'))

removeDir(scratch)
