## Edges of the install gate, the policy snapshot, event aggregation, the
## visible-state mapping and recipe lowering.
##
## Each case pins one promise made by a public doc comment at its boundary:
## the exact age at which a policy snapshot turns stale, the exact log
## position where a compromise window starts, the exact day count at which
## a burst is capped, the order-free policy commitment over positions, a
## withheld policy statement, a revocation (not only a verdict) that blocks,
## an author with no key log, a composition that is not ready, a retraction
## whose eligibility does not verify, and a patch blob whose bytes do not
## match its digest. Keys, logs, proofs and quorum signatures are real.

import std/[enumutils, os, sequtils, sets, strutils, tempfiles, unittest]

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

var w = initLocalLog(logKey)
let author = generateKeypair()
let backup = generateKeypair() # the author's recovery key
let stranger = generateKeypair() # signs releases, has no key log
let genesis = entrySigned(KeyLogEntry(operation: klGenesis,
  algorithm: saEcdsaP256, publicKey: @(author.publicKey), roles: {roleAuthor, roleManage},
  recoveryKeys: @[kid(backup)], recoveryThreshold: 1), @[author])
discard w.append(genesis)
let goodPos = w.append(release("good", author))
let targetPos = w.append(release("target", author))
let orphanPos = w.append(release("orphan", stranger))

# A second log in which the author's key was stolen: the recovery key
# declares a window that starts at `stolenPos`.
var stolen = initLocalLog(logKey)
discard stolen.append(genesis)
let lastSafePos = stolen.append(release("last-safe", author))
let stolenPos = stolen.append(release("stolen", author))
discard stolen.append(entrySigned(KeyLogEntry(principal: kid(author), sequence: 1,
  previous: envelopeIdentity(genesis), operation: klRevokeKey, target: kid(author),
  compromisedFrom: stolenPos), @[backup]))

let targetId = Digest32(decodeAndVerify(w.records[targetPos]).id)

proc withPolicy(l: LocalLog; policy: seq[Envelope]): LocalLog =
  ## A copy of the log with the policy statements logged after its records.
  result = l
  for p in policy: discard result.append(p)

proc accept(l: LocalLog; pos: uint64; policy: seq[Envelope] = @[]): Decision =
  let lp = l.withPolicy(policy)
  let s = lp.state(trust)
  acceptRelease(AcceptanceInput(release: lp.logged(pos, s.checkpoint), security: s))

proc plan(src: InstallSource; pos: uint64; policy: seq[Envelope] = @[];
          issuedAt = 1000'i64; maxAge = 0'i64; now = 1000'i64;
          licenses = @["MIT"]): PlanResult =
  let lp = w.withPolicy(policy)
  let cp = lp.checkpoint(issuedAt = issuedAt)
  planInstall(src, @[Candidate(record: lp.logged(pos, cp))], @[],
    buildPolicySnapshot(lp.evidence(cp), trust, maxAge), d32(9), now,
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
  var lw = initLocalLog(logKey)
  let k = generateKeypair()
  let g = entrySigned(KeyLogEntry(operation: klGenesis, algorithm: saEcdsaP256,
    publicKey: @(k.publicKey), roles: {roleAuthor, roleManage}), @[k])
  discard lw.append(g)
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
  let pos = lw.append(env)
  let cp = lw.checkpoint()
  let found = proc (id: Digest32): (bool, seq[byte]) =
    if id == blobId(patch): (true, patch) else: (false, newSeq[byte]())
  planInstall(srcCli, @[Candidate(record: lw.logged(pos, cp))], @[],
    buildPolicySnapshot(lw.evidence(cp), trust, 0), d32(9), 0, blobs = found,
    admittedLicenses = @["MIT"])

suite "Remix install gate, policy snapshot and event edges":

  test "a policy snapshot exactly max-age old still plans; one second older is stale":
    let atLimit = plan(srcRegistry, goodPos, issuedAt = 1000, maxAge = 100, now = 1100)
    check atLimit.ok
    check not atLimit.stalePolicy
    let over = plan(srcRegistry, goodPos, issuedAt = 1000, maxAge = 100, now = 1101)
    check not over.ok
    check over.stalePolicy
    check over.refusalReasons == @[rrBlockedByPolicy]

  test "a release logged at the first compromised position is refused as revoked":
    let atStart = stolen.accept(stolenPos)
    check not atStart.accepted
    check atStart.reason == rrRevokedKey
    let before = stolen.accept(lastSafePos)
    check before.accepted

  test "an author with no key log is refused as missing its author signature":
    let d = w.accept(orphanPos)
    check not d.accepted
    check d.reason == rrMissingAuthorSignature
    let r = plan(srcRegistry, orphanPos)
    check not r.ok
    check r.refusalReasons == @[rrMissingAuthorSignature]

  test "a quorum-signed blocking revocation of a release refuses it like a verdict":
    let revocation = policyStatement(skRevocation, targetId, @["block"])
    let d = w.accept(targetPos, @[revocation])
    check not d.accepted
    check d.reason == rrBlockedByPolicy
    check plan(srcCli, targetPos, @[revocation]).refusalReasons ==
          @[rrBlockedByPolicy]
    # A revocation that does not carry `block` does not refuse.
    check w.accept(targetPos, @[policyStatement(skRevocation, targetId, @[])]).accepted

  test "a composition that is not ready yields no plan":
    let r = plan(srcRegistry, goodPos, licenses = @[])
    check not r.ok
    check r.plan.isNil
    check r.refusalReasons == @[rrForbiddenContent]
    check r.conflicts.anyIt(it.class == ccLicense)
    check plan(srcRegistry, goodPos).ok # positive control

  test "the policy commitment ignores order and binds identity and position":
    let a = CommittedEntry(identity: d32(50), position: 3)
    let b = CommittedEntry(identity: d32(60), position: 4)
    check policyCommitment(@[b, a]) == policyCommitment(@[a, b])
    check policyCommitment(@[a]) != policyCommitment(@[a, b])
    check policyCommitment(@[CommittedEntry(identity: a.identity, position: 5)]) !=
          policyCommitment(@[a])

  test "a policy list that withholds a committed statement is refused":
    let verdict = policyStatement(skVerdict, targetId, @["block"])
    let lp = w.withPolicy(@[verdict])
    let cp = lp.checkpoint(issuedAt = 5000)
    # The honest list builds a snapshot that blocks the release.
    let snap = buildPolicySnapshot(lp.evidence(cp), trust, 600)
    check snap.security.issuedAt == 5000
    check planInstall(srcRegistry, @[Candidate(record: lp.logged(targetPos, cp))],
      @[], snap, d32(9), 5000, admittedLicenses = @["MIT"]).refusalReasons ==
          @[rrBlockedByPolicy]
    # Withholding the verdict does not match the commitment.
    var short = lp.evidence(cp)
    short.policy = @[]
    short.committed = @[]
    let withheld = reasonOf:
      discard buildPolicySnapshot(short, trust, 600)
    check withheld == $rrDigestMismatch
    # A checkpoint that commits to no security state at all can't be made.
    let uncommitted = reasonOf:
      discard newStatementEnvelope(Statement(kind: skLogCheckpoint,
        subjectKind: sbLog, subject: kid(logKey), treeSize: uint64(lp.size),
        rootHash: lp.log.root(), issuedAt: 5000))
    check uncommitted == $rrMalformed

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

  test "a review and an attested one are shown, a vouch is low confidence; all of them warn":
    proc shown(kinds: varargs[StatementKind]): seq[VisibleState] =
      deriveStates(ReleaseView(statements: kinds.mapIt(Statement(kind: it,
        subjectKind: sbRelease, scope: @["files"]))))
    check shown() == @[vsUnknown]
    check shown(skReview) == @[vsReviewed]
    check shown(skReview, skReview) == @[vsReviewed]
    check shown(skVouch) == @[vsLowConfidence]
    check shown(skVouch, skVouch) == @[vsLowConfidence]
    check shown(skAttestedInference) == @[vsCertifiedReview]
    check shown(skVouch, skAttestedInference) == @[vsCertifiedReview]
    check shown(skVouch, skReview) == @[vsReviewed]
    for state in VisibleState:
      if info(state).axis == axConfidence: check info(state).gate == gAllowWithWarning

  test "only the gate's refusal shows a release as blocked or revoked":
    for kind in enumutils.items(StatementKind):
      let blocking = Statement(kind: kind, subjectKind: sbRelease, scope: @["block"])
      let states = deriveStates(ReleaseView(statements: @[blocking]))
      check vsBlocked notin states
      check vsRevoked notin states
    let states = deriveStates(ReleaseView(refused: true, refusal: rrBlockedByPolicy))
    check states[0] == vsBlocked
    check not isInstallable(states)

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
