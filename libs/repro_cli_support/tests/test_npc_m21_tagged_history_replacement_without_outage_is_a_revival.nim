## NPC-M21 verification
## `test_npc_m21_tagged_history_replacement_without_outage_is_a_revival`
## (NPC-AREQ4 `revived`, NPC-AREQ16; threat model T8, G41, R5; operator
## decision R5, option (b), 2026-11-25).
##
## `lib` has tags v1.0.0 and v1.1.0, recorded at generation 1. Between
## generations 1 and 2 its origin is replaced by unrelated history with a
## tag v2.0.0, and no generation in between sees it fail to answer: every
## observation answers. Generation 2 records `revived` (once, not again at
## generation 3) beside `tag-removed` and `history-rewritten`, and a revival
## origin entry; v2.0.0, admitted after `cooldown_days`, names that entry.
## A fresh solve of `lib >= 1.0` takes 1.1.0 and excludes v2.0.0 as
## `revived-origin`, whose remedy is NPC-M17's `[[policy]]` table naming the
## revival entry. A project locked at 1.1.0 keeps it on refresh and prints
## that table; with the table committed, the refresh takes v2.0.0, and
## `repro lock diff` shows the event.
##
## The origin and the index are real git repositories served by the HTTPS
## fixture, the generations are the real generator's, and the lock verbs
## are the built `repro`.
##
## Falsifying mutation (recorded in the plan): treating the no-outage case as
## `history-rewritten` only (the NPC-M15 rule) records no `revived`, and
## v2.0.0, a record of the first-recorded origin, is offered after the
## cool-down: the fresh solve takes it, and the test fails.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[os, osproc, strutils, tables, tempfiles, unittest]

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

proc printedTable(output: string): string =
  ## The `[[policy]]` table a remedy printed: the indented lines under the
  ## first "add to ...:".
  var lines = output.splitLines()
  var i = 0
  while i < lines.len and not (lines[i].endsWith(":") and
      "add to " in lines[i]):
    inc i
  inc i
  var table: seq[string]
  while i < lines.len and lines[i].startsWith("          "):
    table.add lines[i].strip()
    inc i
  table.join("\n")

suite "NPC-M21: a tagged history replaced with no outage observed is a revival":

  test "revived is recorded once; v2.0.0 is excluded as revived-origin until the policy accepts it":
    var w = newWorld("m21-replaced")
    let f = newFixture("m21-replaced")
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
    let work = createTempDir("npc-m21-replaced-", "")
    let t0 = uint64(daysAgo(40))

    proc generation(at: uint64; name, previous: string): GenerationResult =
      result = generate(f.genConfig(ss, at, work / "state",
        previous = (if previous.len > 0: work / previous else: ""),
        outputDir = work / name))
      checkpoint name & ": " & kinds(result).join("; ") & " | " &
        result.diagnostics.join("; ")

    # First sighting at g0, recorded at g1 after the cool-down.
    let g0 = generation(t0, "g0", "")
    check not g0.built.hasPackage("lib")
    let g1 = generation(t0 + 8 * Day, "g1", "g0")
    check g1.built.envelopeOf("lib").versions.len == 2
    check g1.built.observationOf("lib").state == osAnswering
    publishGeneration(w, work / "g1", "g1")
    let dir = w.newProject(@[("lib", ">= 1.0")])
    let locked = refreshProvisioning(dir)
    checkpoint locked.output
    check locked.rc == 0
    check nimbleRows(dir)["nimble:lib"].version == "1.1.0"
    let oldLock = work / "old.lock"
    copyFile(dir / "repro.lock", oldLock)

    # The origin is replaced, between two generations, by unrelated
    # history: an orphan root as `main`, both recorded tags deleted, a tag
    # v2.0.0. Nothing observes it not answering.
    discard git(repo, "checkout", "-q", "--orphan", "replaced")
    let j1 = repo.commit(@[nimbleFile("lib"),
      file("src/lib.nim", "proc v*(): int = 666\n")], "replaced",
      date = 1_700_100_000)
    discard git(repo, "branch", "-M", "main")
    discard git(repo, "tag", "-d", "v1.0.0")
    discard git(repo, "tag", "-d", "v1.1.0")
    repo.tag("v2.0.0", date = 1_700_100_000)
    repo.publish()

    let at2 = t0 + 9 * Day
    let g2 = generation(at2, "g2", "g1")
    var revived = 0
    for e in g2.events:
      if e.kind == oeRevived:
        inc revived
        check e.package == "lib"
        check e.version == ""
        check e.before == "answering"
        check e.after == f.url("nim/lib.git")
        check e.observedAt == at2
    check revived == 1
    check ("tag-removed lib v1.0.0 " & c1 & " -> ") in kinds(g2)
    check ("tag-removed lib v1.1.0 " & c2 & " -> ") in kinds(g2)
    check ("history-rewritten lib v1.0.0 " & c1 & " -> ") in kinds(g2)
    check ("history-rewritten lib v1.1.0 " & c2 & " -> ") in kinds(g2)
    check g2.events.len == 5
    let env2 = g2.built.envelopeOf("lib")
    require env2.origins.len == 2
    check env2.origins[0].revivedAt == 0
    check env2.origins[1].revivedAt == at2
    check env2.origins[1].url == env2.origins[0].url
    check env2.registryOrigin == 1
    check env2.versions.len == 2
    let waiting = g2.built.observationOf("lib").held
    check waiting.len == 1
    check waiting[0].commit == j1
    publishGeneration(w, work / "g2", "g2")

    # After the cool-down v2.0.0 is recorded, naming the revival entry; the
    # event is not recorded again.
    let g3 = generation(t0 + 16 * Day, "g3", "g2")
    for e in g3.events: check e.kind != oeRevived
    let env3 = g3.built.envelopeOf("lib")
    check env3.origins.len == 2
    var found = false
    for v in env3.versions:
      if v.commit == j1:
        found = true
        check v.origin == 1
        check v.version.tag == "v2.0.0"
        check v.firstSeen == at2
      else:
        check v.origin == 0
    check found
    check env3.versions.len == 3
    publishGeneration(w, work / "g3", "g3")

    # A fresh solve takes 1.1.0; v2.0.0 is excluded as `revived-origin`,
    # and the remedy is the `[[policy]]` table naming the revival entry.
    let s = freshSolve(g3.built, "lib", ">= 1.0")
    check s.chosen.getOrDefault("nimble:lib") == "1.1.0"
    let origin = env3.origins[0].url
    var excluded = 0
    for p in s.input.packages:
      for c in p.candidates:
        if c.record.commit == j1:
          check not c.offered
          for x in c.exclusions:
            checkpoint $x.kind & ": " & x.detail
            if x.kind == exRevivedOrigin:
              inc excluded
              for l in policyTable("lib", "<the nimble-index import's repo>",
                  origin, at2).splitLines():
                check l in x.detail
    check excluded == 1

    # Through the lock verbs: the locked project keeps 1.1.0 and prints the
    # table; with it committed, the refresh takes v2.0.0.
    let kept = refreshProvisioning(dir)
    checkpoint kept.output
    check kept.rc == 0
    check nimbleRows(dir)["nimble:lib"].version == "1.1.0"
    check nimbleRows(dir)["nimble:lib"].coordinates.revision == c2
    let expected = policyTable("lib", IndexRepo, origin, at2)
    check printedTable(kept.output) == expected
    writeFile(dir / "repro-catalogs.toml",
      readFile(dir / "repro-catalogs.toml") & "\n" & expected & "\n")
    let moved = refreshProvisioning(dir)
    checkpoint moved.output
    check moved.rc == 0
    let row = nimbleRows(dir)["nimble:lib"]
    check row.version == "2.0.0"
    check row.coordinates.revision == j1
    check row.coordinates.url == origin

    let diff = lockDiff(oldLock, dir / "repro.lock")
    checkpoint diff.output
    check "nimble:lib: version 1.1.0 -> 2.0.0 (upgrade)" in diff.output
    var eventLines = 0
    for l in diff.output.splitLines():
      if "revived nimble:lib" in l: inc eventLines
    check eventLines == 1
