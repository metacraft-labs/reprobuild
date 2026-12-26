## A genuine version-5 security-processor report is read, verified and
## carried to the verdict; its near neighbours are refused by name.
##
## ## The specimen
##
## One report an AMD EPYC Milan part produced for a rented confidential
## machine, with the endorsement certificate its host supplied beside it.
## `snp_vectors` says where both came from and what is in them. Its
## structure version is 5, and it carries the two fields that version
## defines, the launch and current mitigation vectors at `0x1F8` and
## `0x200`, both non-zero. The layout asserted here is Table 23 of
## revision 1.58 of AMD publication 56860:
## https://www.amd.com/content/dam/amd/en/documents/developer/56860.pdf
##
## ## What each block of cases can and cannot say
##
##   * A mutated report no longer verifies, whatever the mutation. So a
##     case about a LAYOUT rule asserts which rule refused and at which
##     byte, and a case about the SIGNATURE requires the mutated report to
##     parse first. Neither can pass on the other's refusal.
##   * The part's two vectors hold the SAME value, so the genuine bytes
##     cannot tell one field from the other. A separate case writes
##     sixteen different bytes and reads both back.
##   * A report restated under another version number is a layout
##     specimen. No case claims a signature for one.
##
## ## The one row that cannot pass
##
## The report's 64 bound bytes answer a challenge that is gone, so the
## report-data row fails here as it does for every recorded report. The
## verdict case asserts that it is the ONLY row that fails.
##
## ## Mocking
##
## None. Real report, real certificates, the vendor's real revocation
## list, the real agent driver reading files, the real verifier.

import std/[options, os, strutils, unittest]

import repro_attest
import repro_attest_verify
import repro_test_support/process_fixtures

include ./snp_vectors
include ./attestation_verifier_harness

const
  Now = 1_793_577_600'i64
    ## 2026-11-02T00:00:00Z. Fixed, and derived by the clock rule
    ## `snp_vectors` states: the first UTC midnight at which every
    ## artifact this gate judges is in force. The latest to come into
    ## force is the version-5 part's endorsement certificate, at
    ## 2026-11-01T20:55:01Z. `t_attestation_fixture_lifecycle` recomputes
    ## it and requires equality.

  GenuineVector = 0x0FEB'u64
    ## What BOTH mitigation vectors of the genuine report hold.

  ReportCertGuids = [SnpVcekGuid, SnpAskGuid, SnpArkGuid]

# ---------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------

proc bytesOfHex(h: string): seq[byte] =
  doAssert h.len mod 2 == 0
  result = newSeq[byte](h.len div 2)
  for i in 0 ..< result.len:
    result[i] = byte(parseHexInt(h[2 * i .. 2 * i + 1]))

proc toText(b: openArray[byte]): string =
  result = newString(b.len)
  for i in 0 ..< b.len: result[i] = char(b[i])

proc toBytes(s: string): seq[byte] =
  result = newSeq[byte](s.len)
  for i in 0 ..< s.len: result[i] = byte(s[i])

proc hexOfBytes(b: openArray[byte]): string =
  for x in b: result.add toHex(int(x), 2).toLowerAscii

proc pemCertificates(text: string): seq[seq[byte]] =
  ## Every certificate of an armoured document, in order.
  const
    Begin = "-----BEGIN CERTIFICATE-----"
    End = "-----END CERTIFICATE-----"
    Alphabet =
      "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
  var pos = 0
  while true:
    let b = text.find(Begin, pos)
    if b < 0: break
    let e = text.find(End, b)
    doAssert e > b
    var der: seq[byte] = @[]
    var acc, bits = 0
    for c in text[b + Begin.len ..< e]:
      let idx = Alphabet.find(c)
      if idx < 0: continue
      acc = ((acc shl 6) or idx) and 0xffffff
      bits += 6
      if bits >= 8:
        bits -= 8
        der.add byte((acc shr bits) and 0xff)
    result.add der
    pos = e + End.len

proc le32Text(v: int): string =
  for shift in [0, 8, 16, 24]: result.add char((v shr shift) and 0xff)

# Decoded where they are used and never at start-up: this module can share
# a binary with other gates, whose cases would each pay for it.
template genuine: seq[byte] = bytesOfHex(GcpMilanV5ReportHex)
template vcek: seq[byte] = bytesOfHex(GcpMilanV5VcekDerHex)
template otherVcek: seq[byte] = bytesOfHex(VirteeMilanVcekDerHex)
template otherReport: seq[byte] = bytesOfHex(VirteeMilanReportHex)
template vendorChain: seq[seq[byte]] = pemCertificates(KdsMilanChainPem)
template milanCrl: seq[byte] = bytesOfHex(KdsMilanCrlDerHex)

proc pointOf(der: seq[byte]): seq[byte] = parseAmdCertificate(der).ecPoint

proc withByte(doc: seq[byte]; at: int; value: byte): seq[byte] =
  result = doc
  result[at] = value

proc flipped(doc: seq[byte]; at, bit: int): seq[byte] =
  result = doc
  result[at] = result[at] xor byte(1 shl bit)

proc restatedAs(doc: seq[byte]; version: uint32): seq[byte] =
  ## The same document stating another structure version, all four bytes
  ## of it.
  result = doc
  for i in 0 .. 3:
    result[OffVersion + i] = byte((version shr (8 * i)) and 0xff'u32)

proc withoutVectors(doc: seq[byte]): seq[byte] =
  result = doc
  for i in OffLaunchMitigationVector ..< OffReserved208: result[i] = 0'u8

proc refusalOf(doc: seq[byte]; kind: SnpReportErrorKind): string =
  ## The message of the refusal of `doc`, which must be of `kind` and
  ## carry no other rule's wording. Empty when nothing was refused, so a
  ## caller's `in` check fails too.
  try:
    discard parseSnpReport(doc)
  except SnpReportError as err:
    check err.kind == kind
    check SnpReportMessage[kind] in err.msg
    for other in SnpReportErrorKind:
      if other != kind: check SnpReportMessage[other] notin err.msg
    return err.msg
  checkpoint "nothing was refused"
  fail()

# ---------------------------------------------------------------------

suite "the genuine version-5 report":

  test "every field reads as the part stated it":
    # The expected values were read out of the same bytes by a separate
    # script, not by the parser under test.
    let r = parseSnpReport(genuine)
    check r.version == 5'u32
    check r.launchMitigationVector == some(GenuineVector)
    check r.currentMitigationVector == some(GenuineVector)
    check r.guestSvn == 0'u32
    check r.policy == 0x30000'u64
    check r.vmpl == 0'u32
    check r.signatureAlgo == SnpSignatureAlgoEcdsaP384Sha384
    check r.platformInfo == 0x25'u64
    check r.signingKey == skkVcek
    check not r.authorKeyEnabled
    check not r.maskChipKey
    check hexOfBytes(r.familyId) == repeat('0', 32)
    check hexOfBytes(r.imageId) == repeat('0', 32)
    check hexOfBytes(r.hostData) == repeat('0', 64)
    check hexOfBytes(r.idKeyDigest) == repeat('0', 96)
    check hexOfBytes(r.authorKeyDigest) == repeat('0', 96)
    check hexOfBytes(r.reportData) ==
      "edaf6e34fb0684591445d5ec737763d3d6cfa037b0ccf572bc3f5cfd271bb549" &
      "f3ac9f04c97305b56f21429544c3be88a76590cdeec1cfe8efb9cf7a8b401ead"
    check hexOfBytes(r.measurement) ==
      "2279d213af547f03377a189d6e0c949eef1c2d1796eb276f2f75d3cbd97979a9" &
      "7d3884e01d9596b1c9303528c0de9f3b"
    check hexOfBytes(r.reportId) ==
      "8a0ffb713995cd4ae620a1d8cd317f7c310833955084ce38fd06edcbfc20e600"
    check hexOfBytes(r.reportIdMa) == repeat('f', 64)
    check hexOfBytes(r.chipId) ==
      "e9a7ef07ea03bd097408f6013609643dc0c9adc3ef5ef60a12dffb6ac6d79491" &
      "6abd40bcb7ac69010b12abbfbd35906f09911fa5ca50a00fc175a781ab11dc1f"
    for tcb in [r.currentTcb, r.reportedTcb, r.committedTcb, r.launchTcb]:
      check tcb.bootloader == 4
      check tcb.tee == 0
      check tcb.snp == 31
      check tcb.microcode == 225
    check r.currentFirmware == (major: 1, minor: 58, build: 3)
    check r.committedFirmware == (major: 1, minor: 58, build: 3)
    check r.signedBytes == genuine[0 ..< SnpSignedPrefixLen]

  test "it verifies under its own endorsement key and under no other":
    let r = parseSnpReport(genuine)
    check verifyReportSignature(r, pointOf(vcek))
    check not verifyReportSignature(r, pointOf(otherVcek))
    check not verifyReportSignature(parseSnpReport(otherReport),
                                    pointOf(vcek))

  test "that key is one the vendor's Milan root endorses for this part":
    let v = evaluateAmdChain(vcek, vendorChain[0], vendorChain[1],
                             @[milanCrl], Now)
    checkpoint v.detail
    check v.isAccepted
    check v.rootMatched
    check v.rootLine == aplMilan
    check v.revocationConsulted
    check v.productName == "Milan-B0"
    let r = parseSnpReport(genuine)
    check v.hwId == r.chipId
    check v.endorsedTcb == (bootloader: 4, tee: 0, snp: 31, microcode: 225)
    check bindReportToEndorsement(r, v).isBound

suite "the two mitigation vectors":

  test "each is read from its own eight bytes, least significant first":
    var doc = genuine
    for i in 0 ..< 8:
      doc[OffLaunchMitigationVector + i] = byte(0x01 + i)
      doc[OffCurrentMitigationVector + i] = byte(0x11 + i)
    let r = parseSnpReport(doc)
    check r.launchMitigationVector == some(0x0807060504030201'u64)
    check r.currentMitigationVector == some(0x1817161514131211'u64)
    check OffLaunchMitigationVector == 0x1F8
    check OffCurrentMitigationVector == 0x200

  test "one flipped bit in either breaks the signature and nothing else":
    # Every byte of both. The report must still PARSE, and exactly one of
    # the two fields must have moved: otherwise the refusal would not be
    # about the vector.
    let point = pointOf(vcek)
    let good = parseSnpReport(genuine)
    check verifyReportSignature(good, point)
    var tried = 0
    for i in 0 ..< 8:
      let launch = parseSnpReport(
        flipped(genuine, OffLaunchMitigationVector + i, i))
      check launch.launchMitigationVector ==
        some(GenuineVector xor (1'u64 shl (8 * i + i)))
      check launch.currentMitigationVector == good.currentMitigationVector
      check not verifyReportSignature(launch, point)

      let current = parseSnpReport(
        flipped(genuine, OffCurrentMitigationVector + i, i))
      check current.currentMitigationVector ==
        some(GenuineVector xor (1'u64 shl (8 * i + i)))
      check current.launchMitigationVector == good.launchMitigationVector
      check not verifyReportSignature(current, point)
      tried += 2
    check tried == 16

  test "a revision without the fields says so, and a zero vector is a value":
    # `none` and `some(0)` are different statements about a machine.
    for version in [2'u32, 3'u32]:
      let r = parseSnpReport(restatedAs(otherReport, version))
      check r.version == version
      check r.launchMitigationVector.isNone
      check r.currentMitigationVector.isNone
    let zeroed = parseSnpReport(withoutVectors(genuine))
    check zeroed.launchMitigationVector == some(0'u64)
    check zeroed.currentMitigationVector == some(0'u64)

suite "what version 5 still reserves":

  test "every byte from 0x208 up to the signature, and not the one before":
    check OffReserved208 == 0x208
    check SnpSignatureOffset == 0x2A0
    var refused = 0
    for at in 0x208 ..< 0x2A0:
      check genuine[at] == 0'u8
      let msg = refusalOf(withByte(genuine, at, 0x01'u8),
                          sreReservedFieldNotZero)
      check ("byte 0x" & toHex(at, 3) & " of the span 0x208-0x2A0") in msg
      inc refused
    check refused == 152
    # The first and the last by name, so the loop above cannot be about
    # some other span.
    check "byte 0x208 of the span 0x208-0x2A0 is 0x80" in
      refusalOf(withByte(genuine, 0x208, 0x80'u8), sreReservedFieldNotZero)
    check "byte 0x29F of the span 0x208-0x2A0 is 0x80" in
      refusalOf(withByte(genuine, 0x29F, 0x80'u8), sreReservedFieldNotZero)
    # And 0x207 belongs to the current vector: read, not refused.
    check parseSnpReport(withByte(genuine, 0x207, 0x01'u8))
      .currentMitigationVector == some(GenuineVector or (1'u64 shl 56))

  test "the CPUID span frees three bytes, as version 3 does":
    # Family, model and stepping are non-zero in the genuine report, so
    # reading it at all exercises the exemption; the fourth byte pins it.
    check genuine[0x188 .. 0x18A] == @[0x19'u8, 0x01, 0x01]
    for at in [0x18B, 0x19F]:
      check ("byte 0x" & toHex(at, 3) & " of the span 0x18B-0x1A0") in
        refusalOf(withByte(genuine, at, 0x5A'u8), sreReservedFieldNotZero)

  test "the key-information padding is reserved too":
    for at in [0x04C, 0x04F]:
      check ("byte 0x" & toHex(at, 3) & " of the span 0x04C-0x050") in
        refusalOf(withByte(genuine, at, 0x5A'u8), sreReservedFieldNotZero)

  test "the key-information word reserves its bits above the signing key":
    # Bits 31:5 of the word at 0x048, one at a time, under the reserved-
    # field rule; then the five reserved SIGNING_KEY codes, under their
    # own rule. The genuine report's own code reads (see above).
    var bits = 0
    for bit in 5 .. 31:
      let msg = refusalOf(flipped(genuine, OffKeyInfo + bit div 8, bit mod 8),
                          sreReservedFieldNotZero)
      check ("the word at 0x048 carries 0x" & toHex(1 shl bit, 8) &
        " in its bits 31:5") in msg
      inc bits
    check bits == 27
    var codes = 0
    for code in 2 .. 6:
      let doc = withByte(genuine, OffKeyInfo,
        (genuine[OffKeyInfo] and 0xe3'u8) or byte(code shl 2))
      check ("SIGNING_KEY " & $code & ";") in
        refusalOf(doc, sreReservedSigningKey)
      inc codes
    check codes == 5

  test "the byte after each firmware version is reserved":
    # CURRENT_BUILD, _MINOR, _MAJOR at 0x1E8..0x1EA and the committed
    # three at 0x1EC..0x1EE are each followed by one reserved byte.
    for (at, span) in [(0x1EB, "0x1EB-0x1EC"), (0x1EF, "0x1EF-0x1F0")]:
      check genuine[at] == 0'u8
      check ("byte 0x" & toHex(at, 3) & " of the span " & span & " is 0x5A") in
        refusalOf(withByte(genuine, at, 0x5A'u8), sreReservedFieldNotZero)
    # The firmware bytes beside them are read, not refused.
    for at in [0x1EA, 0x1EC]:
      discard parseSnpReport(withByte(genuine, at, 0x5A'u8))
    check parseSnpReport(withByte(genuine, 0x1EA, 0x5A'u8))
      .currentFirmware.major == 0x5A
    check parseSnpReport(withByte(genuine, 0x1EC, 0x5A'u8))
      .committedFirmware.build == 0x5A

suite "the version number decides, and only three are read":

  test "restated as version 3, the same bytes are refused at the vectors":
    # Version 3 reserves the whole span, so the first non-zero byte of
    # each vector is what it objects to.
    let v3 = restatedAs(genuine, 3)
    check "byte 0x1F8 of the span 0x1F8-0x2A0 is 0xEB" in
      refusalOf(v3, sreReservedFieldNotZero)
    var currentOnly = v3
    for i in 0 ..< 8: currentOnly[OffLaunchMitigationVector + i] = 0'u8
    check "byte 0x200 of the span 0x1F8-0x2A0 is 0xEB" in
      refusalOf(currentOnly, sreReservedFieldNotZero)
    # The vectors are the only thing it objects to: without them the
    # document reads.
    check parseSnpReport(withoutVectors(v3)).version == 3'u32

  test "restated as version 2, it is refused at the CPUID bytes":
    check "byte 0x188 of the span 0x188-0x1A0 is 0x19" in
      refusalOf(restatedAs(genuine, 2), sreReservedFieldNotZero)

  test "every other version is refused, and the refusal names it":
    # 4 and 6 are the neighbours a range rule would admit; 7 and
    # 0x10000000 are what the specification's current revision emits;
    # 0x105 and 0x5000000 catch a reader of one byte, or of the wrong end.
    check SnpSupportedVersions == [2'u32, 3'u32, 5'u32]
    var refused = 0
    for version in [0'u32, 1, 4, 6, 7, 0x105, 0x0500_0000, 0x1000_0000,
                    0xFFFF_FFFF'u32]:
      # The vectors are blanked as well as present, so that a layout rule
      # cannot be what refuses.
      for doc in [genuine, withoutVectors(genuine)]:
        let msg = refusalOf(restatedAs(doc, version), sreUnsupportedVersion)
        check msg.endsWith("version " & $version)
        inc refused
    check refused == 18

# ---------------------------------------------------------------------
# From the guest's own agent to the verdict
# ---------------------------------------------------------------------

proc certificateTable(): string =
  ## The host's certificate table in the vendor's published framing,
  ## holding the three certificates the report's host supplied.
  let payloads = [vcek, vendorChain[0], vendorChain[1]]
  var at = (payloads.len + 1) * SnpCertTableEntryLen
  var body = ""
  for i, payload in payloads:
    result.add guidBytes(ReportCertGuids[i])
    result.add le32Text(at)
    result.add le32Text(payload.len)
    body.add toText(payload)
    at += payload.len
  result.add repeat('\x00', SnpCertTableEntryLen)
  result.add body

var benches = 0

proc quoteThroughTheAgent(outblob: string): QuoteResult =
  ## The agent's driver over the three files the kernel interface exposes.
  inc benches
  let dir = getTempDir() / ("repro-snp-v5-" & $getCurrentProcessId() &
                            "-" & $benches)
  releaseDirAtProcessExit(dir)
  createDir(dir)
  writeFile(dir / TsmOutblobAttr, outblob)
  writeFile(dir / TsmProviderAttr, SevSnpProviderName & "\n")
  writeFile(dir / TsmAuxblobAttr, certificateTable())
  let driver = newSnpDriver(newCapturedTsmSource(dir / TsmOutblobAttr,
    dir / TsmProviderAttr, dir / TsmAuxblobAttr))
  acquireQuote(driver, toText(genuine[OffReportData ..<
                                      OffReportData + LenReportData]))

proc verdictOver(evidence: seq[byte];
                 chain: seq[string]): Verdict =
  ## The whole verifier, over an envelope the real renderer wrote, a
  ## manifest publishing this part's measurement and a policy whose floor
  ## is this platform's own version. Judged at `Now`.
  var m = sampleManifest()
  m.sevSnp = @[SevSnpExpectation(vcpus: 1, vcpuType: "EPYC-v4",
    ovmf: DigestPrefix & sha256Hex("fixture-ovmf"), policy: "0x30000",
    measurement: hexOfBytes(genuine[OffMeasurement ..<
                                    OffMeasurement + LenMeasurement]))]
  let manifest = renderAttestedImageManifest(m)
  let policy = ProductionPolicyTemplate
    .replace("@DIGEST@", DigestPrefix & sha256Hex(manifest))
    .replace("snp = 22, microcode = 213", "snp = 31, microcode = 225")
  doAssert "bootloader = 4, tee = 0, snp = 31, microcode = 225" in policy
  let envelope = renderAttestationReport(attestationReport(abSevSnp,
    SampleTimestamp, HarnessChallenge,
    ReportBindings(purpose: bpAttest, ephemeralPub: ""),
    toText(evidence), sampleClaims(), some(chain)))
  var req = verificationRequest(envelope,
    parseAttestationPolicy(policy, "<gate policy>"), some(manifest),
    issuedAtMs = some(Now * 1000), nowMs = Now * 1000)
  req.vendorRevocationLists.add toText(milanCrl)
  verifyAttestationReport(req)

suite "from the guest's agent to the verdict":

  test "the agent and the verifier read the same revisions":
    # Two lists on purpose, because the agent does not link the verifier.
    # This is what holds them together.
    check AgentSnpVersions == SnpSupportedVersions
    # The verifier's reader is NAMED for the revisions it reads, and the
    # name is what a finding quotes.
    var named: seq[string] = @[]
    for version in SnpSupportedVersions: named.add "v" & $version
    check SnpReaderName ==
      "amd.sev-snp-attestation-report." & named.join("-") & " reader"

  test "the agent hands over the document and its chain untouched":
    let got = quoteThroughTheAgent(toText(genuine))
    check got.evidence == toText(genuine)
    check got.certificates == some(@[toText(vcek), toText(vendorChain[0]),
                                     toText(vendorChain[1])])

  test "the agent refuses the neighbouring revisions":
    var refused = 0
    for version in [4'u32, 6, 0x105]:
      try:
        discard quoteThroughTheAgent(toText(restatedAs(genuine, version)))
      except SnpBackendError as err:
        check err.condition == sbcUnsupportedRevision
        check ("revision " & $version & " and") in err.msg
        inc refused
    check refused == 3

  test "native evidence passes, and only the stale challenge stands":
    let got = quoteThroughTheAgent(toText(genuine))
    let v = verdictOver(toBytes(got.evidence), got.certificates.get)
    let native = v.checks[vcNativeEvidence]
    checkpoint native.detail
    check native.outcome == coPassed
    check native.kind == fkSatisfied
    check "a version-5 security-processor attestation report signed by " &
      "the VCEK" in native.detail
    for passed in [vcCertificateChain, vcMeasurementMatch, vcTcbFloor]:
      checkpoint $passed & ": " & v.checks[passed].detail
      check v.checks[passed].outcome == coPassed
    check "Milan vendor root" in v.checks[vcCertificateChain].detail
    check v.failedChecks == @[vcReportDataBinding]
    check v.decision == vdRejected

  test "the same row fails for a changed vector, byte and version":
    # The controls. Each differs from the passing document in one place
    # and each fails for its own reason.
    let chain = @[toText(vcek), toText(vendorChain[0]),
                  toText(vendorChain[1])]
    for (doc, why) in [
        (flipped(genuine, OffLaunchMitigationVector, 0),
         "does not verify under the key of"),
        (flipped(genuine, OffCurrentMitigationVector, 0),
         "does not verify under the key of"),
        (withByte(genuine, 0x208, 1), "byte 0x208 of the span 0x208-0x2A0"),
        (restatedAs(genuine, 3), "byte 0x1F8 of the span 0x1F8-0x2A0"),
        (restatedAs(genuine, 4), "version 4"),
        (restatedAs(genuine, 6), "version 6")]:
      let native = verdictOver(doc, chain).checks[vcNativeEvidence]
      checkpoint native.detail
      check native.outcome == coFailed
      check why in native.detail
