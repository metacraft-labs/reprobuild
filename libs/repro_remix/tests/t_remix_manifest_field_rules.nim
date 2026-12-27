## Remix manifest field rules, one boundary at a time.
##
## The codec promises that every identifier has exactly one spelling, that
## free text carries no control characters other than newline and tab, that
## object ids and tree digests are full-width lowercase hex, and that every
## index and numeric field is checked against its bound. The broader suites
## exercise these rules with a single hostile value each; this file pins the
## edges: the last accepted value next to the first refused one, and the
## accepted spellings next to the refused ones, so a rule that drifts by one
## in either direction is noticed.
##
## Everything runs through the public encoder and decoder with real keys.

import std/[sequtils, unittest]

from blake3 import nil
import repro_remix
import ../../repro_peer_cache/src/repro_peer_cache/auth as peerAuth

proc d32(seed: byte): Digest32 =
  for i in 0 ..< 32:
    result[i] = seed xor byte(i)

proc bytesOf(s: string): seq[byte] = s.mapIt(byte(ord(it)))

proc blob(text, mediaType: string): BlobRef =
  BlobRef(id: blobId(bytesOf(text)), mediaType: mediaType,
          size: uint64(text.len))

let alice = generateKeypair()
let aliceId = Digest32(keyIdOf(alice))

proc original(pkg: string; seed: byte): OriginalRef =
  OriginalRef(package: pkg, interfaceFingerprint: d32(seed),
    catalogWorkspace: "reprobuild-packages",
    catalogRemote: "https://github.com/metacraft-labs/reprobuild-packages",
    catalogRevision: "0123456789abcdef0123456789abcdef01234567",
    catalogInterfaceArtifact: d32(seed + 1))

proc baseManifest(): Manifest =
  Manifest(
    remixName: "alice/compact-tabs", version: "1.0.0",
    intent: "Shorter tabs.", license: "MIT",
    targets: @[Target(original: original("firefox", 1),
                      constraintKind: ckExactFingerprint)],
    patches: @[Patch(appliesToKind: ptTarget, appliesToIndex: 0,
      blob: blob("--- a/x\n+++ b/x\n", "text/x-diff"), strip: 1, order: 0)],
    authors: @[aliceId])

template refusesWith(expected: RemixRefusal; body: untyped) =
  var got = "no refusal"
  try:
    body
  except RemixError as e:
    got = $e.reason
  check got == $expected

proc refusalOf(f: proc ()): string =
  ## The refusal reason `f` raises, or "no refusal".
  try:
    f()
    "no refusal"
  except RemixError as e:
    $e.reason

proc roundTrips(m: Manifest): bool =
  ## Encodes, signs, decodes and verifies `m`, and compares the result.
  var env = newManifestEnvelope(m)
  env.signEnvelope(alice)
  decodeAndVerify(encodeEnvelope(env)).manifest == m

const
  sha1Hex = "0123456789abcdef0123456789abcdef01234567"
  sha256Hex = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

proc withSource(digest: string; revision = sha1Hex): Manifest =
  result = baseManifest()
  result.sources = @[SourceTree(repo: "firefox", remote: "https://example.org/firefox",
                                revision: revision, digest: digest)]

suite "Remix manifest field rules — text":

  test "identifiers refuse an interior space and the DEL byte":
    var m = baseManifest()
    m.version = "1.0 beta"
    refusesWith(rrInvalidText): discard encodeManifest(m)
    m = baseManifest()
    m.targets[0].original.package = "fire\x7ffox"
    refusesWith(rrInvalidText): discard encodeManifest(m)
    m = baseManifest()
    m.version = "1.0-beta~1"
    check roundTrips(m)

  test "spaced fields accept single spaces and refuse doubled, leading or trailing ones":
    var m = baseManifest()
    m.license = "MIT OR Apache-2.0"
    check roundTrips(m)
    for license in ["MIT  OR Apache-2.0", "MIT ", " MIT"]:
      checkpoint license
      m = baseManifest()
      m.license = license
      refusesWith(rrInvalidText): discard encodeManifest(m)

  test "free text keeps newline and tab and refuses DEL and C1 controls":
    var m = baseManifest()
    m.intent = "Shorter tabs.\n\tKeeps titles legible."
    check roundTrips(m)
    for intent in ["del\x7f", "c1\xc2\x80", "c1\xc2\x9f"]:
      checkpoint intent
      m = baseManifest()
      m.intent = intent
      refusesWith(rrInvalidText): discard encodeManifest(m)

  test "remix name parts must start with a lowercase letter or digit":
    for name in ["alice/-tabs", "alice/.tabs", "_alice/tabs",
        "alice/tabs/extra"]:
      checkpoint name
      var m = baseManifest()
      m.remixName = name
      refusesWith(rrInvalidText): discard encodeManifest(m)
    var m = baseManifest()
    m.remixName = "0alice/9tabs.v2_x-y"
    check roundTrips(m)

  test "object ids are full-width lowercase hex, 40 or 64 characters":
    var m = baseManifest()
    m.targets[0].original.catalogRevision = sha256Hex
    check roundTrips(m)
    m = baseManifest()
    m.targets[0].original.catalogRevision = "0123456789ABCDEF0123456789abcdef01234567"
    refusesWith(rrInvalidText): discard encodeManifest(m)
    refusesWith(rrInvalidText):
      discard encodeManifest(withSource("git-sha1:" & sha1Hex,
                                        revision = sha1Hex[0 ..< 39] & "A"))

  test "tree digests name a known algorithm at its own width, in lowercase":
    check roundTrips(withSource("git-sha1:" & sha1Hex))
    check roundTrips(withSource("git-sha256:" & sha256Hex))
    check roundTrips(withSource("blake3:" & sha256Hex))
    refusesWith(rrInvalidText): discard encodeManifest(withSource("git-sha1:" & sha256Hex))
    refusesWith(rrInvalidText): discard encodeManifest(withSource("blake3:" & sha1Hex))
    refusesWith(rrInvalidText):
      discard encodeManifest(withSource("git-sha1:" & sha1Hex[0 ..< 39] & "A"))
    refusesWith(rrUnknownVocabulary): discard encodeManifest(withSource("md5:" & sha1Hex))
    refusesWith(rrInvalidText): discard encodeManifest(withSource(":" & sha1Hex))

  test "a data migration names both its store and its edge":
    var m = baseManifest()
    m.dataMigrations = @[DataMigration(store: "profile", kind: mkReversible,
        edge: "v1-v2", reverseEdge: "v2-v1")]
    check roundTrips(m)
    m.dataMigrations[0].edge = ""
    refusesWith(rrInvalidText): discard encodeManifest(m)

suite "Remix manifest field rules — bounds and references":

  test "a declared blob of zero bytes is refused":
    var m = baseManifest()
    m.patches[0].blob.size = 0
    check refusalOf(proc () = discard encodeManifest(m)) == $rrInvalidText

  test "blob size bounds admit the bound itself":
    var m = baseManifest()
    m.patches[0].blob.size = MaxBlobBytes
    check roundTrips(m)
    m = baseManifest()
    m.assets = @[BlobRef(id: d32(5), mediaType: "image/png",
        size: MaxAssetBytes)]
    check roundTrips(m)

  test "a patch index equal to the list length dangles":
    var m = baseManifest()
    m.patches[0].appliesToIndex = 1
    check refusalOf(proc () = discard encodeManifest(m)) == $rrDanglingReference

  test "a patch is bounded by the list its kind points into":
    # Two targets and no sources: the second target is a valid patch
    # target, and source 0 does not exist.
    var m = baseManifest()
    m.targets.add Target(original: original("thunderbird", 9),
                         constraintKind: ckExactFingerprint)
    m.patches[0].appliesToIndex = 1
    check roundTrips(m)
    m.patches[0].appliesToKind = ptSource
    m.patches[0].appliesToIndex = 0
    refusesWith(rrDanglingReference): discard encodeManifest(m)
    # One source and one target: source 0 is valid, source 1 is not.
    m = withSource("git-sha1:" & sha1Hex)
    m.patches[0].appliesToKind = ptSource
    check roundTrips(m)
    m.patches[0].appliesToIndex = 1
    refusesWith(rrDanglingReference): discard encodeManifest(m)

  test "patch strip admits 16 and refuses 17":
    var m = baseManifest()
    m.patches[0].strip = 16
    check roundTrips(m)
    m.patches[0].strip = 17
    refusesWith(rrBound): discard encodeManifest(m)

  test "a test naming the fragment one past the end dangles":
    var m = baseManifest()
    m.graphFragments = @[blob("package tabs_test: discard", "text/x-nim")]
    m.tests = @[TestRef(name: "tabs-test", fragment: 0)]
    check roundTrips(m)
    m.tests[0].fragment = 1
    refusesWith(rrDanglingReference): discard encodeManifest(m)

  test "health check timeouts run from 1 to 3600 seconds":
    var m = baseManifest()
    for (timeout, ok) in [(0'u32, false), (1'u32, true), (3600'u32, true), (
        3601'u32, false)]:
      checkpoint $timeout
      m.healthChecks = @[HealthCheck(kind: hcUnitActive, target: "tabs.service",
                                     timeoutSeconds: timeout)]
      if ok:
        check roundTrips(m)
      else:
        refusesWith(rrBound): discard encodeManifest(m)

  test "scoped permission kinds require a scope":
    for kind in [pkFilesystemRead, pkFilesystemWrite, pkDevice, pkIpc,
        pkDataMigration]:
      checkpoint $kind
      var m = baseManifest()
      m.permissions = @[Permission(kind: kind, scope: "")]
      refusesWith(rrInvalidText): discard encodeManifest(m)
      m.permissions[0].scope = "org.example.tabs"
      check roundTrips(m)

  test "a manifest with no authors is refused":
    var m = baseManifest()
    m.authors = @[]
    check refusalOf(proc () = discard encodeManifest(m)) == $rrMissingAuthorSignature

  test "one configurable may take contributions at different priorities":
    var m = baseManifest()
    let value = blob("compact", "text/plain")
    m.configuration = @[
      ConfigContribution(configurable: "tabs.height", schemaFingerprint: d32(3),
                         priority: cpSet, operation: coReplace, value: value),
      ConfigContribution(configurable: "tabs.height", schemaFingerprint: d32(3),
                         priority: cpOverride, operation: coReplace, value: value)]
    check roundTrips(m)
    m.configuration[1].priority = cpSet
    refusesWith(rrDuplicate): discard encodeManifest(m)

suite "Remix record identities":

  test "only a manifest envelope has a release id":
    var env = newManifestEnvelope(baseManifest())
    discard releaseId(env)
    env.recordKind = rkStatement
    check refusalOf(proc () = discard releaseId(env)) == $rrUnknownRecordKind

  test "each record kind's identity is framed by its own published context":
    # Identity = BLAKE3(u32le(len(context)) ‖ context ‖ u16le(schemaVersion)
    # ‖ u32le(requiredFeatures) ‖ u8(recordKind) ‖ body), recomputed here
    # from the published context strings rather than from the library.
    proc framed(context: string; kind: RecordKind; body: seq[byte]): Digest32 =
      var buf: seq[byte]
      for i in 0 ..< 4:
        buf.add byte((uint32(context.len) shr (8 * i)) and 0xff)
      buf.add bytesOf(context)
      buf.add [byte(RemixSchemaVersion and 0xff), byte(
          RemixSchemaVersion shr 8)]
      buf.add [0'u8, 0, 0, 0]
      buf.add byte(ord(kind))
      buf.add body
      let d = blake3.digest(buf)
      for i in 0 ..< 32:
        result[i] = d[i]
    let body = encodeManifest(baseManifest())
    for (kind, context) in [(rkManifest, "reproos.remix.release.v1"),
                            (rkComposition, "reproos.remix.composition.v1"),
                            (rkStatement, "reproos.remix.statement.v1"),
                            (rkKeyLogEntry, "reproos.remix.key-log.v1"),
                            (rkInstallLock, "reproos.remix.install-lock.v1"),
                            (rkBundleIndex, "reproos.remix.bundle-index.v1")]:
      checkpoint context
      let env = Envelope(schemaVersion: RemixSchemaVersion, recordKind: kind, body: body)
      check envelopeIdentity(env) == framed(context, kind, body)
    check Digest32(releaseId(newManifestEnvelope(baseManifest()))) ==
      framed("reproos.remix.release.v1", rkManifest, body)

  test "digests print as 64 lowercase hex characters, high nibble first":
    var d: Digest32
    d[0] = 0xab
    d[31] = 0x0f
    let s = toHex(d)
    check s.len == 64
    check s[0 .. 1] == "ab"
    check s[62 .. 63] == "0f"
    check $ReleaseId(d) == "blake3:" & s
