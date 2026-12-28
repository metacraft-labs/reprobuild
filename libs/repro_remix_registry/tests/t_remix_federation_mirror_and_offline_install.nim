## ReproOS-Remix-Protocol-And-Registry M7 verification
## ``e2e_remix_federation_mirror_and_offline_install``.
##
## "A second registry mirrors and installs an allowed release offline while
## detecting stale checkpoints and missing revocations."
##
## Two real registry doubles (upstream and mirror) and a third, lying
## mirror, all over loopback HTTP. The lying mirror is not a mock: it is a
## real double whose sync was configured to drop policy statements — the
## attack under test. The forged upstream checkpoint in the split-view case
## is signed with the real upstream log key, as a compromised or coerced
## upstream would.

import std/[os, sequtils, strutils, tempfiles, times, unittest]

import repro_remix
import repro_remix_registry
import ../../repro_peer_cache/src/repro_peer_cache/auth as peerAuth

proc bytesOf(s: string): seq[byte] = s.mapIt(byte(ord(it)))

proc d32(seed: byte): Digest32 =
  for i in 0 ..< 32: result[i] = seed xor byte(i)

proc kid(k: PeerKeypair): Digest32 = Digest32(keyIdOf(k))

let upstreamKey = generateKeypair()
let mirrorKey = generateKeypair()
let liarKey = generateKeypair()
let policyA = generateKeypair()
let policyB = generateKeypair()
let policyKeys = @[kid(policyA), kid(policyB)]
let upstreamTrust = TrustConfig(logKeys: @[kid(upstreamKey)], policyKeys: policyKeys,
                                policyThreshold: 2)
let mirrorTrust = TrustConfig(logKeys: @[kid(mirrorKey)], policyKeys: policyKeys,
                              policyThreshold: 2)
let liarTrust = TrustConfig(logKeys: @[kid(liarKey)], policyKeys: policyKeys,
                            policyThreshold: 2)

proc genesis(k: PeerKeypair): seq[byte] =
  encodeEnvelope(entrySigned(KeyLogEntry(operation: klGenesis,
    algorithm: saEcdsaP256, publicKey: @(k.publicKey), roles: {roleAuthor, roleManage}), @[k]))

proc manifest(name: string; k: PeerKeypair; parents: seq[Digest32] = @[]): (seq[byte], seq[byte]) =
  let blob = bytesOf("--- a/" & name & ".css\n+++ b/" & name & ".css\n@@ -1,1 +1,1 @@\n-a\n+b\n")
  var env = newManifestEnvelope(Manifest(remixName: name, version: "1.0.0",
    intent: "Fixture " & name & ".", license: "MIT",
    targets: @[Target(original: OriginalRef(package: "firefox",
      interfaceFingerprint: d32(1), catalogWorkspace: "reprobuild-packages",
      catalogRemote: "https://github.com/metacraft-labs/reprobuild-packages",
      catalogRevision: "0123456789abcdef0123456789abcdef01234567",
      catalogInterfaceArtifact: d32(2)), constraintKind: ckExactFingerprint)],
    parents: parents,
    patches: @[Patch(appliesToKind: ptTarget, appliesToIndex: 0,
      blob: BlobRef(id: blobId(blob), mediaType: "text/x-diff", size: uint64(blob.len)),
      strip: 1, order: 0)],
    authors: @[kid(k)]))
  env.signEnvelope(k)
  (encodeEnvelope(env), blob)

proc idOf(b: seq[byte]): Digest32 = Digest32(decodeAndVerify(b).id)

proc waitFor200(f: Fetch; path: string; seconds = 20): bool =
  let deadline = epochTime() + float(seconds)
  while epochTime() < deadline:
    if f(path)[0] == 200: return true
    sleep(20)
  false

proc blockVerdict(id: Digest32): Envelope =
  result = newStatementEnvelope(Statement(kind: skVerdict, subjectKind: sbRelease,
    subject: id, scope: @["block"]))
  result.signEnvelope(policyA)
  result.signEnvelope(policyB)

proc policyCount(f: Fetch): int =
  committedPolicy(fetchPolicySnapshot(f, TrustConfig(logKeys: @[kid(upstreamKey),
    kid(mirrorKey), kid(liarKey)], policyKeys: policyKeys, policyThreshold: 2))).len

suite "Remix M7 — federation, mirrors and offline install":

  test "a mirror carries identical releases and policy; offline installs gate on it":
    let root = createTempDir("remix-federation-", "")
    var up = startDouble(root / "upstream", upstreamKey, policyKeys = policyKeys,
                         policyThreshold = 2)
    var mi = startDouble(root / "mirror", mirrorKey, policyKeys = policyKeys,
                         policyThreshold = 2)
    var liar = startDouble(root / "liar", liarKey, policyKeys = policyKeys,
                           policyThreshold = 2)
    defer:
      up.stopDouble(); mi.stopDouble(); liar.stopDouble()
      removeDir(root)
    let upF = httpFetch(up.readBase)
    let miF = httpFetch(mi.readBase)
    let liarF = httpFetch(liar.readBase)

    # Upstream: alice publishes A and B; policy blocks B.
    let alice = generateKeypair()
    discard submit(up.intakeBase, "release", genesis(alice))
    check upF.waitFor200("/v1/key-log/" & toHex(kid(alice)))
    let (aEnv, aBlob) = manifest("alice/a", alice)
    let (bEnv, bBlob) = manifest("alice/b", alice)
    for (e, b) in [(aEnv, aBlob), (bEnv, bBlob)]:
      discard submit(up.intakeBase, "blob", b)
      discard submit(up.intakeBase, "release", e)
    check upF.waitFor200("/v1/release/" & toHex(idOf(aEnv)))
    check upF.waitFor200("/v1/release/" & toHex(idOf(bEnv)))
    up.dropPolicy(blockVerdict(idOf(bEnv)))
    let deadline = epochTime() + 20
    while epochTime() < deadline and policyCount(upF) == 0: sleep(20)
    check policyCount(upF) == 1

    # The honest mirror syncs everything; the liar drops policy on the floor.
    let honest = newMirrorSync(upF, upstreamTrust, root / "mirror")
    check honest.sync() == soSynced
    let lying = newMirrorSync(upF, upstreamTrust, root / "liar")
    lying.copyPolicy = false                 # the attack: withhold the block
    check lying.sync() == soSynced
    for (e, _) in [(aEnv, aBlob), (bEnv, bBlob)]:
      check miF.waitFor200("/v1/release/" & toHex(idOf(e)))
      check liarF.waitFor200("/v1/release/" & toHex(idOf(e)))
    let deadline2 = epochTime() + 20
    while epochTime() < deadline2 and policyCount(miF) == 0: sleep(20)
    check policyCount(miF) == 1

    # Identities and bytes are unchanged by mirroring.
    check miF("/v1/release/" & toHex(idOf(aEnv)))[1] == aEnv
    check fetchAndAccept(miF, idOf(aEnv), mirrorTrust).decision.accepted

    # Offline: export from the mirror, plan with no network.
    let now = getTime().toUnix
    let offlineA = exportOffline(miF, idOf(aEnv), mirrorTrust)
    let planA = planFromOffline(offlineA, idOf(aEnv), mirrorTrust, now, 3600, newSecurityMemory(), default(Digest32),
                                admittedLicenses = @["MIT"])
    check planA.ok
    check lockMembers(planA.plan.lockBytes) == @[idOf(aEnv)]
    let offlineB = exportOffline(miF, idOf(bEnv), mirrorTrust)
    let planB = planFromOffline(offlineB, idOf(bEnv), mirrorTrust, now, 3600, newSecurityMemory(), default(Digest32),
                                admittedLicenses = @["MIT"])
    check not planB.ok
    check planB.refusals.mapIt(it.reason) == @[rrBlockedByPolicy]

    # Stale: a day later the frozen snapshot is refused unless the
    # organization allows offline installs; the block still holds then.
    let later = now + 86400
    check planFromOffline(offlineA, idOf(aEnv), mirrorTrust, later, 3600, newSecurityMemory(), default(Digest32)).stalePolicy
    check planFromOffline(offlineA, idOf(aEnv), mirrorTrust, later, 3600, newSecurityMemory(), default(Digest32),
      allowStaleOffline = true, admittedLicenses = @["MIT"]).ok
    check not planFromOffline(offlineB, idOf(bEnv), mirrorTrust, later, 3600, newSecurityMemory(), default(Digest32),
      allowStaleOffline = true, admittedLicenses = @["MIT"]).ok

    # Offline planning needs the machine's memory and advances it, and a
    # plan is over the generation the caller names.
    expect RemixError:
      discard planFromOffline(offlineA, idOf(aEnv), mirrorTrust, now, 3600, nil,
                              default(Digest32))
    let seen = newSecurityMemory()
    check planFromOffline(offlineA, idOf(aEnv), mirrorTrust, now, 3600, seen,
                          default(Digest32), admittedLicenses = @["MIT"]).ok
    check seen.largestSize(kid(mirrorKey)) > 0
    var base: Digest32
    base[0] = 9
    let over = planFromOffline(offlineA, idOf(aEnv), mirrorTrust, now, 3600, seen, base,
                               admittedLicenses = @["MIT"])
    check over.ok
    check lockBase(over.plan.lockBytes) == base
    # A checkpoint from the future is refused with a fresh memory too.
    check planFromOffline(offlineA, idOf(aEnv), mirrorTrust, now - 7200, 3600,
      newSecurityMemory(), default(Digest32), admittedLicenses = @["MIT"]).stalePolicy

    # Missing revocation: the liar's own view is self-consistent, but set
    # against any upstream snapshot its missing policy is evidence.
    let liarPolicy = committedPolicy(fetchPolicySnapshot(liarF, liarTrust))
    let upPolicy = committedPolicy(fetchPolicySnapshot(upF, upstreamTrust))
    check liarPolicy.len == 0
    check missingPolicy(liarPolicy, upPolicy) == @[statementId(blockVerdict(idOf(bEnv)))]
    let honestPolicy = committedPolicy(fetchPolicySnapshot(miF, mirrorTrust))
    check missingPolicy(honestPolicy, upPolicy).len == 0

    # A bundle that withholds the verdict is incomplete: its committed
    # list still names it.
    proc planReason(bytes: seq[byte]): string =
      try:
        discard planFromOffline(bytes, idOf(bEnv), mirrorTrust, now, 3600, newSecurityMemory(), default(Digest32),
                                admittedLicenses = @["MIT"])
        "accepted"
      except RemixError as e:
        $e.reason
    let trimmed = readBundle(offlineB).entries.filterIt(not (it.kind == bekStatementEnvelope and
      decodeStatement(decodeEnvelope(it.bytes).body).kind == skVerdict))
    check planReason(writeBundle(trimmed.mapIt((it.kind, it.bytes)))) == $rrIncompleteEvidence
    # Trimming the committed list too no longer matches the checkpoint's
    # commitment.
    var both: seq[(BundleEntryKind, seq[byte])]
    for e in trimmed:
      if e.kind == bekCommittedList:
        var p = decodeCommittedLists(e.bytes)
        p.policy = p.policy.filterIt(it.identity != statementId(blockVerdict(idOf(bEnv))))
        both.add (e.kind, encodeCommittedLists(p))
      else:
        both.add (e.kind, e.bytes)
    check planReason(writeBundle(both)) == $rrDigestMismatch

  test "a witnessed offline bundle installs; its witnesses carry no proof (falsifier 25)":
    # Built by hand from a local log, exactly as `exportOffline` lays it
    # out, plus the witness statement the trust configuration requires.
    var l = initLocalLog(mirrorKey)
    let alice = generateKeypair()
    let g = decodeEnvelope(genesis(alice))
    discard l.append(g)
    let (mEnv, mBlob) = manifest("alice/witnessed", alice)
    let pos = l.append(decodeEnvelope(mEnv))
    let cp = l.checkpoint(issuedAt = getTime().toUnix)
    let witnessKey = generateKeypair()
    let w = newWitnessStatement(cp, witnessKey, @["append-only", "projection"])
    let ev = l.evidence(cp)
    proc proofOf(kind: RecordKind; rec: LoggedRecord): seq[byte] =
      encodeProofRecord(ProofRecord(recordKind: kind,
        identity: envelopeIdentity(decodeEnvelope(rec.envelopeBytes)),
        leafIndex: rec.index, treeSize: uint64(l.size), path: rec.proof))
    proc bundle(withWitness: bool): seq[byte] =
      var entries = @[(bekManifestEnvelope, mEnv), (bekBlob, mBlob),
        (bekStatementEnvelope, encodeEnvelope(cp)),
        (bekCommittedList, encodeCommittedLists(Projection(policy: ev.policy,
          heads: ev.heads, owners: ev.owners))),
        (bekKeyLogEnvelope, encodeEnvelope(g)),
        (bekTransparencyProof, proofOf(rkKeyLogEntry, l.logged(0, cp))),
        (bekTransparencyProof, proofOf(rkManifest, l.logged(pos, cp)))]
      if withWitness: entries.add (bekStatementEnvelope, encodeEnvelope(w))
      writeBundle(entries)
    var trust = mirrorTrust
    trust.witnessRequirements = @[WitnessRequirement(log: kid(mirrorKey),
      keys: @[kid(witnessKey)], scope: "projection", threshold: 1)]
    let id = idOf(mEnv)
    let ok = planFromOffline(bundle(true), id, trust, getTime().toUnix, 3600, newSecurityMemory(), default(Digest32),
                             admittedLicenses = @["MIT"])
    check ok.ok
    var reason = "accepted"
    try:
      discard planFromOffline(bundle(false), id, trust, getTime().toUnix, 3600, newSecurityMemory(), default(Digest32),
                              admittedLicenses = @["MIT"])
    except RemixError as e:
      reason = $e.reason
    check reason == $rrMissingAuthorSignature

  test "a mirror stops on a split view and keeps the evidence":
    let root = createTempDir("remix-federation-", "")
    var up = startDouble(root / "upstream", upstreamKey, policyKeys = policyKeys,
                         policyThreshold = 2)
    defer:
      up.stopDouble()
      removeDir(root)
    let upF = httpFetch(up.readBase)
    let alice = generateKeypair()
    discard submit(up.intakeBase, "release", genesis(alice))
    check upF.waitFor200("/v1/key-log/" & toHex(kid(alice)))
    let m = newMirrorSync(upF, upstreamTrust, root / "mirror")
    check m.sync() == soSynced
    # The upstream key signs a different tree of the same size.
    let real = decodeStatement(decodeEnvelope(upF("/v1/checkpoint/latest")[1]).body)
    var forged = newStatementEnvelope(Statement(kind: skLogCheckpoint, subjectKind: sbLog,
      subject: kid(upstreamKey), treeSize: real.treeSize, rootHash: d32(77),
      scope: real.scope, issuedAt: real.issuedAt))
    forged.signEnvelope(upstreamKey)
    let forgedBytes = encodeEnvelope(forged)
    m.upstream = proc (path: string): (int, seq[byte]) =
      if path == "/v1/checkpoint/latest": (200, forgedBytes) else: upF(path)
    check m.sync() == soSplitView
    check m.evidence.len == 1
    let (a, b) = m.evidence[0]
    check verifyEquivocationEvidence(EquivocationEvidence(
      a: verifyCheckpoint(a, upstreamTrust.logKeys),
      b: verifyCheckpoint(b, upstreamTrust.logKeys)), upstreamTrust.logKeys)

suite "Remix M7 — statements that only a newer version understands":
  # No honest registry of this version logs one, so it is put into the log
  # on disk and the registrar is started again over it.

  proc strOf(b: seq[byte]): string =
    for x in b: result.add char(x)
  proc cfgOf(root: string): RegistrarConfig =
    result = dirs(root)
    result.policyKeys = policyKeys
    result.policyThreshold = 2
  proc front(root: string): Fetch =
    let published = dirs(root).publishDir
    result = proc (path: string): (int, seq[byte]) =
      let (ok, rel) = routeToFile(path)
      let file = published / "current" / rel
      if not ok or not fileExists(file): return (404, @[])
      (200, bytesOf(readFile(file)))
  proc newer(st: Statement; by: seq[PeerKeypair]): Envelope =
    ## `st` with a critical extension that nobody knows yet.
    var with = st
    with.extensions = @[Extension(id: "later", critical: false, payload: @[1'u8])]
    var body = encodeStatement(with)
    body[strOf(body).find("later") - 5] = 1
    result = Envelope(schemaVersion: RemixSchemaVersion, recordKind: rkStatement, body: body)
    for k in by: result.signEnvelope(k)
    doAssert (try: (discard decodeStatement(body); "read") except RemixError as e: $e.reason) ==
      $rrUnknownCriticalExtension
  proc about(id: Digest32; kind: StatementKind; scope: seq[string] = @[];
             issuer = default(Digest32); supersedes = default(Digest32)): Statement =
    Statement(kind: kind, subjectKind: sbRelease, subject: id, scope: scope, issuer: issuer,
              supersedes: supersedes)
  proc planned(f: Fetch; id: Digest32; extra: seq[Envelope] = @[]): PlanResult =
    let entries = readBundle(exportOffline(f, id, upstreamTrust)).entries.mapIt((it.kind, it.bytes)) &
      extra.mapIt((bekStatementEnvelope, encodeEnvelope(it)))
    planFromOffline(writeBundle(entries), id, upstreamTrust, getTime().toUnix, 3600,
      newSecurityMemory(), d32(9), @[], admittedLicenses = @["MIT"])

  let root = createTempDir("remix-newer-", "")
  let alice = generateKeypair()
  let (bytes, blob) = manifest("alice/one", alice)
  let id = idOf(bytes)
  proc started(name: string; injected: seq[Envelope]): Registrar =
    ## A registry with one release, and `injected` in its log.
    let cfg = cfgOf(root / name)
    var reg = newRegistrar(cfg, upstreamKey)
    let spool = initSpool(cfg.spoolDir)
    for (kind, payload) in [(mtSubmitRelease, genesis(alice)), (mtSubmitBlob, blob),
                            (mtSubmitRelease, bytes)]:
      discard spool.deliver("i", encodeMessage(BoundaryMessage(msgType: kind, intake: "i",
                                                               rateKey: "k", payload: payload)))
    for o in reg.tick(): doAssert o.admitted, o.detail
    for i, env in injected:
      writeFile(cfg.dataDir / "log" / align($(reg.log.size + i), 12, '0'), strOf(encodeEnvelope(env)))
    result = newRegistrar(cfg, upstreamKey)
    discard result.tick()

  test "a mirror stops before a block that it can't read":
    discard started("block", @[newer(about(id, skVerdict, @["block"]), @[policyA, policyB])])
    let f = front(root / "block")
    check fetchAndAccept(f, id, upstreamTrust).decision.reason == rrBlockedByPolicy
    let mirror = root / "mirror"
    discard newRegistrar(cfgOf(mirror), mirrorKey)
    let sync = newMirrorSync(f, upstreamTrust, mirror)
    for _ in 1 .. 2:       # it doesn't take the checkpoint for done either
      try:
        discard sync.sync()
        check false
      except RemixError as e:
        check e.reason == rrUnknownCriticalExtension
        check "nothing is mirrored" in e.msg
    check toSeq(walkDir(cfgOf(mirror).policyInbox)).len == 0
    check initSpool(cfgOf(mirror).spoolDir).pending.len == 0

  test "a mirror stops before a block whose signers it doesn't all know":
    # The upstream has a third policy key since. Two keys that the mirror
    # knows signed as well, so the block is in force at the upstream.
    let third = generateKeypair()
    var signed = newStatementEnvelope(about(id, skVerdict, @["block"]))
    for k in [policyA, policyB, third]: signed.signEnvelope(k)
    discard started("third", @[signed])
    let f = front(root / "third")
    check fetchAndAccept(f, id, upstreamTrust).decision.reason == rrBlockedByPolicy
    let mirror = root / "mirror-third"
    var cfg = cfgOf(mirror)
    let old = newRegistrar(cfg, mirrorKey)
    let sync = newMirrorSync(f, upstreamTrust, mirror)
    for _ in 1 .. 2:
      try:
        discard sync.sync()
        check false
      except RemixError as e:
        check e.reason == rrForbiddenContent
        check "nothing is mirrored" in e.msg
    check old.tick().len == 0
    # With the third key it carries both.
    cfg.policyKeys.add kid(third)
    var trust = upstreamTrust
    trust.policyKeys.add kid(third)
    let now = newRegistrar(cfg, mirrorKey)
    check newMirrorSync(f, trust, mirror).sync() == soSynced
    check now.tick().allIt(it.admitted)
    check policyCount(front(mirror)) == 1
    check fetchAndAccept(front(mirror), id, mirrorTrust).decision.reason == rrBlockedByPolicy

  test "a page shows a yank that it can't read, as the gate does":
    discard started("yank", @[newer(about(id, skYank, issuer = kid(alice)), @[alice])])
    let f = front(root / "yank")
    check planned(f, id).refusals.mapIt(it.reason) == @[rrYanked]
    let view = viewFor(f, id, upstreamTrust, "x86_64-linux")
    check vsYanked in deriveStates(view)
    check not isInstallable(deriveStates(view))
    check view.notUnderstood == 1

  test "a page shows a warning until it is lifted, as the gate does":
    let reg = started("warning", @[])
    let f = front(root / "warning")
    proc decree(st: Statement): Digest32 =
      var env = newStatementEnvelope(st)
      for k in [policyA, policyB]: env.signEnvelope(k)
      doAssert reg.addPolicyStatement(env)
      discard reg.tick()
      statementId(env)
    proc shown(): (bool, int) =
      (vsWarning in deriveStates(viewFor(f, id, upstreamTrust, "x86_64-linux")),
       planned(f, id).warnings.len)
    check shown() == (false, 0)
    let first = decree(about(id, skVerdict, @["warn"]))
    check shown() == (true, 1)
    discard decree(about(id, skVerdict, supersedes = first))
    check shown() == (false, 0)

  test "a statement that nobody can read changes nothing for the others":
    let reader = generateKeypair()
    let unread = newer(about(id, skReview, @["files"], kid(reader)), @[reader])
    discard started("strangers", @[])
    let f = front(root / "strangers")
    check planned(f, id).ok
    check planned(f, id, @[unread]).ok
    let cp = decodeEnvelope(f("/v1/checkpoint/latest")[1])
    let odd = newer(Statement(kind: skWitness, subjectKind: sbStatement, issuer: kid(reader),
      subject: envelopeIdentity(cp), scope: @["append-only"]), @[reader])
    let good = newWitnessStatement(cp, policyA, @["append-only"])
    let need = WitnessRequirement(log: kid(upstreamKey), keys: @[kid(policyA)],
                                  scope: "append-only", threshold: 1)
    check witnessCount(cp, @[odd, good], need) == 1
    check witnessCount(cp, @[odd], need) == 0
    check planned(f, id, @[odd]).ok
    # The registry goes on taking statements about a release that has a
    # block which it can't read.
    let reg = started("blocked", @[newer(about(id, skVerdict, @["block"]), @[policyA, policyB])])
    var yank = newStatementEnvelope(about(id, skYank, issuer = kid(alice)))
    yank.signEnvelope(alice)
    discard initSpool(cfgOf(root / "blocked").spoolDir).deliver("i", encodeMessage(
      BoundaryMessage(msgType: mtSubmitRelease, intake: "i", rateKey: "k",
                      payload: encodeEnvelope(yank))))
    check reg.tick().mapIt(it.admitted) == @[true]

  removeDir(root)
