## repro_layout_analysis/testgroups — T10 ``--kind=test-groups``: which tests
## share a binary, and what a grouping costs.
##
## ``spec/Build-Layout-Analysis-And-Search.md`` T10, § Algorithms, § The
## optimizer package (D3). The research is
## ``Research/2026-12-15-Multidimensional-Build-Link-Storage-Optimization``
## (``evalgroups.py``, ``cpsat.py``, ``pareto.py``).
##
## THE COST MODEL. A group binary compiles the union of its members' import
## closures once, so
##
## * cold(grouping)        = Σ_g W(U_g)
## * incremental(grouping) = mean over commits c of Σ_{g : U_g ∩ changed_c ≠ ∅} W(U_g)
##                         = Σ_g W(U_g) · f(U_g),  f = share of commits touching U_g
## * max binary            = max_g W(U_g)   (the largest compile: peak RSS grows with it)
##
## where W is the closure weight: bytes of repository source, the fallback
## cost of the research until recorded compile costs (T9, BLO-M4) replace it.
## Minimising cold is balanced hypergraph partitioning under the connectivity
## (``km1``) metric, exactly (research Theorem 1).
##
## THE SEARCH. Per compile-option key (tests may share a binary only within
## one), with the key's group capacity G and at most k = ⌈N / G⌉ groups (the
## count sorted chunks use, so the comparison is at equal binary count):
##
## * ``greedy-fm`` (built in, D3): items by descending closure weight, each
##   placed where it raises the objective least; then FM-style refinement,
##   single moves between groups while any move lowers the objective. The
##   answer is labelled ``heuristic``.
## * ``cp-sat`` (``reprobuild-optimizer``, out of process, when installed):
##   the exact model of ``cpsat.py`` (assignment and module-presence
##   variables, capacity, symmetry breaking, minimise Σ W·y), seeded with the
##   greedy answer, bounded by a wall budget. ``optimal`` when proven, else
##   ``bounded`` with the gap to the proven lower bound. Only the cold
##   objective is solved exactly; any other objective refines the exact
##   answer with FM and is ``heuristic``.
##
## Deterministic: the same instance, options and history give the same
## answer (no clock, fixed-seed bootstrap, stable tie-breaks).

import std/[algorithm, json, math, os, osproc, sequtils, streams, strutils,
  tables]

import repro_core/[ambient_execution, process_streams]

import ./envelope
import ./closures

type
  Objective* = object
    cold*: float
    incremental*: float

  GroupInstance* = object
    ## One compile-option key's grouping problem.
    name*: string
      ## ``t_group_<tag>`` (``inventory.instanceName``).
    key*: string
    items*: seq[string]
      ## Sources, sorted.
    closures*: seq[ModuleSet]
    capacity*: int
    k*: int
      ## Maximum number of groups.
    current*: seq[seq[int]]
      ## The grouping the tree has now (indices into ``items``).

  CostContext* = object
    ## What the cost model reads besides the grouping.
    table*: ModuleTable
    commits*: seq[ModuleSet]
      ## Each history commit's changed modules (indices into ``table``).

  GroupingCost* = object
    cold*: float
    incremental*: float
    maxBinary*: float
    groups*: int

  Quality* = enum
    qHeuristic = "heuristic"
    qBounded = "bounded"
    qOptimal = "optimal"

  SearchResult* = object
    groups*: seq[seq[int]]
    backend*: string
    quality*: Quality
    gap*: float
      ## (objective − lower bound) / objective for ``bounded``; NaN otherwise.
    bound*: float
      ## The proven lower bound on cold, when the exact backend ran; NaN else.
    note*: string
      ## Why the exact backend did not answer, when it did not.

proc parseObjective*(text: string): Objective =
  ## ``cold`` (default), ``incremental``, or ``cold=W,incremental=W``.
  let t = text.strip().toLowerAscii()
  if t.len == 0 or t == "cold": return Objective(cold: 1.0)
  if t in ["incremental", "incr"]: return Objective(incremental: 1.0)
  for part in t.split(','):
    let kv = part.split('=')
    if kv.len != 2:
      raise newException(ValueError, "--objective: expected cold, " &
        "incremental or cold=W,incremental=W; got '" & text & "'")
    let w = parseFloat(kv[1].strip())
    if w < 0: raise newException(ValueError, "--objective weights are >= 0")
    case kv[0].strip()
    of "cold": result.cold = w
    of "incremental", "incr": result.incremental = w
    else:
      raise newException(ValueError, "--objective: unknown term '" &
        kv[0] & "' (cold, incremental)")
  if result.cold == 0 and result.incremental == 0:
    raise newException(ValueError, "--objective: all weights are zero")

proc isColdOnly*(o: Objective): bool = o.incremental == 0 and o.cold > 0

proc `$`*(o: Objective): string =
  "cold=" & $o.cold & ",incremental=" & $o.incremental

# ---------------------------------------------------------------------------
# Evaluation.
# ---------------------------------------------------------------------------

proc unionOfGroup(inst: GroupInstance; g: seq[int]): ModuleSet =
  for i in g: result = unionOf(result, inst.closures[i])

proc touches(u: ModuleSet; changed: ModuleSet): bool =
  var i, j = 0
  while i < u.len and j < changed.len:
    if u[i] < changed[j]: inc i
    elif changed[j] < u[i]: inc j
    else: return true
  false

proc evaluate*(inst: GroupInstance; ctx: CostContext;
               groups: seq[seq[int]]): GroupingCost =
  var unions: seq[ModuleSet]
  var ws: seq[float]
  for g in groups:
    if g.len == 0: continue
    let u = inst.unionOfGroup(g)
    unions.add u
    ws.add float(weight(ctx.table, u))
  result.groups = unions.len
  for w in ws:
    result.cold += w
    result.maxBinary = max(result.maxBinary, w)
  if ctx.commits.len > 0:
    var total = 0.0
    for c in ctx.commits:
      for gi, u in unions:
        if touches(u, c): total += ws[gi]
    result.incremental = total / float(ctx.commits.len)
  else:
    result.incremental = NaN

proc incrementalSamples*(inst: GroupInstance; ctx: CostContext;
                         groups: seq[seq[int]]): seq[float] =
  ## Per-commit incremental cost (one value per history commit).
  var unions: seq[ModuleSet]
  var ws: seq[float]
  for g in groups:
    if g.len == 0: continue
    let u = inst.unionOfGroup(g)
    unions.add u
    ws.add float(weight(ctx.table, u))
  for c in ctx.commits:
    var s = 0.0
    for gi, u in unions:
      if touches(u, c): s += ws[gi]
    result.add s

proc bootstrapMean*(samples: openArray[float]; draws = 200;
                    seed = 0x5eed'u64): Estimate =
  ## p50 and 90% interval of the mean of ``samples``, by a fixed-seed
  ## bootstrap over the samples (commits). Deterministic.
  if samples.len == 0:
    return Estimate(p50: NaN, lo: NaN, hi: NaN, n: 0, basis: bModelled)
  var state = seed
  proc next(): uint64 =
    # splitmix64
    state += 0x9E3779B97F4A7C15'u64
    var z = state
    z = (z xor (z shr 30)) * 0xBF58476D1CE4E5B9'u64
    z = (z xor (z shr 27)) * 0x94D049BB133111EB'u64
    z xor (z shr 31)
  var means: seq[float]
  for _ in 0 ..< draws:
    var s = 0.0
    for _ in 0 ..< samples.len:
      s += samples[int(next() mod uint64(samples.len))]
    means.add s / float(samples.len)
  var mean = 0.0
  for x in samples: mean += x
  mean /= float(samples.len)
  result = estimateOf(means, bModelled)
  result.p50 = mean
  result.n = samples.len

# ---------------------------------------------------------------------------
# Baselines.
# ---------------------------------------------------------------------------

proc sortedChunks*(inst: GroupInstance; k: int): seq[seq[int]] =
  ## Today's planner for one key: the items in sorted source order, cut into
  ## ``k`` consecutive chunks whose sizes differ by at most one.
  let n = inst.items.len
  if n == 0 or k <= 0: return
  var order = toSeq(0 ..< n)
  order.sort(proc (a, b: int): int = cmp(inst.items[a], inst.items[b]))
  for j in 0 ..< k:
    let lo = (j * n) div k
    let hi = ((j + 1) * n) div k
    if hi > lo: result.add order[lo ..< hi]

proc defaultGroupCount*(n, capacity: int): int =
  if n <= 0 or capacity <= 0: 0 else: (n + capacity - 1) div capacity

# ---------------------------------------------------------------------------
# Greedy + FM refinement against the full objective.
# ---------------------------------------------------------------------------

type
  PartitionState = object
    ## Incremental bookkeeping of one grouping.
    cnt: seq[seq[int32]]      # group -> module -> members reaching it
    w: seq[float]             # group -> W(U_g)
    touch: seq[seq[int32]]    # group -> commit -> modules of U_g it changed
    touched: seq[int]         # group -> commits touching U_g
    size: seq[int]
    assign: seq[int]

  Moves = object
    commitsOf: seq[seq[int32]] # module -> commits changing it

proc groupCost(o: Objective; w: float; touched, nCommits: int): float =
  let f = if nCommits > 0: float(touched) / float(nCommits) else: 0.0
  w * (o.cold + o.incremental * f)

proc initState(inst: GroupInstance; ctx: CostContext; k: int): PartitionState =
  let m = ctx.table.names.len
  result.cnt = newSeqWith(k, newSeq[int32](m))
  result.w = newSeq[float](k)
  result.touch = newSeqWith(k, newSeq[int32](ctx.commits.len))
  result.touched = newSeq[int](k)
  result.size = newSeq[int](k)
  result.assign = newSeqWith(inst.items.len, -1)

proc moduleCommits(ctx: CostContext): Moves =
  result.commitsOf = newSeq[seq[int32]](ctx.table.names.len)
  for ci, c in ctx.commits:
    for mo in c: result.commitsOf[mo].add int32(ci)

proc addItem(s: var PartitionState; inst: GroupInstance; ctx: CostContext;
             mv: Moves; i, g: int) =
  for mo in inst.closures[i]:
    if s.cnt[g][mo] == 0:
      s.w[g] += float(ctx.table.bytes[mo])
      for c in mv.commitsOf[mo]:
        if s.touch[g][c] == 0: inc s.touched[g]
        inc s.touch[g][c]
    inc s.cnt[g][mo]
  inc s.size[g]
  s.assign[i] = g

proc removeItem(s: var PartitionState; inst: GroupInstance; ctx: CostContext;
                mv: Moves; i: int) =
  let g = s.assign[i]
  for mo in inst.closures[i]:
    dec s.cnt[g][mo]
    if s.cnt[g][mo] == 0:
      s.w[g] -= float(ctx.table.bytes[mo])
      for c in mv.commitsOf[mo]:
        dec s.touch[g][c]
        if s.touch[g][c] == 0: dec s.touched[g]
  dec s.size[g]
  s.assign[i] = -1

proc costWith(s: PartitionState; inst: GroupInstance; ctx: CostContext;
              mv: Moves; o: Objective; i, g: int; adding: bool;
              scratch: var seq[int32]): float =
  ## The cost of group ``g`` after adding (or removing) item ``i``, without
  ## changing the state. ``scratch`` is a per-commit buffer left zeroed.
  var w = s.w[g]
  var touched = s.touched[g]
  var dirty: seq[int32]
  for mo in inst.closures[i]:
    let present = s.cnt[g][mo]
    if adding and present == 0:
      w += float(ctx.table.bytes[mo])
      if o.incremental > 0:
        for c in mv.commitsOf[mo]:
          if s.touch[g][c] + scratch[c] == 0: inc touched
          if scratch[c] == 0: dirty.add c
          inc scratch[c]
    elif not adding and present == 1:
      w -= float(ctx.table.bytes[mo])
      if o.incremental > 0:
        for c in mv.commitsOf[mo]:
          if scratch[c] == 0: dirty.add c
          dec scratch[c]
          if s.touch[g][c] + scratch[c] == 0: dec touched
  for c in dirty: scratch[c] = 0
  if (adding and s.size[g] == 0) or (not adding and s.size[g] == 1):
    if not adding: return 0.0
  groupCost(o, w, touched, ctx.commits.len)

proc currentCost(s: PartitionState; ctx: CostContext; o: Objective;
                 g: int): float =
  if s.size[g] == 0: 0.0
  else: groupCost(o, s.w[g], s.touched[g], ctx.commits.len)

proc refine(s: var PartitionState; inst: GroupInstance; ctx: CostContext;
            mv: Moves; o: Objective; capacity: int; maxPasses = 8) =
  ## FM-style refinement: move single items between groups while a move
  ## lowers the objective by more than a byte; items in item order, target
  ## groups in group order, first improving move taken. Groups never exceed
  ## ``capacity``; a group may empty.
  var scratch = newSeq[int32](ctx.commits.len)
  let k = s.w.len
  for _ in 0 ..< maxPasses:
    var improved = false
    for i in 0 ..< inst.items.len:
      let a = s.assign[i]
      if a < 0 or s.size[a] <= 1: continue
      let before_a = s.currentCost(ctx, o, a)
      let after_a = s.costWith(inst, ctx, mv, o, i, a, false, scratch)
      var bestGain = 1.0
      var bestB = -1
      for b in 0 ..< k:
        if b == a or s.size[b] >= capacity: continue
        if s.size[b] == 0: continue
          # opening a group adds a binary; never cheaper on cold
        let before_b = s.currentCost(ctx, o, b)
        let after_b = s.costWith(inst, ctx, mv, o, i, b, true, scratch)
        let gain = (before_a + before_b) - (after_a + after_b)
        if gain > bestGain:
          bestGain = gain
          bestB = b
      if bestB >= 0:
        s.removeItem(inst, ctx, mv, i)
        s.addItem(inst, ctx, mv, i, bestB)
        improved = true
    if not improved: break

proc groupsOf(s: PartitionState): seq[seq[int]] =
  var gs = newSeq[seq[int]](s.w.len)
  for i, g in s.assign:
    if g >= 0: gs[g].add i
  for g in gs:
    if g.len > 0: result.add g

proc stateFrom(inst: GroupInstance; ctx: CostContext; mv: Moves;
               groups: seq[seq[int]]; k: int): PartitionState =
  result = initState(inst, ctx, max(k, groups.len))
  for gi, g in groups:
    for i in g: result.addItem(inst, ctx, mv, i, gi)

proc greedyFm*(inst: GroupInstance; ctx: CostContext; o: Objective;
               k, capacity: int; seed: seq[seq[int]] = @[]): seq[seq[int]] =
  ## The built-in search: greedy placement (or ``seed`` when given), then FM
  ## refinement. At most ``k`` groups of at most ``capacity`` members.
  let mv = moduleCommits(ctx)
  var s: PartitionState
  if seed.len > 0:
    s = stateFrom(inst, ctx, mv, seed, k)
  else:
    s = initState(inst, ctx, k)
    var weights = newSeq[int64](inst.items.len)
    for i in 0 ..< inst.items.len:
      weights[i] = weight(ctx.table, inst.closures[i])
    var order = toSeq(0 ..< inst.items.len)
    order.sort(proc (a, b: int): int =
      let d = cmp(weights[b], weights[a])
      if d != 0: d else: cmp(inst.items[a], inst.items[b]))
    var scratch = newSeq[int32](ctx.commits.len)
    for i in order:
      var best = -1
      var bestKey = (Inf, 0)
      for g in 0 ..< k:
        if s.size[g] >= capacity: continue
        let delta = s.costWith(inst, ctx, mv, o, i, g, true, scratch) -
          s.currentCost(ctx, o, g)
        let key = (delta, s.size[g])
        if best < 0 or key < bestKey:
          best = g
          bestKey = key
      if best < 0:
        raise newException(ValueError, "instance " & inst.name & ": " &
          $inst.items.len & " items do not fit " & $k & " groups of " &
          $capacity)
      s.addItem(inst, ctx, mv, i, best)
  s.refine(inst, ctx, mv, o, capacity)
  result = s.groupsOf()

# ---------------------------------------------------------------------------
# The optimizer package (D3): out of process, JSON over stdin and stdout.
# ---------------------------------------------------------------------------

const
  OptimizerExecutable* = "reprobuild-optimizer"
  OptimizerEnv* = "REPROBUILD_OPTIMIZER"
    ## A path to the optimizer executable, ahead of ``PATH``. Set to the
    ## empty string... is the same as unset; set to ``none`` to force the
    ## built-in backend.

proc findOptimizer*(): string =
  ## The optimizer executable: ``$REPROBUILD_OPTIMIZER`` when it names one,
  ## else ``reprobuild-optimizer`` on ``PATH``; "" when absent.
  let env = getEnv(OptimizerEnv)
  if env == "none": return ""
  if env.len > 0:
    return if fileExists(env): env else: ""
  # The optimizer is a separate, optional package the user installs; the
  # spec finds it on PATH (D3). Its answer changes the quality of a
  # recommendation, never a build, so it is outside every action identity.
  uncontrolledFindExe(OptimizerExecutable)

proc optimizerRequest*(inst: GroupInstance; ctx: CostContext; k,
                       capacity: int; hint: seq[seq[int]];
                       timeLimitS: float; workers: int): JsonNode =
  ## The ``test-groups`` request: modules renumbered densely over the
  ## instance's union, weights in bytes.
  var remap = initTable[int32, int]()
  var weights = newJArray()
  var items = newJArray()
  for c in inst.closures:
    var arr = newJArray()
    for mo in c:
      if mo notin remap:
        remap[mo] = remap.len
        weights.add %ctx.table.bytes[mo]
      arr.add %remap[mo]
    items.add arr
  var hintArr = newJArray()
  var hintOf = newSeqWith(inst.items.len, 0)
  for gi, g in hint:
    for i in g: hintOf[i] = gi
  for h in hintOf: hintArr.add %h
  %*{"schema": 1, "problem": "test-groups", "instance": inst.name,
     "k": k, "capacity": capacity, "weights": weights, "items": items,
     "hint": hintArr, "time_limit_s": timeLimitS, "workers": workers}

proc runOptimizer*(exe: string; request: JsonNode): JsonNode =
  ## Start the optimizer, write the request, read the answer. Raises on a
  ## failed process or an unreadable answer.
  # See findOptimizer: an analysis subprocess, not a build action.
  let p = uncontrolledStartProcess(exe, args = [], options = {})
  p.inputStream.write($request)
  p.inputStream.close()
  let output = drainStream(p.outputStream)
  let err = drainStream(p.errorStream)
  let code = p.waitForExit()
  p.close()
  if code != 0:
    raise newException(OSError, exe & " exited " & $code & ": " &
      err.strip())
  try:
    result = parseJson(output)
  except JsonParsingError:
    raise newException(OSError, exe & " answered no JSON: " &
      output[0 ..< min(200, output.len)])

proc searchInstance*(inst: GroupInstance; ctx: CostContext; o: Objective;
                     k, capacity: int; optimizer: string;
                     timeLimitS = 60.0; workers = 8): SearchResult =
  ## The best grouping this host can find for one instance: greedy + FM, then
  ## the exact backend when ``optimizer`` names one.
  let greedy = greedyFm(inst, ctx, o, k, capacity)
  result = SearchResult(groups: greedy, backend: "greedy-fm",
    quality: qHeuristic, gap: NaN, bound: NaN)
  if optimizer.len == 0 or inst.items.len < 2:
    return
  var answer: JsonNode
  try:
    answer = runOptimizer(optimizer, optimizerRequest(inst, ctx, k, capacity,
      greedy, timeLimitS, workers))
  except CatchableError as e:
    result.note = "optimizer failed, answered by greedy-fm: " & e.msg
    return
  let status = answer{"status"}.getStr()
  if status notin ["OPTIMAL", "FEASIBLE"]:
    result.note = "optimizer status " & status & ", answered by greedy-fm"
    return
  var groups = newSeq[seq[int]](k)
  let assignment = answer{"assignment"}
  if assignment.isNil or assignment.len != inst.items.len:
    result.note = "optimizer answer has no assignment; answered by greedy-fm"
    return
  for i, g in assignment.getElems():
    let gi = g.getInt()
    if gi < 0 or gi >= k:
      result.note = "optimizer assignment out of range; answered by greedy-fm"
      return
    groups[gi].add i
  var exactGroups: seq[seq[int]]
  for g in groups:
    if g.len > 0: exactGroups.add g
  let bound = answer{"bound"}.getFloat(NaN)
  let backend = answer{"backend"}.getStr("cp-sat")
  if o.isColdOnly:
    let exactCold = evaluate(inst, ctx, exactGroups).cold
    let greedyCold = evaluate(inst, ctx, greedy).cold
    if exactCold > greedyCold:
      # A time-limited solve can stop above its hint; keep the better one
      # and the proven bound.
      result.bound = bound
      result.quality = qBounded
      result.gap = if greedyCold > 0: (greedyCold - bound) / greedyCold
                   else: 0.0
      result.backend = "greedy-fm+" & backend
      return
    result.groups = exactGroups
    result.backend = backend
    result.bound = bound
    if status == "OPTIMAL":
      result.quality = qOptimal
      result.gap = 0.0
    else:
      result.quality = qBounded
      result.gap = if exactCold > 0: (exactCold - bound) / exactCold else: 0.0
  else:
    result.groups = greedyFm(inst, ctx, o, k, capacity, exactGroups)
    result.backend = backend & "+fm"
    result.note = "the exact backend solves the cold objective; the " &
      "objective " & $o & " was refined by FM from its answer"
