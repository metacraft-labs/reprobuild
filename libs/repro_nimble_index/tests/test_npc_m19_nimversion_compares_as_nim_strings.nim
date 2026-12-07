## NPC-M19 verification `test_npc_m19_nimversion_compares_as_nim_strings`
## (A5; NPC-AREQ7).
##
## `NimVersion >= "1.9.0"` at Nim 1.10.0 is false, as Nim evaluates it
## (`NimVersion` is a string, compared byte by byte), and
## `(NimMajor, NimMinor) >= (1, 9)` at the same Nim is true. Both, and the
## other rows of the fixture, are cross-checked against the answers Nim
## itself gave: `fixtures/npc_m19_nimversion_answers.tsv`, recorded once
## with a real compiler (its header names the compiler and the command).
##
## The answers are checked twice: by the evaluator at the fields the Nim
## gate derives for a `nim` candidate of several spellings that the
## compiler defines as the row's version (`1.10.0`, `1.10.0-rc1`,
## `1.10.0.1`, and `devel` reporting 1.10.0), and through a real solve,
## where the requirement under each condition binds exactly when Nim's
## answer is true.
##
## Falsifying mutation (recorded in the plan): comparing `NimVersion` in
## version order instead of byte-wise flips the first result and fails the
## test.

import std/[os, strutils, tables, unittest]

import repro_nimble_index
import repro_nimble_reader
import repro_solver/version_encoder

import ./resolution_fixtures
import ./m14_fixtures

type Answer = object
  version, condition: string
  nim: bool

proc answers(): seq[Answer] =
  let path = currentSourcePath().parentDir / "fixtures" /
    "npc_m19_nimversion_answers.tsv"
  for line in readFile(path).splitLines:
    if line.len == 0 or line.startsWith("#"): continue
    let cols = line.split('\t')
    doAssert cols.len == 3, line
    doAssert cols[2] in ["true", "false"], line
    result.add Answer(version: cols[0], condition: cols[1],
      nim: cols[2] == "true")

proc readOne(cond: string): Condition =
  let f = readNimbleSource("when " & cond & ":\n  requires \"x\"\n",
    "terms.nimble")
  doAssert f.readerClass == rcClosedWhen, cond & ": " & $f.readerClass
  doAssert f.requires.len == 1, cond
  f.requires[0].condition

proc spellingsOf(version: string): seq[(string, string)] =
  ## (candidate spelling, the version its compiler reports) pairs whose
  ## compiler defines ``version``.
  @[(version, ""), (version & "-rc1", ""), (version & ".1", ""),
    ("devel", version)]

suite "NPC-M19: NimVersion compares as Nim compares strings":
  test "the fixture holds the rows the plan names":
    var seen = 0
    for a in answers():
      if a.version == "1.10.0" and a.condition == "NimVersion >= \"1.9.0\"":
        check a.nim == false
        inc seen
      if a.version == "1.10.0" and
          a.condition == "(NimMajor, NimMinor) >= (1, 9)":
        check a.nim == true
        inc seen
    check seen == 2

  test "the evaluator answers as Nim did, at every spelling of the version":
    let all = answers()
    check all.len == 32
    for a in all:
      let c = readOne(a.condition)
      for (spelling, rep) in spellingsOf(a.version):
        checkpoint a.condition & " at " & spelling & " / " & rep
        let d = deriveNimVersion(spelling, rep)
        require d.ok
        check nimVersionText(d.value) == a.version
        check evaluate(c, "linux", "amd64", "linux", "amd64", d.value) == a.nim

  test "through the solve, a requirement binds exactly when Nim says true":
    let all = answers()
    var byVersion = initTable[string, seq[Answer]]()
    for a in all:
      byVersion.mgetOrPut(a.version, @[]).add a
    for version, rows in byVersion:
      # One package per condition, each requiring its own target under it.
      var pkgs: seq[PackageEnvelope]
      var roots: seq[(string, string)]
      for i, a in rows:
        let p = "c" & $i
        let t = "t" & $i
        pkgs.add package(p, @[recordFromNimble(p, "1.0.0",
          "when " & a.condition & ":\n  requires \"" & t & "\"\n")])
        pkgs.add package(t, @[record(t, "1.0.0")])
        roots.add (p, "")
      for (spelling, rep) in spellingsOf(version):
        checkpoint version & " as " & spelling
        var reported = initTable[string, string]()
        if rep.len > 0: reported[spelling] = rep
        let r = resolve(pkgs, roots, nimVersions = @[spelling],
          nimRange = ExactSpellingRangePrefix & spelling,
          nimReported = reported)
        checkpoint r.failure
        require r.failure == ""
        check r.chosen["nim"] == spelling
        for i, a in rows:
          checkpoint a.condition
          check ("nimble:t" & $i in r.chosen) == a.nim
