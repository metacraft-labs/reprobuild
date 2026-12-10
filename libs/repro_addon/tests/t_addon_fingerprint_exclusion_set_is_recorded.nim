## A fingerprint records the exclusion set that produced it, and
## ``fingerprint diff`` refuses to compare two taken under different sets.
##
## The fingerprint leaves out an enumerated list of values that move on
## their own (``VolatileSysctlKeys`` and the other lists in
## ``repro_addon/fingerprint``). Those lists change between releases: a
## later release added ``net.ipv4.tcp_fastopen_key`` (a random key drawn
## at every boot) and ``vm.user_reserve_kbytes`` (sized from the memory free
## at boot). A fingerprint taken by the earlier release still records both
## keys; one taken by the later release does not. When both files carried
## the same header, a diff between them reported
##
##   - sysctl net.ipv4.tcp_fastopen_key  ...
##   - sysctl vm.user_reserve_kbytes     ...
##
## as host changes, and nothing in either file said the two covered
## different sets. (The reverse case, a key excluded only on one side,
## hides a real change.) So the header must name the exclusion set, and a
## diff across two different sets, or against a file that does not name
## its set, must be refused rather than reported.
##
## No mocks: the fingerprints are the canonical text the tool writes, built
## with the module's own ``render``; the "earlier release" file is that text
## under the header every release wrote before the set was recorded.

import std/[os, strutils, tempfiles, unittest]

import repro_addon/fingerprint
import repro_addon/cli

const UnrecordedHeader = "# repro-addon-fingerprint v1"
  ## The header every fingerprint carried before it named its exclusion set.

proc host(withBootVolatile: bool): Fingerprint =
  ## The same host, as two releases record it: the earlier one still
  ## records the two boot-volatile sysctl keys.
  result.add(fcSysctl, "kernel.hostname", "rpi2")
  result.add(fcSysctl, "net.ipv4.ip_forward", "0")
  result.add(fcDpkgStatus, "jq:arm64", "1.7.1-6 install ok installed")
  if withBootVolatile:
    result.add(fcSysctl, "net.ipv4.tcp_fastopen_key",
               "581857bc-00000000-00000000-00000000")
    result.add(fcSysctl, "vm.user_reserve_kbytes", "28636")
  result.normalise()

proc withHeader(text, header: string): string =
  ## ``text`` (a rendered fingerprint) under another first line.
  let nl = text.find('\n')
  header & text[nl .. ^1]

proc refusal(before, after: string): string =
  ## The message ``diff`` refuses the pair with; "" when it compares them.
  try:
    discard diff(parseFingerprint(before), parseFingerprint(after))
    ""
  except FingerprintError as e:
    e.msg

suite "the exclusion set a fingerprint was taken under":
  test "the header names the exclusion set, and parsing keeps it":
    let text = host(false).render()
    let header = text.splitLines()[0]
    check header.startsWith("# repro-addon-fingerprint ")
    check header != UnrecordedHeader
    check "exclusions=sha256:" in header
    let at = header.find("exclusions=sha256:")
    let digest = if at < 0: "" else: header[at + "exclusions=sha256:".len .. ^1]
    check digest.len == 64
    check digest.allCharsInSet(HexDigits)
    check parseFingerprint(text).render() == text

  test "two fingerprints by this build still compare record by record":
    let d = diff(parseFingerprint(host(false).render()),
                 parseFingerprint(host(true).render()))
    check d.len == 2
    check d[0].key == "net.ipv4.tcp_fastopen_key"
    check d[1].key == "vm.user_reserve_kbytes"

  test "a fingerprint that does not name its set is not compared":
    # The observed case: the earlier release's file still carries the two
    # boot-volatile keys, the later release's does not. Reported as a diff,
    # they read as two host changes.
    let earlier = withHeader(host(true).render(), UnrecordedHeader)
    let later = host(false).render()
    let why = refusal(earlier, later)
    check why.len > 0
    check "exclusion set" in why
    check refusal(later, earlier).len > 0
    # Two such files are no better: nothing says they share a set.
    check refusal(earlier, withHeader(later, UnrecordedHeader)).len > 0

  test "two fingerprints under different sets are refused, naming both":
    let mine = host(false).render()
    let otherSet = "0".repeat(64)
    let theirs = withHeader(host(true).render(),
      "# repro-addon-fingerprint v2 exclusions=sha256:" & otherSet)
    let why = refusal(theirs, mine)
    check "exclusion set" in why
    check otherSet in why
    let myHeader = mine.splitLines()[0]
    let at = myHeader.find("sha256:")
    check at >= 0
    if at >= 0:
      check myHeader[at .. ^1] in why

  test "fingerprint diff refuses the pair and prints no records":
    let dir = createTempDir("addon-fp-exclusions-", "")
    defer: removeDir(dir)
    let before = dir / "before.fp"
    let after = dir / "after.fp"
    let report = dir / "stdout.txt"
    writeFile(before, withHeader(host(true).render(), UnrecordedHeader))
    writeFile(after, host(false).render())
    # The command writes its diff to stdout; capture it to see that the two
    # boot-volatile records are not reported as host changes.
    let saved = stdout
    stdout = open(report, fmWrite)
    let code = runFingerprintDiff(before, after, @[], "")
    stdout.close()
    stdout = saved
    check code != 0
    let printed = readFile(report)
    check "tcp_fastopen_key" notin printed
    check "user_reserve_kbytes" notin printed
