import std/[options, strutils, tables, unittest]

import repro_project_dsl

proc writeU32Le(outp: var seq[byte]; value: uint32) =
  for i in 0 ..< 4:
    outp.add(byte((value shr (8 * i)) and 0xff'u32))

proc writeString(outp: var seq[byte]; value: string) =
  outp.writeU32Le(uint32(value.len))
  for ch in value:
    outp.add(byte(ord(ch)))

proc sampleAction(policy = defaultDependencyPolicy(); depfile = "";
                  actionCachePolicy = defaultActionCachePolicy()):
    BuildActionDef =
  buildAction(
    "compile",
    publicCliCall("pkg", "cc", "build", "pkg.cc.build", [
      inputArg("input", "src/main.c"),
      cliArg("config", "release", alias = "-C",
        placement = capBeforeSubcommand),
      cliArg("debug", true, alias = "-g"),
      inputArgSeq("include", @["include/a.h", "include/b.h"],
        alias = "-include", repeated = true)
    ]),
    deps = ["generate"],
    inputs = ["src/main.c"],
    outputs = ["build/main.o"],
    depfile = depfile,
    cacheable = false,
    commandStatsId = "compile-stats",
    dependencyPolicy = policy,
    actionCachePolicy = actionCachePolicy)

proc singleDifferingByte(a, b: seq[byte]): int =
  ## Offset of the one byte at which ``a`` and ``b`` differ, or -1 when they
  ## differ in length or in more than one byte.
  ##
  ## Corruption cases locate the byte they corrupt this way, by encoding two
  ## actions that differ only in the field under test, rather than by its
  ## distance from the end of the payload. Version bumps append fields, so a
  ## tail offset silently moves onto a different field. The cache-policy case
  ## used ``encoded.len - 1`` long after the policy had stopped being the last
  ## byte; at v30 it was corrupting the high byte of the ``scratchDirs`` count,
  ## and the decoder tried to allocate ~68 GB.
  if a.len != b.len:
    return -1
  result = -1
  for i in 0 ..< a.len:
    if a[i] != b[i]:
      if result != -1:
        return -1
      result = i

proc markerOffset(encoded: seq[byte]; marker: string): int =
  ## Offset of the first length-prefixed occurrence of ``marker``, or -1.
  var probe: seq[byte] = @[]
  probe.writeString(marker)
  for start in 0 .. encoded.len - probe.len:
    if encoded[start ..< start + probe.len] == probe:
      return start
  -1

proc countBefore(encoded: seq[byte]; marker: string): int =
  ## Offset of the u32 count of a list whose FIRST element begins with the
  ## length-prefixed string ``marker``.
  let found = markerOffset(encoded, marker)
  if found < 4: -1 else: found - 4

proc countAfter(encoded: seq[byte]; marker: string): int =
  ## Offset of the u32 count that immediately follows the length-prefixed
  ## string ``marker``, the last element of the list before it.
  let found = markerOffset(encoded, marker)
  if found < 0: -1 else: found + 4 + marker.len

proc decodeFailure(encoded: seq[byte]): string =
  ## The ``BuildActionPayloadError`` message ``encoded`` decodes to, or ""
  ## when it decodes.
  try:
    discard decodeBuildActionPayload(encoded)
  except BuildActionPayloadError as err:
    result = err.msg

proc decodeWithCount(encoded: seq[byte]; offset: int; count: uint32):
    tuple[message: string, peakGrowth: int] =
  ## Overwrite the u32 count at ``offset`` with ``count``, decode, and report
  ## the payload error and how far the allocator's peak footprint grew.
  ## ``getMaxMem`` is a high-water mark since process start, so growth shows
  ## only when the decode exceeds every earlier peak in this binary. The
  ## counts the caller uses would exceed it by megabytes to gigabytes if
  ## anything were sized by them.
  var corrupt = encoded
  for i in 0 ..< 4:
    corrupt[offset + i] = byte((count shr (8 * i)) and 0xff'u32)
  when declared(getMaxMem):
    let before = getMaxMem()
  result.message = decodeFailure(corrupt)
  when declared(getMaxMem):
    result.peakGrowth = getMaxMem() - before

proc markedAction(): BuildActionDef =
  ## An action whose count-prefixed lists are non-empty and start (or, for
  ## ``readOnlyRoots``, end) with a unique marker, so a test can find each
  ## count in the encoded payload without restating the field layout.
  result = buildAction(
    "marked",
    publicCliCall("pkg", "cc", "build", "pkg.cc.build", [
      cliArg("argMarker", "value")]),
    outputs = ["build/marked.o"],
    commandStatsId = "marked")
  result.typedOutputs = @[BuildActionTypedOutput(
    fieldName: "typedMarker", types: @["TestBinary"], path: "build/t")]
  result.env = @[("envMarker", "1")]
  result.cacheEntryIdentity = some(CacheEntryIdentity(
    packageName: "pkg", packageVersion: "1",
    selectedOptions: {"optionMarker": "on"}.newTable))
  result.toolIdentityRefs = @["toolRefMarker"]
  result.readOnlyRoots = @["readOnlyMarker"]
  result.toolIdentityRefKinds = @[tirkBuild]
  result.scratchDirs = @["scratchMarker"]
  result.removeBeforeRun = @["removeMarker"]
  result.optionalOutputs = @["optionalMarker"]
  result.contentKeyedToolCaches = @["cacheMarker"]
  result.envPassthrough = @["passthroughMarker"]

suite "project DSL build action payload":
  setup:
    resetBuildActionRegistry()

  test "current version round-trips CLI arguments, dependency policy, and cache policy":
    let automatic = decodeBuildActionPayload(encodeBuildActionPayload(
      sampleAction(automaticMonitorPolicy())))
    check automatic.id == "compile"
    check automatic.call.arguments.len == 4
    check automatic.call.arguments[0].role == carInput
    check automatic.call.arguments[1].placement == capBeforeSubcommand
    check automatic.call.arguments[2].role == carOrdinary
    check automatic.call.arguments[3].role == carInput
    check automatic.call.arguments[3].format == cafSeparate
    check automatic.call.arguments[3].repeated
    check automatic.dependencyPolicy.kind == bdpAutomaticMonitor
    check automatic.dependencyPolicy.depfiles.len == 0
    # The sample states no policy; since payload v34 that is its own value
    # (`acfpUnstated`), resolved at lowering (Caching-Architecture.md D2).
    check automatic.actionCachePolicy == acfpUnstated

    let makeDepfile = decodeBuildActionPayload(encodeBuildActionPayload(
      sampleAction(makeDepfilePolicy("deps/generated.d"),
        actionCachePolicy = acfpChecksum)))
    check makeDepfile.dependencyPolicy.kind == bdpMakeDepfile
    check makeDepfile.dependencyPolicy.depfiles == @["deps/generated.d"]
    check makeDepfile.cacheable == false
    check makeDepfile.commandStatsId == "compile-stats"
    check makeDepfile.actionCachePolicy == acfpChecksum

  test "version 24 payloads still decode after the removed trusted-inputs fields":
    # v24 appended two fields to the dependency policy (an input seq and a
    # reason string) for the removed ``bdpTrustedDeclaredInputs`` kind. v25
    # replaced them with a single ``suppressMonitorShimSeed`` byte.
    #
    # The encoding is append-only WITH per-version gates, not self-describing:
    # a reader that simply stopped consuming the v24 fields would leave the
    # cursor eight bytes short and misparse EVERY field after the policy —
    # target names, typed outputs, env, the cwd declaration — rather than fail.
    # So this pins that a v24 record on disk is still read correctly.
    #
    # The image comes from the real encoder running at v24. It used to be
    # spliced together instead: find the depfile path in a current-version
    # image, swap v25's ``suppressMonitorShimSeed`` byte for v24's two fields,
    # rewrite the header. That handled the one MID-PAYLOAD difference it knew
    # about and silently kept every LATER one — v26 appends the entropy
    # blessing after the policy — so the splice carried five bytes no v24
    # reader consumes and died on the decoder's trailing-bytes check. Asking
    # the encoder for a v24 image cannot go stale that way: its gates and the
    # decoder's are the same list, in the same file.
    let probe = "deps/v24-probe.d"
    let v24 = encodeBuildActionPayloadAtVersion(
      sampleAction(makeDepfilePolicy(probe)), 24'u16)
    check v24[4] == 24'u8
    check v24[5] == 0'u8
    # The v24 image really carries the two removed trusted-inputs fields: it
    # is longer than a v25 one, which replaced them with a single byte, by
    # exactly (u32 empty seq + u32 empty string) - 1.
    check v24.len - encodeBuildActionPayloadAtVersion(
      sampleAction(makeDepfilePolicy(probe)), 25'u16).len == 4 + 4 - 1

    let decoded = decodeBuildActionPayload(v24)
    check decoded.id == "compile"
    check decoded.dependencyPolicy.kind == bdpMakeDepfile
    check decoded.dependencyPolicy.depfiles == @[probe]
    check not decoded.dependencyPolicy.suppressMonitorShimSeed
    # The fields AFTER the policy are the ones a short read would corrupt.
    check decoded.commandStatsId == "compile-stats"
    check decoded.inputs == @["src/main.c"]
    check decoded.outputs == @["build/main.o"]
    check decoded.call.arguments.len == 4

  test "the removed trusted-declared-inputs policy kind is refused":
    # ``bdpTrustedDeclaredInputs`` used to be ordinal 4, one past
    # ``bdpIomonReport``. A stored graph that still names it must fail closed
    # rather than decode as some surviving kind.
    var encoded = encodeBuildActionPayload(
      sampleAction(makeDepfilePolicy("deps/generated.d")))
    var probeBytes: seq[byte] = @[]
    probeBytes.writeString("deps/generated.d")
    var found = -1
    for start in 0 .. encoded.len - probeBytes.len:
      var matches = true
      for i in 0 ..< probeBytes.len:
        if encoded[start + i] != probeBytes[i]:
          matches = false
          break
      if matches and found == -1:
        found = start
    check found >= 0
    # The kind byte sits immediately before the depfiles count.
    encoded[found - 5] = 4'u8
    expect BuildActionPayloadError:
      discard decodeBuildActionPayload(encoded)

  test "version 3 payloads decode with ordinary CLI argument roles":
    # Like the v24 case above, the legacy image comes from the REAL encoder
    # asked for an older version. This file used to carry its own
    # ``encodeLegacyBuildActionPayload`` — a second, hand-maintained spelling
    # of the v1..v6 wire shape — which is the same hazard as the forgery the
    # v24 case documents, one step removed: a bump that changed an EARLY
    # field would have to be mirrored into it by hand, and a bump that forgot
    # would leave these cases green against a format nothing else writes.
    # The two encoders were byte-identical for v1..v6 when this was removed,
    # so nothing about what these cases assert changed.
    let decoded = decodeBuildActionPayload(encodeBuildActionPayloadAtVersion(
      sampleAction(makeDepfilePolicy("deps/generated.d")), 3'u16))
    check decoded.id == "compile"
    check decoded.call.arguments.len == 4
    check decoded.call.arguments[0].role == carOrdinary
    check decoded.dependencyPolicy.kind == bdpMakeDepfile
    check decoded.dependencyPolicy.depfiles == @["deps/generated.d"]
    check decoded.actionCachePolicy == acfpTimestamp

  test "version 2 payloads decode with default dependency policy":
    let decoded = decodeBuildActionPayload(encodeBuildActionPayloadAtVersion(
      sampleAction(automaticMonitorPolicy()), 2'u16))
    check decoded.id == "compile"
    check decoded.depfile == ""
    check decoded.call.arguments[0].role == carOrdinary
    check decoded.dependencyPolicy.kind == bdpDefault
    check decoded.dependencyPolicy.depfiles.len == 0
    check decoded.actionCachePolicy == acfpTimestamp

  test "a NEWER version is refused as too new, naming both versions":
    # A cache shared with a newer reprobuild maps exactly this refusal to a
    # miss (``providerSnapshotUsable``), so it must be told apart from
    # corruption by TYPE, and must carry the versions for the diagnostic.
    # The version word is a u16 LE directly after the 4-byte magic.
    var encoded = encodeBuildActionPayload(sampleAction())
    let newer = BuildActionPayloadVersion + 1'u16
    encoded[4] = byte(newer and 0xff'u16)
    encoded[5] = byte(newer shr 8)
    check buildActionPayloadVersion(encoded) == newer
    try:
      discard decodeBuildActionPayload(encoded)
      checkpoint("a newer payload decoded")
      fail()
    except BuildActionPayloadTooNewError as err:
      check err.foundVersion == newer
      check err.supportedVersion == BuildActionPayloadVersion
      check ("version " & $newer) in err.msg

  test "version 0 and a bad magic are corruption, not a newer version":
    # The narrow half: neither is a payload of another reprobuild, so neither
    # may be mistaken for one and silently treated as a cache miss.
    var zero = encodeBuildActionPayload(sampleAction())
    # version-literal-ok: zero is the structural floor below version 1,
    # never a real version, so it does not move with the current one.
    zero[4] = 0'u8
    # version-literal-ok: high byte of the same structural-floor zero.
    zero[5] = 0'u8
    var badMagic = encodeBuildActionPayload(sampleAction())
    badMagic[0] = byte(ord('X'))
    for corrupt in [zero, badMagic]:
      try:
        discard decodeBuildActionPayload(corrupt)
        fail()
      except BuildActionPayloadTooNewError:
        checkpoint("corruption raised the too-new subtype")
        fail()
      except BuildActionPayloadError:
        discard
    expect BuildActionPayloadError:
      discard buildActionPayloadVersion(badMagic)

  test "invalid dependency policy kind fails closed":
    # The kind byte is located by encoding two policies that differ ONLY in
    # their kind, never by a distance from the payload's tail: see the note on
    # ``singleDifferingByte``.
    var encoded = encodeBuildActionPayload(sampleAction(
      automaticMonitorPolicy()))
    let kindOffset = singleDifferingByte(encoded,
      encodeBuildActionPayload(sampleAction(defaultDependencyPolicy())))
    check kindOffset >= 0
    encoded[kindOffset] = 255'u8

    check decodeFailure(encoded) ==
      "invalid dependency policy kind in build action payload"

  test "invalid action cache policy fails closed":
    var encoded = encodeBuildActionPayload(sampleAction(
      actionCachePolicy = acfpTimestamp))
    let policyOffset = singleDifferingByte(encoded, encodeBuildActionPayload(
      sampleAction(actionCachePolicy = acfpChecksum)))
    check policyOffset >= 0
    encoded[policyOffset] = 255'u8

    # The message is part of the assertion. Without it this case only proves
    # that SOME payload error was raised, which is how it went on passing
    # long after the byte it corrupted had stopped being the cache policy.
    check decodeFailure(encoded) ==
      "invalid action cache policy in build action payload"

  test "a v33 policy byte decodes as the policy it named, a v34 one as itself":
    # v34 inserted `acfpUnstated` as ordinal 0, so every stated policy moved
    # up by one. A v9..v33 payload wrote the old ordinals (0 timestamp,
    # 1 checksum, 2 hybrid -- the bytes the v33 encoder wrote, pinned here as
    # raw values so a writer and reader that drifted together cannot pass),
    # and a cached one must decode as the policy it named: a v33 `checksum`
    # read as the new ordinal 1 would silently become `timestamp`.
    proc policyByte(version: uint16;
                    policy: ActionCacheFingerprintPolicy): byte =
      let a = encodeBuildActionPayloadAtVersion(
        sampleAction(actionCachePolicy = acfpChecksum), version)
      let b = encodeBuildActionPayloadAtVersion(
        sampleAction(actionCachePolicy = acfpHybrid), version)
      let offset = singleDifferingByte(a, b)
      doAssert offset >= 0
      encodeBuildActionPayloadAtVersion(
        sampleAction(actionCachePolicy = policy), version)[offset]
    check policyByte(33'u16, acfpTimestamp) == 0'u8
    check policyByte(33'u16, acfpChecksum) == 1'u8
    check policyByte(33'u16, acfpHybrid) == 2'u8
    # An unstated policy has no v33 spelling: it was the resolved default.
    check policyByte(33'u16, acfpUnstated) == 0'u8
    for (stated, expected) in [(acfpUnstated, acfpTimestamp),
                               (acfpTimestamp, acfpTimestamp),
                               (acfpChecksum, acfpChecksum),
                               (acfpHybrid, acfpHybrid)]:
      check decodeBuildActionPayload(encodeBuildActionPayloadAtVersion(
        sampleAction(actionCachePolicy = stated), 33'u16)).actionCachePolicy ==
        expected
    # v34 keeps every value, `acfpUnstated` included, as its own ordinal.
    check policyByte(34'u16, acfpUnstated) == 0'u8
    check policyByte(34'u16, acfpTimestamp) == 1'u8
    check policyByte(34'u16, acfpChecksum) == 2'u8
    check policyByte(34'u16, acfpHybrid) == 3'u8
    for policy in ActionCacheFingerprintPolicy:
      check decodeBuildActionPayload(encodeBuildActionPayloadAtVersion(
        sampleAction(actionCachePolicy = policy), 34'u16)).actionCachePolicy ==
        policy
    # A byte past the v33 range is refused there, not read as a v34 value.
    var v33 = encodeBuildActionPayloadAtVersion(
      sampleAction(actionCachePolicy = acfpTimestamp), 33'u16)
    let at33 = singleDifferingByte(v33, encodeBuildActionPayloadAtVersion(
      sampleAction(actionCachePolicy = acfpChecksum), 33'u16))
    check at33 >= 0
    v33[at33] = 3'u8
    check decodeFailure(v33) ==
      "invalid action cache policy in build action payload"

  test "a corrupted element count fails closed without allocating for it":
    # Every list in the payload is a u32 element count followed by the
    # elements. A count corrupted on disk must be refused because the bytes
    # left in the payload cannot hold that many elements. Sizing a seq by it
    # first asks for up to ``high(uint32)`` elements (~68 GB for a string
    # list) and the OOM killer, not a payload error, ends the run. That is
    # how the full suite used to die in this file.
    #
    # Each site is corrupted twice. The ``high(uint32)`` count is the one that
    # kills an unguarded decoder outright under a memory cap. The moderate one
    # fits in memory, so an unguarded decoder survives it, allocates tens to
    # hundreds of megabytes, and only then fails on a truncated element: the
    # message and peak-memory checks catch that without needing a cap.
    let encoded = encodeBuildActionPayload(markedAction())
    let sites = @[
      ("CLI arguments", countBefore(encoded, "argMarker")),
      ("typed outputs", countBefore(encoded, "typedMarker")),
      ("env", countBefore(encoded, "envMarker")),
      ("selected options", countBefore(encoded, "optionMarker")),
      ("tool identity refs", countBefore(encoded, "toolRefMarker")),
      ("tool identity ref kinds", countAfter(encoded, "readOnlyMarker")),
      ("scratch dirs", countBefore(encoded, "scratchMarker")),
      ("remove-before-run outputs", countBefore(encoded, "removeMarker")),
      ("optional outputs", countBefore(encoded, "optionalMarker")),
      ("content-keyed tool caches", countBefore(encoded, "cacheMarker")),
      ("env passthrough", countBefore(encoded, "passthroughMarker"))]
    for (site, offset) in sites:
      checkpoint site
      check offset >= 0
    # Moderate counts at every site first, so an unguarded decoder reports
    # each unguarded site before the first ``high(uint32)`` count ends it.
    for count in [0x0080_0000'u32, high(uint32)]:
      for (site, offset) in sites:
        checkpoint site & " count " & $count
        let (message, peakGrowth) = decodeWithCount(encoded, offset, count)
        check message.endsWith("count exceeds remaining payload bytes")
        when declared(getMaxMem):
          # Nothing in this payload needs a megabyte; the moderate count alone
          # names 8 Mi elements.
          check peakGrowth < 1024 * 1024

  test "valid payloads with populated lists decode at every version":
    # The count bound refuses a count whose elements cannot fit in the bytes
    # left, assuming each element is at least its minimum size. A minimum set
    # too high would refuse a valid payload, and only a populated list can
    # show it: an empty one passes any bound. So every version is decoded
    # here with every count-prefixed list non-empty.
    #
    # The lists at the tail of the payload hold empty strings, each exactly
    # the four-byte minimum of a string, and one of them ends the payload. The
    # bound is then met with equality, so an off-by-one in the comparison
    # would refuse this payload. The last checks of the test confirm that a
    # list of three empty strings really does end the version-32 payload, and
    # where it sits in the current one: a version that appends a field after
    # it fails there, rather than quietly testing nothing at the boundary.
    var action = markedAction()
    action.scratchDirs = @["", "", ""]
    action.removeBeforeRun = @["", "", ""]
    action.optionalOutputs = @["", "", ""]
    action.contentKeyedToolCaches = @["", "", ""]
    action.envPassthrough = @["", "", ""]
    for version in 1'u16 .. BuildActionPayloadVersion:
      checkpoint "version " & $version
      let decoded = decodeBuildActionPayload(
        encodeBuildActionPayloadAtVersion(action, version))
      check decoded.id == action.id
      check decoded.call.arguments.len == 1
      if version >= 12'u16:
        check decoded.typedOutputs.len == 1
      if version >= 14'u16:
        check decoded.env == action.env
      if version >= 23'u16:
        check decoded.toolIdentityRefKinds == action.toolIdentityRefKinds
      if version >= 32'u16:
        check decoded.optionalOutputs == action.optionalOutputs
      else:
        check decoded.optionalOutputs.len == 0
      if version >= 35'u16:
        check decoded.contentKeyedToolCaches == action.contentKeyedToolCaches
      else:
        check decoded.contentKeyedToolCaches.len == 0
      if version >= 36'u16:
        check decoded.envPassthrough == action.envPassthrough
      else:
        check decoded.envPassthrough.len == 0
      # v37: the canonical work key; empty here so the tail stays at its
      # minimum (below), and empty is also what an older payload decodes to.
      check decoded.canonicalWorkKey == ""
      # v38's relocatable byte: the marked action is not relocatable, so
      # every version decodes it as false.
      check not decoded.relocatable
    let currentImage = encodeBuildActionPayload(action)
    let current = decodeBuildActionPayload(currentImage)
    check current.scratchDirs == action.scratchDirs
    check current.removeBeforeRun == action.removeBeforeRun
    check current.optionalOutputs == action.optionalOutputs
    check current.contentKeyedToolCaches == action.contentKeyedToolCaches
    check current.envPassthrough == action.envPassthrough
    check current.toolIdentityRefs == action.toolIdentityRefs
    check current.readOnlyRoots == action.readOnlyRoots
    check current.cacheEntryIdentity.isSome
    check current.cacheEntryIdentity.get().selectedOptions["optionMarker"] ==
      "on"
    # Version 32 is the last whose payload ends with that list: a u32 count of
    # 3 and three zero-length strings, as its last 16 bytes. Decoding it above
    # therefore met the bound with equality, and this confirms that it did.
    let image32 = encodeBuildActionPayloadAtVersion(action, 32'u16)
    check image32[^16 .. ^1] == @[3'u8, 0, 0, 0, 0, 0, 0, 0,
      0, 0, 0, 0, 0, 0, 0, 0]
    # Version 34 ends with the width fields (v33): two u32 (the range) and an
    # empty string (the flag), 12 zero bytes for an unsized action, after the
    # same list.
    let image34 = encodeBuildActionPayloadAtVersion(action, 34'u16)
    check image34[^12 .. ^1] == @[0'u8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
    check image34[^28 .. ^13] == @[3'u8, 0, 0, 0, 0, 0, 0, 0,
      0, 0, 0, 0, 0, 0, 0, 0]
    # Version 35 ends with the content-keyed tool caches, again a list of
    # three empty strings, after the width fields.
    let image35 = encodeBuildActionPayloadAtVersion(action, 35'u16)
    check image35[^16 .. ^1] == @[3'u8, 0, 0, 0, 0, 0, 0, 0,
      0, 0, 0, 0, 0, 0, 0, 0]
    check image35[^28 .. ^17] == @[0'u8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
    # Version 36 ends with the passthrough names, a third list of three
    # empty strings right after that one.
    let image36 = encodeBuildActionPayloadAtVersion(action, 36'u16)
    check image36[^16 .. ^1] == @[3'u8, 0, 0, 0, 0, 0, 0, 0,
      0, 0, 0, 0, 0, 0, 0, 0]
    check image36[^32 .. ^17] == @[3'u8, 0, 0, 0, 0, 0, 0, 0,
      0, 0, 0, 0, 0, 0, 0, 0]
    # Version 37 ends with the canonical work key: an empty string, exactly
    # its four-byte minimum, right after that list.
    let image37 = encodeBuildActionPayloadAtVersion(action, 37'u16)
    check image37[^4 .. ^1] == @[0'u8, 0, 0, 0]
    check image37[^20 .. ^5] == @[3'u8, 0, 0, 0, 0, 0, 0, 0,
      0, 0, 0, 0, 0, 0, 0, 0]
    # The current payload (v43) ends, after the passthrough list (v36):
    # the canonical work key (v37, an empty string: 4 bytes), the
    # relocatable byte (v38), the empty package tool references and their
    # empty kinds list (v39, a u32 count of zero each), the
    # isolate-host-environment byte (v40), the empty scratch-environment
    # list (v41, a u32 count of zero), the state-dependent-peak byte (v42)
    # and the empty network escape hatch (v43, an empty string: 4 bytes),
    # each 0 for this action. The version is pinned beside it: a version
    # that appends another field fails here rather than quietly testing
    # nothing at the boundary.
    check BuildActionPayloadVersion == 43'u16
    check currentImage[^4 .. ^1] == @[0'u8, 0, 0, 0]
    check currentImage[^5] == 0'u8
    check currentImage[^9 .. ^6] == @[0'u8, 0, 0, 0]
    check currentImage[^10] == 0'u8
    check currentImage[^18 .. ^11] == @[0'u8, 0, 0, 0, 0, 0, 0, 0]
    check currentImage[^19] == 0'u8
    check currentImage[^23 .. ^20] == @[0'u8, 0, 0, 0]
    check currentImage[^39 .. ^24] == @[3'u8, 0, 0, 0, 0, 0, 0, 0,
      0, 0, 0, 0, 0, 0, 0, 0]
    var relocated = action
    relocated.relocatable = true
    let relocatedImage = encodeBuildActionPayload(relocated)
    check relocatedImage[^19] == 1'u8
    check decodeBuildActionPayload(relocatedImage).relocatable
    var corrupt = relocatedImage
    corrupt[^19] = 2'u8
    expect BuildActionPayloadError:
      discard decodeBuildActionPayload(corrupt)
    # v43: a declared network escape hatch round-trips, and a v42 image of
    # the same action decodes with none.
    var hatched = action
    hatched.networkEscapeHatch = "fetches the fixture schema"
    check decodeBuildActionPayload(encodeBuildActionPayload(hatched)).
      networkEscapeHatch == "fetches the fixture schema"
    check decodeBuildActionPayload(encodeBuildActionPayloadAtVersion(
      hatched, 42'u16)).networkEscapeHatch == ""

  test "version 4 payloads decode with default CLI argument formatting":
    let decoded = decodeBuildActionPayload(encodeBuildActionPayloadAtVersion(
      sampleAction(makeDepfilePolicy("deps/generated.d")), 4'u16))
    check decoded.id == "compile"
    check decoded.call.arguments.len == 4
    check decoded.call.arguments[0].role == carInput
    check decoded.call.arguments[0].format == cafSeparate
    check not decoded.call.arguments[0].repeated
    check decoded.call.arguments[1].placement == capAfterSubcommand
    check decoded.dependencyPolicy.kind == bdpMakeDepfile
    check decoded.dependencyPolicy.depfiles == @["deps/generated.d"]

  test "version 5 payloads decode with after-subcommand CLI argument placement":
    let decoded = decodeBuildActionPayload(encodeBuildActionPayloadAtVersion(
      sampleAction(makeDepfilePolicy("deps/generated.d")), 5'u16))
    check decoded.id == "compile"
    check decoded.call.arguments.len == 4
    check decoded.call.arguments[1].format == cafSeparate
    check decoded.call.arguments[1].placement == capAfterSubcommand
    check decoded.dependencyPolicy.kind == bdpMakeDepfile
