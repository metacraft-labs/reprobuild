## How a classic binary that links ``ct_test_unittest_parallel`` lists and
## selects its tests, and how it refuses a command line whose first argument
## belongs to an entry selector (``--entrypoint[=<name>]``, also
## ``--entrypoint <name>``) or to a protocol (``--exec-protocol=<id>``), as
## the module header documents them under "The program's arguments belong
## to another":
##
## * ``--list`` prints every test's name on standard output, one
##   ``<suite>::<test>`` per line (``::<test>`` for a test outside every
##   suite), and nothing else; the suite bodies' own output is kept off it.
##   A test in a nested suite is named after every enclosing suite,
##   outermost first (``outer::inner::deep``), in ``--list``, in
##   ``--list-json`` (whose ``suite`` is ``outer::inner``) and in the
##   ``--run`` match alike; the innermost suite alone (``inner::deep``)
##   names no test
## * ``--run <name>`` and ``--run=<name>`` run exactly the test whose full
##   name is ``<name>``, writing ``$NIMTEST_RESULT_FILE``; any other spelling
##   (a suite prefix, a bare test name, a pattern) runs nothing, exits 1 and
##   records ``test not found``
## * no argument runs every test, and the exit code is ``std/unittest``'s
## * ``--list-json`` carries a test name with a line break whole, where the
##   plain list cannot
## * with ``--entrypoint=<name>``, a bare ``--entrypoint``,
##   ``--entrypoint <name>`` or ``--exec-protocol=<id>`` first, the shim
##   reads none of its flags. These fixtures do not link nim-entrypoints, so
##   such a command line is not addressed to them: the program runs no
##   test, lists nothing, writes no result file, says on standard error
##   that it is not a test-only build, naming the define
##   ``-d:entrypoint=tests`` and the adapter import
##   ``--import:unittest_entry``, and exits 64 (``NotAddressedExit``),
##   which a caller reads as no answer, never as a pass. A program that does
##   link nim-entrypoints is covered by ``t_shim_answers_test_protocol``,
##   where nim-entrypoints' own listing answers the selector.
##
## One answer below is pinned as it is today, not as a promise, and names
## its open question where it is asserted: the plain ``--list`` prints a
## name with a line break across two lines and exits 0; only ``--list-json``
## carries such a name whole.
##
## Every case drives a graph-built fixture over its command line and reads its
## standard output, standard error, exit code and result file separately: a
## list that lands on standard error is not a list a tool can read, and an
## exit code without a result file is no answer.

from repro_core/process_streams import drainStream
import std/[json, os, osproc, strtabs, strutils, tempfiles]
import std/unittest
from exec_protocols/ids import testProtocol
from repro_test_support import ctShimFixturePath, requireBinary

proc entryCasesFixture(): string =
  requireBinary(ctShimFixturePath("fixture_protocol_entry_cases"),
    "reprobuild.test_fixtures.ct_shim_fixture_protocol_entry_cases")

proc unlistableNameFixture(): string =
  requireBinary(ctShimFixturePath("fixture_protocol_unlistable_name"),
    "reprobuild.test_fixtures.ct_shim_fixture_protocol_unlistable_name")

proc paritySuiteFixture(): string =
  requireBinary(ctShimFixturePath("fixture_m4_parity_suite"),
    "reprobuild.test_fixtures.ct_shim_fixture_m4_parity_suite")

type Captured = tuple[stdoutText, stderrText: string; exitCode: int;
                      resultWritten: bool; resultText: string]

proc runFixture(binary: string; args: openArray[string]): Captured =
  ## Runs ``binary`` with ``$NIMTEST_RESULT_FILE`` pointing at a fresh path, so
  ## every case can tell whether the shim wrote a result.
  let dir = createTempDir("t_tests_entry_", "")
  defer: removeDir(dir)
  let resultFile = dir / "result.json"
  let env = newStringTable(modeCaseSensitive)
  for key, value in envPairs():
    env[key] = value
  env["NIMTEST_RESULT_FILE"] = resultFile
  let process = startProcess(binary, args = args, env = env, options = {})
  defer: process.close()
  let input = process.inputStream
  if input != nil:
    input.close()
  result.stdoutText = drainStream(process.outputStream)
  result.stderrText = drainStream(process.errorStream)
  result.exitCode = process.waitForExit()
  result.resultWritten = fileExists(resultFile)
  if result.resultWritten:
    result.resultText = readFile(resultFile)
  checkpoint "argv: " & $(@args)
  checkpoint "exit: " & $result.exitCode
  checkpoint "stdout: " & result.stdoutText
  checkpoint "stderr: " & result.stderrText
  checkpoint "result file: " & (if result.resultWritten: result.resultText
                                else: "(none)")

proc outputLines(text: string): seq[string] =
  for line in text.splitLines():
    if line.len > 0:
      result.add(line)

const
  EntryCasesNames = @[
    "::outside_any_suite",
    "entry::passes",
    "entry::skips_with_reason",
    "entry::bare_skip",
    "failures::fails_a_check",
    "failures::raises",
    "outer::inner::deep"]
  SuiteBodyOutput = "entry-suite-body-output"
  NotAddressedExit = 64
    ## The exit code of a classic program without nim-entrypoints whose first
    ## argument is an entry selector or a protocol's: a usage error
    ## (``EX_USAGE``), never a pass.
  NotTestOnlyMessage = "not a test-only build"
  TestOnlyDefine = "-d:entrypoint=tests"
  AdapterImport = "--import:unittest_entry"
    ## What the refusal names: the two things a test-only build needs.

proc ranAnyTest(captured: Captured): bool =
  ## A console report of any case, or the line ``entry::passes`` prints from
  ## its body (a run can report nothing on the console and still run it).
  let both = captured.stdoutText & captured.stderrText
  "[OK]" in both or "[FAILED]" in both or "[SKIPPED]" in both or
    "body-ran:" in both

proc listsAnyName(captured: Captured; names: openArray[string]): bool =
  ## Whether any line of standard output is one of ``names``, or the bare
  ## test part of one: the shim's list in either spelling.
  for line in outputLines(captured.stdoutText):
    for name in names:
      if line == name or line == name.split("::")[^1]:
        return true

proc refusedProblems(captured: Captured;
                     names: seq[string] = EntryCasesNames): seq[string] =
  ## Everything that keeps the run from being the refusal of a command line
  ## not addressed to the program: another exit code, a message that does
  ## not name both things a test-only build needs, anything listed, a run
  ## or a result. Empty when it was refused.
  if captured.exitCode != NotAddressedExit:
    result.add("exit " & $captured.exitCode & ", not " & $NotAddressedExit)
  for word in [NotTestOnlyMessage, TestOnlyDefine, AdapterImport]:
    if word notin captured.stderrText:
      result.add("standard error does not say " & word.escape)
  if captured.listsAnyName(names):
    result.add("standard output lists a test name")
  if ranAnyTest(captured):
    result.add("a test ran")
  if captured.resultWritten:
    result.add("a result file was written")

const NoProblems: seq[string] = @[]

suite "t_tests_entry_lists_and_selects_exactly":
  test "list_prints_every_name_one_per_line_on_stdout":
    let captured = runFixture(entryCasesFixture(), ["--list"])
    check captured.exitCode == 0
    check outputLines(captured.stdoutText) == EntryCasesNames
    # The suite body ran while the tests were registered; what it printed is
    # not a test name and must not be read as one.
    check SuiteBodyOutput notin captured.stdoutText
    check not ranAnyTest(captured)
    check not captured.resultWritten

  test "the_two_argument_selector_is_refused_and_nothing_is_listed":
    for args in [@["--entrypoint", "tests", "--list"],
                 @["--entrypoint=tests", "--list"]]:
      let captured = runFixture(entryCasesFixture(), args)
      check refusedProblems(captured) == NoProblems

  test "list_test_cases_under_the_selector_is_refused":
    let captured = runFixture(entryCasesFixture(),
      ["--entrypoint=tests", "--list-test-cases"])
    check refusedProblems(captured) == NoProblems

  test "the_entry_list_selector_is_refused_and_prints_no_entry_list":
    let captured = runFixture(entryCasesFixture(), ["--entrypoint=list"])
    check refusedProblems(captured) == NoProblems
    # No ``entrypoints/1`` document, from the shim or anyone else.
    check "entrypoints/1" notin captured.stdoutText
    check "\"entries\"" notin captured.stdoutText

  test "an_unknown_entry_is_refused_as_not_addressed_to_the_program":
    let captured = runFixture(entryCasesFixture(), ["--entrypoint=nope"])
    check refusedProblems(captured) == NoProblems
    check "unknown entry" notin captured.stderrText

  test "a_bare_entrypoint_is_refused_as_not_addressed_to_the_program":
    let captured = runFixture(entryCasesFixture(), ["--entrypoint"])
    check refusedProblems(captured) == NoProblems
    check "needs an entry name" notin captured.stderrText

  test "the_test_protocol_is_refused_and_no_answer_is_written":
    # The protocol a tool asks for, and an id this program does not know
    # either: run no test, write no answer, exit 64.
    let dir = createTempDir("t_tests_entry_protocol_", "")
    defer: removeDir(dir)
    for args in [@["--exec-protocol=" & testProtocol, "--out=" &
                   (dir / "list.json"), "--list"],
                 @["--exec-protocol=" & testProtocol, "--out=" &
                   (dir / "run.json"), "--run-exact=entry::passes"],
                 @["--exec-protocol=" & testProtocol, "--out=" &
                   (dir / "all.json")],
                 @["--exec-protocol=nope/1"]]:
      let captured = runFixture(entryCasesFixture(), args)
      check refusedProblems(captured) == NoProblems
    for name in ["list.json", "run.json", "all.json"]:
      check not fileExists(dir / name)

  test "no_argument_runs_every_test_and_fails_when_one_failed":
    let captured = runFixture(entryCasesFixture(), [])
    let both = captured.stdoutText & captured.stderrText
    check captured.exitCode == 1
    check "[OK] outside_any_suite" in both
    check "[OK] passes" in both
    check "[SKIPPED] skips_with_reason" in both
    check "[SKIPPED] bare_skip" in both
    check "[FAILED] fails_a_check" in both
    check "[FAILED] raises" in both
    check "[OK] deep" in both
    check not captured.resultWritten
    # The selector in front runs none of them.
    let selected = runFixture(entryCasesFixture(), ["--entrypoint=tests"])
    check refusedProblems(selected) == NoProblems

  test "a_passing_binary_exits_zero_and_no_selector_runs_it":
    let captured = runFixture(paritySuiteFixture(), [])
    let both = captured.stdoutText & captured.stderrText
    check captured.exitCode == 0
    for name in ["pass_a", "pass_b", "pass_d", "pass_e"]:
      check ("[OK] " & name) in both
    check "[SKIPPED] skip_c" in both
    const ParityNames = ["alpha::pass_a", "alpha::pass_b", "alpha::skip_c",
      "beta::pass_d", "beta::pass_e"]
    for selector in ["--entrypoint=tests", "--entrypoint=main",
        "--exec-protocol=" & testProtocol]:
      let selected = runFixture(paritySuiteFixture(), [selector])
      check refusedProblems(selected, @ParityNames) == NoProblems

  test "run_runs_exactly_the_named_test":
    for args in [@["--run", "entry::passes"], @["--run=entry::passes"]]:
      let captured = runFixture(entryCasesFixture(), args)
      let both = captured.stdoutText & captured.stderrText
      check captured.exitCode == 0
      check "body-ran: entry::passes" in both
      for other in ["outside_any_suite", "skips_with_reason", "bare_skip",
          "fails_a_check", "raises", "deep"]:
        check other notin both
      check captured.resultWritten
      if captured.resultWritten:
        check parseJson(captured.resultText){"status"}.getStr() == "PASS"
    # A test outside every suite is named as ``--list`` names it.
    let loose = runFixture(entryCasesFixture(),
      ["--run", "::outside_any_suite"])
    check loose.exitCode == 0
    check loose.resultWritten
    if loose.resultWritten:
      check parseJson(loose.resultText){"status"}.getStr() == "PASS"
    # Under the selector, nim-entrypoints' ``--run-exact`` is refused with it.
    let selected = runFixture(entryCasesFixture(), ["--entrypoint=tests",
      "--run-exact=entry::passes", "--run-exact=outside_any_suite"])
    check refusedProblems(selected) == NoProblems

  test "a_nested_suite_s_test_is_named_after_every_enclosing_suite":
    # The plain list and the catalog name it after both suites.
    let listed = runFixture(entryCasesFixture(), ["--list"])
    check listed.exitCode == 0
    check "outer::inner::deep" in outputLines(listed.stdoutText)
    check "inner::deep" notin outputLines(listed.stdoutText)
    let catalog = runFixture(entryCasesFixture(), ["--list-json"])
    check catalog.exitCode == 0
    var found = false
    try:
      for node in parseJson(catalog.stdoutText){"tests"}:
        if node{"name"}.getStr() == "outer::inner::deep":
          found = true
          check node{"suite"}.getStr() == "outer::inner"
        check node{"name"}.getStr() != "inner::deep"
    except JsonParsingError:
      fail()
    check found
    # ``--run`` matches that name, and runs that test alone.
    for args in [@["--run", "outer::inner::deep"],
                 @["--run=outer::inner::deep"]]:
      let captured = runFixture(entryCasesFixture(), args)
      let both = captured.stdoutText & captured.stderrText
      check captured.exitCode == 0
      check "body-ran: outer::inner::deep" in both
      check "body-ran: entry::passes" notin both
      check captured.resultWritten
      if captured.resultWritten:
        check parseJson(captured.resultText){"status"}.getStr() == "PASS"
    # The innermost suite alone names no test.
    let inner = runFixture(entryCasesFixture(), ["--run", "inner::deep"])
    check inner.exitCode == 1
    check "test not found: inner::deep" in inner.stderrText
    check not ranAnyTest(inner)

  test "run_compares_the_full_name_as_written_not_as_a_pattern":
    # A suite prefix, a bare test name and a pattern are not names ``--list``
    # prints: nothing runs, and the result says why.
    for name in ["entry::", "passes", "entry::pass*", "outside_any_suite"]:
      let captured = runFixture(entryCasesFixture(), ["--run", name])
      check captured.exitCode == 1
      check ("test not found: " & name) in captured.stderrText
      check not ranAnyTest(captured)
      check captured.resultWritten
      if captured.resultWritten:
        let doc = parseJson(captured.resultText)
        check doc{"status"}.getStr() == "FAIL"
        check doc{"exception"}.getStr() == "test not found"

  test "run_after_the_selector_is_refused_and_nothing_runs":
    for args in [@["--entrypoint=tests", "--run=entry::passes"],
                 @["--entrypoint=tests", "--run", "entry::passes"]]:
      let captured = runFixture(entryCasesFixture(), args)
      check refusedProblems(captured) == NoProblems
      check "--run-exact=<name>" notin captured.stderrText

  test "run_exact_with_run_after_the_selector_is_refused":
    let captured = runFixture(entryCasesFixture(), ["--entrypoint=tests",
      "--run-exact=entry::passes", "--run=entry::passes"])
    check refusedProblems(captured) == NoProblems
    check "cannot be combined" notin captured.stderrText

  test "a_name_with_a_line_break_is_whole_in_the_catalog_only":
    # The JSON catalog carries the name whole.
    let catalog = runFixture(unlistableNameFixture(), ["--list-json"])
    check catalog.exitCode == 0
    var names: seq[string]
    try:
      let tests = parseJson(catalog.stdoutText){"tests"}
      check tests != nil and tests.kind == JArray
      if tests != nil and tests.kind == JArray:
        for node in tests:
          names.add(node{"name"}.getStr())
    except JsonParsingError:
      fail()
    check names == @["names::ordinary", "names::line\nbreak"]
    # The plain list, as it is today: the name spans two lines, so a reader
    # of this list sees three names, one of them not a test, and exit 0. Not
    # a promise: whether ``--list`` should refuse such a name, or only
    # ``--list-json`` be documented to carry it, is an open question.
    let plain = runFixture(unlistableNameFixture(), ["--list"])
    check plain.exitCode == 0
    check outputLines(plain.stdoutText) ==
      @["names::ordinary", "names::line", "break"]
    # Under the selector nothing lists it: the command line is refused.
    let selected = runFixture(unlistableNameFixture(),
      ["--entrypoint=tests", "--list"])
    check refusedProblems(selected,
      @["names::ordinary", "names::line", "break"]) == NoProblems
