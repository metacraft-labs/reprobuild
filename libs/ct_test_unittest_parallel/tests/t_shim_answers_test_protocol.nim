## A test-only program written with ``ct_test_unittest_parallel``'s
## ``suite`` / ``test`` (built ``-d:entrypoint=tests``) is a test-only
## program of the codetracer Nim fork's ``std/unittest``: the shim's ``suite``
## and ``test`` are that ``std/unittest``'s own, which runs each test where it
## is declared, answers the ``test/1`` protocol of the Executable Protocol
## Note (https://github.com/metacraft-labs/nim-exec-protocols) exactly as it
## does for its own tests, and writes the note that says so. The shim itself
## answers nothing there. A classic build carries no note, keeps the shim's
## own flags, and leaves the arguments alone when they are another's.
##
## The behaviours checked are those of the fork's own test,
## ``tests/stdlib/tunittest_exec_protocol.nim`` (https://github.com/metacraft-labs/nim,
## branch ``codetracer``), over ports of its two fixtures
## (``fixtures/fixture_test_protocol.nim`` and
## ``fixtures/fixture_test_protocol_shapes.nim``): the note, the listing and
## the three spellings of a name, argument order, a whole run, batches in
## declaration order, refused names, the run id and slot, usage refusals, an
## unwritable answer, the classic command line of a test-only build, a test
## that ends the process, a nested test, a name that cannot be listed, and the
## shapes around the tests (nested suites named in full, a loop of tests, a
## test in a ``block``, a ``{.nimcall.}`` procedure in a suite, module code),
## which run where they stand, as in a classic build. Its checks of the
## fork's vendored copy of nim-exec-protocols and of other owners are the
## fork's concern and are not repeated, except one: a test-only program that
## also enables nim-entrypoints' tests entry stops compiling, naming both
## entries, and the same program built with ``main`` and ``tests`` is
## classic, where nim-entrypoints alone answers its selector.
##
## What only the shim can break, each guarded here:
##
## * the mode: the shim takes ``std/unittest``'s ``suite`` and ``test``
##   exactly when ``std/unittest`` declares its test-only marker
##   (``unittestTestOnly``), so a shim that misread the mode would write no
##   note, or answer its own flags, in a test-only build;
## * the names and the places: a test's module is taken from the file of its
##   body and its catalog row from where it is declared, so the shim handing
##   the declaration over must leave both naming the fixture
##   (``xpkg::sub/fixture_test_protocol::...``), not the shim's own module;
## * the single answerer: in a test-only build the shim answers none of its
##   own flags, so ``--exec-protocol=test/1 --list`` is answered in the file
##   and a ``--list`` reaches ``std/unittest``;
## * the arguments of another owner: in a classic program built with
##   nim-entrypoints, the shim reads none of its flags after nim-entrypoints'
##   selector, so nim-entrypoints' listing and ``main``'s own ``--list``
##   stand;
## * the reason a skip gives, which the shim's ``skip`` passes on.
##
## The fork's test-only ``std/unittest`` answers ``test/1``
## (``ForkTestProtocol``), the protocol ``test/2`` replaced; this test
## measures the fork as it is. nim-exec-protocols' reader does not know
## ``test/1`` any more and drops it, so a tool reading the note the ordinary
## way finds no test protocol in such a binary, which is checked too
## (``speaksTestProtocol``); the ids the note lists are read with
## ``acceptUnknownIds``.
##
## In a classic build without nim-entrypoints a command line addressed to
## a protocol or an entry selector is refused: no test runs, no answer is
## written, the message names ``-d:entrypoint=tests`` and
## ``--import:unittest_entry``, and the exit code is 64.
##
## The notes are read back with nim-exec-protocols' own reader, built here
## from its checkout beside this repository (``../nim-exec-protocols``, else
## ``$EXEC_PROTOCOLS_SRC``; ``.github/sibling-repos`` clones it for CI), and
## nim-entrypoints is found the same way (``../nim-entrypoints``, else
## ``$ENTRYPOINTS_SRC``). Negative controls: classic builds have no note,
## ignore the protocol (no answer file) and the retired
## ``--entrypoint=tests`` selector (no test runs); the shapes run the same in
## a classic build; the refused compile builds classic.
##
## The fixtures are compiled here, in a scratch Nimble package (``xpkg``,
## ``srcDir = "src"``) so their tests have a known package and module, and in
## several variants (``-d:fixtureQuit`` and others) that each change what the
## program does. The compiled program is the subject: what the compile writes
## into it (the note), whether it compiles at all, and what it answers.
##
## MOCKS: none. The real compiler of the dev shell (the pinned fork) builds
## real programs, which run as separate processes.

import std/[algorithm, json, os, osproc, sequtils, streams, strtabs, strutils,
  tempfiles]
import std/unittest
from exec_protocols/ids import testProtocol
from repro_test_support import ReprobuildRepoRoot
from repro_core/process_streams import drainStream
import repro_test_support/reasoned_skip

type Run = tuple[outp, errp: string, exitCode: int]

const
  ForkTestProtocol = "test/1"
    ## The protocol the pinned Nim fork's test-only ``std/unittest`` answers
    ## (see the module header); its documents are ``test-list/1`` and
    ## ``test-result/1``.
  ForkListSchema = "test-list/" & ForkTestProtocol.split('/')[1]
  ForkResultSchema = "test-result/" & ForkTestProtocol.split('/')[1]
  ShimSrc = ReprobuildRepoRoot / "libs" / "ct_test_unittest_parallel" / "src"
  FixtureDir = ReprobuildRepoRoot / "libs" / "ct_test_unittest_parallel" /
    "tests" / "fixtures"
  pkg = "xpkg::sub/fixture_test_protocol"
  listedNames = ["outside", "add", "mul", "skipped", "star*", "add", "twin",
    "twin", "run values", "outer"]
  listedQualified = [pkg & "::outside", pkg & "::math::add",
    pkg & "::math::mul", pkg & "::math::skipped", pkg & "::math::star*",
    pkg & "::other::add", pkg & "::other::twin", pkg & "::other::twin",
    pkg & "::other::run values", pkg & "::other::outer"]
  mulMessage = "Check failed: 2 * 3 == 7"
  shapesPkg = "xpkg::sub/fixture_test_protocol_shapes"
  shapesQualified = [shapesPkg & "::outer::inner::deep",
    shapesPkg & "::outer::shallow", shapesPkg & "::loop 1",
    shapesPkg & "::loop 2", shapesPkg & "::in block",
    shapesPkg & "::procs::nimcall"]
  shapesCode = ["module code", "outer code", "loop code 1", "loop code 2"]
    ## The markers of the code between the shapes' tests, in the order it
    ## runs.
  shapesAll = ["module code", "outer code", "outer::inner::deep",
    "outer::shallow", "loop code 1", "loop 1", "loop code 2", "loop 2",
    "in block 42", "procs::nimcall 4"]
    ## Every marker of a whole run of the shapes, in order.
  adapterBy = "std/unittest's suite and test (std/unittest, built with " &
    "-d:entrypoint=tests)"
    ## How the fork's tests entry names itself in the registry's messages.
  entrypointsTestsBy = "nim-entrypoints' entryPoint \"tests\""
    ## How nim-entrypoints names its tests entry there.

proc siblingSrc(repo, env, probe: string): string =
  ## The `src` directory of a sibling checkout (`../<repo>`) when it holds
  ## `probe`, else `$<env>`.
  let sibling = ReprobuildRepoRoot.parentDir / repo / "src"
  if fileExists(sibling / probe):
    return sibling
  getEnv(env)

type Build = object
  dir: string       ## scratch directory of this case
  srcDir: string    ## the scratch package's `src/sub`
  answers: int      ## answer paths handed out so far

proc newBuild(): Build =
  result.dir = createTempDir("ct-shim-test-protocol-", "")
  let pkgDir = result.dir / "xpkg"
  result.srcDir = pkgDir / "src" / "sub"
  createDir(result.srcDir)
  writeFile(pkgDir / "xpkg.nimble", "version = \"0.1.0\"\nsrcDir = \"src\"\n")
  for name in ["fixture_test_protocol.nim", "fixture_test_protocol_shapes.nim"]:
    copyFile(FixtureDir / name, result.srcDir / name)

proc fixture(b: Build; shapes = false): string =
  b.srcDir / (if shapes: "fixture_test_protocol_shapes.nim"
              else: "fixture_test_protocol.nim")

proc compile(b: Build; source, name: string; extra: openArray[string] = [];
             paths: openArray[string] = [ShimSrc]):
    tuple[exe, output: string; code: int] =
  ## Compiles `source` as a user would, outside this repository and without
  ## its configuration. A stale binary of the same name is removed first, so
  ## a refused compile leaves none.
  let nim = findExe("nim")
  doAssert nim.len > 0, "no nim on PATH"
  result.exe = b.dir / addFileExt(name, ExeExt)
  removeFile(result.exe)
  var args = @["c", "--hints:off", "--warnings:off", "--skipParentCfg",
    "--skipUserCfg", "--nimcache:" & (b.dir / (name & "_nimcache")),
    "-o:" & result.exe]
  for path in paths:
    args.add "--path:" & path
  args.add extra
  args.add source
  let p = startProcess(nim, args = args, options = {poStdErrToStdOut})
  result.output = p.outputStream.drainStream()
  result.code = p.waitForExit()
  p.close()
  checkpoint(nim & " " & args.join(" ") & " -> exit " & $result.code &
    "\n" & result.output)

proc build(b: Build; name: string; extra: openArray[string] = [];
           shapes = false): string =
  let c = b.compile(b.fixture(shapes), name, extra)
  doAssert c.code == 0 and fileExists(c.exe), "the fixture did not compile:\n" &
    c.output
  c.exe

proc run(b: Build; binary: string; args: openArray[string];
         env: openArray[(string, string)] = []): Run =
  ## Runs `binary` with `args`, standard output and standard error apart
  ## (standard error through a file, so neither pipe can fill while the
  ## other is read), `env` added to this process's environment.
  var e = newStringTable(modeCaseSensitive)
  for k, v in envPairs():
    e[k] = v
  e.del("LD_PRELOAD")
  for (k, v) in env:
    e[k] = v
  let errPath = b.dir / "stderr.txt"
  var cmd = quoteShell(binary)
  for arg in args:
    cmd.add " " & quoteShell(arg)
  cmd.add " 2>" & quoteShell(errPath) &
    (when defined(windows): " <NUL" else: " </dev/null")
  let ran = execCmdEx(cmd, env = e, options = {poEvalCommand})
  let errText = if fileExists(errPath): readFile(errPath) else: ""
  if fileExists(errPath):
    removeFile(errPath)
  result = (ran.output, errText, ran.exitCode)

proc describe(r: Run): string =
  "exit " & $r.exitCode & "\n--- stdout\n" & r.outp & "\n--- stderr\n" & r.errp

proc answerPath(b: var Build): string =
  ## A path that does not exist yet, one per process, as the protocol
  ## requires.
  inc b.answers
  b.dir / ("answer-" & $b.answers & ".json")

proc protocol(b: var Build; binary: string; args: openArray[string];
              env: openArray[(string, string)] = []):
    tuple[ran: Run, answer: string, wrote: bool] =
  ## Runs `binary --exec-protocol=<ForkTestProtocol> --out=<new path>
  ## args...`.
  let path = b.answerPath()
  result.ran = b.run(binary, @["--exec-protocol=" & ForkTestProtocol, "--out=" & path] &
    @args, env)
  result.wrote = fileExists(path)
  result.answer = if result.wrote: readFile(path) else: ""
  checkpoint(ForkTestProtocol & " " & $args & ": " & describe(result.ran) &
    "\n--- answer\n" & result.answer)

proc markersRun(r: Run): seq[string] =
  ## The bodies that ran, from their markers on standard output.
  for line in r.outp.splitLines:
    let at = line.find("marker: ")
    if at >= 0:
      result.add line.substr(at + "marker: ".len)

proc tests(answer: string; schema: string): JsonNode =
  let doc = parseJson(answer)
  doAssert doc["schema"].getStr == schema, answer
  doc["tests"]

proc statuses(answer: string): seq[string] =
  ## `qualified id status` of each result, in document order.
  if answer.len == 0:
    return
  for t in tests(answer, ForkResultSchema):
    result.add t["qualified"].getStr & " " & t["id"].getStr & " " &
      t["status"].getStr

proc qualifiedListed(answer: string): seq[string] =
  ## The qualified names a `test-list/1` answer lists, in order.
  if answer.len == 0:
    return
  for t in tests(answer, ForkListSchema):
    result.add t["qualified"].getStr

proc readNote(b: Build; binary: string):
    tuple[documents: int; ids: seq[string]; testProtocol: bool] =
  ## `binary`'s notes, as nim-exec-protocols' reader reads them: how many
  ## note documents it found, every well-formed id they list (sorted, read
  ## with `acceptUnknownIds`, so an id the reader no longer knows is seen),
  ## and whether the ordinary reader finds the test protocol there, as a
  ## tool does. Refuses a scan hit or a diagnostic: a well-formed note is
  ## read from its section.
  let src = siblingSrc("nim-exec-protocols", "EXEC_PROTOCOLS_SRC",
    "exec_protocols" / "reader.nim")
  doAssert src.len > 0, "nim-exec-protocols not found: no " &
    "../nim-exec-protocols beside this checkout and no $EXEC_PROTOCOLS_SRC"
  let readerSource = b.dir / "readnote.nim"
  let reader = b.dir / addFileExt("readnote", ExeExt)
  if not fileExists(reader):
    writeFile(readerSource, "import std/os\n" &
      "import exec_protocols/[ids, reader]\n" &
      "let found = readExecProtocols(paramStr(1), " &
      "ReadOptions(acceptUnknownIds: true))\n" &
      "let ordinary = readExecProtocols(paramStr(1))\n" &
      "echo found.documents.len, \" \", found.foundByScan, \" \", " &
      "found.diagnostics.len, \" \", ordinary.answers(testProtocol)\n" &
      "for id in found.ids: echo id\n")
    let c = b.compile(readerSource, "readnote", paths = [src])
    doAssert c.code == 0, c.output
  let r = b.run(reader, [binary])
  doAssert r.exitCode == 0, describe(r)
  let lines = r.outp.strip.splitLines
  let head = lines[0].splitWhitespace
  doAssert head[1] == "false", "a scan hit, not a note record: " & describe(r)
  doAssert head[2] == "0", "diagnostics: " & describe(r)
  result.documents = parseInt(head[0])
  result.testProtocol = head[3] == "true"
  result.ids = lines[1 .. ^1].filterIt(it.len > 0)
  result.ids.sort()

proc noteIds(b: Build; binary: string): tuple[documents: int; ids: seq[string]] =
  ## `readNote`'s documents and ids.
  let read = b.readNote(binary)
  (documents: read.documents, ids: read.ids)

proc speaksTestProtocol(b: Build; binary: string): bool =
  ## Whether a tool reading `binary`'s note finds the test protocol
  ## (`testProtocol`, which is `test/2`).
  b.readNote(binary).testProtocol

suite "t_shim_answers_test_protocol":

  test "the note, and the build's mode as the shim and std/unittest see it":
    var b = newBuild()
    defer: removeDir(b.dir)
    let testOnly = b.build("test_only", ["-d:entrypoint=tests"])
    check b.noteIds(testOnly) == (documents: 1, ids: @[ForkTestProtocol])
    # A tool reading the note finds no test protocol there: the fork's id is
    # one the reader no longer knows.
    check not b.speaksTestProtocol(testOnly)
    # Negative controls: classic builds, without the define and with an
    # entry list that is not `tests` alone, carry none.
    for (name, define) in [("classic", ""),
        ("classic_main_tests", "-d:entrypoint=main,tests")]:
      let classic = b.build(name, (if define.len > 0: @[define] else: @[]))
      check b.noteIds(classic) == (documents: 0, ids: newSeq[string]())
    # The shim and std/unittest agree on the mode: the shim's suite and test
    # are std/unittest's exactly when std/unittest declares its test-only
    # marker, and the shim's classic interface is gone then.
    let probe = b.srcDir / "mode_probe.nim"
    writeFile(probe, "import ct_test_unittest_parallel\n" &
      "echo StdUnittestTestOnly, \" \", " &
      "declared(unittestTestOnly), \" \", declared(registeredTests)\n")
    for (define, want) in [("", "false false true"),
        ("-d:entrypoint=main,tests", "false false true"),
        ("-d:entrypoint=tests", "true true false")]:
      let c = b.compile(probe, "mode_probe" & define.replace(",", "_")
        .replace("=", "_").replace(":", "_"),
        (if define.len > 0: @[define] else: @[]))
      check c.code == 0
      if c.code == 0:
        check b.run(c.exe, []).outp.strip == want

  test "the listing, the names and the argument order are std/unittest's":
    var b = newBuild()
    defer: removeDir(b.dir)
    let binary = b.build("test_only", ["-d:entrypoint=tests"])
    let listed = b.protocol(binary, ["--list"])
    check listed.ran.exitCode == 0
    check listed.wrote
    check listed.ran.markersRun.len == 0
    # Nothing is redirected: the suite's output stays on standard output,
    # and nothing printed a list of its own there.
    check "suite body noise" in listed.ran.outp
    check "math::add" notin listed.ran.outp
    if listed.wrote:
      let list = tests(listed.answer, ForkListSchema)
      check list.len == listedNames.len
      if list.len == listedNames.len:
        for i, t in list.getElems:
          check t["name"].getStr == listedNames[i]
          # Named after the fixture's module, not the shim's.
          check t["qualified"].getStr == listedQualified[i]
          check t["id"].getStr == "#" & $(i + 1)
      # The nested test is part of `outer`: not listed.
      check "inner" notin listed.answer
    # `--out` last and the operation first: the same listing.
    let path = b.answerPath()
    let r = b.run(binary, ["--exec-protocol=" & ForkTestProtocol, "--list", "--out=" & path])
    check r.exitCode == 0
    check fileExists(path) and
      tests(readFile(path), ForkListSchema).len == listedNames.len

  test "a run, batches and refused names are std/unittest's":
    var b = newBuild()
    defer: removeDir(b.dir)
    let binary = b.build("test_only", ["-d:entrypoint=tests"])
    let all = b.protocol(binary, [])
    # `math::mul` and `other::outer` (its nested test fails) fail.
    check all.ran.exitCode == 1
    check statuses(all.answer) == @[
      pkg & "::outside #1 pass", pkg & "::math::add #2 pass",
      pkg & "::math::mul #3 fail", pkg & "::math::skipped #4 skip",
      pkg & "::math::star* #5 pass", pkg & "::other::add #6 pass",
      pkg & "::other::twin #7 pass", pkg & "::other::twin #8 pass",
      pkg & "::other::run values #9 pass", pkg & "::other::outer #10 fail"]
    if all.wrote:
      let docTests = tests(all.answer, ForkResultSchema)
      check mulMessage in docTests[2]["message"].getStr
      check "2 * 3 was 6" in docTests[2]["message"].getStr
      # The reason the shim's `skip` passes on to std/unittest.
      check docTests[3]["message"].getStr == "not here"
      check not docTests[1].hasKey("message")
      for t in docTests:
        check t["durationMs"].kind == JInt and t["durationMs"].getInt >= 0
    check all.ran.markersRun == @["outside", "math::add", "math::mul",
      "math::skipped", "math::star*", "other::add", "other::twin 1",
      "other::twin 2", "other::run values id= slot=-1 env=/",
      "other::outer", "other::inner"]
    check "[FAILED] mul" in all.ran.outp

    # A batch runs in the program's order (a test runs where it is
    # declared), each test once, results in the order the tests ran; all
    # three spellings select.
    let batch = b.protocol(binary, ["--run-exact=" & pkg & "::other::add",
      "--run-exact=#2", "--run-exact=star*", "--run-exact=#6"])
    check batch.ran.exitCode == 0
    check batch.ran.markersRun == @["math::add", "math::star*", "other::add"]
    check statuses(batch.answer) == @[pkg & "::math::add #2 pass",
      pkg & "::math::star* #5 pass", pkg & "::other::add #6 pass"]
    # The exit code is the document's: 1 with a failure in the batch.
    let failing = b.protocol(binary, ["--run-exact=mul", "--run-exact=outside"])
    check failing.ran.exitCode == 1
    check statuses(failing.answer) == @[pkg & "::outside #1 pass",
      pkg & "::math::mul #3 fail"]
    check failing.ran.markersRun == @["outside", "math::mul"]
    # A skip alone is exit 0, and the document tells it from a pass.
    let skipped = b.protocol(binary, ["--run-exact=skipped"])
    check skipped.ran.exitCode == 0
    check statuses(skipped.answer) == @[pkg & "::math::skipped #4 skip"]
    # Two tests with one qualified name: each is selected by its id.
    let twin = b.protocol(binary, ["--run-exact=#8"])
    check twin.ran.exitCode == 0
    check twin.ran.markersRun == @["other::twin 2"]
    # A short name that holds `*` is a name, not a pattern.
    let star = b.protocol(binary, ["--run-exact=star*"])
    check star.ran.markersRun == @["math::star*"]

    # Ambiguous names: 64, each candidate on standard error, no answer.
    let ambiguous = b.protocol(binary, ["--run-exact=add"])
    check ambiguous.ran.exitCode == 64
    check not ambiguous.wrote
    check pkg & "::math::add #2" in ambiguous.ran.errp
    check pkg & "::other::add #6" in ambiguous.ran.errp
    let twins = b.protocol(binary, ["--run-exact=" & pkg & "::other::twin"])
    check twins.ran.exitCode == 64
    check not twins.wrote
    check pkg & "::other::twin #7" in twins.ran.errp
    check pkg & "::other::twin #8" in twins.ran.errp
    # Unknown: a name, ids out of range, a partial qualification (the shim's
    # own `suite::test` spelling), and the nested test, which is not listed.
    for test in ["nope", "#11", "#0", "math::add", "other::inner", "inner"]:
      let unknown = b.protocol(binary, ["--run-exact=" & test])
      check unknown.ran.exitCode == 64
      check not unknown.wrote
      check "--run-exact=" & test & ": no test" in unknown.ran.errp

  test "the run id and slot, usage refusals and an unwritable answer":
    var b = newBuild()
    defer: removeDir(b.dir)
    let binary = b.build("test_only", ["-d:entrypoint=tests"])
    let sel = "--run-exact=run values"
    let byArgs = b.protocol(binary, [sel, "--run-id=r-1", "--slot=3"])
    check byArgs.ran.exitCode == 0
    check byArgs.ran.markersRun == @["other::run values id=r-1 slot=3 env=/"]
    let byEnv = b.protocol(binary, [sel], [("EXEC_PROTOCOL_RUN_ID", "r-2"),
      ("EXEC_PROTOCOL_SLOT", "7")])
    check byEnv.ran.exitCode == 0
    # The values reach the test, and the variables are gone from the
    # environment a program the test starts would inherit.
    check byEnv.ran.markersRun == @["other::run values id=r-2 slot=7 env=/"]
    let both = b.protocol(binary, [sel, "--run-id=arg", "--slot=0"],
      [("EXEC_PROTOCOL_RUN_ID", "env"), ("EXEC_PROTOCOL_SLOT", "9")])
    check both.ran.markersRun == @["other::run values id=arg slot=0 env=/"]
    for bad in [@["--slot=-1"], @["--slot=x"], @["--slot="], @["--run-id="],
                @["--slot=99999999999999999999999"]]:
      let r = b.protocol(binary, @[sel] & bad)
      check r.ran.exitCode == 64
      check not r.wrote and r.ran.markersRun.len == 0
    let badEnv = b.protocol(binary, [sel], [("EXEC_PROTOCOL_SLOT", "two")])
    check badEnv.ran.exitCode == 64
    check not badEnv.wrote and badEnv.ran.markersRun.len == 0
    check "EXEC_PROTOCOL_SLOT=two" in badEnv.ran.errp

    # Each refusal: 64 before any test or suite code runs, no answer.
    let paths = @[b.answerPath(), b.answerPath(), b.answerPath(),
      b.answerPath(), b.answerPath(), b.answerPath(), b.answerPath()]
    let cases = [
      @["--exec-protocol=" & ForkTestProtocol, "--list"],                      # no --out
      @["--exec-protocol=" & ForkTestProtocol, "--out=" & paths[0], "--bogus"],
      @["--exec-protocol=" & ForkTestProtocol, "--out=" & paths[1], "add"],
      @["--exec-protocol=" & ForkTestProtocol, "--out=" & paths[2], "--list",
        "--run-exact=add"],
      @["--exec-protocol=" & ForkTestProtocol, "--out=" & paths[3], "--run-exact="],
      @["--exec-protocol=" & ForkTestProtocol, "--out=", "--list"],
      @["--exec-protocol=help-json/1"],
      @["--exec-protocol=test/2", "--out=" & paths[4], "--list"],
      # The shim's own flags after the protocol form are not the shim's.
      @["--exec-protocol=" & ForkTestProtocol, "--out=" & paths[5], "--list-json"],
      @["--exec-protocol=" & ForkTestProtocol, "--out=" & paths[6], "--run",
        "math::add"],
      # A test-only program has no entry selector, in any spelling.
      @["--entrypoint=tests"],
      @["--entrypoint", "tests", "--list"],
      @["--entrypoint=list"]]
    for args in cases:
      let r = b.run(binary, args)
      checkpoint($args & ": " & describe(r))
      check r.exitCode == 64
      check r.markersRun.len == 0
      check "suite body noise" notin r.outp
      check "unittest: " in r.errp
      if args[0].startsWith("--entrypoint"):
        check "has no entry selector" in r.errp
    for path in paths:
      check not fileExists(path)

    let unwritable = b.dir / "no-such-dir" / "answer.json"
    let r = b.run(binary, ["--exec-protocol=" & ForkTestProtocol, "--out=" & unwritable,
      "--list"])
    check r.exitCode == 70
    check unwritable in r.errp

  test "the classic command line of a test-only build is std/unittest's":
    var b = newBuild()
    defer: removeDir(b.dir)
    let binary = b.build("test_only", ["-d:entrypoint=tests"])
    # No argument: every test runs, where it is declared.
    let plain = b.run(binary, [])
    checkpoint(describe(plain))
    check plain.exitCode == 1
    check plain.markersRun.len == 11
    # `--list` is std/unittest's: its names alone on standard output, the
    # suite's output kept off it; the shim prints nothing of its own.
    let listed = b.run(binary, ["--list"])
    checkpoint(describe(listed))
    check listed.exitCode == 0
    check listed.outp.startsWith("::outside\nmath::add\nmath::mul\n")
    check "suite body noise" in listed.errp
    check listed.markersRun.len == 0
    # `--list-json` is std/unittest's catalog, and each row names the place
    # the fixture declares the test, not the shim.
    let catalog = b.run(binary, ["--list-json"])
    checkpoint(describe(catalog))
    check catalog.exitCode == 0
    let at = catalog.outp.find("{\"tests\":")
    check at >= 0
    if at >= 0:
      let doc = parseJson(catalog.outp.substr(at))
      check doc["summary"]["total"].getInt == 10
      check doc["tests"][1]["name"].getStr == "math::add"
      check doc["tests"][1]["file"].getStr.endsWith("fixture_test_protocol.nim")
      let source = readFile(b.fixture).splitLines
      let line = doc["tests"][1]["line"].getInt
      check line >= 1 and line <= source.len and
        source[line - 1].strip == "test \"add\":"
    let filtered = b.run(binary, ["math::add"])
    check filtered.exitCode == 0
    check filtered.markersRun == @["math::add"]
    # `--run` and `NIMTEST_RESULT_FILE`, std/unittest's, with the reason the
    # shim's `skip` passed on.
    let resultFile = b.dir / "test-only-result.json"
    let one = b.run(binary, ["--run", "math::skipped"],
      [("NIMTEST_RESULT_FILE", resultFile)])
    checkpoint(describe(one))
    check one.exitCode == 2
    check one.markersRun == @["math::skipped"]
    check fileExists(resultFile)
    if fileExists(resultFile):
      let doc = parseJson(readFile(resultFile))
      check doc["status"].getStr == "SKIP"
      check doc["skipReason"].getStr == "not here"
    # No answer file appears for the classic command line.
    check toSeq(walkFiles(b.dir / "answer-*")).len == 0

  test "ending the process, a nested test, and a name that cannot be listed":
    var b = newBuild()
    defer: removeDir(b.dir)
    # The nested test passes here, so its enclosing test does too.
    let innerPasses = b.build("inner_passes",
      ["-d:entrypoint=tests", "-d:fixtureInnerPasses"])
    let outer = b.protocol(innerPasses, ["--run-exact=outer"])
    check outer.ran.exitCode == 0
    check statuses(outer.answer) == @[pkg & "::other::outer #10 pass"]
    check outer.ran.markersRun == @["other::outer", "other::inner"]

    # A test that calls `quit(0)`: the document names it as failed, exit 1.
    let quitting = b.build("quitting", ["-d:entrypoint=tests", "-d:fixtureQuit"])
    let q = b.protocol(quitting, ["--run-exact=quits", "--run-exact=outside"])
    check q.ran.exitCode == 1
    check statuses(q.answer) == @[pkg & "::outside #1 pass",
      pkg & "::ends::quits #11 fail"]
    if q.wrote:
      check "the test ended the process before it finished" in
        tests(q.answer, ForkResultSchema)[1]["message"].getStr
    # A test that ends the process with exit code 0 behind the exit
    # procedures' back: no answer file, which a runner reads as a failure,
    # never as a pass.
    let hardExit = b.build("hard_exit",
      ["-d:entrypoint=tests", "-d:fixtureHardExit"])
    let h = b.protocol(hardExit, ["--run-exact=exits"])
    check h.ran.exitCode == 0
    check h.ran.markersRun == @["ends::exits"]
    check not h.wrote
    # `abortOnError` ends the process inside `math::mul`: that test failed
    # with its check's message, and no later name is called unknown.
    let aborting = b.build("aborting", ["-d:entrypoint=tests", "-d:fixtureAbort"])
    let a = b.protocol(aborting, ["--run-exact=mul", "--run-exact=other::nope"])
    check a.ran.exitCode == 1
    check statuses(a.answer) == @[pkg & "::math::mul #3 fail"]
    check a.ran.markersRun == @["math::mul"]
    check mulMessage in a.answer

    # A test name with a line break cannot be listed or reported: 70.
    let lineBreak = b.build("line_break",
      ["-d:entrypoint=tests", "-d:fixtureLineBreak"])
    for args in [@["--list"], @[]]:
      let r = b.protocol(lineBreak, args)
      check r.ran.exitCode == 70
      check not r.wrote
      check "cannot be named" in r.ran.errp

  test "loops, blocks, nimcall procedures and nested suites run where declared":
    # The shapes a test-only build of a deferring std/unittest refused or
    # reran (a loop of tests, a test in a module-level `block`, a
    # `{.nimcall.}` procedure in a suite) compile, and run where they stand,
    # exactly as in a classic build: the code between the tests runs once per
    # process, whichever tests the process selects. A nested suite gives one
    # part per enclosing suite, outermost first.
    var b = newBuild()
    defer: removeDir(b.dir)
    let shapes = b.build("shapes", ["-d:entrypoint=tests"], shapes = true)
    check b.noteIds(shapes) == (documents: 1, ids: @[ForkTestProtocol])
    let listed = b.protocol(shapes, ["--list"])
    check listed.ran.exitCode == 0
    check qualifiedListed(listed.answer) == @shapesQualified
    check listed.ran.markersRun == @shapesCode
    # One test of the loop: the loop's code runs both times, its other test
    # does not.
    let loop2 = b.protocol(shapes, ["--run-exact=loop 2"])
    check loop2.ran.exitCode == 0
    check loop2.ran.markersRun == @shapesCode & @["loop 2"]
    check statuses(loop2.answer) == @[shapesPkg & "::loop 2 #4 pass"]
    # The nested suite's test, by its full qualified name; the block's test,
    # which sees the block's variable; the procedure's test. Named out of
    # order, run in declaration order.
    let batch = b.protocol(shapes, ["--run-exact=nimcall",
      "--run-exact=" & shapesPkg & "::outer::inner::deep", "--run-exact=#5"])
    check batch.ran.exitCode == 0
    check batch.ran.markersRun == @["module code", "outer code",
      "outer::inner::deep", "loop code 1", "loop code 2", "in block 42",
      "procs::nimcall 4"]
    check statuses(batch.answer) == @[
      shapesPkg & "::outer::inner::deep #1 pass",
      shapesPkg & "::in block #5 pass", shapesPkg & "::procs::nimcall #6 pass"]
    # The innermost suite alone does not name the nested test.
    let partial = b.protocol(shapes, ["--run-exact=inner::deep"])
    check partial.ran.exitCode == 64
    check not partial.wrote
    # Every test: each body once, the code between them once.
    let all = b.protocol(shapes, [])
    check all.ran.exitCode == 0
    check all.ran.markersRun == @shapesAll
    check statuses(all.answer).len == shapesQualified.len
    # An unknown name is found when the program ends: the tests named before
    # it have run, the answer is not written, and the exit code is 64.
    let unknown = b.protocol(shapes, ["--run-exact=loop 1",
      "--run-exact=loop 3"])
    check unknown.ran.exitCode == 64
    check not unknown.wrote
    check "loop 1" in unknown.ran.markersRun
    check "--run-exact=loop 3: no test" in unknown.ran.errp
    check shapesPkg & "::loop 2 #4" in unknown.ran.errp
    # Control: the same program in a classic build runs the same markers.
    let classic = b.build("shapes_classic", [], shapes = true)
    check b.noteIds(classic) == (documents: 0, ids: newSeq[string]())
    let plain = b.run(classic, [])
    checkpoint(describe(plain))
    check plain.exitCode == 0
    check plain.markersRun == @shapesAll

  test "a classic build keeps the shim's flags and refuses a protocol":
    var b = newBuild()
    defer: removeDir(b.dir)
    let classic = b.build("classic", [])
    let plain = b.run(classic, [])
    checkpoint(describe(plain))
    check plain.exitCode == 1
    check plain.markersRun.len == 11
    proc refused(r: Run): bool =
      ## The refusal of a command line not addressed to a classic program:
      ## exit 64, no test run, and a message naming both things a test-only
      ## build needs.
      r.exitCode == 64 and r.markersRun.len == 0 and
        "not a test-only build" in r.errp and
        "-d:entrypoint=tests" in r.errp and
        "--import:unittest_entry" in r.errp
    # The test protocol a tool asks for: refused, no answer, no test run.
    for args in [@["--list"], @["--run-exact=math::add"], @[]]:
      let path = b.answerPath()
      let asked = b.run(classic, @["--exec-protocol=" & testProtocol,
        "--out=" & path] & args)
      checkpoint($args & ": " & describe(asked))
      check asked.refused
      check not fileExists(path)
    # A program whose tests are all outside any suite refuses too: there the
    # refusal is its first test's, before that test runs.
    let looseSource = b.srcDir / "loose_only.nim"
    writeFile(looseSource, "import ct_test_unittest_parallel\n\n" &
      "test \"only\":\n  echo \"marker: only\"\n  check true\n")
    let loose = b.compile(looseSource, "loose_only")
    check loose.code == 0
    if loose.code == 0:
      let path = b.answerPath()
      let asked = b.run(loose.exe, ["--exec-protocol=" & testProtocol,
        "--out=" & path, "--list"])
      checkpoint(describe(asked))
      check asked.refused
      check not fileExists(path)
      # Control: without such an argument its test runs.
      check b.run(loose.exe, []).markersRun == @["only"]
    # The fork's own id is refused the same way.
    let p = b.protocol(classic, [])
    check not p.wrote
    check p.ran.refused
    # The run-time selector the shim used to answer is gone: refused too.
    let entry = b.run(classic, ["--entrypoint=tests", "--run-exact=math::add"])
    checkpoint(describe(entry))
    check entry.refused
    # The selector in both of nim-entrypoints' spellings is another's first
    # argument: the shim does not print its catalog (a pretty-printed
    # document whose rows name the fixture), and the program refuses the
    # command line. An argument that only begins like the selector is not
    # it, and the shim answers.
    const ShimCatalogStart = "{\n  \"tests\": ["
    for args in [@["--entrypoint=tests", "--list-json"],
                 @["--entrypoint", "tests", "--list-json"],
                 @["--exec-protocol=" & testProtocol, "--list-json"]]:
      let other = b.run(classic, args)
      checkpoint($args & ": " & describe(other))
      check ShimCatalogStart notin other.outp
      check other.refused
    let lookalike = b.run(classic, ["--entrypointx", "--list-json"])
    checkpoint(describe(lookalike))
    check lookalike.exitCode == 0
    check lookalike.outp.startsWith(ShimCatalogStart)
    # The shim's `--list`: its `<suite>::<test>` names on standard output,
    # the suite's output kept off it.
    let listed = b.run(classic, ["--list"])
    checkpoint(describe(listed))
    check listed.exitCode == 0
    check listed.outp.startsWith("::outside\nmath::add\nmath::mul\n")
    check "suite body noise" in listed.errp
    # Its `--list-json` catalog: one document, naming the fixture's file.
    let catalog = b.run(classic, ["--list-json"])
    checkpoint(describe(catalog))
    check catalog.exitCode == 0
    let doc = parseJson(catalog.outp)
    check doc["summary"]["total"].getInt == 10
    check doc["tests"][1]["name"].getStr == "math::add"
    check doc["tests"][1]["file"].getStr.endsWith("fixture_test_protocol.nim")
    # Its `--run` with `$NIMTEST_RESULT_FILE`: a skip is exit 2, with the
    # reason.
    let resultFile = b.dir / "classic-result.json"
    let one = b.run(classic, ["--run", "math::skipped"],
      [("NIMTEST_RESULT_FILE", resultFile)])
    checkpoint(describe(one))
    check one.exitCode == 2
    check one.markersRun == @["math::skipped"]
    check fileExists(resultFile)
    if fileExists(resultFile):
      let result = parseJson(readFile(resultFile))
      check result["status"].getStr == "SKIP"
      check result["skipReason"].getStr == "not here"

  test "with nim-entrypoints: test-only stops the compile, classic answers":
    var b = newBuild()
    defer: removeDir(b.dir)
    let entrypoints = siblingSrc("nim-entrypoints", "ENTRYPOINTS_SRC",
      "entrypoints.nim")
    doAssert entrypoints.len > 0, "nim-entrypoints not found: no " &
      "../nim-entrypoints beside this checkout and no $ENTRYPOINTS_SRC"
    let execProtocols = siblingSrc("nim-exec-protocols", "EXEC_PROTOCOLS_SRC",
      "exec_protocols" / "reader.nim")
    doAssert execProtocols.len > 0, "nim-exec-protocols not found"
    if "addProgramEntry" notin readFile(entrypoints / "entrypoints.nim"):
      # A nim-entrypoints from before it declared its entry points with
      # nim-exec-protocols' registry (the revision this repository's
      # repro.lock pins, which CI clones) does not stop the combined compile;
      # nothing here can check it with that revision.
      skip("nim-entrypoints at " & entrypoints & " does not declare its " &
        "entry points (no addProgramEntry): this case needs a revision " &
        "that does")
      return
    let source = b.srcDir / "with_entrypoints.nim"
    writeFile(source, """
import ct_test_unittest_parallel
import entrypoints
import entrypoints/tests

suite "math":
  test "add":
    echo "marker: math::add"
    check true

tests:
  test "loose":
    echo "marker: loose"
    check true

main:
  echo "marker: main"
""")
    # nim-entrypoints imports nim-exec-protocols as a package.
    let paths = [ShimSrc, entrypoints, execProtocols]
    # Test-only: the program's std/unittest tests (the shim's) and
    # nim-entrypoints' tests entry are two entry points, and the tests entry
    # of a test-only std/unittest program cannot be combined with another.
    # The compile stops, naming both, and leaves no binary.
    let testOnly = b.compile(source, "with_entrypoints_test_only",
      ["-d:entrypoint=tests"], paths)
    check testOnly.code != 0
    check not fileExists(testOnly.exe)
    check "exec_protocols: " in testOnly.output
    check adapterBy in testOnly.output
    check entrypointsTestsBy in testOnly.output
    check "cannot be combined with any other entry point in one executable" in
      testOnly.output
    # Control: the program built with `main` and `tests`, where std/unittest
    # is classic. Under nim-entrypoints' selector the shim reads none of its
    # flags: nim-entrypoints lists the tests, where the shim's own list
    # would print `<suite>::<test>` names and end the process.
    let classic = b.compile(source, "with_entrypoints_classic",
      ["-d:entrypoint=main,tests"], paths)
    check classic.code == 0
    if classic.code == 0:
      let listed = b.run(classic.exe, ["--entrypoint=tests", "--list"])
      checkpoint(describe(listed))
      check listed.exitCode == 0
      # nim-entrypoints' listing for a person: `#<id> <qualified name>`.
      check listed.outp.splitLines.anyIt(it.startsWith("#") and
        it.endsWith("::loose"))
      # Not the shim's own list (`<suite>::<test>` per line).
      for shimLine in ["::loose", "math::add"]:
        check shimLine notin listed.outp.splitLines
      let one = b.run(classic.exe, ["--entrypoint=tests",
        "--run-exact=loose"])
      checkpoint(describe(one))
      check one.exitCode == 0
      # (The suite outside the block runs where it is declared in a classic
      # build, as a plain std/unittest suite does there.)
      check "loose" in one.markersRun
      # Arguments of the program's own entry: `--list` after
      # `--entrypoint=main` is main's, and the shim does not list.
      let mainArgs = b.run(classic.exe, ["--entrypoint=main", "--list"])
      checkpoint(describe(mainArgs))
      check mainArgs.exitCode == 0
      check "main" in mainArgs.markersRun
      for shimLine in ["::loose", "math::add"]:
        check shimLine notin mainArgs.outp.splitLines
