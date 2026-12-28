## What a statement may be about, and what a reader does with one that it
## can't read (`Remix-Protocol.md` §"Statements", "What a statement may be
## about"). Real keys, signatures and logs.

import std/[enumutils, sequtils, strutils, unittest]

import repro_remix
import repro_peer_cache/auth as peerAuth

proc kid(k: PeerKeypair): Digest32 = Digest32(keyIdOf(k))
proc d32(seed: byte): Digest32 =
  for i in 0 ..< 32: result[i] = seed xor byte(i)

let logKey = generateKeypair()
let author = generateKeypair()
let quorum = @[generateKeypair(), generateKeypair()]
let trust = TrustConfig(logKeys: @[kid(logKey)], policyKeys: quorum.mapIt(kid(it)),
                        policyThreshold: 2)

proc refusal(f: proc ()): string =
  result = "accepted"
  try: f()
  except RemixError as e: result = $e.reason

proc made(kind: StatementKind; about: SubjectKind; scope: seq[string];
          supersedes = default(Digest32)): string =
  ## Whether it can be signed, and whether it is read back.
  let st = Statement(kind: kind, subjectKind: about, subject: d32(1), scope: scope,
    supersedes: supersedes, issuer: (if kind in PersonalKinds: d32(2) else: default(Digest32)))
  refusal(proc () = doAssert decodeStatement(newStatementEnvelope(st).body) == st)

const
  Hex = repeat("0", 64)
  Commitments = @["keys:" & Hex, "owners:" & Hex, "policy:" & Hex]

suite "Remix statements — only what something acts on":

  test "each kind has its subjects":
    let subjects = {
      skPublication: (newSeq[string](), {sbRelease}),
      skBuildEvidence: (@["lock:" & Hex, "platform:x86_64-linux"], {sbRelease}),
      skTestEvidence: (@["lock:" & Hex, "platform:x86_64-linux"], {sbRelease}),
      skReview: (@["files"], {sbRelease}), skVouch: (@["files"], {sbRelease}),
      skAttestedInference: (@["files"], {sbRelease}), skYank: (newSeq[string](), {sbRelease}),
      skVerdict: (@["block"], {sbRelease, sbKey}), skRevocation: (@["block"], {sbRelease, sbKey}),
      skLogCheckpoint: (Commitments, {sbLog}), skWitness: (@["append-only"], {sbStatement})}
    check subjects.len == enumutils.items(StatementKind).toSeq.len
    for (kind, row) in subjects:
      for about in enumutils.items(SubjectKind):
        checkpoint $kind & " about " & $about
        check made(kind, about, row[0]) == (if about in row[1]: "accepted" else: $rrMalformed)

  test "each kind has its scope words":
    let up = "upstream:" & Hex & ":" & Hex
    let (lock, other) = ("lock:" & repeat("1", 64), "lock:" & Hex)
    for (kind, about, good, bad) in [
        (skPublication, sbRelease, @["", "namespace:a", "namespace:0a._-"],
         @["namespace:", "namespace:a namespace:b", "files", "namespace:!!", "namespace:-a", "namespace:A"]),
        (skBuildEvidence, sbRelease, @[lock & " platform:x86_64-linux", lock & " platform:a.b-new_os"],
         @["", lock, "platform:x86_64-linux", other & " " & lock & " platform:x86_64-linux",
           lock & " platform:aarch64-linux platform:x86_64-linux", "files " & lock & " platform:x86_64-linux",
           "lock: platform:x86_64-linux", "lock:a platform:x86_64-linux",
           lock[0 ..< ^1] & "A platform:x86_64-linux", lock & "0 platform:x86_64-linux",
           lock & " platform:", lock & " platform:linux", lock & " platform:x86-64-linux",
           lock & " platform:X86-linux", lock & " platform:amd64-linux", lock & " platform:arm64-linux"]),
        (skTestEvidence, sbRelease, @[lock & " platform:x86_64-linux"], @["", lock, "platform:x86_64-linux"]),
        (skReview, sbRelease, @["files", "packages", "files packages permissions"], @["", "file", "block"]),
        (skVouch, sbRelease, @["permissions"], @["", "all"]),
        (skAttestedInference, sbRelease, @["files permissions"], @["", "certified"]),
        (skYank, sbRelease, @[""], @["block", "files"]),
        (skVerdict, sbRelease, @["", "block", "warn", "block warn"], @["allow", "Block", "block note"]),
        (skVerdict, sbKey, @["", "block"], @["warn", "block warn"]),
        (skRevocation, sbRelease, @["", "block"], @["warn"]),
        (skRevocation, sbKey, @["", "block"], @["warn"]),
        (skLogCheckpoint, sbLog, @[Commitments.join(" "), Commitments.join(" ") & " " & up],
         @["", Commitments[0 .. 1].join(" "), Commitments.join(" ") & " policy:x", "a " & Commitments.join(" ")]),
        (skWitness, sbStatement, @["append-only", "append-only projection"], @["", "projection", "append-only x"])]:
      for (list, expected) in {good: "accepted", bad: $rrMalformed}:
        for words in list:
          checkpoint $kind & " about " & $about & ": " & words
          check made(kind, about, words.splitWhitespace) == expected

  test "a review without scope words only withdraws one, and is never counted":
    for kind in [skReview, skVouch]:
      check made(kind, sbRelease, @[]) == $rrMalformed
      check made(kind, sbRelease, @[], supersedes = d32(9)) == "accepted"
      let st = Statement(kind: kind, subjectKind: sbRelease, supersedes: d32(9))
      check st.isWithdrawal
      check not stateForStatement(st)[0]
      check stateForStatement(Statement(kind: kind, scope: @["files"])) ==
        (true, if kind == skReview: vsReviewed else: vsLowConfidence)

  test "a field that the kind doesn't use has to be empty, one it uses filled":
    proc asWritten(st: Statement): string =
      refusal(proc () = doAssert decodeStatement(encodeStatement(st)) == st)
    let vouch = Statement(kind: skVouch, subjectKind: sbRelease, subject: d32(1),
      issuer: d32(2), scope: @["files"])
    let verdict = Statement(kind: skVerdict, subjectKind: sbRelease, subject: d32(1),
      policy: d32(3), supersedes: d32(4), scope: @["block"])
    let publication = Statement(kind: skPublication, subjectKind: sbRelease, subject: d32(1))
    for st in [vouch, verdict, publication]: check asWritten(st) == "accepted"
    var bad = vouch
    bad.issuer = default(Digest32)
    check asWritten(bad) == $rrMalformed
    bad = verdict
    bad.issuer = d32(2)
    check asWritten(bad) == $rrMalformed
    bad = vouch
    bad.policy = d32(3)
    check asWritten(bad) == $rrMalformed
    bad = publication
    bad.supersedes = d32(4)
    check asWritten(bad) == $rrMalformed
    bad = publication
    bad.treeSize = 1
    check asWritten(bad) == $rrNonCanonical

  test "evidence and extensions are ascending, and each piece says what it is":
    proc asWritten(evidence: seq[BlobRef]; extensions: seq[string] = @[]): string =
      let st = Statement(kind: skVouch, subjectKind: sbRelease, subject: d32(1), issuer: d32(2),
        scope: @["files"], evidence: evidence,
        extensions: extensions.mapIt(Extension(id: it, payload: @[1'u8])))
      refusal(proc () = doAssert decodeStatement(encodeStatement(st)) == st)
    proc piece(n: byte; mediaType = "text/plain"; size = 1'u64): BlobRef =
      BlobRef(id: d32(n), mediaType: mediaType, size: size)
    check asWritten(@[piece(1), piece(2)]) == "accepted"
    check asWritten(@[piece(2), piece(1)]) == $rrUnsorted
    check asWritten(@[piece(1), piece(1)]) == $rrUnsorted
    check asWritten(@[piece(1, mediaType = "")]) == $rrInvalidText
    check asWritten(@[piece(1, mediaType = "text plain")]) == $rrInvalidText
    check asWritten(@[piece(1, size = 0)]) == $rrInvalidText
    check asWritten(@[piece(1, size = MaxBlobBytes + 1)]) == $rrBound
    check asWritten(@[], @["a", "b"]) == "accepted"
    check asWritten(@[], @["b", "a"]) != "accepted"
    check asWritten(@[], @["a", "a"]) != "accepted"
    check asWritten(@[], @[""]) != "accepted"

type Changed = proc (body: var seq[byte])

proc altered(change: Changed; kind = skVerdict; about = sbRelease; subject: Digest32;
             scope = @["block"]; supersedes = default(Digest32); signers = quorum;
             issuer = default(Digest32)): Envelope =
  ## A signed statement as a newer version might write it.
  var body = encodeStatement(Statement(kind: kind, subjectKind: about, subject: subject,
    scope: scope, supersedes: supersedes, issuer: issuer))
  change(body)
  result = Envelope(schemaVersion: RemixSchemaVersion, recordKind: rkStatement, body: body)
  for k in signers: result.signEnvelope(k)

proc kindIs(n: uint8): Changed = (proc (b: var seq[byte]) = b[0] = n)
proc subjectIs(n: uint8): Changed = (proc (b: var seq[byte]) = b[1] = n)
proc otherWord(b: var seq[byte]) =
  ## `block` becomes `blocl`, a word that v1 doesn't know.
  let at = b.mapIt(char(it)).join.find("block")
  b[at + 4] = byte('l')
proc readAs(body: seq[byte]): string = refusal(proc () = discard decodeStatement(body))
proc same(b: var seq[byte]) = discard
proc cutShort(b: var seq[byte]) = b.setLen 40

suite "Remix statements — one that this version can't read":

  setup:
    var l = initLocalLog(logKey)
    discard l.append(entrySigned(KeyLogEntry(operation: klGenesis, algorithm: saEcdsaP256,
      publicKey: @(author.publicKey), roles: {roleAuthor, roleManage}), @[author]))
    var env = newManifestEnvelope(Manifest(remixName: "u/r", version: "1", intent: "i",
      license: "MIT", authors: @[kid(author)]))
    env.signEnvelope(author)
    let at = l.append(env)
    let id = Digest32(releaseId(env))
    proc accepted(): string =
      ## What a client that trusts the quorum decides about the release.
      let cp = l.checkpoint()
      try:
        let s = verifySecurityState(l.evidence(cp), trust)
        let d = acceptRelease(AcceptanceInput(release: l.logged(at, cp), security: s))
        if d.accepted: "accepted" else: $d.reason
      except RemixError as e: "checkpoint: " & $e.reason

    proc extended(critical = false): Envelope =
      ## The checkpoint as a later version might sign it, with an extension.
      var st = decodeStatement(l.checkpoint().body)
      st.extensions = @[Extension(id: "later", critical: false, payload: @[1'u8])]
      var body = encodeStatement(st)
      if critical: body[body.mapIt(char(it)).join.find("later") - 5] = 1
      result = Envelope(schemaVersion: RemixSchemaVersion, recordKind: rkStatement, body: body)
      result.signEnvelope(logKey)
    proc decided(cp: Envelope): string =
      ## What a client says to the release under this checkpoint.
      refusal(proc () =
        let s = verifySecurityState(l.evidence(cp), trust)
        doAssert acceptRelease(AcceptanceInput(release: l.logged(at, cp), security: s)).accepted)

  test "reserved and unknown numbers are read as unknown":
    for n in [0'u8, 6, 10, 11, 12, 16]:
      checkpoint $n
      check readAs(altered(kindIs(n), subject = id).body) == $rrUnknownVocabulary
    for n in [0'u8, 2, 3, 7]:
      checkpoint "subject " & $n
      check readAs(altered(subjectIs(n), subject = id).body) == $rrUnknownVocabulary

  test "in the committed list, an unreadable verdict or revocation is a block":
    for (kind, about, subject) in [(skVerdict, sbRelease, id), (skRevocation, sbRelease, id),
                                   (skVerdict, sbKey, kid(author)), (skRevocation, sbKey, kid(author))]:
      checkpoint $kind & " about " & $about
      let bad = altered(otherWord, kind, about, subject)
      check readAs(bad.body) == $rrMalformed
      let before = l
      check accepted() == "accepted"
      discard l.append(bad)
      check accepted() == $rrBlockedByPolicy
      # It is lifted, and displaced, like any other.
      discard l.append(altered(same, kind, about, subject, scope = @[]))
      check accepted() == "accepted"
      l = before
      discard l.append(bad)
      discard l.append(altered(same, kind, about, subject, scope = @[],
                               supersedes = envelopeIdentity(bad)))
      check accepted() == "accepted"
      l = before

  test "it takes the place of the statement it names, like any other":
    for (kind, signers, by) in [(skVerdict, quorum, default(Digest32)),
                                (skYank, @[author], kid(author))]:
      checkpoint $kind
      let before = l
      let first = altered(same, kind, subject = id, signers = signers, issuer = by,
                          scope = (if kind == skVerdict: @["block"] else: @[]))
      discard l.append(first)
      # Of a yank only a critical extension can't be read.
      var bad = altered(otherWord, subject = id, supersedes = envelopeIdentity(first))
      if kind == skYank:
        var body = encodeStatement(Statement(kind: skYank, subjectKind: sbRelease, subject: id,
          issuer: by, supersedes: envelopeIdentity(first),
          extensions: @[Extension(id: "later", critical: false, payload: @[1'u8])]))
        body[body.mapIt(char(it)).join.find("later") - 5] = 1
        bad = Envelope(schemaVersion: RemixSchemaVersion, recordKind: rkStatement, body: body)
        bad.signEnvelope(author)
      check readAs(bad.body) != "accepted"
      discard l.append(bad)
      let effective = effectiveStatements(verifySecurityState(l.evidence(l.checkpoint()), trust))
      check effective.isDisplaced(envelopeIdentity(first))
      check not effective.isDisplaced(envelopeIdentity(bad))
      l = before

  test "it still needs the quorum":
    discard l.append(altered(otherWord, subject = id, signers = @[quorum[0]]))
    check accepted() == "accepted"

  test "an unreadable yank by the author is a yank":
    # What v1 can't read is a critical extension.
    let st = Statement(kind: skYank, subjectKind: sbRelease, subject: id, issuer: kid(author),
      extensions: @[Extension(id: "later", critical: false, payload: @[1'u8])])
    var body = encodeStatement(st)
    let word = body.mapIt(char(it)).join.find("later")
    # Its flag stands between the offset of its name and that of its payload.
    body[word - 5] = 1
    var bad = Envelope(schemaVersion: RemixSchemaVersion, recordKind: rkStatement, body: body)
    bad.signEnvelope(author)
    check readAs(bad.body) == $rrUnknownCriticalExtension
    discard l.append(bad)
    let cp = l.checkpoint()
    let s = verifySecurityState(l.evidence(cp), trust)
    check effectiveStatements(s).yanksOf(s, id, @[kid(author)]) == @[envelopeIdentity(bad)]
    check accepted() == "accepted"

  test "a committed yank that its issuer didn't sign refuses the checkpoint":
    let yank = altered(same, skYank, subject = id, scope = @[], signers = @[author],
                       issuer = kid(author))
    let before = l
    discard l.append(yank)
    check accepted() == "accepted"
    l = before
    discard l.append(altered(same, skYank, subject = id, scope = @[], signers = @[quorum[0]],
                             issuer = kid(author)))
    check accepted() == "checkpoint: " & $rrMissingAuthorSignature

  test "in the committed list, any other unreadable statement refuses the checkpoint by name":
    for (what, bad) in {"kind 10": altered(kindIs(10), subject = id),
                        "a claim": altered(kindIs(6), subject = id),
                        "bytes that don't decode": altered(cutShort,
                          subject = id),
                        "a verdict about something new": altered(subjectIs(7), subject = id),
                        "a yank about a key": altered(subjectIs(4),
                          skYank, subject = id, scope = @[], issuer = kid(author))}:
      checkpoint what
      let before = l
      let pos = l.append(bad)
      # The list names it, as the log of a newer version would.
      var p = before.projection()
      p.policy.add CommittedEntry(identity: envelopeIdentity(bad), position: uint64(pos))
      var cp = newStatementEnvelope(Statement(kind: skLogCheckpoint, subjectKind: sbLog,
        subject: kid(logKey), treeSize: uint64(l.size), rootHash: l.log.root(),
        scope: securityScope(p)))
      cp.signEnvelope(logKey)
      let ev = SecurityEvidence(checkpoint: cp, policy: p.policy, heads: p.heads,
        owners: p.owners, committed: @[l.logged(pos, cp)])
      var said = ""
      try: discard verifySecurityState(ev, trust)
      except RemixError as e:
        said = e.msg
        check e.reason == rrUnknownVocabulary
      check toHex(envelopeIdentity(bad)) in said
      check "a newer version may understand it" in said
      l = before

  test "outside the list it has no effect, and only a claim leaves the projection attested":
    for (kind, attested) in {6'u8: true, 10'u8: false, 16'u8: false}:
      checkpoint $kind
      let before = l
      discard l.append(altered(kindIs(kind), subject = id))
      check accepted() == "accepted"
      let (ok, w) = attest(quorum[0], l.records, l.checkpoint(), kid(logKey))
      check ok
      check ("projection" in decodeStatement(w.body).scope) == attested
      l = before

  test "a checkpoint with an unknown non-critical extension is accepted and attested":
    let cp = extended()
    check decided(cp) == "accepted"
    let (ok, w) = attest(quorum[0], l.records, cp, kid(logKey))
    check ok
    check decodeStatement(w.body).scope == @["append-only", "projection"]

  test "a checkpoint with an unknown critical extension is refused by client and witness":
    let cp = extended(critical = true)
    check readAs(cp.body) == $rrUnknownCriticalExtension
    var ev = l.evidence(l.checkpoint())
    ev.checkpoint = cp
    check refusal(proc () = discard verifySecurityState(ev, trust)) == $rrUnknownCriticalExtension
    check refusal(proc () = discard attest(quorum[0], l.records, cp, kid(logKey))) ==
      $rrUnknownCriticalExtension

  test "two checkpoints of one size that differ in an extension are no equivocation":
    let pair = [l.checkpoint(), extended()]
    check envelopeIdentity(pair[0]) != envelopeIdentity(pair[1])
    let read = pair.mapIt(verifyCheckpoint(it, trust.logKeys))
    for (a, b) in [(0, 1), (1, 0)]:
      check checkConsistency(read[a], read[b], l.log.consistencyProof(l.size, l.size))[0]
      check not verifyEquivocationEvidence(EquivocationEvidence(a: read[a], b: read[b]), trust.logKeys)
      # One client that sees them in this order installs under both.
      let memory = newSecurityMemory()
      for cp in [pair[a], pair[b]]:
        check decided(cp) == "accepted"
        let s = verifySecurityState(l.evidence(cp), trust)
        check not memory.contradicts(s)
        memory.remember(s)
