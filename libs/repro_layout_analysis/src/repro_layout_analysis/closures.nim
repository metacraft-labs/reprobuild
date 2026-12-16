## repro_layout_analysis/closures — import closures, and T4: which entry
## points share most of their closures.
##
## ``spec/Build-Layout-Analysis-And-Search.md`` T4 and § The data ("Source
## import closures (Nim imports, C/C++ depfile includes, Rust crate graph)").
##
## A CLOSURE is a set of modules (files) with a byte weight each. Two sources
## of closures feed the same analysis:
##
## * Nim import closures, computed here from the text of the repository's
##   ``.nim`` files (``buildNimImportGraph``): every ``import`` / ``include``
##   / ``from`` that resolves to a repository-local module, followed
##   transitively. ``std/`` and unresolved imports are left out; they are a
##   constant shared by every entry, so they change no comparison. This is the
##   research's proxy (``closures.py``, E1) and the fallback cost when no
##   recorded compile cost exists: the weight of a closure is the bytes of
##   its repository source.
## * Observed reads: the declared inputs and the monitor-observed reads of an
##   action (other languages). The CLI builds those from the build graph and
##   the local store and hands them in as ``ClosureEntry`` values.
##
## T4 then reports, for a family of entries, each entry's nearest neighbour
## by byte-weighted Jaccard similarity (W(A ∩ B) / W(A ∪ B)) within its
## compile-option key, and the clusters the similarities imply (leader
## clustering at a threshold: an entry joins the cluster whose union it is
## most similar to, if that is at least the threshold).

import std/[algorithm, json, math, os, sequtils, sets, strutils, tables]

import ./envelope

type
  ModuleTable* = object
    ## The universe of modules a set of closures is drawn from.
    names*: seq[string]
    bytes*: seq[int64]
    index*: Table[string, int]

  ModuleSet* = seq[int32]
    ## Sorted, duplicate-free indices into a ``ModuleTable``.

  NimImportGraph* = object
    table*: ModuleTable
    deps*: seq[seq[int32]]

  ClosureEntry* = object
    id*: string
      ## The entry point: a test source, an executable, an action id.
    key*: string
      ## Entries may share a binary only within one key (the compile-option
      ## key for tests). "" when the family has a single key.
    closure*: ModuleSet

proc addModule*(t: var ModuleTable; name: string; bytes: int64): int =
  if name in t.index: return t.index[name]
  result = t.names.len
  t.names.add name
  t.bytes.add bytes
  t.index[name] = result

proc weight*(t: ModuleTable; s: ModuleSet): int64 =
  for m in s: result += t.bytes[m]

proc normalized*(s: var ModuleSet) =
  s.sort()
  var w = 0
  for r in 0 ..< s.len:
    if r == 0 or s[r] != s[r - 1]:
      s[w] = s[r]
      inc w
  s.setLen(w)

proc unionOf*(a, b: ModuleSet): ModuleSet =
  var i, j = 0
  while i < a.len or j < b.len:
    if j >= b.len or (i < a.len and a[i] < b[j]):
      result.add a[i]; inc i
    elif i >= a.len or b[j] < a[i]:
      result.add b[j]; inc j
    else:
      result.add a[i]; inc i; inc j

proc intersectionWeight*(t: ModuleTable; a, b: ModuleSet): int64 =
  var i, j = 0
  while i < a.len and j < b.len:
    if a[i] < b[j]: inc i
    elif b[j] < a[i]: inc j
    else:
      result += t.bytes[a[i]]; inc i; inc j

proc jaccard*(t: ModuleTable; a, b: ModuleSet): float =
  ## Byte-weighted Jaccard similarity; 0 for two empty closures' union 0.
  let inter = intersectionWeight(t, a, b)
  let uni = weight(t, a) + weight(t, b) - inter
  if uni <= 0: 0.0 else: float(inter) / float(uni)

# ---------------------------------------------------------------------------
# Nim import closures.
# ---------------------------------------------------------------------------

proc stripComment(line: string): string =
  ## Drop a ``#`` comment outside a string literal.
  var inStr = false
  for i, c in line:
    if c == '"': inStr = not inStr
    elif c == '#' and not inStr: return line[0 ..< i]
  line

proc splitTopLevel(spec: string): seq[string] =
  ## Split an import list at commas outside ``[...]``.
  var depth = 0
  var cur = ""
  for c in spec:
    case c
    of '[': inc depth; cur.add c
    of ']': dec depth; cur.add c
    of ',':
      if depth == 0:
        result.add cur
        cur = ""
      else: cur.add c
    else: cur.add c
  if cur.strip().len > 0: result.add cur

proc expandImportItem(item: string): seq[string] =
  ## ``a/[b, c]`` -> ``a/b``, ``a/c``; ``"x/y"`` -> ``x/y``; ``m as n`` -> ``m``;
  ## ``m except x`` -> ``m``.
  var t = item.strip()
  let exceptAt = t.find(" except ")
  if exceptAt >= 0: t = t[0 ..< exceptAt]
  let asAt = t.find(" as ")
  if asAt >= 0: t = t[0 ..< asAt]
  t = t.replace("\"", "").replace(" ", "").replace("\t", "")
  if t.len == 0: return
  let lb = t.find('[')
  if lb >= 0:
    let base = t[0 ..< lb]
    let rest = t[lb + 1 .. ^1].strip(chars = {']'})
    for r in rest.split(','):
      if r.len > 0: result.add base & r
  else:
    result.add t

proc parseNimImports*(text: string): seq[string] =
  ## The module names a Nim source imports or includes, as written (before
  ## resolution). Statements may continue over lines (a trailing comma or an
  ## open ``[``). Text inside triple-quoted strings is not code.
  var stmt = ""
  var inStmt = false
  var depth = 0
  var inTriple = false
  proc flush(stmt: string; res: var seq[string]) =
    var s = stmt.strip()
    var spec = ""
    if s.startsWith("from "):
      let imp = s.find(" import")
      spec = if imp > 0: s[5 ..< imp] else: s[5 .. ^1]
    elif s.startsWith("import "): spec = s[7 .. ^1]
    elif s.startsWith("include "): spec = s[8 .. ^1]
    else: return
    for item in splitTopLevel(spec):
      for m in expandImportItem(item):
        res.add m
  for raw in text.splitLines:
    if raw.count("\"\"\"") mod 2 == 1:
      inTriple = not inTriple
      continue
    if inTriple: continue
    let line = stripComment(raw)
    if inStmt:
      stmt.add " " & line.strip()
    else:
      let t = line.strip(trailing = false)
      # Only statements: ``import`` at any indentation (``when`` branches),
      # never a word inside an expression.
      if t.startsWith("import ") or t.startsWith("include ") or
          t.startsWith("from "):
        stmt = t
        inStmt = true
        depth = 0
      else:
        continue
    depth = stmt.count('[') - stmt.count(']')
    let tail = stmt.strip(leading = false)
    if depth > 0 or tail.endsWith(","):
      continue
    flush(stmt, result)
    stmt = ""
    inStmt = false
  if inStmt: flush(stmt, result)

type
  NimResolver = object
    files: HashSet[string]
    roots: seq[string]
    bySuffix: Table[string, seq[string]]

proc newNimResolver(files: openArray[string]): NimResolver =
  result.files = toHashSet(files)
  var rootSet = initHashSet[string]()
  for f in files:
    let parts = f[0 ..< f.len - 4].split('/')
    for i in 0 ..< parts.len:
      result.bySuffix.mgetOrPut(parts[i .. ^1].join("/"), @[]).add f
    let at = f.find("/src/")
    if at >= 0: rootSet.incl f[0 ..< at] & "/src"
    if f.startsWith("libs/"):
      let p = f.split('/')
      if p.len > 2: rootSet.incl p[0] & "/" & p[1]
  result.roots = @[""]
  var rs = toSeq(rootSet)
  rs.sort()
  result.roots.add rs

proc normJoin(dir, name: string): string =
  let joined = if dir.len == 0: name else: dir & "/" & name
  var parts: seq[string]
  for p in joined.split('/'):
    if p == "" or p == ".": continue
    if p == "..":
      if parts.len > 0: parts.setLen(parts.len - 1)
      continue
    parts.add p
  parts.join("/")

proc resolve(r: NimResolver; cur, name: string): string =
  var n = name
  if n.startsWith("std/"): return ""
  if n.startsWith("pkg/"): n = n[4 .. ^1]
  if n.endsWith(".nim"): n = n[0 ..< n.len - 4]
  let dir = block:
    let s = cur.rfind('/')
    if s < 0: "" else: cur[0 ..< s]
  let local = normJoin(dir, n) & ".nim"
  if local in r.files: return local
  for root in r.roots:
    let cand = normJoin(root, n) & ".nim"
    if cand in r.files: return cand
  let hits = r.bySuffix.getOrDefault(n.strip(chars = {'.', '/'}))
  if hits.len == 1: return hits[0]
  ""

proc buildNimImportGraph*(files: openArray[string];
                          bytesOf: proc (f: string): int64 {.closure.};
                          textOf: proc (f: string): string {.closure.}):
    NimImportGraph =
  ## The import graph over ``files`` (repo-relative ``.nim`` paths). Pure
  ## apart from the two readers, so a test can hand in a synthetic tree.
  var sorted = @files
  sorted.sort()
  for f in sorted:
    discard result.table.addModule(f, bytesOf(f))
  let r = newNimResolver(sorted)
  result.deps = newSeq[seq[int32]](sorted.len)
  for i, f in sorted:
    var ds: seq[int32]
    for name in parseNimImports(textOf(f)):
      let target = r.resolve(f, name)
      if target.len > 0 and target != f:
        ds.add int32(result.table.index[target])
    ds.normalized()
    result.deps[i] = ds

proc closureOf*(g: NimImportGraph; module: string): ModuleSet =
  ## The module and everything it reaches; empty when it is not in the graph.
  if module notin g.table.index: return
  let start = int32(g.table.index[module])
  var seen = initHashSet[int32]()
  var stack = @[start]
  seen.incl start
  while stack.len > 0:
    let x = stack.pop()
    result.add x
    for y in g.deps[x]:
      if y notin seen:
        seen.incl y
        stack.add y
  result.normalized()

proc repoNimFiles*(tracked: openArray[string]): seq[string] =
  ## The ``.nim`` files of a repository that can be imported by its tests:
  ## tracked, outside ``references/`` and ``build/`` (vendored snapshots and
  ## generated output).
  for f in tracked:
    if f.endsWith(".nim") and not f.startsWith("references/") and
        not f.startsWith("build/"):
      result.add f

proc nimImportGraphOf*(repoRoot: string; tracked: openArray[string]):
    NimImportGraph =
  ## ``buildNimImportGraph`` over the checkout at ``repoRoot``.
  let files = repoNimFiles(tracked)
  buildNimImportGraph(files,
    proc (f: string): int64 =
      try: getFileSize(repoRoot / f) except OSError: 0'i64,
    proc (f: string): string =
      try: readFile(repoRoot / f) except IOError, OSError: "")

# ---------------------------------------------------------------------------
# T4: closure overlap.
# ---------------------------------------------------------------------------

type
  OverlapOptions* = object
    threshold*: float
      ## Leader-clustering threshold on weighted Jaccard similarity.
    acrossKeys*: bool
      ## Compare entries of different keys too (they could not share a
      ## binary as they are; the similarity still shows a library they share).

proc defaultOverlapOptions*(): OverlapOptions =
  OverlapOptions(threshold: 0.5)

proc closureOverlapEnvelope*(table: ModuleTable;
                             entries: seq[ClosureEntry];
                             opts = defaultOverlapOptions();
                             kind = "tests"): Envelope =
  ## T4. ``rows``: one per entry (sorted by key, then id) with its closure
  ## weight, nearest neighbour and similarity, and cluster. ``clusters``
  ## (extra): each cluster's members, union weight and summed weight, and the
  ## bytes a shared binary would not compile twice (``shared_bytes`` = summed
  ## − union).
  result.tool = "closure-overlap"
  var order = newSeq[int](entries.len)
  for i in 0 ..< entries.len: order[i] = i
  order.sort(proc (a, b: int): int =
    let c = cmp(entries[a].key, entries[b].key)
    if c != 0: c else: cmp(entries[a].id, entries[b].id))
  var weights = newSeq[int64](entries.len)
  for i, e in entries: weights[i] = weight(table, e.closure)
  # Nearest neighbour.
  var nearest = newSeq[int](entries.len)
  var nearestSim = newSeq[float](entries.len)
  for i in 0 ..< entries.len:
    nearest[i] = -1
    for j in 0 ..< entries.len:
      if i == j: continue
      if not opts.acrossKeys and entries[i].key != entries[j].key: continue
      let s = jaccard(table, entries[i].closure, entries[j].closure)
      if nearest[i] < 0 or s > nearestSim[i] or
          (s == nearestSim[i] and entries[j].id < entries[nearest[i]].id):
        nearest[i] = j
        nearestSim[i] = s
  # Leader clustering, heaviest entries first, within each key.
  var lead = order
  lead.sort(proc (a, b: int): int =
    let c = cmp(entries[a].key, entries[b].key)
    if c != 0: return c
    let d = cmp(weights[b], weights[a])
    if d != 0: d else: cmp(entries[a].id, entries[b].id))
  type Cluster = object
    key: string
    members: seq[int]
    union: ModuleSet
  var clusters: seq[Cluster]
  var clusterOf = newSeq[int](entries.len)
  for i in lead:
    var best = -1
    var bestSim = -1.0
    for ci, c in clusters:
      if not opts.acrossKeys and c.key != entries[i].key: continue
      let s = jaccard(table, entries[i].closure, c.union)
      if s > bestSim:
        best = ci
        bestSim = s
    if best >= 0 and bestSim >= opts.threshold:
      clusters[best].members.add i
      clusters[best].union = unionOf(clusters[best].union, entries[i].closure)
      clusterOf[i] = best
    else:
      clusters.add Cluster(key: entries[i].key, members: @[i],
        union: entries[i].closure)
      clusterOf[i] = clusters.high
  for i in order:
    let e = entries[i]
    result.rows.add %*{"id": e.id, "key": e.key,
      "closure_bytes": measuredJson(float(weights[i]), bModelled),
      "modules": e.closure.len,
      "nearest": (if nearest[i] >= 0: %entries[nearest[i]].id
                  else: newJNull()),
      "similarity": (if nearest[i] >= 0:
                       %(round(nearestSim[i] * 10000.0) / 10000.0)
                     else: newJNull()),
      "cluster": clusterOf[i] + 1}
  var cl = newJArray()
  for ci, c in clusters:
    var members = newJArray()
    var ids: seq[string]
    var summed = 0'i64
    for m in c.members:
      ids.add entries[m].id
      summed += weights[m]
    ids.sort()
    for id in ids: members.add %id
    let uw = weight(table, c.union)
    cl.add %*{"cluster": ci + 1, "key": c.key, "members": members,
      "union_bytes": uw, "summed_bytes": summed,
      "shared_bytes": summed - uw}
  result.extra.add ("kind", %kind)
  result.extra.add ("unit", %"closure-source-bytes")
  result.extra.add ("threshold", %opts.threshold)
  result.extra.add ("clusters", cl)
  result.settleStatus()

proc renderClosureOverlapText*(env: Envelope): string =
  result = renderEnvelopeText(env,
    ["id", "key", "closure bytes", "nearest", "similarity", "cluster"],
    ["id", "key", "closure_bytes", "nearest", "similarity", "cluster"])
  for (k, v) in env.extra:
    if k == "clusters":
      result.add "clusters:\n"
      for c in v:
        if c["members"].len < 2: continue
        result.add "  " & $c["cluster"].getInt() & " (" & c["key"].getStr() &
          "): " & $c["members"].len & " members, union " &
          $c["union_bytes"].getBiggestInt() & " B, shared " &
          $c["shared_bytes"].getBiggestInt() & " B\n"
