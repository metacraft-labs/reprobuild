## Composition conflict classes, one boundary at a time.
##
## Each case composes real signed releases (decoded through the verified
## manifest path, with patch blobs as real unified diffs) and checks one
## promise of `compose`: which inputs are refused outright, which pairs of
## members are classified as conflicting and which are not, how resolutions
## are restricted to the conflicts they may settle, and how the overall
## status follows from the open conflicts. Every case pairs the conflicting
## input with the nearest compatible one, so a check that drifts in either
## direction is caught.

import std/[algorithm, sequtils, tables, unittest]

import repro_remix
import ../../repro_peer_cache/src/repro_peer_cache/auth as peerAuth

proc bytesOf(s: string): seq[byte] = s.mapIt(byte(ord(it)))

proc d32(seed: byte): Digest32 =
  for i in 0 ..< 32:
    result[i] = seed xor byte(i)

var blobStore = initTable[Digest32, seq[byte]]()

proc put(text, mediaType: string): BlobRef =
  let b = bytesOf(text)
  blobStore[blobId(b)] = b
  BlobRef(id: blobId(b), mediaType: mediaType, size: uint64(b.len))

proc diff(path: string; line: int; oldText, newText: string): string =
  "--- a/" & path & "\n+++ b/" & path & "\n@@ -" & $line & ",1 +" & $line &
    ",1 @@\n-" & oldText & "\n+" & newText & "\n"

let firefox = OriginalRef(package: "firefox", interfaceFingerprint: d32(1),
  catalogWorkspace: "reprobuild-packages",
  catalogRemote: "https://github.com/metacraft-labs/reprobuild-packages",
  catalogRevision: "0123456789abcdef0123456789abcdef01234567",
  catalogInterfaceArtifact: d32(2))

let alice = generateKeypair()
let bob = generateKeypair()
let resolver = generateKeypair()

proc release(name: string; key: PeerKeypair; patches: seq[(string, int)] = @[];
             config: seq[(string, string, ConfigPriority, ConfigOperation)] = @[];
             license = "MIT";
             permissions: seq[Permission] = @[];
             migrations: seq[string] = @[];
             sources: seq[SourceTree] = @[];
             constraint = "";
             exposed: seq[string] = @[]): VerifiedManifest =
  var m = Manifest(remixName: "u/" & name, version: "1.0.0",
    intent: "Fixture " & name & ".", license: license,
    targets: @[Target(original: firefox,
      constraintKind: (if constraint.len >
          0: ckVersionRange else: ckExactFingerprint),
      constraint: constraint)],
    authors: @[Digest32(keyIdOf(key))],
    permissions: permissions, sources: sources)
  for i, (path, line) in patches:
    m.patches.add Patch(appliesToKind: ptTarget, appliesToIndex: 0,
      blob: put(diff(path, line, "old " & name, "new " & name), "text/x-diff"),
      strip: 1, order: uint16(i))
  for (cfg, value, prio, op) in config:
    m.configuration.add ConfigContribution(configurable: cfg,
      schemaFingerprint: d32(7), priority: prio, operation: op,
      value: put(value, "text/plain"))
  m.configuration.sort(proc (a, b: ConfigContribution): int = cmp(
      a.configurable, b.configurable))
  for e in exposed.sorted():
    m.exposedConfigurables.add ExposedConfigurable(name: e,
        schemaFingerprint: d32(8))
  for s in migrations:
    m.dataMigrations.add DataMigration(store: s, kind: mkReversible,
        edge: "migrate",
                                       reverseEdge: "restore")
  var env = newManifestEnvelope(m)
  env.signEnvelope(key)
  decodeAndVerify(encodeEnvelope(env))

var parentsOf = initTable[Digest32, seq[Digest32]]()

proc remember(v: VerifiedManifest): VerifiedManifest =
  parentsOf[Digest32(v.id)] = v.manifest.parents
  v

let allPermissions = @[Permission(kind: pkFilesystemRead, scope: "user-config"),
                       Permission(kind: pkNetworkClient)]

proc specInputs(ms: seq[MemberSpec]; rs: seq[Resolution] = @[]): ComposeInputs =
  ComposeInputs(
    members: ms,
    resolutions: rs, baseLock: d32(99),
    blobs: proc (id: Digest32): (bool, seq[byte]) =
    if id in blobStore: (true, blobStore[id]) else: (false, @[]),
    parents: proc (id: ReleaseId): (bool, seq[Digest32]) =
    let k = Digest32(id)
    if k in parentsOf: (true, parentsOf[k]) else: (false, @[]),
    isBlocked: proc (id: Digest32): bool = false,
    grantedPermissions: allPermissions,
    admittedLicenses: @["MIT", "Apache-2.0"])

proc inputs(ms: seq[VerifiedManifest]; rs: seq[Resolution] = @[]): ComposeInputs =
  specInputs(ms.mapIt(MemberSpec(release: it)), rs)

proc refusal(f: proc ()): string =
  try:
    f()
    "accepted"
  except RemixError as e:
    $e.reason

proc classes(c: Composition): seq[ConflictClass] = c.conflicts.mapIt(it.class)

let tabSource = SourceTree(repo: "tabkit",
  remote: "https://example.invalid/tabkit",
  revision: "1111111111111111111111111111111111111111", digest: "blake3:" &
  toHex(d32(3)))

suite "Remix composition — conflict classes and their boundaries":

  test "a release listed twice as a member is refused as a duplicate":
    let solo = remember release("solo", alice, patches = @[("solo.css", 1)])
    let other = remember release("other", bob)
    check refusal(proc () = discard compose(inputs(@[solo, other]))) == "accepted"
    check refusal(proc () = discard compose(inputs(@[solo, other, solo]))) == $rrDuplicate

  test "a variant may set only a configurable the release exposes":
    let themed = remember release("themed", alice, exposed = @["firefox.accent"])
    let ok = compose(specInputs(@[MemberSpec(release: themed, variant: @[
      VariantValue(configurable: "firefox.accent", value: put("blue",
          "text/plain"))])]))
    check ok.status == csReady
    check ok.plan.configuration.anyIt(it.contribution.configurable == "firefox.accent")
    check refusal(proc () = discard compose(specInputs(@[MemberSpec(
      release: themed,
      variant: @[VariantValue(configurable: "firefox.hidden",
                              value: put("on", "text/plain"))])]))) == $rrDanglingReference

  test "members sharing one source revision do not conflict; different revisions do":
    var otherRev = tabSource
    otherRev.revision = "2222222222222222222222222222222222222222"
    let a = remember release("same-src-a", alice, sources = @[tabSource])
    let b = remember release("same-src-b", bob, sources = @[tabSource])
    let c = remember release("other-src-c", bob, sources = @[otherRev])
    let single = compose(inputs(@[a]))
    check single.status == csReady
    check single.conflicts.len == 0
    let same = compose(inputs(@[a, b]))
    check ccSource notin same.classes
    check same.status == csReady
    check same.plan.sources == @[tabSource]
    let differ = compose(inputs(@[a, c]))
    check differ.conflicts.filterIt(it.class == ccSource).mapIt(it.subject) ==
        @["tabkit"]

  test "an exact fingerprint pin against a version range is a package-version conflict":
    let exact = remember release("pin-exact", alice)
    let exact2 = remember release("pin-exact-2", bob)
    let ranged = remember release("pin-range", bob, constraint = ">=128")
    check ccPackageVersion notin compose(inputs(@[exact, exact2])).classes
    let c = compose(inputs(@[exact, ranged]))
    check c.conflicts.filterIt(it.class == ccPackageVersion).mapIt(
        it.subject) == @["firefox"]
    check c.status == csNeedsResolution

  test "version ranges that only touch at an excluded bound do not intersect":
    let below = remember release("below-130", alice, constraint = ">=128 <130")
    let from130 = remember release("from-130", bob, constraint = ">=130")
    let upTo130 = remember release("upto-130", alice,
        constraint = ">=128 <=130")
    let above130 = remember release("above-130", bob, constraint = ">130")
    check ccPackageVersion in compose(inputs(@[below, from130])).classes
    check ccPackageVersion in compose(inputs(@[upTo130, above130])).classes
    # Both bounds inclusive at the same version: exactly 130 satisfies both.
    check ccPackageVersion notin compose(inputs(@[upTo130, from130])).classes

  test "an equal-priority replace and append on one configurable conflict":
    let replacer = remember release("cfg-replace", alice,
      config = @[("firefox.searchEngines", "ddg", cpSet, coReplace)])
    let appender = remember release("cfg-append", bob,
      config = @[("firefox.searchEngines", "kagi", cpSet, coAppend)])
    let appender2 = remember release("cfg-append-2", alice,
      config = @[("firefox.searchEngines", "brave", cpSet, coAppend)])
    let overrider = remember release("cfg-append-override", bob,
      config = @[("firefox.searchEngines", "kagi", cpOverride, coAppend)])
    let c = compose(inputs(@[replacer, appender]))
    check c.conflicts.filterIt(it.class == ccConfiguration).mapIt(it.subject) ==
      @["firefox.searchEngines"]
    # Two appends commute, and different priorities are ordered by priority.
    check ccConfiguration notin compose(inputs(@[appender, appender2])).classes
    check ccConfiguration notin compose(inputs(@[replacer, overrider])).classes

  test "a license expression joined by AND needs every operand admitted":
    let both = remember release("lic-and-ok", alice,
        license = "MIT AND Apache-2.0")
    check compose(inputs(@[both])).status == csReady
    let half = remember release("lic-and-half", bob,
        license = "GPL-3.0-only AND MIT")
    let c = compose(inputs(@[half]))
    check c.status == csRefused
    check c.classes == @[ccLicense]
    let halfFirst = remember release("lic-and-half-2", bob,
        license = "MIT AND GPL-3.0-only")
    check compose(inputs(@[halfFirst])).classes == @[ccLicense]

  test "a replacement value resolves only a configuration conflict":
    let compact = remember release("rv-compact", alice, patches = @[("tabs.css", 10)],
      config = @[("firefox.tabHeight", "28", cpSet, coReplace)])
    let roomy = remember release("rv-roomy", bob, patches = @[("tabs.css", 11)],
      config = @[("firefox.tabHeight", "44", cpSet, coReplace)])
    let open = compose(inputs(@[compact, roomy]))
    check open.classes == @[ccPatch, ccConfiguration]
    let pc = open.conflicts[0]
    let cc = open.conflicts[1]
    let value = put("36", "text/plain")
    let author = Digest32(keyIdOf(resolver))
    # On the configuration conflict it is accepted and enters the plan.
    let patchFix = Resolution(class: ccPatch, members: pc.members,
      subject: pc.subject,
      kind: rsSelectMember, selected: Digest32(compact.id), author: author)
    let cfgFix = Resolution(class: ccConfiguration, members: cc.members,
      subject: cc.subject, kind: rsReplacementValue, blob: value,
      author: author)
    let resolved = compose(inputs(@[compact, roomy], @[patchFix, cfgFix]))
    check resolved.status == csReady
    let heights = resolved.plan.configuration.filterIt(
      it.contribution.configurable == "firefox.tabHeight")
    check heights.len == 1
    check heights[0].member == author
    check heights[0].contribution.value == value
    # On the patch conflict it is refused.
    check refusal(proc () = discard compose(inputs(@[compact, roomy], @[
      Resolution(class: ccPatch, members: pc.members, subject: pc.subject,
        kind: rsReplacementValue, blob: value, author: author)]))) == $rrForbiddenContent

  test "an unresolvable conflict refuses the composition even beside open resolvable ones":
    let listenerA = remember release("mig-listen-a", alice, migrations = @[
        "profile"],
      permissions = @[Permission(kind: pkNetworkListen)])
    let migratorB = remember release("mig-b", bob, migrations = @["profile"])
    let migratorA = remember release("mig-a", alice, migrations = @["profile"])
    # Only the resolvable migration conflict: it needs a resolution.
    let resolvable = compose(inputs(@[migratorA, migratorB]))
    check resolvable.classes == @[ccDataMigration]
    check resolvable.status == csNeedsResolution
    # Add an ungranted permission: nothing can resolve that, so refused.
    let c = compose(inputs(@[listenerA, migratorB]))
    check c.classes == @[ccPermission, ccDataMigration]
    check c.conflicts[0].subject == "network-listen"
    check c.conflicts.allIt(it.resolvedBy == -1)
    check c.status == csRefused
