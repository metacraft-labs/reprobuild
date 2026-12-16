## BLO-M3: the pure cores of the layout tools on literal inputs — the
## output envelope (spec § Output contract), T5 churn, Nim import parsing
## and closures (T4's data), T4 closure overlap, the T6 invalidation map,
## and the T10 layout file.
##
## No mocks: every case runs the production procedures on literal data.

import std/[json, math, sets, tables, unittest]

import repro_layout_analysis

suite "layout tools: envelope":
  test "statuses map to RunQuota's exit codes and settle from content":
    check exitCodeFor(esOk) == 0
    check exitCodeFor(esPartial) == 0
    check exitCodeFor(esNoData) == 3
    check exitCodeFor(esInstrumentMissing) == 4
    var env = Envelope(tool: "x")
    env.settleStatus()
    check env.status == esNoData
    env.rows.add %*{"a": 1}
    env.settleStatus()
    check env.status == esOk
    env.gaps.add "something missing"
    env.settleStatus()
    check env.status == esPartial

  test "the JSON carries the contract's members, estimates and null for missing":
    var env = Envelope(tool: "t", scope: EnvelopeScope(repo: "r"),
      measuredAgainst: MeasuredAgainst(commit: "abc", dirty: true))
    env.rows.add %*{"e": toJson(Estimate(p50: 2, lo: 1, hi: 3, n: 9,
      basis: bModelled)), "m": measuredJson(5), "x": missingJson()}
    env.settleStatus()
    let j = toJson(env)
    for k in ["tool", "schema", "status", "scope", "measured_against",
              "window", "gaps", "rows", "findings"]:
      check j.hasKey(k)
    check j["schema"].getInt() == 1
    check j["window"].kind == JNull
    check j["scope"]["hardware_profile"].getStr() == ""
    check j["measured_against"]["dirty"].getBool()
    check j["rows"][0]["e"] == %*{"p50": 2, "lo": 1, "hi": 3, "n": 9,
      "basis": "modelled"}
    check j["rows"][0]["m"] == %*{"value": 5, "basis": "artifact"}
    check j["rows"][0]["x"].kind == JNull
    check toJson(Estimate(p50: NaN, lo: NaN, hi: NaN, basis: bModelled))[
      "p50"].kind == JNull

suite "layout tools: churn (T5)":
  test "counts, shares, trend and target co-change from a history":
    # newest first
    let h = @[
      CommitChange(sha: "c4", date: "2026-12-04T00:00:00Z",
        files: @["libs/a/src/x.nim", "libs/b/src/y.nim"]),
      CommitChange(sha: "c3", date: "2026-12-03T00:00:00Z",
        files: @["libs/a/src/x.nim", "libs/b/src/z.nim"]),
      CommitChange(sha: "c2", date: "2026-12-02T00:00:00Z",
        files: @["libs/a/src/w.nim"]),
      CommitChange(sha: "c1", date: "2026-12-01T00:00:00Z",
        files: @["README.md"])]
    let env = churnEnvelope(h, packageRootResolver(["libs/a", "libs/b"]))
    check env.window.commits == 4
    check env.window.fromDate == "2026-12-01"
    check env.window.toDate == "2026-12-04"
    var byKey = initTable[string, JsonNode]()
    for r in env.rows: byKey[r["level"].getStr() & ":" & r["path"].getStr()] = r
    check byKey["file:libs/a/src/x.nim"]["commits"]["value"].getInt() == 2
    check byKey["file:libs/a/src/x.nim"]["share"].getFloat() == 0.5
    check byKey["target:libs/a"]["commits"]["value"].getInt() == 3
    check byKey["target:libs/b"]["trend"]["label"].getStr() == "new"
    check byKey["module:libs/a/src"]["commits"]["value"].getInt() == 3
    let pair = byKey["cochange:libs/a + libs/b"]
    check pair["commits"]["value"].getInt() == 2
    check pair["confidence_b_to_a"].getFloat() == 1.0
    check abs(pair["confidence_a_to_b"].getFloat() - 2.0 / 3.0) < 1e-3
    check env.status == esOk

  test "an empty window is no-data":
    check churnEnvelope(@[], packageRootResolver([])).status == esNoData

suite "layout tools: Nim import closures (T4 data)":
  test "imports, includes, from-imports, bracket lists and multi-line statements":
    let text = """
import std/[os, strutils]
import a/[b, c], "d/e"
from f import g
include h
import i as j, k except l
import m,
  n
## import not_this
let s = "import nope"
"""
    check parseNimImports(text) == @["std/os", "std/strutils", "a/b", "a/c",
      "d/e", "f", "h", "i", "k", "m", "n"]

  test "closures resolve relative, src-root and unique-suffix imports":
    let files = @["libs/p/src/p.nim", "libs/p/src/p/q.nim", "tests/t_x.nim",
      "tests/helper.nim", "other/r.nim"]
    let texts = {"libs/p/src/p.nim": "import p/q\nimport std/os\n",
      "libs/p/src/p/q.nim": "discard\n",
      "tests/t_x.nim": "import p\nimport ./helper\n",
      "tests/helper.nim": "import other/r\n",
      "other/r.nim": ""}.toTable
    let g = buildNimImportGraph(files,
      proc (f: string): int64 = 100,
      proc (f: string): string = texts[f])
    var names: seq[string]
    for m in closureOf(g, "tests/t_x.nim"): names.add g.table.names[m]
    check names.toHashSet == ["tests/t_x.nim", "libs/p/src/p.nim",
      "libs/p/src/p/q.nim", "tests/helper.nim", "other/r.nim"].toHashSet
    check closureOf(g, "missing.nim").len == 0

  test "closure overlap: nearest neighbours and clusters within a key":
    var t = ModuleTable()
    for i in 0 ..< 6: discard t.addModule("m" & $i, 100)
    let entries = @[
      ClosureEntry(id: "t1", key: "k", closure: @[0'i32, 1, 2]),
      ClosureEntry(id: "t2", key: "k", closure: @[0'i32, 1, 2, 3]),
      ClosureEntry(id: "t3", key: "k", closure: @[4'i32, 5]),
      ClosureEntry(id: "t4", key: "other", closure: @[0'i32, 1, 2])]
    let env = closureOverlapEnvelope(t, entries)
    var byId = initTable[string, JsonNode]()
    for r in env.rows: byId[r["id"].getStr()] = r
    check byId["t1"]["nearest"].getStr() == "t2"
    check byId["t1"]["similarity"].getFloat() == 0.75
    check byId["t1"]["cluster"] == byId["t2"]["cluster"]
    check byId["t3"]["cluster"] != byId["t1"]["cluster"]
    # Different keys never share a binary, so never a nearest neighbour.
    check byId["t4"]["nearest"].kind == JNull

suite "layout tools: the T6 invalidation map":
  test "declared inputs and observed reads both invalidate, closed downstream":
    let map = buildInvalidationMap(@[
      ReplayAction(id: "compile-a", declared: @["src/a.c"],
        observed: @["src/a.c", "include/h.h"], observedKnown: true, cost: 10),
      ReplayAction(id: "compile-b", declared: @["src/b.c"],
        observed: @["src/b.c"], observedKnown: true, cost: 20),
      ReplayAction(id: "archive", deps: @["compile-a", "compile-b"],
        observedKnown: true, cost: 5),
      ReplayAction(id: "link", deps: @["archive"], observedKnown: true,
        cost: 7)])
    let viaHeader = map.invalidatedBy(["include/h.h"])
    var ids: seq[string]
    for i in viaHeader.actions: ids.add map.actions[i].id
    check ids == @["archive", "compile-a", "link"]
    check viaHeader.responsible == @["include/h.h"]
    check map.invalidatedBy(["README.md"]).actions.len == 0
    let env = replayEnvelope(map, @[
      CommitChange(sha: "c2", date: "2026-12-02", files: @["include/h.h"]),
      CommitChange(sha: "c1", date: "2026-12-01", files: @["README.md"])],
      ["include/h.h", "README.md"].toHashSet)
    check env.rows[0]["actions_redone"].getInt() == 3
    check env.rows[0]["cost"]["value"].getInt() == 22
    check env.rows[1]["actions_redone"].getInt() == 0
    check env.rows[2]["commit"].getStr() == "total"
    check env.rows[2]["commits_redoing_nothing"].getInt() == 1

suite "layout tools: layout files (T10 -> T6)":
  test "a layout is read from itself or from a T10 envelope":
    let layout = %*{"kind": "test-groups", "schema": 1, "groups": [
      {"name": "u_c01", "members": ["tests/t_a.nim", "tests/t_b.nim"]}]}
    let gs = parseLayout(layout)
    check gs.len == 1
    check gs[0].members == @["tests/t_a.nim", "tests/t_b.nim"]
    check parseLayout(%*{"candidates": [{"layout": layout}]})[0].name ==
      "u_c01"
    let entries = @[
      TestEntry(source: "tests/t_a.nim", group: "t_group_tests_g01"),
      TestEntry(source: "tests/t_b.nim", group: "t_group_tests_g02"),
      TestEntry(source: "tests/t_c.nim", group: "t_group_tests_g02")]
    let g = groupingOf(entries, gs)
    check g["t_group_u_c01"] == @["tests/t_a.nim", "tests/t_b.nim"]
    check g["t_group_tests_g02"] == @["tests/t_c.nim"]
    check "t_group_tests_g01" notin g
