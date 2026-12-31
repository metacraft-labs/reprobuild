## Agent integration protocol v1 conformance vectors
## (ReproOS-Agent-Harbor-Integration M7: "publish the integration protocol
## and conformance suite independently of Agent Harbor implementation
## internals").
##
## `libs/repro_agent_protocol/conformance/agent-v1.vectors` is a plain-text
## corpus any provider implementation can run without this code: each
## vector names an operation, its input (hex bytes or text), and the exact
## expected output, which is an identity, a canonical form, a grant list
## or a refusal code. This test checks that this implementation reproduces
## every committed vector byte for byte. An alternative provider (and
## Agent Harbor's client) proves wire agreement by passing the same file.
##
## Operations:
## - `plan-id`: input is a CBOR plan; expect its `PlanId` hex or a refusal.
## - `intent-id`: input is a CBOR intent; expect its `IntentId` hex.
## - `grant`: input is grant text; expect its canonical text or a refusal.
## - `rel-path`: input is a path; expect `ok` or `refuse:path-escape`.
## - `required-grants`: input is a CBOR operation, then `|`, then the
##   package of its target workspace; expect the grants it exercises,
##   comma-separated, or a refusal.
## - `audit-digest`: input is a CBOR audit record; expect its digest hex.
## - `frame`: input is payload hex; expect the framed bytes hex.
## - `context-digest`: input is a file's bytes in hex; expect the digest a
##   context entry and a `context.fetch` response carry for it.
## - `request`, `response`, `event`: input is one message in CBOR
##   diagnostic notation (RFC 8949 section 8: maps, arrays, text, unsigned
##   integers and `h'..'` byte strings); expect its encoded bytes hex,
##   before framing. There is a request and a response of every request
##   kind, a refusal, and every event. The identifiers are made up; the
##   keys and the value types are what counts, and "the message vectors have
##   the shape the host reads and writes" compares them with a real host's.
##
## Regenerate (only when the protocol deliberately changes) with
##   nim c -r -d:writeAgentVectors libs/repro_agent_protocol/tests/t_agent_protocol_conformance_vectors.nim
## and review the diff: a changed vector is a wire-format change.

import std/[json, os, sequtils, strutils, tables, unittest]

import cbor
import repro_agent_protocol

const VectorFile = currentSourcePath().parentDir.parentDir / "conformance" /
  "agent-v1.vectors"

proc hexOf(b: openArray[byte]): string =
  const h = "0123456789abcdef"
  for x in b:
    result.add h[int(x shr 4)]
    result.add h[int(x and 0x0f)]

proc unhex(s: string): seq[byte] =
  for i in countup(0, s.len - 2, 2):
    result.add byte(parseHexInt(s[i .. i + 1]))

proc diag(v: CborItem): string =
  ## CBOR diagnostic notation, for the item kinds messages use.
  case v.kind
  of ckUInt: $v.arg
  of ckText: escapeJson(v.text)
  of ckBytes: "h'" & hexOf(v.bytes) & "'"
  of ckArray: "[" & v.elems.mapIt(diag(it)).join(", ") & "]"
  of ckMap: "{" & v.entries.mapIt(diag(it.key) & ": " & diag(it.val)).
    join(", ") & "}"
  else: raise newException(ValueError, "no message uses " & $v.kind)

proc parseDiag(s: string; i: var int): CborItem =
  proc skipSeparators(i: var int) =
    while i < s.len and s[i] in {' ', ',', ':'}: inc i
  skipSeparators(i)
  case s[i]
  of '"':
    let start = i
    inc i
    while s[i] != '"':
      if s[i] == '\\': inc i
      inc i
    inc i
    result = cText(parseJson(s[start ..< i]).getStr)
  of 'h':
    let stop = s.find('\'', i + 2)
    result = cBytes(unhex(s[i + 2 ..< stop]))
    i = stop + 1
  of '0' .. '9':
    let start = i
    while i < s.len and s[i] in Digits: inc i
    result = cUInt(uint64(parseBiggestUInt(s[start ..< i])))
  of '[':
    inc i
    var elems: seq[CborItem]
    skipSeparators(i)
    while s[i] != ']':
      elems.add parseDiag(s, i)
      skipSeparators(i)
    inc i
    result = cArray(elems)
  of '{':
    inc i
    var entries: seq[CborPair]
    skipSeparators(i)
    while s[i] != '}':
      let key = parseDiag(s, i)
      entries.add cPair(key, parseDiag(s, i))
      skipSeparators(i)
    inc i
    result = cMap(entries)
  else: raise newException(ValueError, "diagnostic notation at " & $i)

proc parseDiag(s: string): CborItem =
  var i = 0
  result = parseDiag(s, i)
  doAssert i == s.len, "text after the message"

type Vector = object
  name, op, input, expect: string

proc run(v: Vector): string =
  ## The output of `v.op` on `v.input`, in the vector's expect syntax.
  try:
    case v.op
    of "plan-id": planId(decodePlan(unhex(v.input))).hex
    of "intent-id": intentId(decodeIntent(unhex(v.input))).hex
    of "grant": $parseGrant(v.input)
    of "rel-path":
      if isCanonicalRelPath(v.input): "ok"
      else: "refuse:" & $arPathEscape
    of "required-grants":
      let bar = v.input.find('|')
      let op = decodeOperation(decodeRecord(unhex(v.input[0 ..< bar])))
      var names: seq[string]
      for g in requiredGrants(op, v.input[bar + 1 .. ^1]):
        names.add $g
      names.join(",")
    of "audit-digest":
      recordDigest(decodeAuditRecord(unhex(v.input))).hex
    of "frame": hexOf(frame(unhex(v.input)))
    of "context-digest": id(ContextBytesContext, unhex(v.input)).hex
    of "request", "response", "event":
      hexOf(encodeDeterministic(parseDiag(v.input)))
    else: "unknown-op"
  except AgentRefusal as e:
    "refuse:" & $e.reason

# ---------------------------------------------------------------------
# The corpus, as built from this implementation. Kept in code so that a
# regeneration is reviewable as a diff of the committed file.

proc op(kind: OperationKind; target: string;
        args: openArray[(string, string)] = []): Operation =
  result = Operation(kind: kind, target: target)
  for (n, v) in args:
    result.args.add OpArg(name: n, value: v)

proc d32(seed: byte): Digest32 =
  for i in 0 ..< 32:
    result[i] = seed xor byte(i)

proc samplePlan(): Plan =
  Plan(sessionId: "s1-0011223344556677", intentId: d32(7),
       baseGeneration: "gen-1",
       operations: @[
         op(okSourceWrite, "w2-aabbcc",
            {"content": "int main(void){return 0;}\n", "path": "src/main.c"}),
         op(okBuildRun, "w2-aabbcc"),
         op(okGenerationStage, "w2-aabbcc")],
       declaredCapabilities: @[parseGrant("build.run:hello"),
                               parseGrant("source.write:hello"),
                               parseGrant("system.generation:stage")],
       evidence: @[d32(9)])

proc planItemWith(p: Plan; key: string; value: CborItem): CborItem =
  ## The plan's map with `key` replaced (or added), for refusal vectors.
  result = encodePlanItem(p)
  var found = false
  for e in result.entries.mitems:
    if e.key.text == key:
      e.val = value
      found = true
  if not found:
    result.entries.add tp(key, value)

proc messages(): seq[(string, string, CborItem)] =
  ## `(op, name, message)`: a request and a response of every kind, a
  ## refusal, and every event. A response and its request have one name.
  const
    sid = "s1-0011223344556677"
    ws = "w2-aabbcc"
    approval = "00112233445566778899aabbccddeeff"
  let
    secret = "5e".repeat(32)
    plan = samplePlan()
    pid = planId(plan)
    contents = "remember the milk\n".toBytes
    item = ContextItem(sessionId: sid,
                       grant: parseGrant("context.file:/home/u/notes.txt"),
                       digest: id(ContextBytesContext, contents),
                       capturedAt: 1_800_000_000, bytes: contents)
    entries = @[contextEntryOf(item),
                ContextEntry(grant: parseGrant("context.selection"))]
    intent = Intent(sessionId: sid, text: "make the tab strip shorter",
                    contextItems: entries, capturedAt: 1_800_000_001)
    iid = cDigest(intentId(intent))
    context = encodeContextEntries(entries)
  var res: seq[(string, string, CborItem)]
  proc req(name: string; fields: openArray[CborPair]) =
    res.add ("request", name,
             cMap(@[tp("kind", cText(name.split(' ')[0]))] & @fields))
  proc ok(name: string; seqNo: int; fields: openArray[CborPair]) =
    res.add ("response", name, cMap(@[tp("outcome", cText("ok")),
      tp("auditSeq", cUInt(uint64(seqNo)))] & @fields))
  proc opResult(output: string; made: openArray[CborPair]): CborItem =
    cMap(@[tp("status", cText("completed")), tp("detail", cText("")),
           tp("output", cBytes(output.toBytes)), tp("result", cDigest(d32(9)))] &
         @made)

  req "hello", [tp("protocol", cUInt(ProtocolVersion)),
                tp("families", cArray([cText("checkout.v1"),
                                       cText("generation.v1")]))]
  ok "hello", 0, [tp("families", cArray([cText("checkout.v1"),
                                         cText("generation.v1")]))]
  req "session.create", [tp("provider", cText("agent-harbor")),
    tp("grants", cArray([cText("context.file:/home/u/notes.txt"),
      cText("context.selection"), cText("workspace.create:hello")]))]
  ok "session.create", 4, [tp("session", cText(sid)),
    tp("secret", cText(secret)), tp("expiresAt", cUInt(1_800_028_800))]
  req "session.attach", [tp("session", cText(sid)), tp("secret", cText(secret))]
  ok "session.attach", 9, [tp("intents", cArray([cMap([tp("intent", iid),
    tp("text", cText(intent.text)), tp("context", context)])]))]
  req "session.revoke", [tp("session", cText(sid))]
  ok "session.revoke", 30, []
  req "grant.revoke", [tp("session", cText(sid)),
                       tp("grant", cText("context.selection"))]
  ok "grant.revoke", 29, []
  req "context.capture", [tp("session", cText(sid)),
    tp("path", cText("/home/u/notes.txt")), tp("bytes", cBytes(contents))]
  ok "context.capture", 5, [tp("grant", encodeGrant(item.grant)),
    tp("item", cDigest(contextItemId(item))), tp("digest", cDigest(item.digest))]
  req "context.fetch", [tp("session", cText(sid)),
                        tp("item", cDigest(contextItemId(item)))]
  ok "context.fetch", 10, [tp("bytes", cBytes(contents)),
                           tp("digest", cDigest(item.digest))]
  req "intent.capture", [tp("session", cText(sid)),
    tp("text", cText(intent.text)), tp("context", context)]
  ok "intent.capture", 6, [tp("intent", iid)]
  req "intent.feedback", [tp("session", cText(sid)),
    tp("plan", cText(pid.hex)), tp("text", cText("a little less"))]
  ok "intent.feedback", 24, [tp("intent", cDigest(d32(11)))]
  req "plan.submit", [tp("plan", encodePlanItem(plan))]
  ok "plan.submit", 11, [tp("plan", cDigest(pid)),
                         tp("approvalRequired", cArray([cUInt(2)]))]
  req "plan.show", [tp("plan", cText(pid.hex))]
  ok "plan.show", 12, [tp("plan", encodePlanItem(plan))]
  req "plan.approve", [tp("plan", cText(pid.hex))]
  ok "plan.approve", 13, [tp("approval", cText(approval))]
  req "plan.reject", [tp("plan", cText(pid.hex))]
  ok "plan.reject", 14, []
  req "plan.execute", [tp("plan", cText(pid.hex)), tp("requestId", cUInt(7))]
  ok "plan.execute", 16, [tp("requestId", cUInt(7)), tp("results", cArray([
    opResult("", [tp("workspace", cText(ws))])]))]
  req "plan.execute of an approved stage", [tp("plan", cText(pid.hex)),
                                            tp("approval", cText(approval))]
  ok "plan.execute of an approved stage", 18, [tp("results", cArray([
    opResult("", [tp("release", cText("r-1"))])]))]
  req "plan.execute of an approved activation", [tp("plan", cText(pid.hex)),
    tp("approval", cText(approval))]
  ok "plan.execute of an approved activation", 20, [tp("results", cArray([
    opResult("", [tp("generation", cText("gen-2")),
                  tp("previous", cText("gen-1"))])]))]
  req "plan.cancel", [tp("plan", cText(pid.hex)), tp("requestId", cUInt(8))]
  ok "plan.cancel", 21, [tp("requestId", cUInt(8)),
                         tp("state", cText("withdrawn"))]
  req "evidence.show", [tp("session", cText(sid)),
                        tp("result", cText(d32(9).hex))]
  ok "evidence.show", 22, [tp("plan", cDigest(pid)), tp("index", cUInt(0)),
    tp("kind", cText("checkout.create")), tp("status", cText("completed")),
    tp("detail", cText(ws)), tp("output", cBytes([]))]
  res.add ("response", "refusal", cMap([tp("outcome", cText("refused")),
    tp("reason", cText("unknown-target")), tp("detail", cText("no such item")),
    tp("auditSeq", cUInt(23)), tp("requestId", cUInt(9))]))
  for (name, e) in [
      ("plan.decided, approved", HostEvent(kind: hePlanDecided, plan: pid,
                                           approved: true, approval: approval)),
      ("plan.decided, rejected", HostEvent(kind: hePlanDecided, plan: pid)),
      ("intent.captured", HostEvent(kind: heIntentCaptured,
        intent: intentId(intent), text: intent.text, context: entries))]:
    res.add ("event", name, decodeItem(encodeEvent(e)))
  res

proc corpus(): seq[Vector] =
  let p = samplePlan()
  let canonical = encodePlan(p)
  result.add Vector(name: "canonical plan", op: "plan-id",
                    input: hexOf(canonical))
  var unsortedCaps = p
  unsortedCaps.declaredCapabilities = @[parseGrant("system.generation:stage"),
                                        parseGrant("build.run:hello"),
                                        parseGrant("source.write:hello")]
  result.add Vector(name: "capability order does not change the identity",
                    op: "plan-id", input: hexOf(encodePlan(unsortedCaps)))
  var swapped = p
  swapped.operations = @[p.operations[1], p.operations[0], p.operations[2]]
  result.add Vector(name: "operation order changes the identity",
                    op: "plan-id", input: hexOf(encodePlan(swapped)))
  # Faithful (non-deterministic) encoding of the same map: keys in
  # insertion order instead of bytewise order.
  result.add Vector(name: "non-deterministic key order",
                    op: "plan-id", input: hexOf(encodeItem(encodePlanItem(p))))
  result.add Vector(name: "unknown key", op: "plan-id", input: hexOf(
    encodeDeterministic(p.planItemWith("x-note", cText("hi")))))
  result.add Vector(name: "unsorted capability array", op: "plan-id",
    input: hexOf(encodeDeterministic(p.planItemWith("capabilities", cArray([
      cText("system.generation:stage"), cText("build.run:hello")])))))
  # The order of the table of capabilities is not the order of a plan.
  result.add Vector(name: "capabilities in the vocabulary's order",
    op: "plan-id",
    input: hexOf(encodeDeterministic(p.planItemWith("capabilities", cArray([
      cText("source.write:hello"), cText("build.run:hello"),
      cText("system.generation:stage")])))))
  result.add Vector(name: "a capability listed twice", op: "plan-id",
    input: hexOf(encodeDeterministic(p.planItemWith("capabilities", cArray([
      cText("build.run:hello"), cText("build.run:hello")])))))
  # Grants without a scope, one text that begins with another, and a scope
  # beyond ASCII, whose bytes sort after every ASCII letter.
  var shapes = p
  shapes.declaredCapabilities = @[
    parseGrant("context.file:/home/\u00fc/a"),
    parseGrant("context.file:/home/u/a/b"),
    parseGrant("context.file:/home/u/a"), parseGrant("context.active-app"),
    parseGrant("build.run:hello2"), parseGrant("build.run:hello")]
  result.add Vector(name: "capabilities in the order of their text",
                    op: "plan-id", input: hexOf(encodePlan(shapes)))
  result.add Vector(name: "unknown operation kind", op: "plan-id",
    input: hexOf(encodeDeterministic(p.planItemWith("operations", cArray([
      cMap([tp("kind", cText("system.exec")), tp("target", cText("x")),
            tp("args", cMap([]))])])))))
  result.add Vector(name: "unknown capability kind", op: "plan-id",
    input: hexOf(encodeDeterministic(p.planItemWith("capabilities",
      cArray([cText("system.root")])))))
  result.add Vector(name: "ill-scoped capability", op: "plan-id",
    input: hexOf(encodeDeterministic(p.planItemWith("capabilities",
      cArray([cText("source.write:../etc")])))))
  var many: seq[CborItem]
  for i in 0 .. MaxOperationsPerPlan:
    many.add encodeOperation(op(okBuildRun, "w"))
  result.add Vector(name: "too many operations", op: "plan-id",
    input: hexOf(encodeDeterministic(p.planItemWith("operations",
      cArray(many)))))
  result.add Vector(name: "digest of the wrong width", op: "plan-id",
    input: hexOf(encodeDeterministic(p.planItemWith("intent",
      cBytes([1'u8, 2, 3])))))

  let intent = Intent(sessionId: "s1-0011223344556677",
                      text: "make the tab strip shorter",
                      contextItems: @[
                        ContextEntry(grant: parseGrant("context.active-app")),
                        ContextEntry(grant: parseGrant("context.selection"))],
                      capturedAt: 1_800_000_000)
  result.add Vector(name: "intent", op: "intent-id",
                    input: hexOf(encodeIntent(intent)))
  var withFile = intent
  let selected = "remember the milk\n".toBytes
  withFile.contextItems.add contextEntryOf(ContextItem(
    sessionId: intent.sessionId,
    grant: parseGrant("context.file:/home/u/notes.txt"),
    digest: id(ContextBytesContext, selected), capturedAt: 1_799_999_999,
    bytes: selected))
  result.add Vector(name: "intent citing a captured file", op: "intent-id",
                    input: hexOf(encodeIntent(withFile)))
  result.add Vector(name: "intent whose file entry names no item",
    op: "intent-id", input: hexOf(encodeDeterministic(cMap([
      tp("session", cText(intent.sessionId)), tp("text", cText(intent.text)),
      tp("capturedAt", cUInt(1_800_000_000)), tp("context", cArray([
        cMap([tp("grant", cText("context.file:/home/u/notes.txt"))])]))]))))
  var nfd = intent
  nfd.text = "café"
  result.add Vector(name: "intent text is hashed as given (NFD differs)",
                    op: "intent-id", input: hexOf(encodeIntent(nfd)))

  for g in ["context.active-app", "context.package:hello",
            "context.file:/home/u/notes.txt", "context.screenshot:out-1",
            "workspace.create:hello", "source.read:hello",
            "source.write:lib.foo+bar-2_x", "build.run:hello",
            "test.run:hello", "debug.attach:hello", "preview.run:hello",
            "desktop.automate:hello", "network.egress:crates-io",
            "credentials.use:github:main", "system.generation:stage",
            "system.generation:activate", "system.generation:rollback",
            "remix.publish:private", "remix.publish:export",
            "remix.publish:marketplace",
            "system.root", "context.selection:x", "context.active-app:",
            "source.write:", "source.write:../x", "source.write:a/b",
            "source.write:-x", "context.file:relative", "context.file:/a/../b",
            "context.file:/", "system.generation:all", "remix.publish:public",
            "network.egress:a b", "build.run:" & "x".repeat(129)]:
    result.add Vector(name: "grant " & g.escape, op: "grant", input: g)

  for path in ["src/main.c", "a", "a/b/c.txt", ".hidden", "a..b", "..",
               ".", "../x", "a/../b", "/abs", "a//b", "a/", "./a", "a\\b",
               "", "a/.", "x/" & "y".repeat(256)]:
    result.add Vector(name: "path " & path.escape, op: "rel-path", input: path)

  for (o, pkg) in [
      (op(okOwnershipResolve, "active-app"), ""),
      (op(okOwnershipResolve, "firefox"), ""),
      (op(okCheckoutCreate, "firefox"), ""),
      (op(okCheckoutReapply, "firefox", {"release": "00"}), ""),
      (op(okSourceList, "w1", {"path": "."}), "firefox"),
      (op(okSourceDiff, "w1"), "firefox"),
      (op(okSourceWrite, "w1", {"path": "a", "content": "b"}), "firefox"),
      (op(okBuildRun, "w1"), "firefox"),
      (op(okBuildRun, "w1", {"network": "crates-io"}), "firefox"),
      (op(okTestRun, "w1"), "firefox"),
      (op(okPreviewStart, "w1", {"automate": "1", "debug": "1"}), "firefox"),
      (op(okGenerationStage, "w1"), "firefox"),
      (op(okGenerationActivate, "gen-2"), ""),
      (op(okGenerationRollback, "gen-1"), ""),
      (op(okRemixCapture, "w1"), "firefox"),
      (op(okRemixExport, "w1"), "firefox"),
      (op(okRemixSubmit, "w1", {"credential": "registry-main"}), "firefox"),
      (op(okRemixSubmit, "w1"), "firefox"),
      (op(okRemixCompose, "firefox", {"releases": "aa,bb"}), ""),
      (op(okBuildRun, "w1", {"network": "../etc"}), "firefox")]:
    result.add Vector(name: "required grants of " & $o.kind &
                      (if o.args.len > 0: " with " & $o.args.len & " args"
                       else: "") & " on " & o.target,
                      op: "required-grants",
                      input: hexOf(encodeDeterministic(encodeOperation(o))) &
                        "|" & pkg)

  result.add Vector(name: "audit record", op: "audit-digest",
    input: hexOf(encodeRecord(AuditRecord(seq: 3, prevDigest: d32(1),
      time: 1_800_000_000, sessionId: "s1", provider: "agent-harbor",
      family: "plan", kind: "submit", decision: "refused",
      reason: "capability-not-held"))))
  result.add Vector(name: "frame", op: "frame", input: "a0")
  result.add Vector(name: "empty frame", op: "frame", input: "")
  result.add Vector(name: "context bytes", op: "context-digest",
                    input: hexOf("remember the milk\n".toBytes))
  for (op, name, message) in messages():
    result.add Vector(name: op & " " & name, op: op, input: diag(message))
  for v in result.mitems:
    v.expect = run(v)

proc render(vs: seq[Vector]): string =
  result = "# Agent integration protocol v1 conformance vectors. Generated by\n" &
    "# libs/repro_agent_protocol/tests/t_agent_protocol_conformance_vectors.nim;\n" &
    "# see its header for the operations. Each vector: name, op, input, expect.\n"
  for v in vs:
    result.add "\nname: " & v.name & "\nop: " & v.op & "\ninput: " & v.input &
      "\nexpect: " & v.expect & "\n"

proc parse(text: string): seq[Vector] =
  var cur: Vector
  var open = false
  for line in text.splitLines:
    if line.startsWith("#"):
      continue
    if line.len == 0:
      if open:
        result.add cur
        cur = Vector()
        open = false
      continue
    let colon = line.find(": ")
    let (k, v) =
      if colon < 0: (line.strip(chars = {':'}), "")
      else: (line[0 ..< colon], line[colon + 2 .. ^1])
    open = true
    case k
    of "name": cur.name = v
    of "op": cur.op = v
    of "input": cur.input = v
    of "expect": cur.expect = v
    else: doAssert false, "unknown vector field " & k
  if open:
    result.add cur

when defined(writeAgentVectors):
  createDir(VectorFile.parentDir)
  writeFile(VectorFile, render(corpus()))
  echo "wrote ", VectorFile

suite "M7 — agent protocol v1 conformance vectors":
  let committed = parse(readFile(VectorFile))

  test "this implementation reproduces every committed vector":
    check committed.len > 50
    for v in committed:
      checkpoint v.name
      check run(v) == v.expect

  test "the committed corpus is the one this implementation generates":
    check render(corpus()) == readFile(VectorFile)

  test "the corpus covers acceptance and every refusal it claims to":
    var refusals: seq[string]
    for v in committed:
      if v.expect.startsWith("refuse:"):
        refusals.add v.expect
    for r in ["refuse:malformed", "refuse:unsupported-family",
              "refuse:unknown-capability", "refuse:bad-scope",
              "refuse:bounds-exceeded", "refuse:path-escape"]:
      checkpoint r
      check r in refusals
    # Set order does not move the identity; operation order does.
    check committed[0].expect == committed[1].expect
    check committed[0].expect != committed[2].expect
    # The first plan holds capabilities whose text order is not the
    # vocabulary's, and lists them in text order.
    let caps = decodeItem(unhex(committed[0].input)).field("capabilities")
    check caps.elems.mapIt(it.text) == @["build.run:hello",
      "source.write:hello", "system.generation:stage"]
    for v in committed:
      if v.name == "capabilities in the order of their text":
        check decodeItem(unhex(v.input)).field("capabilities").elems.mapIt(
          it.text) == @["build.run:hello", "build.run:hello2",
            "context.active-app", "context.file:/home/u/a",
            "context.file:/home/u/a/b", "context.file:/home/\u00fc/a"]

# ---------------------------------------------------------------------
# The message vectors against a real host.

type VectorBackend = ref object of Backend

method createCheckout(b: VectorBackend; package, root: string): OpResult =
  createDir(root)
  OpResult(status: osCompleted)

method activeGeneration(b: VectorBackend): string = "gen-1"

method generation(b: VectorBackend; ws: Workspace; op: Operation): OpResult =
  if op.kind == okGenerationStage:
    OpResult(status: osCompleted, release: "r-1")
  else:
    OpResult(status: osCompleted, generation: "gen-2", previous: "gen-1")

proc shape(v: CborItem): string =
  ## The keys and value types of a message, without its values; a 32-byte
  ## string is an identity.
  case v.kind
  of ckUInt: "uint"
  of ckText: "text"
  of ckBytes: (if v.bytes.len == 32: "id" else: "bytes")
  of ckArray: "[" & v.elems.mapIt(shape(it)).deduplicate.join(" ") & "]"
  of ckMap: "{" & v.entries.mapIt(it.key.text & ":" & shape(it.val)).
    join(" ") & "}"
  else: "?"

suite "M7 — the message vectors and the host agree":
  let scratch = getTempDir() / "t_agent_message_vectors_" &
    $getCurrentProcessId()
  removeDir(scratch)
  createDir(scratch)
  var inCorpus: Table[string, string] ## "<op> <name>" to shape
  for v in parse(readFile(VectorFile)):
    if v.op in ["request", "response", "event"]:
      inCorpus[v.name] = shape(decodeItem(unhex(v.expect)))

  test "there is a request and a response of every kind, and every event":
    for kind in RequestKinds:
      checkpoint kind
      check inCorpus.hasKey("request " & kind)
      check inCorpus.hasKey("response " & kind)
    for kind in HostEventKind:
      checkpoint $kind
      check toSeq(inCorpus.keys).anyIt(it.startsWith("event " & $kind))
    check inCorpus.hasKey("response refusal")

  test "the message vectors have the shape the host reads and writes":
    let host = newHost(VectorBackend(), scratch / "workspaces",
                       auditPath = scratch / "audit.log")
    let consent = newConnection(chConsent)
    let provider = newConnection(chProvider)
    var events: seq[HostEvent]
    provider.onEvent = proc (e: HostEvent) {.gcsafe.} =
      {.cast(gcsafe).}: events.add e
    var seen: seq[string]
    proc call(name: string; c: Connection;
              fields: openArray[CborPair]): CborItem =
      ## Send one request, and compare it and its answer with the vectors.
      let bytes = encodeDeterministic(cMap(
        @[tp("kind", cText(name.split(' ')[0]))] & @fields))
      result = decodeItem(host.handleMessage(c, bytes))
      checkpoint name & ": " & diag(result)
      check result.field("outcome").text == "ok"
      check shape(decodeItem(bytes)) == inCorpus["request " & name]
      check shape(result) == inCorpus["response " & name]
      seen.add name
    let hello = [tp("protocol", cUInt(ProtocolVersion)),
                 tp("families", cArray([cText("checkout.v1"),
                                        cText("generation.v1")]))]
    discard call("hello", consent, hello)
    discard call("hello", provider, hello)
    let notes = scratch / "notes.txt"
    writeFile(notes, "contents")
    let s = call("session.create", consent, [
      tp("provider", cText("agent-harbor")),
      tp("grants", cArray(["context.file:" & notes, "context.selection",
                           "workspace.create:hello"].mapIt(cText(it))))])
    let sid = s.field("session")
    let e = call("context.capture", consent, [tp("session", sid),
      tp("path", cText(notes)), tp("bytes", cBytes("contents".toBytes))])
    let context = cArray([
      cMap(["grant", "item", "digest"].mapIt(tp(it, e.field(it)))),
      cMap([tp("grant", cText("context.selection"))])])
    proc capture(): CborItem =
      call("intent.capture", consent, [tp("session", sid),
        tp("text", cText("x")), tp("context", context)]).field("intent")
    let iid = capture()
    discard call("session.attach", provider, [tp("session", sid),
                                              tp("secret", s.field("secret"))])
    discard capture() # now with an attachment, which gets the event
    discard call("context.fetch", provider, [tp("session", sid),
                                             tp("item", e.field("item"))])
    proc planOf(ops: seq[Operation]; caps: seq[string]): CborItem =
      encodePlanItem(Plan(sessionId: sid.text,
        intentId: iid.asDigest("intent"), baseGeneration: "gen-1",
        operations: ops, declaredCapabilities: caps.mapIt(parseGrant(it))))
    proc submit(o: Operation; cap: string): CborItem =
      ## Not a comparison: an array that is empty here is not in the vector.
      let r = decodeItem(host.handleMessage(provider, encodeDeterministic(
        cMap([tp("kind", cText("plan.submit")),
              tp("plan", planOf(@[o], @[cap]))]))))
      check r.field("outcome").text == "ok"
      cText(r.field("plan").asDigest("plan").hex)
    let done = call("plan.execute", provider, [
      tp("plan", submit(op(okCheckoutCreate, "hello"),
                        "workspace.create:hello")), tp("requestId", cUInt(1))])
    let made = done.field("results").elems[0]
    discard call("evidence.show", consent, [tp("session", sid),
      tp("result", cText(made.field("result").asDigest("result").hex))])
    proc approve(plan: CborItem): CborItem =
      call("plan.approve", consent, [tp("plan", plan)]).field("approval")
    for (name, o, cap) in [
        ("stage", op(okGenerationStage, made.field("workspace").text),
         "system.generation:stage"),
        ("activation", op(okGenerationActivate, "r-1"),
         "system.generation:activate")]:
      let p = submit(o, cap)
      let a = approve(p)
      discard call("plan.execute of an approved " & name, provider,
                   [tp("plan", p), tp("approval", a)])
    # A plan with every field filled, as the vector has it.
    let full = Plan(sessionId: sid.text, intentId: iid.asDigest("intent"),
      baseGeneration: "gen-1", operations: @[
        op(okCheckoutReapply, "hello", {"release": "r-1"}),
        op(okGenerationRollback, "gen-0")],
      declaredCapabilities: @[parseGrant("workspace.create:hello"),
                              parseGrant("system.generation:rollback")],
      evidence: @[made.field("result").asDigest("result")])
    proc submitRequest(plan: Plan): CborItem =
      cMap([tp("kind", cText("plan.submit")), tp("plan", encodePlanItem(plan))])
    proc submitFull(): CborItem =
      let r = decodeItem(host.handleMessage(provider,
        encodeDeterministic(submitRequest(full))))
      check shape(r) == inCorpus["response plan.submit"]
      seen.add "plan.submit"
      cText(r.field("plan").asDigest("plan").hex)
    # `args` maps the operation's own argument names, so inside `plan` the
    # keys are compared, and around it the shape without `plan`.
    proc keys(v: CborItem): seq[string] = v.entries.mapIt(it.key.text)
    proc around(v: CborItem): string =
      shape(cMap(v.entries.filterIt(it.key.text != "plan")))
    let p = submitFull()
    let shown = decodeItem(host.handleMessage(consent, encodeDeterministic(
      cMap([tp("kind", cText("plan.show")), tp("plan", p)]))))
    var compared = 0
    for v in parse(readFile(VectorFile)):
      if v.name in ["request plan.submit", "response plan.show"]:
        let message = decodeItem(unhex(v.expect))
        check keys(message.field("plan")) == keys(shown.field("plan"))
        check around(message) == around(
          if v.op == "response": shown else: submitRequest(full))
        inc compared
    check compared == 2
    check inCorpus["request plan.show"] == shape(cMap([
      tp("kind", cText("plan.show")), tp("plan", p)]))
    seen.add "plan.show"
    discard call("plan.reject", consent, [tp("plan", p)])
    discard call("plan.cancel", provider, [tp("plan", submitFull()),
                                           tp("requestId", cUInt(2))])
    discard call("intent.feedback", consent, [tp("session", sid),
      tp("plan", p), tp("text", cText("less"))])
    let refused = decodeItem(host.handleMessage(provider, encodeDeterministic(
      cMap([tp("kind", cText("plan.execute")), tp("plan", p),
            tp("requestId", cUInt(3))]))))
    check shape(refused) == inCorpus["response refusal"]
    discard call("grant.revoke", consent, [tp("session", sid),
                                           tp("grant", cText("context.selection"))])
    discard call("session.revoke", consent, [tp("session", sid)])
    for kind in RequestKinds:
      checkpoint kind
      check kind in seen
    var eventsSeen: seq[string]
    for ev in events:
      eventsSeen.add shape(decodeItem(encodeEvent(ev)))
    for name, s in inCorpus:
      if name.startsWith("event "):
        checkpoint name
        check s in eventsSeen
    removeDir(scratch)
