## BLO-M3 ``t_test_groups_search_quality``
## (the Build-Layout-Analysis-And-Search plan, BLO-M3).
##
## On reprobuild's own test closures (this checkout's ``repro_tests.nim`` and
## the Nim import graph of its tracked sources, the research's E1 proxy):
##
## * the built-in ``greedy-fm`` search beats sorted chunks (today's planner)
##   on the cold objective at the SAME group count, on the three instances
##   the research solved exactly and in total over every instance;
## * with the ``reprobuild-optimizer`` package, the two small instances
##   (``libs/repro_build_engine/tests``, ``libs/repro_peer_cache/tests``; 80
##   and 52 tests in the research) are labelled ``optimal`` and
##   ``tests/unit`` (228 in the research) ``optimal`` or ``bounded`` with a
##   gap no larger than the research's: 58.4 MB found against a 45.8 MB bound
##   in 60 s on 8 workers, a gap of 21.6%.
##
## Vacuity guard: each named instance exists with at least 40 tests and at
## least two groups, and its closures are non-trivial (the summed closure
## weight is more than a megabyte), so "beats" cannot come from empty sets.
##
## Negative control: an instance whose items all have the SAME closure
## reports no improvement over sorted chunks (both cost one closure per
## group), so the comparison is not rigged in the search's favour.
##
## The optimizer is found as the search finds it (``$REPROBUILD_OPTIMIZER``,
## then ``PATH``); when neither names one, this test builds the package from
## this checkout's flake (``nix build .#reprobuild-optimizer``), so the
## optimizer half never silently skips.

import std/[math, os, osproc, strutils, unittest]

import repro_layout_analysis

const RepoRoot = currentSourcePath().parentDir().parentDir().parentDir()
  .parentDir()

const
  Named = ["t_group_libs_repro_build_engine_tests",
           "t_group_libs_repro_peer_cache_tests",
           "t_group_tests_unit"]
  ResearchGap = (58.4 - 45.8) / 58.4

proc loadAll(): (seq[TestEntry], NimImportGraph) =
  let tracked = trackedFiles(RepoRoot)
  let graph = nimImportGraphOf(RepoRoot, tracked)
  let entries = parseTestSpecTable(readFile(RepoRoot / "repro_tests.nim"))
  (entries, graph)

proc instanceNamed(insts: seq[GroupInstance]; name: string): GroupInstance =
  for i in insts:
    if i.name == name: return i
  raise newException(KeyError, "no instance " & name)

proc optimizerPath(): string =
  result = findOptimizer()
  if result.len > 0: return
  let (outp, code) = execCmdEx("nix build --no-link --print-out-paths " &
    quoteShell(RepoRoot) & "#reprobuild-optimizer")
  if code != 0:
    raise newException(OSError, "the optimizer package did not build:\n" &
      outp)
  for line in outp.splitLines:
    if line.startsWith("/nix/store/") and
        fileExists(line.strip() / "bin" / "reprobuild-optimizer"):
      return line.strip() / "bin" / "reprobuild-optimizer"
  raise newException(OSError, "nix build printed no optimizer: " & outp)

suite "test-group search quality on reprobuild's closures":
  let (entries, graph) = loadAll()
  let opts = defaultSearchOptions()
  let insts = buildInstances(entries, graph, opts)
  let ctx = CostContext(table: graph.table)

  test "greedy-fm beats sorted chunks at equal group count":
    var totalSorted, totalGreedy = 0.0
    for inst in insts:
      let k = defaultGroupCount(inst.items.len, inst.capacity)
      let sc = evaluate(inst, ctx, sortedChunks(inst, k))
      let gr = evaluate(inst, ctx, greedyFm(inst, ctx, opts.objective, k,
        inst.capacity))
      check gr.groups <= k
      check gr.cold <= sc.cold
      totalSorted += sc.cold
      totalGreedy += gr.cold
    for name in Named:
      let inst = insts.instanceNamed(name)
      let k = defaultGroupCount(inst.items.len, inst.capacity)
      # Vacuity guard.
      check inst.items.len >= 40
      check k >= 2
      var summed = 0'i64
      for c in inst.closures: summed += weight(graph.table, c)
      check summed > 1_000_000
      let sc = evaluate(inst, ctx, sortedChunks(inst, k))
      let gr = evaluate(inst, ctx, greedyFm(inst, ctx, opts.objective, k,
        inst.capacity))
      checkpoint(name & " N=" & $inst.items.len & " k=" & $k &
        " sorted=" & $sc.cold & " greedy=" & $gr.cold)
      echo name, " N=", inst.items.len, " k=", k, " sorted chunks ",
        formatFloat(sc.cold / 1e6, ffDecimal, 1), " MB, greedy-fm ",
        formatFloat(gr.cold / 1e6, ffDecimal, 1), " MB"
      check gr.cold < sc.cold
    echo "all ", insts.len, " instances: sorted chunks ",
      formatFloat(totalSorted / 1e9, ffDecimal, 3), " GB, greedy-fm ",
      formatFloat(totalGreedy / 1e9, ffDecimal, 3), " GB"
    check totalGreedy < totalSorted

  test "negative control: identical closures show no improvement":
    var table = ModuleTable()
    var shared: ModuleSet
    for m in 0 ..< 30:
      shared.add int32(table.addModule("lib/m" & $m & ".nim",
        int64(1000 + m)))
    var inst = GroupInstance(name: "t_group_same", key: "same", capacity: 10)
    for i in 0 ..< 37:
      inst.items.add "tests/t_" & align($i, 2, '0') & ".nim"
      inst.closures.add shared
    let c = CostContext(table: table)
    let k = defaultGroupCount(inst.items.len, inst.capacity)
    let sc = evaluate(inst, c, sortedChunks(inst, k))
    let gr = evaluate(inst, c, greedyFm(inst, c, Objective(cold: 1.0), k,
      inst.capacity))
    check sc.cold == float(k) * float(weight(table, shared))
    check gr.cold == sc.cold
    check gr.groups == k

  test "with reprobuild-optimizer: small instances optimal, tests/unit within the research's gap":
    let exe = optimizerPath()
    checkpoint("optimizer: " & exe)
    for name in Named:
      let inst = insts.instanceNamed(name)
      let k = defaultGroupCount(inst.items.len, inst.capacity)
      let res = searchInstance(inst, ctx, opts.objective, k, inst.capacity,
        exe, timeLimitS = 60.0, workers = 8)
      let cost = evaluate(inst, ctx, res.groups)
      echo name, " N=", inst.items.len, " k=", k, ": ", res.backend, " ",
        $res.quality, " cold ", formatFloat(cost.cold / 1e6, ffDecimal, 1),
        " MB, bound ", formatFloat(res.bound / 1e6, ffDecimal, 1), " MB, gap ",
        (if res.gap.isNaN: "-" else: formatFloat(res.gap * 100, ffDecimal, 1) &
          "%"), (if res.note.len > 0: " (" & res.note & ")" else: "")
      check res.note.len == 0
      check res.backend.contains("cp-sat")
      if name == "t_group_tests_unit":
        check res.quality in {qOptimal, qBounded}
        check res.gap <= ResearchGap
      else:
        check res.quality == qOptimal
        check res.gap == 0.0
      # The exact answer is never worse than the heuristic it was seeded with.
      let greedy = evaluate(inst, ctx, greedyFm(inst, ctx, opts.objective, k,
        inst.capacity))
      check cost.cold <= greedy.cold
