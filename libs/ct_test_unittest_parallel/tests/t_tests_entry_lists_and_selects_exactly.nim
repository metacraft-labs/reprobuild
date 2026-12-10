## The tests entry (``<binary> --entrypoint=tests ...``) and the entry list
## (``--entrypoint=list``) of a binary that links ``ct_test_unittest_parallel``,
## as the module header documents them under "The tests entry":
##
## * ``--list`` prints every test's name on standard output, one per line,
##   ``<suite>::<test>`` or the bare name of a test outside a suite, and
##   nothing else; a name with a line break refuses the whole list with 70
## * ``--list-test-cases`` prints nothing
## * ``--run-exact=<name>`` runs exactly the tests it names, compared as
##   written; a name ``--list`` does not print exits with 64
## * ``--run`` is refused with 64 and nothing runs, as is ``--run-exact``
##   together with ``--run``
## * no selection runs every test, and the exit code is ``std/unittest``'s
## * ``--entrypoint=list`` prints the ``entrypoints/1`` entry list; any other
##   entry exits with 64
##
## Every case drives a graph-built fixture over its command line and reads its
## standard output, standard error and exit code separately: a list that lands
## on standard error is not a list a tool can read.

from repro_core/process_streams import drainStream
import std/[json, osproc, strutils]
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

type Captured = tuple[stdoutText, stderrText: string; exitCode: int]

proc runFixture(binary: string; args: openArray[string]): Captured =
  let process = startProcess(binary, args = args, options = {})
  defer: process.close()
  let input = process.inputStream
  if input != nil:
    input.close()
  result.stdoutText = drainStream(process.outputStream)
  result.stderrText = drainStream(process.errorStream)
  result.exitCode = process.waitForExit()
  checkpoint "argv: " & $(@args)
  checkpoint "exit: " & $result.exitCode
  checkpoint "stdout: " & result.stdoutText
  checkpoint "stderr: " & result.stderrText

proc outputLines(text: string): seq[string] =
  for line in text.splitLines():
    if line.len > 0:
      result.add(line)

const
  EntryCasesNames = @[
    "outside_any_suite",
    "entry::passes",
    "entry::skips_with_reason",
    "entry::bare_skip",
    "failures::fails_a_check",
    "failures::raises"]
  SuiteBodyOutput = "entry-suite-body-output"

proc ranAnyTest(captured: Captured): bool =
  ## A console report of any case, or the line ``entry::passes`` prints from
  ## its body (a run can report nothing on the console and still run it).
  let both = captured.stdoutText & captured.stderrText
  "[OK]" in both or "[FAILED]" in both or "[SKIPPED]" in both or
    "body-ran:" in both

suite "t_tests_entry_lists_and_selects_exactly":
  test "entry_list_prints_every_name_one_per_line_on_stdout":
    let captured = runFixture(entryCasesFixture(),
      ["--entrypoint=tests", "--list"])
    check captured.exitCode == 0
    check outputLines(captured.stdoutText) == EntryCasesNames
    # The suite body ran while the tests were registered; what it printed is
    # not a test name and must not be read as one.
    check SuiteBodyOutput notin captured.stdoutText
    check not ranAnyTest(captured)

  test "entry_list_accepts_the_two_argument_selector":
    let captured = runFixture(entryCasesFixture(),
      ["--entrypoint", "tests", "--list"])
    check captured.exitCode == 0
    check outputLines(captured.stdoutText) == EntryCasesNames

  test "entry_list_test_cases_prints_nothing":
    let captured = runFixture(entryCasesFixture(),
      ["--entrypoint=tests", "--list-test-cases"])
    check captured.exitCode == 0
    check outputLines(captured.stdoutText).len == 0
    check not ranAnyTest(captured)

  test "entry_list_document_names_both_entries_and_every_test":
    let captured = runFixture(entryCasesFixture(), ["--entrypoint=list"])
    check captured.exitCode == 0
    var doc: JsonNode = nil
    try:
      doc = parseJson(captured.stdoutText)
    except JsonParsingError:
      fail()
    if doc != nil:
      check doc{"schema"}.getStr() == "entrypoints/1"
      check doc{"program"}.getStr() == "fixture_protocol_entry_cases"
      check doc{"default"}.getStr() == "main"
      let entries = doc{"entries"}
      check entries != nil and entries.kind == JArray and entries.len == 2
      if entries != nil and entries.kind == JArray and entries.len == 2:
        check entries[0]{"name"}.getStr() == "main"
        check entries[1]{"name"}.getStr() == "tests"
        var listed: seq[string]
        for name in entries[1]{"entries"}:
          listed.add(name.getStr())
        check listed == EntryCasesNames
    check not ranAnyTest(captured)

  test "unknown_entry_exits_64_naming_the_entries":
    let captured = runFixture(entryCasesFixture(), ["--entrypoint=nope"])
    check captured.exitCode == 64
    check "unknown entry 'nope'" in captured.stderrText
    check "main, tests" in captured.stderrText
    check not ranAnyTest(captured)

  test "entrypoint_without_a_name_exits_64":
    let captured = runFixture(entryCasesFixture(), ["--entrypoint"])
    check captured.exitCode == 64
    check "needs an entry name" in captured.stderrText
    check not ranAnyTest(captured)

  test "entry_run_runs_every_test_and_fails_when_one_failed":
    let captured = runFixture(entryCasesFixture(), ["--entrypoint=tests"])
    let both = captured.stdoutText & captured.stderrText
    check captured.exitCode == 1
    check "[OK] outside_any_suite" in both
    check "[OK] passes" in both
    check "[SKIPPED] skips_with_reason" in both
    check "[SKIPPED] bare_skip" in both
    check "[FAILED] fails_a_check" in both
    check "[FAILED] raises" in both

  test "entry_run_of_a_passing_binary_exits_zero_and_main_runs_the_same":
    for selector in ["--entrypoint=tests", "--entrypoint=main"]:
      let captured = runFixture(paritySuiteFixture(), [selector])
      let both = captured.stdoutText & captured.stderrText
      check captured.exitCode == 0
      for name in ["pass_a", "pass_b", "pass_d", "pass_e"]:
        check ("[OK] " & name) in both
      check "[SKIPPED] skip_c" in both

  test "run_exact_runs_exactly_the_named_tests":
    let captured = runFixture(entryCasesFixture(), ["--entrypoint=tests",
      "--run-exact=entry::passes", "--run-exact=outside_any_suite"])
    let both = captured.stdoutText & captured.stderrText
    check captured.exitCode == 0
    check "[OK] passes" in both
    check "body-ran: entry::passes" in both
    check "[OK] outside_any_suite" in both
    for other in ["skips_with_reason", "bare_skip", "fails_a_check",
        "raises"]:
      check other notin both

  test "run_exact_compares_the_name_as_written_not_as_a_pattern":
    # A suite prefix and a bare test name both select under ``--run``; under
    # ``--run-exact`` neither is a name ``--list`` prints.
    for name in ["entry::", "passes", "entry::pass*"]:
      let captured = runFixture(entryCasesFixture(),
        ["--entrypoint=tests", "--run-exact=" & name])
      check captured.exitCode == 64
      check "no test is named exactly" in captured.stderrText
      check not ranAnyTest(captured)

  test "run_under_the_entry_is_refused_and_nothing_runs":
    for args in [@["--entrypoint=tests", "--run=entry::passes"],
                 @["--entrypoint=tests", "--run", "entry::passes"]]:
      let captured = runFixture(entryCasesFixture(), args)
      check captured.exitCode == 64
      check "--run-exact=<name>" in captured.stderrText
      check not ranAnyTest(captured)

  test "run_exact_together_with_run_is_a_usage_error":
    let captured = runFixture(entryCasesFixture(), ["--entrypoint=tests",
      "--run-exact=entry::passes", "--run=entry::passes"])
    check captured.exitCode == 64
    check "cannot be combined" in captured.stderrText
    check not ranAnyTest(captured)

  test "a_name_with_a_line_break_refuses_the_whole_list_with_70":
    let captured = runFixture(unlistableNameFixture(),
      ["--entrypoint=tests", "--list"])
    check captured.exitCode == 70
    # Not even the listable name: a partial list would be read as the whole.
    check outputLines(captured.stdoutText).len == 0
    check "cannot be listed" in captured.stderrText
