## The `netDenied` enforcement level a peer-cache memo entry carries
## (`MemoEntry` version 5), and what a hardened consumer does with it.
##
## Sandbox-And-Monitoring.md, "Run-time `netDenied` on macOS and Windows
## (SRE-M3)", "Where M3-b and M3-w1 apply": the trusted plane holds an
## enforced-lossy (macOS) or observed (Windows) result; a consumer whose
## trust profile is `hardened` refuses it, and refuses an entry that states
## no level (versions 1-4), naming the missing level.
##
## THE CASES:
##
## * the codec: a stated level writes version 5 and round-trips; an entry
##   with no level is written in the version 4 layout byte for byte, so an
##   older entry re-encodes as its issuer signed it; an unknown or unstated
##   level byte in a version 5 entry is rejected; a level without a source is
##   refused by the encoder;
## * the attestation covers the level: an entry whose level is changed after
##   it was signed, or dropped (re-encoded as version 4), fails verification,
##   while the signed entry passes (the control);
## * `memoEntryNetworkRefusal`: a trusted consumer accepts every level; a
##   hardened one accepts enforced, hatched and not-applicable, and refuses
##   enforced-lossy, observed, unenforced and no level at all.
##
## Falsifying mutations (each applied, the case observed to fail, reverted):
## `attestationMessage` leaving the level out (the changed-level entry
## verifies); `memoEntryNetworkRefusal` accepting `nelUnstated` (the v4 case
## is accepted by a hardened consumer).
##
## NO MOCKS: real host CAs and leaves minted into a temp dir, the real codec
## and verifier.

import std/[os, sets, strutils, tempfiles, unittest]

import repro_core/evidence_source
import repro_hash
import repro_local_store
import repro_peer_cache


proc digestN(seed: byte): BlobDigest =
  var raw: array[32, byte]
  for i in 0 ..< 32:
    raw[i] = byte((int(seed) * 13 + i) and 0xff)
  blobDigestFromBytes(raw)

proc entryAt(level: NetworkEnforcementLevel): MemoEntry =
  MemoEntry(weakFingerprint: digestN(1), pathSetDigest: digestN(2),
    strongFingerprint: digestN(3), recordBytes: @[byte 1, 2, 3],
    outputDigests: @[digestN(4)], evidenceLevel: elComplete,
    evidenceSource: MonitoredEvidence, networkLevel: level)

proc versionOf(bytes: seq[byte]): int =
  int(bytes[4]) or (int(bytes[5]) shl 8)

suite "the memo entry's network level (SRE-M3 step 5c)":

  test "a stated level writes version 5 and round-trips":
    for level in [nelNotApplicable, nelEnforced, nelEnforcedLossy,
        nelObserved, nelHatched, nelUnenforced]:
      checkpoint $level
      let bytes = encodeMemoEntry(entryAt(level))
      check versionOf(bytes) == 5
      let back = decodeMemoEntry(bytes)
      check back.networkLevel == level
      check back.formatVersion == 5'u16
      check encodeMemoEntry(back) == bytes

  test "an entry with no level keeps the version 4 layout, byte for byte":
    let v4 = encodeMemoEntry(entryAt(nelUnstated))
    check versionOf(v4) == 4
    let v5 = encodeMemoEntry(entryAt(nelEnforced))
    # The same bytes plus the one level byte after the source: the field is
    # appended, nothing before it moves.
    check v5.len == v4.len + 1
    let back = decodeMemoEntry(v4)
    check back.networkLevel == nelUnstated
    check back.formatVersion == 4'u16
    check encodeMemoEntry(back) == v4

  test "an unstated or unknown level byte in a version 5 entry is rejected":
    var bytes = encodeMemoEntry(entryAt(nelEnforced))
    # The level byte sits just before the attestation's u32 leaf length,
    # which an unattested entry writes as zero, then 8 + 32 + 4 bytes.
    let at = bytes.len - (4 + 8 + 32 + 4) - 1
    require bytes[at] == byte(ord(nelEnforced))
    for raw in [byte(ord(nelUnstated)), byte(ord(high(NetworkEnforcementLevel)) + 1)]:
      checkpoint $raw
      var bad = bytes
      bad[at] = raw
      expect PeerMemoStoreError:
        discard decodeMemoEntry(bad)

  test "a level without a source is refused by the encoder":
    var entry = entryAt(nelEnforced)
    entry.evidenceSource = UnstatedEvidence
    expect PeerMemoStoreError:
      discard encodeMemoEntry(entry)

  test "the attestation covers the level":
    # The issuer's host CA as the consumer pins it (one anchor file named by
    # its host id), and a daemon leaf of it, as in
    # `t_memo_attestation_trusted_time`.
    let base = createTempDir("memonet-", "")
    defer: removeDir(base)
    let issuer = loadOrCreateHostIdentity(base / "b" / "host-ca.crt",
      base / "b" / "host-ca.key")
    createDir(base / "anchors")
    writeFile(base / "anchors" / ($issuer.hostId & ".crt"), issuer.ca.certPem)
    let anchors = loadTrustAnchorDir(base / "anchors")
    var entry = entryAt(nelEnforced)
    attest(entry, mintLeaf(issuer, lrDaemon))
    let revoked = initHashSet[PeerId]()
    # The control: the signed entry verifies, through the codec too.
    let control = verifyAttestation(entry, anchors, revoked)
    checkpoint control.reason
    check control.ok
    check verifyAttestation(decodeMemoEntry(encodeMemoEntry(entry)), anchors,
      revoked).ok
    # A level changed after signing.
    var lossy = entry
    lossy.networkLevel = nelEnforcedLossy
    let changed = verifyAttestation(lossy, anchors, revoked)
    checkpoint changed.reason
    check not changed.ok
    # The level dropped, so the entry re-encodes as version 4.
    var dropped = entry
    dropped.networkLevel = nelUnstated
    check not verifyAttestation(decodeMemoEntry(encodeMemoEntry(dropped)),
      anchors, revoked).ok

  test "a trusted consumer accepts every level":
    for level in NetworkEnforcementLevel:
      checkpoint $level
      check memoEntryNetworkRefusal(entryAt(level), hardened = false) == ""

  test "a hardened consumer accepts enforced, hatched and not-applicable":
    for level in [nelEnforced, nelHatched, nelNotApplicable]:
      checkpoint $level
      check memoEntryNetworkRefusal(entryAt(level), hardened = true) == ""

  test "a hardened consumer refuses enforced-lossy, observed and unenforced":
    for level in [nelEnforcedLossy, nelObserved, nelUnenforced]:
      checkpoint $level
      let refusal = memoEntryNetworkRefusal(entryAt(level), hardened = true)
      check $level in refusal
      check "hardened" in refusal

  test "a hardened consumer refuses an entry that states no level":
    let v4 = decodeMemoEntry(encodeMemoEntry(entryAt(nelUnstated)))
    let refusal = memoEntryNetworkRefusal(v4, hardened = true)
    check "states no network confinement level" in refusal
    check "version 4" in refusal
