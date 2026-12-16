## repro_layout_analysis/partition — T10 ``--kind=test-groups`` answers, and
## the test-group half of T6 (``repro stats replay --layout=FILE``).
##
## ``spec/Build-Layout-Analysis-And-Search.md`` T10: "Each candidate gives
## its membership, the predicted change of storage, cold build, incremental
## build per commit (T6), test wall time and peak RSS with intervals, which
## ``repro.nim`` change realizes it, its quality (``optimal``, ``bounded``
## with the gap to a proven lower bound, or ``heuristic``), and the backend
## that produced it. A budget that no candidate meets is reported as
## infeasible, never relaxed."
##
## What the numbers are, until T9 (BLO-M4) fits recorded costs: every cost
## is in closure source bytes (``unit``), the research's fallback. Storage is
## modelled as the summed closure weight of the binaries (a binary carries
## the code of its closure once), peak RSS as the largest binary's closure
## weight, test wall time is not modelled (``null``, with a gap). The byte
## budgets are compared against these proxies, and the envelope says so.
##
## Candidates are spread along the Pareto front of (storage/cold,
## incremental, peak RSS) by varying the group capacity: the default
## capacity first, then smaller groups (more binaries, smaller peak).

import std/[algorithm, json, math, sequtils, sets, strutils, tables]

import ct_test_nim_unittest/grouping

import ./envelope
import ./closures
import ./inventory
import ./testgroups

type
  SearchOptions* = object
    objective*: Objective
    top*: int
    budgetStorage*: float
      ## NaN = no budget.
    budgetRss*: float
    capacity*: int
      ## Group capacity for exact-directory keys (G); prefix keys use
      ## ``prefixCapacity``.
    prefixCapacity*: int
    instanceFilter*: string
      ## Only instances whose name or key contains this; "" = all.
    optimizer*: string
      ## The optimizer executable, "" for the built-in backend only.
    timeLimitS*: float
    workers*: int
    recipeFile*: string
      ## Where the user writes named groups (shown in ``recipeChange``).

  LayoutGroup* = object
    name*: string
    members*: seq[string]

proc defaultSearchOptions*(): SearchOptions =
  SearchOptions(objective: Objective(cold: 1.0), top: 3,
    budgetStorage: NaN, budgetRss: NaN, capacity: DefaultMaxGroupMembers,
    prefixCapacity: PrefixGroupMaxMembers, timeLimitS: 60.0, workers: 8,
    recipeFile: "repro_test_groups.nim")

proc isPrefixKey(name: string): bool =
  PrefixGroupTagSuffix & "_" in name or name.endsWith(PrefixGroupTagSuffix)

proc buildInstances*(entries: openArray[TestEntry]; graph: NimImportGraph;
                     opts: SearchOptions): seq[GroupInstance] =
  ## One instance per key with at least two grouped entries. Entries whose
  ## source is not in the import graph keep an empty closure (and are named
  ## in the caller's gaps).
  let byKey = groupedByKey(entries)
  # A filter that names an instance or a key exactly selects that one;
  # otherwise it selects every instance whose name or key contains it.
  var exactly = false
  for key, _ in byKey:
    if opts.instanceFilter.len > 0 and
        (instanceName(key, entries) == opts.instanceFilter or
         key == opts.instanceFilter):
      exactly = true
  for key, idx in byKey:
    let name = instanceName(key, entries)
    if opts.instanceFilter.len > 0:
      if exactly:
        if name != opts.instanceFilter and key != opts.instanceFilter:
          continue
      elif opts.instanceFilter notin name and opts.instanceFilter notin key:
        continue
    if idx.len < 2: continue
    var inst = GroupInstance(name: name, key: key,
      capacity: (if isPrefixKey(name): opts.prefixCapacity
                 else: opts.capacity))
    var byGroup = initOrderedTable[string, seq[int]]()
    var groupNames: seq[string]
    for i in idx:
      inst.items.add entries[i].source
      inst.closures.add closureOf(graph, entries[i].source)
      let g = entries[i].group
      if g notin byGroup:
        byGroup[g] = @[]
        groupNames.add g
      byGroup[g].add inst.items.high
    groupNames.sort()
    for g in groupNames: inst.current.add byGroup[g]
    inst.k = defaultGroupCount(inst.items.len, inst.capacity)
    result.add inst

proc commitModules*(graph: NimImportGraph;
                    changedFiles: openArray[seq[string]]): seq[ModuleSet] =
  ## Each commit's changed files as modules of the graph; files that are not
  ## modules (non-Nim, deleted since) are dropped: they change no closure.
  for files in changedFiles:
    var s: ModuleSet
    for f in files:
      if f in graph.table.index: s.add int32(graph.table.index[f])
    s.normalized()
    result.add s

proc layoutGroupName(inst: GroupInstance; j: int): string =
  groupTag(inst.key, isPrefixKey(inst.name)) & "_c" &
    align($(j + 1), 2, '0')

proc recipeText*(groups: openArray[LayoutGroup]; recipeFile: string): string =
  ## The named-group entries for ``repro_test_groups.nim`` (Test-Binary-
  ## Grouping M5), for the user to write.
  result = "# " & recipeFile & ": add to reprobuildNamedTestGroups, then " &
    "regenerate the test table (just regen-suite-artifacts)\n"
  for g in groups:
    result.add "NamedTestGroup(name: \"" & g.name & "\", members: @[\n"
    for i, m in g.members:
      result.add "  \"" & m & "\"" & (if i < g.members.high: ",\n" else: "]),\n")

type
  InstanceAnswer = object
    inst: GroupInstance
    res: SearchResult
    cost: GroupingCost
    samples: seq[float]
    k, capacity: int

  Candidate = object
    variant: int
    capacityScale: float
    answers: seq[InstanceAnswer]
    cold, incr, maxBin: float
    samples: seq[float]
    feasible: bool

proc qualityOf(c: Candidate): (Quality, float) =
  ## The weakest quality over the candidate's instances, and the largest gap.
  result = (qOptimal, 0.0)
  for a in c.answers:
    if a.res.quality < result[0]: result[0] = a.res.quality
    if not a.res.gap.isNaN: result[1] = max(result[1], a.res.gap)
  if result[0] == qHeuristic: result[1] = NaN

proc objectiveValue(o: Objective; c: Candidate): float =
  o.cold * c.cold + o.incremental * (if c.incr.isNaN: 0.0 else: c.incr)

proc dominates(a, b: Candidate): bool =
  let ai = if a.incr.isNaN: 0.0 else: a.incr
  let bi = if b.incr.isNaN: 0.0 else: b.incr
  a.cold <= b.cold and ai <= bi and a.maxBin <= b.maxBin and
    (a.cold < b.cold or ai < bi or a.maxBin < b.maxBin)

proc sumSamples(parts: seq[seq[float]]): seq[float] =
  for p in parts:
    if result.len == 0: result = newSeq[float](p.len)
    for i, x in p: result[i] += x

proc testGroupsEnvelope*(entries: openArray[TestEntry];
                         graph: NimImportGraph;
                         commits: seq[ModuleSet];
                         opts: SearchOptions): Envelope =
  ## T10 ``--kind=test-groups``. ``commits``: the history window's changed
  ## modules, newest first (may be empty: incremental is then missing).
  result.tool = "partition-candidates"
  result.extra.add ("kind", %"test-groups")
  result.extra.add ("unit", %"closure-source-bytes")
  result.extra.add ("objective", %($opts.objective))
  let ctx = CostContext(table: graph.table, commits: commits)
  let instances = buildInstances(entries, graph, opts)
  var missing: seq[string]
  for inst in instances:
    for i, c in inst.closures:
      if c.len == 0: missing.add inst.items[i]
  if missing.len > 0:
    result.gaps.add $missing.len & " test source(s) not in the import " &
      "graph (closure unknown, weighed 0): " & missing[0 ..< min(5,
      missing.len)].join(", ")
  if commits.len == 0:
    result.gaps.add "no history window: incremental cost per commit is " &
      "missing"
  result.gaps.add "costs are closure source bytes (the fallback cost); " &
    "recorded compile costs need T9 (BLO-M4)"
  result.gaps.add "test wall time is not modelled (needs per-case " &
    "durations, T9)"
  if not opts.budgetStorage.isNaN or not opts.budgetRss.isNaN:
    result.gaps.add "budgets are compared with modelled storage (summed " &
      "closure bytes) and peak RSS (largest closure bytes)"
  if opts.optimizer.len == 0:
    result.gaps.add "reprobuild-optimizer is not installed: answers are " &
      "heuristic (greedy-fm)"
  if instances.len == 0:
    result.extra.add ("candidates", newJArray())
    result.settleStatus()
    return
  # Current grouping.
  var curCold, curIncr, curMax = 0.0
  var curSamples: seq[seq[float]]
  for inst in instances:
    let c = evaluate(inst, ctx, inst.current)
    curCold += c.cold
    curMax = max(curMax, c.maxBinary)
    if commits.len > 0:
      curIncr += c.incremental
      curSamples.add incrementalSamples(inst, ctx, inst.current)
  if commits.len == 0: curIncr = NaN
  # Variants: the default capacity, then smaller groups.
  let scales = [1.0, 0.75, 0.5, 1.0 / 3.0]
  var cands: seq[Candidate]
  var seenCaps = initHashSet[seq[int]]()
  for vi, scale in scales:
    var cand = Candidate(variant: vi, capacityScale: scale)
    var caps: seq[int]
    for inst in instances:
      caps.add max(2, int(ceil(float(inst.capacity) * scale)))
    if caps in seenCaps: continue
    seenCaps.incl caps
    var parts: seq[seq[float]]
    for ii, inst in instances:
      let cap = caps[ii]
      let k = defaultGroupCount(inst.items.len, cap)
      # The exact backend runs for the default variant only: it is the
      # recommendation; the other variants show the trade-off.
      let res = searchInstance(inst, ctx, opts.objective, k, cap,
        (if vi == 0: opts.optimizer else: ""), opts.timeLimitS, opts.workers)
      let cost = evaluate(inst, ctx, res.groups)
      var a = InstanceAnswer(inst: inst, res: res, cost: cost, k: k,
        capacity: cap)
      if commits.len > 0:
        a.samples = incrementalSamples(inst, ctx, res.groups)
        parts.add a.samples
      cand.cold += cost.cold
      cand.maxBin = max(cand.maxBin, cost.maxBinary)
      if commits.len > 0: cand.incr += cost.incremental
      cand.answers.add a
    if commits.len == 0: cand.incr = NaN
    cand.samples = sumSamples(parts)
    cand.feasible =
      (opts.budgetStorage.isNaN or cand.cold <= opts.budgetStorage) and
      (opts.budgetRss.isNaN or cand.maxBin <= opts.budgetRss)
    cands.add cand
  var feasible = cands.filterIt(it.feasible)
  if feasible.len == 0:
    var minStorage = Inf
    var minRss = Inf
    for c in cands:
      minStorage = min(minStorage, c.cold)
      minRss = min(minRss, c.maxBin)
    var why: seq[string]
    if not opts.budgetStorage.isNaN:
      why.add "budget-storage " & $int64(opts.budgetStorage) &
        " (smallest found " & $int64(minStorage) & ")"
    if not opts.budgetRss.isNaN:
      why.add "budget-rss " & $int64(opts.budgetRss) &
        " (smallest found " & $int64(minRss) & ")"
    result.extra.add ("feasible", %false)
    result.extra.add ("candidates", newJArray())
    result.findings.add Finding(id: "test-groups-budget-infeasible",
      kind: "budget-infeasible", confidence: 1.0,
      subjects: instances.mapIt(it.name),
      evidence: %*{"budgets": why},
      estimatedImpact: newJObject(),
      caveats: @["budgets are compared with closure-byte proxies until T9"],
      next: @["repro graph --view=partition-candidates --kind=test-groups " &
        "--format=json (without budgets) to see the achievable front"],
      recipeChange: "")
    result.gaps.add "infeasible: no candidate meets " & why.join(" and ")
    result.status = esOk
    return
  # Pareto filter, then order by the objective (the default variant first on
  # ties), then keep the top K.
  var front: seq[Candidate]
  for c in feasible:
    var dominated = false
    for d in feasible:
      if dominates(d, c):
        dominated = true
        break
    if not dominated: front.add c
  front.sort(proc (a, b: Candidate): int =
    let d = cmp(objectiveValue(opts.objective, a),
      objectiveValue(opts.objective, b))
    if d != 0: d else: cmp(a.variant, b.variant))
  if opts.top > 0 and front.len > opts.top: front.setLen(opts.top)
  var candArr = newJArray()
  let curIncrEst = bootstrapMean(sumSamples(curSamples))
  for rank, c in front:
    let (quality, gap) = qualityOf(c)
    var backends: seq[string]
    var membership = newJArray()
    var layoutGroups: seq[LayoutGroup]
    for a in c.answers:
      if a.res.backend notin backends: backends.add a.res.backend
      var sortedGroups: seq[seq[string]]
      for g in a.res.groups:
        var ms = g.mapIt(a.inst.items[it])
        ms.sort()
        sortedGroups.add ms
      sortedGroups.sort(proc (x, y: seq[string]): int = cmp(x[0], y[0]))
      for j, ms in sortedGroups:
        let name = layoutGroupName(a.inst, j)
        layoutGroups.add LayoutGroup(name: name, members: ms)
        membership.add %*{"instance": a.inst.name, "name": name,
          "stem": namedGroupStem(name), "members": ms}
      let qa = a.res
      result.rows.add %*{"candidate": rank + 1, "instance": a.inst.name,
        "tests": a.inst.items.len, "capacity": a.capacity, "k": a.k,
        "groups": a.cost.groups, "current_groups": a.inst.current.len,
        "backend": qa.backend, "quality": $qa.quality,
        "gap": (if qa.gap.isNaN: newJNull() else: %(round(qa.gap * 10000.0) /
          10000.0)),
        "bound": (if qa.bound.isNaN: newJNull() else: %int64(qa.bound)),
        "current_cold": measuredJson(evaluate(a.inst, ctx,
          a.inst.current).cold, bModelled),
        "cold": toJson(exact(a.cost.cold)),
        "incremental": (if commits.len > 0:
          toJson(bootstrapMean(a.samples)) else: newJNull()),
        "max_binary": toJson(exact(a.cost.maxBinary)),
        "note": qa.note}
    var layoutJson = newJArray()
    for g in layoutGroups:
      layoutJson.add %*{"name": g.name, "members": g.members}
    let incrEst = bootstrapMean(c.samples)
    proc delta(newV, oldV: float): JsonNode =
      if newV.isNaN or oldV.isNaN: newJNull()
      else: toJson(exact(newV - oldV))
    var deltaIncr = newJNull()
    if commits.len > 0:
      var diffs: seq[float]
      let cs = sumSamples(curSamples)
      for i in 0 ..< c.samples.len: diffs.add c.samples[i] - cs[i]
      deltaIncr = toJson(bootstrapMean(diffs))
    let recipe = recipeText(layoutGroups, opts.recipeFile)
    candArr.add %*{"rank": rank + 1, "capacity_scale": c.capacityScale,
      "backend": backends.join(","), "quality": $quality,
      "gap": (if gap.isNaN: newJNull() else: %(round(gap * 10000.0) /
        10000.0)),
      "predicted": {"storage": toJson(exact(c.cold)),
        "cold_build": toJson(exact(c.cold)),
        "incremental_per_commit": (if commits.len > 0: toJson(incrEst)
                                   else: newJNull()),
        "test_wall_time": newJNull(),
        "peak_rss": toJson(exact(c.maxBin))},
      "current": {"storage": measuredJson(curCold, bModelled),
        "cold_build": measuredJson(curCold, bModelled),
        "incremental_per_commit": (if commits.len > 0: toJson(curIncrEst)
                                   else: newJNull()),
        "peak_rss": measuredJson(curMax, bModelled)},
      "delta": {"storage": delta(c.cold, curCold),
        "cold_build": delta(c.cold, curCold),
        "incremental_per_commit": deltaIncr,
        "test_wall_time": newJNull(),
        "peak_rss": delta(c.maxBin, curMax)},
      "membership": membership,
      "layout": {"kind": "test-groups", "schema": 1, "groups": layoutJson},
      "recipe_change": recipe}
    if rank == 0:
      result.findings.add Finding(id: "test-groups-candidate-1",
        kind: "test-grouping", confidence: (if quality == qOptimal: 0.9
                                            else: 0.7),
        subjects: c.answers.mapIt(it.inst.name),
        evidence: %*{"cold_current": curCold, "cold_candidate": c.cold,
          "incremental_current": (if curIncr.isNaN: newJNull()
                                  else: %curIncr),
          "incremental_candidate": (if c.incr.isNaN: newJNull()
                                    else: %c.incr),
          "window_commits": commits.len},
        estimatedImpact: %*{"cold_build_delta": c.cold - curCold,
          "incremental_per_commit_delta": (if c.incr.isNaN: newJNull()
            else: %(c.incr - curIncr))},
        caveats: @["costs are closure source bytes, not measured CPU",
          "a group compile error fails the whole group (the single-compile " &
            "fallback still applies)"],
        next: @["repro stats replay --layout=<this candidate's layout>",
          "repro test, then compare with repro stats snapshot/compare"],
        recipeChange: recipe)
  result.extra.add ("feasible", %true)
  result.extra.add ("candidates", candArr)
  result.settleStatus()

proc renderTestGroupsText*(env: Envelope): string =
  result = renderEnvelopeText(env,
    ["cand", "instance", "tests", "k", "groups", "backend", "quality",
     "current cold", "cold", "incremental", "max binary"],
    ["candidate", "instance", "tests", "k", "groups", "backend", "quality",
     "current_cold", "cold", "incremental", "max_binary"])

# ---------------------------------------------------------------------------
# Layout files and the test-group replay (T6 --layout).
# ---------------------------------------------------------------------------

proc parseLayout*(node: JsonNode; candidate = 1): seq[LayoutGroup] =
  ## A layout: ``{"kind": "test-groups", "groups": [{name, members}]}``, or a
  ## T10 envelope (its ``candidates[candidate-1].layout``).
  var n = node
  if n.hasKey("candidates"):
    let cs = n["candidates"]
    if cs.len < candidate:
      raise newException(ValueError, "the layout file holds " & $cs.len &
        " candidate(s); candidate " & $candidate & " asked for")
    n = cs[candidate - 1]["layout"]
  if n{"kind"}.getStr("test-groups") != "test-groups":
    raise newException(ValueError, "layout kind " & n{"kind"}.getStr() &
      " is not test-groups")
  for g in n{"groups"}.getElems():
    var lg = LayoutGroup(name: g{"name"}.getStr())
    for m in g{"members"}.getElems(): lg.members.add m.getStr()
    result.add lg

proc groupingOf*(entries: openArray[TestEntry];
                 layout: openArray[LayoutGroup]): OrderedTable[string, seq[string]] =
  ## binary stem -> member sources. Without a layout: the table's groups.
  ## With one: every source the layout names is in its layout group; every
  ## other grouped source stays in its current group (minus moved members).
  var moved = initTable[string, string]()
  for g in layout:
    for m in g.members: moved[m] = namedGroupStem(g.name)
  var tmp = initTable[string, seq[string]]()
  var stems: seq[string]
  for e in entries:
    let stem =
      if e.source in moved: moved[e.source]
      elif e.group.len > 0: e.group
      else: ""
    if stem.len == 0: continue
    if stem notin tmp:
      tmp[stem] = @[]
      stems.add stem
    tmp[stem].add e.source
  stems.sort()
  result = initOrderedTable[string, seq[string]]()
  for s in stems: result[s] = tmp[s]

proc layoutReplayRows*(graph: NimImportGraph; baseline,
                       layout: OrderedTable[string, seq[string]];
                       commits: openArray[(string, string, ModuleSet)]):
    tuple[rows: seq[JsonNode]; base, alt: seq[float]] =
  ## Per commit (sha, date, changed modules): which group binaries each
  ## grouping rebuilds and what that costs.
  proc unions(gs: OrderedTable[string, seq[string]]):
      seq[(string, ModuleSet, float)] =
    for stem, members in gs:
      var u: ModuleSet
      for m in members: u = unionOf(u, closureOf(graph, m))
      result.add (stem, u, float(weight(graph.table, u)))
  let bu = unions(baseline)
  let lu = unions(layout)
  proc touches(u, c: ModuleSet): bool =
    var i, j = 0
    while i < u.len and j < c.len:
      if u[i] < c[j]: inc i
      elif c[j] < u[i]: inc j
      else: return true
  for (sha, date, changed) in commits:
    var bs, ls: seq[string]
    var bc, lc = 0.0
    for (stem, u, w) in bu:
      if touches(u, changed):
        bs.add stem
        bc += w
    for (stem, u, w) in lu:
      if touches(u, changed):
        ls.add stem
        lc += w
    result.base.add bc
    result.alt.add lc
    result.rows.add %*{"commit": sha, "date": date,
      "changed_modules": changed.len,
      "baseline_binaries": bs.len, "baseline_cost": measuredJson(bc,
        bModelled),
      "layout_binaries": ls.len, "layout_cost": measuredJson(lc, bModelled),
      "baseline_rebuilt": bs, "layout_rebuilt": ls}
