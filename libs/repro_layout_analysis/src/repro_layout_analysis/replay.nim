## repro_layout_analysis/replay — T6: what does a typical change make the
## build redo?
##
## ``spec/Build-Layout-Analysis-And-Search.md`` T6: "For each of the last N
## commits, the set of files it changed is pushed through the present
## invalidation map (declared inputs plus observed reads, closed downstream
## over the graph), and the invalidated actions are costed with T9. ...
## Files that did not exist at a replayed commit, and actions whose reads
## are unknown, are reported as gaps."
##
## The invalidation map is built by the caller from the present build graph
## (declared inputs, dependencies) and the local store's action records (the
## reads the monitor or a depfile observed); this module is the pure part.
## An action is redone by a commit when the commit changed a file the action
## reads, or when an action it depends on is redone.
##
## Costs: until T9 (BLO-M4) fits recorded durations, an action's cost is the
## fallback the research used, the bytes of the files it reads in the present
## tree (``unit`` says so). An action whose cost is unknown counts as missing,
## never as zero.

import std/[algorithm, json, math, sequtils, sets, tables]

import ./envelope
import ./history

type
  ReplayAction* = object
    id*: string
    declared*: seq[string]
      ## Declared inputs, repo-relative.
    observed*: seq[string]
      ## Observed reads from the action's newest store record, repo-relative.
    observedKnown*: bool
      ## Whether a store record was found. False: the reads are unknown and
      ## only the declared inputs invalidate the action.
    deps*: seq[string]
      ## Ids of the actions this one depends on.
    cost*: float
      ## NaN when unknown.

  InvalidationMap* = object
    actions*: seq[ReplayAction]
    byPath*: Table[string, seq[int]]
    dependents*: seq[seq[int]]

proc buildInvalidationMap*(actions: openArray[ReplayAction]):
    InvalidationMap =
  ## Actions sorted by id; every declared input and observed read maps to the
  ## actions that read it.
  result.actions = @actions
  result.actions.sort(proc (a, b: ReplayAction): int = cmp(a.id, b.id))
  var idx = initTable[string, int]()
  for i, a in result.actions: idx[a.id] = i
  result.dependents = newSeq[seq[int]](result.actions.len)
  for i, a in result.actions:
    var paths = initHashSet[string]()
    for p in a.declared: paths.incl p
    for p in a.observed: paths.incl p
    for p in paths:
      result.byPath.mgetOrPut(p, @[]).add i
    for d in a.deps:
      if d in idx: result.dependents[idx[d]].add i

proc invalidatedBy*(map: InvalidationMap; changed: openArray[string]):
    tuple[actions: seq[int]; responsible: seq[string]] =
  ## The actions ``changed`` makes the build redo, sorted by id, and the
  ## changed files that reach at least one action.
  var seen = initHashSet[int]()
  var queue: seq[int]
  var responsible: seq[string]
  for f in changed:
    let hits = map.byPath.getOrDefault(f)
    if hits.len > 0: responsible.add f
    for i in hits:
      if i notin seen:
        seen.incl i
        queue.add i
  var head = 0
  while head < queue.len:
    let cur = queue[head]
    inc head
    for d in map.dependents[cur]:
      if d notin seen:
        seen.incl d
        queue.add d
  result.actions = toSeq(seen.items)
  result.actions.sort(proc (a, b: int): int =
    cmp(map.actions[a].id, map.actions[b].id))
  responsible.sort()
  result.responsible = responsible

proc replayEnvelope*(map: InvalidationMap; history: openArray[CommitChange];
                     presentFiles: HashSet[string]; listLimit = 50):
    Envelope =
  ## T6 without a layout. ``rows``: one per commit (newest first), then a
  ## ``total`` row. ``actions`` (extra): every action redone at least once,
  ## with how many commits redid it and its cost, most often first.
  result.tool = "replay"
  result.window = windowOf(history)
  result.extra.add ("unit", %"input-bytes")
  var unknownReads = 0
  var unknownCost = 0
  for a in map.actions:
    if not a.observedKnown: inc unknownReads
    if a.cost.isNaN: inc unknownCost
  if unknownReads > 0:
    result.gaps.add $unknownReads & " action(s) have no store record: " &
      "their observed reads are unknown, replayed on declared inputs only"
  if unknownCost > 0:
    result.gaps.add $unknownCost & " action(s) have no cost"
  result.gaps.add "costs are the bytes each action reads (the fallback " &
    "cost); recorded durations need T9 (BLO-M4)"
  var perCommitCost: seq[float]
  var redoCount = initTable[int, int]()
  var notPresent = initHashSet[string]()
  var totalActions = 0
  var zeroCommits = 0
  for c in history:
    let (acts, responsible) = map.invalidatedBy(c.files)
    var cost = 0.0
    var costKnown = true
    for i in acts:
      redoCount[i] = redoCount.getOrDefault(i) + 1
      if map.actions[i].cost.isNaN: costKnown = false
      else: cost += map.actions[i].cost
    for f in c.files:
      if f notin presentFiles: notPresent.incl f
    totalActions += acts.len
    if acts.len == 0: inc zeroCommits
    perCommitCost.add cost
    var ids = newJArray()
    for j, i in acts:
      if listLimit > 0 and j >= listLimit: break
      ids.add %map.actions[i].id
    var resp = newJArray()
    for f in responsible: resp.add %f
    result.rows.add %*{"commit": c.sha, "date": c.date,
      "files_changed": c.files.len,
      "actions_redone": acts.len,
      "cost": (if costKnown: measuredJson(cost, bModelled)
               else: newJNull()),
      "redone": ids, "responsible_files": resp}
  if history.len > 0:
    var mean = 0.0
    for x in perCommitCost: mean += x
    mean /= float(perCommitCost.len)
    var sortedCosts = perCommitCost
    sortedCosts.sort()
    result.rows.add %*{"commit": "total", "date": "",
      "files_changed": newJNull(),
      "actions_redone": totalActions,
      "actions_redone_per_commit": round(float(totalActions) /
        float(history.len) * 1000.0) / 1000.0,
      "commits_redoing_nothing": zeroCommits,
      "cost": toJson(Estimate(p50: quantile(sortedCosts, 0.5),
        lo: quantile(sortedCosts, 0.05), hi: quantile(sortedCosts, 0.95),
        n: sortedCosts.len, basis: bModelled)),
      "cost_mean_per_commit": round(mean)}
  if notPresent.len > 0:
    result.gaps.add $notPresent.len & " changed path(s) are not in the " &
      "present tree (deleted or renamed since); they invalidate nothing here"
  var acts = toSeq(redoCount.keys)
  acts.sort(proc (a, b: int): int =
    let d = redoCount[b] - redoCount[a]
    if d != 0: d else: cmp(map.actions[a].id, map.actions[b].id))
  var arr = newJArray()
  for i in acts:
    arr.add %*{"id": map.actions[i].id, "commits": redoCount[i],
      "cost": (if map.actions[i].cost.isNaN: newJNull()
               else: %map.actions[i].cost)}
  result.extra.add ("actions", arr)
  result.settleStatus()

proc renderReplayText*(env: Envelope): string =
  renderEnvelopeText(env,
    ["commit", "date", "files", "actions redone", "cost"],
    ["commit", "date", "files_changed", "actions_redone", "cost"])
