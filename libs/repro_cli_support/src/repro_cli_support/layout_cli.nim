## repro_cli_support/layout_cli — the command lines of the layout tools of
## ``spec/Build-Layout-Analysis-And-Search.md`` that BLO-M3 delivers:
##
## * T5 ``repro stats churn``
## * T6 ``repro stats replay`` (the graph half is in ``repro_cli_support``,
##   which owns the build graph and the local store; it hands the
##   invalidation map in here)
## * T4 ``repro graph --view=closure-overlap --kind=tests``
## * T10 ``repro graph --view=partition-candidates --kind=test-groups``
##
## Every one answers in the envelope of ``repro_layout_analysis/envelope``,
## as JSON or as a table, and exits with the envelope's code (0 ``ok`` and
## ``partial``, 3 ``no-data``, 4 ``instrument-missing``). Scope is the one
## repository the project lives in (spec D4).

import std/[json, math, os, sets, strutils, tables]

import repro_layout_analysis

type
  LayoutContext* = object
    projectRoot*: string
    gitRoot*: string
      ## "" when the project is not in a git checkout.
    tracked*: seq[string]
      ## Tracked files, relative to ``gitRoot``.

const
  PackageRootMarkers = ["repro.nim", "Cargo.toml", "package.json",
    "CMakeLists.txt", "pyproject.toml", "go.mod", "meson.build"]

proc openLayoutContext*(projectRoot: string): LayoutContext =
  result.projectRoot = absolutePath(projectRoot)
  if isGitCheckout(result.projectRoot):
    result.gitRoot = gitTopLevel(result.projectRoot)
    result.tracked = trackedFiles(result.gitRoot)

proc baseEnvelope(ctx: LayoutContext; tool: string): Envelope =
  result.tool = tool
  result.scope = EnvelopeScope(repo: (if ctx.gitRoot.len > 0:
    extractFilename(ctx.gitRoot) else: extractFilename(ctx.projectRoot)),
    workspace: false, profile: "dev", hardwareProfile: "")
  if ctx.gitRoot.len > 0:
    result.measuredAgainst = measuredAgainst(ctx.gitRoot)

proc merge(into: var Envelope; computed: Envelope) =
  ## Keep the scope and revision of ``into``; take the rest from
  ## ``computed``.
  let scope = into.scope
  let measured = into.measuredAgainst
  let extraGaps = into.gaps
  into = computed
  into.scope = scope
  into.measuredAgainst = measured
  for g in extraGaps: into.gaps.insert(g, 0)

proc emit(env: Envelope; json: bool; text: proc (e: Envelope): string): int =
  if json: echo $toJson(env)
  else: stdout.write text(env)
  exitCodeFor(env.status)

proc noGit(ctx: LayoutContext; tool: string; json: bool): int =
  var env = baseEnvelope(ctx, tool)
  env.status = esInstrumentMissing
  env.gaps.add ctx.projectRoot & " is not in a git checkout: the history " &
    "this tool reads is git's"
  emit(env, json, proc (e: Envelope): string = renderEnvelopeText(e, [], []))

proc parseBytes*(text: string): float =
  ## ``1234``, ``64K``, ``512M``, ``8G`` (binary multiples) -> bytes; NaN for
  ## "".
  let t = text.strip()
  if t.len == 0: return NaN
  var mult = 1.0
  var num = t
  case t[^1]
  of 'k', 'K': mult = 1024.0
  of 'm', 'M': mult = 1024.0 * 1024.0
  of 'g', 'G': mult = 1024.0 * 1024.0 * 1024.0
  of 't', 'T': mult = 1024.0 * 1024.0 * 1024.0 * 1024.0
  else: discard
  if mult != 1.0: num = t[0 ..< t.high]
  try:
    result = parseFloat(num) * mult
  except ValueError:
    raise newException(ValueError, "not a byte count: '" & text & "'")
  if result < 0: raise newException(ValueError, "negative byte count")

# ---------------------------------------------------------------------------
# T5 repro stats churn
# ---------------------------------------------------------------------------

proc packageRoots(tracked: openArray[string]): seq[string] =
  var roots = initHashSet[string]()
  for f in tracked:
    let name = extractFilename(f)
    if name in PackageRootMarkers or name.endsWith(".nimble"):
      let slash = f.rfind('/')
      if slash > 0: roots.incl f[0 ..< slash]
  for r in roots: result.add r

proc runStatsChurn*(projectRoot: string; commits, top: int; path: string;
                    json: bool): int =
  let ctx = openLayoutContext(projectRoot)
  if ctx.gitRoot.len == 0: return noGit(ctx, "churn", json)
  var env = baseEnvelope(ctx, "churn")
  let history = readHistory(ctx.gitRoot, commits)
  var opts = defaultChurnOptions()
  opts.top = top
  opts.pathPrefix = path
  env.merge churnEnvelope(history, packageRootResolver(packageRoots(
    ctx.tracked)), opts)
  emit(env, json, renderChurnText)

# ---------------------------------------------------------------------------
# Test inventory and import closures (T4, T6 --layout, T10)
# ---------------------------------------------------------------------------

proc testInventory(ctx: LayoutContext; gaps: var seq[string]):
    seq[TestEntry] =
  ## The project's ``repro_tests.nim`` table, else the ``t_*.nim``
  ## convention. Paths are relative to the git root.
  let table = ctx.projectRoot / "repro_tests.nim"
  let rel = relativePath(ctx.projectRoot, ctx.gitRoot).replace('\\', '/')
  let prefix = if rel == "." or rel.len == 0: "" else: rel & "/"
  if fileExists(table):
    result = parseTestSpecTable(readFile(table))
    if prefix.len > 0:
      for e in result.mitems:
        e.source = prefix & e.source
        e.key = entryKey(e)
  else:
    var under: seq[string]
    for f in ctx.tracked:
      if prefix.len == 0 or f.startsWith(prefix): under.add f
    result = conventionEntries(under)
    gaps.add "no repro_tests.nim: tests found by the t_*.nim convention, " &
      "keyed by directory, current grouping taken as sorted chunks"

# ---------------------------------------------------------------------------
# T4 repro graph --view=closure-overlap
# ---------------------------------------------------------------------------

proc runGraphClosureOverlap*(projectRoot, kind, instance, threshold: string;
                             json: bool): int =
  let ctx = openLayoutContext(projectRoot)
  if ctx.gitRoot.len == 0: return noGit(ctx, "closure-overlap", json)
  let family = if kind.len == 0: "tests" else: kind
  var env = baseEnvelope(ctx, "closure-overlap")
  if family != "tests":
    env.status = esInstrumentMissing
    env.gaps.add "--kind=" & family & ": `tests` and `actions` are " &
      "implemented; executables follow with the link graph (BLO-M2, BLO-M5)"
    return emit(env, json, renderClosureOverlapText)
  var gaps: seq[string]
  let entries = testInventory(ctx, gaps)
  let graph = nimImportGraphOf(ctx.gitRoot, ctx.tracked)
  var closuresIn: seq[ClosureEntry]
  var missing = 0
  for e in entries:
    if e.singleReason.len > 0 and e.group.len == 0 and
        not e.singleReason.startsWith("no other source shares"):
      # Kept single for a reason no layout changes: not a candidate.
      continue
    let name = instanceName(e.key, entries)
    if instance.len > 0 and instance notin name and instance notin e.key:
      continue
    let c = closureOf(graph, e.source)
    if c.len == 0: inc missing
    closuresIn.add ClosureEntry(id: e.source, key: name, closure: c)
  var opts = defaultOverlapOptions()
  if threshold.len > 0: opts.threshold = parseFloat(threshold)
  env.merge closureOverlapEnvelope(graph.table, closuresIn, opts, family)
  for g in gaps: env.gaps.add g
  if missing > 0:
    env.gaps.add $missing & " test source(s) are not in the import graph"
  env.settleStatus()
  emit(env, json, renderClosureOverlapText)

proc projectHasNimTests*(projectRoot: string): bool =
  ## Whether T4 ``--kind=tests`` can use Nim import closures here: a test
  ## table, or tracked ``t_*.nim`` tests.
  let ctx = openLayoutContext(projectRoot)
  if ctx.gitRoot.len == 0: return false
  var gaps: seq[string]
  testInventory(ctx, gaps).len > 0

proc runGraphClosureOverlapReads*(projectRoot: string;
                                  actions: seq[ReplayAction];
                                  kind, filter, threshold: string;
                                  json: bool): int =
  ## T4 from observed reads (other languages): each graph action whose id
  ## contains ``filter`` is an entry; its closure is its declared inputs plus
  ## the reads its newest local-store record observed, weighted by file size.
  let ctx = openLayoutContext(projectRoot)
  if ctx.gitRoot.len == 0: return noGit(ctx, "closure-overlap", json)
  var env = baseEnvelope(ctx, "closure-overlap")
  var table = ModuleTable()
  var entries: seq[ClosureEntry]
  var unknown = 0
  for a in actions:
    if filter.len > 0 and filter notin a.id: continue
    var c: ModuleSet
    for p in a.declared & a.observed:
      let size = try: getFileSize(ctx.gitRoot / p) except OSError: 0'i64
      c.add int32(table.addModule(p, size))
    c.normalized()
    if not a.observedKnown: inc unknown
    entries.add ClosureEntry(id: a.id, key: "", closure: c)
  var opts = defaultOverlapOptions()
  if threshold.len > 0: opts.threshold = parseFloat(threshold)
  env.merge closureOverlapEnvelope(table, entries, opts, kind)
  env.extra.add ("source", %"observed-reads")
  if unknown > 0:
    env.gaps.add $unknown & " action(s) have no store record: closures " &
      "are their declared inputs only"
  env.gaps.add "closures from declared inputs and observed reads in the " &
    "checkout; entries are the graph actions whose id contains '" & filter &
    "'"
  env.settleStatus()
  emit(env, json, renderClosureOverlapText)

# ---------------------------------------------------------------------------
# T10 repro graph --view=partition-candidates --kind=test-groups
# ---------------------------------------------------------------------------

proc runGraphTestGroups*(projectRoot: string; opts: SearchOptions;
                         commits: int; json: bool): int =
  let ctx = openLayoutContext(projectRoot)
  if ctx.gitRoot.len == 0: return noGit(ctx, "partition-candidates", json)
  var env = baseEnvelope(ctx, "partition-candidates")
  var gaps: seq[string]
  let entries = testInventory(ctx, gaps)
  let graph = nimImportGraphOf(ctx.gitRoot, ctx.tracked)
  let history = readHistory(ctx.gitRoot, commits)
  var changed: seq[seq[string]]
  for c in history: changed.add c.files
  var o = opts
  if o.optimizer.len == 0: o.optimizer = findOptimizer()
  var computed = testGroupsEnvelope(entries, graph,
    commitModules(graph, changed), o)
  computed.window = windowOf(history)
  env.merge computed
  for g in gaps: env.gaps.add g
  emit(env, json, renderTestGroupsText)

# ---------------------------------------------------------------------------
# T6 repro stats replay
# ---------------------------------------------------------------------------

proc runStatsReplayLayout*(projectRoot: string; commits: int;
                           layoutFile: string; json: bool): int =
  ## ``--layout=FILE``: the current test grouping against a what-if one,
  ## over the last ``commits`` commits, without building either.
  let ctx = openLayoutContext(projectRoot)
  if ctx.gitRoot.len == 0: return noGit(ctx, "replay", json)
  var env = baseEnvelope(ctx, "replay")
  var gaps: seq[string]
  let entries = testInventory(ctx, gaps)
  let layout = parseLayout(parseJson(readFile(layoutFile)))
  let graph = nimImportGraphOf(ctx.gitRoot, ctx.tracked)
  let history = readHistory(ctx.gitRoot, commits)
  var known = initHashSet[string]()
  for e in entries: known.incl e.source
  for g in layout:
    for m in g.members:
      if m notin known:
        env.gaps.add "the layout names " & m & ", which is not a test " &
          "source of this tree; ignored"
  let baseline = groupingOf(entries, [])
  let alt = groupingOf(entries, layout)
  var cs: seq[(string, string, ModuleSet)]
  var changed: seq[seq[string]]
  for c in history: changed.add c.files
  let mods = commitModules(graph, changed)
  for i, c in history: cs.add (c.sha, c.date, mods[i])
  let (rows, base, alt2) = layoutReplayRows(graph, baseline, alt, cs)
  env.window = windowOf(history)
  env.rows = rows
  env.extra.add ("unit", %"closure-source-bytes")
  env.extra.add ("layout", %layoutFile)
  if history.len > 0:
    var diffs: seq[float]
    for i in 0 ..< base.len: diffs.add alt2[i] - base[i]
    env.extra.add ("summary", %*{
      "baseline_binaries": baseline.len, "layout_binaries": alt.len,
      "baseline_per_commit": toJson(bootstrapMean(base)),
      "layout_per_commit": toJson(bootstrapMean(alt2)),
      "delta_per_commit": toJson(bootstrapMean(diffs))})
  env.gaps.add "costs are closure source bytes (the fallback cost); " &
    "recorded compile costs need T9 (BLO-M4)"
  for g in gaps: env.gaps.add g
  env.settleStatus()
  emit(env, json, proc (e: Envelope): string =
    result = renderEnvelopeText(e, ["commit", "date", "modules",
      "baseline bins", "baseline cost", "layout bins", "layout cost"],
      ["commit", "date", "changed_modules", "baseline_binaries",
       "baseline_cost", "layout_binaries", "layout_cost"])
    for (k, v) in e.extra:
      if k == "summary":
        result.add "per commit: baseline " & cellText(v["baseline_per_commit"]) &
          ", layout " & cellText(v["layout_per_commit"]) & ", delta " &
          cellText(v["delta_per_commit"]) & "\n")

proc runStatsReplayGraph*(projectRoot: string; commits: int;
                          actions: seq[ReplayAction]; json: bool;
                          graphAvailable = true): int =
  ## Without a layout: the present invalidation map the caller built from
  ## the build graph and the local store.
  let ctx = openLayoutContext(projectRoot)
  if ctx.gitRoot.len == 0: return noGit(ctx, "replay", json)
  var env = baseEnvelope(ctx, "replay")
  if not graphAvailable:
    env.status = esInstrumentMissing
    env.gaps.add "the build graph of " & projectRoot & " could not be " &
      "prepared, so there is no invalidation map to replay through"
    return emit(env, json, renderReplayText)
  let history = readHistory(ctx.gitRoot, commits)
  var present = initHashSet[string]()
  for f in ctx.tracked: present.incl f
  env.merge replayEnvelope(buildInvalidationMap(actions), history, present)
  emit(env, json, renderReplayText)

proc repoRelative*(gitRoot, projectRoot, path: string): string =
  ## A graph or record path as a path relative to the git root, or "" when it
  ## lies outside the checkout (a toolchain in the Nix store: no commit of
  ## this repository changes it).
  var p = path.replace('\\', '/')
  if p.startsWith("$PROJECT/"): p = projectRoot / p[9 .. ^1]
  if not p.isAbsolute: p = projectRoot / p
  p = normalizedPath(p).replace('\\', '/')
  let root = gitRoot.replace('\\', '/').strip(leading = false, chars = {'/'})
  if p.startsWith(root & "/"): p[root.len + 1 .. ^1] else: ""

proc readCost*(gitRoot: string; paths: openArray[string]): float =
  ## The fallback cost of an action: the bytes of the repository files it
  ## reads.
  for p in paths:
    try: result += float(getFileSize(gitRoot / p))
    except OSError: discard
