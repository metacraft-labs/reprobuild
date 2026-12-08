## NPC-M20 verification `test_npc_m20_probe_reads_an_unreadable_version`
## (NPC-AREQ8 step 3, threat model G6).
##
## A version whose `requires` is computed by NimScript
## (`requires "dep >= " & ver`) is `unreadable` with `probe = "off"`, and no
## probe runs. With `probe = "sandboxed"` and the source set's pinned `nim`
## and `nimble`, the generator runs `nimble dump --json` on it in the
## probe's sandbox, under the monitor, and records it with `uses_probe` and
## `platform_limited` (for the probe's platform pair), its requirements
## those the dump reports (`dep >= 1.2`). A solve on the probe's platform
## takes it, with `dep`; a solve for another platform refuses it, naming
## both platforms. A second version, whose `.nimble` `include`s its
## requirement from a file of its own tree, is read by the probe too: the
## probe evaluates the file in the version's tree.
##
## Real tools, no mock: the dev shell's `nim`, a real `nimble`
## (`REPRO_TEST_NIMBLE`), bubblewrap (`REPRO_TEST_BWRAP` or `PATH`), and the
## graph-built `repro` as the probe's helper and the monitor driver. The
## origins are served locally by the generator fixtures.
##
## Falsifying mutation (recorded in the plan): restoring the generator's
## refusal of `probe = "sandboxed"` leaves the version `unreadable` and
## fails the test.

import repro_test_support/binary_cache_route
import std/[os, strutils, tables, tempfiles, unittest]

import repro_domain_types/nimble_index
import repro_nimble_generator
import repro_nimble_index

import ./generator_fixtures
import ./probe_fixtures
import ../../repro_nimble_index/tests/resolution_fixtures

const MacosArm64 = NimblePlatform(id: "macosx-arm64", targetOs: "macosx",
  targetCpu: "arm64", hostOs: "macosx", hostCpu: "arm64")

suite "NPC-M20: the probe reads a version the static reader cannot":
  let t = probeTools()

  test "computed requires: unreadable without the probe, read by it, solved on its platform only":
    let f = newFixture("m20-reads")
    let dep = f.newRepo("nim/dep.git")
    discard dep.commit(@[file("dep.nimble", "version = \"1.2\"\n" & NimbleHeader),
      file("src/dep.nim", "discard\n")])
    dep.tag("v1.2")
    dep.publish()
    let c = f.newRepo("nim/computed.git")
    discard c.commit(@[file("computed.nimble", "version = \"1.0\"\n" &
      NimbleHeader & "const ver = \"1.2\"\nrequires \"dep >= \" & ver\n"),
      file("src/computed.nim", "discard\n")])
    c.tag("v1.0")
    c.publish()
    # A version whose requirement is in a file of its own tree, which its
    # `.nimble` includes: the probe evaluates the file in the version's tree.
    let inc = f.newRepo("nim/included.git")
    discard inc.commit(@[file("included.nimble", "version = \"2.0\"\n" &
      NimbleHeader & "include \"deps.nims\"\n"),
      file("deps.nims", "requires \"dep >= 1.2\"\n"),
      file("src/included.nim", "discard\n")])
    inc.tag("v2.0")
    inc.publish()
    let reg = f.newRepo("nim-lang/packages.git")
    let regCommit = reg.commit(@[packagesJson(@[
      ("computed", f.url("nim/computed.git")), ("dep", f.url("nim/dep.git")),
      ("included", f.url("nim/included.git"))])])
    reg.publish()
    let regUrl = f.url("nim-lang/packages.git")
    let work = createTempDir("npc-m20-reads-", "")

    # Without the probe: unreadable, nothing probed.
    let off = parseSourceSet(sourceSetText(regUrl, regCommit), "s.toml")
    let g0 = generate(f.genConfig(off, 1_790_000_000, work / "state-off"))
    let r0 = g0.built.envelopeOf("computed").versions[0]
    check flUnreadable in r0.flags
    check r0.readerClass == rrcNeedsProbe
    check flUsesProbe notin r0.flags
    check g0.probes.len == 0

    # With it: the dump's requirements, flagged for the probe's platform.
    let ss = parseSourceSet(t.probeSourceSetText(regUrl, regCommit), "s.toml")
    let state = work / "state"
    let g = generate(f.probeConfig(t, ss, 1_790_000_000, state))
    let e = g.built.envelopeOf("computed")
    check e.versions.len == 1
    let r = e.versions[0]
    checkpoint $r.flags
    checkpoint g.evidenceOf("computed.nimble").detail
    check flUnreadable notin r.flags
    check flUsesProbe in r.flags
    check flPlatformLimited in r.flags
    check r.probePlatform == ProbePlatform
    check (r.flags * ProbeFailureFlags).len == 0
    check r.requires.len == 1
    check r.requires[0].target == "dep"
    check r.requires[0].versionKind == rvRange
    check r.requires[0].source.contains("1.2")
    # The probe ran under the monitor, as an edge of this generation.
    let ev = g.evidenceOf("computed.nimble")
    check ev.outcome == "uses_probe"
    check ev.evidence.len == 0
    check ev.ran
    check probeCaptures(state).len == 2
    # The included requirement is read from the version's own tree.
    let ir = g.built.envelopeOf("included").versions[0]
    checkpoint g.evidenceOf("included.nimble").detail
    check ir.readerClass == rrcNeedsProbe
    check flUsesProbe in ir.flags
    check flUnreadable notin ir.flags
    check ir.requires.len == 1 and ir.requires[0].target == "dep"
    # The dependency the dump named is in the index (the closure follows
    # the probed requirements).
    check g.built.hasPackage("dep")

    # Solved on the probe's platform, the record is chosen; for another
    # platform it is refused, naming both.
    let pkgs = @[e, g.built.envelopeOf("dep")]
    let onLinux = resolve(pkgs, @[("computed", "")], platform = LinuxAmd64)
    checkpoint onLinux.failure
    check onLinux.failure == ""
    check onLinux.chosen.getOrDefault("nimble:computed") == "1.0.0"
    check onLinux.chosen.getOrDefault("nimble:dep") == "1.2.0"
    let onMac = resolve(pkgs, @[("computed", "")], platform = MacosArm64)
    checkpoint onMac.failure
    check onMac.failure.len > 0
    check "nimble:computed" notin onMac.chosen
    check "read by a probe on " & ProbePlatform & " only" in onMac.failure
    check "this solve is for macosx-arm64" in onMac.failure
