## ``repro test`` ends with the run's test counts
## (``repro_cli_support/test_counts`` states the rule).
##
## A passing ``repro test`` used to print only the build progress bar and
## the certificate line: nothing said how many tests ran, passed, failed or
## were skipped, and nothing told a test that ran from a cache hit, so a
## green run that ran nothing looked exactly like a tested one. A run that
## executes tests now ends with exactly one line
##
## ``TEST-COUNTS: executed=N passed=N failed=N skipped=N cached=N total=N unit=test-commands``
##
## counting the selection's test commands from the engine's own per-action
## outcome.
##
## The counts are checked against what really ran, not against a predicted
## cache pattern: every edge appends to its OWN marker file each time its
## process runs (``certificate_marking_fixture``'s tool), so after every run
## ``executed`` must equal the number of test markers that grew, and the
## stems whose markers grew must be the ones expected to run. (The tool
## reads and appends its marker, which the engine observes, so an edge that
## ran is run once more by the next run before its cache settles;
## ``settle`` runs the unchanged project until a run executes nothing.)
##
## Through the built ``repro``, on a real project:
##   1. two test commands, first run: both executed and passed;
##   2. once settled, an unchanged run executes nothing: ``executed=0
##      cached=2`` -- a reused result is never counted as executed;
##   3. one input edited: that test executes;
##   4. one test fails: it is executed and failed, the exit status is not 0;
##   5. ``--no-certify`` (the path that issues nothing) prints the same line;
##   6. a run that executes nothing (``--dry-run``) prints none;
##   7. a test whose prerequisite build step fails is skipped, neither passed
##      nor failed, and the build step itself is not counted;
##   8. with two certificate-producing nodes, each gets its own breakdown
##      under a prefix the total does not share, and there is still exactly
##      one ``TEST-COUNTS:`` line, so a log reader summing those lines counts
##      the run once.
## The fixture directory is outside any workspace, so the default
## (certifying) run issues no certificate; it still runs the tests and
## still ends with the count. No mock: real files, a real provider compile
## and evaluation, real engine runs.

import std/[os, sets, strutils, tables, unittest]

import certificate_marking_fixture

type Counted = object
  code: int
  output: string
  counts: Table[string, string]
  ran: HashSet[string]
    ## The stems whose process ran in this run (their marker grew).

proc countLines(output: string): seq[string] =
  for line in output.splitLines:
    if line.startsWith("TEST-COUNTS:"):
      result.add(line)

proc fields(line: string): Table[string, string] =
  for word in line.splitWhitespace:
    let eq = word.find('=')
    if eq > 0:
      result[word[0 ..< eq]] = word[eq + 1 .. ^1]

proc onlyCounts(output: string): Table[string, string] =
  ## The fields of the run's one ``TEST-COUNTS:`` line. The line must open
  ## with ``executed passed failed skipped`` in that order, the form the
  ## CI-test-coverage auditor parses.
  let found = countLines(output)
  check found.len == 1
  if found.len != 1:
    return
  let words = found[0].splitWhitespace
  check words.len >= 5
  if words.len < 5:
    return
  check words[1].startsWith("executed=")
  check words[2].startsWith("passed=")
  check words[3].startsWith("failed=")
  check words[4].startsWith("skipped=")
  result = fields(found[0])
  check result.getOrDefault("unit") == "test-commands"

proc n(counts: Table[string, string]; key: string): int =
  try: parseInt(counts.getOrDefault(key, "-1"))
  except ValueError: -1

proc markerLines(project, stem: string): int =
  let path = project / "marks" / (stem & ".log")
  if fileExists(path): readFile(path).splitLines.len - 1 else: 0

proc edge(stem, input: string): string =
  ## A ``build:`` line: edge ``<stem>`` copying ``input`` to
  ## ``build/<stem>-out``, marking ``marks/<stem>.log`` each time it runs.
  "    let " & stem & " = certTool(actionId = \"" & stem & "\",\n" &
    "      input = \"" & input & "\",\n" &
    "      output = \"build/" & stem & "-out\",\n" &
    "      marker = \"marks/" & stem & ".log\")\n"

proc writeProject(project: string; stems: openArray[string];
                  extra: string) =
  var lines = ""
  for stem in stems:
    let src = project / "src" / (stem & ".txt")
    createDir(src.parentDir)
    if not fileExists(src):
      writeFile(src, stem & " v1\n")
    lines.add(edge(stem, "src/" & stem & ".txt"))
  writeCertProject(project, "countPkg", [], lines & extra)

proc run(fx: CertFixture; project: string; stems, tests: openArray[string];
         args: openArray[string] = []): Counted =
  ## One ``repro test`` with ``args``; ``stems`` are every edge with a
  ## marker, ``tests`` the test commands among them.
  var before = initTable[string, int]()
  for stem in stems:
    before[stem] = markerLines(project, stem)
  let res = fx.runRepro(project, @["test", "--tool-provisioning=path"] &
    @args)
  checkpoint(res.output)
  result.code = res.code
  result.output = res.output
  result.counts = onlyCounts(res.output)
  for stem in stems:
    if markerLines(project, stem) > before[stem]:
      result.ran.incl(stem)
  var testsRan = 0
  for stem in tests:
    if stem in result.ran:
      inc testsRan
  # Exact: ``executed`` is what this run launched, and every test command
  # is in exactly one of executed, cached and skipped.
  check result.counts.n("executed") == testsRan
  check result.counts.n("executed") ==
    result.counts.n("passed") + result.counts.n("failed")
  check result.counts.n("total") == tests.len
  check result.counts.n("executed") + result.counts.n("cached") +
    result.counts.n("skipped") == tests.len

proc settle(fx: CertFixture; project: string;
            stems, tests: openArray[string]): Counted =
  ## Run the unchanged project until a run executes nothing.
  for _ in 0 ..< 4:
    result = fx.run(project, stems, tests)
    check result.code == 0
    if result.counts.n("executed") == 0:
      return
  checkpoint("the unchanged project never settled")
  check false

suite "t_repro_test_ends_with_test_counts":
  test "t_repro_test_ends_with_test_counts":
    let fx = newCertFixture("repro-test-counts")
    defer: removeDir(fx.root)
    let project = fx.root / "project"
    let tests = ["unit", "integration"]
    writeProject(project, tests,
      "    discard aggregate(\"test\", @[unit, integration])\n")

    # 1. First run: both test commands execute.
    let first = fx.run(project, tests, tests)
    check first.code == 0
    check first.ran == toHashSet(tests)
    check first.counts.n("passed") == 2
    check first.counts.n("cached") == 0

    # 2. Unchanged, once settled: nothing executes, and the line says so.
    let settled = fx.settle(project, tests, tests)
    check settled.ran.len == 0
    check settled.counts.n("cached") == 2
    check settled.counts.n("skipped") == 0

    # 3. One input edited: that test runs.
    writeFile(project / "src" / "unit.txt", "unit v2\n")
    let edited = fx.run(project, tests, tests)
    check edited.code == 0
    check "unit" in edited.ran
    check edited.counts.n("failed") == 0
    discard fx.settle(project, tests, tests)

    # 4. One test fails: executed and failed.
    writeFile(project / "src" / "integration.txt", "integration FAIL\n")
    let failing = fx.run(project, tests, tests)
    check failing.code != 0
    check failing.counts.n("failed") == 1
    check failing.counts.n("skipped") == 0
    check "integration" in failing.ran

    # 5. ``--no-certify`` counts the same way.
    writeFile(project / "src" / "integration.txt", "integration v2\n")
    let uncertified = fx.run(project, tests, tests, ["--no-certify"])
    check uncertified.code == 0
    check "integration" in uncertified.ran
    check uncertified.counts.n("failed") == 0
    discard fx.settle(project, tests, tests)

    # 6. A dry run executes nothing and counts nothing.
    let dry = fx.runRepro(project, ["test", "--dry-run",
      "--tool-provisioning=path"])
    checkpoint(dry.output)
    check dry.code == 0
    check countLines(dry.output).len == 0

    # 7. A failed prerequisite: ``gen`` is a build step, not a test; the
    # ``downstream`` test reads what it writes. With ``gen`` failing,
    # ``downstream`` never runs and is skipped; ``gen`` is not counted.
    let chainTests = ["unit", "downstream"]
    let chainStems = ["unit", "gen", "downstream"]
    writeProject(project, ["unit", "gen"],
      edge("downstream", "build/gen-out") &
      "    discard gen\n" &
      "    discard aggregate(\"test\", @[unit, downstream])\n")
    writeFile(project / "src" / "gen.txt", "gen FAIL\n")
    let blocked = fx.run(project, chainStems, chainTests)
    check blocked.code != 0
    check "downstream" notin blocked.ran
    check blocked.counts.n("skipped") == 1
    check blocked.counts.n("failed") == 0
    writeFile(project / "src" / "gen.txt", "gen v1\n")
    let unblocked = fx.run(project, chainStems, chainTests)
    check unblocked.code == 0
    check "downstream" in unblocked.ran
    check unblocked.counts.n("skipped") == 0

    # 8. Two certificate-producing nodes: a breakdown each, one total.
    writeProject(project, tests,
      "    discard aggregate(\"test\", @[unit, integration])\n" &
      "    certificate \"fast\", aggregate(\"fast\", @[unit])\n")
    discard fx.settle(project, tests, tests)
    writeFile(project / "src" / "unit.txt", "unit v3\n")
    let nodes = fx.run(project, tests, tests)
    check nodes.code == 0
    check "unit" in nodes.ran
    var breakdowns = initTable[string, Table[string, string]]()
    for line in nodes.output.splitLines:
      const prefix = "repro test: counts for '"
      if line.startsWith(prefix):
        let name = line[prefix.len ..< line.find('\'', prefix.len)]
        breakdowns[name] = fields(line)
    checkpoint($breakdowns)
    check breakdowns.len == 2
    check breakdowns.getOrDefault("test").n("total") == 2
    check breakdowns.getOrDefault("test").n("executed") ==
      nodes.counts.n("executed")
    check breakdowns.getOrDefault("fast").n("total") == 1
    check breakdowns.getOrDefault("fast").n("executed") == 1
