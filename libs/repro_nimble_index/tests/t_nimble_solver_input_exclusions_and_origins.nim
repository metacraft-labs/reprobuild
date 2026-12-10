## What the solver input promises of one package's records, checked on the
## records themselves: which records a candidate excludes and why (the
## `--exclude-newer` bound, gitlinks, equal versions, snapshots), which
## origin the solve takes and how a remedy and a note name it, what a
## pseudo-version requirement selects, a requirement on `nim`, and the
## versions of a Nim gate. No solve: each case reads the solver input
## directly.

import std/[options, sequtils, strutils, tables, unittest]

import repro_nimble_index

import ./resolution_fixtures

const
  ForkUrl = "https://example.invalid/fork/r"
  RevivedAt = 1_800_000_000'u64 ## 2027-01-15T08:00:00Z

proc tagVersion(components: seq[uint64]): RecordVersion =
  RecordVersion(kind: rvkTag, components: components)

proc solverPackage(env: PackageEnvelope;
                   options = NimbleSolveOptions(excludeNewer: -1)):
    NimbleSolverPackage =
  NimbleSolverPackage(name: env.name, identity: identityOf(env.name),
    origins: env.origins, candidates: candidatesOf(env, LinuxAmd64, options))

proc inputOf(packages: seq[PackageEnvelope]; roots: seq[string];
             options = NimbleSolveOptions(excludeNewer: -1)):
    NimbleSolverInput =
  let built = buildIndex(buildInput(packages))
  var idx = openIndex(memorySource(objectTable(built)), built.rootId)
  solverInput(idx, roots, LinuxAmd64, options)

proc kinds(c: NimbleCandidate): seq[ExclusionKind] =
  c.exclusions.mapIt(it.kind)

proc repointed(): PackageEnvelope =
  ## `r` 1.0.0 from its first origin, 2.0.0 from the fork it was repointed to.
  var fork = tagged("r", "2.0.0")
  fork.origin = 1
  result = package("r", @[tagged("r", "1.0.0"), fork])
  result.origins.add PackageOrigin(url: ForkUrl, vcs: ovGit)
  result.registryOrigin = 1

proc snapshot(package, commit: string; firstSeen: uint64;
              origin = 0'u16): VersionRecord =
  result = tagged(package, "0.0.0", firstSeen = firstSeen)
  result.version = snapshotVersion(firstSeen)
  result.commit = commit
  result.origin = origin

proc refReq(name, constraint: string): RequirementEntry =
  RequirementEntry(targetKind: rtPackage, target: name, versionKind: rvRef,
    constraint: constraint, source: name & "#" & constraint)

proc nimMajorAtLeast2(): seq[ConditionNode] =
  @[ConditionNode(kind: cnNimVersion, term: nvMajor, op: opGe, ints: @[2'u64])]

suite "Nimble solver input: versions, exclusions, origins and pseudo-versions":

  test "only a name ending in a closing bracket is a feature or gate identity":
    check isFeatureIdentity("nimble:lib[extra]")
    check isFeatureIdentity(nimGateIdentity("nimble:lib", "1.0.0"))
    check not isFeatureIdentity("nimble:lib[extra")
    check not isFeatureIdentity("nimble:lib")

  test "a record first seen exactly at the --exclude-newer bound is offered":
    let r = tagged("n", "1.0.0", firstSeen = 1_750_000_000)
    let env = package("n", @[r])
    check candidate(env, r, LinuxAmd64,
      NimbleSolveOptions(excludeNewer: 1_750_000_000)).offered
    let later = candidate(env, r, LinuxAmd64,
      NimbleSolveOptions(excludeNewer: 1_749_999_999))
    check later.kinds == @[exNewer]

  test "a gitlinks record with its submodules list is offered; without, excluded":
    var withList = tagged("g", "1.0.0")
    withList.flags.incl flGitlinks
    withList.submodules = @[RecordSubmodule(path: "vendor/dep",
      url: "https://example.invalid/dep", commit: commitOf("dep"))]
    var bare = tagged("g", "1.1.0")
    bare.flags.incl flGitlinks
    let env = package("g", @[withList, bare])
    check candidate(env, withList, LinuxAmd64).offered
    check candidate(env, bare, LinuxAmd64).kinds == @[exGitlinks]

  test "an unreadable tag does not hold back a readable tag of the same version":
    var unreadable = tagged("u", "1.0.0")
    unreadable.flags.incl flUnreadable
    let cs = candidatesOf(package("u", @[tagged("u", "v1.0"), unreadable]),
      LinuxAmd64)
    check cs[0].version == "1.0.0"
    check cs[0].offered
    check cs[1].kinds == @[exUnreadable]

  test "two snapshots first seen together are ordered by commit":
    let lo = snapshot("s", "1" & '0'.repeat(39), 1_790_000_000)
    let hi = snapshot("s", "2" & '0'.repeat(39), 1_790_000_000)
    check newerSnapshot(hi, lo)
    check not newerSnapshot(lo, hi)
    let later = snapshot("s", "0" & '0'.repeat(39), 1_790_000_001)
    check newerSnapshot(later, hi)

  test "the offered snapshot is the newest of the accepted origin, not of another":
    var env = package("s", @[
      snapshot("s", commitOf("s@old"), 1_790_000_000),
      snapshot("s", commitOf("s@fork"), 1_795_000_000, origin = 1)])
    env.origins.add PackageOrigin(url: "https://example.invalid/fork/s",
      vcs: ovGit)
    let cs = candidatesOf(env, LinuxAmd64)
    check cs[0].offered
    check cs[1].kinds == @[exOtherOrigin]
    check offeredSnapshot(solverPackage(env)) == 0

  test "a superseded snapshot is not the one any version admits":
    let env = package("s", @[
      snapshot("s", commitOf("s@older"), 1_790_000_000),
      snapshot("s", commitOf("s@newer"), 1_795_000_000)])
    let pkg = solverPackage(env)
    check pkg.candidates[0].kinds == @[exSnapshotSuperseded]
    check offeredSnapshot(pkg) == 1
    let input = inputOf(@[env], @["s"])
    check anyVersionRange(input, "s") == pkg.candidates[1].version
    # Every snapshot excluded: none is offered.
    let bounded = solverPackage(env,
      NimbleSolveOptions(excludeNewer: 1_780_000_000))
    check offeredSnapshot(bounded) == -1

  test "an origin URL names the same origin with or without `.git`":
    check sameOriginText("https://Example.invalid/o/r.git",
      "https://example.invalid/o/r/")
    check sameOriginText("https://example.invalid/o/r.git?subdir=p",
      "https://example.invalid/o/r?subdir=p")
    check not sameOriginText("https://example.invalid/o/r",
      "https://example.invalid/o/s")
    check originOf(repointed(), ForkUrl & ".git", 0) == 1

  test "of entries sharing the locked URL, the one holding the locked commit is taken":
    let url = "https://example.invalid/nim/r"
    var before = tagged("r", "1.0.0")
    var after = tagged("r", "1.1.0")
    after.origin = 1
    var env = package("r", @[before, after])
    env.origins.add PackageOrigin(url: url, vcs: ovGit, revivedAt: RevivedAt)
    var options = NimbleSolveOptions(excludeNewer: -1)
    options.acceptedOrigins["r"] = url
    options.acceptedCommits["r"] = after.commit
    check acceptedOrigin(env, options) == 1
    options.acceptedCommits["r"] = before.commit
    check acceptedOrigin(env, options) == 0

  test "the policy table of a revival entry names its revival time":
    let table = policyTable("r", "acme/index", origin = "https://h.invalid/r",
      revivedAt = RevivedAt)
    check "\norigin = \"https://h.invalid/r\"" in table
    check "\nrevived = \"2027-01-15T08:00:00Z\"" in table
    check "revived" notin policyTable("r", "acme/index",
      origin = "https://h.invalid/r")

  test "a repointed-origin remedy names the project's catalogs file":
    var options = NimbleSolveOptions(excludeNewer: -1)
    options.catalogsFile = "project/catalogs.toml"
    let cs = candidatesOf(repointed(), LinuxAmd64, options)
    check cs[1].kinds == @[exOtherOrigin]
    check "to take it, add to project/catalogs.toml:" in cs[1].exclusions[0].detail
    let plain = candidatesOf(repointed(), LinuxAmd64)
    check "to take it, add to repro-catalogs.toml:" in
      plain[1].exclusions[0].detail

  test "`#<tag>` names the tag version spelled so":
    let pkg = solverPackage(package("y", @[tagged("y", "v1.2.0"),
      tagged("y", "1.3.0")]))
    let m = matchPseudo(pkg, refReq("y", "v1.2.0"))
    check m.found
    check m.index == 0
    check m.range == "=1.2.0"
    check not matchPseudo(pkg, refReq("y", "v9.9.9")).found

  test "an abbreviation matching two commits names neither; a longer one names one":
    let c1 = "abcd1" & '0'.repeat(35)
    let c2 = "abcd2" & '0'.repeat(35)
    let pkg = solverPackage(package("y", @[
      pseudo("y", rvkCommit, "", c1), pseudo("y", rvkCommit, "", c2)]))
    let ambiguous = matchPseudo(pkg, commitReq("y", "abcd"))
    check not ambiguous.found
    check "matches 2 commits" in ambiguous.why
    let one = matchPseudo(pkg, commitReq("y", "abcd2"))
    check one.found
    check one.index == 1
    check one.range == "#commit/" & c2

  test "a commit requirement matches whatever its case":
    let c1 = "abcd1" & '0'.repeat(35)
    let pkg = solverPackage(package("y", @[tagged("y", "1.0.0"),
      pseudo("y", rvkCommit, "", c1)]))
    let m = matchPseudo(pkg, commitReq("y", "ABCD1"))
    check m.found
    check m.index == 1
    check m.range == "#commit/" & c1

  test "a requirement on `nim` is not followed as a package":
    let input = inputOf(@[package("a", @[tagged("a", "1.0.0",
      @[req("nim", ">= 1.6.0"), req("b")])]),
      package("b", @[tagged("b", "1.0.0")])], @["a"])
    check input.missing.len == 0
    check "nim" notin input.reachedBy
    check input.packages.mapIt(it.name) == @["a", "b"]

  test "a Nim gate keeps every Nim version when its `nim` entry has no range":
    let input = NimbleSolverInput(platform: LinuxAmd64)
    let anyNim = SolverRequirement(entry: req("nim",
      condition = nimMajorAtLeast2()), package: "nim", nimGated: true)
    let gate = nimGateVersionDependencies(input, @[], @[anyNim], "nim",
      @["1.6.14", "2.0.8"])
    check gate.mapIt(it[0]) == @["1.6.14", "2.0.8"]
    # A ranged entry whose condition holds does leave a version out.
    var ranged = anyNim
    ranged.range = ">= 2.2.0"
    check nimGateVersionDependencies(input, @[], @[ranged], "nim",
      @["1.6.14", "2.0.8"]).mapIt(it[0]) == @["1.6.14"]

  test "a version read by a probe on one platform only is reported":
    var limited = tagged("p", "1.4.0")
    limited.flags.incl flPlatformLimited
    limited.flags.incl flUsesProbe
    limited.probePlatform = "linux-amd64"
    let notes = versionReadNotes(package("p", @[tagged("p", "1.3.0"), limited]))
    check notes == @["  1.4.0: read by a probe on linux-amd64 only " &
      "(platform_limited)"]

  test "only an origin after the first is labelled repointed":
    let env = repointed()
    check originLabel(env.origins, 0) ==
      "https://example.invalid/nim/r (the first recorded)"
    check originLabel(env.origins, 1, 1) ==
      ForkUrl & " (repointed, the registry's now)"

  test "a package whose origin the project accepted gets no origin note":
    check originCandidateNotes(inputOf(@[repointed()], @["r"])).len == 1
    var options = NimbleSolveOptions(excludeNewer: -1)
    options.acceptances["r"] = SourceAcceptance(package: "r", origin: ForkUrl,
      at: "repro-catalogs.toml:3", what: "[[policy]]")
    let input = inputOf(@[repointed()], @["r"], options)
    let pkg = input.packages[input.packageOf("r")]
    check pkg.candidates[0].kinds == @[exOtherOrigin]
    check pkg.candidates[1].offered
    check originCandidateNotes(input).len == 0

  test "a name the closure did not reach has no package":
    let input = inputOf(@[package("a", @[tagged("a", "1.0.0")])], @["a"])
    check input.packageOf("A") == 0
    check input.packageOf("elsewhere") == -1
