## Edges of the install gate, the policy snapshot, event aggregation, the
## visible-state mapping and recipe lowering.
##
## Each case pins one promise made by a public doc comment at its boundary:
## the exact age at which a policy snapshot turns stale, the exact log
## position where a compromise window starts, the exact day count at which
## a burst is capped, the de-duplicated and order-free policy commitment, a
## withheld policy statement, a revocation (not only a verdict) that blocks,
## an author with no key log, a composition that is not ready, a retraction
## whose eligibility does not verify, the one-review confidence rule, a
## blocking moderation statement, and a patch blob whose bytes do not match
## its digest. Keys, logs, proofs and quorum signatures are real.

import std/[os, sequtils, sets, strutils, tempfiles, unittest]

import repro_remix
import ../../repro_peer_cache/src/repro_peer_cache/auth as peerAuth

proc d32(seed: byte): Digest32 =
  for i in 0 ..< 32: result[i] = seed xor byte(i)

proc kid(k: PeerKeypair): Digest32 = Digest32(keyIdOf(k))
proc bytesOf(s: string): seq[byte] = s.mapIt(byte(ord(it)))

template reasonOf(body: untyped): string =
  ## The refusal code `body` raises, or "accepted".
  var reason = "accepted"
  try:
    body
  except RemixError as e:
    reason = $e.reason
  reason

let logKey = generateKeypair()
let policyA = generateKeypair()
let policyB = generateKeypair()
let trust = TrustConfig(logKeys: @[kid(logKey)],
  policyKeys: @[kid(policyA), kid(policyB)], policyThreshold: 2)

# --- a logged world: one author, a backup key, a stolen-key window ---------

type World = object
  log: MerkleLog
  records: seq[seq[byte]]

proc logRecord(w: var World; env: Envelope): uint64 =
  let bytes = encodeEnvelope(env)
  result = uint64(w.log.append(logLeaf(env.recordKind, envelopeIdentity(env), bytes)))
  w.records.add bytes

proc checkpoint(w: World; scope: seq[string] = @[];
    issuedAt = 0'u64): Envelope =
  result = newStatementEnvelope(Statement(kind: skLogCheckpoint,
    subjectKind: sbLog,
    subject: kid(logKey), treeSize: uint64(w.log.size), rootHash: w.log.root(),
    scope: scope, issuedAt: issuedAt))
  result.signEnvelope(logKey)

proc logged(w: World; pos: uint64): LoggedRecord =
  LoggedRecord(envelopeBytes: w.records[pos], index: pos,
               proof: w.log.inclusionProof(int(pos), w.log.size))

proc release(name: string; k: PeerKeypair; parents: seq[Digest32] = @[]): Envelope =
  result = newManifestEnvelope(Manifest(remixName: "u/" & name,
    version: "1.0.0",
    intent: "Release " & name & ".", license: "MIT",
    targets: @[Target(original: OriginalRef(package: "firefox",
      interfaceFingerprint: d32(1), catalogWorkspace: "reprobuild-packages",
      catalogRemote: "https://github.com/metacraft-labs/reprobuild-packages",
      catalogRevision: "0123456789abcdef0123456789abcdef01234567",
      catalogInterfaceArtifact: d32(2)), constraintKind: ckExactFingerprint)],
    parents: parents, authors: @[kid(k)]))
  result.signEnvelope(k)

proc policyStatement(kind: StatementKind; id: Digest32; scope: seq[
    string]): Envelope =
  result = newStatementEnvelope(Statement(kind: kind, subjectKind: sbRelease,
    subject: id, scope: scope))
  result.signEnvelope(policyA)
  result.signEnvelope(policyB)

proc refusalReasons(r: PlanResult): seq[RemixRefusal] = r.refusals.mapIt(it.reason)

var w: World
let author = generateKeypair()
let backup = generateKeypair()
let stranger = generateKeypair() # signs releases, has no key log
let genesis = entrySigned(KeyLogEntry(operation: klGenesis,
  algorithm: saEcdsaP256,
  publicKey: @(author.publicKey), roles: {roleAuthor}), @[author])
let addBackup = entrySigned(KeyLogEntry(principal: kid(author), sequence: 1,
  previous: envelopeIdentity(genesis), operation: klAddKey,
      algorithm: saEcdsaP256,
  publicKey: @(backup.publicKey), roles: {roleAuthor}), @[author, backup])
var chain = @[(genesis, w.logRecord(genesis)), (addBackup, w.logRecord(addBackup))]
let goodPos = w.logRecord(release("good", author))
let targetPos = w.logRecord(release("target", author))
let lastSafePos = w.logRecord(release("last-safe", author))
let stolenPos = w.logRecord(release("stolen", author))
let orphanPos = w.logRecord(release("orphan", stranger))
let revoke = entrySigned(KeyLogEntry(principal: kid(author), sequence: 2,
  previous: envelopeIdentity(addBackup), operation: klRevokeKey, target: kid(author),
  compromisedFrom: stolenPos), @[backup])
chain.add (revoke, w.logRecord(revoke))
let principal = replayKeyLog(chain)

proc idOf(pos: uint64): Digest32 = Digest32(decodeAndVerify(w.records[pos]).id)

let targetId = idOf(targetPos)

proc accept(pos: uint64; policy: seq[Envelope] = @[];
            principals = @[principal]): Decision =
  acceptRelease(AcceptanceInput(release: w.logged(pos),
      checkpoint: w.checkpoint(),
    principals: principals, policyStatements: policy), trust)

proc snapshot(policy: seq[Envelope] = @[]; issuedAt = 1000'i64;
              maxAge = 0'i64): PolicySnapshot =
  PolicySnapshot(trust: trust, checkpoint: w.checkpoint(),
      policyStatements: policy,
    principals: @[principal], issuedAt: issuedAt, maxAgeSeconds: maxAge)

proc plan(src: InstallSource; pos: uint64; snap: PolicySnapshot; now = 1000'i64;
          licenses = @["MIT"]): PlanResult =
  planInstall(src, @[Candidate(record: w.logged(pos))], @[], snap, d32(9), now,
              admittedLicenses = licenses)

# --- events -----------------------------------------------------------------

let evRelease = d32(40)
var issued = initHashSet[seq[byte]]()

proc installation(n: int): seq[byte] =
  result = @[byte(n), byte(n shr 8), 0x3c, 0xc3]
  issued.incl result

proc ev(secret: seq[byte]; kind: EventKind; day: uint32): UsageEvent =
  UsageEvent(kind: kind, release: evRelease, epoch: day,
    nullifier: eventNullifier(secret, evRelease, kind, day),
        eligibility: secret)

proc eventConfig(burstFactor = 0.0; burstFloor = 0): AggregateConfig =
  AggregateConfig(windowEnd: 30, windowDays: 28, burstFactor: burstFactor,
    burstFloor: burstFloor, publicReleases: toHashSet([evRelease]),
    verifyEligibility: proc (e: UsageEvent): bool = e.eligibility in issued)

proc interestOn(events: seq[UsageEvent]; cfg = eventConfig()): (int,
    AggregateReport) =
  let r = aggregate(events, cfg)
  for s in r.scores:
    if s.release == evRelease: return (s.counts[ekInterest], r)
  (0, r)

# --- lowering ---------------------------------------------------------------

const Recipe = """
import repro_project_dsl
package gzipSource:
  nativeBuildDeps:
    "gcc >=11"
    "make >=4"
  build:
    let pkg = autotools_package(
      srcDir = "./src",
      configureOptions = @["--disable-nls"])
    discard pkg.executable("gzip")
"""

proc gatedPatchPlan(patch: seq[byte]): PlanResult =
  ## One signed, logged release patching the catalog's gzip, through the gate.
  var lw: World
  let k = generateKeypair()
  let g = entrySigned(KeyLogEntry(operation: klGenesis, algorithm: saEcdsaP256,
    publicKey: @(k.publicKey), roles: {roleAuthor}), @[k])
  let p = replayKeyLog(@[(g, lw.logRecord(g))])
  var env = newManifestEnvelope(Manifest(remixName: "a/patched",
    version: "1.0.0",
    intent: "Fixture.", license: "MIT",
    targets: @[Target(original: OriginalRef(package: "gzip",
        interfaceFingerprint: d32(1),
      catalogWorkspace: "reprobuild-packages",
      catalogRemote: "https://github.com/metacraft-labs/reprobuild-packages",
      catalogRevision: "0123456789abcdef0123456789abcdef01234567",
      catalogInterfaceArtifact: d32(2)), constraintKind: ckExactFingerprint)],
    patches: @[Patch(appliesToKind: ptTarget, appliesToIndex: 0,
      blob: BlobRef(id: blobId(patch), mediaType: "text/x-diff", size: uint64(
          patch.len)),
      strip: 1, order: 0)],
    authors: @[kid(k)]))
  env.signEnvelope(k)
  let pos = lw.logRecord(env)
  let cp = lw.checkpoint()
  let found = proc (id: Digest32): (bool, seq[byte]) =
    if id == blobId(patch): (true, patch) else: (false, newSeq[byte]())
  planInstall(srcCli, @[Candidate(record: lw.logged(pos))], @[],
    PolicySnapshot(trust: TrustConfig(logKeys: @[kid(logKey)]), checkpoint: cp,
      principals: @[p]), d32(9), 0, blobs = found, admittedLicenses = @["MIT"])

suite "Remix install gate, policy snapshot and event edges":

  test "a policy snapshot exactly max-age old still plans; one second older is stale":
    let atLimit = plan(srcRegistry, goodPos, snapshot(issuedAt = 1000, maxAge = 100),
                       now = 1100)
    check atLimit.ok
    check not atLimit.stalePolicy
    let over = plan(srcRegistry, goodPos, snapshot(issuedAt = 1000, maxAge = 100),
                    now = 1101)
    check not over.ok
    check over.stalePolicy
    check over.refusalReasons == @[rrBlockedByPolicy]

  test "a release logged at the first compromised position is refused as revoked":
    let atStart = accept(stolenPos)
    check not atStart.accepted
    check atStart.reason == rrRevokedKey
    let before = accept(lastSafePos)
    check before.accepted

  test "an author with no key log is refused as missing its author signature":
    let d = accept(orphanPos)
    check not d.accepted
    check d.reason == rrMissingAuthorSignature
    let r = plan(srcRegistry, orphanPos, snapshot())
    check not r.ok
    check r.refusalReasons == @[rrMissingAuthorSignature]

  test "a quorum-signed blocking revocation of a release refuses it like a verdict":
    let revocation = policyStatement(skRevocation, targetId, @["block"])
    let d = accept(targetPos, @[revocation])
    check not d.accepted
    check d.reason == rrBlockedByPolicy
    check plan(srcCli, targetPos, snapshot(@[revocation])).refusalReasons ==
          @[rrBlockedByPolicy]
    # A revocation that does not carry `block` does not refuse.
    check accept(targetPos, @[policyStatement(skRevocation, targetId, @[
        "warn"])]).accepted

  test "a composition that is not ready yields no plan":
    let r = plan(srcRegistry, goodPos, snapshot(), licenses = @[])
    check not r.ok
    check r.plan.isNil
    check r.refusalReasons == @[rrForbiddenContent]
    check r.conflicts.anyIt(it.class == ccLicense)
    check plan(srcRegistry, goodPos, snapshot()).ok # positive control

  test "the policy commitment ignores duplicates and order":
    let a = d32(50)
    let b = d32(60)
    check policyCommitment(@[a, a, b]) == policyCommitment(@[a, b])
    check policyCommitment(@[b, a, b, a]) == policyCommitment(@[a, b])
    check policyCommitment(@[b, a]) == policyCommitment(@[a, b])
    check policyCommitment(@[a]) != policyCommitment(@[a, b])

  test "a policy list that withholds a committed statement is refused":
    let verdict = policyStatement(skVerdict, targetId, @["block"])
    let cp = w.checkpoint(@[policyScope(@[statementId(verdict)])],
        issuedAt = 5000)
    # The honest list builds a snapshot that blocks the release.
    let snap = buildPolicySnapshot(cp, @[verdict], @[principal], trust, 5000, 600)
    check snap.issuedAt == 5000
    check plan(srcRegistry, targetPos, snap, now = 5000).refusalReasons ==
          @[rrBlockedByPolicy]
    # Withholding the verdict does not match the commitment.
    let withheld = reasonOf:
      discard buildPolicySnapshot(cp, @[], @[principal], trust, 5000, 600)
    check withheld == $rrDigestMismatch
    # A checkpoint that commits to no policy at all is refused.
    let uncommitted = reasonOf:
      discard buildPolicySnapshot(w.checkpoint(), @[], @[principal], trust,
          5000, 600)
    check uncommitted == $rrForbiddenContent

  test "an event on the last day of the window is counted; the day after is dropped":
    let s = installation(1)
    let (onEnd, r1) = interestOn(@[ev(s, ekInterest, 30)])
    check onEnd == 1
    check r1.dropped[ekInterest] == 0
    let (afterEnd, r2) = interestOn(@[ev(s, ekInterest, 31)])
    check afterEnd == 0
    check r2.dropped[ekInterest] == 1

  test "a day exactly at the burst bound is not capped; one above is capped and recorded":
    let cfg = eventConfig(burstFactor = 1.0, burstFloor = 3)
    var atBound: seq[UsageEvent]
    for i in 0 ..< 3: atBound.add ev(installation(100 + i), ekInterest, 30)
    let (n, r) = interestOn(atBound, cfg)
    check n == 3
    check r.corrections.len == 0
    var above = atBound
    above.add ev(installation(200), ekInterest, 30)
    let (m, r2) = interestOn(above, cfg)
    check m == 3
    check r2.corrections.len == 1
    check r2.corrections[0].observed == 4
    check r2.corrections[0].capped == 3

  test "a retraction whose eligibility does not verify withdraws nothing":
    var events: seq[UsageEvent]
    for i in 0 ..< 4: events.add ev(installation(300 + i), ekInterest, 20)
    let victim = installation(300)
    var forged = events
    forged.add UsageEvent(kind: ekRetract, release: evRelease, epoch: 20,
      nullifier: eventNullifier(victim, evRelease, ekInterest, 20),
      eligibility: @[byte 0xde, 0xad], retracts: ekInterest)
    check interestOn(forged)[0] == 4
    var genuine = events
    genuine.add UsageEvent(kind: ekRetract, release: evRelease, epoch: 20,
      nullifier: eventNullifier(victim, evRelease, ekInterest, 20),
      eligibility: victim, retracts: ekInterest)
    check interestOn(genuine)[0] == 3

  test "one review is low confidence; two reviews are reviewed":
    let review = Statement(kind: skReview, subjectKind: sbRelease)
    let vouch = Statement(kind: skVouch, subjectKind: sbRelease)
    let one = deriveStates(ReleaseView(statements: @[review]))
    check vsLowConfidence in one
    check vsReviewed notin one
    let two = deriveStates(ReleaseView(statements: @[review, vouch]))
    check vsReviewed in two
    check vsLowConfidence notin two

  test "a blocking moderation statement shows the release as blocked":
    let blocking = Statement(kind: skModeration, subjectKind: sbRelease,
        scope: @["block"])
    check stateForStatement(blocking) == (true, vsBlocked)
    let states = deriveStates(ReleaseView(statements: @[blocking]))
    check states[0] == vsBlocked
    check not isInstallable(states)
    let other = Statement(kind: skModeration, subjectKind: sbRelease, scope: @["note"])
    check not stateForStatement(other)[0]

  test "a stale policy removes the install affordance":
    check not isInstallable([vsStalePolicy])
    check not isInstallable(withStalePolicy(deriveStates(ReleaseView())))

  test "a patch blob whose bytes do not match its digest is refused when lowering":
    let root = createTempDir("remix-lower-edge-", "")
    defer: removeDir(root)
    let recipes = root / "originals" / "gzip"
    createDir(recipes)
    writeFile(recipes / "repro.nim", Recipe)
    let recipeDir = proc (pkg: string): string =
      if pkg == "gzip": recipes else: ""
    let patch = bytesOf("--- a/gzip.c\n+++ b/gzip.c\n@@ -1,1 +1,2 @@\n line\n+ok();\n")
    let r = gatedPatchPlan(patch)
    check r.ok
    let substituted = bytesOf("--- a/gzip.c\n+++ b/gzip.c\n@@ -1,1 +1,2 @@\n line\n+evil();\n")
    let swap = proc (id: Digest32): (bool, seq[byte]) = (true, substituted)
    let substitutedReason = reasonOf:
      discard lowerPlan(r.plan, root / "lowered", recipeDir, swap)
    check substitutedReason == $rrDigestMismatch
    # The genuine bytes lower.
    let genuine = proc (id: Digest32): (bool, seq[byte]) = (true, patch)
    let cat = lowerPlan(r.plan, root / "lowered", recipeDir, genuine)
    check cat.packages.len == 1
    check readFile(cat.packages[0].recipeDir / cat.packages[0].patchFiles[0]) ==
          patch.mapIt(char(it)).join("")
