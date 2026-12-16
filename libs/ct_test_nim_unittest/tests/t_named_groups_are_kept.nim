## BLO-M3 ``t_named_groups_are_kept`` — Test-Binary-Grouping M5: a test
## entry in the recipe may name its group (``GroupCandidate.namedGroup``).
##
## * A recipe that names groups builds exactly those binaries: the plan's
##   group stems for the named sources are ``t_group_<name>``, each with
##   exactly its named members, and the generated group module imports
##   exactly them.
## * An ineligible file named into a group is refused with its reason: it
##   keeps its own binary, and its single reason says which group refused it
##   and why (its own single reason, different compile options, a full group,
##   a clashing case name).
## * Unnamed files are chunked as before: the same plan the planner makes
##   for the same unnamed sources with no named group present.
##
## Falsifying mutation (recorded in the milestone): ``planGroups`` ignoring
## ``namedGroup`` turns the first and second cases red.
##
## No mocks: the planner is pure; every case runs the production code.

import std/[sequtils, strutils, tables, unittest]

import ct_test_nim_unittest/grouping

proc cand(source: string; named = ""; key = ""; reason = "";
          cases: seq[string] = @[]): GroupCandidate =
  GroupCandidate(source: source,
    optionKey: if key.len > 0: key else: source[0 ..< source.rfind('/')],
    singleReason: reason, caseNames: cases, namedGroup: named)

proc unitFiles(n: int): seq[GroupCandidate] =
  for i in 0 ..< n:
    result.add cand("tests/unit/t_" & align($i, 3, '0') & ".nim")

proc rowOf(plan: seq[GroupAssignment]; source: string): GroupAssignment =
  for row in plan:
    if row.source == source: return row
  raise newException(KeyError, source)

suite "named test groups (Test-Binary-Grouping M5)":
  test "named groups are built exactly as written":
    var cands = unitFiles(120)
    # Name two groups out of sorted order and interleaved, so sorted chunks
    # could never produce them.
    for i in 0 ..< 120:
      if i mod 7 == 0: cands[i].namedGroup = "unit_sparse"
      elif i in [3, 50, 101]: cands[i].namedGroup = "unit_three"
    let plan = planGroups(cands, 50)
    let groups = groupMembers(plan)
    let sparse = cands.filterIt(it.namedGroup == "unit_sparse")
      .mapIt(it.source)
    check groups[namedGroupStem("unit_sparse")] == sparse
    check groups[namedGroupStem("unit_three")] == @[
      "tests/unit/t_003.nim", "tests/unit/t_050.nim", "tests/unit/t_101.nim"]
    for c in cands:
      let row = plan.rowOf(c.source)
      check row.singleReason.len == 0
      if c.namedGroup.len > 0:
        check row.group == namedGroupStem(c.namedGroup)
      else:
        check row.group.startsWith("t_group_tests_unit_g")
    # The group module imports exactly the named members.
    let text = groupModuleText(namedGroupStem("unit_three"),
      groups[namedGroupStem("unit_three")])
    check text.count("import \"") == 3
    check "t_050\"" in text

  test "an ineligible file named into a group is refused with its reason":
    let plan = planGroups(@[
      cand("tests/unit/t_a.nim", "mine"),
      cand("tests/unit/t_b.nim", "mine"),
      cand("tests/unit/t_spawn.nim", "mine",
        reason = "self-spawn marker getAppFilename"),
      cand("tests/unit/t_opts.nim", "mine",
        key = "tests/unit|-d:reproProviderMode"),
      cand("tests/unit/t_clash.nim", "mine", cases = @["s::x"]),
      cand("tests/unit/t_c.nim", "mine", cases = @["s::x"]),
      cand("tests/unit/t_d.nim")], 50)
    check plan.rowOf("tests/unit/t_a.nim").group == "t_group_mine"
    check plan.rowOf("tests/unit/t_b.nim").group == "t_group_mine"
    check plan.rowOf("tests/unit/t_c.nim").group == "t_group_mine"
    let spawn = plan.rowOf("tests/unit/t_spawn.nim")
    check spawn.group == ""
    check spawn.singleReason ==
      "named into group mine, refused: self-spawn marker getAppFilename"
    let opts = plan.rowOf("tests/unit/t_opts.nim")
    check opts.group == ""
    check opts.singleReason.startsWith(NamedRefusalPrefix & "mine, refused: " &
      "its compile options")
    let clash = plan.rowOf("tests/unit/t_clash.nim")
    check clash.group == ""
    check "case name `s::x` is also declared by" in clash.singleReason
    check clash.singleReason.startsWith(NamedRefusalPrefix)
    # Sorted order decides who keeps the case name: t_c sorts before t_clash.
    # The one unnamed source is alone on its key, as before.
    check plan.rowOf("tests/unit/t_d.nim").group == ""

  test "a named group holds at most G members; the rest are refused":
    var cands = unitFiles(12)
    for c in cands.mitems: c.namedGroup = "full"
    let plan = planGroups(cands, 10)
    check groupMembers(plan)[namedGroupStem("full")].len == 10
    check plan.rowOf("tests/unit/t_010.nim").singleReason ==
      "named into group full, refused: the group is full (at most 10 members)"
    check plan.rowOf("tests/unit/t_011.nim").group == ""

  test "unnamed files are chunked as before":
    var cands = unitFiles(150)
    let withoutNamed = cands.filterIt(it.source notin
      ["tests/unit/t_010.nim", "tests/unit/t_020.nim"])
    cands[10].namedGroup = "pair"
    cands[20].namedGroup = "pair"
    let plan = planGroups(cands, 50)
    let baseline = planGroups(withoutNamed, 50)
    for row in baseline:
      check plan.rowOf(row.source) == row
    check groupMembers(plan)[namedGroupStem("pair")] ==
      @["tests/unit/t_010.nim", "tests/unit/t_020.nim"]

  test "names that are not valid group names are refused outright":
    check validGroupName("unit_c01") == ""
    check validGroupName("unit_g01").len > 0
    check validGroupName("Unit").len > 0
    check validGroupName("a__b").len > 0
    expect ValueError:
      discard planGroups(@[cand("tests/unit/t_a.nim", "bad name"),
        cand("tests/unit/t_b.nim", "bad name")], 50)
