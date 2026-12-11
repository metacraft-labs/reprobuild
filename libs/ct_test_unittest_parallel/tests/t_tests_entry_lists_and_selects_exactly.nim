## How a classic binary that links ``ct_test_unittest_parallel`` lists and
## selects its tests, and how it stands down when the first argument belongs to
## an entry selector (``--entrypoint[=<name>]``, also ``--entrypoint <name>``),
## as the module header documents them under "The program's arguments belong
## to another":
##
## * ``--list`` prints every test's name on standard output, one
##   ``<suite>::<test>`` per line (``::<test>`` for a test outside every
##   suite), and nothing else; the suite bodies' own output is kept off it
## * ``--run <name>`` and ``--run=<name>`` run exactly the test whose full
##   name is ``<name>``, writing ``$NIMTEST_RESULT_FILE``; any other spelling
##   (a suite prefix, a bare test name, a pattern) runs nothing, exits 1 and
##   records ``test not found``
## * no argument runs every test, and the exit code is ``std/unittest``'s
## * ``--list-json`` carries a test name with a line break whole, where the
##   plain list cannot
## * with ``--entrypoint=<name>``, a bare ``--entrypoint`` or
##   ``--entrypoint <name>`` first, the shim reads none of its flags: it
##   lists nothing of its own, prints no entry list, refuses nothing (no 64,
##   no 70), runs no test and writes no result file. What happens then is
##   ``std/unittest``'s: in a classic build without nim-entrypoints such an
##   invocation is not addressed to it, and it runs no test. These fixtures
##   do not link nim-entrypoints; a program that does is covered by
##   ``t_shim_answers_test_protocol``, where nim-entrypoints' own listing
##   answers the selector.
##
## Two answers below are pinned as they are today, not as promises; each
## names its open question where it is asserted:
##
## * under the selector, ``std/unittest`` exits 0 having run no test
##   (``NotAddressedExitToday``). The module header says what the shim does
##   with such a command line, not what exit code the program then has.
## * the plain ``--list`` prints a name with a line break across two lines
##   and exits 0; only ``--list-json`` carries such a name whole.
##
## Every case drives a graph-built fixture over its command line and reads its
## standard output, standard error, exit code and result file separately: a
## list that lands on standard error is not a list a tool can read, and an
## exit code without a result file is no answer.

from repro_core/process_streams import drainStream
import std/[json, os, osproc, strtabs, strutils, tempfiles]
import std/unittest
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
    "failures::raises"]
  SuiteBodyOutput = "entry-suite-body-output"
  NotAddressedExitToday = 0
    ## The exit code of a classic program without nim-entrypoints whose first
    ## argument is the selector. The shim has stood down by then, so the code
    ## is ``std/unittest``'s (the codetracer Nim fork,
    ## https://github.com/metacraft-labs/nim, branch ``codetracer``,
    ## ``lib/pure/unittest.nim``, "A command line for a protocol or an entry
    ## selector"): it runs no test, writes no answer file and leaves the exit
    ## code alone. That documentation says a caller reads such a run as no
    ## answer, never as a pass, and names no exit code; whether a person who
    ## mistypes the selector should get a non-zero one is an open question.
    ## Pinned here so a change is seen, not because 0 is promised. Any shim
    ## refusal (64, 70) differs from it.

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

proc stoodDownProblems(captured: Captured;
                       names: seq[string] = EntryCasesNames): seq[string] =
  ## Everything that shows the shim read one of its flags: anything of its own
  ## on a stream, a refusal, a run or a result. Empty when it stood down.
  if captured.exitCode != NotAddressedExitToday:
    result.add("exit " & $captured.exitCode & ", not the " &
      $NotAddressedExitToday & " of a run nothing answered")
  if captured.listsAnyName(names):
    result.add("standard output lists a test name")
  if "ct_test_unittest_parallel" in captured.stderrText:
    result.add("standard error carries a shim message")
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

  test "the_two_argument_selector_is_another_s_and_the_shim_lists_nothing":
    for args in [@["--entrypoint", "tests", "--list"],
                 @["--entrypoint=tests", "--list"]]:
      let captured = runFixture(entryCasesFixture(), args)
      check stoodDownProblems(captured) == NoProblems

  test "list_test_cases_under_the_selector_prints_nothing_of_the_shim_s":
    let captured = runFixture(entryCasesFixture(),
      ["--entrypoint=tests", "--list-test-cases"])
    check stoodDownProblems(captured) == NoProblems

  test "the_shim_prints_no_entry_list":
    let captured = runFixture(entryCasesFixture(), ["--entrypoint=list"])
    check stoodDownProblems(captured) == NoProblems
    # No ``entrypoints/1`` document, from the shim or anyone else.
    check "entrypoints/1" notin captured.stdoutText
    check "\"entries\"" notin captured.stdoutText

  test "an_unknown_entry_is_not_the_shim_s_to_refuse":
    let captured = runFixture(entryCasesFixture(), ["--entrypoint=nope"])
    check stoodDownProblems(captured) == NoProblems
    check "unknown entry" notin captured.stderrText

  test "a_bare_entrypoint_is_not_the_shim_s_to_refuse":
    let captured = runFixture(entryCasesFixture(), ["--entrypoint"])
    check stoodDownProblems(captured) == NoProblems
    check "needs an entry name" notin captured.stderrText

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
    check not captured.resultWritten
    # The selector in front runs none of them.
    let selected = runFixture(entryCasesFixture(), ["--entrypoint=tests"])
    check stoodDownProblems(selected) == NoProblems

  test "a_passing_binary_exits_zero_and_neither_selector_runs_it":
    let captured = runFixture(paritySuiteFixture(), [])
    let both = captured.stdoutText & captured.stderrText
    check captured.exitCode == 0
    for name in ["pass_a", "pass_b", "pass_d", "pass_e"]:
      check ("[OK] " & name) in both
    check "[SKIPPED] skip_c" in both
    const ParityNames = ["alpha::pass_a", "alpha::pass_b", "alpha::skip_c",
      "beta::pass_d", "beta::pass_e"]
    for selector in ["--entrypoint=tests", "--entrypoint=main"]:
      let selected = runFixture(paritySuiteFixture(), [selector])
      check stoodDownProblems(selected, @ParityNames) == NoProblems

  test "run_runs_exactly_the_named_test":
    for args in [@["--run", "entry::passes"], @["--run=entry::passes"]]:
      let captured = runFixture(entryCasesFixture(), args)
      let both = captured.stdoutText & captured.stderrText
      check captured.exitCode == 0
      check "body-ran: entry::passes" in both
      for other in ["outside_any_suite", "skips_with_reason", "bare_skip",
          "fails_a_check", "raises"]:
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
    # Under the selector, nim-entrypoints' ``--run-exact`` is not the shim's.
    let selected = runFixture(entryCasesFixture(), ["--entrypoint=tests",
      "--run-exact=entry::passes", "--run-exact=outside_any_suite"])
    check stoodDownProblems(selected) == NoProblems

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

  test "run_after_the_selector_is_not_the_shim_s_and_nothing_runs":
    for args in [@["--entrypoint=tests", "--run=entry::passes"],
                 @["--entrypoint=tests", "--run", "entry::passes"]]:
      let captured = runFixture(entryCasesFixture(), args)
      check stoodDownProblems(captured) == NoProblems
      check "--run-exact=<name>" notin captured.stderrText

  test "run_exact_with_run_after_the_selector_is_not_the_shim_s":
    let captured = runFixture(entryCasesFixture(), ["--entrypoint=tests",
      "--run-exact=entry::passes", "--run=entry::passes"])
    check stoodDownProblems(captured) == NoProblems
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
    # Under the selector the shim neither lists it nor refuses it.
    let selected = runFixture(unlistableNameFixture(),
      ["--entrypoint=tests", "--list"])
    check stoodDownProblems(selected,
      @["names::ordinary", "names::line", "break"]) == NoProblems
