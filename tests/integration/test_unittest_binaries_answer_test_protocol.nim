## A test-only program whose tests are `ct_test_unittest_parallel`'s `suite`
## / `test`, or plain `std/unittest`'s, built by `repro` with the Nim fork it
## pins, carries an Executable Protocol Note listing the earlier `test/1`
## and answers that protocol (https://github.com/metacraft-labs/nim-exec-protocols):
## the shim's `suite` and `test` are then that `std/unittest`'s own, which
## runs each test where it is declared and answers for it. `runPerTest` reads
## each binary's note and speaks `test/2`, the only test protocol, so it
## finds no test protocol in those notes and runs such a binary soundly, as
## one whole-binary run that runs every test and fails when one fails. The
## shim's tests in a classic program built with nim-entrypoints' `main` and
## `tests`, whose note lists `test/2`, are listed and run one by one through
## that protocol.
##
## The fixture package (`tests/fixtures/unittest_test_protocol`, copied to
## a scratch directory so it is a project outside this tree) builds five
## test binaries from the same tests (`math::add`, `math::mul`, `loose`) and
## puts each one's `runPerTest` collector into its `test` collection:
## `shim_suite` (the shim, test-only), `plain_suite` (`std/unittest` alone,
## test-only), `plain_classic` (`plain_suite`'s source without the define),
## `shim_classic` (`shim_suite`'s source without the define) and
## `shim_entry_suite` (the shim's tests in a nim-entrypoints `tests:` block
## beside a `testCase "alpha"`, built with `main` and `tests`, classic).
##
## Cases, each a real `repro test` read from its build report, and the
## binaries it built run directly:
##
##   1. each of the first four collections is one run of the whole binary
##      (`<collector>.whole-binary`, argv `[<binary>]`) that runs every test,
##      the suite's code once, where it is declared, in a test-only binary as
##      in a classic one; the entry binary's is one run per test, each
##      `repro-tests-fragment`'s run mode (`--run-test=<qualified name>`)
##      running only its test, which shows the shim reading none of its
##      flags under `test/2`; a second `repro test` serves every run from
##      the cache. The two test-only binaries carry one note listing
##      `test/1`, read with nim-exec-protocols' reader (with
##      `acceptUnknownIds`; the ordinary reader finds no test protocol
##      there), and answer it: `--list` writes `test-list/1` naming each test
##      `<package>::<module>::<suite>::<name>` after its own source (not the
##      shim's module), with nothing of the shim's `--list` on standard
##      output; `--run-exact=<qualified name>` runs that test alone and
##      writes `test-result/1`; an unknown name exits 64 and writes nothing.
##      The entry binary's note lists `test/2`;
##   2. with `math::mul` failing, each whole-binary run fails, the entry
##      binary's `math::mul` run fails and its other runs pass, and the
##      command fails; through `test/1`, `math::mul` alone exits 1 with
##      `fail` in the document, and a whole run exits 1 naming it;
##   3. the refused compile: the entry binary built test-only
##      (`-d:entrypoint=tests`), where the tests entry of the fork's
##      `std/unittest` (the shim's tests) meets nim-entrypoints' tests entry,
##      does not compile, and the compile's output names both entries; the
##      other four binaries still build and run whole. Its control is case
##      1, the same program built with `main` and `tests`.
##
## Negative controls (cases 1 and 2): `plain_classic` and `shim_classic`
## carry no note; given a protocol's command line, `plain_classic` writes no
## answer and runs no test, and `shim_classic` refuses it with exit 64.
##
## nim-exec-protocols' reader is built from its checkout beside this
## repository (`../nim-exec-protocols`, else `$EXEC_PROTOCOLS_SRC`;
## `.github/sibling-repos` clones it for CI). nim-entrypoints and the
## nim-exec-protocols it imports are found as
## `test_cs_m14_repro_collects_tests_per_entry` finds them (the
## `../nim-entrypoints` checkout, else `$ENTRYPOINTS_SRC`;
## `REPRO_SIBLING_POLICY=pin` takes `$ENTRYPOINTS_SRC` first; likewise for
## `../nim-exec-protocols` and `$EXEC_PROTOCOLS_SRC`).
##
## MOCKS: none. The real `repro` of this build compiles the fixture's recipe
## and the five test binaries with the real Nim (the dev shell's, the pinned
## fork), runs the real `repro-tests-fragment` under the io monitor, and the
## engine creates, monitors and caches the runs. The direct probes run the
## binaries that build produced.

import std/[algorithm, json, os, osproc, sequtils, strtabs, strutils,
  tempfiles, unittest]

from exec_protocols/ids import testProtocol

import repro_test_support
import repro_test_support/process_fixtures
import repro_test_support/reasoned_skip

const
  FixtureDir = ReprobuildRepoRoot / "tests" / "fixtures" /
    "unittest_test_protocol"
  ShimSrc = ReprobuildRepoRoot / "libs" / "ct_test_unittest_parallel" / "src"
  Package = "unittest_test_protocol"
  ShimCollector = "unittest_protocol.tests.shim"
  PlainCollector = "unittest_protocol.tests.plain"
  ClassicCollector = "unittest_protocol.tests.classic"
  ShimClassicCollector = "unittest_protocol.tests.shim_classic"
  EntryCollector = "unittest_protocol.tests.entry"
  EntryNames = ["alpha", "math::add", "math::mul", "loose"]
    ## What nim-entrypoints lists for the entry binary.
  EntryBinary = "build/test-bin/shim_entry_suite"
  Names = ["math::add", "math::mul", "loose"]
  ShortNames = ["add", "mul", "loose"]
  ShimBinary = "build/test-bin/shim_suite"
  PlainBinary = "build/test-bin/plain_suite"
  ClassicBinary = "build/test-bin/plain_classic"
  ShimClassicBinary = "build/test-bin/shim_classic"
  WholeCollections = [(ShimCollector, ShimBinary),
    (PlainCollector, PlainBinary), (ClassicCollector, ClassicBinary),
    (ShimClassicCollector, ShimClassicBinary)]
    ## The collections run as one whole-binary run: no `test/2` in the note.
  ForkTestProtocol = "test/1"
    ## The protocol the pinned Nim fork's test-only `std/unittest` answers
    ## (see the module header); its documents are `test-list/1` and
    ## `test-result/1`.
  Marker = "PROTOMARK "
  SuiteMarker = "PROTOSUITE "
  MulBody = "echo \"PROTOMARK math::mul\" # mul's body"
  MulFails = "echo \"PROTOMARK math::mul\"; check 1 == 2"
  Sources = ["shim_suite.nim", "plain_suite.nim", "shim_entry_suite.nim"]
  RefusedEntryDefines = @["entrypoint=tests"]
    ## The refused-compile control's defines: a test-only build.
  EntryCompile = "unittest_protocol.compile.entry"
  AdapterBy = "std/unittest's suite and test (std/unittest, built with " &
    "-d:entrypoint=tests)"
    ## How the fork's tests entry names itself in the registry's messages.
  EntrypointsTestsBy = "nim-entrypoints' entryPoint \"tests\""
    ## How nim-entrypoints names its tests entry there.
  ReuseStatuses = ["asUpToDate", "asCacheHit"]
  ReuseDecisions = ["cdHit", "cdHybridCutoff"]

proc qualified(module, name: string): string =
  ## A fixture test's qualified name: the package (the fixture's
  ## `repro.nim`), the module below it, then the suite and the name.
  let short = name.split("::")
  result = Package & "::src/" & module
  if short.len == 2:
    result.add "::" & short[0] & "::" & short[1]
  else:
    result.add "::" & name

proc entrypointsSrc(): string =
  ## nim-entrypoints' `src/`, as this repository's `config.nims` finds it:
  ## the `../nim-entrypoints` checkout, else `$ENTRYPOINTS_SRC`, and
  ## `$ENTRYPOINTS_SRC` first under `REPRO_SIBLING_POLICY=pin`.
  let pinned = getEnv("ENTRYPOINTS_SRC")
  if getEnv("REPRO_SIBLING_POLICY") == "pin" and pinned.len > 0:
    return pinned
  let sibling = ReprobuildRepoRoot.parentDir / "nim-entrypoints" / "src"
  if fileExists(sibling / "entrypoints.nim"):
    return sibling
  pinned

proc execProtocolsSrc(): string =
  ## nim-exec-protocols' `src`, as this repository's `config.nims` finds it:
  ## the checkout beside this repository, else `$EXEC_PROTOCOLS_SRC`, and
  ## `$EXEC_PROTOCOLS_SRC` first under `REPRO_SIBLING_POLICY=pin`.
  let pinned = getEnv("EXEC_PROTOCOLS_SRC")
  if getEnv("REPRO_SIBLING_POLICY") == "pin" and pinned.len > 0:
    return pinned
  let sibling = ReprobuildRepoRoot.parentDir / "nim-exec-protocols" / "src"
  if fileExists(sibling / "exec_protocols" / "reader.nim"):
    return sibling
  pinned

type Project = object
  scratch: string
  root: string
  reportDir: string

proc declaresEntryPoints(entrypoints: string): bool =
  ## Whether the nim-entrypoints at `entrypoints` declares its entry points
  ## with nim-exec-protocols' registry. Such a revision builds `main` (and
  ## any entry a library enables by default; this fixture enables none) when
  ## no list is named, and takes a list in `-d:entrypoint=`; an older one
  ## builds every entry by default and takes one name.
  "addProgramEntry" in readFile(entrypoints / "entrypoints.nim")

proc entryDefines(entrypoints: string): seq[string] =
  ## The entry binary's defines: both of nim-entrypoints' entries, so the
  ## binary has its run-time selector and `std/unittest` is classic.
  if declaresEntryPoints(entrypoints): @["entrypoint=main,tests"]
  else: @[]

proc projectWith(mulBody = MulBody;
                 entryDefinesOverride: seq[string] = @[];
                 override = false): Project =
  ## A scratch copy of the fixture with its placeholders filled in,
  ## `math::mul`'s line replaced by `mulBody` in every source, and the entry
  ## binary built with `entryDefines`, or `entryDefinesOverride` when
  ## `override`.
  let entrypoints = entrypointsSrc()
  doAssert fileExists(entrypoints / "entrypoints" / "tests.nim"),
    "nim-entrypoints not found: no ../nim-entrypoints beside this checkout " &
    "and no $ENTRYPOINTS_SRC"
  let execProtocols = execProtocolsSrc()
  doAssert fileExists(execProtocols / "exec_protocols.nim"),
    "nim-exec-protocols not found: no ../nim-exec-protocols beside this " &
    "checkout and no $EXEC_PROTOCOLS_SRC"
  result.scratch = expandFilename(createTempDir("unittest-test-protocol-", ""))
  releaseDirAtProcessExit(result.scratch)
  result.root = result.scratch / "project"
  result.reportDir = result.scratch / "reports"
  createDir(result.root / "src")
  createDir(result.reportDir)
  let backend = when defined(macosx): "clang" else: "gcc"
  writeFile(result.root / "repro.nim", readFile(FixtureDir / "repro.nim")
    .replace("__SHIM_SRC__", ShimSrc)
    .replace("__ENTRYPOINTS_SRC__", entrypoints)
    .replace("__EXEC_PROTOCOLS_SRC__", execProtocols)
    .replace("entryDefinesPlaceholder", $(if override: entryDefinesOverride
                                           else: entryDefines(entrypoints)))
    .replace("__NATIVE_BACKEND__", backend))
  for name in Sources:
    let source = readFile(FixtureDir / "src" / name)
    doAssert MulBody in source
    writeFile(result.root / "src" / name, source.replace(MulBody, mulBody))

proc childEnv(): StringTableRef =
  result = newStringTable(modeCaseSensitive)
  for key, value in envPairs():
    result[key] = value
  result.del("LD_PRELOAD")

proc reproTest(p: Project; label: string):
    tuple[code: int; report: JsonNode; output: string] =
  ## `repro test` in the project, with this checkout's `repro` and DSL, the
  ## report it writes, and what it printed.
  let repoRoot = ReprobuildRepoRoot
  let reproBin = requireBinary(reproBinaryPath(repoRoot),
    "reprobuild.apps.repro")
  discard requireBinary(repoRoot / "build" / "bin" /
    addFileExt("repro-tests-fragment", ExeExt),
    "reprobuild.apps.repro-tests-fragment")
  let shim = requireBinary(monitorShimPath(repoRoot),
    "reprobuild.test_fixtures.monitor_shim")
  let env = childEnv()
  env["REPROBUILD_REPO_ROOT"] = repoRoot
  env["REPROBUILD_LIBS_DIR"] = repoRoot / "libs"
  env["REPRO_MONITOR_SHIM_LIB"] = shim
  let reportPath = p.reportDir / (label & ".json")
  let args = @["test", "--daemon=off", "--tool-provisioning=path",
    "--no-runquota", "--no-certify", "--progress=quiet",
    "--work-root=" & (p.scratch / "work"),
    "--action-cache-root=" & (p.scratch / "cache"),
    "--write-report=" & reportPath]
  let run = runProgramSplit(reproBin, args, p.root, env)
  checkpoint("repro " & args.join(" ") & " -> exit " & $run.code)
  if run.code != 0:
    checkpoint(run.stdout & run.stderr)
  result.code = run.code
  result.output = run.stdout & run.stderr
  result.report =
    if fileExists(reportPath): parseFile(reportPath) else: newJNull()

proc action(report: JsonNode; id: string): JsonNode =
  if report.kind == JObject:
    for entry in report{"actions"}:
      if entry{"id"}.getStr() == id:
        return entry
  newJNull()

type CreatedRun = object
  id: string
  argv: seq[string]
  status: string
  launched: bool
  decision: string
  stdout: string

proc createdRuns(report: JsonNode; collector: string): seq[CreatedRun] =
  ## Every action the collector's fragment created, with the argv the engine
  ## recorded for it and its outcome, in creation order.
  if report.kind != JObject:
    return
  var ids: seq[string] = @[]
  for event in report{"trace"}:
    if event{"event"}.getStr() == "action-create" and
        event{"detail"}.getStr() == "producer=" & collector:
      ids.add(event{"actionId"}.getStr())
  for id in ids:
    var run = CreatedRun(id: id)
    for event in report{"trace"}:
      if event{"actionId"}.getStr() == id and
          event{"event"}.getStr() == "action-create-argv":
        for item in parseJson(event{"detail"}.getStr()):
          run.argv.add(item.getStr())
    let entry = report.action(id)
    if entry.kind == JObject:
      run.status = entry{"status"}.getStr()
      run.launched = entry{"launched"}.getBool()
      run.decision = entry{"cacheDecision"}.getStr()
      run.stdout = entry{"stdout"}.getStr()
    result.add(run)

proc describe(runs: seq[CreatedRun]): string =
  for run in runs:
    result.add(run.id & " argv=" & $run.argv & " status=" & run.status &
      " launched=" & $run.launched & " decision=" & run.decision & "\n")

proc markers(output: string): seq[string] =
  for line in output.splitLines():
    let at = line.find(Marker)
    if at >= 0:
      result.add(line[at + Marker.len .. ^1].strip())

proc probe(p: Project; binary: string; args: openArray[string]):
    CmdSplitResult =
  ## Run a binary the build produced, its streams apart.
  let path = p.root / addFileExt(binary, ExeExt)
  result = runProgramSplit(path, args, p.root, childEnv(), timeoutMs = 60_000)
  checkpoint(binary & " " & args.join(" ") & " -> exit " & $result.code &
    "\nstdout:\n" & result.stdout & "\nstderr:\n" & result.stderr)

proc wholeBinaryRun(report: JsonNode; collector, binary: string): CreatedRun =
  ## The collection of `collector` is one run of the whole binary, which
  ## `runPerTest` makes of a binary whose note does not list `test/2`.
  let runs = report.createdRuns(collector)
  checkpoint(collector & ":\n" & runs.describe)
  check runs.len == 1
  if runs.len == 1:
    result = runs[0]
    check result.id == collector & ".whole-binary"
    check result.argv.len == 1 and
      result.argv[0].endsWith(addFileExt(binary, ExeExt))

proc answerFile(p: Project; label: string): string =
  ## A path that does not exist yet, as the protocol requires.
  result = p.scratch / ("answer-" & label & ".json")
  doAssert not fileExists(result)

proc protocol(p: Project; binary, label: string; args: openArray[string]):
    tuple[run: CmdSplitResult; answer: JsonNode] =
  ## `<binary> --exec-protocol=<ForkTestProtocol> --out=<new file>
  ## args...`, and the answer it wrote, or null.
  let path = p.answerFile(label)
  result.run = p.probe(binary, @["--exec-protocol=" & ForkTestProtocol,
    "--out=" & path] & @args)
  result.answer =
    if fileExists(path): parseFile(path) else: newJNull()
  checkpoint("answer: " & $result.answer)

proc qualifiedNames(answer: JsonNode): seq[string] =
  if answer.kind == JObject:
    for t in answer{"tests"}:
      result.add t{"qualified"}.getStr()

proc statuses(answer: JsonNode): seq[string] =
  if answer.kind == JObject:
    for t in answer{"tests"}:
      result.add t{"qualified"}.getStr() & " " & t{"status"}.getStr()

var readerExe = ""

proc readNote(p: Project; binary: string):
    tuple[documents: int; ids: seq[string]; testProtocol: bool] =
  ## `binary`'s notes, read by nim-exec-protocols' own reader: how many note
  ## documents, every well-formed id they list (sorted, read with
  ## `acceptUnknownIds`, so an id the reader no longer knows is seen), and
  ## whether the ordinary reader, as `runPerTest` reads it, finds the test
  ## protocol. A scan hit or a diagnostic is refused: the note is read from
  ## its section.
  if readerExe.len == 0:
    let src = execProtocolsSrc()
    doAssert src.len > 0, "nim-exec-protocols not found: no " &
      "../nim-exec-protocols beside this checkout and no $EXEC_PROTOCOLS_SRC"
    let source = p.scratch / "readnote.nim"
    writeFile(source, "import std/os\n" &
      "import exec_protocols/[ids, reader]\n" &
      "let found = readExecProtocols(paramStr(1), " &
      "ReadOptions(acceptUnknownIds: true))\n" &
      "let ordinary = readExecProtocols(paramStr(1))\n" &
      "echo found.documents.len, \" \", found.foundByScan, \" \", " &
      "found.diagnostics.len, \" \", ordinary.answers(testProtocol)\n" &
      "for id in found.ids: echo id\n")
    let exe = p.scratch / addFileExt("readnote", ExeExt)
    let nimArgs = @["c", "--hints:off", "--warnings:off", "--skipParentCfg",
      "--skipUserCfg", "--path:" & src,
      "--nimcache:" & (p.scratch / "readnote_nimcache"), "-o:" & exe, source]
    let compiled = runProgramSplit(findExe("nim"), nimArgs, p.scratch,
      childEnv(), timeoutMs = 300_000)
    doAssert compiled.code == 0, compiled.stdout & compiled.stderr
    readerExe = exe
  let read = runProgramSplit(readerExe, [p.root / addFileExt(binary, ExeExt)],
    p.root, childEnv(), timeoutMs = 60_000)
  checkpoint("note of " & binary & ": " & read.stdout & read.stderr)
  doAssert read.code == 0, read.stdout & read.stderr
  let lines = read.stdout.strip.splitLines
  let head = lines[0].splitWhitespace
  doAssert head[1] == "false", "a scan hit, not a note record"
  doAssert head[2] == "0", "the reader reported diagnostics"
  result.documents = parseInt(head[0])
  result.testProtocol = head[3] == "true"
  result.ids = lines[1 .. ^1].filterIt(it.len > 0)
  result.ids.sort()

proc noteIds(p: Project; binary: string): tuple[documents: int; ids: seq[string]] =
  ## `readNote`'s documents and ids.
  let read = p.readNote(binary)
  (documents: read.documents, ids: read.ids)

proc speaksTestProtocol(p: Project; binary: string): bool =
  ## Whether `runPerTest`'s reading of `binary`'s note finds `test/2`.
  p.readNote(binary).testProtocol

proc checkClassic(p: Project; label: string) =
  ## The negative controls: no note, and no answer to a protocol. The plain
  ## classic binary's `std/unittest` runs no test and writes no answer (the
  ## pinned fork exits 0, a `std/unittest` that refuses such a command line
  ## 64; a caller reads either as no answer). The shim's classic binary
  ## refuses it: exit 64, no test, no answer, a message naming what a
  ## test-only build needs.
  check p.noteIds(ClassicBinary) == (documents: 0, ids: newSeq[string]())
  check p.noteIds(ShimClassicBinary) == (documents: 0, ids: newSeq[string]())
  let asked = p.protocol(ClassicBinary, "classic-" & label, ["--list"])
  check asked.run.code in [0, 64]
  check asked.answer.kind == JNull
  check asked.run.stdout.markers.len == 0
  let path = p.answerFile("shim-classic-" & label)
  let refused = p.probe(ShimClassicBinary, @["--exec-protocol=" &
    testProtocol, "--out=" & path, "--list"])
  check refused.code == 64
  check not fileExists(path)
  check refused.stdout.markers.len == 0
  check "-d:entrypoint=tests" in refused.stderr
  check "--import:unittest_entry" in refused.stderr

proc suiteRuns(output: string): int =
  ## How often the suite `math`'s own code ran in a process.
  for line in output.splitLines():
    if line.strip() == SuiteMarker & "math":
      inc result

proc perTestRuns(report: JsonNode; label: string): seq[CreatedRun] =
  ## The entry binary's collection: one run per listed test, each
  ## `repro-tests-fragment`'s run mode selecting its test by its `test/2`
  ## qualified name (which ends with the test's `<suite>::<name>`) and
  ## running only it, its answer file in its own scratch directory.
  result = report.createdRuns(EntryCollector)
  checkpoint(EntryCollector & " " & label & ":\n" & result.describe)
  check result.len == EntryNames.len
  if result.len == EntryNames.len:
    for i, run in result:
      check run.argv.len == 4
      if run.argv.len == 4:
        check run.argv[0].endsWith(addFileExt("repro-tests-fragment", ExeExt))
        check run.argv[1].startsWith("--run-test=") and
          run.argv[1].endsWith("::" & EntryNames[i])
        check run.argv[2].startsWith("--binary=") and
          run.argv[2].endsWith(addFileExt(EntryBinary, ExeExt))
        check run.argv[3].startsWith("--answer=") and
          run.argv[3].endsWith(".runs/" & EntryNames[i].split("::")[^1] &
            "/answer.json")

suite "test_unittest_binaries_answer_test_protocol":

  test "binaries whose note lacks test/2 run whole, and test/2 per test":
    let p = projectWith()
    let first = p.reproTest("first")
    check first.code == 0
    for (collector, binary) in WholeCollections:
      check first.report.action(collector & ".list"){"status"}.getStr() ==
        "asSucceeded"
      let whole = first.report.wholeBinaryRun(collector, binary)
      check whole.status == "asSucceeded"
      check whole.launched
      # The one run ran every test, and the suite's code once, where it is
      # declared, in a test-only binary as in a classic one.
      check whole.stdout.markers == @Names
      check whole.stdout.suiteRuns == 1
      check first.report.action(collector){"status"}.getStr() ==
        "asSucceeded"
    # The shim's tests under nim-entrypoints: one run per test, each running
    # its own test and no other.
    for i, run in first.report.perTestRuns("first"):
      check run.status == "asSucceeded"
      check run.launched
      check run.stdout.markers == @[EntryNames[i]]
    check first.report.action(EntryCollector){"status"}.getStr() ==
      "asSucceeded"

    # Nothing changed: every run is served from the cache.
    let second = p.reproTest("second")
    check second.code == 0
    for collector in [ShimCollector, PlainCollector, ClassicCollector,
        ShimClassicCollector, EntryCollector]:
      let again = second.report.createdRuns(collector)
      checkpoint(collector & " second:\n" & again.describe)
      check again.len == (if collector == EntryCollector: EntryNames.len
                          else: 1)
      for run in again:
        check run.status in ReuseStatuses
        check run.decision in ReuseDecisions
        check not run.launched

    for (binary, module) in [(ShimBinary, "shim_suite"),
        (PlainBinary, "plain_suite")]:
      check p.noteIds(binary) == (documents: 1, ids: @[ForkTestProtocol])
      # What runPerTest reads: no test protocol, so the binary runs whole.
      check not p.speaksTestProtocol(binary)
      let listed = p.protocol(binary, module & "-list", ["--list"])
      check listed.run.code == 0
      check listed.answer{"schema"}.getStr() ==
        "test-list/" & ForkTestProtocol.split('/')[1]
      check listed.answer.qualifiedNames ==
        Names.mapIt(qualified(module, it))
      var short: seq[string] = @[]
      if listed.answer.kind == JObject:
        for t in listed.answer{"tests"}:
          short.add t{"name"}.getStr()
      check short == @ShortNames
      # Nothing runs and nothing is redirected; the shim printed no list.
      check listed.run.stdout.markers.len == 0
      check SuiteMarker & "math" in listed.run.stdout
      check "math::add" notin listed.run.stdout
      for name in Names:
        let one = p.protocol(binary, module & "-" & name.replace(":", "_"),
          ["--run-exact=" & qualified(module, name)])
        check one.run.code == 0
        check one.run.stdout.markers == @[name]
        check one.answer.statuses == @[qualified(module, name) & " pass"]
      let unknown = p.protocol(binary, module & "-unknown",
        ["--run-exact=math::"])
      check unknown.run.code == 64
      check unknown.answer.kind == JNull
      check unknown.run.stdout.markers.len == 0
    # The entry binary's note lists test/2, which runPerTest runs per test.
    check p.speaksTestProtocol(EntryBinary)
    p.checkClassic("first")

  test "a failing test fails the whole-binary run, and its own run":
    let p = projectWith(mulBody = MulFails)
    let failing = p.reproTest("failing")
    check failing.code != 0
    for (collector, binary) in WholeCollections:
      let whole = failing.report.wholeBinaryRun(collector, binary)
      check whole.status == "asFailed"
      check whole.stdout.markers == @Names
      check failing.report.action(collector){"status"}.getStr() !=
        "asSucceeded"
    for i, run in failing.report.perTestRuns("failing"):
      check run.stdout.markers == @[EntryNames[i]]
      if EntryNames[i] == "math::mul":
        check run.status == "asFailed"
      else:
        check run.status == "asSucceeded"
    check failing.report.action(EntryCollector){"status"}.getStr() !=
      "asSucceeded"
    for (binary, module) in [(ShimBinary, "shim_suite"),
        (PlainBinary, "plain_suite")]:
      let mul = p.protocol(binary, module & "-mul",
        ["--run-exact=" & qualified(module, "math::mul")])
      check mul.run.code == 1
      check mul.run.stdout.markers == @["math::mul"]
      check mul.answer.statuses == @[qualified(module, "math::mul") & " fail"]
      let all = p.protocol(binary, module & "-all", [])
      check all.run.code == 1
      check all.answer.statuses == @[qualified(module, "math::add") & " pass",
        qualified(module, "math::mul") & " fail",
        qualified(module, "loose") & " pass"]
    p.checkClassic("failing")

  test "a test-only build of the shim with nim-entrypoints does not compile":
    let entrypoints = entrypointsSrc()
    if not declaresEntryPoints(entrypoints):
      # A nim-entrypoints from before it declared its entry points with
      # nim-exec-protocols' registry (the revision this repository's
      # repro.lock pins) does not stop the combined compile.
      skip("nim-entrypoints at " & entrypoints & " does not declare its " &
        "entry points (no addProgramEntry): this case needs a revision " &
        "that does")
      return
    let p = projectWith(entryDefinesOverride = RefusedEntryDefines,
      override = true)
    let refused = p.reproTest("refused")
    check refused.code != 0
    let compile = refused.report.action(EntryCompile)
    checkpoint(EntryCompile & ": " & $compile)
    check compile{"status"}.getStr() == "asFailed"
    # The compiler's output, as the build reports it, names both entries.
    let said = refused.output & compile{"stdout"}.getStr() &
      compile{"stderr"}.getStr()
    check AdapterBy in said
    check EntrypointsTestsBy in said
    check "cannot be combined with any other entry point in one executable" in
      said
    check not fileExists(p.root / addFileExt(EntryBinary, ExeExt))
    # The other binaries are untouched by it: each still builds and runs
    # whole.
    for (collector, binary) in WholeCollections:
      let whole = refused.report.wholeBinaryRun(collector, binary)
      check whole.status == "asSucceeded"
      check whole.stdout.markers == @Names
