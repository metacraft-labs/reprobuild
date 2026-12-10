## Edge cases of the Remix offline path: manifest signature policy, lineage
## walking, export bundle completeness and the unified-diff patch reader.
##
## The cases sit on the boundaries the doc comments promise: a lineage
## exactly as deep as the bound is accepted and one generation more is
## refused; a diamond is not a cycle; a bundle whose index repeats an entry
## or whose blob is shorter than the manifest declares is refused; a hunk
## whose old side runs out at end of input disagrees with its header; an
## insertion conflicts with an edit of the next line whichever side it is
## on; and a verifier handed another record kind refuses it as such before
## reading its body.
##
## Hostile bundles are written byte for byte the way an attacker would,
## bypassing the writer's canonicalisation. No mocks: real keys, real
## codec, real digest and signature checks.

import std/[sequtils, tables, unittest]

import ssz_serialization
import repro_remix
import ../../repro_peer_cache/src/repro_peer_cache/auth as peerAuth

proc bytesOf(s: string): seq[byte] = s.mapIt(byte(ord(it)))

proc d32(seed: byte): Digest32 =
  for i in 0 ..< 32:
    result[i] = seed xor byte(i)

proc nth(n: int): Digest32 =
  ## A distinct digest per integer, for synthetic lineage nodes.
  result[0] = byte(n and 0xff)
  result[1] = byte((n shr 8) and 0xff)
  result[2] = 0xa5

proc cmpD(a, b: Digest32): int =
  for i in 0 ..< 32:
    if a[i] != b[i]:
      return cmp(a[i], b[i])
  0

proc refusal(f: proc ()): string =
  ## The stable reason code `f` refused with, or "accepted".
  try:
    f()
    "accepted"
  except RemixError as e:
    $e.reason

let alice = generateKeypair()
let bob = generateKeypair()
let mallory = generateKeypair()
let aliceId = Digest32(keyIdOf(alice))
let bobId = Digest32(keyIdOf(bob))

let patchBytes = bytesOf("--- a/tabs.css\n+++ b/tabs.css\n@@ -1 +1 @@\n-h: 40px\n+h: 28px\n")
let configBytes = bytesOf("28")

proc manifest(authors: seq[Digest32]; configSize = uint64(
    configBytes.len)): Manifest =
  Manifest(
    remixName: "alice/compact-tabs", version: "1.0.0",
    intent: "Shorter tabs.", license: "MIT",
    targets: @[Target(original: OriginalRef(package: "firefox",
      interfaceFingerprint: d32(1), catalogWorkspace: "reprobuild-packages",
      catalogRemote: "https://github.com/metacraft-labs/reprobuild-packages",
      catalogRevision: "0123456789abcdef0123456789abcdef01234567",
      catalogInterfaceArtifact: d32(2)), constraintKind: ckExactFingerprint)],
    patches: @[Patch(appliesToKind: ptTarget, appliesToIndex: 0,
      blob: BlobRef(id: blobId(patchBytes), mediaType: "text/x-diff",
                    size: uint64(patchBytes.len)), strip: 1, order: 0)],
    configuration: @[ConfigContribution(configurable: "firefox.tabHeight",
      schemaFingerprint: d32(3), priority: cpSet, operation: coReplace,
      value: BlobRef(id: blobId(configBytes), mediaType: "text/plain",
                     size: configSize))],
    authors: authors)

proc signedBytes(m: Manifest; keys: seq[PeerKeypair]): seq[byte] =
  var env = newManifestEnvelope(m)
  for k in keys:
    env.signEnvelope(k)
  encodeEnvelope(env)

proc indexEnd(b: seq[byte]): int =
  var n = 0
  for i in 0 ..< 4:
    n = n or (int(b[8 + i]) shl (8 * i))
  12 + n

# The bundle index as it is laid out on the wire, so that tests can write
# indexes the writer would never produce.
type
  IndexEntry = object
    kind: uint8
    digest: Digest32
    offset: uint64
    length: uint64

  IndexBody = object
    entries: List[IndexEntry, MaxBundleEntries]

proc handBundle(index: seq[IndexEntry]; data: seq[byte]): seq[byte] =
  let body = SSZ.encode(IndexBody(
    entries: List[IndexEntry, MaxBundleEntries].init(index)))
  result = encodeEnvelope(Envelope(schemaVersion: RemixSchemaVersion,
    requiredFeatures: 0, recordKind: rkBundleIndex, body: body))
  result.add data

proc chainResolver(generations: int): ParentResolver =
  ## Node k's only parent is node k + 1; node `generations` has none, so
  ## the root (node 0) has exactly `generations` ancestors in a line.
  result = proc (id: ReleaseId): (bool, seq[Digest32]) =
    for k in 0 .. generations:
      if Digest32(id) == nth(k):
        return (true, (if k < generations: @[nth(k + 1)] else: @[]))
    (false, @[])

proc tableResolver(t: Table[Digest32, seq[Digest32]]): ParentResolver =
  result = proc (id: ReleaseId): (bool, seq[Digest32]) =
    let key = Digest32(id)
    if key in t: (true, t[key]) else: (false, @[])

suite "Remix — manifest signature policy edges":

  test "a two-author manifest verifies only with exactly its authors' signatures":
    let m = manifest(if cmpD(aliceId, bobId) < 0: @[aliceId, bobId] else: @[
        bobId, aliceId])
    let both = decodeAndVerify(signedBytes(m, @[alice, bob]))
    check both.authors.len == 2
    check refusal(proc () = discard decodeAndVerify(signedBytes(m, @[
        alice]))) ==
      $rrMissingAuthorSignature
    check refusal(proc () = discard decodeAndVerify(signedBytes(m, @[alice, bob,
        mallory]))) ==
      $rrForbiddenContent

  test "a signature carrying another key than its key id names is a key mismatch":
    var env = decodeEnvelope(signedBytes(manifest(@[aliceId]), @[alice]))
    env.signatures[0].publicKey = @(mallory.publicKey)
    check refusal(proc () = discard verifiedSigners(env)) == $rrKeyMismatch
    check refusal(proc () = discard verifyManifestEnvelope(env)) == $rrKeyMismatch

  test "a non-manifest envelope is refused as the wrong record kind before its body is read":
    var statement = Envelope(schemaVersion: RemixSchemaVersion, recordKind: rkStatement,
                             body: bytesOf("not a manifest body"))
    statement.signEnvelope(alice)
    check refusal(proc () = discard verifyManifestEnvelope(statement)) == $rrUnknownRecordKind
    # The index record at the head of a bundle is a well-formed envelope of
    # another kind; the manifest verifier must not try to read it.
    let bundle = writeBundle([(bekBlob, configBytes)])
    let indexFrame = bundle[0 ..< indexEnd(bundle)]
    check refusal(proc () = discard decodeAndVerify(indexFrame)) == $rrUnknownRecordKind

suite "Remix — lineage walk edges":

  test "a lineage exactly as deep as the bound is accepted, one more is refused":
    let root = ReleaseId(nth(0))
    let atBound = walkLineage(root, chainResolver(3), maxDepth = 3)
    check atBound.isComplete
    check atBound.ancestors == @[ReleaseId(nth(1)), ReleaseId(nth(2)),
        ReleaseId(nth(3))]
    check refusal(proc () = discard walkLineage(root, chainResolver(4),
        maxDepth = 3)) ==
      $rrLineageTooDeep

  test "the default depth bound admits a lineage of exactly that many generations":
    let root = ReleaseId(nth(0))
    check walkLineage(root, chainResolver(MaxLineageDepth)).ancestors.len == MaxLineageDepth
    check refusal(proc () = discard walkLineage(root, chainResolver(
        MaxLineageDepth + 1))) ==
      $rrLineageTooDeep

  test "a diamond's shared ancestor is listed once and is not a cycle":
    # d -> (b, c), b -> a, c -> a
    var t = initTable[Digest32, seq[Digest32]]()
    t[d32(40)] = @[d32(20), d32(30)]
    t[d32(20)] = @[d32(10)]
    t[d32(30)] = @[d32(10)]
    t[d32(10)] = @[]
    let l = walkLineage(ReleaseId(d32(40)), tableResolver(t))
    check l.isComplete
    check l.ancestors == @[ReleaseId(d32(20)), ReleaseId(d32(10)), ReleaseId(
        d32(30))]
    check l.isAncestor(ReleaseId(d32(10)))
    check l.isAncestor(ReleaseId(d32(30)))
    check not l.isAncestor(ReleaseId(d32(40)))
    check not l.isAncestor(ReleaseId(d32(99)))

  test "a release listing itself or a descendant as parent is a cycle":
    var selfLoop = initTable[Digest32, seq[Digest32]]()
    selfLoop[d32(50)] = @[d32(50)]
    check refusal(proc () = discard walkLineage(ReleaseId(d32(50)),
        tableResolver(selfLoop))) ==
      $rrLineageCycle
    var loop = initTable[Digest32, seq[Digest32]]()
    loop[d32(60)] = @[d32(61)]
    loop[d32(61)] = @[d32(62)]
    loop[d32(62)] = @[d32(60)]
    check refusal(proc () = discard walkLineage(ReleaseId(d32(60)),
        tableResolver(loop))) ==
      $rrLineageCycle

suite "Remix — export bundle edges":

  test "a hand-written index in canonical form reads like the writer's (positive control)":
    let written = writeBundle([(bekBlob, configBytes)])
    let hand = handBundle(@[IndexEntry(kind: uint8(ord(bekBlob)), digest: blobId(configBytes),
                                       offset: 0, length: uint64(
                                           configBytes.len))],
                          configBytes)
    check hand == written
    check readBundle(hand).entries.len == 1

  test "an index that lists the same entry twice is refused as a duplicate":
    let e = IndexEntry(kind: uint8(ord(bekBlob)), digest: blobId(configBytes),
                       offset: 0, length: uint64(configBytes.len))
    var second = e
    second.offset = uint64(configBytes.len)
    let dup = handBundle(@[e, second], configBytes & configBytes)
    check refusal(proc () = discard readBundle(dup)) == $rrDuplicate

  test "a bundled blob whose size differs from the manifest's declared size is refused":
    let m = manifest(@[aliceId], configSize = uint64(configBytes.len + 1))
    let b = writeBundle([(bekManifestEnvelope, signedBytes(m, @[alice])),
                         (bekBlob, patchBytes), (bekBlob, configBytes)])
    check refusal(proc () = discard readBundle(b)) == $rrSizeMismatch
    # The same bundle with the honest size is complete.
    let ok = writeBundle([(bekManifestEnvelope, signedBytes(manifest(@[aliceId]), @[alice])),
                          (bekBlob, patchBytes), (bekBlob, configBytes)])
    check readBundle(ok).manifests.len == 1

  test "a manifest whose referenced blob is absent makes the bundle incomplete":
    let b = writeBundle([(bekManifestEnvelope, signedBytes(manifest(@[aliceId]), @[alice])),
                         (bekBlob, patchBytes)])
    check refusal(proc () = discard readBundle(b)) == $rrMissingBlob

  test "data bytes after the last indexed entry are refused":
    let b = writeBundle([(bekBlob, configBytes)])
    check refusal(proc () = discard readBundle(b & @[0'u8])) == $rrLengthMismatch

suite "Remix — patch reader edges":

  test "a hunk whose old side ends early at end of input disagrees with its header":
    # No trailing newline, so the body simply runs out after the '+' line.
    check refusal(proc () = discard parseUnifiedDiff(
      "--- a/x.c\n+++ b/x.c\n@@ -1,3 +1,1 @@\n-a\n+b", 1)) == $rrMalformed
    check refusal(proc () = discard parseUnifiedDiff(
      "--- a/x.c\n+++ b/x.c\n@@ -1,1 +1,3 @@\n-a\n+b", 1)) == $rrMalformed
    # The same shape with honest counts is read.
    let ok = parseUnifiedDiff("--- a/x.c\n+++ b/x.c\n@@ -1,2 +1,1 @@\n-a\n-b\n+c", 1)
    check ok[0].hunks == @[Hunk(oldStart: 1, oldCount: 2)]

  test "a '..' component anywhere in the stripped path is refused":
    check refusal(proc () = discard parseUnifiedDiff(
      "--- a/src/../x.c\n+++ b/src/../x.c\n@@ -1,1 +1,1 @@\n-a\n+b\n", 1)) == $rrInvalidText
    check refusal(proc () = discard parseUnifiedDiff(
      "--- a/..\n+++ b/..\n@@ -1,1 +1,1 @@\n-a\n+b\n", 1)) == $rrInvalidText

  test "an insertion conflicts with an edit of the next line, from either side":
    let insertAfter10 = Hunk(oldStart: 10, oldCount: 0)
    let editLine11 = Hunk(oldStart: 11, oldCount: 1)
    check overlaps(insertAfter10, editLine11)
    check overlaps(editLine11, insertAfter10)
    let editLine12 = Hunk(oldStart: 12, oldCount: 1)
    check not overlaps(insertAfter10, editLine12)
    check not overlaps(editLine12, insertAfter10)

  test "edits of adjacent lines conflict, edits one line apart do not":
    check overlaps(Hunk(oldStart: 5, oldCount: 2), Hunk(oldStart: 7, oldCount: 1))
    check overlaps(Hunk(oldStart: 7, oldCount: 1), Hunk(oldStart: 5, oldCount: 2))
    check not overlaps(Hunk(oldStart: 5, oldCount: 2), Hunk(oldStart: 8, oldCount: 1))
