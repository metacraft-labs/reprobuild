## ``repro test <bare test name>`` runs that test's command, not only the
## step that builds it.
##
## A recipe that declares a test in the two-edge shape -- a build edge that
## produces the test program and owns its implicit target name (the
## program's basename), and an execute edge ``<pkg>.test_execute.<stem>`` in
## the ``test`` collection that runs it -- gave ``repro test <stem>`` the
## BUILD edge: the bare name resolved to its implicit name. The run built the
## program, never ran it, counted the build edge as a test command and
## reported ``executed=1 passed=1``, for a test whose command fails.
##
## ``repro test foo`` builds and runs ``foo``. A bare name that names a
## member of the ``test`` collection (the ``test#<name>`` member shorthand)
## selects that member.
##
## Through the built ``repro``, on a real project (a real provider compile and
## evaluation, real engine runs, nothing mocked):
##   0. control: ``repro build <stem>`` still builds the program only -- the
##      bare name does name the build edge, so the cases below test the
##      selection ``repro test`` makes, not a fixture that never had the bug;
##   1. a failing test by bare name (``--no-certify``, the issue's form):
##      its command runs (its run marker grows), the run fails, and the
##      counts say ``failed=1``, never ``passed=1``;
##   2. the same through the default, certifying path;
##   3. a passing test by bare name: its command runs and writes its result,
##      and the counts say ``executed=1 passed=1``;
##   4. two bare names: both commands run, one passes and one fails;
##   5. a test held by a collection nested in ``test`` (``test`` collects
##      ``unit``, which collects the execute edges): the bare name still
##      runs the command.
## The certifying run's closing diagnostic names the selector as typed
## (``bad``), never the member spelling it was mapped to.

import std/[os, strutils, tables, unittest]

import certificate_marking_fixture

proc writeExecutable(path, content: string) =
  createDir(path.parentDir)
  writeFile(path, content)
  setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec,
    fpGroupRead, fpGroupExec, fpOthersRead, fpOthersExec})

proc writeSpecTools(binDir: string) =
  ## ``spec-cc`` "compiles" a test: copies ``--source`` to ``--output``. It
  ## always succeeds. ``spec-run`` runs a compiled test: it marks that it
  ## ran, runs the program with ``sh``, and writes ``--result`` only when the
  ## program exits 0. Each appends to its own ``--marker``, so a case can tell
  ## which of the two steps a run launched.
  const argLoop =
    "while [ \"$#\" -gt 0 ]; do\n" &
    "  case \"$1\" in\n" &
    "    --source) source=$2; shift 2 ;;\n" &
    "    --output) output=$2; shift 2 ;;\n" &
    "    --binary) binary=$2; shift 2 ;;\n" &
    "    --result) result=$2; shift 2 ;;\n" &
    "    --marker) marker=$2; shift 2 ;;\n" &
    "    *) echo \"unknown arg $1\" >&2; exit 64 ;;\n" &
    "  esac\n" &
    "done\n" &
    "mkdir -p \"$(dirname \"$marker\")\"\n" &
    "printf 'ran\\n' >> \"$marker\"\n"
  writeExecutable(binDir / "spec-cc",
    "#!/bin/sh\nset -eu\n" &
    "if [ \"${1:-}\" = \"--version\" ]; then echo 'spec-cc 1.0.0'; exit 0; fi\n" &
    "source= output= marker=\n" & argLoop &
    "mkdir -p \"$(dirname \"$output\")\"\n" &
    "cp \"$source\" \"$output\"\n")
  writeExecutable(binDir / "spec-run",
    "#!/bin/sh\nset -eu\n" &
    "if [ \"${1:-}\" = \"--version\" ]; then echo 'spec-run 1.0.0'; exit 0; fi\n" &
    "binary= result= marker=\n" & argLoop &
    "if ! sh \"$binary\"; then echo \"spec-run: $binary failed\" >&2; exit 1; fi\n" &
    "mkdir -p \"$(dirname \"$result\")\"\n" &
    "printf 'passed\\n' > \"$result\"\n")

const specCcInterface = "import repro_project_dsl\n\n" &
  "defineCliInterface specCc, \"spec-cc\":\n" &
  "  call:\n" &
  "    flag source is string, alias = \"--source\", role = input, required = true\n" &
  "    flag output is string, alias = \"--output\", role = output, required = true\n" &
  "    flag marker is string, alias = \"--marker\", required = true\n" &
  "    outputs output\n"

const specRunInterface = "import repro_project_dsl\n\n" &
  "defineCliInterface specRun, \"spec-run\":\n" &
  "  call:\n" &
  "    flag binary is string, alias = \"--binary\", role = input, required = true\n" &
  "    flag report is string, alias = \"--result\", role = output, required = true\n" &
  "    flag marker is string, alias = \"--marker\", required = true\n" &
  "    outputs report\n"

proc specLines(stem: string): string =
  ## The two-edge test shape: ``<stem>Build`` compiles ``tests/<stem>.sh`` to
  ## ``build/test-bin/<stem>`` (implicit target name ``<stem>``), and
  ## ``<stem>Run`` (``specpkg.test_execute.<stem>``) runs it. The run edge
  ## depends on the build edge through the program it reads.
  "    let " & stem & "Build = specCc(actionId = \"specpkg.test_build." &
    stem & "\",\n" &
    "      source = \"tests/" & stem & ".sh\",\n" &
    "      output = \"build/test-bin/" & stem & "\",\n" &
    "      marker = \"marks/build-" & stem & ".log\")\n" &
    "    let " & stem & "Run = specRun(actionId = \"specpkg.test_execute." &
    stem & "\",\n" &
    "      binary = \"build/test-bin/" & stem & "\",\n" &
    "      report = \"build/results/" & stem & ".result\",\n" &
    "      marker = \"marks/run-" & stem & ".log\")\n" &
    "    discard " & stem & "Build\n"

proc writeSpecProject(project: string; nested = false) =
  createDir(project / "reprobuild" / "packages")
  # One interface module per tool, named after it: ``uses: "spec-cc"``
  # imports ``reprobuild/packages/spec_cc``.
  writeFile(project / "reprobuild" / "packages" / "spec_cc.nim",
    specCcInterface)
  writeFile(project / "reprobuild" / "packages" / "spec_run.nim",
    specRunInterface)
  createDir(project / "tests")
  writeFile(project / "tests" / "good.sh", "exit 0\n")
  writeFile(project / "tests" / "bad.sh",
    "echo 'bad: the test fails' >&2\nexit 1\n")
  writeFile(project / "repro.nim",
    "import repro_project_dsl\n\n" &
    "package specpkg:\n" &
    "  usesImportPath \"reprobuild/packages\"\n" &
    "  uses:\n" &
    "    \"spec-cc >=1.0 <2.0\"\n" &
    "    \"spec-run >=1.0 <2.0\"\n\n" &
    "  build:\n" & specLines("good") & specLines("bad") &
    (if nested:
      "    let unit = collect(\"unit\", @[goodRun, badRun])\n" &
      "    discard collect(\"test\", targets = @[unit])\n"
    else:
      "    discard collect(\"test\", @[goodRun, badRun])\n"))

proc marks(project, name: string): int =
  let path = project / "marks" / (name & ".log")
  if fileExists(path): readFile(path).splitLines.len - 1 else: 0

proc countsOf(output: string): Table[string, int] =
  ## The fields of the run's one ``TEST-COUNTS:`` line.
  var found = 0
  for line in output.splitLines:
    if line.startsWith("TEST-COUNTS:"):
      inc found
      for word in line.splitWhitespace:
        let eq = word.find('=')
        if eq > 0:
          try: result[word[0 ..< eq]] = parseInt(word[eq + 1 .. ^1])
          except ValueError: discard
  check found == 1

suite "t_repro_test_bare_name_runs_the_test_command":
  test "t_repro_test_bare_name_runs_the_test_command":
    let fx = newCertFixture("repro-test-bare-name")
    defer: removeDir(fx.root)
    writeSpecTools(fx.binDir)
    let project = fx.root / "project"
    writeSpecProject(project)

    # 0. Control: the bare name names the build edge, so ``repro build``
    # compiles the test and does not run it.
    let built = fx.runRepro(project, ["build", "--tool-provisioning=path",
      "bad"])
    checkpoint(built.output)
    check built.code == 0
    check marks(project, "build-bad") >= 1
    check marks(project, "run-bad") == 0

    # 1. A failing test by bare name, ``--no-certify``: its command runs and
    # fails, and the counts say so.
    let failing = fx.runRepro(project, ["test", "--no-certify",
      "--tool-provisioning=path", "bad"])
    checkpoint(failing.output)
    check failing.code != 0
    check marks(project, "run-bad") == 1
    let failingCounts = countsOf(failing.output)
    check failingCounts.getOrDefault("passed", -1) == 0
    check failingCounts.getOrDefault("failed", -1) == 1
    check failingCounts.getOrDefault("executed", -1) == 1
    check failingCounts.getOrDefault("total", -1) == 1

    # 2. The same through the default, certifying path. A failed command is
    # never cached, so it runs again.
    let certifying = fx.runRepro(project, ["test",
      "--tool-provisioning=path", "bad"])
    checkpoint(certifying.output)
    check certifying.code != 0
    check marks(project, "run-bad") == 2
    let certifyingCounts = countsOf(certifying.output)
    check certifyingCounts.getOrDefault("passed", -1) == 0
    check certifyingCounts.getOrDefault("failed", -1) == 1
    check certifyingCounts.getOrDefault("total", -1) == 1
    check "no certificate for 'bad'" in certifying.output
    check "'test#bad'" notin certifying.output

    # 3. A passing test by bare name: its command runs and writes its
    # result, and only that is counted as passed.
    let passing = fx.runRepro(project, ["test", "--no-certify",
      "--tool-provisioning=path", "good"])
    checkpoint(passing.output)
    check passing.code == 0
    check marks(project, "run-good") == 1
    check fileExists(project / "build" / "results" / "good.result")
    let passingCounts = countsOf(passing.output)
    check passingCounts.getOrDefault("executed", -1) == 1
    check passingCounts.getOrDefault("passed", -1) == 1
    check passingCounts.getOrDefault("failed", -1) == 0
    check passingCounts.getOrDefault("total", -1) == 1

    # 4. Two bare names: each selects its own test command. ``good``
    # passed in case 3, so its command is answered from the cache; the
    # failed ``bad`` runs again. Both are counted as test commands.
    let both = fx.runRepro(project, ["test", "--no-certify",
      "--tool-provisioning=path", "good", "bad"])
    checkpoint(both.output)
    check both.code != 0
    check marks(project, "run-good") == 1
    check marks(project, "run-bad") == 3
    let bothCounts = countsOf(both.output)
    check bothCounts.getOrDefault("executed", -1) == 1
    check bothCounts.getOrDefault("passed", -1) == 0
    check bothCounts.getOrDefault("failed", -1) == 1
    check bothCounts.getOrDefault("cached", -1) == 1
    check bothCounts.getOrDefault("total", -1) == 2

    # 5. A test in a collection nested in ``test``.
    let nestedProject = fx.root / "nested"
    writeSpecProject(nestedProject, nested = true)
    let nestedRun = fx.runRepro(nestedProject, ["test", "--no-certify",
      "--tool-provisioning=path", "bad"])
    checkpoint(nestedRun.output)
    check nestedRun.code != 0
    check marks(nestedProject, "run-bad") == 1
    let nestedCounts = countsOf(nestedRun.output)
    check nestedCounts.getOrDefault("executed", -1) == 1
    check nestedCounts.getOrDefault("passed", -1) == 0
    check nestedCounts.getOrDefault("failed", -1) == 1
    check nestedCounts.getOrDefault("total", -1) == 1
