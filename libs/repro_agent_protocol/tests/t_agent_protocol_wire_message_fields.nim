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
## already answers today, which must pass. The other assertions encode the
## specified fields. This test lives on a `provisional/` branch, not in the
## suite: it fails until the host sends those fields, and the change that
## makes it pass moves it into the suite.

import std/[os, unittest]

import cbor
import repro_agent_protocol

type FixtureBackend = ref object of Backend

method createCheckout(b: FixtureBackend; package, root: string): OpResult =
  createDir(root / "src")
  writeFile(root / "src" / "main.c", "int main(void) { return 0; }\n")
  OpResult(status: osCompleted)

method activeGeneration(b: FixtureBackend): string = "gen-1"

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
                          tp("families", cArray([cText("checkout.v1")]))])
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

removeDir(scratch)
