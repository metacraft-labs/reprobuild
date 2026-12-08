## The fingerprint records which exclusion set produced it, and `fingerprint
## diff` compares two fingerprints only under one set (ReproOS-Add-On-Mode.md
## §12.2, §13 decision 205: two revisions' fingerprints carried the same v1
## header while excluding different sysctls, so a comparison across them
## reported a tool difference as a host change).
##
## * line 2 is `# exclusions sha256:<digest>`, the digest of the canonical
##   text of every exclusion list, and the same set always gives the same
##   digest whatever order its lists are declared in;
## * the digest covers every list: one more entry in any list changes it;
## * the canonical lists name the two keys rpi2's comparison tripped over
##   (`net.ipv4.tcp_fastopen_key`, `vm.user_reserve_kbytes`) and the snapd
##   and fwupd entries;
## * a v1 file without line 2 still parses, and round-trips byte for byte;
## * `diff` refuses a missing or differing digest (exit 2), with nothing
##   compared;
## * `--normalise-exclusions` applies the union of both sides' sets to both
##   sides (in either direction), prints every record it dropped or
##   changed, and exits non-zero under `--strict` when it dropped any;
## * a digest this build does not carry is refused even then.
##
## The rpi2 shape is the 2026-11-02 acceptance comparison: a before taken
## by `dad2bc27b` (v1, no line 2, still carrying the two sysctls) against an
## after taken by the current build.
##
## MOCK JUSTIFICATION. None: the fingerprints are real files the real
## parser and the real `fingerprint diff` entry point read; the fixture
## tree is collected by the real collector (`live = false`).

import std/[algorithm, os, strutils, tempfiles, unittest]

import repro_addon/cli
import repro_addon/fingerprint

const OtherDigest = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

proc v1Text(records: openArray[string]): string =
  ## A fingerprint file as a revision before decision 205 wrote it.
  result = FingerprintHeader & "\n"
  for r in records: result.add(r & "\n")

proc currentText(records: openArray[string]): string =
  result = FingerprintHeader & "\n" & ExclusionsHeaderPrefix &
    currentExclusionsDigest() & "\n"
  for r in records: result.add(r & "\n")

let dir = createTempDir("t_addon_fp_excl_", "")

proc put(name, text: string): string =
  result = dir / name
  writeFile(result, text)

suite "the exclusion-set digest on line 2":
  test "a collected fingerprint carries the digest of the current set on line 2":
    let root = dir / "root"
    createDir(root / "etc")
    writeFile(root / "etc/passwd", "root:x:0:0:root:/root:/bin/bash\n")
    writeFile(root / "etc/group", "root:x:0:\n")
    let opts = CollectOptions(root: root, live: false)
    let one = collectFingerprint(opts).render()
    let two = collectFingerprint(opts).render()
    check one == two
    let lines = one.splitLines()
    check lines[0] == FingerprintHeader
    check lines[1] == ExclusionsHeaderPrefix & currentExclusionsDigest()
    check currentExclusionsDigest().len == 64
    check parseFingerprint(one).exclusionsDigest == currentExclusionsDigest()
    check parseFingerprint(one).render() == one

  test "the digest does not depend on the order a list is declared in":
    var s = currentExclusionSet()
    let d = exclusionSetDigest(s)
    var r = s
    r.sysctlKeys.reverse()
    r.activeUnits.reverse()
    r.memoryDerived.reverse()
    check exclusionSetDigest(r) == d
    check exclusionSetText(r) == exclusionSetText(s)

  test "the digest covers every exclusion list":
    let base = currentExclusionSet()
    let d = exclusionSetDigest(base)
    var s = base
    s.sysctlKeys.add("vm.a14_probe")
    check exclusionSetDigest(s) != d
    s = base; s.sysctlPrefixes.add("a14.probe")
    check exclusionSetDigest(s) != d
    s = base; s.memoryDerived.add((key: "a14.probe", fields: @[2]))
    check exclusionSetDigest(s) != d
    s = base; s.mountPrefixes.add("/a14/")
    check exclusionSetDigest(s) != d
    s = base; s.defaultSizedMounts.add("/a14")
    check exclusionSetDigest(s) != d
    s = base; s.unitSuffixes.add(".a14")
    check exclusionSetDigest(s) != d
    s = base; s.activeUnits.add("a14.service")
    check exclusionSetDigest(s) != d
    s = base; s.unitPrefixes.add("a14-")
    check exclusionSetDigest(s) != d
    s = base; s.rules.add("a14-rule-v1")
    check exclusionSetDigest(s) != d

  test "the canonical lists name every exclusion the rpi2 comparison met":
    let s = currentExclusionSet()
    check "net.ipv4.tcp_fastopen_key" in s.sysctlKeys
    check "vm.user_reserve_kbytes" in s.sysctlKeys
    check "snapd.service" in s.activeUnits
    check "fwupd.service" in s.activeUnits
    let text = exclusionSetText(s)
    check "sysctl-key\tnet.ipv4.tcp_fastopen_key\n" in text
    check "sysctl-key\tvm.user_reserve_kbytes\n" in text

  test "a v1 file without line 2 stays readable and round-trips":
    let t = v1Text(["sysctl\tkernel.hostname\trpi2"])
    let fp = parseFingerprint(t)
    check fp.exclusionsDigest == ""
    check fp.records.len == 1
    check fp.render() == t

  test "a malformed line 2 is refused":
    expect FingerprintError:
      discard parseFingerprint(FingerprintHeader & "\n# exclusions sha256:xyz\n")
    expect FingerprintError:
      discard parseFingerprint(FingerprintHeader & "\n# exclusions md5:" &
        "0".repeat(64) & "\n")

suite "fingerprint diff and the exclusion set":
  test "diff refuses a missing or differing digest":
    let v1 = parseFingerprint(v1Text(["sysctl\tkernel.hostname\trpi2"]))
    let cur = parseFingerprint(currentText(["sysctl\tkernel.hostname\trpi2"]))
    let other = parseFingerprint(FingerprintHeader & "\n" &
      ExclusionsHeaderPrefix & OtherDigest & "\nsysctl\tkernel.hostname\trpi2\n")
    check exclusionDigestRefusal(cur, cur) == ""
    check exclusionDigestRefusal(v1, cur).len > 0
    check exclusionDigestRefusal(cur, v1).len > 0
    check exclusionDigestRefusal(v1, v1).len > 0
    check exclusionDigestRefusal(cur, other).len > 0
    check "missing" in exclusionDigestRefusal(v1, cur)
    let a = put("refuse-before", v1Text(["sysctl\tkernel.hostname\trpi2"]))
    let b = put("refuse-after", currentText(["sysctl\tkernel.hostname\trpi2"]))
    # The records are equal; only the coverage differs, and that refuses.
    check runFingerprintDiff(a, b, @[], "") == 2
    check runFingerprintDiff(b, a, @[], "") == 2
    check runFingerprintDiff(b, b, @[], "") == 0

  test "the rpi2 comparison: the union drops both sysctls and prints them":
    # dad2bc27b's before still recorded both keys; the current after does not.
    let beforeText = v1Text([
      "sysctl\tkernel.hostname\trpi2",
      "sysctl\tnet.ipv4.tcp_fastopen_key\t581857bc-0000-0000-0000-000000000000",
      "sysctl\tvm.user_reserve_kbytes\t28636"])
    let afterText = currentText(["sysctl\tkernel.hostname\trpi2"])
    let n = normaliseExclusionSets(parseFingerprint(beforeText),
                                   parseFingerprint(afterText))
    check n.excludedBefore.len == 2
    check n.excludedAfter.len == 0
    check diff(n.before, n.after).len == 0
    let printed = renderExcluded("before", n.excludedBefore)
    check "excluded before: sysctl\tnet.ipv4.tcp_fastopen_key\t581857bc-" in printed
    check "excluded before: sysctl\tvm.user_reserve_kbytes\t28636" in printed
    let a = put("rpi2-before", beforeText)
    let b = put("rpi2-after", afterText)
    check runFingerprintDiff(a, b, @[], "", normaliseExclusions = true) == 0
    # Strict: a comparison that had to drop records is not a clean one.
    check runFingerprintDiff(a, b, @[], "", normaliseExclusions = true,
                             strict = true) == 1
    check runFingerprintDiff(a, b, @[], "", strict = true) == 2

  test "the union applies to both sides, in either direction":
    # The after side is the older file this time: its key must drop too.
    let beforeText = currentText(["sysctl\tkernel.hostname\trpi2"])
    let afterText = v1Text([
      "sysctl\tkernel.hostname\trpi2",
      "sysctl\tnet.ipv4.tcp_fastopen_key\tfeedface-0000",
      "active-units\tsnapd.service\tactive"])
    let n = normaliseExclusionSets(parseFingerprint(beforeText),
                                   parseFingerprint(afterText))
    check n.excludedAfter.len == 2
    check diff(n.before, n.after).len == 0
    let a = put("dir-before", beforeText)
    let b = put("dir-after", afterText)
    check runFingerprintDiff(a, b, @[], "", normaliseExclusions = true) == 0
    # A real change survives the normalisation.
    let c = put("dir-after-changed", v1Text([
      "sysctl\tkernel.hostname\trpi3",
      "sysctl\tnet.ipv4.tcp_fastopen_key\tfeedface-0000"]))
    check runFingerprintDiff(a, c, @[], "", normaliseExclusions = true) == 1

  test "value-level normalisations are re-applied and reported":
    let beforeText = v1Text([
      "sysctl\tnet.ipv4.tcp_rmem\t4096 131072 6291456",
      "mounts\t/run\ttmpfs tmpfs rw,nosuid,nodev size=401904k,mode=755"])
    let afterText = currentText([
      "sysctl\tnet.ipv4.tcp_rmem\t4096 131072 -",
      "mounts\t/run\ttmpfs tmpfs rw,nosuid,nodev mode=755"])
    let n = normaliseExclusionSets(parseFingerprint(beforeText),
                                   parseFingerprint(afterText))
    check diff(n.before, n.after).len == 0
    let printed = renderExcluded("before", n.excludedBefore)
    check "normalised before: sysctl\tnet.ipv4.tcp_rmem\t4096 131072 6291456 => 4096 131072 -" in printed
    check "normalised before: mounts\t/run\t" in printed
    check n.excludedAfter.len == 0

  test "a digest this build does not carry is refused even when normalising":
    let a = put("unknown-before", FingerprintHeader & "\n" &
      ExclusionsHeaderPrefix & OtherDigest & "\nsysctl\tkernel.hostname\trpi2\n")
    let b = put("unknown-after", currentText(["sysctl\tkernel.hostname\trpi2"]))
    expect FingerprintError:
      discard normaliseExclusionSets(parseFingerprint(readFile(a)),
                                     parseFingerprint(readFile(b)))
    check runFingerprintDiff(a, b, @[], "", normaliseExclusions = true) == 2

  test "the union of two sets keeps every entry of both":
    var a = currentExclusionSet()
    var b = ExclusionSet(sysctlKeys: @["vm.a14_probe"],
      memoryDerived: @[(key: "net.ipv4.tcp_rmem", fields: @[1])],
      activeUnits: @["a14.service"])
    let u = unionOf(a, b)
    check "vm.a14_probe" in u.sysctlKeys
    check "a14.service" in u.activeUnits
    check "net.ipv4.tcp_fastopen_key" in u.sysctlKeys
    var found = false
    for m in u.memoryDerived:
      if m.key == "net.ipv4.tcp_rmem":
        found = true
        check 1 in m.fields and 3 in m.fields
    check found
    # The union's digest does not depend on the order of its operands.
    check exclusionSetDigest(unionOf(a, b)) == exclusionSetDigest(unionOf(b, a))

  test "a limit the host configures on both sides is compared, not dropped":
    # /tmp configured in fstab: both collectors keep size=, so a real change
    # from 2G to 4G stays in the diff.
    let beforeText = v1Text([
      "mounts\t/tmp\ttmpfs tmpfs rw,nosuid,nodev size=2097152k,mode=1777"])
    let afterText = currentText([
      "mounts\t/tmp\ttmpfs tmpfs rw,nosuid,nodev size=4194304k,mode=1777"])
    let n = normaliseExclusionSets(parseFingerprint(beforeText),
                                   parseFingerprint(afterText))
    check n.excludedBefore.len == 0 and n.excludedAfter.len == 0
    let d = diff(n.before, n.after)
    check d.len == 1 and d[0].key == "/tmp"

  test "an ephemeral unconnected UDP socket is dropped by the side's own range":
    let beforeText = v1Text([
      "sysctl\tnet.ipv4.ip_local_port_range\t32768 60999",
      "listeners\tudp 0.0.0.0:41234\tx1",
      "listeners\tudp 0.0.0.0:53\tx1"])
    let afterText = currentText([
      "sysctl\tnet.ipv4.ip_local_port_range\t32768 60999",
      "listeners\tudp 0.0.0.0:53\tx1"])
    let n = normaliseExclusionSets(parseFingerprint(beforeText),
                                   parseFingerprint(afterText))
    check n.excludedBefore.len == 1
    check n.excludedBefore[0].record.key == "udp 0.0.0.0:41234"
    check diff(n.before, n.after).len == 0
    # The value rule that cannot be re-applied is named for a v1 side.
    check n.notes.len == 1 and "tmpfs-half-ram-size-v1" in n.notes[0]

  test "the current digest is pinned, and a recorded earlier set stays known":
    check currentExclusionsDigest() == ExclusionSetDigestPin
    let t = exclusionSetText(currentExclusionSet())
    check exclusionSetDigest(parseExclusionSetText(t)) == sha256Hex(t)
    for prev in PreviousExclusionSets:
      check knownExclusionSet(sha256Hex(prev)).known

  test "a malformed fingerprint is a refusal, exit 2":
    let a = put("malformed-before", FingerprintHeader &
                "\n# exclusions sha256:xyz\n")
    let b = put("malformed-after", currentText([]))
    check runFingerprintDiff(a, b, @[], "") == 2
    check runFingerprintDiff(a, b, @[], "", normaliseExclusions = true) == 2

removeDir(dir)
