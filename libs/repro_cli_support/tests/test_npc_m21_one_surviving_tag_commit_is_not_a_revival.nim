## NPC-M21 verification `test_npc_m21_one_surviving_tag_commit_is_not_a_revival`
## (NPC-AREQ4 `revived`; threat model T8, G41, R5; operator decision R5,
## option (b), 2026-11-25).
##
## As `test_npc_m21_tagged_history_replacement_without_outage_is_a_revival`,
## but v1.0.0's commit survives in the new history: `main` is rewritten from
## v1.0.0's commit, v1.1.0's commit leaves every branch and tag, and a tag
## v2.0.0 is cut on the new `main`. Generation 2 records `tag-removed` for
## v1.1.0 and `history-rewritten` for its commit, and no `revived`: the
## package keeps a recorded tag commit, so it is not a revival. v2.0.0 names
## the recorded origin and, after `cooldown_days`, is offered: a fresh solve
## and a fresh project's lock take it.
##
## A second case deletes both recorded tags but keeps v1.0.0's commit on the
## rewritten `main`: still not a revival, since the rule asks whether the
## history holds a recorded tag commit, not whether a tag still names it.
##
## Falsifying mutation (recorded in the plan): a rule of "any recorded tag
## commit gone" records `revived` at generation 2, moves v2.0.0 to a revival
## entry and excludes it, and the test fails.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[algorithm, os, osproc, strutils, tables, tempfiles, unittest]

import repro_nimble_generator
import repro_solver/[version_encoder, variant_encoder, solver_api]

import ./nimble_m7_fixtures

const Day = 86_400'u64

proc publishGeneration(w: World; dir, message: string) =
  ## Commit the generator's own `published-index/` (every object as the
  ## generation wrote it, events included) and sync the clone.
  let up = w.repo.upstream
  if execCmdEx("git -C " & quoteShell(up) &
      " rev-parse --verify -q refs/heads/main").exitCode == 0:
    discard git(["checkout", "-q", "-f", "main"], up)
  if dirExists(up / "published-index"): removeDir(up / "published-index")
  copyDir(dir, up / "published-index")
  discard git(["add", "-A"], up)
  discard git(["commit", "-q", "--allow-empty", "-m", message], up)
  discard w.repo.syncSharedClone(w.clones)

proc freshSolve(b: BuiltIndex; name, rng: string):
    tuple[input: NimbleSolverInput; chosen: Table[string, string]] =
  ## A solve of `app` requiring `nimble:<name> <rng>` with no lock, through
  ## the production solver input and the real solver.
  var idx = openIndex(memorySource(b.objectTable()), b.rootId)
  let opts = NimbleSolveOptions(excludeNewer: -1,
    roots: @[RootRequirement(requirer: "app", name: name, range: rng)])
  result.input = solverInput(idx, @[name], nimblePlatformOf("amd64-linux"),
    opts)
  var app = newPackage("app", ["0.1.0"])
  app.depends.add canonicalRequirement(result.input,
    newDependency("nimble:" & name, rng))
  var decls = @[app]
  decls.add lowerToSolver(result.input)
  let empty: seq[VariantDecl] = @[]
  let sol = solve(empty, decls, vpNone)
  for k, v in sol.packages:
    if k.startsWith("nimble:"): result.chosen[k] = v

proc kinds(g: GenerationResult): seq[string] =
  for e in g.events:
    result.add $e.kind & " " & e.package & " " & e.version & " " & e.before &
      " -> " & e.after

suite "NPC-M21: a package that keeps one recorded tag commit is not a revival":

  test "tag-removed and history-rewritten, no revived; v2.0.0 is offered after the cool-down":
    var w = newWorld("m21-surviving")
    let f = newFixture("m21-surviving")
    let repo = f.newRepo("nim/lib.git")
    let c1 = repo.commit(@[nimbleFile("lib"),
      file("src/lib.nim", "proc v*(): int = 1\n")])
    repo.tag("v1.0.0")
    let c2 = repo.commit(@[nimbleFile("lib"),
      file("src/lib.nim", "proc v*(): int = 11\n")], date = 1_700_000_100)
    repo.tag("v1.1.0")
    repo.publish()
    let reg = f.newRepo("nim-lang/packages.git")
    let rc = reg.commit(@[packagesJson(@[("lib", f.url("nim/lib.git"))])])
    reg.publish()
    let ss = parseSourceSet(sourceSetText(f.url("nim-lang/packages.git"), rc,
      "\n[policy]\ncooldown_days = 7\n"), "s.toml")
    let work = createTempDir("npc-m21-surviving-", "")
    let t0 = uint64(daysAgo(40))

    proc generation(at: uint64; name, previous: string): GenerationResult =
      result = generate(f.genConfig(ss, at, work / "state",
        previous = (if previous.len > 0: work / previous else: ""),
        outputDir = work / name))
      checkpoint name & ": " & kinds(result).join("; ") & " | " &
        result.diagnostics.join("; ")

    let g0 = generation(t0, "g0", "")
    check not g0.built.hasPackage("lib")
    let g1 = generation(t0 + 8 * Day, "g1", "g0")
    check g1.built.envelopeOf("lib").versions.len == 2
    publishGeneration(w, work / "g1", "g1")

    # `main` rewritten from v1.0.0's commit: v1.1.0's commit is on no branch
    # and no tag any more; v2.0.0 is cut on the new `main`.
    discard git(repo, "checkout", "-q", "-B", "main", c1)
    discard git(repo, "tag", "-d", "v1.1.0")
    let c3 = repo.commit(@[nimbleFile("lib"),
      file("src/lib.nim", "proc v*(): int = 2\n")], "rewritten",
      date = 1_700_100_000)
    repo.tag("v2.0.0", date = 1_700_100_000)
    repo.publish()
    check git(repo, "rev-parse", "HEAD^") == c1

    let at2 = t0 + 9 * Day
    let g2 = generation(at2, "g2", "g1")
    for e in g2.events: check e.kind != oeRevived
    check kinds(g2).sorted() == sorted(@[
      "tag-removed lib v1.1.0 " & c2 & " -> ",
      "history-rewritten lib v1.1.0 " & c2 & " -> "])
    let env2 = g2.built.envelopeOf("lib")
    check env2.origins.len == 1
    check env2.registryOrigin == 0
    check env2.versions.len == 2
    let waiting = g2.built.observationOf("lib").held
    check waiting.len == 1
    check waiting[0].commit == c3
    publishGeneration(w, work / "g2", "g2")

    # Still held six days after its first sighting.
    let g2b = generation(t0 + 15 * Day, "g2b", "g2")
    check g2b.built.envelopeOf("lib").versions.len == 2
    for e in g2b.events: check e.kind != oeRevived
    publishGeneration(w, work / "g2b", "g2b")

    # Seven days after: recorded from the recorded origin, and offered.
    let g3 = generation(t0 + 16 * Day, "g3", "g2b")
    for e in g3.events: check e.kind != oeRevived
    let env3 = g3.built.envelopeOf("lib")
    check env3.origins.len == 1
    var found = false
    for v in env3.versions:
      if v.commit == c3:
        found = true
        check v.origin == 0
        check v.version.tag == "v2.0.0"
        check v.firstSeen == at2
    check found
    publishGeneration(w, work / "g3", "g3")

    let s = freshSolve(g3.built, "lib", ">= 1.0")
    check s.chosen.getOrDefault("nimble:lib") == "2.0.0"
    for p in s.input.packages:
      for c in p.candidates:
        if c.record.commit == c3:
          check c.offered
          for x in c.exclusions:
            checkpoint $x.kind & ": " & x.detail
            check x.kind != exRevivedOrigin

    let fresh = w.newProject(@[("lib", ">= 1.0")])
    let r = refreshProvisioning(fresh)
    checkpoint r.output
    check r.rc == 0
    let row = nimbleRows(fresh)["nimble:lib"]
    check row.version == "2.0.0"
    check row.coordinates.revision == c3

  test "a recorded tag commit still on a branch, every recorded tag deleted, is not a revival":
    # "Gone" is gone from the history, not untagged: v1.0.0's commit stays
    # on the rewritten `main` while both recorded tags are deleted, so no
    # recorded tag is listed at its commit and only the history shows the
    # commit is still held. Falsifying mutation: deciding from the listed
    # tags alone (no recorded tag at its recorded commit) records `revived`
    # here and moves v2.0.0 to a revival entry.
    let f = newFixture("m21-untagged-survivor")
    let repo = f.newRepo("nim/lib.git")
    let c1 = repo.commit(@[nimbleFile("lib"),
      file("src/lib.nim", "proc v*(): int = 1\n")])
    repo.tag("v1.0.0")
    let c2 = repo.commit(@[nimbleFile("lib"),
      file("src/lib.nim", "proc v*(): int = 11\n")], date = 1_700_000_100)
    repo.tag("v1.1.0")
    repo.publish()
    let reg = f.newRepo("nim-lang/packages.git")
    let rc = reg.commit(@[packagesJson(@[("lib", f.url("nim/lib.git"))])])
    reg.publish()
    let ss = parseSourceSet(sourceSetText(f.url("nim-lang/packages.git"), rc,
      "\n[policy]\ncooldown_days = 7\n"), "s.toml")
    let work = createTempDir("npc-m21-untagged-survivor-", "")
    let t0 = uint64(daysAgo(40))

    proc generation(at: uint64; name, previous: string): GenerationResult =
      result = generate(f.genConfig(ss, at, work / "state",
        previous = (if previous.len > 0: work / previous else: ""),
        outputDir = work / name))
      checkpoint name & ": " & kinds(result).join("; ") & " | " &
        result.diagnostics.join("; ")

    discard generation(t0, "g0", "")
    let g1 = generation(t0 + 8 * Day, "g1", "g0")
    check g1.built.envelopeOf("lib").versions.len == 2

    discard git(repo, "checkout", "-q", "-B", "main", c1)
    discard git(repo, "tag", "-d", "v1.0.0")
    discard git(repo, "tag", "-d", "v1.1.0")
    let c3 = repo.commit(@[nimbleFile("lib"),
      file("src/lib.nim", "proc v*(): int = 2\n")], "rewritten",
      date = 1_700_100_000)
    repo.tag("v2.0.0", date = 1_700_100_000)
    repo.publish()
    check git(repo, "rev-parse", "HEAD^") == c1

    let g2 = generation(t0 + 9 * Day, "g2", "g1")
    for e in g2.events: check e.kind != oeRevived
    check kinds(g2).sorted() == sorted(@[
      "tag-removed lib v1.0.0 " & c1 & " -> ",
      "tag-removed lib v1.1.0 " & c2 & " -> ",
      "history-rewritten lib v1.1.0 " & c2 & " -> "])
    let env2 = g2.built.envelopeOf("lib")
    check env2.origins.len == 1
    check env2.registryOrigin == 0
    let waiting = g2.built.observationOf("lib").held
    check waiting.len == 1
    check waiting[0].commit == c3
