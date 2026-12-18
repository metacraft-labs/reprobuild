## ct_test_nim_unittest/tests_fragment — a test binary's tests, one created
## action per test.
##
## A test binary says which protocols it answers in its Executable Protocol
## Note, a short plain-text list of protocol ids carried in its own file
## (https://github.com/metacraft-labs/nim-exec-protocols). This module reads
## that note with nim-exec-protocols' reader, without running the binary, and
## speaks one test protocol, ``test/2`` (the id is ``exec_protocols/ids``'
## ``testProtocol``; this module names it nowhere else):
##
## * ``<binary> --exec-protocol=test/2 --out=<file> --list`` writes the
##   binary's tests to ``<file>`` as a ``test-list/2`` document: each test's
##   short name, its qualified name ``<package>::<module>::<suite>::<name>``
##   and its id ``#<n>``;
## * ``<binary> --exec-protocol=test/2 --out=<file> --run-exact=<test>`` runs
##   exactly that test, named by its qualified name (or by its id when two
##   tests share the qualified name), and writes its result to ``<file>`` as
##   a ``test-result/2`` document, whose ``status`` is ``pass``, ``fail``,
##   ``skip`` or ``xfail`` (failed as declared expected to fail).
##
## nim-entrypoints' tests entry answers it
## (https://github.com/metacraft-labs/nim-entrypoints, README §"Tests"), in a
## binary built with ``main`` and ``tests`` (``-d:entrypoint=main,tests``)
## and in a test-only one (``-d:entrypoint=tests``) alike.
##
## This module turns the listing into a ``repro-dynamic-graph-v1`` fragment
## whose ``create-action`` records each run one test, so the build graph
## runs, caches and reports a binary's tests one by one. It is the library
## half of the ``repro-tests-fragment`` program
## (``apps/repro-tests-fragment``), which the listing edge of
## ``NimUnittestBinary.runPerTest`` (``ct_test_nim_unittest``) runs, and it
## also holds the command lines the engine lowers that edge and its collector
## to, so the program and the engine cannot disagree about them.
##
## THE RECORD. Every test gets one record:
##
## * ``id``: ``<prefix>.test.<name>``, where ``<name>`` is the test's short
##   name with every character outside ``[A-Za-z0-9_-]`` replaced by ``_``,
##   and ``-2``, ``-3``, ... on a collision, in listing order;
## * ``argv``: this program's run mode (``runnerArgv``),
##   ``[<this program>, "--run-test=<test>", "--binary=<binary>",
##   "--answer=<runs>/answer.json"]``, where ``<test>`` is the qualified name,
##   or the id when the qualified name repeats;
## * ``scratchDirs``: ``[<runs>]``, the test's own directory
##   ``<fragment stem>.runs/<key>`` (``<key>`` is the id's part after
##   ``.test.``). The engine empties it before every run and nothing in it
##   is evidence, so the answer file never enters the key, and its path is
##   stable, so the argv and the key stay stable;
## * ``inputs``: ``[<binary>]``;
## * ``dependencyPolicy``: the automatic monitor;
## * ``cacheable``: true;
## * ``commandStatsId``: ``<stats name>::<qualified name>``, so RunQuota
##   keeps a duration per test, bounded by ``boundedCommandStatsKey``
##   (``repro_core/command_stats_key``; see "THE STATS KEYS" below).
##
## and a ``dep`` record makes the collector wait for it. So a created run is
## keyed as a declared execute edge is: on its argv (which names the test),
## its input's content (the binary) and what the monitor saw it read
## (``repro_build_engine``'s ``parseCreateActionRecord``). That is why the
## record names a policy: a cacheable record without one is refused there.
##
## THE RUN MODE judges the test by its answer, not by its exit code alone. It
## runs ``<binary> --exec-protocol=test/2 --out=<answer> --run-exact=<test>``
## with this process's standard streams (the test's output is the action's
## output), then applies the protocol's "what the caller concludes" table
## (``judgeTestRun``):
##
## * exit 0 with ``pass``, ``skip`` or ``xfail`` for the test, the run
##   succeeds (an expected failure that failed does not fail the run);
## * exit 1 with ``fail``, the test failed;
## * no answer file, an unreadable or empty one, a document of another
##   schema, one that does not name the test, or a status that disagrees
##   with the exit code (exit 0 with ``fail``, exit 1 with ``pass``), the
##   test failed: neither the exit code nor the file alone makes a pass;
## * exit 64 or 70, an error (a usage error, or no answer could be written),
##   and any other code or a signal, a crash: both fail the run.
##
## It exits 0 when the test passed, was skipped or failed as expected, and 1
## otherwise, which is what the engine reads.
##
## ONE BINARY PER TEST. With ``runPerTest(perTestBinaries = true)`` the
## request also carries the compile of the listed binary, as the engine
## lowered it (``PerTestCompile``), and every test gets a compile of its own
## ahead of its run:
##
## * ``id``: ``<prefix>.compile.<key>``;
## * ``argv``: the listed binary's compile with ``-d:entrypointsTest=<test>``
##   added (the qualified name), ``--out:<dir>/<file>`` moved to
##   ``--out:<dir>/<stem>.per-test/<key>/<file>`` and ``--nimcache:<dir>`` to
##   ``--nimcache:<dir>.per-test/<key>`` (``perTestCompileArgv``);
## * ``cwd``, ``env``, ``envPassthrough`` and ``inputs``: the listed binary's
##   compile's;
## * ``outputs``: the test's binary;
## * ``dependencyPolicy``: the automatic monitor; ``cacheable`` and
##   ``actionCachePolicy`` as the listed binary's compile has them.
##
## The run then launches the test's binary, takes it as its input, depends
## on its compile, and checks its inputs with the ``hybrid`` policy.
## nim-entrypoints builds a ``-d:entrypointsTest=<name>`` binary from that
## one ``testCase``
## (https://github.com/metacraft-labs/nim-entrypoints, README §"Tests"), so
## the binary of a test whose code did not change comes out byte-identical.
## Its compile ran again (the source changed) and wrote it anew, so its
## metadata moved; under the ``hybrid`` policy the engine then re-hashes it,
## finds the content it recorded, and serves the run from the cache (under
## the default ``timestamp`` policy the new metadata alone would rerun it).
## So an edit of one test reruns that test only. Two refusals come first:
##
## * a qualified name listed twice, which ``-d:entrypointsTest=`` could not
##   tell apart;
## * a test that is not a ``testCase`` (one of a ``tests:`` block), which
##   cannot be built alone. ``test/2`` does not tell a ``testCase`` from a
##   framework's test, so the producer runs the person's listing
##   ``<binary> --entrypoint=tests --list --list-test-cases`` (lines
##   ``#<n> <qualified name>``) and fails the listing edge, naming every
##   listed test it does not print (``notBuildableAlone``). It is the one
##   place this module reads a form written for a person.
##
## A BINARY WHOSE NOTE LISTS NO TEST PROTOCOL IS RUN AS A WHOLE: the fragment
## creates one run of the whole binary (``<prefix>.whole-binary``, argv
## ``[<binary>]``, otherwise as a test's run, without a scratch directory):
## sound, but not per test. One binary per test needs the protocol, so that
## mode refuses such a binary. Which binaries those are, and why a whole run
## of each is sound:
##
## * a classic ``std/unittest`` binary, or one of
##   ``ct_test_unittest_parallel``: it carries no note, and a bare run runs
##   every test, with a non-zero exit code when one fails;
## * a test-only ``std/unittest`` binary of a Nim whose note lists a test
##   protocol other than ``test/2`` (the codetracer Nim fork's lists the
##   earlier ``test/1``, which the reader does not know and drops): its bare
##   run is a classic run of every test, with the same exit code;
## * a nim-entrypoints binary built ``-d:testutils_test_build``: its note
##   lists no test protocol, and its ``tests:`` blocks run at module scope
##   when the process starts, so a bare run runs every test.
##
## The binary is never run to find out (no ``--entrypoint=list`` probe):
## asking a binary that does not answer a protocol what it answers can run
## its tests, or its ``main``, and read the outcome as an answer.
##
## KNOWN LIMIT. A ``-d:entrypoint=main,tests`` binary built against a
## nim-entrypoints whose note does not list ``test/2`` (one older than the
## note, or than ``test/2``) is run whole too, and its bare run runs ``main``
## alone, so it passes without running a test. Only the build's declaration,
## which names the ``tests`` entry, can tell such a binary from a classic
## one; reading it is not this module's yet. The nim-entrypoints this
## repository pins lists ``test/2``, so the binaries its own packages build
## are not affected.
##
## THE STATS KEYS. A test's run is keyed ``<stats name>::<qualified name>``,
## its per-test compile ``<stats name>::<qualified name>::compile`` and a
## whole binary's run ``<stats name>``, where the stats name is the binary as
## the recipe declared it. RunQuota's protocol carries at most 64 bytes of a
## key and cuts a longer one without an error, so two tests whose keys share
## their first 64 bytes, or a test's run and its compile, would pool one
## history and one learned lease size. Every key therefore goes through
## ``boundedCommandStatsKey``: one that fits is used verbatim, and a longer
## one keeps a prefix, then ``~`` and a hash of the whole key
## (``perTestRunStatsKey``, ``perTestCompileStatsKey``,
## ``wholeBinaryStatsKey``).
##
## WHAT IS REFUSED, AND WHY. The listing is the only thing that says what
## the binary's tests are, so a listing this module cannot turn into one
## exact run per test fails the listing edge instead of producing a graph
## that silently runs less than it should:
##
## * a binary whose note cannot be read;
## * a listing that exits non-zero, or writes no answer (the list is then
##   unknown);
## * a listing document of another schema, or one that is not well formed:
##   a test without a short name, a qualified name or an id, a name that
##   holds a line break, an id listed twice;
## * an empty listing: a collection that runs no test is not a passing run.

import std/[json, os, osproc, sets, strutils, tables, tempfiles]

import exec_protocols/[ids, reader]

import repro_core/ambient_execution
import repro_core/command_stats_key

when defined(posix):
  import std/posix
else:
  import repro_core/process_streams

when testProtocol != "test/2":
  # The run mode's conclusion table and the schema names below are
  # ``test/2``'s; a nim-exec-protocols whose test protocol is another needs
  # them reviewed, not silently relabelled.
  {.error: "ct_test_nim_unittest/tests_fragment speaks test/2, and this " &
    "nim-exec-protocols' testProtocol is " & testProtocol & "; move the " &
    "nim-exec-protocols pin to a revision whose testProtocol is test/2".}

const
  TestsFragmentProducerName* = "repro-tests-fragment"
    ## The program's name in ``apps/entrypoints.txt``. The engine finds it
    ## beside its own image, as it finds its other helper programs.
  TestProtocolArg* = "--exec-protocol=" & testProtocol
    ## The first argument of every invocation of the test protocol.
  TestProtocolMajor = testProtocol.split('/')[1]
  TestListSchema* = "test-list/" & TestProtocolMajor
    ## The schema of the listing document.
  TestResultSchema* = "test-result/" & TestProtocolMajor
    ## The schema of the result document.
  AnswerFileArg = "--out="
  ListOperation = "--list"
  RunExactPrefix = "--run-exact="
  PersonTestsEntryArg = "--entrypoint=tests"
    ## nim-entrypoints' run-time selector of the tests entry, in the
    ## person's listing ``listTestCasesArgv`` runs (in a test-only binary,
    ## which has no selector, the entry takes it as a framework argument and
    ## lists all the same).
  PersonListTestCasesArg = "--list-test-cases"
    ## Lists only the ``testCase`` tests, the ones a
    ## ``-d:entrypointsTest=<name>`` build can be made for.
  WholeBinaryIdPart* = "whole-binary"
    ## The id part of the one run of a binary whose note lists no test
    ## protocol: ``<prefix>.whole-binary``.
  RunsDirSuffix* = ".runs"
    ## ``<fragment stem>.runs/<key>``: a created run's scratch directory.
  ListDirSuffix* = ".list"
    ## ``<fragment stem>.list``: where the listing edge's answer is written
    ## and read back, then removed.
  AnswerFileName* = "answer.json"
    ## The answer file's name in a run's scratch directory.
  DynamicGraphHeader = "repro-dynamic-graph-v1"
  CreatedRunPolicyKind = "automaticMonitor"
    ## ``dependencyPolicy.kind`` of every created run: the engine's
    ## ``CreatedActionAutomaticMonitor``, the DSL's
    ## ``automaticMonitorPolicy()``. Spelled here rather than imported so
    ## the producer program does not link the build engine.

type
  TestsFragmentError* = object of CatchableError
    ## A listing that cannot become one exact run per test, a fragment that
    ## cannot be read back, or a malformed command line.

  ListedTest* = object
    ## One test of a ``test-list/2`` document.
    name*: string
      ## The short name.
    qualified*: string
      ## ``<package>::<module>::<suite>::<name>``.
    id*: string
      ## ``#<n>``, valid within this binary's listings only.
    xfail*: string
      ## The reason the test is declared expected to fail, or "".

  PerTestCompile* = object
    ## The compile of the listed binary, as the engine lowered it: the
    ## template of every test's own compile (see "ONE BINARY PER TEST" in
    ## the module header). An empty ``argv`` means one binary for every
    ## test.
    argv*: seq[string]
    cwd*: string
    env*: seq[string]
      ## ``NAME=value`` entries.
    envPassthrough*: seq[string]
    inputs*: seq[string]
    uncacheable*: bool
      ## The listed binary's compile is not cacheable, so neither is a
      ## test's.
    actionCachePolicy*: string
      ## The listed binary's compile's input-check policy, in the
      ## ``create-action`` spelling (``timestamp``, ``hybrid``,
      ## ``checksum``); "" for the engine's default.

  PerTestRequest* = object
    ## What the listing edge knows when it runs the producer.
    binary*: string
      ## The test binary, as the created runs launch it (absolute).
    fragment*: string
      ## Where the fragment is written.
    idPrefix*: string
      ## The prefix of every created action's id.
    collectorId*: string
      ## The action that waits for every created run.
    statsName*: string
      ## The binary's name in ``commandStatsId`` (the path the recipe
      ## declared, not the absolute one, so durations are kept per test
      ## whichever checkout ran them).
    cwd*: string
      ## The created runs' working directory.
    compile*: PerTestCompile
      ## Set for one binary per test.
    runner*: string
      ## The program each created run launches in its run mode: this
      ## producer, by its absolute path. Not part of the command line; the
      ## program sets it to its own path (``runProducer``).

  ProducerCommandKind* = enum
    pckList   ## list the binary's tests and write the fragment
    pckCheck  ## read a fragment back and report how many runs it creates
    pckRun    ## run one test and judge it by its answer (the run mode)

  ProducerCommand* = object
    case kind*: ProducerCommandKind
    of pckList:
      request*: PerTestRequest
    of pckCheck:
      fragment*: string
    of pckRun:
      runBinary*: string
        ## The test binary.
      answer*: string
        ## The answer file the binary is told to write.
      selector*: string
        ## The test, as ``--run-exact=`` names it.

  TestVerdictKind* = enum
    ## What a run of one test comes to, by the protocol's table of what the
    ## caller concludes.
    tvPassed           ## exit 0, ``pass``
    tvSkipped          ## exit 0, ``skip``
    tvFailedAsExpected ## exit 0, ``xfail``: does not fail the run
    tvFailed           ## exit 1, ``fail``
    tvNoAnswer         ## exit 0 or 1 without an answer for the test
    tvDisagrees        ## a status the exit code contradicts: the program's
                       ## fault, and a failure
    tvErrored          ## exit 64 or 70: no test result
    tvCrashed          ## any other exit code, or a signal

  TestVerdict* = object
    kind*: TestVerdictKind
    exitCode*: int
    message*: string
      ## What to show: the failure, the skip's reason, or why the run has
      ## no usable answer.

proc testListArgv*(binary, answer: string): seq[string] =
  ## The command line that lists ``binary``'s tests into ``answer``.
  @[binary, TestProtocolArg, AnswerFileArg & answer, ListOperation]

proc testRunArgv*(binary, answer, selector: string): seq[string] =
  ## The command line that runs exactly the test ``selector`` names and
  ## writes its result to ``answer``.
  @[binary, TestProtocolArg, AnswerFileArg & answer,
    RunExactPrefix & selector]

proc listTestCasesArgv*(binary: string): seq[string] =
  ## The person's command line that lists ``binary``'s ``testCase`` tests
  ## alone (see "ONE BINARY PER TEST" in the module header).
  @[binary, PersonTestsEntryArg, ListOperation, PersonListTestCasesArg]

proc answersTestProtocol*(binary: string): bool =
  ## Whether ``binary``'s Executable Protocol Note lists the test protocol,
  ## read with nim-exec-protocols' reader without running the binary. A
  ## binary without a note lists nothing. Raises ``TestsFragmentError``
  ## when the file cannot be read.
  try:
    readExecProtocols(binary).answers(testProtocol)
  except IOError, OSError:
    raise newException(TestsFragmentError, "cannot read the Executable " &
      "Protocol Note of " & binary & ": " & getCurrentExceptionMsg())

proc nameProblem(value: string): string =
  ## Why ``value`` cannot be one part of a test's spelling, or "".
  if value.len == 0:
    return "is empty"
  for ch in value:
    if ch in {'\r', '\n', '\0'}:
      return "holds a line break or a NUL"

proc isTestId(value: string): bool =
  value.len > 1 and value[0] == '#' and value[1 .. ^1].allCharsInSet(Digits)

proc parseTestList*(document: string; binary = ""): seq[ListedTest] =
  ## The tests of ``document``, a ``test-list/2`` answer, in listing order.
  ## Refuses another schema, a malformed test, an id listed twice and an
  ## empty listing (see the module header); ``binary`` only names the
  ## binary in the message.
  let who = if binary.len > 0: binary else: "the test binary"
  var root: JsonNode
  try:
    root = parseJson(document)
  except CatchableError:
    raise newException(TestsFragmentError, who & ": its " & testProtocol &
      " listing is not a JSON document: " & getCurrentExceptionMsg())
  if root.kind != JObject or root{"schema"}.getStr() != TestListSchema:
    raise newException(TestsFragmentError, who & ": its " & testProtocol &
      " listing is not a " & TestListSchema & " document")
  let tests = root{"tests"}
  if tests.isNil or tests.kind != JArray:
    raise newException(TestsFragmentError, who & ": its " & TestListSchema &
      " document has no \"tests\" list")
  var ids = initHashSet[string]()
  for index, node in tests.elems:
    let at = "test " & $(index + 1) & " of the listing"
    if node.kind != JObject:
      raise newException(TestsFragmentError, who & ": " & at &
        " is not an object")
    var test = ListedTest(name: node{"name"}.getStr(),
      qualified: node{"qualified"}.getStr(), id: node{"id"}.getStr(),
      xfail: node{"xfail"}.getStr())
    for (field, value) in [("name", test.name),
        ("qualified", test.qualified), ("id", test.id)]:
      let problem = nameProblem(value)
      if problem.len > 0:
        raise newException(TestsFragmentError, who & ": the " & field &
          " of " & at & " " & problem)
    if not isTestId(test.id):
      raise newException(TestsFragmentError, who & ": the id of " & at &
        " is " & test.id.escape & ", not #<n>")
    if ids.containsOrIncl(test.id):
      raise newException(TestsFragmentError, who & " lists the id " &
        test.id & " more than once")
    result.add(test)
  if result.len == 0:
    raise newException(TestsFragmentError, who & " lists no tests. A " &
      "per-test collection of a binary that has none would run nothing " &
      "and pass; declare the binary's tests (testCase, or a tests: block) " &
      "or run it as a whole")

proc testSelectors*(tests: openArray[ListedTest]): seq[string] =
  ## The ``--run-exact=`` value that selects each of ``tests``, in order:
  ## its qualified name, or its id when another listed test has the same
  ## qualified name (the protocol's rule for a runner).
  var count = initCountTable[string]()
  for test in tests:
    count.inc(test.qualified)
  for test in tests:
    result.add(if count[test.qualified] > 1: test.id else: test.qualified)

proc repeatedQualifiedNames*(tests: openArray[ListedTest]): seq[string] =
  ## Every qualified name ``tests`` lists more than once, each once.
  var seen = initHashSet[string]()
  for test in tests:
    if seen.containsOrIncl(test.qualified) and
        test.qualified notin result:
      result.add(test.qualified)

proc parseTestCaseListing*(output: string): seq[string] =
  ## The qualified names in ``output``, the standard output of the person's
  ## ``--entrypoint=tests --list --list-test-cases``: one ``#<n>
  ## <qualified name>`` per line. A line without the id is taken whole.
  for raw in output.split('\n'):
    let line = if raw.endsWith('\r'): raw[0 ..< raw.high] else: raw
    if line.len == 0:
      continue
    let space = line.find(' ')
    if space > 0 and isTestId(line[0 ..< space]):
      result.add(line[space + 1 .. ^1])
    else:
      result.add(line)

proc notBuildableAlone*(names, testCases: openArray[string];
                        binary = ""): string =
  ## "" when every listed name in ``names`` is one of ``testCases`` (what
  ## ``--list-test-cases`` printed); otherwise the refusal of one binary per
  ## test, naming each test that is not a ``testCase``. Such a test belongs
  ## to a ``tests:`` block, whose framework runs the whole block, so
  ## nim-entrypoints cannot compile it alone and its per-test compile would
  ## fail. ``binary`` only names the binary in the message.
  let who = if binary.len > 0: binary else: "the test binary"
  let buildable = toHashSet(testCases)
  var refused: seq[string] = @[]
  for name in names:
    if name notin buildable:
      refused.add(name.escape())
  if refused.len == 0:
    return ""
  who & ": one binary per test (perTestBinaries = true) builds each test " &
    "with -d:entrypointsTest=<name>, which compiles a testCase alone, and " &
    "these tests are not testCases (they belong to a tests: block, whose " &
    "framework runs the whole block): " & refused.join(", ") & ". Declare " &
    "them with testCase, or turn perTestBinaries off to run every test " &
    "from one binary"

proc testActionIdPart*(name: string): string =
  ## ``name`` spelled with the characters an action id part keeps.
  for ch in name:
    if ch in {'a' .. 'z', 'A' .. 'Z', '0' .. '9', '_', '-'}:
      result.add(ch)
    else:
      result.add('_')

proc perTestActionIds*(idPrefix: string; names: openArray[string]):
    seq[string] =
  ## The created action's id for each of ``names`` (short names), in order.
  ## Two names that spell the same (``a b`` and ``a_b``, or one short name
  ## in two suites) get ``-2``, ``-3``, ... in listing order, so every id is
  ## unique and the same listing always gives the same ids (they are part of
  ## each run's cache key).
  var taken = initHashSet[string]()
  for name in names:
    let base = idPrefix & ".test." & testActionIdPart(name)
    var candidate = base
    var suffix = 2
    while taken.contains(candidate):
      candidate = base & "-" & $suffix
      inc suffix
    taken.incl(candidate)
    result.add(candidate)

proc runsDir*(fragment, key: string): string =
  ## The scratch directory of the created run whose key is ``key``:
  ## ``<fragment stem>.runs/<key>``, beside the fragment.
  changeFileExt(fragment, "") & RunsDirSuffix / key

const
  NimOutFlag = "--out:"
  NimNimcacheFlag = "--nimcache:"
  EntrypointsTestDefine* = "-d:entrypointsTest="
    ## nim-entrypoints' define for a binary of one ``testCase``.
  PerTestRunCachePolicy* = "hybrid"
    ## The input-check policy of a run of a test's own binary: its binary
    ## is rewritten whenever the source changes, and is a hit when the
    ## bytes are the recorded ones (see "ONE BINARY PER TEST").

proc perTestCompileArgv*(argv: openArray[string]; name, key: string):
    tuple[argv: seq[string]; output: string] =
  ## The compile of the test ``name``'s own binary, from the compile of the
  ## listed binary (``argv``): ``-d:entrypointsTest=<name>`` added ahead of
  ## ``--out:``, the output moved to ``<dir>/<stem>.per-test/<key>/<file>``
  ## and the nimcache to ``<nimcache>.per-test/<key>``, so no two tests'
  ## compiles share a file. Returns the new command line and the output as
  ## it spells it (relative to the compile's working directory, or
  ## absolute). Refuses a compile without exactly one ``--out:`` and one
  ## ``--nimcache:``, and one that already selects a test.
  if name.len == 0 or key.len == 0:
    raise newException(TestsFragmentError,
      "a per-test compile needs the test's name and key")
  var outAt = -1
  var cacheAt = -1
  for i, arg in argv:
    if arg.startsWith(NimOutFlag):
      if outAt >= 0:
        raise newException(TestsFragmentError, "the test binary's compile " &
          "names its output twice (" & NimOutFlag & "); cannot build one " &
          "binary per test from it")
      outAt = i
    elif arg.startsWith(NimNimcacheFlag):
      if cacheAt >= 0:
        raise newException(TestsFragmentError, "the test binary's compile " &
          "names its nimcache twice (" & NimNimcacheFlag & "); cannot " &
          "build one binary per test from it")
      cacheAt = i
    elif arg.startsWith(EntrypointsTestDefine):
      raise newException(TestsFragmentError, "the test binary's compile " &
        "already selects one test (" & arg & "); the listed binary must " &
        "carry every test")
  if outAt < 0 or cacheAt < 0:
    raise newException(TestsFragmentError, "the test binary's compile has " &
      "no " & (if outAt < 0: NimOutFlag else: NimNimcacheFlag) & " argument " &
      "(" & argv.join(" ") & "); one binary per test needs a nim compile " &
      "that names both")
  let output = argv[outAt][NimOutFlag.len .. ^1]
  let cache = argv[cacheAt][NimNimcacheFlag.len .. ^1]
  if output.len == 0 or cache.len == 0:
    raise newException(TestsFragmentError, "the test binary's compile " &
      "names an empty output or nimcache")
  let (dir, stem, _) = splitFile(output)
  result.output = dir / (stem & ".per-test") / key / extractFilename(output)
  for i, arg in argv:
    if i == outAt:
      result.argv.add(EntrypointsTestDefine & name)
      result.argv.add(NimOutFlag & result.output)
    elif i == cacheAt:
      result.argv.add(NimNimcacheFlag & ((cache & ".per-test") / key))
    else:
      result.argv.add(arg)

# ---------------------------------------------------------------------------
# The producer's command line. The engine builds it (``producerListArgv``,
# ``producerCheckArgv``), the fragment holds the run mode's
# (``runnerArgv``), and the program parses both (``parseProducerArgs``).
# ---------------------------------------------------------------------------

const
  BinaryFlag = "--binary="
  OutFlag = "--out="
  IdPrefixFlag = "--id-prefix="
  CollectorFlag = "--collector="
  StatsNameFlag = "--stats-name="
  CwdFlag = "--cwd="
  CheckFlag = "--check="
  RunTestFlag = "--run-test="
    ## The run mode: the test to run, as ``--run-exact=`` names it.
  AnswerFlag = "--answer="
    ## The run mode: the answer file the test binary is told to write.
  CompileArgFlag = "--compile-arg="
    ## Repeated, in order: the listed binary's compile command line.
  CompileCwdFlag = "--compile-cwd="
  CompileEnvFlag = "--compile-env="
  CompileEnvPassthroughFlag = "--compile-env-passthrough="
  CompileInputFlag = "--compile-input="
  CompileUncacheableFlag = "--compile-uncacheable"
  CompileCachePolicyFlag = "--compile-cache-policy="

proc runnerArgv*(runner, binary, answer, selector: string): seq[string] =
  ## A created run's command line: ``runner`` (this program) in its run
  ## mode, running the test ``selector`` of ``binary`` with ``answer`` as
  ## the answer file (see "THE RUN MODE" in the module header).
  @[runner, RunTestFlag & selector, BinaryFlag & binary, AnswerFlag & answer]

proc perTestRunStatsKey*(statsName, qualified: string): string =
  ## The RunQuota stats key of the run of the test listed with the
  ## qualified name ``qualified``: ``<stats name>::<qualified name>``,
  ## bounded (see "THE STATS KEYS").
  boundedCommandStatsKey(statsName & "::" & qualified)

proc perTestCompileStatsKey*(statsName, qualified: string): string =
  ## The RunQuota stats key of the per-test compile of ``qualified``:
  ## ``<stats name>::<qualified name>::compile``, bounded (see "THE STATS
  ## KEYS"). The whole key is hashed, so it never equals its run's key.
  boundedCommandStatsKey(statsName & "::" & qualified & "::compile")

proc wholeBinaryStatsKey*(statsName: string): string =
  ## The RunQuota stats key of one run of a whole binary: ``<stats name>``,
  ## bounded (see "THE STATS KEYS").
  boundedCommandStatsKey(statsName)

proc perTestFragmentText*(request: PerTestRequest;
                          tests: openArray[ListedTest]): string =
  ## The ``repro-dynamic-graph-v1`` fragment for ``tests``: one
  ## ``create-action`` record per test (and, for one binary per test, one
  ## for its compile ahead of it; see the module header) and the
  ## collector's ``dep`` on each run.
  if request.collectorId.len == 0:
    raise newException(TestsFragmentError,
      "a per-test fragment needs the collector's action id")
  if request.runner.len == 0:
    raise newException(TestsFragmentError,
      "a per-test fragment needs the program its runs launch")
  var names: seq[string] = @[]
  for test in tests:
    names.add(test.name)
  let ids = perTestActionIds(request.idPrefix, names)
  let selectors = testSelectors(tests)
  let perTestBinaries = request.compile.argv.len > 0
  let runPrefix = request.idPrefix & ".test."
  result = DynamicGraphHeader & "\n"
  for i, test in tests:
    let key = ids[i][runPrefix.len .. ^1]
    var binary = request.binary
    var deps: seq[string] = @[]
    if perTestBinaries:
      let compiled = perTestCompileArgv(request.compile.argv, test.qualified,
        key)
      let compileId = request.idPrefix & ".compile." & key
      binary =
        if compiled.output.isAbsolute: compiled.output
        else: normalizedPath(request.compile.cwd / compiled.output)
      let compileRecord = %*{
        "id": compileId,
        "argv": compiled.argv,
        "cwd": request.compile.cwd,
        "env": request.compile.env,
        "envPassthrough": request.compile.envPassthrough,
        "inputs": request.compile.inputs,
        "outputs": [compiled.output],
        "dependencyPolicy": {"kind": CreatedRunPolicyKind},
        "cacheable": not request.compile.uncacheable,
        "commandStatsId": perTestCompileStatsKey(request.statsName,
          test.qualified)
      }
      if request.compile.actionCachePolicy.len > 0:
        compileRecord["actionCachePolicy"] =
          %request.compile.actionCachePolicy
      result.add("create-action\t" & $compileRecord & "\n")
      deps.add(compileId)
    let scratch = runsDir(request.fragment, key)
    let record = %*{
      "id": ids[i],
      "argv": runnerArgv(request.runner, binary, scratch / AnswerFileName,
        selectors[i]),
      "cwd": request.cwd,
      "inputs": [binary],
      "scratchDirs": [scratch],
      "dependencyPolicy": {"kind": CreatedRunPolicyKind},
      "cacheable": true,
      "commandStatsId": perTestRunStatsKey(request.statsName, test.qualified)
    }
    if perTestBinaries:
      record["deps"] = %deps
      record["actionCachePolicy"] = %PerTestRunCachePolicy
    # `$` renders a JsonNode on one line, escaping any line break or tab a
    # string holds, as the fragment's line-oriented grammar requires.
    result.add("create-action\t" & $record & "\n")
  for id in ids:
    result.add("dep\t" & request.collectorId & "\t" & id & "\n")

proc wholeBinaryFragmentText*(request: PerTestRequest): string =
  ## The fragment of a binary whose note lists no test protocol: one run of
  ## the whole binary, ``<prefix>.whole-binary`` (see "A BINARY WHOSE NOTE
  ## LISTS NO TEST PROTOCOL" in the module header), keyed and monitored as
  ## a test's run is, and the collector's ``dep`` on it.
  if request.collectorId.len == 0:
    raise newException(TestsFragmentError,
      "a per-test fragment needs the collector's action id")
  let id = request.idPrefix & "." & WholeBinaryIdPart
  let record = %*{
    "id": id,
    "argv": [request.binary],
    "cwd": request.cwd,
    "inputs": [request.binary],
    "dependencyPolicy": {"kind": CreatedRunPolicyKind},
    "cacheable": true,
    "commandStatsId": wholeBinaryStatsKey(request.statsName)
  }
  DynamicGraphHeader & "\n" & "create-action\t" & $record & "\n" &
    "dep\t" & request.collectorId & "\t" & id & "\n"

# ---------------------------------------------------------------------------
# Running the test binary.
# ---------------------------------------------------------------------------

proc appendBytes(sink: var string; buffer: openArray[char]; n: int) =
  let start = sink.len
  sink.setLen(start + n)
  copyMem(addr sink[start], unsafeAddr buffer[0], n)

proc captureSplit(program: string; args: openArray[string]):
    tuple[code: int; stdout, stderr: string] =
  ## Run ``program`` with its standard output and error captured apart. What
  ## a listing prints is shown only when it fails.
  ##
  ## ``program`` is the test binary: the listing edge's declared input, run
  ## by its absolute path (no ``PATH`` search) under that edge's monitor,
  ## so what it is and what it reads are the edge's evidence. There is no
  ## typed execution profile for a binary the build itself produced, hence
  ## the explicit ``uncontrolledStartProcess``.
  let process = uncontrolledStartProcess(program, args = args, options = {})
  defer: process.close()
  when defined(posix):
    # Both pipes are drained as they fill, so a child that writes much to
    # one stream while this reads the other cannot block on a full pipe.
    var fds = [
      TPollfd(fd: process.outputHandle.cint, events: POLLIN),
      TPollfd(fd: process.errorHandle.cint, events: POLLIN)]
    var open = 2
    var buffer: array[8192, char]
    while open > 0:
      let ready = poll(addr fds[0], Tnfds(fds.len), -1)
      if ready < 0:
        if errno == EINTR:
          continue
        raiseOSError(osLastError(), "waiting for " & program)
      for i in 0 .. fds.high:
        if fds[i].fd < 0 or fds[i].revents == 0:
          continue
        let n = read(fds[i].fd, addr buffer[0], buffer.len)
        if n > 0:
          if i == 0:
            appendBytes(result.stdout, buffer, n)
          else:
            appendBytes(result.stderr, buffer, n)
        elif n == 0 or errno != EINTR:
          # End of the stream (or an error reading it): poll ignores a
          # negative descriptor from now on.
          fds[i].fd = -1
          dec open
    result.code = process.waitForExit()
  else:
    # Windows: pipes cannot be polled. A listing writes little to either
    # stream, so standard output is read to its end first. `drainStream`
    # reads to the write end's close, not to the first short read, which on
    # a Windows pipe is only the writer pausing.
    result.stdout = drainStream(process.outputStream)
    result.stderr = drainStream(process.errorStream)
    result.code = process.waitForExit()

proc runCommand(argv: openArray[string]):
    tuple[code: int; stdout, stderr: string] =
  ## Runs ``argv`` with its streams apart. Raises ``TestsFragmentError`` when
  ## it cannot run.
  try:
    result = captureSplit(argv[0], argv[1 .. ^1])
  except OSError as err:
    raise newException(TestsFragmentError,
      "cannot run " & argv.join(" ") & ": " & err.msg)

proc refuseExit(argv: openArray[string];
                outcome: tuple[code: int; stdout, stderr: string]) =
  ## Raises ``TestsFragmentError`` for a listing command that exited
  ## non-zero, with what it said.
  if outcome.code != 0:
    var message = argv.join(" ") & " exited with code " & $outcome.code
    let detail = (outcome.stderr & outcome.stdout).strip()
    if detail.len > 0:
      message.add(":\n" & detail)
    raise newException(TestsFragmentError, message)

proc readAnswer(path: string): tuple[answered: bool; text: string] =
  ## The answer file at ``path``: not answered when it is missing, empty or
  ## cannot be read (the note's rule for an answer file).
  try:
    if not fileExists(path):
      return
    result.text = readFile(path)
    result.answered = result.text.len > 0
  except IOError, OSError:
    result = (answered: false, text: "")

proc listTests*(binary: string; scratch = ""): seq[ListedTest] =
  ## ``binary``'s tests, as its ``test/2`` listing names them. The answer
  ## goes to ``scratch``, a directory made empty for it and removed again
  ## afterwards, so the listing edge's monitor sees it only as the edge's
  ## own temporary. ``scratch`` is a fixed path (the listing edge passes
  ## ``<fragment stem>.list``): a random one would make the edge read
  ## entropy and keep it out of the cache. "" takes a fresh temporary
  ## directory, for a caller outside the build graph. Raises
  ## ``TestsFragmentError`` when the listing exits non-zero, writes no
  ## answer, or cannot be run per test (``parseTestList``).
  var dir = scratch
  try:
    if dir.len == 0:
      dir = createTempDir("repro-tests-list-", "")
    else:
      if dirExists(dir):
        removeDir(dir)
      createDir(dir)
    dir = absolutePath(dir)
  except OSError, IOError:
    raise newException(TestsFragmentError, "cannot prepare the listing's " &
      "answer directory " & dir & ": " & getCurrentExceptionMsg())
  defer:
    try: removeDir(dir)
    except OSError: discard
  let answer = dir / AnswerFileName
  let argv = testListArgv(binary, answer)
  refuseExit(argv, runCommand(argv))
  let read = readAnswer(answer)
  if not read.answered:
    raise newException(TestsFragmentError, argv.join(" ") & " exited 0 " &
      "and wrote no answer, so its list of tests is unknown")
  parseTestList(read.text, binary)

proc listTestCases*(binary: string): seq[string] =
  ## The qualified names ``<binary> --entrypoint=tests --list
  ## --list-test-cases`` prints: its ``testCase`` tests. May be empty.
  let argv = listTestCasesArgv(binary)
  let outcome = runCommand(argv)
  refuseExit(argv, outcome)
  parseTestCaseListing(outcome.stdout)

proc judgeTestRun*(exitCode: int; answered: bool; answer, selector: string):
    TestVerdict =
  ## What a run of the one test ``selector`` comes to, from its exit code
  ## and its answer file (``answered`` false when there is none, or it is
  ## empty or unreadable), by the protocol's table of what the caller
  ## concludes (see "THE RUN MODE" in the module header).
  result.exitCode = exitCode
  if exitCode in [64, 70]:
    result.kind = tvErrored
    result.message = "exited with " & $exitCode & (if exitCode == 64:
      " (a usage error: the binary does not answer " & testProtocol &
        " this way, or refused the test's name)"
      else: " (it could not write its answer)") & "; not a test result"
    return
  if exitCode notin [0, 1]:
    result.kind = tvCrashed
    result.message = "exited with " & $exitCode & ": the process crashed"
    return
  result.kind = tvNoAnswer
  if not answered:
    result.message = "exited with " & $exitCode & " and wrote no answer"
    return
  var root: JsonNode
  try:
    root = parseJson(answer)
  except CatchableError:
    result.message = "its answer is not a JSON document"
    return
  if root.kind != JObject or root{"schema"}.getStr() != TestResultSchema:
    result.message = "its answer is not a " & TestResultSchema & " document"
    return
  let tests = root{"tests"}
  var found: JsonNode = nil
  if not tests.isNil and tests.kind == JArray:
    for node in tests:
      if node.kind == JObject and (node{"qualified"}.getStr() == selector or
          node{"id"}.getStr() == selector):
        found = node
        break
  if found.isNil:
    result.message = "its answer does not name the test it ran"
    return
  let status = found{"status"}.getStr()
  result.message = found{"message"}.getStr()
  case status
  of "pass", "skip", "xfail":
    if exitCode == 0:
      result.kind =
        case status
        of "pass": tvPassed
        of "skip": tvSkipped
        else: tvFailedAsExpected
      return
  of "fail":
    if exitCode == 1:
      result.kind = tvFailed
      return
  else:
    result.message = "its answer gives the status " & status.escape &
      ", which " & testProtocol & " does not define"
    return
  result.kind = tvDisagrees
  result.message = "exited with " & $exitCode & " but its answer says " &
    status & " (the program broke " & testProtocol & ": its exit code and " &
    "answer must agree)" &
    (if result.message.len > 0: ": " & result.message else: "")

proc runPasses*(verdict: TestVerdict): bool =
  ## Whether the run of the test succeeds: it passed, was skipped, or failed
  ## as declared expected to fail.
  verdict.kind in {tvPassed, tvSkipped, tvFailedAsExpected}

proc runSelectedTest*(binary, answer, selector: string): TestVerdict =
  ## Runs the test ``selector`` of ``binary`` with ``answer`` as its answer
  ## file (made absolute against the working directory, its directory
  ## created and any file already there removed, so a stale answer cannot
  ## stand for this run) and judges it (``judgeTestRun``). The binary
  ## inherits this process's standard streams: what the test prints is the
  ## run's output. Raises ``TestsFragmentError`` when the binary cannot be
  ## started.
  let path = absolutePath(answer)
  try:
    createDir(path.parentDir)
    if fileExists(path):
      removeFile(path)
  except OSError, IOError:
    raise newException(TestsFragmentError, "cannot prepare the answer " &
      "file " & path & ": " & getCurrentExceptionMsg())
  let argv = testRunArgv(binary, path, selector)
  var code = -1
  try:
    # See ``captureSplit`` on the untyped launch of a built test binary.
    let process = uncontrolledStartProcess(argv[0], args = argv[1 .. ^1],
      options = {poParentStreams})
    defer: process.close()
    code = process.waitForExit()
  except OSError as err:
    raise newException(TestsFragmentError,
      "cannot run " & argv.join(" ") & ": " & err.msg)
  let read = readAnswer(path)
  judgeTestRun(code, read.answered, read.text, selector)

proc writeFragmentFile(path, text: string) =
  let dir = path.parentDir
  if dir.len > 0:
    createDir(dir)
  writeFile(path, text)

proc writePerTestFragment*(request: PerTestRequest;
                           wholeBinary: var bool): int =
  ## Read ``request.binary``'s note, list its tests and write their fragment
  ## to ``request.fragment``. Returns the number of runs the fragment
  ## creates: one per test, or one for the whole binary when its note lists
  ## no test protocol, which sets ``wholeBinary``.
  wholeBinary = false
  if not answersTestProtocol(request.binary):
    if request.compile.argv.len > 0:
      raise newException(TestsFragmentError, request.binary & ": one " &
        "binary per test (perTestBinaries = true) needs a binary that " &
        "answers " & testProtocol & ", and its Executable Protocol Note " &
        "does not list it. Build it with nim-entrypoints' tests entry " &
        "(`import entrypoints/tests`, -d:entrypoint=main,tests), or turn " &
        "perTestBinaries off")
    wholeBinary = true
    writeFragmentFile(request.fragment, wholeBinaryFragmentText(request))
    return 1
  let tests = listTests(request.binary,
    changeFileExt(request.fragment, "") & ListDirSuffix)
  if request.compile.argv.len > 0:
    # One binary per test: refuse what a per-test compile cannot build,
    # naming it, rather than let its compile fail.
    let repeated = repeatedQualifiedNames(tests)
    if repeated.len > 0:
      var quoted: seq[string] = @[]
      for name in repeated:
        quoted.add(name.escape())
      raise newException(TestsFragmentError, request.binary & " lists " &
        quoted.join(", ") & " more than once. One binary per test " &
        "(perTestBinaries = true) builds each test with " &
        "-d:entrypointsTest=<qualified name>, which cannot tell such tests " &
        "apart; rename them, or turn perTestBinaries off")
    var qualified: seq[string] = @[]
    for test in tests:
      qualified.add(test.qualified)
    let refusal = notBuildableAlone(qualified, listTestCases(request.binary),
      request.binary)
    if refusal.len > 0:
      raise newException(TestsFragmentError, refusal)
  writeFragmentFile(request.fragment, perTestFragmentText(request, tests))
  tests.len

proc writePerTestFragment*(request: PerTestRequest): int =
  ## ``writePerTestFragment`` without asking whether the binary was run as a
  ## whole.
  var wholeBinary = false
  writePerTestFragment(request, wholeBinary)

proc countFragmentRuns*(path: string): int =
  ## The number of runs the fragment at ``path`` makes the collector wait
  ## for (its ``dep`` records; a test's compile is not one), after checking
  ## its header. What the collector reports.
  if not fileExists(path):
    raise newException(TestsFragmentError,
      "per-test fragment missing: " & path)
  let lines = readFile(path).splitLines()
  if lines.len == 0 or lines[0] != DynamicGraphHeader:
    raise newException(TestsFragmentError,
      path & ": missing " & DynamicGraphHeader & " header")
  for line in lines:
    if line.startsWith("dep\t"):
      inc result

proc producerListArgv*(producer: string; request: PerTestRequest):
    seq[string] =
  ## The listing edge's command line. ``request.runner`` is not on it: the
  ## program is the runner (see ``runProducer``).
  result = @[producer,
    BinaryFlag & request.binary,
    OutFlag & request.fragment,
    IdPrefixFlag & request.idPrefix,
    CollectorFlag & request.collectorId,
    StatsNameFlag & request.statsName,
    CwdFlag & request.cwd]
  if request.compile.argv.len > 0:
    for arg in request.compile.argv:
      result.add(CompileArgFlag & arg)
    result.add(CompileCwdFlag & request.compile.cwd)
    for entry in request.compile.env:
      result.add(CompileEnvFlag & entry)
    for name in request.compile.envPassthrough:
      result.add(CompileEnvPassthroughFlag & name)
    for input in request.compile.inputs:
      result.add(CompileInputFlag & input)
    if request.compile.uncacheable:
      result.add(CompileUncacheableFlag)
    if request.compile.actionCachePolicy.len > 0:
      result.add(CompileCachePolicyFlag & request.compile.actionCachePolicy)

proc producerCheckArgv*(producer, fragment: string): seq[string] =
  ## The collector's command line.
  @[producer, CheckFlag & fragment]

proc parseProducerArgs*(args: openArray[string]): ProducerCommand =
  ## Parse ``repro-tests-fragment``'s arguments. Raises
  ## ``TestsFragmentError`` naming what is wrong.
  var request = PerTestRequest()
  var check = ""
  var runTest = ""
  var sawRunTest = false
  var answer = ""
  var sawList = false
  for arg in args:
    template take(flag: string; field: untyped) =
      field = arg[flag.len .. ^1]
      sawList = true
    if arg.startsWith(BinaryFlag):
      # Shared by the listing and the run mode; not counted as a listing
      # argument.
      request.binary = arg[BinaryFlag.len .. ^1]
    elif arg.startsWith(OutFlag): take(OutFlag, request.fragment)
    elif arg.startsWith(IdPrefixFlag): take(IdPrefixFlag, request.idPrefix)
    elif arg.startsWith(CollectorFlag):
      take(CollectorFlag, request.collectorId)
    elif arg.startsWith(StatsNameFlag): take(StatsNameFlag, request.statsName)
    elif arg.startsWith(CwdFlag): take(CwdFlag, request.cwd)
    elif arg.startsWith(CompileArgFlag):
      request.compile.argv.add(arg[CompileArgFlag.len .. ^1])
      sawList = true
    elif arg.startsWith(CompileCwdFlag):
      take(CompileCwdFlag, request.compile.cwd)
    elif arg.startsWith(CompileEnvFlag):
      request.compile.env.add(arg[CompileEnvFlag.len .. ^1])
      sawList = true
    elif arg.startsWith(CompileEnvPassthroughFlag):
      request.compile.envPassthrough.add(
        arg[CompileEnvPassthroughFlag.len .. ^1])
      sawList = true
    elif arg.startsWith(CompileInputFlag):
      request.compile.inputs.add(arg[CompileInputFlag.len .. ^1])
      sawList = true
    elif arg == CompileUncacheableFlag:
      request.compile.uncacheable = true
      sawList = true
    elif arg.startsWith(CompileCachePolicyFlag):
      take(CompileCachePolicyFlag, request.compile.actionCachePolicy)
    elif arg.startsWith(CheckFlag): check = arg[CheckFlag.len .. ^1]
    elif arg.startsWith(RunTestFlag):
      runTest = arg[RunTestFlag.len .. ^1]
      sawRunTest = true
    elif arg.startsWith(AnswerFlag): answer = arg[AnswerFlag.len .. ^1]
    else:
      raise newException(TestsFragmentError, "unknown argument: " & arg)
  if sawRunTest or answer.len > 0:
    if sawList or check.len > 0:
      raise newException(TestsFragmentError, RunTestFlag & " takes only " &
        BinaryFlag & "<binary> and " & AnswerFlag & "<file>")
    var missing: seq[string] = @[]
    for (flag, value) in [(RunTestFlag, runTest), (BinaryFlag, request.binary),
        (AnswerFlag, answer)]:
      if value.len == 0:
        missing.add(flag & "<value>")
    if missing.len > 0:
      raise newException(TestsFragmentError, "missing " & missing.join(", "))
    return ProducerCommand(kind: pckRun, runBinary: request.binary,
      answer: answer, selector: runTest)
  if check.len > 0:
    if sawList or request.binary.len > 0:
      raise newException(TestsFragmentError,
        CheckFlag & " takes no other argument")
    return ProducerCommand(kind: pckCheck, fragment: check)
  var missing: seq[string] = @[]
  for (flag, value) in [(BinaryFlag, request.binary),
      (OutFlag, request.fragment), (IdPrefixFlag, request.idPrefix),
      (CollectorFlag, request.collectorId)]:
    if value.len == 0:
      missing.add(flag & "<value>")
  if missing.len > 0:
    raise newException(TestsFragmentError, "missing " & missing.join(", "))
  let compile = request.compile
  if compile.argv.len == 0 and (compile.cwd.len > 0 or compile.env.len > 0 or
      compile.envPassthrough.len > 0 or compile.inputs.len > 0 or
      compile.uncacheable or compile.actionCachePolicy.len > 0):
    raise newException(TestsFragmentError, "the --compile-* arguments " &
      "describe a compile, and need its command line (" & CompileArgFlag &
      "<arg>, repeated)")
  if compile.argv.len > 0 and compile.cwd.len == 0:
    raise newException(TestsFragmentError, "missing " & CompileCwdFlag &
      "<dir>: a test's compile runs where the listed binary's did")
  if request.statsName.len == 0:
    request.statsName = request.binary
  if request.cwd.len == 0:
    request.cwd = getCurrentDir()
  ProducerCommand(kind: pckList, request: request)

const ProducerUsage* = TestsFragmentProducerName & " --binary=<test binary> " &
  "--out=<fragment> --id-prefix=<id> --collector=<id> " &
  "[--stats-name=<name>] [--cwd=<dir>]\n" &
  "  [--compile-arg=<arg>... --compile-cwd=<dir> [--compile-env=<NAME=value>]... " &
  "[--compile-env-passthrough=<NAME>]... [--compile-input=<path>]... " &
  "[--compile-uncacheable] [--compile-cache-policy=<policy>]]\n" &
  TestsFragmentProducerName & " --check=<fragment>\n" &
  TestsFragmentProducerName & " --run-test=<test> --binary=<test binary> " &
  "--answer=<file>"

proc ownPath(): string =
  ## This program's path, as a created run launches it: the path it was
  ## started by when that is absolute (a wrapper that execs the real image
  ## passes its own), else the image's.
  try:
    let invoked = paramStr(0)
    if invoked.isAbsolute and fileExists(invoked):
      return invoked
    getAppFilename()
  except OSError:
    ""

proc runProducer*(args: openArray[string]; runner = ""): int =
  ## The program's behaviour, as a library call: 0 on success, 64 on a
  ## malformed command line, 1 when the listing or the fragment is refused
  ## or, in the run mode, when the test did not pass. Diagnostics go to
  ## standard error and the result line to standard output (in the run
  ## mode, to standard error, after the test's own output). ``runner`` is
  ## the program a created run launches; "" means this process's own image.
  ## ``--help`` (or ``-h``) prints the usage and returns 0.
  if args.len == 1 and args[0] in ["--help", "-h"]:
    stdout.writeLine("usage: " & ProducerUsage)
    return 0
  var command: ProducerCommand
  try:
    command = parseProducerArgs(args)
  except TestsFragmentError as err:
    stderr.writeLine(TestsFragmentProducerName & ": " & err.msg)
    stderr.writeLine("usage: " & ProducerUsage)
    return 64
  try:
    case command.kind
    of pckList:
      command.request.runner = if runner.len > 0: runner else: ownPath()
      var wholeBinary = false
      let count = writePerTestFragment(command.request, wholeBinary)
      if wholeBinary:
        stdout.writeLine(TestsFragmentProducerName & ": " &
          command.request.binary & "'s Executable Protocol Note does not " &
          "list " & testProtocol & "; it runs as a whole -> " &
          command.request.fragment)
      else:
        stdout.writeLine(TestsFragmentProducerName & ": " & $count &
          " tests of " & command.request.binary & " -> " &
          command.request.fragment)
    of pckCheck:
      let count = countFragmentRuns(command.fragment)
      stdout.writeLine(TestsFragmentProducerName & ": " & $count &
        " tests collected from " & command.fragment)
    of pckRun:
      let verdict = runSelectedTest(command.runBinary, command.answer,
        command.selector)
      let word =
        case verdict.kind
        of tvPassed: "passed"
        of tvSkipped: "skipped"
        of tvFailedAsExpected: "failed as expected (xfail)"
        of tvFailed: "failed"
        of tvNoAnswer, tvDisagrees: "failed"
        of tvErrored: "errored"
        of tvCrashed: "crashed"
      stderr.writeLine(TestsFragmentProducerName & ": " & command.selector &
        ": " & word & (if verdict.message.len > 0: ": " & verdict.message
                       else: ""))
      return (if runPasses(verdict): 0 else: 1)
  except TestsFragmentError, IOError, OSError:
    stderr.writeLine(TestsFragmentProducerName & ": " &
      getCurrentExceptionMsg())
    return 1
  0
