## repro_layout_analysis/churn — T5: what changes often, and what changes
## with it.
##
## ``spec/Build-Layout-Analysis-And-Search.md`` T5. From git, over a window:
## per file, module and target, the number of commits touching it and its
## share of all changes; the co-change matrix aggregated to targets (how
## often two targets change in the same commit, Zimmermann et al. 2004:
## support and confidence of the association); and its trend.
##
## Levels:
##
## * ``file`` — a repo-relative path.
## * ``module`` — the directory holding the file (the unit a test or library
##   imports as a whole in most layouts).
## * ``target`` — the package the file belongs to: its nearest ancestor
##   directory that is a package root (``targetOf``; the CLI passes the
##   directories holding a recipe or package manifest). Files under no root
##   belong to their top-level directory.
##
## Trend: the window is split at its middle commit, and the newer half's
## count is compared with the older half's: ``rising`` above 1.5x,
## ``falling`` below 1/1.5, ``steady`` between, and ``new`` when the older
## half has none (the ratio is then unknown, not infinite).
##
## Co-change ignores commits that touch more than ``maxCoChangeFiles`` files
## (a mass rename or reformat says nothing about coupling), and says how many
## it ignored. Pure: the history is an argument.

import std/[algorithm, json, math, sequtils, sets, strutils, tables]

import ./envelope
import ./history

type
  ChurnOptions* = object
    pathPrefix*: string
      ## Only rows whose path (file, module or target) is under this prefix.
      ## Shares stay relative to every commit in the window.
    top*: int
      ## Rows per level (most-changed first); 0 = all.
    maxCoChangeFiles*: int
      ## Commits with more changed files are left out of co-change.
    minTogether*: int
      ## Co-change pairs seen fewer times are not reported.

  TargetResolver* = proc (path: string): string {.closure.}

proc defaultChurnOptions*(): ChurnOptions =
  ChurnOptions(top: 50, maxCoChangeFiles: 200, minTogether: 2)

proc moduleOf*(path: string): string =
  let slash = path.rfind('/')
  if slash < 0: "." else: path[0 ..< slash]

proc packageRootResolver*(roots: openArray[string]): TargetResolver =
  ## ``targetOf`` for a set of package-root directories (repo-relative,
  ## forward slashes, "" or "." for the repository root): the deepest root
  ## that is an ancestor of the path; else the path's top-level directory.
  var rootSet = initHashSet[string]()
  for r in roots:
    let n = r.strip(chars = {'/'})
    if n.len > 0 and n != ".": rootSet.incl n
  result = proc (path: string): string =
    var dir = moduleOf(path)
    while dir.len > 0 and dir != ".":
      if dir in rootSet: return dir
      let slash = dir.rfind('/')
      if slash < 0: break
      dir = dir[0 ..< slash]
    let first = path.find('/')
    if first < 0: "." else: path[0 ..< first]

proc underPrefix(path, prefix: string): bool =
  if prefix.len == 0: return true
  let p = prefix.strip(leading = false, chars = {'/'})
  path == p or path.startsWith(p & "/")

proc trendJson(older, newer: int): JsonNode =
  let ratio = if older == 0: NaN else: float(newer) / float(older)
  let label =
    if older == 0 and newer == 0: "none"
    elif older == 0: "new"
    elif ratio > 1.5: "rising"
    elif ratio < 1.0 / 1.5: "falling"
    else: "steady"
  %*{"older_half": older, "newer_half": newer,
     "ratio": (if ratio.isNaN: newJNull()
               else: %(round(ratio * 1000.0) / 1000.0)),
     "label": label}

proc churnEnvelope*(history: openArray[CommitChange];
                    targetOf: TargetResolver;
                    opts = defaultChurnOptions()): Envelope =
  ## T5 over ``history`` (newest first). ``rows`` hold, in order, the file,
  ## module and target levels (each most-changed first, ties by path) and the
  ## target co-change pairs (most frequent first).
  result.tool = "churn"
  result.window = windowOf(history)
  let total = history.len
  if total == 0:
    result.settleStatus()
    return
  let half = total div 2
    # newest-first: indices < half are the newer half
  type Counts = object
    total, older, newer: int
  var levels: array[3, Table[string, Counts]]
  var coChange = initTable[(string, string), int]()
  var targetCommits = initTable[string, int]()
  var skippedLarge = 0
  for ci, commit in history:
    var seen: array[3, HashSet[string]]
    for f in commit.files:
      seen[0].incl f
      seen[1].incl moduleOf(f)
      seen[2].incl targetOf(f)
    for lvl in 0 .. 2:
      for key in seen[lvl]:
        var c = levels[lvl].getOrDefault(key)
        inc c.total
        if ci < half: inc c.newer else: inc c.older
        levels[lvl][key] = c
    for t in seen[2]:
      targetCommits[t] = targetCommits.getOrDefault(t) + 1
    if commit.files.len > opts.maxCoChangeFiles:
      inc skippedLarge
      continue
    var ts = toSeq(seen[2])
    ts.sort()
    for i in 0 ..< ts.len:
      for j in i + 1 ..< ts.len:
        let k = (ts[i], ts[j])
        coChange[k] = coChange.getOrDefault(k) + 1
  const levelNames = ["file", "module", "target"]
  for lvl in 0 .. 2:
    var keys: seq[string]
    for k in levels[lvl].keys:
      if underPrefix(k, opts.pathPrefix): keys.add k
    keys.sort(proc (a, b: string): int =
      let d = levels[lvl][b].total - levels[lvl][a].total
      if d != 0: d else: cmp(a, b))
    if opts.top > 0 and keys.len > opts.top: keys.setLen(opts.top)
    for k in keys:
      let c = levels[lvl][k]
      result.rows.add %*{"level": levelNames[lvl], "path": k,
        "commits": measuredJson(float(c.total), bObserved),
        "share": round(float(c.total) / float(total) * 10000.0) / 10000.0,
        "trend": trendJson(c.older, c.newer)}
  var pairs: seq[((string, string), int)]
  for k, v in coChange:
    if v >= opts.minTogether and
        (underPrefix(k[0], opts.pathPrefix) or
         underPrefix(k[1], opts.pathPrefix)):
      pairs.add (k, v)
  pairs.sort(proc (a, b: ((string, string), int)): int =
    let d = b[1] - a[1]
    if d != 0: d else: cmp(a[0], b[0]))
  if opts.top > 0 and pairs.len > opts.top: pairs.setLen(opts.top)
  let considered = total - skippedLarge
  for (k, v) in pairs:
    let ca = targetCommits[k[0]]
    let cb = targetCommits[k[1]]
    result.rows.add %*{"level": "cochange", "path": k[0] & " + " & k[1],
      "a": k[0], "b": k[1],
      "commits": measuredJson(float(v), bObserved),
      "share": round(float(v) / float(max(considered, 1)) * 10000.0) / 10000.0,
      "confidence_a_to_b": round(float(v) / float(ca) * 10000.0) / 10000.0,
      "confidence_b_to_a": round(float(v) / float(cb) * 10000.0) / 10000.0}
  if skippedLarge > 0:
    result.gaps.add $skippedLarge & " commit(s) touching more than " &
      $opts.maxCoChangeFiles & " files left out of co-change"
  result.settleStatus()
  # The gap above is a note on co-change, not missing input: a window whose
  # every row is present is still complete.
  if result.status == esPartial and skippedLarge > 0 and
      result.gaps.len == 1:
    result.status = esOk

proc renderChurnText*(env: Envelope): string =
  var flat = env
  flat.rows = @[]
  for row in env.rows:
    var r = row.copy()
    r["trend_label"] = %(row{"trend"}{"label"}.getStr("-"))
    flat.rows.add r
  renderEnvelopeText(flat, ["level", "path", "commits", "share", "trend"],
    ["level", "path", "commits", "share", "trend_label"])
