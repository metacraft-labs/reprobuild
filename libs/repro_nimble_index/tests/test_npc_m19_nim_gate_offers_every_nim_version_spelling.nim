## NPC-M19 verification `test_npc_m19_nim_gate_offers_every_nim_version_spelling`
## (A5; NPC-AREQ7).
##
## The `nim` toolchain package offers `2.2.4`, `2.2.4.1`, `2.3.1-rc1` and a
## `devel` build whose compiler reports 2.3.1 (recorded beside the candidate,
## as a toolchain package records it). A record with
##
##   when NimMajor >= 2 and NimMinor >= 3:
##     requires "x"
##
## binds `x` at `2.3.1-rc1` and at the devel build, not at the other two.
## Every one of the four is a version of the record's Nim gate, and a solve
## that requests one chooses it. A spelling whose fields cannot be derived
## (`#head` with no reported version) is not offered, and the reason names
## it.
##
## Falsifying mutation (recorded in the plan): restoring the three-part-only
## filter drops `2.2.4.1`, `2.3.1-rc1` and the devel build from the gate and
## fails the test.

import std/[options, strutils, tables, unittest]

import repro_nimble_index
import repro_solver/version_encoder

import ./resolution_fixtures
import ./m14_fixtures

const
  GatedNimble = "requires \"nim >= 1.6.0\"\n" &
    "when NimMajor >= 2 and NimMinor >= 3:\n  requires \"x\"\n"
  Offered = @["2.2.4", "2.2.4.1", "2.3.1-rc1", "devel"]
  Unreadable = "#head"

proc reported(): Table[string, string] =
  {"devel": "2.3.1"}.toTable

proc packages(): seq[PackageEnvelope] =
  @[package("p", @[recordFromNimble("p", "1.0.0", GatedNimble)]),
    package("x", @[record("x", "1.0.0")])]

suite "NPC-M19: the Nim gate offers every spelling of a `nim` candidate":
  test "each spelling's fields, as the compiler defines them":
    for (spelling, rep, want, fromRep) in [
        ("2.2.4", "", (2'i64, 2'i64, 4'i64), false),
        ("2.2", "", (2'i64, 2'i64, 0'i64), false),
        ("v2.2.4", "", (2'i64, 2'i64, 4'i64), false),
        ("2.2.4.1", "", (2'i64, 2'i64, 4'i64), false),
        ("2.3.1-rc1", "", (2'i64, 3'i64, 1'i64), false),
        ("2.3.1+build.7", "", (2'i64, 3'i64, 1'i64), false),
        ("devel", "2.3.1", (2'i64, 3'i64, 1'i64), true),
        ("#head", "2.3.1", (2'i64, 3'i64, 1'i64), true),
        ("2.3.1-rc1", "2.3.0", (2'i64, 3'i64, 0'i64), true)]:
      checkpoint spelling & " / " & rep
      let d = deriveNimVersion(spelling, rep)
      check d.ok
      check (d.value.major, d.value.minor, d.value.patch) == want
      check d.fromReported == fromRep
    for (spelling, rep) in [("devel", ""), ("#head", ""), ("2.3.1-", ""),
        ("2.x.1", ""), ("", ""), ("devel", "2.3.1.0")]:
      checkpoint spelling & " / " & rep
      let d = deriveNimVersion(spelling, rep)
      check not d.ok
      check spelling.escape() in d.reason

  test "every candidate is a version of the gate; an unreadable one is not":
    let r = resolve(packages(), @[("p", "")], nimVersions = Offered,
      nimReported = reported())
    let decls = lowerToSolver(r.input, toolchainNim = "nim",
      nimVersions = Offered & @[Unreadable], nimReported = reported())
    let gate = nimGateIdentity("nimble:p", "1.0.0")
    var found = false
    for d in decls:
      if d.name == gate:
        found = true
        check d.versions == Offered
        # Each gate version requires `nim` at exactly its own spelling.
        for vd in d.versionDepends:
          check vd.depends[0].name == "nim"
          check vd.depends[0].range == ExactSpellingRangePrefix & vd.version
          check rangeAdmits(vd.depends[0].range, vd.version)
          for other in Offered:
            if other != vd.version:
              check not rangeAdmits(vd.depends[0].range, other)
    check found
    let refusals = nimGateRefusals(Offered & @[Unreadable], reported())
    check refusals.len == 1
    check refusals[0].contains(Unreadable.escape())
    check refusals[0].contains("cannot be derived")

  test "a record's plain `nim` range admits every spelling by what its compiler reports":
    # Over `<major>.<minor>.<patch>` candidates the edge keeps the range's
    # own text; over the other spellings it lists those the range admits.
    check nimRangeOverToolchain(">= 1.6.0", @["1.6.20", "2.2.4"]) ==
      ">= 1.6.0"
    let lowered = nimRangeOverToolchain(">= 2.3.1", Offered, reported())
    check lowered == ExactSpellingRangePrefix & "2.3.1-rc1|devel"
    for n in Offered:
      check rangeAdmits(lowered, n) == (n in ["2.3.1-rc1", "devel"])
    check nimRangeOverToolchain(">= 1.6.0", Offered, reported()) ==
      ExactSpellingRangePrefix & Offered.join("|")
    # A range Nimble's order cannot read is read as semver, as before.
    check nimRangeOverToolchain(">= 2.0.0-rc1", @["1.6.20", "2.2.4"]) ==
      ">= 2.0.0-rc1"
    check nimRangeAdmits(">= 2.0.0-rc1", "2.3.1-rc1", reported())
    check not nimRangeAdmits(">= 2.0.0-rc1", "1.6.20", reported())

  test "x binds at 2.3.1-rc1 and the devel build, not at 2.2.4 or 2.2.4.1":
    for (spelling, wantX) in [("2.2.4", false), ("2.2.4.1", false),
        ("2.3.1-rc1", true), ("devel", true)]:
      checkpoint spelling
      let r = resolve(packages(), @[("p", "")], nimVersions = Offered,
        nimRange = ExactSpellingRangePrefix & spelling,
        nimReported = reported())
      checkpoint r.failure
      check r.failure == ""
      check r.chosen.getOrDefault("nim") == spelling
      check r.chosen.getOrDefault("nimble:p") == "1.0.0"
      check ("nimble:x" in r.chosen) == wantX
      let chosen = chosenNimblePackages(r.input, r.chosen, reported())
      check chosen.len > 0
      if chosen.len > 0:
        check chosen[0].identity == "nimble:p"
        check (chosen[0].depends == @["nimble:x"]) == wantX

  test "a gated `nim` range is matched in Nimble's order against what the compiler reports":
    # `2.3.1-rc1` reports 2.3.1, which `>= 2.3.1` admits in Nimble's order
    # (the semver order would put the spelling below 2.3.1); 2.2.4.1
    # reports 2.2.4, which it does not admit.
    let text = "when NimMajor >= 2:\n  requires \"nim >= 2.3.1\"\n"
    let pkgs = @[package("q", @[recordFromNimble("q", "1.0.0", text)])]
    for (spelling, wantSolved) in [("2.3.1-rc1", true), ("devel", true),
        ("2.2.4.1", false), ("2.2.4", false)]:
      checkpoint spelling
      let r = resolve(pkgs, @[("q", "")], nimVersions = Offered,
        nimRange = ExactSpellingRangePrefix & spelling,
        nimReported = reported())
      checkpoint r.failure
      check (r.failure == "") == wantSolved
      if wantSolved:
        check r.chosen.getOrDefault("nim") == spelling

  test "a requested spelling the gate cannot offer has no solution with the gated record":
    let r = resolve(packages(), @[("p", "")],
      nimVersions = Offered & @[Unreadable],
      nimRange = ExactSpellingRangePrefix & Unreadable,
      nimReported = reported())
    check r.failure != ""
    check "nimble:p" notin r.chosen
    # Without the metadata the devel build is not offered either.
    let bare = resolve(packages(), @[("p", "")], nimVersions = Offered,
      nimRange = ExactSpellingRangePrefix & "devel")
    check bare.failure != ""
    check nimGateRefusals(Offered, initTable[string, string]())[0].contains(
      "\"devel\"")
