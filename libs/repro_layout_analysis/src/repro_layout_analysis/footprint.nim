## T1 — footprint (`repro stats footprint`): where a repository's storage
## goes, by bucket, with what each bucket is needed for, whether its
## content can serve another host, and what dropping it reclaims.
##
## Buckets (`Build-Layout-Analysis-And-Search.md` § T1):
##
## | bucket | content |
## |---|---|
## | `outputs` | declared outputs of the current graph that are not intermediates; Cargo's linked executables and libraries |
## | `intermediates` | objects, archives, `rlib`/`rmeta`, dep-info: inputs of a later step |
## | `tool-owned-caches` | rustc incremental state, Cargo fingerprints |
## | `stale` | not an output of the current graph, or a Cargo build unit no recent build used |
## | `action-cache` | the local action cache |
## | `bundle-nix`, `bundle-sources`, `bundle-native` | each half of a workspace bundle |
## | `dev-env-closure` | the Nix closure of the dev environment |
## | `other` | everything else under the roots read (logs, lock files, directories' own entries) |
##
## Every byte under the roots read lands in exactly one bucket, each inode
## once (Cargo hard-links its final artifacts to `deps/`). Directory entries
## count 0, as GNU `du --apparent-size` (coreutils 9) counts them, so the
## buckets of a set of directories sum to `du --apparent-size --bytes` of
## them.
##
## STALE, in a Cargo target: when `repro cargo record-live` (or the cargo
## shim) has recorded live sets, a unit is stale when `repro cargo gc` would
## delete it with no minimum age: it is in none of the last K live sets.
## Without a recorded live set, every unit but the newest of each crate name
## is counted stale, and the envelope says the figure is that heuristic.
## Elsewhere, an artifact-looking file in a build directory that the current
## graph does not declare is stale.

import std/[algorithm, json, os, sets, strutils, tables]
import repro_cargo_gc/[types, layout, gc, store]
import ./envelope, ./artifacts

type
  FootprintBucket* = enum
    fbOutputs = "outputs"
    fbIntermediates = "intermediates"
    fbToolCaches = "tool-owned-caches"
    fbStale = "stale"
    fbActionCache = "action-cache"
    fbBundleNix = "bundle-nix"
    fbBundleSources = "bundle-sources"
    fbBundleNative = "bundle-native"
    fbDevEnvClosure = "dev-env-closure"
    fbOther = "other"

  FootprintRequest* = object
    declaredOutputs*: seq[string] ## absolute paths the current graph declares
    graphKnown*: bool             ## whether `declaredOutputs` is the graph's
    buildDirs*: seq[string]
    cargoTargets*: seq[string]
    actionCacheRoots*: seq[string]
    bundles*: seq[string]
    devEnvClosure*: seq[string]   ## store paths
    actionPortability*: string
      ## Whether the action cache can serve another host: `portable`,
      ## `local-only` or `mixed`, as `repro build` reports it from the tool
      ## provisioning mode and the resolved tool profiles; "" = unknown.
    cargoKeepSets*: int           ## K of `repro cargo gc`; 0 = its default

  Tally = object
    bytes: int64
    files: int
    roots: HashSet[string]

  Accountant = object
    seen: HashSet[(uint64, uint64)]
    tallies: array[FootprintBucket, Tally]
    staleOf: array[FootprintBucket, int64] ## stale bytes by the bucket they would be in

const IntermediateExts = [".o", ".obj", ".a", ".lib", ".rlib", ".rmeta", ".d",
                          ".pdb", ".dwo", ".gch", ".pch"]

proc account(acc: var Accountant; path, root: string; bucket: FootprintBucket;
             staleFrom = fbOther) =
  let info =
    try: getFileInfo(path, followSymlink = false)
    except OSError: return
  if info.kind == pcDir:
    return # bookkeeping of the filesystem, counted 0 as `du --apparent-size` does
  let key = (uint64(info.id.device), uint64(info.id.file))
  if key in acc.seen: return
  acc.seen.incl key
  acc.tallies[bucket].bytes += info.size
  inc acc.tallies[bucket].files
  acc.tallies[bucket].roots.incl root
  if bucket == fbStale:
    acc.staleOf[staleFrom] += info.size

proc walkSorted(root: string): seq[string] =
  ## The root's entries, recursively, symlinks not followed, sorted; the
  ## root itself first.
  result.add root
  if dirExists(root) and not symlinkExists(root):
    for p in walkDirRec(root, yieldFilter = {pcFile, pcDir, pcLinkToFile, pcLinkToDir},
                        followFilter = {pcDir}):
      result.add p
    result.sort()

# ---------------------------------------------------------------------------
# Cargo targets.
# ---------------------------------------------------------------------------

proc profileDirsOf(target: string): seq[string] =
  for kind, p in walkDir(target):
    if kind != pcDir: continue
    if isProfileDir(p): result.add p
    else:
      for kind2, q in walkDir(p):
        if kind2 == pcDir and isProfileDir(q): result.add q
  result.sort()

proc cargoBucket(rel: string; isExec: bool): FootprintBucket =
  ## The bucket of a path relative to a profile directory.
  let parts = rel.split(DirSep)
  if parts.len == 0 or rel.len == 0: return fbOther
  case parts[0]
  of "incremental", ".fingerprint": fbToolCaches
  of "build": fbIntermediates
  of "examples": fbOutputs
  of "deps":
    if parts.len == 1: return fbIntermediates
    let ext = parts[^1].splitFile.ext
    if ext in [".so", ".dylib", ".dll", ".exe"] or (ext.len == 0 and isExec):
      fbOutputs
    else: fbIntermediates
  else:
    if parts.len == 1:
      let ext = parts[0].splitFile.ext
      if parts[0] == ".cargo-lock": fbOther
      elif ext == ".d": fbIntermediates
      elif isExec or ext in [".so", ".dylib", ".dll", ".exe", ".rlib", ".a"]: fbOutputs
      else: fbOther
    else: fbOther

proc isExecutableFile(p: string): bool =
  try:
    let perms = getFilePermissions(p)
    fileExists(p) and not symlinkExists(p) and fpUserExec in perms
  except OSError: false

proc cargoStalePaths(target: string; keepSets: int; heuristic: var bool;
                     notes: var seq[string]): HashSet[string] =
  ## The paths a stale-unit judgement marks (files or directories).
  var problems: seq[string]
  let sets = loadLiveSets(target, problems)
  if problems.len > 0:
    notes.add "the live-set record of " & target & " is damaged; stale units " &
      "there are estimated instead: " & problems.join("; ")
  if sets.len > 0 and problems.len == 0:
    let report = collectGarbage(target, GcConfig(keepSets: keepSets,
      minAgeSeconds: 0, dryRun: true))
    for d in report.deletions: result.incl d.path
    for s in report.skippedProfileDirs:
      if not s.startsWith("no live set"):
        notes.add "cargo target " & target & ": " & s
    return
  heuristic = true
  for profile in profileDirsOf(target):
    let units = indexProfileDir(profile)
    # One crate name has several live units at once (its library, its
    # binary, its test harness, its build script), so a unit competes only
    # with units of the same crate that produce the same kinds of files.
    proc shape(u: UnitEntries): string =
      var kinds: seq[string]
      for p in u.paths:
        let k =
          if (DirSep & "build" & DirSep) in p: "build"
          elif (DirSep & ".fingerprint" & DirSep) in p: ""
          elif isExecutableFile(p): "exe"
          else: p.splitFile.ext
        if k.len > 0 and k notin kinds: kinds.add k
      kinds.sort()
      u.crateName & "|" & kinds.join(",")
    var newest = initTable[string, (int64, string)]()
    for hash, u in units:
      if u.crateName.len == 0: continue
      let key = shape(u)
      if key notin newest or u.newestMtime > newest[key][0] or
          (u.newestMtime == newest[key][0] and hash > newest[key][1]):
        newest[key] = (u.newestMtime, hash)
    var liveUnits = initCountTable[string]()
    for hash, u in units:
      if u.crateName.len == 0: continue
      if newest[shape(u)][1] == hash:
        liveUnits.inc normalizeCrateName(u.crateName)
        continue
      for p in u.paths: result.incl p
    # Incremental caches: per crate, as many of the newest directories as
    # the crate has live units (a package's library and binary are two
    # crates of one name, each with its own cache), as `repro cargo gc` does.
    let inc = profile / "incremental"
    if dirExists(inc):
      var byCrate = initTable[string, seq[(int64, string)]]()
      for kind, p in walkDir(inc):
        if kind != pcDir: continue
        byCrate.mgetOrPut(incrementalCrateName(p.extractFilename), @[]).add(
          (treeNewestMtime(p), p))
      for crate, dirs in byCrate.mpairs:
        dirs.sort()
        let keep = max(1, liveUnits.getOrDefault(normalizeCrateName(crate)))
        for i in 0 ..< dirs.len - keep: result.incl dirs[i][1]

proc underAny(p: string; marked: HashSet[string]): bool =
  var q = p
  while q.len > 0:
    if q in marked: return true
    let parent = q.parentDir
    if parent == q: break
    q = parent

proc accountCargoTarget(acc: var Accountant; target: string; keepSets: int;
                        heuristic: var bool; notes: var seq[string]) =
  let stale = cargoStalePaths(target, keepSets, heuristic, notes)
  let profiles = profileDirsOf(target)
  # Hard links share one inode: decide the bucket of every inode first, a
  # stale path winning, then an output, so a final artifact linked out of
  # deps/ is judged as one thing.
  var decided = initTable[(uint64, uint64), (FootprintBucket, FootprintBucket)]()
  var order: seq[(string, (uint64, uint64))]
  for p in walkSorted(target):
    let info =
      try: getFileInfo(p, followSymlink = false)
      except OSError: continue
    let key = (uint64(info.id.device), uint64(info.id.file))
    var bucket = fbOther
    for prof in profiles:
      if p == prof: break
      if p.startsWith(prof & DirSep):
        bucket = cargoBucket(p.relativePath(prof), isExecutableFile(p))
        break
    var final = bucket
    if underAny(p, stale): final = fbStale
    if key in decided:
      let (prev, prevFrom) = decided[key]
      if prev == fbStale: discard
      elif final == fbStale: decided[key] = (fbStale, bucket)
      elif final == fbOutputs and prev != fbOutputs: decided[key] = (fbOutputs, prevFrom)
    else:
      decided[key] = (final, bucket)
      order.add (p, key)
  for (p, key) in order:
    let (bucket, origin) = decided[key]
    acc.account(p, target, bucket, origin)

# ---------------------------------------------------------------------------
# Bundles.
# ---------------------------------------------------------------------------

proc accountBundle(acc: var Accountant; bundle: string) =
  ## `<bundle>/<system>/nix/<id>/`, `<bundle>/<system>/native-store/<id>/`,
  ## `<bundle>/sources/<id>/` (docs/workspace-bundles.md § Layout). A half
  ## directory that no `latest.json` names is a superseded half: stale.
  var manifests = ""
  for p in walkSorted(bundle):
    if p.extractFilename == "latest.json":
      try: manifests.add readFile(p)
      except IOError: discard
  for p in walkSorted(bundle):
    let parts = p.relativePath(bundle).split(DirSep)
    var bucket = fbOther
    var id = ""
    for i, part in parts:
      if i + 1 < parts.len:
        case part
        of "nix": bucket = fbBundleNix; id = parts[i + 1]
        of "native-store": bucket = fbBundleNative; id = parts[i + 1]
        of "sources": bucket = fbBundleSources; id = parts[i + 1]
        else: continue
        break
    if bucket != fbOther and manifests.len > 0 and id notin manifests:
      acc.account(p, bundle, fbStale, bucket)
    else:
      acc.account(p, bundle, bucket)

# ---------------------------------------------------------------------------
# The envelope.
# ---------------------------------------------------------------------------

proc foldFiles(t: array[FootprintBucket, Tally]): int =
  for x in t: result += x.files

proc portabilityOf(req: FootprintRequest): string =
  if req.actionPortability.len == 0: "unknown" else: req.actionPortability

proc footprintEnvelope*(req: FootprintRequest; scope: EnvelopeScope;
                        against: MeasuredAgainst): Envelope =
  result = newLayoutEnvelope("footprint", scope, against)
  var acc: Accountant
  var heuristic = false
  var notes: seq[string]
  let keep = if req.cargoKeepSets > 0: req.cargoKeepSets else: DefaultKeepSets
  var declared = initHashSet[string]()
  for p in req.declaredOutputs: declared.incl absolutePath(p)

  var targets = req.cargoTargets
  targets.sort()
  for t in targets:
    if dirExists(t): accountCargoTarget(acc, t, keep, heuristic, notes)
    else: result.gaps.add "cargo target not found: " & t
  var dirs = req.buildDirs
  dirs.sort()
  for d in dirs:
    if not dirExists(d):
      result.gaps.add "build directory not found: " & d
      continue
    for p in walkSorted(d):
      let ap = absolutePath(p)
      var bucket = fbOther
      var origin = fbOther
      if dirExists(p) and not symlinkExists(p):
        bucket = fbOther
      elif ap in declared:
        bucket = if p.splitFile.ext in IntermediateExts: fbIntermediates else: fbOutputs
      elif req.graphKnown and (p.splitFile.ext in IntermediateExts or
          (fileExists(p) and looksLikeArtifact(p))):
        origin = if p.splitFile.ext in IntermediateExts: fbIntermediates else: fbOutputs
        bucket = fbStale
      acc.account(p, d, bucket, origin)
  for r in req.actionCacheRoots:
    if dirExists(r):
      for p in walkSorted(r): acc.account(p, r, fbActionCache)
  for b in req.bundles:
    if dirExists(b): accountBundle(acc, b)
    else: result.gaps.add "bundle not found: " & b
  for sp in req.devEnvClosure:
    for p in walkSorted(sp): acc.account(p, sp, fbDevEnvClosure)

  if not req.graphKnown and req.buildDirs.len > 0:
    result.gaps.add "the build graph was not read: files in build directories " &
      "are counted as `other`, not judged outputs or stale"
  if req.bundles.len == 0:
    result.gaps.add "no workspace bundle was given: the bundle halves are not measured"
  if req.devEnvClosure.len == 0:
    result.gaps.add "no dev-environment closure was given: it is not measured"
  for n in notes: result.gaps.add n

  let portability = portabilityOf(req)
  var total = 0'i64
  for b in FootprintBucket:
    let t = acc.tallies[b]
    total += t.bytes
    var roots: seq[string]
    for r in t.roots: roots.add r
    roots.sort()
    let (needed, port) =
      case b
      of fbOutputs: (true, portability)
      of fbIntermediates: (false, portability)
      of fbToolCaches: (false, "local-only")
      of fbStale: (false, "n/a")
      of fbActionCache: (false, portability)
      of fbBundleNix, fbBundleSources: (false, "portable")
      of fbBundleNative:
        (false, if portability == "local-only": "local-only (no value to another host)"
                else: portability)
      of fbDevEnvClosure: (true, "portable")
      of fbOther: (false, "unknown")
    let dropCost =
      case b
      of fbStale:
        %*{"value": 0, "basis": "artifact",
           "note": "not read by the current graph or by a recent build"}
      of fbOutputs, fbDevEnvClosure:
        missingMeasure("needed for correctness: dropping it means rebuilding or " &
          "re-fetching it; its cost needs the cost model (repro stats model)",
          bModelled)
      of fbOther: missingMeasure("content of unknown use", bModelled)
      else:
        missingMeasure("the rebuild time it saves needs the cost model " &
          "(repro stats model)", bModelled)
    var row = %*{
      "row": "bucket", "bucket": $b, "bytes": measured(t.bytes), "files": t.files,
      "needed_for_correctness": needed, "portability": port,
      "reclaimable_bytes": measured(if needed: 0'i64 else: t.bytes),
      "drop_cost": dropCost, "roots": roots}
    if b == fbStale:
      var origin = newJObject()
      for o in FootprintBucket:
        if acc.staleOf[o] > 0: origin[$o] = measured(acc.staleOf[o])
      row["stale_of"] = origin
      row["stale_method"] =
        %(if heuristic: "newest-per-crate (no live set recorded)"
          elif targets.len > 0: "live-sets (repro cargo gc, min-age 0, keep " & $keep & ")"
          else: "not-an-output")
    result.rows.add row
  var reclaim = 0'i64
  for r in result.rows: reclaim += r["reclaimable_bytes"]["value"].getBiggestInt
  result.rows.add %*{"row": "total", "bucket": "total", "bytes": measured(total),
    "files": acc.tallies.foldFiles,
    "reclaimable_bytes": measured(reclaim)}
  if heuristic:
    result.gaps.add "no live set recorded for a cargo target: its stale bytes " &
      "are estimated as every unit but the newest of each crate name " &
      "(record one with `repro cargo record-live`)"
  if total == 0:
    result.rows.setLen(0)
  else:
    let staleBytes = acc.tallies[fbStale].bytes
    if staleBytes > 0:
      result.findings.add Finding(
        id: "stale-artifacts", kind: "stale-artifacts", confidence:
          (if heuristic: 0.6 else: 0.95),
        subjects: @[], evidence: %*{"stale_bytes": staleBytes},
        estimatedImpact: %*{"bytes_saved": measured(staleBytes)},
        caveats: (if heuristic: @["estimated without a recorded live set"] else: @[]),
        next: @["repro cargo gc --dry-run"],
        recipeChange: "No repro.nim change: run `repro cargo gc` (or delete the " &
          "stale build directories) to reclaim " & humanBytes(float(staleBytes)) & ".")
  result.settleStatus()

const FootprintTableColumns* = [
  LayoutColumn(title: "bucket", key: "bucket"),
  LayoutColumn(title: "bytes", key: "bytes", bytes: true),
  LayoutColumn(title: "files", key: "files"),
  LayoutColumn(title: "needed", key: "needed_for_correctness"),
  LayoutColumn(title: "portability", key: "portability"),
  LayoutColumn(title: "reclaimable", key: "reclaimable_bytes", bytes: true)]

proc renderFootprintTable*(env: Envelope): string =
  env.renderLayoutTable(FootprintTableColumns)
