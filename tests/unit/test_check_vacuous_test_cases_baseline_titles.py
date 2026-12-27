"""The assertionless-case baseline matches a title that ends in a blank.

scripts/check_vacuous_test_cases.py pins every test case that has no
assertion of its own to a row in scripts/assertionless-test-cases-baseline.tsv,
keyed by the case's source and title. A computed title such as
`test "a produced file looked for with " & name:` is scanned as its first
string, blank included. The baseline must treat that title the way the scan
does, on both sides:

* a row written for the case is found again when the baseline is read, so
  the case is not reported as new and the row as stale;
* `--write-baseline` keeps the verdict and justification written in an
  existing row for it, instead of replacing them with an unreviewed one.

The cases call the script's own scanner, reader, writer and ratchet. The
ratchet's whole-tree run cannot be used here: its anti-vacuity floors refuse a
corpus as small as a fixture. So the ratchet is called directly with the
counts of a full corpus, and the module's baseline path is pointed at a
scratch file for the duration of a case. That is the only stand-in, and it
replaces a path, not behaviour: the file is read and written by the real
code. Nothing else is mocked.
"""

from pathlib import Path
import contextlib
import importlib.util
import io
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts" / "check_vacuous_test_cases.py"

_spec = importlib.util.spec_from_file_location("check_vacuous_test_cases", SCRIPT)
vacuous = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(vacuous)

SOURCE = "tests/integration/t_fixture_blank_title.nim"
# A case whose title is computed and ends in a blank, and which checks only
# through a helper: the scanner counts no assertion in it.
FIXTURE = '''import std/unittest

proc expectFound(name: string) =
  discard name

suite "fixture":
  for name in ["a", "b"]:
    test "a produced file looked for with " & name:
      expectFound(name)
'''
JUSTIFICATION = "expectFound asserts; it is the fixture's helper"


def scanned_title() -> str:
    """The title the scanner takes from the fixture's one case."""
    cases = list(vacuous.scan_source(FIXTURE))
    assert len(cases) == 1, cases
    _line, title, assertions, trivial, gated = cases[0]
    assert assertions == 0 and trivial == 0 and not gated, cases[0]
    return title


class BlankEndedTitle(unittest.TestCase):

    def setUp(self) -> None:
        self.scratch = tempfile.TemporaryDirectory()
        self.baseline = Path(self.scratch.name) / "baseline.tsv"
        self.saved = vacuous.ASSERTIONLESS_BASELINE
        vacuous.ASSERTIONLESS_BASELINE = self.baseline

    def tearDown(self) -> None:
        vacuous.ASSERTIONLESS_BASELINE = self.saved
        self.scratch.cleanup()

    def write_row(self, title: str) -> None:
        self.baseline.write_text(
            f"{SOURCE}\t{title}\tlocal-helper\t{JUSTIFICATION}\n",
            encoding="utf-8",
        )

    def ratchet(self, write: bool) -> tuple[bool, str]:
        measured = {vacuous.baseline_key(SOURCE, scanned_title()): 8}
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
            failed = vacuous.run_assertionless_ratchet(
                measured, [], vacuous.CORPUS_CASE_FLOOR,
                vacuous.CORPUS_SOURCE_FLOOR, write)
        return failed, out.getvalue()

    def test_control_the_scanned_title_ends_in_a_blank(self) -> None:
        self.assertEqual(scanned_title(), "a produced file looked for with ")

    def test_a_row_for_the_case_is_found_when_the_baseline_is_read(self) -> None:
        self.write_row(scanned_title())
        recorded, errors = vacuous.read_assertionless_baseline(self.baseline)
        self.assertEqual(errors, [])
        key = vacuous.baseline_key(SOURCE, scanned_title())
        self.assertIn(key, recorded,
                      "the row read back is keyed apart from the scanned case")

    def test_the_ratchet_reports_no_new_case_and_no_stale_row(self) -> None:
        self.write_row(scanned_title())
        failed, output = self.ratchet(write=False)
        self.assertFalse(
            failed, "the ratchet refused the case its row is for:\n" + output)
        self.assertNotIn("no longer", output)

    def test_write_baseline_keeps_the_written_justification(self) -> None:
        self.write_row(scanned_title())
        failed, output = self.ratchet(write=True)
        self.assertFalse(failed, output)
        text = self.baseline.read_text(encoding="utf-8")
        self.assertIn(
            JUSTIFICATION, text,
            "--write-baseline lost the written justification:\n" + text)
        self.assertNotIn("UNREVIEWED", text)
        recorded, errors = vacuous.read_assertionless_baseline(self.baseline)
        self.assertEqual(errors, [])
        self.assertIn(vacuous.baseline_key(SOURCE, scanned_title()), recorded,
                      "the rewritten row is not found again")


if __name__ == "__main__":
    unittest.main()
