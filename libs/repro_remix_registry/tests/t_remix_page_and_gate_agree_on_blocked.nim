## A release page shows a release as blocked or revoked, with the cause, and
## offers no installation, exactly when the install gate refuses it
## (`Remix-Protocol.md` §"Blocking", `Remix-Experience-Journeys.md`
## §"Visible states").
##
## One real registry, read over HTTP: the page's states come from `viewFor`
## and `deriveStates`, the gate's answer from the offline bundle and
## `planFromOffline`, the way an installation takes.

import std/[os, sequtils, strutils, tables, tempfiles, times, unittest]

import repro_remix
import repro_remix_registry
import repro_peer_cache/auth as peerAuth

proc kid(k: PeerKeypair): Digest32 = Digest32(keyIdOf(k))
proc d32(seed: byte): Digest32 =
  for i in 0 ..< 32: result[i] = seed xor byte(i)

let logKey = generateKeypair()
let quorum = [generateKeypair(), generateKeypair()]
let alice = generateKeypair()
let outcast = generateKeypair()
let careless = generateKeypair()
let spare = generateKeypair()
  ## The key that can revoke `careless`.
let late = generateKeypair()
  ## Added by `careless` alone.
let root = createTempDir("remix-page-gate-", "")
var h = startDouble(root, logKey, policyKeys = quorum.mapIt(kid(it)), policyThreshold = 2)
let fetch = httpFetch(h.readBase)
let trust = TrustConfig(logKeys: @[kid(logKey)], policyKeys: quorum.mapIt(kid(it)),
                        policyThreshold: 2)

proc until(what: string; done: proc (): bool) =
  let deadline = epochTime() + 30
  while not done():
    doAssert epochTime() < deadline, what & " did not appear"
    sleep(20)

proc post(bytes: seq[byte]) = doAssert submit(h.intakeBase, "release", bytes)[0] == 202

proc publish(name: string; k = alice; parents: seq[Digest32] = @[]): Digest32 =
  var env = newManifestEnvelope(Manifest(remixName: (if k == alice: "alice/" elif k == outcast: "outcast/" else: "careless/") & name, version: "1.0.0",
    intent: "Fixture.", license: "MIT", targets: @[Target(original: OriginalRef(
      package: "firefox", interfaceFingerprint: d32(1), catalogWorkspace: "w",
      catalogRemote: "https://example.org/r",
      catalogRevision: "0123456789abcdef0123456789abcdef01234567",
      catalogInterfaceArtifact: d32(2)), constraintKind: ckExactFingerprint)],
    parents: parents, authors: @[kid(k)]))
  env.signEnvelope(k)
  post(encodeEnvelope(env))
  result = Digest32(releaseId(env))
  let path = "/v1/release/" & toHex(result)
  until(name, proc (): bool = fetch(path)[0] == 200)

proc committed(): int =
  let (status, body) = fetch("/v1/policy/latest")
  if status == 200: decodeKeyLogFile(body).len else: 0

proc decree(kind: StatementKind; subject: Digest32; scope: seq[string];
            about = sbRelease; supersedes = default(Digest32)): Digest32 =
  ## A statement of the policy service, once it is published.
  let before = committed()
  var env = newStatementEnvelope(Statement(kind: kind, subjectKind: about, subject: subject,
                                           scope: scope, supersedes: supersedes))
  for k in quorum: env.signEnvelope(k)
  h.dropPolicy(env)
  until($kind, proc (): bool = committed() > before)
  statementId(env)

proc gate(id: Digest32): seq[GateRefusal] =
  planFromOffline(exportOffline(fetch, id, trust), id, trust, getTime().toUnix, 3600,
    newSecurityMemory(), d32(9), @[], admittedLicenses = @["MIT"]).refusals

suite "Remix registry — a page and the install gate agree on what is blocked":

  var last: Envelope
  for (k, recovery) in [(alice, @[]), (outcast, @[]), (careless, @[kid(spare)])]:
    last = entrySigned(KeyLogEntry(operation: klGenesis, algorithm: saEcdsaP256,
      publicKey: @(k.publicKey), roles: {roleAuthor, roleManage}, recoveryKeys: recovery,
      recoveryThreshold: uint8(recovery.len)), @[k])
    post(encodeEnvelope(last))
    let path = "/v1/key-log/" & toHex(kid(k))
    until("key", proc (): bool = fetch(path)[0] == 200)
  let added = entrySigned(KeyLogEntry(principal: kid(careless), sequence: 1,
    previous: envelopeIdentity(last), operation: klAddKey, algorithm: saEcdsaP256,
    publicKey: @(spare.publicKey), roles: {roleAuthor}), @[careless, spare])
  post(encodeEnvelope(added))
  let addedLate = entrySigned(KeyLogEntry(principal: kid(careless), sequence: 2,
    previous: envelopeIdentity(added), operation: klAddKey, algorithm: saEcdsaP256,
    publicKey: @(late.publicKey), roles: {roleAuthor}), @[careless, late])
  post(encodeEnvelope(addedLate))

  var releases: OrderedTable[string, (Digest32, BlockCause)]
    ## Each release and what blocks it.
  proc says(name: string; kind: StatementKind; scope: string; cause = bcNone): Digest32 =
    let id = publish(name)
    releases[name] = (id, cause)
    discard decree(kind, id, @[scope])
    id

  releases["nothing"] = (publish("nothing"), bcNone)
  let verdict = says("verdict", skVerdict, "block", bcRelease)
  discard says("revocation", skRevocation, "block", bcRelease)
  discard says("warning", skVerdict, "warn")
  let lifted = says("lifted", skVerdict, "block")
  discard decree(skVerdict, lifted, @[])
  let replaced = publish("replaced")
  releases["replaced"] = (replaced, bcNone)
  let first = decree(skVerdict, replaced, @["block"])
  discard decree(skVerdict, replaced, @[], supersedes = first)
  let again = says("again", skVerdict, "block", bcRelease)
  discard decree(skRevocation, again, @[])     # another kind lifts nothing
  let byOutcast = publish("author", outcast)
  releases["author"] = (byOutcast, bcAuthorKey)
  discard decree(skVerdict, kid(outcast), @["block"], about = sbKey)
  let both = publish("both", outcast)
  releases["author and release"] = (both, bcRelease)
  discard decree(skVerdict, both, @["block"])
  let child = publish("child", parents = @[verdict])
  releases["child"] = (child, bcAncestor)
  releases["grandchild"] = (publish("grandchild", parents = @[child]), bcAncestor)
  releases["child of the author"] = (publish("child-of-author", parents = @[byOutcast]), bcAncestor)
  releases["child of lifted"] = (publish("child-of-lifted", parents = @[lifted]), bcNone)
  let stolen = publish("stolen", careless)
  let stolenToo = publish("stolen-and-blocked", careless)
  releases["stolen and blocked"] = (stolenToo, bcRelease)
  releases["stolen"] = (stolen, bcAuthorKey)
  releases["child of stolen"] = (publish("child-of-stolen", parents = @[stolen]), bcAncestor)
  discard decree(skVerdict, stolenToo, @["block"])
  # The revocation below also takes back the addition of `late`.
  let orphan = publish("orphan", late)
  let orphanToo = publish("orphan-and-blocked", late)
  discard decree(skVerdict, orphanToo, @["block"])
  let withdrawn = publish("withdrawn")
  releases["withdrawn"] = (withdrawn, bcNone)
  releases["child of withdrawn"] = (publish("child-of-withdrawn", parents = @[withdrawn]), bcNone)
  block:
    let before = committed()
    post(encodeEnvelope(entrySigned(KeyLogEntry(principal: kid(careless), sequence: 3,
      previous: envelopeIdentity(addedLate), operation: klRevokeKey, target: kid(careless),
      compromisedFrom: 0), @[spare])))
    var yank = newStatementEnvelope(Statement(kind: skYank, subjectKind: sbRelease,
                                              subject: withdrawn, issuer: kid(alice)))
    yank.signEnvelope(alice)
    post(encodeEnvelope(yank))
    until("revocation and yank", proc (): bool = committed() == before + 2)

  test "for every kind of block, lifted or not, and for what is built on it":
    for name, (id, cause) in releases:
      checkpoint name
      let view = viewFor(fetch, id, trust, "x86_64-linux")
      let shown = deriveStates(view)
      let refusals = gate(id)
      checkpoint "page " & $shown & " for " & $view.cause & ", gate " & $refusals.mapIt($it.reason)
      check view.cause == cause
      check (vsBlocked in shown) == (cause in {bcRelease, bcAncestor})
      check (vsRevoked in shown) == (cause == bcAuthorKey)
      check refusals.anyIt(it.reason in {rrBlockedByPolicy, rrRevokedKey}) == (cause != bcNone)
      if cause == bcAncestor: check refusals.anyIt(it.release == view.ancestor)
      check (vsYanked in shown) == refusals.anyIt(it.reason == rrYanked)
      check isInstallable(shown) == (refusals.len == 0)
    check vsYanked in deriveStates(viewFor(fetch, withdrawn, trust, "x86_64-linux"))

  test "a block shows also when the author's key is refused for another reason":
    for (id, cause) in [(orphan, bcNone), (orphanToo, bcRelease)]:
      let view = viewFor(fetch, id, trust, "x86_64-linux")
      checkpoint $view.refusal
      check (view.refused, view.cause) == (true, cause)
      check view.refusal notin {rrBlockedByPolicy, rrRevokedKey}
      check (vsBlocked in deriveStates(view)) == (cause == bcRelease)
      check gate(id).len > 0

  test "of several refusals the page shows a block, not a proof that fails":
    let parent = publish("odd-proof")
    let child = publish("blocked-on-odd-proof", parents = @[parent])
    let path = "/v1/release/" & toHex(parent) & "/proof"
    let other: Fetch = proc (p: string): (int, seq[byte]) =
      result = fetch(p)
      if p == path: result[1][^1] = result[1][^1] xor 1
    let before = viewFor(other, child, trust, "x86_64-linux")
    check (before.refused, before.cause, before.refusal) == (true, bcNone, rrNotLogged)
    discard decree(skVerdict, child, @["block"])
    let after = viewFor(other, child, trust, "x86_64-linux")
    check (after.refused, after.cause, after.refusal) == (true, bcRelease, rrBlockedByPolicy)

suite "Remix registry — a page shows only what counts":

  let release = publish("reviewed")
  let served = "/v1/release/" & toHex(release) & "/statements"
  proc listed(): int = decodeEnvelopeList(fetch(served)[1]).len
  proc reviews(): seq[Digest32] =
    viewFor(fetch, release, trust, "x86_64-linux").statements.filterIt(
      it.kind == skReview).mapIt(it.issuer)
  let reviewers = [generateKeypair(), generateKeypair()]
  for k in reviewers:
    post(encodeEnvelope(entrySigned(KeyLogEntry(operation: klGenesis,
      algorithm: saEcdsaP256, publicKey: @(k.publicKey), roles: {roleReviewer, roleManage}), @[k])))
    let path = "/v1/key-log/" & toHex(kid(k))
    until("reviewer", proc (): bool = fetch(path)[0] == 200)

  proc review(k: PeerKeypair; scope: seq[string]; supersedes = default(Digest32)): Digest32 =
    let before = listed()
    var env = newStatementEnvelope(Statement(kind: skReview, subjectKind: sbRelease,
      subject: release, issuer: kid(k), scope: scope, supersedes: supersedes))
    env.signEnvelope(k)
    post(encodeEnvelope(env))
    until("review", proc (): bool = listed() > before)
    statementId(env)

  test "a review is taken back or replaced by its own issuer only":
    let first = review(reviewers[0], @["files"])
    check reviews() == @[kid(reviewers[0])]
    discard review(reviewers[1], @[], supersedes = first)
    check reviews() == @[kid(reviewers[0])]
    let second = review(reviewers[0], @["files", "packages"], supersedes = first)
    check reviews() == @[kid(reviewers[0])]
    discard review(reviewers[0], @[], supersedes = second)
    check reviews().len == 0

  test "a statement this version can't read is counted and has no effect":
    let before = viewFor(fetch, release, trust, "x86_64-linux")
    check before.notUnderstood == 0
    var body = encodeStatement(Statement(kind: skReview, subjectKind: sbRelease,
      subject: release, issuer: kid(reviewers[0]), scope: @["files"], issuedAt: 9))
    body[0] = 6                                      # `vulnerability-claim`
    var env = Envelope(schemaVersion: RemixSchemaVersion, recordKind: rkStatement, body: body)
    env.signEnvelope(reviewers[0])
    let newer: Fetch = proc (path: string): (int, seq[byte]) =
      result = fetch(path)
      if path == served:
        result[1] = encodeEnvelopeList(decodeEnvelopeList(result[1]) & @[encodeEnvelope(env)])
    let view = viewFor(newer, release, trust, "x86_64-linux")
    check view.notUnderstood == 1
    check view.statements == before.statements
    check view.refused == before.refused

  test "an author's review of the release or of what builds on it has no effect":
    # No honest registry logs one, so it is added to what this one serves.
    let child = publish("child-of-reviewed", k = outcast, parents = @[release])
    let path = "/v1/release/" & toHex(child) & "/statements"
    proc shown(by: PeerKeypair; kind: StatementKind): int =
      var env = newStatementEnvelope(Statement(kind: kind, subjectKind: sbRelease,
        subject: child, issuer: kid(by), scope: @["files"]))
      env.signEnvelope(by)
      let other: Fetch = proc (p: string): (int, seq[byte]) =
        result = fetch(p)
        if p == path:
          result[1] = encodeEnvelopeList(decodeEnvelopeList(result[1]) & @[encodeEnvelope(env)])
      viewFor(other, child, trust, "x86_64-linux").statements.len
    for kind in [skReview, skVouch, skAttestedInference]:
      check shown(reviewers[0], kind) == 1
      check shown(outcast, kind) == 0
      check shown(alice, kind) == 0

  h.stopDouble()
  removeDir(root)
