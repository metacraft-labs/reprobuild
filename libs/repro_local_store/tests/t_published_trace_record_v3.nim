## The published-trace record, version 3 (`rbpm-v3` / `rbps-v3`): what the
## version adds over v2, each against a falsifier named in its case.
##
##   * SYMBOLIC LINKS: a link is an identity of its own, `symlink:<len>:<target>`
##     (length-framed, so a target containing `:` or `=>` cannot forge the
##     rest). A READ through a link also binds what it read (`=>file:<hex>`,
##     `=>exec:<hex>`, `=>directory`, `=>special`), so a changed file behind an
##     unchanged link does not verify; a read of a link that does not resolve
##     says why (`=>unresolved:<reason>`). A PROBE of a link names the link
##     and, since `rbpm-v5`, what it lands on (`=>exec`, `=>file`,
##     `=>directory`, `=>special`, or `=>unresolved:<reason>`), never bytes.
##   * NIX STORE ROOTS: one input per store path, identity `nar:<hex>`, read
##     access only, no executable bit.
##   * THE EXECUTED TOOL: an input of its own role (`tool`), at most one per
##     record, bound into the strong fingerprint with its role, so the same
##     path as an observed read is a different input.
##   * v2 REFUSED: an `rbpm-v2` record or `rbps-v2` path set is refused as a
##     legacy format, naming it; so are v3 and, since `rbpm-v5`, v4.
##
## MOCK POLICY -- none: the real codec over constructed records.

import std/[strutils, unittest]

import cbor

import repro_local_store

proc hex(c: char): string = repeat(c, 64)

proc v3Inputs(): seq[PortableInput] =
  @[
    # Targets rendered as the walks render them (opaque to the codec):
    # `rel:<text>`, `abs:<label>:<rel>`, `abs:<text>`.
    PortableInput(kind: pikRead, path: "project:lib/libz.so",
      digest: symlinkReadIdentity("rel:libz.so.1", "file:" & hex('1')),
      role: irObserved),
    PortableInput(kind: pikRead, path: "project:bin/run",
      digest: symlinkReadIdentity("rel:../tools/run", "exec:" & hex('2')),
      role: irObserved),
    PortableInput(kind: pikRead, path: "project:share",
      digest: symlinkReadIdentity("abs:project:data", ReadOfDirectory),
      role: irObserved),
    PortableInput(kind: pikRead, path: "project:dev/tty",
      digest: symlinkReadIdentity("abs:/dev/pts/0", ReadOfSpecial),
      role: irObserved),
    PortableInput(kind: pikRead, path: "project:dangling",
      digest: symlinkReadIdentity("rel:gone", ReadOfAbsent),
      role: irObserved),
    PortableInput(kind: pikRead, path: "project:looping",
      digest: symlinkReadIdentity("rel:looping", "unresolved:loop"),
      role: irObserved),
    PortableInput(kind: pikRead, path: "project:secret",
      digest: symlinkReadIdentity("abs:/root/x", "unresolved:errno-13"),
      role: irObserved),
    PortableInput(kind: pikRead, path: "project:locked",
      digest: symlinkReadIdentity("rel:locked.bin", ReadOfUnreadable),
      role: irObserved),
    PortableInput(kind: pikProbe, path: "project:lib/libz.so",
      digest: symlinkLandedProbeIdentity("rel:libz.so.1", "file"),
      role: irObserved),
    PortableInput(kind: pikRead, path: "project:odd",
      digest: symlinkReadIdentity("a:b=>file:" & hex('9'), "file:" & hex('3')),
      role: irObserved),
    PortableInput(kind: pikRead,
      path: "nix-store:0123456789abcdfghijklmnpqrsvwxyz-glibc-2.40",
      digest: nixStoreRootIdentity("sha256-AAAA"), role: irObserved),
    PortableInput(kind: pikRead, path: "project:tools/cc",
      digest: "exec:" & hex('4'), role: irTool)]

proc v3Record(inputs = v3Inputs()): PortableMemoRecord =
  newPortableMemoRecord(hex('a'), inputs,
    portableStrongFingerprint(hex('a'), inputs), newSeq[PortableOutput](),
    ffpChecksum, elComplete, MonitoredEvidence)

suite "the published-trace record v3":

  test "every v3 identity shape round-trips, deterministically":
    let record = v3Record()
    let bytes = encodeMemo(record)
    check encodeMemo(record) == bytes
    let back = decodeMemo(bytes)
    check back == record
    check back.tool.len == 1
    check back.tool[0].path == "project:tools/cc"
    check recordConsistencyReason(back) == ""
    check decodeItem(bytes).elems[0].text == "rbpm-v5"
    check decodePathSet(encodePathSet(back.pathSet)) == back.pathSet
    check decodeItem(encodePathSet(back.pathSet)).elems[0].text == "rbps-v5"

  test "a link's target and what a read found are fields of their own":
    let root = decodeItem(encodeMemo(v3Record()))
    var sawLink, sawNar = false
    for item in root.elems[7].elems:     # observed inputs
      # [access, path, entryKind, executable, digest, linkTarget,
      #  resolvedKind, unresolvedReason]
      check item.elems.len == 8
      if item.elems[1].text == "project:bin/run":
        sawLink = true
        check item.elems[2].arg == uint64(ord(iekSymlink))
        check item.elems[3].arg == 1
        check item.elems[4].text == hex('2')
        check item.elems[5].text == "rel:../tools/run"
        check item.elems[6].arg == uint64(ord(iekFile))
        check item.elems[7].text == ""
      if item.elems[1].text == "project:looping":
        check item.elems[6].arg == uint64(ord(iekAbsent))
        check item.elems[7].text == "loop"
      if item.elems[1].text.startsWith("nix-store:"):
        sawNar = true
        check item.elems[2].arg == uint64(ord(iekNixStoreRoot))
        check item.elems[3].arg == 0
    check sawLink and sawNar

  test "a file changed behind an unchanged link is a different identity":
    check symlinkReadIdentity("libz.so.1", "file:" & hex('1')) !=
      symlinkReadIdentity("libz.so.1", "file:" & hex('5'))
    check symlinkReadIdentity("libz.so.1", "file:" & hex('1')) !=
      symlinkReadIdentity("libz.so.2", "file:" & hex('1'))
    # The link is not the file it points to.
    check symlinkReadIdentity("libz.so.1", "file:" & hex('1')) !=
      "file:" & hex('1')
    # The link as a link is its target text.
    check symlinkProbeIdentity("t") == "symlink:1:t"
    # A read always says what it found; why a link did not resolve is bound.
    check symlinkReadIdentity("t", ReadOfAbsent) == "symlink:1:t=>unresolved:absent"
    check symlinkReadIdentity("t", "unresolved:loop") !=
      symlinkReadIdentity("t", ReadOfAbsent)
    var parts: IdentityParts
    check not identityParts(pikRead, "symlink:1:t", parts)
    for bad in ["unresolved:", "unresolved:bogus", "unresolved:errno-",
                "unresolved:errno-013", "unresolved:errno--1", "absent"]:
      check not identityParts(pikRead, "symlink:1:t=>" & bad, parts)
    check identityParts(pikRead, "symlink:1:t=>unresolved:errno-2", parts)
    check parts.unresolvedReason == "errno-2"
    check parts.resolvedKind == iekAbsent
    # A link to an unreadable file is an unhashed input: never published.
    let unhashed = v3Record(@[PortableInput(kind: pikRead,
      path: "project:locked",
      digest: symlinkReadIdentity("rel:locked.bin", ReadOfUnreadable),
      role: irObserved)])
    check "project:locked" in portableRecordRefusal(unhashed)

  test "a target cannot forge the framing or the suffix":
    var parts: IdentityParts
    check identityParts(pikRead,
      symlinkReadIdentity("a:b=>file:" & hex('9'), "file:" & hex('3')), parts)
    check parts.linkTarget == "a:b=>file:" & hex('9')
    check parts.digest == hex('3')
    # A length that does not match the target is refused.
    check not identityParts(pikRead, "symlink:5:abc=>file:" & hex('3'), parts)
    check not identityParts(pikRead, "symlink:x:abc", parts)
    check not identityParts(pikRead, "symlink:-1:abc", parts)
    check not identityParts(pikRead, "symlink:3:abc=>garbage", parts)

  test "a probe of a link states what it lands on, never bytes":
    # Falsifier: without the landing, a helper behind an unchanged link
    # whose executable bit is set probes the same (the M17 §8 corpus's
    # ninth blind case).
    check symlinkLandedProbeIdentity("as.real", "file") !=
      symlinkLandedProbeIdentity("as.real", "exec")
    check symlinkLandedProbeIdentity("t", "exec") == "symlink:1:t=>exec"
    check symlinkLandedProbeIdentity("t", "absent") ==
      "symlink:1:t=>unresolved:absent"
    var parts: IdentityParts
    check identityParts(pikProbe, symlinkLandedProbeIdentity("t", "exec"),
      parts)
    check parts.entryKind == iekSymlink
    check parts.resolvedKind == iekFile
    check parts.executable
    check parts.digest == ""
    check identityParts(pikProbe, "symlink:1:t=>unresolved:loop", parts)
    check parts.resolvedKind == iekAbsent
    check parts.unresolvedReason == "loop"
    for landed in ["directory", "special", "file"]:
      check identityParts(pikProbe, "symlink:1:t=>" & landed, parts)
      var back = ""
      check identityFromParts(pikProbe, parts, back)
      check back == "symlink:1:t=>" & landed
    # The bare link (v4's form), a nested link and an `absent` landing (a
    # dangling link says why) are refused.
    for bad in ["symlink:1:t", "symlink:1:t=>absent",
                "symlink:1:t=>symlink:1:u=>file", "symlink:1:t=>bogus",
                "symlink:1:t=>unresolved:bogus"]:
      check not identityParts(pikProbe, bad, parts)

  test "a probe never carries what it would have read; nar is read-only":
    var parts: IdentityParts
    check not identityParts(pikProbe,
      symlinkReadIdentity("t", "file:" & hex('1')), parts)
    check not identityParts(pikProbe, nixStoreRootIdentity("sha256-AAAA"),
      parts)
    check not identityParts(pikEnumeration, nixStoreRootIdentity("x"), parts)
    var text = ""
    check not identityFromParts(pikRead, IdentityParts(
      entryKind: iekNixStoreRoot, executable: true, digest: hex('1')), text)
    check not identityFromParts(pikProbe, IdentityParts(
      entryKind: iekSymlink, linkTarget: "t", resolvedKind: iekFile,
      digest: hex('1')), text)
    check not identityFromParts(pikProbe, IdentityParts(
      entryKind: iekSymlink, linkTarget: "t", resolvedKind: iekDirectory,
      executable: true), text)
    # An unresolved reason on anything but a link read is refused.
    check not identityFromParts(pikRead, IdentityParts(entryKind: iekFile,
      digest: hex('1'), unresolvedReason: "loop"), text)
    check not identityFromParts(pikRead, IdentityParts(entryKind: iekSymlink,
      linkTarget: "t", resolvedKind: iekFile, digest: hex('1'),
      unresolvedReason: "loop"), text)
    # A resolved kind on anything but a link is refused.
    check not identityFromParts(pikRead, IdentityParts(entryKind: iekFile,
      digest: hex('1'), resolvedKind: iekFile), text)

  test "the nar identity is the published digest of the NAR hash":
    let a = nixStoreRootIdentity("sha256-AAAA")
    check a.startsWith("nar:")
    check a == "nar:" & publishedDigestHex(pdpNixStoreRoot, "sha256-AAAA")
    check a != nixStoreRootIdentity("sha256-AAAB")
    check a != "nar:" & publishedDigestHex(pdpContent, "sha256-AAAA")

  test "the executed tool is bound with its role":
    var inputs = v3Inputs()
    let asTool = portableStrongFingerprint(hex('a'), inputs)
    inputs[^1].role = irObserved
    check portableStrongFingerprint(hex('a'), inputs) != asTool
    # At most one tool.
    var two = v3Inputs()
    two.add(PortableInput(kind: pikRead, path: "project:tools/ld",
      digest: "exec:" & hex('6'), role: irTool))
    expect MemoCodecError:
      discard encodeMemo(v3Record(two))
    # A tool is a read.
    var probeTool = v3Inputs()
    probeTool[^1] = PortableInput(kind: pikProbe, path: "project:tools/cc",
      digest: "file", role: irTool)
    expect MemoCodecError:
      discard encodeMemo(v3Record(probeTool))

  test "v4: an rbpm-v4 record or rbps-v4 path set is refused, naming the format":
    # A v4 record stated a probed link by its target text alone, so it could
    # match a consumer whose helper behind the link is now executable.
    let legacyMemo = encodeDeterministic(cArray([cText("rbpm-v4"),
      cText(hex('a'))]))
    try:
      discard decodeMemo(legacyMemo)
      check false
    except LegacyMemoFormatError as err:
      check "rbpm-v4" in err.msg
      check "lands on" in err.msg
    let legacyPathSet = encodeDeterministic(cArray([cText("rbps-v4"),
      cArray([])]))
    try:
      discard decodePathSet(legacyPathSet)
      check false
    except LegacyMemoFormatError as err:
      check "rbps-v4" in err.msg

  test "v3: an rbpm-v3 record or rbps-v3 path set is refused, naming the format":
    # A v3 record stated every probed file as `file`, the executable ones
    # too, so it could match a consumer whose probed file is not executable.
    let legacyMemo = encodeDeterministic(cArray([cText("rbpm-v3"),
      cText(hex('a'))]))
    try:
      discard decodeMemo(legacyMemo)
      check false
    except LegacyMemoFormatError as err:
      check "rbpm-v3" in err.msg
      check "executable bit" in err.msg
    let legacyPathSet = encodeDeterministic(cArray([cText("rbps-v3"),
      cArray([])]))
    try:
      discard decodePathSet(legacyPathSet)
      check false
    except LegacyMemoFormatError as err:
      check "rbps-v3" in err.msg

  test "v2: an rbpm-v2 record or rbps-v2 path set is refused, naming the format":
    let legacyMemo = encodeDeterministic(cArray([cText("rbpm-v2"),
      cText(hex('a'))]))
    try:
      discard decodeMemo(legacyMemo)
      check false
    except LegacyMemoFormatError as err:
      check "rbpm-v2" in err.msg
    let legacyPathSet = encodeDeterministic(cArray([cText("rbps-v2"),
      cArray([])]))
    try:
      discard decodePathSet(legacyPathSet)
      check false
    except LegacyMemoFormatError as err:
      check "rbps-v2" in err.msg
    # v1 stays refused.
    expect LegacyMemoFormatError:
      discard decodeMemo(encodeDeterministic(cArray([cText("rbpm-v1")])))
