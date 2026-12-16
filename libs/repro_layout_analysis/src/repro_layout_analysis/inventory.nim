## repro_layout_analysis/inventory — the test entries a project has, with the
## compile-option key each may share a binary under.
##
## ``spec/Build-Layout-Analysis-And-Search.md`` § The data: "Test inventory:
## test sources, compile-option keys, group membership — the test convention
## (``ct_test_nim_unittest/grouping.nim``), available for Nim".
##
## Two sources, in order of preference:
##
## * A ``TestSpec`` table (``repro_tests.nim``, written by a project's test
##   generator): every row's source, its group and single reason as the
##   grouping planner decided them, and the compile options that make up its
##   key. ``parseTestSpecTable`` reads the table's text; it does not compile
##   it.
## * Without a table, the Nim test convention: every tracked ``t_*.nim``
##   under a ``tests`` directory, keyed by its directory alone, none grouped.
##
## Which entries a search may regroup: those the planner grouped (``group``
## non-empty). A source with a single reason stays single whatever a search
## finds, so it is left out of the instance, exactly as the research did.

import std/[algorithm, strutils, tables]

import ct_test_nim_unittest/grouping

type
  TestEntry* = object
    source*: string
    group*: string
    singleReason*: string
    defines*: seq[string]
    extraPassC*: seq[string]
    extraPassL*: seq[string]
    targetOs*: string
    key*: string
      ## The key this entry is grouped under: its compile-option key, or its
      ## directory-prefix key when its group is a prefix group.

proc unquote(s: string): string =
  ## A Nim string literal's text with ``\\`` and ``\"`` undone.
  var t = s.strip()
  if t.len >= 2 and t[0] == '"' and t[^1] == '"': t = t[1 ..< t.high]
  var i = 0
  while i < t.len:
    if t[i] == '\\' and i + 1 < t.len:
      result.add t[i + 1]
      i += 2
    else:
      result.add t[i]
      inc i

proc stringList(value: string): seq[string] =
  ## ``@["a", "b"]`` -> a, b. Splits at commas outside quotes.
  var v = value.strip()
  if v.startsWith("@"): v = v[1 .. ^1]
  v = v.strip(chars = {'[', ']', ' '})
  var cur = ""
  var inStr = false
  var escaped = false
  for c in v:
    if escaped:
      cur.add c
      escaped = false
    elif c == '\\' and inStr:
      cur.add c
      escaped = true
    elif c == '"':
      inStr = not inStr
      cur.add c
    elif c == ',' and not inStr:
      if cur.strip().len > 0: result.add unquote(cur)
      cur = ""
    else:
      cur.add c
  if cur.strip().len > 0: result.add unquote(cur)

proc entryKey*(e: TestEntry): string =
  if e.group.len > 0 and PrefixGroupTagSuffix & "_" in e.group or
      e.group.endsWith(PrefixGroupTagSuffix):
    let pk = prefixOptionKey(e.source, e.defines, e.extraPassC, e.extraPassL,
      e.targetOs)
    if pk.len > 0: return pk
  compileOptionKey(e.source, e.defines, e.extraPassC, e.extraPassL,
    e.targetOs)

proc parseTestSpecTable*(text: string): seq[TestEntry] =
  ## Every ``TestSpec(...)`` row of a generated test table, in table order.
  ## Fields are read from ``name: value`` lines; a row ends at the next
  ## ``TestSpec(``. Unknown fields are ignored.
  var cur = -1
  for raw in text.splitLines:
    let t = raw.strip()
    if t.startsWith("TestSpec("):
      result.add TestEntry(targetOs: "soAny")
      cur = result.high
      continue
    if cur < 0: continue
    let colon = t.find(':')
    if colon <= 0: continue
    let field = t[0 ..< colon]
    var value = t[colon + 1 .. ^1].strip()
    if value.endsWith("),"): value = value[0 ..< value.len - 2]
    elif value.endsWith(")"): value = value[0 ..< value.len - 1]
    elif value.endsWith(","): value = value[0 ..< value.len - 1]
    case field
    of "source": result[cur].source = unquote(value)
    of "group": result[cur].group = unquote(value)
    of "singleReason": result[cur].singleReason = unquote(value)
    of "defines": result[cur].defines = stringList(value)
    of "extraPassC": result[cur].extraPassC = stringList(value)
    of "extraPassL": result[cur].extraPassL = stringList(value)
    of "targetOs": result[cur].targetOs = value.strip()
    else: discard
  for e in result.mitems:
    e.key = entryKey(e)

proc conventionEntries*(tracked: openArray[string];
                        maxMembers = DefaultMaxGroupMembers): seq[TestEntry] =
  ## Without a table: tracked ``t_*.nim`` files under a ``tests`` directory,
  ## each keyed by its directory, grouped as the planner groups sources with
  ## no other facts known (sorted chunks of at most ``maxMembers`` per
  ## directory). The source text is not read, so no single reason applies.
  var cands: seq[GroupCandidate]
  for f in tracked:
    let name = f.rsplit('/', 1)[^1]
    if not (name.startsWith("t_") and name.endsWith(".nim")): continue
    if not ("/tests/" in "/" & f): continue
    var e = TestEntry(source: f, targetOs: "soAny")
    e.key = compileOptionKey(f, [], [], [], "soAny")
    result.add e
    cands.add GroupCandidate(source: f, optionKey: e.key)
  result.sort(proc (a, b: TestEntry): int = cmp(a.source, b.source))
  let plan = planGroups(cands, maxMembers, maxMembers)
  var at = initTable[string, int]()
  for i, e in result: at[e.source] = i
  for row in plan:
    let i = at[row.source]
    result[i].group = row.group
    result[i].singleReason = row.singleReason

proc instanceName*(key: string; entries: openArray[TestEntry]): string =
  ## A readable name for a key: ``t_group_<tag>``, the stem of its automatic
  ## groups without the ``_gNN`` suffix (the research's instance names).
  var prefix = false
  for e in entries:
    if e.key == key and e.group.len > 0 and
        (PrefixGroupTagSuffix & "_" in e.group or
         e.group.endsWith(PrefixGroupTagSuffix)):
      prefix = true
      break
  GroupStemPrefix & groupTag(key, prefix)

proc groupedByKey*(entries: openArray[TestEntry]):
    OrderedTable[string, seq[int]] =
  ## key -> indices of the GROUPED entries under it, keys sorted, indices in
  ## source order. Only grouped entries can be regrouped.
  var keys: seq[string]
  var tmp = initTable[string, seq[int]]()
  for i, e in entries:
    if e.group.len == 0: continue
    if e.key notin tmp:
      tmp[e.key] = @[]
      keys.add e.key
    tmp[e.key].add i
  keys.sort()
  result = initOrderedTable[string, seq[int]]()
  for k in keys:
    var idx = tmp[k]
    var bySource: seq[(string, int)]
    for i in idx: bySource.add (entries[i].source, i)
    bySource.sort()
    idx = @[]
    for (_, i) in bySource: idx.add i
    result[k] = idx
