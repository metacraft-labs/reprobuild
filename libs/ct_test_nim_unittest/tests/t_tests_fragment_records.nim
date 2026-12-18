## The per-test producer's library half (``ct_test_nim_unittest/tests_fragment``):
## how a test binary's note decides between one run per test and one run of
## the whole binary, how a ``test/2`` listing becomes one record per test, how
## a created run is judged by its answer file, what is refused, and the
## command lines the engine, the fragment and the program share.
##
## No mocks. The pure cases run the production procedures on literal
## documents. The process cases run real processes: on POSIX, small shell
## scripts stand in for a test binary. Each carries, or lacks, an Executable
## Protocol Note in its text, which nim-exec-protocols' reader finds by its
## scan as it finds a JavaScript program's, and each answers the ``test/2``
## invocations the producer makes by writing the answer file it is given.
## What is under test is how the producer reads a note, a listing process
## and a run's answer, not the tests entry itself. A real nim-entrypoints
## binary is listed and run per test by
## ``tests/integration/test_cs_m14_repro_collects_tests_per_entry.nim``;
## ``ct_test_unittest_parallel`` binaries and plain ``std/unittest`` ones,
## whose notes do not list ``test/2``, are run as a whole by
## ``tests/integration/test_unittest_binaries_answer_test_protocol.nim``.

import std/[json, os, strutils, tempfiles, unittest]

from exec_protocols/ids import testProtocol

import runquota_protocol
import repro_core/command_stats_key
import ct_test_nim_unittest/tests_fragment

const Runner = "/tools/repro-tests-fragment"

proc request(): PerTestRequest =
  PerTestRequest(binary: "/abs/build/test-bin/suite",
    fragment: "build/tests-per-entry/suite.rbdyn",
    idPrefix: "pkg.tests", collectorId: "pkg.tests",
    statsName: "build/test-bin/suite", cwd: "/abs", runner: Runner)

proc compileTemplate(): PerTestCompile =
  ## A listed binary's compile as the engine lowers a
  ## ``buildNimUnittest.build`` edge.
  PerTestCompile(
    argv: @["/tools/nim", "c", "--threads:on",
      "--nimcache:build/nimcache/suite", "--out:build/test-bin/suite",
      "src/suite.nim"],
    cwd: "/abs", env: @["PATH=/tools"], envPassthrough: @["TMPDIR"],
    inputs: @["src/suite.nim"], actionCachePolicy: "timestamp")

proc listed(name, qualified, id: string; xfail = ""): ListedTest =
  ListedTest(name: name, qualified: qualified, id: id, xfail: xfail)

proc listing(tests: openArray[ListedTest]): string =
  ## A ``test-list/2`` document of ``tests``.
  var nodes = newJArray()
  for t in tests:
    var node = %*{"name": t.name, "qualified": t.qualified, "id": t.id}
    if t.xfail.len > 0:
      node["xfail"] = %t.xfail
    nodes.add(node)
  $(%*{"schema": TestListSchema, "tests": nodes})

proc resultDoc(qualified, id, status: string; message = ""): string =
  ## A ``test-result/2`` document of one test.
  var node = %*{"name": qualified.split("::")[^1], "qualified": qualified,
    "id": id, "status": status, "durationMs": 1}
  if message.len > 0:
    node["message"] = %message
  $(%*{"schema": TestResultSchema, "tests": [node]})

proc strings(node: JsonNode): seq[string] =
  for item in node:
    result.add(item.getStr())

proc records(text: string): seq[JsonNode] =
  for line in text.splitLines():
    if line.startsWith("create-action\t"):
      result.add(parseJson(line["create-action\t".len .. ^1]))

proc depLines(text: string): seq[string] =
  for line in text.splitLines():
    if line.startsWith("dep\t"):
      result.add(line)

let threeTests = @[
  listed("alpha", "pkg::suite::alpha", "#1"),
  listed("a*b", "pkg::suite::s::a*b", "#2"),
  listed("tab\tname", "pkg::suite::tab\tname", "#3")]

suite "a test/2 listing becomes one judged run per test":

  test "the protocol is test/2, named in one place":
    check testProtocol == "test/2"
    check TestProtocolArg == "--exec-protocol=test/2"
    check TestListSchema == "test-list/2"
    check TestResultSchema == "test-result/2"
    check testListArgv("/b", "/a.json") ==
      @["/b", "--exec-protocol=test/2", "--out=/a.json", "--list"]
    check testRunArgv("/b", "/a.json", "p::m::t") ==
      @["/b", "--exec-protocol=test/2", "--out=/a.json",
        "--run-exact=p::m::t"]

  test "a listing is read in order, with its xfail reasons":
    let tests = @[listed("add", "calc::math::add", "#1"),
      listed("over", "calc::math::over", "#2", xfail = "wraps")]
    check parseTestList(listing(tests)) == tests

  test "a malformed listing is refused, naming the binary":
    for document in [
        "not json",
        """{"schema":"test-list/1","tests":[{"name":"a","qualified":"p::a","id":"#1"}]}""",
        """{"schema":"test-list/2"}""",
        """{"schema":"test-list/2","tests":[]}""",
        """{"schema":"test-list/2","tests":[{"name":"","qualified":"p::a","id":"#1"}]}""",
        """{"schema":"test-list/2","tests":[{"name":"a","qualified":"p::a","id":"1"}]}""",
        """{"schema":"test-list/2","tests":[{"name":"a","qualified":"p::a\nb","id":"#1"}]}""",
        """{"schema":"test-list/2","tests":[{"name":"a","qualified":"p::a","id":"#1"},{"name":"b","qualified":"p::b","id":"#1"}]}"""]:
      var message = ""
      try:
        discard parseTestList(document, "bin/x")
      except TestsFragmentError as err:
        message = err.msg
      checkpoint(document & " -> " & message)
      check "bin/x" in message

  test "a test is selected by its qualified name, by its id when that repeats":
    let tests = @[listed("add", "p::m::add", "#1"),
      listed("twin", "p::m::twin", "#2"), listed("twin", "p::m::twin", "#3"),
      listed("add", "p::v::add", "#4")]
    check testSelectors(tests) == @["p::m::add", "#2", "#3", "p::v::add"]
    check repeatedQualifiedNames(tests) == @["p::m::twin"]
    check repeatedQualifiedNames(threeTests).len == 0

  test "ids spell the short name with id characters and stay unique":
    check testActionIdPart("a*b c.d") == "a_b_c_d"
    check perTestActionIds("p", ["alpha", "a b", "a_b", "a?b"]) ==
      @["p.test.alpha", "p.test.a_b", "p.test.a_b-2", "p.test.a_b-3"]

  test "every record runs the run mode for exactly its test":
    let text = perTestFragmentText(request(), threeTests)
    check text.startsWith("repro-dynamic-graph-v1\n")
    let recs = records(text)
    check recs.len == 3
    let keys = ["alpha", "a_b", "tab_name"]
    for i, rec in recs:
      checkpoint($rec)
      let runs = "build/tests-per-entry/suite.runs/" & keys[i]
      check rec["id"].getStr() == "pkg.tests.test." & keys[i]
      check rec["argv"].strings == @[Runner,
        "--run-test=" & threeTests[i].qualified,
        "--binary=/abs/build/test-bin/suite",
        "--answer=" & runs & "/answer.json"]
      check rec["scratchDirs"].strings == @[runs]
      check rec["cwd"].getStr() == "/abs"
      check rec["inputs"] == %["/abs/build/test-bin/suite"]
      check rec["dependencyPolicy"] == %*{"kind": "automaticMonitor"}
      check rec["cacheable"].getBool()
      check rec["commandStatsId"].getStr() ==
        "build/test-bin/suite::" & threeTests[i].qualified
      # One binary for every test: the engine's default checks, no deps.
      check not rec.hasKey("actionCachePolicy")
      check not rec.hasKey("deps")
    # The tab is escaped inside the JSON, so each record is one line.
    check text.splitLines().len == 1 + 3 + 3 + 1
    check depLines(text) == @[
      "dep\tpkg.tests\tpkg.tests.test.alpha",
      "dep\tpkg.tests\tpkg.tests.test.a_b",
      "dep\tpkg.tests\tpkg.tests.test.tab_name"]

  test "a repeated qualified name is run by its id":
    let tests = @[listed("twin", "p::m::twin", "#1"),
      listed("twin", "p::m::twin", "#2")]
    let recs = records(perTestFragmentText(request(), tests))
    check recs.len == 2
    check recs[0]["argv"][1].getStr() == "--run-test=#1"
    check recs[1]["argv"][1].getStr() == "--run-test=#2"
    check recs[1]["id"].getStr() == "pkg.tests.test.twin-2"

  test "a fragment needs the program its runs launch":
    var req = request()
    req.runner = ""
    expect TestsFragmentError:
      discard perTestFragmentText(req, threeTests)

  test "the fragment is counted back by the collector":
    let dir = createTempDir("tests-fragment-count-", "")
    defer: removeDir(dir)
    let path = dir / "f.rbdyn"
    writeFile(path, perTestFragmentText(request(), threeTests[0 .. 1]))
    check countFragmentRuns(path) == 2
    writeFile(path, "not a fragment\n")
    expect TestsFragmentError:
      discard countFragmentRuns(path)
    expect TestsFragmentError:
      discard countFragmentRuns(dir / "missing.rbdyn")

suite "a run is judged by its answer, not by its exit code alone":

  const q = "pkg::suite::alpha"

  test "exit 0 with pass, skip or xfail does not fail the run":
    check judgeTestRun(0, true, resultDoc(q, "#1", "pass"), q).kind ==
      tvPassed
    check judgeTestRun(0, true, resultDoc(q, "#1", "skip", "no GPU"),
      q).kind == tvSkipped
    let xfail = judgeTestRun(0, true, resultDoc(q, "#1", "xfail", "wraps"), q)
    check xfail.kind == tvFailedAsExpected
    check xfail.message == "wraps"
    for status in ["pass", "skip", "xfail"]:
      check judgeTestRun(0, true, resultDoc(q, "#1", status), q).runPasses
    # The id selects too.
    check judgeTestRun(0, true, resultDoc(q, "#1", "pass"), "#1").kind ==
      tvPassed

  test "exit 1 with fail fails it, with the file's message":
    let failed = judgeTestRun(1, true, resultDoc(q, "#1", "fail",
      "Check failed: 1 == 2"), q)
    check failed.kind == tvFailed
    check failed.message == "Check failed: 1 == 2"
    check not failed.runPasses

  test "exit 0 without an answer fails: the exit code alone is no pass":
    for (answered, answer) in [(false, ""), (true, "not json"),
        (true, $(%*{"schema": "test-result/1", "tests": [{"qualified": q,
          "id": "#1", "status": "pass"}]})),
        (true, resultDoc("pkg::suite::other", "#2", "pass"))]:
      let verdict = judgeTestRun(0, answered, answer, q)
      checkpoint(answer & " -> " & $verdict)
      check verdict.kind == tvNoAnswer
      check not verdict.runPasses
    check judgeTestRun(1, false, "", q).kind == tvNoAnswer

  test "a status the exit code contradicts fails, as the program's fault":
    for (code, status) in [(0, "fail"), (1, "pass"), (1, "skip"),
        (1, "xfail")]:
      let verdict = judgeTestRun(code, true, resultDoc(q, "#1", status), q)
      checkpoint($code & " " & status & " -> " & $verdict)
      check verdict.kind == tvDisagrees
      check not verdict.runPasses
    check judgeTestRun(0, true, resultDoc(q, "#1", "maybe"), q).kind ==
      tvNoAnswer

  test "64 and 70 are errors and any other code a crash, both failures":
    for code in [64, 70]:
      let verdict = judgeTestRun(code, true, resultDoc(q, "#1", "pass"), q)
      check verdict.kind == tvErrored
      check not verdict.runPasses
    for code in [2, 134, 137, -1]:
      let verdict = judgeTestRun(code, true, resultDoc(q, "#1", "pass"), q)
      check verdict.kind == tvCrashed
      check not verdict.runPasses

suite "a binary whose note lists no test protocol":

  test "its fragment runs the whole binary once, monitored and cacheable":
    let text = wholeBinaryFragmentText(request())
    check text.startsWith("repro-dynamic-graph-v1\n")
    let recs = records(text)
    check recs.len == 1
    let rec = recs[0]
    checkpoint($rec)
    check rec["id"].getStr() == "pkg.tests.whole-binary"
    check strings(rec["argv"]) == @["/abs/build/test-bin/suite"]
    check rec["cwd"].getStr() == "/abs"
    check rec["inputs"] == %["/abs/build/test-bin/suite"]
    check rec["dependencyPolicy"] == %*{"kind": "automaticMonitor"}
    check rec["cacheable"].getBool()
    check rec["commandStatsId"].getStr() == "build/test-bin/suite"
    check depLines(text) == @["dep\tpkg.tests\tpkg.tests.whole-binary"]

proc keyRunQuotaRecords(key: string): string =
  ## The stats key RunQuota records for a lease requested under ``key``:
  ## the key sent through the protocol's own lease-request encoder and
  ## decoder, which is where a key past ``MaxCommandStatsIdBytes`` is cut.
  var decoded: LeaseRequestMessage
  doAssert decodeLeaseRequest(
    encodeLeaseRequest(LeaseRequestMessage(commandStatsId: key)), decoded)
  decoded.commandStatsId

proc recordedKeys(text: string): seq[string] =
  ## Every record's ``commandStatsId`` as RunQuota records it.
  for rec in records(text):
    result.add(keyRunQuotaRecords(rec["commandStatsId"].getStr()))

const SharedStart =
  "the scheduler grants a lease once enough memory is free and then "

proc longTests(): seq[ListedTest] =
  ## Two ``unittest`` tests named as sentences whose
  ## ``<stats name>::<qualified name>`` keys share far more than the 64
  ## bytes RunQuota keeps.
  @[listed(SharedStart & "runs the test",
      "sched::lease::" & SharedStart & "runs the test", "#1"),
    listed(SharedStart & "reports the denial",
      "sched::lease::" & SharedStart & "reports the denial", "#2")]

suite "every created action has its own RunQuota stats key":
  # The defect these cases guard: the keys were built by concatenation, and
  # a key past RunQuota's 64-byte limit was cut by the protocol, so two
  # tests of one binary whose keys share their first 64 bytes pooled one
  # history, and so could a test's run and its ``::compile``.

  test "two tests whose keys share their first 64 bytes stay apart":
    let keys = recordedKeys(perTestFragmentText(request(), longTests()))
    checkpoint($keys)
    check keys.len == 2
    check keys[0] != keys[1]
    for key in keys:
      check key.len <= MaxCommandStatsIdBytes
      # Still readable: the key starts with the binary and the test.
      check key.startsWith("build/test-bin/suite::sched::lease::the sch")

  test "a test's run and its compile stay apart":
    var req = request()
    req.compile = compileTemplate()
    let keys = recordedKeys(perTestFragmentText(req, longTests()))
    checkpoint($keys)
    check keys.len == 4
    for i in 0 ..< keys.len:
      check keys[i].len <= MaxCommandStatsIdBytes
      for j in 0 ..< i:
        check keys[i] != keys[j]

  test "a key that fits is kept verbatim":
    # The bound reprobuild applies is RunQuota's own.
    check MaxCommandStatsKeyBytes == MaxCommandStatsIdBytes
    let room = MaxCommandStatsIdBytes - "build/test-bin/suite::".len
    let fits = repeat('f', room)
    var req = request()
    req.compile = compileTemplate()
    let recs = records(perTestFragmentText(req, [listed("f", fits, "#1")]))
    check recs.len == 2
    check recs[1]["commandStatsId"].getStr() ==
      "build/test-bin/suite::" & fits
    check recs[1]["commandStatsId"].getStr().len == MaxCommandStatsIdBytes
    # Its compile's key is one that does not fit: it is shortened, and
    # differs from the run's.
    let compileKey = recs[0]["commandStatsId"].getStr()
    check compileKey.len == MaxCommandStatsIdBytes
    check compileKey != recs[1]["commandStatsId"].getStr()
    check compileKey[^17] == '~'

  test "a whole binary with a long stats name is bounded too":
    var a = request()
    var b = request()
    a.statsName = "build/test-bin/" & repeat('s', 60) & "/first-suite"
    b.statsName = "build/test-bin/" & repeat('s', 60) & "/second-suite"
    let keyA = recordedKeys(wholeBinaryFragmentText(a))
    let keyB = recordedKeys(wholeBinaryFragmentText(b))
    check keyA.len == 1 and keyB.len == 1
    check keyA[0].len <= MaxCommandStatsIdBytes
    check keyA[0] != keyB[0]

suite "one binary per test":

  test "each test gets its own compile, and its run uses that binary":
    var req = request()
    req.compile = compileTemplate()
    let tests = threeTests[0 .. 1]
    let text = perTestFragmentText(req, tests)
    let recs = records(text)
    check recs.len == 4
    for i, key in ["alpha", "a_b"]:
      let compile = recs[2 * i]
      let run = recs[2 * i + 1]
      checkpoint($compile & "\n" & $run)
      let output = "build/test-bin/suite.per-test/" & key & "/suite"
      check compile["id"].getStr() == "pkg.tests.compile." & key
      check compile["argv"].strings == @["/tools/nim", "c", "--threads:on",
        "--nimcache:build/nimcache/suite.per-test/" & key,
        "-d:entrypointsTest=" & tests[i].qualified, "--out:" & output,
        "src/suite.nim"]
      check compile["cwd"].getStr() == "/abs"
      check compile["env"].strings == @["PATH=/tools"]
      check compile["envPassthrough"].strings == @["TMPDIR"]
      check compile["inputs"].strings == @["src/suite.nim"]
      check compile["outputs"].strings == @[output]
      check compile["dependencyPolicy"] == %*{"kind": "automaticMonitor"}
      check compile["cacheable"].getBool()
      check compile["actionCachePolicy"].getStr() == "timestamp"
      check run["id"].getStr() == "pkg.tests.test." & key
      check run["argv"].strings == @[Runner,
        "--run-test=" & tests[i].qualified, "--binary=/abs/" & output,
        "--answer=build/tests-per-entry/suite.runs/" & key & "/answer.json"]
      check run["inputs"].strings == @["/abs/" & output]
      check run["deps"].strings == @["pkg.tests.compile." & key]
      check run["cacheable"].getBool()
      # The binary is rewritten whenever the source changes; the run is a
      # hit when its bytes are the recorded ones.
      check run["actionCachePolicy"].getStr() == "hybrid"
    # The collector waits for the runs (which wait for their compiles).
    check depLines(text) == @[
      "dep\tpkg.tests\tpkg.tests.test.alpha",
      "dep\tpkg.tests\tpkg.tests.test.a_b"]
    let dir = createTempDir("tests-fragment-per-test-", "")
    defer: removeDir(dir)
    writeFile(dir / "f.rbdyn", text)
    check countFragmentRuns(dir / "f.rbdyn") == 2

  test "an uncacheable compile gives uncacheable per-test compiles":
    var req = request()
    req.compile = compileTemplate()
    req.compile.uncacheable = true
    let recs = records(perTestFragmentText(req, threeTests[0 .. 0]))
    check not recs[0]["cacheable"].getBool(true)
    check recs[1]["cacheable"].getBool()
    # A compile without a stated policy states none.
    req.compile.actionCachePolicy = ""
    check not records(perTestFragmentText(req, threeTests[0 .. 0]))[0].hasKey(
      "actionCachePolicy")

  test "a listed test that is not a testCase is refused, by name":
    # Every listed name is a testCase: nothing to refuse.
    check notBuildableAlone(["p::alpha", "p::a*b"], ["p::alpha", "p::a*b"]) ==
      ""
    # A tests: block's test is listed but not among the testCases.
    let message = notBuildableAlone(["p::alpha", "p::block::framework",
      "p::s::t"], ["p::alpha"], "build/test-bin/suite")
    checkpoint(message)
    check "build/test-bin/suite" in message
    check "\"p::block::framework\"" in message
    check "\"p::s::t\"" in message
    check "\"p::alpha\"" notin message
    check "testCase" in message
    check "perTestBinaries off" in message
    # The person's listing of testCases alone: `#<n> <qualified name>`.
    check listTestCasesArgv("/b") ==
      @["/b", "--entrypoint=tests", "--list", "--list-test-cases"]
    check parseTestCaseListing("#1 p::m::alpha\r\n#3 p::m::a b\n\n") ==
      @["p::m::alpha", "p::m::a b"]

  test "a compile it cannot rewrite is refused":
    let base = compileTemplate().argv
    for bad in [
        @["/tools/nim", "c", "--nimcache:n", "src/suite.nim"],
        @["/tools/nim", "c", "--out:o", "src/suite.nim"],
        @["/tools/nim", "c", "--nimcache:n", "--out:o", "--out:p", "s.nim"],
        base & @["-d:entrypointsTest=beta"]]:
      checkpoint($bad)
      expect TestsFragmentError:
        discard perTestCompileArgv(bad, "alpha", "alpha")
    expect TestsFragmentError:
      discard perTestCompileArgv(base, "", "alpha")

suite "the producer's command line":

  test "the engine's command line parses back to the same request":
    let argv = producerListArgv("/bin/repro-tests-fragment", request())
    check argv[0] == "/bin/repro-tests-fragment"
    let command = parseProducerArgs(argv[1 .. ^1])
    check command.kind == pckList
    # The runner is not on the command line: the program is the runner.
    var expected = request()
    expected.runner = ""
    check command.request == expected
    var perTest = request()
    perTest.runner = ""
    perTest.compile = compileTemplate()
    perTest.compile.uncacheable = true
    let perTestCommand = parseProducerArgs(
      producerListArgv("/bin/repro-tests-fragment", perTest)[1 .. ^1])
    check perTestCommand.kind == pckList
    check perTestCommand.request == perTest
    let collect = parseProducerArgs(
      producerCheckArgv("/p", "f.rbdyn")[1 .. ^1])
    check collect.kind == pckCheck
    check collect.fragment == "f.rbdyn"

  test "a created run's command line parses back to the run mode":
    let argv = runnerArgv(Runner, "/abs/bin", "r/answer.json", "p::m::#x")
    check argv[0] == Runner
    let command = parseProducerArgs(argv[1 .. ^1])
    check command.kind == pckRun
    check command.runBinary == "/abs/bin"
    check command.answer == "r/answer.json"
    check command.selector == "p::m::#x"

  test "a malformed command line is refused with exit code 64":
    expect TestsFragmentError:
      discard parseProducerArgs(["--binary=/b", "--out=f"])
    expect TestsFragmentError:
      discard parseProducerArgs(["--bogus"])
    expect TestsFragmentError:
      discard parseProducerArgs(["--check=f", "--binary=/b"])
    let listing = @["--binary=/b", "--out=f", "--id-prefix=p", "--collector=p"]
    # A compile's details without its command line, and a command line
    # without the directory it runs in.
    expect TestsFragmentError:
      discard parseProducerArgs(listing & @["--compile-cwd=/abs"])
    expect TestsFragmentError:
      discard parseProducerArgs(listing & @["--compile-arg=nim"])
    expect TestsFragmentError:
      discard parseProducerArgs(["--check=f", "--compile-arg=nim"])
    # The run mode takes its three arguments and nothing else.
    expect TestsFragmentError:
      discard parseProducerArgs(["--run-test=t", "--binary=/b"])
    expect TestsFragmentError:
      discard parseProducerArgs(["--run-test=t", "--answer=a"])
    expect TestsFragmentError:
      discard parseProducerArgs(["--run-test=t", "--binary=/b",
        "--answer=a", "--out=f"])
    expect TestsFragmentError:
      discard parseProducerArgs(["--run-test=t", "--binary=/b",
        "--answer=a", "--check=f"])
    check runProducer(["--bogus"]) == 64
    check runProducer([]) == 64
    check runProducer(["--help"]) == 0

when defined(posix):
  const
    NoteTestProtocol = ": '\nexec-protocols/1\ntest/2\n\n'\n"
      ## A no-op shell line whose quoted text is an Executable Protocol Note
      ## document listing ``test/2``: the reader's scan finds it.
    NoteEarlierProtocol = ": '\nexec-protocols/1\ntest/1\n\n'\n"
      ## The same, listing only ``test/1``, which the reader drops.
    OutArg = "out=$(printf '%s\\n' \"$@\" | sed -n 's/^--out=//p')\n"
      ## Sets ``$out`` to the answer file the producer named.

  proc script(dir, name, body: string): string =
    result = dir / name
    writeFile(result, "#!/bin/sh\n" & body)
    setFilePermissions(result, {fpUserRead, fpUserWrite, fpUserExec})

  proc quoted(text: string): string =
    ## ``text`` in single quotes for the shell.
    "'" & text.replace("'", "'\\''") & "'"

  proc lister(tests: openArray[ListedTest]): string =
    ## A script body that answers ``--list`` with ``tests``.
    NoteTestProtocol & OutArg &
      "case \" $* \" in *' --list '*) printf '%s' " &
      quoted(listing(tests)) & " > \"$out\"; exit 0;; esac\n"

  suite "the note decides, and the binary is never probed":

    test "a binary whose note lists test/2 is listed and run per test":
      let dir = createTempDir("tests-fragment-list-", "")
      defer: removeDir(dir)
      # 256 KiB on stderr while listing: more than a pipe holds, so a reader
      # that drained stdout first would wait forever.
      let binary = script(dir, "lister", NoteTestProtocol & OutArg &
        "head -c 262144 /dev/zero | tr '\\0' x >&2\n" &
        "case \" $* \" in *' --list '*) printf '%s' " &
        quoted(listing(threeTests)) & " > \"$out\"; exit 0;; esac\n")
      check answersTestProtocol(binary)
      check listTests(binary) == threeTests
      let outPath = dir / "out" / "suite.rbdyn"
      var req = request()
      req.binary = binary
      req.fragment = outPath
      var wholeBinary = true
      check writePerTestFragment(req, wholeBinary) == 3
      check not wholeBinary
      check records(readFile(outPath)).len == 3
      # The program writes the same fragment, launching itself.
      removeFile(outPath)
      check runProducer(["--binary=" & binary, "--out=" & outPath,
        "--id-prefix=p", "--collector=p"], runner = "/me") == 0
      let recs = records(readFile(outPath))
      check recs.len == 3 and recs[0]["argv"][0].getStr() == "/me"

    test "a binary whose note lists no test protocol runs whole, unasked":
      let dir = createTempDir("tests-fragment-whole-", "")
      defer: removeDir(dir)
      let ran = dir / "ran"
      # No note, or a note listing only the earlier test/1. Either answers
      # any invocation, and records that it ran: the producer must not ask.
      for (name, note) in [("no-note", ""), ("earlier", NoteEarlierProtocol)]:
        let binary = script(dir, name, note & "touch " & quoted(ran) &
          "\n" & OutArg & "printf '%s' " & quoted(listing(threeTests)) &
          " > \"$out\" 2>/dev/null\nexit 0\n")
        check not answersTestProtocol(binary)
        let outPath = dir / "out" / (name & ".rbdyn")
        var req = request()
        req.binary = binary
        req.fragment = outPath
        var wholeBinary = false
        check writePerTestFragment(req, wholeBinary) == 1
        check wholeBinary
        check not fileExists(ran)
        let recs = records(readFile(outPath))
        check recs.len == 1 and strings(recs[0]["argv"]) == @[binary]
        check recs.len == 1 and
          recs[0]["id"].getStr() == "pkg.tests.whole-binary"
        # The program reports it, and succeeds.
        removeFile(outPath)
        check runProducer(["--binary=" & binary, "--out=" & outPath,
          "--id-prefix=p", "--collector=p"]) == 0
        check fileExists(outPath)
        # One binary per test needs the protocol: refused, no fragment.
        removeFile(outPath)
        req.compile = compileTemplate()
        var message = ""
        try:
          discard writePerTestFragment(req)
        except TestsFragmentError as err:
          message = err.msg
        checkpoint(message)
        check "perTestBinaries" in message
        check "test/2" in message
        check not fileExists(outPath)
        check not fileExists(ran)

    test "a binary that cannot be read is refused":
      let dir = createTempDir("tests-fragment-unreadable-", "")
      defer: removeDir(dir)
      expect TestsFragmentError:
        discard answersTestProtocol(dir / "missing")
      let outPath = dir / "suite.rbdyn"
      check runProducer(["--binary=" & (dir / "missing"), "--out=" & outPath,
        "--id-prefix=p", "--collector=p"]) == 1
      check not fileExists(outPath)

  suite "listing a binary":

    test "a failing listing is refused with its exit code and stderr":
      let dir = createTempDir("tests-fragment-fail-", "")
      defer: removeDir(dir)
      let binary = script(dir, "refuses", NoteTestProtocol &
        "echo 'no such thing' >&2\nexit 64\n")
      var message = ""
      try:
        discard listTests(binary)
      except TestsFragmentError as err:
        message = err.msg
      checkpoint(message)
      check "exited with code 64" in message
      check "no such thing" in message
      # The program reports it as a refusal (1), not a usage error, and
      # writes no fragment.
      let outPath = dir / "suite.rbdyn"
      check runProducer(["--binary=" & binary, "--out=" & outPath,
        "--id-prefix=p", "--collector=p"]) == 1
      check not fileExists(outPath)

    test "a listing that exits 0 without an answer writes no fragment":
      let dir = createTempDir("tests-fragment-noanswer-", "")
      defer: removeDir(dir)
      let binary = script(dir, "silent", NoteTestProtocol &
        "echo alpha\nexit 0\n")
      var message = ""
      try:
        discard listTests(binary)
      except TestsFragmentError as err:
        message = err.msg
      checkpoint(message)
      check "wrote no answer" in message
      let outPath = dir / "suite.rbdyn"
      check runProducer(["--binary=" & binary, "--out=" & outPath,
        "--id-prefix=p", "--collector=p"]) == 1
      check not fileExists(outPath)

    test "an empty listing writes no fragment":
      let dir = createTempDir("tests-fragment-empty-", "")
      defer: removeDir(dir)
      let binary = script(dir, "empty", lister([]))
      let outPath = dir / "suite.rbdyn"
      check runProducer(["--binary=" & binary, "--out=" & outPath,
        "--id-prefix=p", "--collector=p"]) == 1
      check not fileExists(outPath)

    test "one binary per test: a repeated qualified name writes no fragment":
      let dir = createTempDir("tests-fragment-twins-", "")
      defer: removeDir(dir)
      let binary = script(dir, "twins", lister([
        listed("twin", "p::m::twin", "#1"),
        listed("twin", "p::m::twin", "#2")]))
      let outPath = dir / "suite.rbdyn"
      var req = request()
      req.binary = binary
      req.fragment = outPath
      req.compile = compileTemplate()
      var message = ""
      try:
        discard writePerTestFragment(req)
      except TestsFragmentError as err:
        message = err.msg
      checkpoint(message)
      check "\"p::m::twin\"" in message
      check "more than once" in message
      check not fileExists(outPath)
      # Control: one binary for every test runs each by its id.
      req.compile = PerTestCompile()
      check writePerTestFragment(req) == 2

    test "one binary per test: a tests: block's test writes no fragment":
      let dir = createTempDir("tests-fragment-block-", "")
      defer: removeDir(dir)
      # The protocol lists a testCase and a tests: block's test; the person's
      # `--list-test-cases` names the testCase alone.
      let tests = @[listed("alpha", "p::m::alpha", "#1"),
        listed("framework", "p::m::block::framework", "#2")]
      let binary = script(dir, "mixed",
        "if [ \"$4\" = \"--list-test-cases\" ]; then " &
        "printf '#1 p::m::alpha\\n'; exit 0; fi\n" & lister(tests))
      let outPath = dir / "suite.rbdyn"
      var req = request()
      req.binary = binary
      req.fragment = outPath
      req.compile = compileTemplate()
      var message = ""
      try:
        discard writePerTestFragment(req)
      except TestsFragmentError as err:
        message = err.msg
      checkpoint(message)
      check "\"p::m::block::framework\"" in message
      check "perTestBinaries" in message
      check not fileExists(outPath)
      # Control: one binary for every test lists and writes both.
      req.compile = PerTestCompile()
      check writePerTestFragment(req) == 2
      check fileExists(outPath)

  suite "the run mode":

    proc runMode(dir, body: string; selector = "p::m::alpha"):
        tuple[code: int; answer: string] =
      ## Runs the run mode on a script binary with ``body``; the answer path
      ## is relative, as a fragment spells it, and is made absolute.
      let binary = script(dir, "bin-" & $body.len, body)
      result.answer = dir / "runs" / "alpha" / "answer.json"
      let previous = getCurrentDir()
      setCurrentDir(dir)
      defer: setCurrentDir(previous)
      result.code = runProducer(runnerArgv(Runner, binary,
        "runs/alpha/answer.json", selector)[1 .. ^1])

    test "it passes a test whose answer says pass, and fails one that fails":
      let dir = createTempDir("tests-fragment-run-", "")
      defer: removeDir(dir)
      let passing = dir.runMode(OutArg & "case \"$*\" in " &
        "*--run-exact=p::m::alpha*) printf '%s' " &
        quoted(resultDoc("p::m::alpha", "#1", "pass")) &
        " > \"$out\"; exit 0;; esac\nexit 9\n")
      check passing.code == 0
      check fileExists(passing.answer)
      let failing = dir.runMode(OutArg & "printf '%s' " &
        quoted(resultDoc("p::m::alpha", "#1", "fail", "boom")) &
        " > \"$out\"\nexit 1\n")
      check failing.code == 1

    test "a run that exits 0 without an answer fails":
      let dir = createTempDir("tests-fragment-run-none-", "")
      defer: removeDir(dir)
      # A stale answer from an earlier run is not read as this run's.
      createDir(dir / "runs" / "alpha")
      writeFile(dir / "runs" / "alpha" / "answer.json",
        resultDoc("p::m::alpha", "#1", "pass"))
      let silent = dir.runMode("exit 0\n")
      check silent.code == 1
      check not fileExists(silent.answer)

    test "a refused or crashed run fails, whatever its answer":
      let dir = createTempDir("tests-fragment-run-err-", "")
      defer: removeDir(dir)
      for code in [64, 70, 3]:
        let run = dir.runMode(OutArg & "printf '%s' " &
          quoted(resultDoc("p::m::alpha", "#1", "pass")) & " > \"$out\"\n" &
          "exit " & $code & "\n")
        check run.code == 1
      let killed = dir.runMode(OutArg & "printf '%s' " &
        quoted(resultDoc("p::m::alpha", "#1", "pass")) & " > \"$out\"\n" &
        "kill -9 $$\n")
      check killed.code == 1

    test "an xfail that failed does not fail the run; one with exit 1 does":
      let dir = createTempDir("tests-fragment-run-xfail-", "")
      defer: removeDir(dir)
      let expected = dir.runMode(OutArg & "printf '%s' " &
        quoted(resultDoc("p::m::alpha", "#1", "xfail", "known")) &
        " > \"$out\"\nexit 0\n")
      check expected.code == 0
      let contradicted = dir.runMode(OutArg & "printf '%s' " &
        quoted(resultDoc("p::m::alpha", "#1", "xfail", "known")) &
        " > \"$out\"\nexit 1\n")
      check contradicted.code == 1
