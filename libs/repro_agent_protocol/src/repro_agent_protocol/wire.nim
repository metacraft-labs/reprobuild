## The request/response messages and the frame codec (spec §"Encoding and
## transport").
##
## `handleMessage` decodes one request, calls the typed host entry point,
## and encodes the response. It decides nothing itself: the channel and
## attachment checks live in `host`, so the typed API and the wire API
## cannot disagree about what is allowed.

import std/strutils

import cbor

import ./[types, canonical, host]

const RequestKinds* = [
  ## Every request kind of §"Messages". `handleMessage` serves these and no
  ## other, and the conformance corpus holds a request and a response of each.
  "hello", "session.create", "session.attach", "session.revoke",
  "grant.revoke", "context.capture", "context.fetch", "intent.capture",
  "intent.feedback", "plan.submit", "plan.show", "plan.approve",
  "plan.reject", "plan.execute", "plan.cancel", "evidence.show"]

proc familiesItem(fs: set[Family]): CborItem =
  var items: seq[CborItem]
  for f in fs:
    items.add cText($f & ".v1")
  cArray(items)

proc parseFamilies(v: CborItem): set[Family] =
  ## `<family>.v1` entries. An unknown family or major is not an error in
  ## `Hello` (the peer may be newer); it is simply not served.
  for e in asArray(v, "families", 64):
    let s = asText(e, "family")
    if not s.endsWith(".v1"):
      continue
    for f in Family:
      if $f & ".v1" == s:
        result.incl f

proc okResponse(h: Host; rid: CborItem; extra: openArray[CborPair]): seq[byte] =
  var entries = @[tp("outcome", cText("ok")),
                  tp("auditSeq", cUInt(uint64(h.audit.records.len - 1)))]
  if not rid.isNil:
    entries.add tp("requestId", rid)
  for e in extra:
    entries.add e
  encodeDeterministic(cMap(entries))

proc refusedResponse(h: Host; rid: CborItem; e: ref AgentRefusal): seq[byte] =
  var entries = @[
    tp("outcome", cText("refused")),
    tp("reason", cText($e.reason)),
    tp("detail", cText(e.msg)),
    tp("auditSeq", cUInt(uint64(max(h.audit.records.len - 1, 0))))]
  if not rid.isNil:
    entries.add tp("requestId", rid)
  encodeDeterministic(cMap(entries))

proc encodeEvent*(e: HostEvent): seq[byte] =
  ## An event: `kind` and its fields, and no `outcome`, which is how a
  ## provider tells it from a response (§"Messages").
  case e.kind
  of hePlanDecided:
    var entries = @[tp("kind", cText($e.kind)), tp("plan", cDigest(e.plan)),
      tp("decision", cText(if e.approved: "approved" else: "rejected"))]
    if e.approved:
      entries.add tp("approval", cText(e.approval))
    encodeDeterministic(cMap(entries))
  of heIntentCaptured:
    encodeDeterministic(cMap([tp("kind", cText($e.kind)),
      tp("intent", cDigest(e.intent)), tp("text", cText(e.text)),
      tp("context", encodeContextEntries(e.context))]))

proc requestKind*(request: openArray[byte]): string =
  ## The `kind` of a request, "" when it does not decode. The transport
  ## uses it to serve `plan.cancel` while another request is executing.
  try: asText(decodeRecord(request).field("kind"), "request kind")
  except AgentRefusal, CatchableError: ""

proc handleMessage*(h: Host; conn: Connection;
                    request: openArray[byte]): seq[byte] =
  ## Serve one request. Never raises for peer input: every refusal becomes
  ## a `refused` response naming its reason. A request's `requestId`, an
  ## unsigned integer, is echoed in its response, so a peer that sends
  ## `plan.cancel` while its `plan.execute` runs can tell the two answers
  ## apart (the cancellation is answered first).
  var rid: CborItem = nil
  try:
    let req = decodeRecord(request)
    let ridField = req.field("requestId")
    if not ridField.isNil:
      rid = cUInt(asUInt(ridField, "requestId"))
    let kind = asText(req.field("kind"), "request kind")
    if kind != "hello" and not conn.helloDone:
      refuse(arMalformed, "the first message must be hello")
    if kind notin RequestKinds:
      refuse(arUnsupportedFamily, "unknown request kind " & kind.escape)
    case kind
    of "hello":
      let served = h.hello(conn, asUInt(req.field("protocol"), "protocol"),
                           parseFamilies(req.field("families")))
      h.okResponse(rid, [tp("families", familiesItem(served))])
    of "session.attach":
      h.attach(conn, asText(req.field("session"), "session"),
               asText(req.field("secret"), "secret"))
      var intents: seq[CborItem]
      for i in h.attachedIntents(conn):
        intents.add encodeIntentEntry(i)
      h.okResponse(rid, [tp("intents", cArray(intents))])
    of "session.create":
      var grants: seq[Grant]
      for g in asArray(req.field("grants"), "grants", MaxGrantsPerSession):
        grants.add decodeGrant(g)
      let (sid, secret) = h.createSession(conn,
        asText(req.field("provider"), "provider"), grants)
      h.okResponse(rid, [tp("session", cText(sid)), tp("secret", cText(secret)),
        tp("expiresAt", cUInt(uint64(max(h.session(sid).expiresAt, 0))))])
    of "context.capture":
      let item = h.captureContextFile(conn, asText(req.field("session"),
        "session"), asText(req.field("path"), "path"),
        asBytes(req.field("bytes"), "bytes").toBytes)
      let e = contextEntryOf(item)
      h.okResponse(rid, [tp("grant", encodeGrant(e.grant)),
                         tp("item", cDigest(e.item)),
                         tp("digest", cDigest(e.digest))])
    of "context.fetch":
      let item = h.fetchContextItem(conn, req)
      h.okResponse(rid, [tp("bytes", cBytes(item.bytes)),
                         tp("digest", cDigest(item.digest))])
    of "intent.capture":
      let ctx = req.field("context")
      let items = if ctx.isNil: @[] else: decodeContextEntries(ctx)
      let intent = h.captureIntent(conn, asText(req.field("session"),
        "session"), asText(req.field("text"), "text"), items)
      h.okResponse(rid, [tp("intent", cDigest(intentId(intent)))])
    of "plan.submit":
      let r = h.submitPlan(conn, decodePlanItem(req.field("plan")))
      var idx: seq[CborItem]
      for i in r.approvalRequired:
        idx.add cUInt(uint64(i))
      h.okResponse(rid, [tp("plan", cDigest(r.planId)),
                    tp("approvalRequired", cArray(idx))])
    of "plan.show":
      let p = h.showPlan(conn, asText(req.field("plan"), "plan"))
      h.okResponse(rid, [tp("plan", encodePlanItem(p))])
    of "plan.approve":
      let a = h.approvePlan(conn, asText(req.field("plan"), "plan"))
      h.okResponse(rid, [tp("approval", cText(a))])
    of "plan.reject":
      h.rejectPlan(conn, asText(req.field("plan"), "plan"))
      h.okResponse(rid, [])
    of "plan.execute":
      let ap = req.field("approval")
      let rep = h.execute(conn, asText(req.field("plan"), "plan"),
                          if ap.isNil: "" else: asText(ap, "approval"))
      var rs: seq[CborItem]
      for r in rep.results:
        var e = @[tp("status", cText($r.status)),
                  tp("detail", cText(r.detail)),
                  tp("output", cBytes(r.output.toBytes)),
                  tp("result", cDigest(r.resultId))]
        for (key, value) in [("workspace", r.workspace),
                             ("release", r.release),
                             ("generation", r.generation),
                             ("previous", r.previous)]:
          if value.len > 0:
            e.add tp(key, cText(value))
        rs.add cMap(e)
      h.okResponse(rid, [tp("results", cArray(rs))])
    of "evidence.show":
      let e = h.showEvidence(conn, asText(req.field("session"), "session"),
                             asText(req.field("result"), "result"))
      h.okResponse(rid, [tp("plan", cDigest(e.planId)),
                    tp("index", cUInt(uint64(e.index))),
                    tp("kind", cText($e.kind)), tp("status", cText($e.status)),
                    tp("detail", cText(e.detail)),
                    tp("output", cBytes(e.output.toBytes))])
    of "intent.feedback":
      let intent = h.captureFeedback(conn, asText(req.field("session"),
        "session"), asText(req.field("plan"), "plan"),
        asText(req.field("text"), "text"))
      h.okResponse(rid, [tp("intent", cDigest(intentId(intent)))])
    of "grant.revoke":
      h.revokeGrant(conn, asText(req.field("session"), "session"),
                    decodeGrant(req.field("grant")))
      h.okResponse(rid, [])
    of "session.revoke":
      h.revokeSession(conn, asText(req.field("session"), "session"))
      h.okResponse(rid, [])
    of "plan.cancel":
      let state = h.cancel(conn, asText(req.field("plan"), "plan"))
      h.okResponse(rid, [tp("state", cText(state))])
    else:
      raiseAssert "request kind without a handler: " & kind
  except AgentRefusal as e:
    h.refusedResponse(rid, e)

# ---------------------------------------------------------------------
# Framing: a u32 big-endian length, then one CBOR item.

proc frame*(payload: openArray[byte]): seq[byte] =
  if payload.len > MaxFrameBytes:
    refuse(arBoundsExceeded, "frame larger than 16 MiB")
  let n = uint32(payload.len)
  result = @[byte(n shr 24), byte((n shr 16) and 0xff),
             byte((n shr 8) and 0xff), byte(n and 0xff)]
  result.add payload

proc unframe*(buf: openArray[byte]; pos: var int): seq[byte] =
  ## The next complete frame at `pos`, advancing `pos`; empty with `pos`
  ## unchanged when the frame is not complete yet.
  if buf.len - pos < 4:
    return @[]
  let n = (int(buf[pos]) shl 24) or (int(buf[pos + 1]) shl 16) or
          (int(buf[pos + 2]) shl 8) or int(buf[pos + 3])
  if n > MaxFrameBytes:
    refuse(arBoundsExceeded, "frame larger than 16 MiB")
  if buf.len - pos - 4 < n:
    return @[]
  result = @(buf[pos + 4 ..< pos + 4 + n])
  pos += 4 + n
