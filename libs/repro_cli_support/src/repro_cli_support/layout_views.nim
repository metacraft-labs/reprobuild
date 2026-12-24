## The command-line side of the build-layout tools
## (`Build-Layout-Analysis-And-Search.md`): `repro graph --view=sections`,
## `repro graph --view=duplication` and `repro stats footprint`.
##
## The tools themselves are `repro_layout_analysis`; this module chooses
## their inputs (the artifacts named on the command line, else the outputs of
## the target's graph), opens the project's derived store of link-graph
## facts, prints the envelope and returns the envelope's exit code.

import std/[algorithm, json, os, sequtils, strutils]
import repro_layout_analysis
from repro_daemon_core/stats_store import derivedStatsStorePath
from repro_bundle/exec import mustRunNixStore, BundleError

proc layoutScope*(projectRoot: string): EnvelopeScope =
  ## One repository, named after its checkout's directory (D4).
  let top = if isGitCheckout(projectRoot): gitTopLevel(projectRoot) else: ""
  EnvelopeScope(repo: (if top.len > 0: top else: projectRoot).extractFilename,
                workspace: false)

proc layoutMeasuredAgainst*(projectRoot: string): MeasuredAgainst =
  ## The commit the checkout is at (`history.measuredAgainst`), or none
  ## outside a git checkout.
  if isGitCheckout(projectRoot):
    measuredAgainst(gitTopLevel(projectRoot))
  else:
    MeasuredAgainst()

proc graphOutputArtifacts*(outputs: openArray[string]; projectRoot: string): seq[string] =
  ## The outputs of a graph that exist and look like objects, archives or
  ## images, absolute and sorted.
  for o in outputs:
    let p = if isAbsolute(o): o else: projectRoot / o
    if fileExists(p) and looksLikeArtifact(p):
      result.add p
  result.sort()
  result = deduplicate(result, isSorted = true)

proc emit(env: Envelope; json: bool; table: proc (e: Envelope): string): int =
  if json:
    echo $env.toJson
  else:
    stdout.write(table(env))
  exitCodeFor(env.status)

proc openStore(projectRoot: string; gaps: var seq[string]): LinkFactsStore =
  try:
    result = openLinkFactsStore(derivedStatsStorePath(projectRoot) / LinkFactsFileName)
  except CatchableError as e:
    gaps.add "the derived store of link-graph facts could not be opened, so " &
      "every artifact was parsed: " & e.msg

proc nixClosurePaths*(storePath: string; gaps: var seq[string]): seq[string] =
  ## The store paths of `storePath`'s closure, sorted: the host's
  ## `nix-store -qR`, through the bounded, labelled call bundles use
  ## (`repro_bundle/exec.mustRunNixStore`). A failure is a gap, not an error.
  ##
  ## The value reaches nix-store as an ABSOLUTE path (a relative one, such as
  ## `./result`, is made absolute against the working directory), so a value
  ## that starts with `-` is a file name, never a nix-store option.
  if storePath.len == 0:
    gaps.add "an empty --closure value names no store path"
    return
  let absolute = absolutePath(storePath)
  try:
    for line in mustRunNixStore(["-qR", absolute], cheap = true).splitLines:
      if line.strip.len > 0: result.add line.strip
  except BundleError as e:
    gaps.add "the closure of " & absolute & " was not read: " & e.msg
  result.sort()

proc runLayoutGraphView*(view: string; roots: seq[string]; projectRoot: string;
                         unit: string; closures: seq[string]; json: bool;
                         rootsFromGraph: bool): int =
  ## `repro graph --view=sections|duplication` over `roots` (files or
  ## directories). Returns the envelope's exit code.
  var gaps: seq[string]
  var superseded: seq[string]
  let paths = discoverArtifacts(roots, gaps, superseded)
  if rootsFromGraph and roots.len == 0:
    gaps.add "the target's graph declares no output that exists yet: build " &
      "it, or name artifacts with --artifact"
  var store = openStore(projectRoot, gaps)
  defer: store.close()
  let scope = layoutScope(projectRoot)
  let against = layoutMeasuredAgainst(projectRoot)
  # One artifact in memory at a time: the sections view keeps only section
  # facts, the duplication join only its interned symbol groups.
  var artifacts: seq[ArtifactSummary]
  var join: DuplicationJoin
  for p in paths:
    var a: ArtifactSummary
    try:
      a = loadArtifact(p, store)
    except CatchableError as e:
      gaps.add "could not read " & p & ": " & e.msg
      continue
    if view == "duplication":
      join.add a
    else:
      for u in a.units.mitems: u.symbols = @[]
      artifacts.add a
  case view
  of "sections":
    var env = sectionsEnvelope(artifacts, scope, against, gaps)
    emit(env, json, renderSectionsTable)
  of "duplication":
    var extra: seq[JsonNode]
    for c in closures:
      for r in closureDuplicationRows(nixClosurePaths(c, gaps)): extra.add r
    let u = if unit.len > 0: parseDuplicationUnit(unit) else: duPackage
    var env = join.envelope(u, scope, against, gaps, extra)
    if superseded.len > 0:
      # Not a gap: these are stale build units, not missing inputs.
      env.rows.add %*{"row": "superseded", "count": superseded.len,
        "note": "older Cargo variants (name-<hash>) of an artifact name, " &
          "not read: only the newest of each is joined"}
    emit(env, json, renderDuplicationTable)
  else:
    raise newException(ValueError, "not a layout view: " & view)

proc cargoTargetsOf*(projectRoot: string; given: seq[string]): seq[string] =
  ## The Cargo target directories `footprint` measures: those given, else the
  ## project's `target/` and `$CARGO_TARGET_DIR` when they exist.
  if given.len > 0:
    for g in given: result.add absolutePath(g)
  else:
    for candidate in [projectRoot / "target", getEnv("CARGO_TARGET_DIR")]:
      if candidate.len > 0 and dirExists(candidate) and
          (fileExists(candidate / "CACHEDIR.TAG") or dirExists(candidate / "debug") or
           dirExists(candidate / "release")):
        let a = absolutePath(candidate)
        if a notin result: result.add a
  result.sort()

proc runFootprint*(req: FootprintRequest; projectRoot: string; json: bool;
                   extraGaps: seq[string] = @[]): int =
  var env = footprintEnvelope(req, layoutScope(projectRoot),
                              layoutMeasuredAgainst(projectRoot))
  for g in extraGaps: env.gaps.add g
  env.settleStatus()
  emit(env, json, renderFootprintTable)
