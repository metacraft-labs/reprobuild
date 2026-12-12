import ast
import contextlib
import copy
import hashlib
import importlib.util
import io
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
import warnings
from pathlib import Path
from unittest import mock


REPO_ROOT = Path(__file__).resolve().parents[2]
MODULE_PATH = REPO_ROOT / "scripts" / "reprobuild_suite_inventory.py"
SPEC = importlib.util.spec_from_file_location("reprobuild_suite_inventory", MODULE_PATH)
assert SPEC is not None and SPEC.loader is not None
inventory = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = inventory
SPEC.loader.exec_module(inventory)


def built_test_binaries(root):
    """(present, declared) counts of Nim test binaries on disk.

    A REAL capability probe, not a heuristic: it asks the checked-in graph
    which binaries the suite declares and then stats each one under `root`.
    Everything in `SuiteInventoryTests` that reads a per-binary catalog needs
    `present == declared`; a tree with 97 of 1240 cannot answer those
    questions at all.

    A grouped source (Test-Binary-Grouping) counts as built only through its
    GROUP binary, and only when the group's generated module imports it:
    `inventory.built_binary_for`. A missing group binary is a build defect
    exactly as a missing single binary is, so a single-file binary of a
    grouped source does not stand in for it.
    """
    nim_specs, _ = inventory.parse_repro_tests(root)
    present = sum(
        1 for spec in nim_specs if inventory.built_binary_for(root, spec)
    )
    return present, len(nim_specs)


# Set by `scripts/run_tests.sh`, which builds `.#test-builds` immediately
# before running the Python tests. In THAT context a declared binary that is
# not on disk is a build defect, not a working-tree state, so the capability
# check must refuse rather than step aside.
REQUIRE_BUILT_TREE_ENV = "REPROBUILD_SUITE_INVENTORY_REQUIRE_BUILT_TREE"


def static_entry_baseline_mismatches(tests, recorded):
    """Entries of a built inventory that disagree with the checked-in baseline.

    The inventory document is scanned from the SOURCES per entry; the
    baseline is the checked-in record of the same scan. Comparing them PER
    ENTRY rather than in aggregate is the point: two offsetting errors sum to
    the same total, and the old hand-typed aggregate could not tell them
    apart from a clean tree.

    Returns `(source, recorded, measured)` triples, empty when they agree. An
    entry naming a source the baseline has never heard of is a mismatch too,
    reported with `None` on the recorded side rather than raising.
    """
    mismatches = []
    for item in tests:
        measured = (item["language"], item["staticCaseCount"])
        if recorded.get(item["source"]) != measured:
            mismatches.append(
                (item["source"], recorded.get(item["source"]), measured)
            )
    return sorted(mismatches)


def built_tree_verdict(present, declared, require):
    """Decide what a partially built tree means. Returns (verdict, message).

    Extracted so the DECISION is testable on its own. A guard that always
    skipped would turn a whole file green while proving nothing, and nothing
    inside a skipped test can notice that — so the three-way choice is pinned
    by `BuiltTreeCapabilityTests` against synthetic counts instead.
    """
    if present == declared:
        return "run", ""
    message = (
        f"this tree has {present} of {declared} declared test binaries built "
        f"({declared - present} missing). The assertions in this test read a "
        "catalog enumerated from BUILT binaries and cannot be evaluated "
        "against a partial tree. Build them with `just test` (or `repro "
        "build .#test-builds`) and re-run. The case-count gate does not "
        "depend on this and ran: see StaticCaseCountBaselineTests."
    )
    if require:
        return "fail", f"{REQUIRE_BUILT_TREE_ENV}=1 but {message}"
    return "skip", message


SYNTHETIC_TEST_SPEC = (
    "  TestSpec(\n"
    '    source: "{source}",\n'
    '    binary: "build/test-bin/{stem}",\n'
    "    defines: @[],\n"
    "    requiresReproBinary: false,\n"
    "    extraPassC: @[],\n"
    "    extraPassL: @[],\n"
    "    targetOs: soAny,\n"
    "    selfInterposes: false),\n"
)


def write_synthetic_test_tree(root, declared, present):
    """A minimal real tree: `repro_tests.nim` declaring `declared`, `present`
    on disk.

    A REAL tree rather than a mock, because every surface built on it --
    `declared_source_drift`, `static_case_counts`, `source_inventory` -- reads
    the filesystem and the generated table, and a mock of either would be a
    mock of the thing under test. Module-level rather than a method of
    `DeclaredSourceGateTests` because the suite-artifact action tests need the
    same tree and a second copy of this shape is a second thing to keep in
    step with the generator's output.

    Returns the root.
    """
    specs = "".join(
        SYNTHETIC_TEST_SPEC.format(source=src, stem=Path(src).stem)
        for src in declared
    )
    (root / "repro_tests.nim").write_text(
        "const reprobuildTestSpecs*: seq[TestSpec] = @[\n"
        + specs
        + "]\n"
        + "const pythonTestPaths*: seq[string] = @[\n]\n",
        encoding="utf-8",
    )
    for src in present:
        target = root / src
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(
            'import std/unittest\n\nsuite "s":\n  test "t":\n'
            "    check true\n",
            encoding="utf-8",
        )
    return root


class BuiltTreeCapabilityTests(unittest.TestCase):
    """The capability check must be a check, not a blanket exemption.

    `require_fully_built_test_tree` is the reason seven tests in this file
    stopped being permanently red. That makes it exactly the kind of code
    that must not be allowed to rot into "always step aside": nothing inside
    a skipped test can report that it was skipped for a bad reason.
    """

    def test_a_complete_tree_runs_the_assertions(self):
        self.assertEqual(built_tree_verdict(1240, 1240, False)[0], "run")
        self.assertEqual(built_tree_verdict(1240, 1240, True)[0], "run")

    def test_a_partial_tree_steps_aside_and_says_by_how_much(self):
        verdict, message = built_tree_verdict(97, 1240, False)
        self.assertEqual(verdict, "skip")
        self.assertIn("97 of 1240", message)
        self.assertIn("1143 missing", message)
        self.assertIn("StaticCaseCountBaselineTests", message)

    def test_one_missing_binary_is_enough_to_step_aside(self):
        """No fractional threshold. 1239 of 1240 is still not a full tree."""
        self.assertEqual(built_tree_verdict(1239, 1240, False)[0], "skip")

    def test_the_suite_runner_turns_the_same_shortfall_into_a_failure(self):
        """`scripts/run_tests.sh` has just built everything, so a gap is a bug."""
        verdict, message = built_tree_verdict(97, 1240, True)
        self.assertEqual(verdict, "fail")
        self.assertIn(REQUIRE_BUILT_TREE_ENV, message)
        self.assertIn("97 of 1240", message)

    def test_the_suite_runner_sets_that_variable(self):
        """The wiring, not just the branch: the two must not drift apart."""
        runner = (REPO_ROOT / "scripts/run_tests.sh").read_text(
            encoding="utf-8"
        )
        self.assertTrue(
            f"export {REQUIRE_BUILT_TREE_ENV}=1" in runner,
            "scripts/run_tests.sh must export "
            f"{REQUIRE_BUILT_TREE_ENV}=1 before running the Python tests; "
            "without it the one context that guarantees a complete tree "
            "would report a missing binary as a skip.",
        )

    def test_the_probe_stats_the_root_it_is_given(self):
        """Not a global, and not a constant: point it at an empty tree.

        A probe that read the ambient repository would report a full tree
        from anywhere, which is how a capability check quietly becomes a
        blanket skip.
        """
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            (root / "repro_tests.nim").write_text(
                (REPO_ROOT / "repro_tests.nim").read_text(encoding="utf-8"),
                encoding="utf-8",
            )
            present, declared = built_test_binaries(root)
        self.assertEqual(present, 0)
        self.assertGreater(declared, 1000)
        live_present, live_declared = built_test_binaries(REPO_ROOT)
        self.assertEqual(live_declared, declared)
        self.assertLessEqual(live_present, live_declared)

    def test_a_grouped_source_is_built_only_through_its_group_binary(self):
        """Grouped sources are counted through the group binary that carries them.

        Two grouped members and one single source, against a real tree. A
        member is built when the group binary exists and the group's
        generated module imports it. It is missing when the binary is
        absent, even if a single-file binary of the same source is on disk,
        and when the module does not import it.
        """
        spec = (
            "  TestSpec(\n"
            '    source: "{source}",\n'
            '    binary: "build/test-bin/{stem}",\n'
            "    defines: @[],\n"
            "    requiresReproBinary: false,\n"
            "    extraPassC: @[],\n"
            "    extraPassL: @[],\n"
            "    targetOs: soAny,\n"
            "    selfInterposes: false,\n"
            '    group: "{group}",\n'
            '    singleReason: ""),\n'
        )
        group = "t_group_tests_unit_g01"
        sources = {
            "tests/unit/t_member_a.nim": group,
            "tests/unit/t_member_b.nim": group,
            "tests/unit/t_single.nim": "",
        }

        def tree(root, *, group_binary, imported, single_binaries):
            (root / "repro_tests.nim").write_text(
                "const reprobuildTestSpecs*: seq[TestSpec] = @[\n"
                + "".join(
                    spec.format(source=src, stem=Path(src).stem, group=grp)
                    for src, grp in sources.items()
                )
                + "]\nconst pythonTestPaths*: seq[string] = @[\n]\n",
                encoding="utf-8",
            )
            bin_dir = root / "build/test-bin"
            bin_dir.mkdir(parents=True)
            modules = root / inventory.GROUP_MODULE_DIR
            modules.mkdir(parents=True)
            (modules / f"{group}.nim").write_text(
                "## GENERATED\n"
                + "".join(
                    f'import "../../{Path(src).with_suffix("").as_posix()}"\n'
                    for src in imported
                ),
                encoding="utf-8",
            )
            if group_binary:
                (bin_dir / group).write_bytes(b"")
            for src in single_binaries:
                (bin_dir / Path(src).stem).write_bytes(b"")
            return root

        cases = {
            "group binary importing both members": (
                dict(group_binary=True, imported=list(sources)[:2],
                     single_binaries=["tests/unit/t_single.nim"]),
                3,
            ),
            "group binary missing, single binaries present": (
                dict(group_binary=False, imported=list(sources)[:2],
                     single_binaries=list(sources)),
                1,
            ),
            "group module does not import one member": (
                dict(group_binary=True, imported=["tests/unit/t_member_a.nim"],
                     single_binaries=["tests/unit/t_single.nim"]),
                2,
            ),
        }
        for name, (layout, expected) in cases.items():
            with self.subTest(name), tempfile.TemporaryDirectory() as scratch:
                root = tree(Path(scratch), **layout)
                self.assertEqual(built_test_binaries(root), (expected, 3))


class RepeatedTestRowTests(unittest.TestCase):
    """`repro_tests.nim` lists each test source, and each binary, once.

    `repro.nim` turns every row into a compile edge whose id is a hash of its
    command line, so a repeated row is two edges with one id. The recipe then
    cannot be loaded at all: v0.2.34's Windows release build stopped at
    `duplicate graph node id: project:action:nim-c-e738e50c618fc608`, the
    compile of `t_launcher_rematerialize_replaces_atomically`, whose row a
    commit had added twice. The table those cases read is the real tracked
    one, or a real file written into a scratch tree: the parser under test
    reads files, so a mock of the file would be a mock of the thing tested.
    """

    def scratch(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        return Path(directory.name)

    def test_the_tracked_table_lists_each_source_and_binary_once(self):
        """Counted here directly, not only through the parser's own refusal,
        so this case still fails if that refusal is ever removed."""
        nim_specs, python_specs = inventory.parse_repro_tests(REPO_ROOT)
        for label, values in (
            ("source", [spec.source for spec in nim_specs]),
            ("binary", [spec.binary for spec in nim_specs]),
            ("Python test", [spec.source for spec in python_specs]),
        ):
            repeated = sorted(
                {value for value in values if values.count(value) > 1}
            )
            self.assertEqual(
                repeated,
                [],
                f"repro_tests.nim repeats a {label}; regenerate it with "
                f"{inventory.REPRO_TESTS_REGENERATE_COMMAND}",
            )

    def test_a_repeated_row_is_refused_and_named(self):
        root = write_synthetic_test_tree(
            self.scratch(),
            declared=["tests/unit/t_twice.nim", "tests/unit/t_twice.nim"],
            present=["tests/unit/t_twice.nim"],
        )
        with self.assertRaises(SystemExit) as refused:
            inventory.parse_repro_tests(root)
        message = str(refused.exception)
        self.assertIn("'tests/unit/t_twice.nim' has more than one TestSpec row",
                      message)
        self.assertIn(inventory.REPRO_TESTS_REGENERATE_COMMAND, message)

    def test_two_sources_that_write_one_binary_are_refused(self):
        """Distinct sources, one stem: two edges that declare one output."""
        root = write_synthetic_test_tree(
            self.scratch(),
            declared=["tests/unit/t_same.nim", "tests/integration/t_same.nim"],
            present=["tests/unit/t_same.nim", "tests/integration/t_same.nim"],
        )
        with self.assertRaises(SystemExit) as refused:
            inventory.parse_repro_tests(root)
        message = str(refused.exception)
        self.assertIn("'build/test-bin/t_same' is written by more than one row",
                      message)
        self.assertIn("tests/integration/t_same.nim, tests/unit/t_same.nim",
                      message)

    def test_a_repeated_python_test_is_refused(self):
        root = write_synthetic_test_tree(
            self.scratch(), declared=["tests/unit/t_once.nim"],
            present=["tests/unit/t_once.nim"])
        table = root / "repro_tests.nim"
        table.write_text(
            table.read_text(encoding="utf-8").replace(
                "const pythonTestPaths*: seq[string] = @[\n]",
                "const pythonTestPaths*: seq[string] = @[\n"
                '  "tests/unit/test_x.py",\n  "tests/unit/test_x.py",\n]'),
            encoding="utf-8")
        with self.assertRaises(SystemExit) as refused:
            inventory.parse_repro_tests(root)
        self.assertIn("'tests/unit/test_x.py' is listed more than once",
                      str(refused.exception))

    def test_the_lint_gate_refuses_a_table_with_a_repeated_row(self):
        """`just lint` runs `--check-declared-sources`; it must exit non-zero
        and say why, rather than pass a table the recipe cannot load."""
        root = write_synthetic_test_tree(
            self.scratch(),
            declared=["tests/unit/t_twice.nim", "tests/unit/t_twice.nim"],
            present=["tests/unit/t_twice.nim"],
        )
        result = subprocess.run(
            [sys.executable, str(MODULE_PATH), "--repo-root", str(root),
             "--check-declared-sources"],
            capture_output=True, text=True,
        )
        self.assertNotEqual(result.returncode, 0,
                            result.stdout + result.stderr)
        self.assertIn("has more than one TestSpec row",
                      result.stdout + result.stderr)


class StaticCaseCountBaselineTests(unittest.TestCase):
    """The always-on half of the suite-inventory gate.

    WHY THIS CLASS EXISTS SEPARATELY FROM ``SuiteInventoryTests``.

    The suite's case-count gate used to be a single hand-typed integer
    (``... == 6839``) asserted at the tail of
    ``test_static_inventory_covers_every_declared_test``, which first calls
    ``build_inventory`` and therefore requires a tree with all ~1240 test
    binaries built and probed. Two consequences, both observed:

      * In a working tree (97 of 1240 binaries built) the assertion is
        NEVER REACHED — the same test dies earlier on
        ``'missing-binary' != 'catalog'`` — so no contributor has ever seen
        the gate's verdict locally.
      * In CI it is reached only after hours of building plus ~30 minutes of
        probing, and the CI workflow's own budget note records that the job
        is routinely consumed before it gets there. When it does fire it
        fires as ``6844 != 6847`` at 5h54m: maximally expensive, and it does
        not name a single file.

    So the number could neither be checked nor regenerated by the people
    obliged to move it, and twenty-six statically visible cases reached
    `dev` without it moving. A gate that is permanently red — or permanently
    unreachable — teaches everyone to ignore it, which is worse than no gate.

    These tests read ONLY the source tree, need NO built binaries, and never
    skip. They are the gate for the property the pin existed to protect:
    a test case may not leave the catalog unnoticed.
    """

    _MEASURED = None

    @classmethod
    def measured(cls):
        """One static scan of the whole tree, shared by every test here."""
        if cls._MEASURED is None:
            cls._MEASURED = inventory.static_case_counts(REPO_ROOT)
        return cls._MEASURED

    def test_baseline_file_is_tracked_and_parses(self):
        """The baseline is a checked-in file, and a malformed row is an error.

        A parser that shrugged at a bad row would let the file be emptied by
        a bad merge and still report "no drift" — the same silence this
        mechanism exists to remove. So the negative cases are asserted here,
        not just the happy path.
        """
        path = REPO_ROOT / inventory.STATIC_CASE_COUNTS_PATH
        self.assertTrue(path.is_file(), f"missing baseline: {path}")
        recorded = inventory.load_static_case_counts(REPO_ROOT)
        self.assertGreater(len(recorded), 1000)
        for text, fragment in (
            ("a\tnim\n", "expected <source>"),
            ("a\tnim\tb\n", "not an integer"),
            ("a\trust\t1\n", "unknown language"),
            ("a\tnim\t1\na\tnim\t2\n", "appears twice"),
        ):
            with self.subTest(malformed=text):
                with self.assertRaises(ValueError) as caught:
                    inventory.parse_static_case_counts(text)
                self.assertIn(fragment, str(caught.exception))

    def test_baseline_is_byte_identical_to_what_the_writer_produces(self):
        """Hand-editing the baseline is not a supported way to move it.

        The regeneration command is the only sanctioned path, so the file on
        disk must be exactly what that command writes for the counts it
        records. Otherwise a contributor could paste a plausible row in by
        hand and the diff would stop meaning "the tree changed".
        """
        recorded = inventory.load_static_case_counts(REPO_ROOT)
        self.assertEqual(
            (REPO_ROOT / inventory.STATIC_CASE_COUNTS_PATH).read_text(
                encoding="utf-8"
            ),
            inventory.render_static_case_counts(recorded),
        )

    def test_baseline_covers_exactly_the_declared_test_sources(self):
        """Every declared source has a row; no row names a source that is gone.

        This is the membership half of "a test may not silently disappear":
        dropping a source from `repro_tests.nim` without regenerating leaves
        an orphan row here.
        """
        nim_specs, python_specs = inventory.parse_repro_tests(REPO_ROOT)
        declared = {spec.source for spec in nim_specs + python_specs}
        recorded = inventory.load_static_case_counts(REPO_ROOT)
        self.assertEqual(set(recorded), declared)
        for spec in nim_specs:
            self.assertEqual(recorded[spec.source][0], "nim")
        for spec in python_specs:
            self.assertEqual(recorded[spec.source][0], "python")

    def test_the_tree_matches_the_baseline_case_for_case(self):
        """THE GATE. Every source's statically visible case count is pinned.

        This replaces the hand-typed aggregate. It is strictly stronger: the
        aggregate could only say "some number moved", while this names the
        file and both numbers, and it separates the dangerous direction
        (cases LOST) from the benign one (cases added without regenerating).
        """
        recorded = inventory.load_static_case_counts(REPO_ROOT)
        drift = inventory.static_case_count_drift(recorded, self.measured())
        self.assertTrue(
            drift["clean"], "\n" + inventory.format_static_case_count_drift(drift)
        )

    def test_a_case_that_disappears_is_reported_as_a_loss(self):
        """The gate has teeth: prove it against a synthetic regression.

        Asserting only `drift["clean"]` on a clean tree proves nothing about
        what happens when the tree is dirty — the assertion would pass just
        as well against a comparator that always returned "clean". So take
        the REAL checked-in baseline, delete one case from one real source,
        and require the report to classify it as a loss and to name the file
        and both numbers.

        Built from the baseline rather than from the live scan on purpose: a
        genuine drift in the tree must fail THE GATE and nothing else, so
        that the one failure a reader sees names the file that moved.
        """
        recorded = inventory.load_static_case_counts(REPO_ROOT)
        measured = dict(recorded)
        victim = next(
            source
            for source, (language, count) in sorted(measured.items())
            if language == "nim" and count > 1
        )
        language, count = measured[victim]
        measured[victim] = (language, count - 1)
        drift = inventory.static_case_count_drift(recorded, measured)
        self.assertFalse(drift["clean"])
        self.assertEqual(drift["decreased"], [(victim, count, count - 1)])
        self.assertEqual(drift["increased"], [])
        report = inventory.format_static_case_count_drift(drift)
        self.assertIn("COVERAGE LOST", report)
        self.assertIn(victim, report)
        self.assertIn(f"{count} -> {count - 1}", report)
        self.assertIn(inventory.STATIC_CASE_COUNTS_REGENERATE_COMMAND, report)

    def test_a_source_that_leaves_the_graph_is_reported_as_a_loss(self):
        """The other way coverage vanishes: the whole source stops being built.

        `repro_tests.nim` is generated, and a source that falls out of it is
        never compiled and never run. The old aggregate could not tell that
        apart from a source that merely shrank; this does.
        """
        recorded = inventory.load_static_case_counts(REPO_ROOT)
        measured = dict(recorded)
        victim = sorted(measured)[0]
        del measured[victim]
        drift = inventory.static_case_count_drift(recorded, measured)
        self.assertFalse(drift["clean"])
        self.assertEqual(drift["lostSources"], [victim])
        report = inventory.format_static_case_count_drift(drift)
        self.assertIn("no longer declared in repro_tests.nim", report)
        self.assertIn(victim, report)

    def test_added_cases_are_reported_separately_from_lost_ones(self):
        """A gain is a forgotten regeneration; a loss is coverage leaving.

        They must not read the same, or the reviewer learns to treat both as
        "just rerun the command".
        """
        recorded = inventory.load_static_case_counts(REPO_ROOT)
        measured = dict(recorded)
        grown = sorted(measured)[0]
        language, count = measured[grown]
        measured[grown] = (language, count + 3)
        measured["tests/unit/t_invented_source.nim"] = ("nim", 2)
        drift = inventory.static_case_count_drift(recorded, measured)
        self.assertFalse(drift["clean"])
        self.assertEqual(drift["increased"], [(grown, count, count + 3)])
        self.assertEqual(drift["decreased"], [])
        self.assertEqual(drift["lostSources"], [])
        self.assertEqual(
            drift["gainedSources"], ["tests/unit/t_invented_source.nim"]
        )
        report = inventory.format_static_case_count_drift(drift)
        self.assertNotIn("COVERAGE LOST", report)
        self.assertIn("new sources, not yet in the baseline", report)

    def test_the_gate_is_reachable_without_compiling_anything(self):
        """`just lint` runs the check, and the check exits non-zero on drift.

        The old pin could only be evaluated at the tail of a build that the
        CI job usually never finished. This one is a source scan, so it
        belongs in the cheap gate — and the wiring is asserted here so the
        two cannot drift apart.
        """
        justfile = (REPO_ROOT / "Justfile").read_text(encoding="utf-8")
        self.assertTrue(
            "--check-static-case-counts" in justfile,
            "`just lint` must run "
            "`scripts/reprobuild_suite_inventory.py "
            "--check-static-case-counts`; without it the only place the "
            "case-count gate runs is behind the full test build.",
        )
        clean = subprocess.run(
            [
                sys.executable,
                str(REPO_ROOT / "scripts/reprobuild_suite_inventory.py"),
                "--repo-root",
                str(REPO_ROOT),
                "--check-static-case-counts",
            ],
            capture_output=True,
            text=True,
        )
        self.assertEqual(clean.returncode, 0, clean.stdout + clean.stderr)
        self.assertIn("as recorded", clean.stdout)

    def test_the_gate_command_refuses_a_tree_that_lost_a_case(self):
        """…and it must actually refuse, not merely print.

        Run the same command against a scratch root whose baseline records
        one more case than its sources contain. A checker that exited 0 and
        printed a warning would be exactly the gate everyone learns to skip.
        """
        recorded = inventory.load_static_case_counts(REPO_ROOT)
        victim = next(
            source for source, (language, _) in sorted(recorded.items())
            if language == "nim"
        )
        inflated = dict(recorded)
        inflated[victim] = (recorded[victim][0], recorded[victim][1] + 1)
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            (root / inventory.STATIC_CASE_COUNTS_PATH).parent.mkdir(
                parents=True, exist_ok=True
            )
            (root / inventory.STATIC_CASE_COUNTS_PATH).write_text(
                inventory.render_static_case_counts(inflated), encoding="utf-8"
            )
            (root / "repro_tests.nim").write_text(
                (REPO_ROOT / "repro_tests.nim").read_text(encoding="utf-8"),
                encoding="utf-8",
            )
            for source in recorded:
                target = root / source
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_text(
                    (REPO_ROOT / source).read_text(encoding="utf-8"),
                    encoding="utf-8",
                )
            result = subprocess.run(
                [
                    sys.executable,
                    str(REPO_ROOT / "scripts/reprobuild_suite_inventory.py"),
                    "--repo-root",
                    str(root),
                    "--check-static-case-counts",
                ],
                capture_output=True,
                text=True,
            )
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("COVERAGE LOST", result.stderr)
        self.assertIn(victim, result.stderr)

    def test_a_built_inventory_is_checked_against_the_baseline_per_entry(self):
        """The cross-surface check that replaced the hand-typed aggregate.

        `test_static_inventory_covers_every_declared_test` compares a BUILT
        inventory's per-entry static scan against this baseline. That
        assertion only runs on a fully built tree, so the comparison itself
        is pinned here against synthetic inventory entries — otherwise the
        one piece of the fix that CI evaluates would be the one piece no
        test in a working tree can exercise.

        Aggregate-equal but entry-wrong is the case that matters: it is what
        the old `sum(...) == 6839` could not see.
        """
        recorded = inventory.load_static_case_counts(REPO_ROOT)
        clean = [
            {"source": source, "language": language, "staticCaseCount": count}
            for source, (language, count) in sorted(recorded.items())
        ]
        self.assertEqual(static_entry_baseline_mismatches(clean, recorded), [])

        movers = [
            entry for entry in clean if entry["staticCaseCount"] > 0
        ][:2]
        self.assertEqual(len(movers), 2)
        offsetting = copy.deepcopy(clean)
        by_source = {entry["source"]: entry for entry in offsetting}
        by_source[movers[0]["source"]]["staticCaseCount"] += 4
        by_source[movers[1]["source"]]["staticCaseCount"] -= 4
        self.assertEqual(
            sum(entry["staticCaseCount"] for entry in offsetting),
            sum(entry["staticCaseCount"] for entry in clean),
        )
        self.assertEqual(
            [source for source, _, _ in
             static_entry_baseline_mismatches(offsetting, recorded)],
            sorted(entry["source"] for entry in movers),
        )

        unknown = copy.deepcopy(clean)
        unknown[0]["source"] = "tests/unit/t_never_declared.nim"
        mismatches = static_entry_baseline_mismatches(unknown, recorded)
        self.assertIn(
            ("tests/unit/t_never_declared.nim", None,
             (unknown[0]["language"], unknown[0]["staticCaseCount"])),
            mismatches,
        )

    def test_regeneration_is_a_pure_function_of_the_tree(self):
        """`--write-static-case-counts` must reproduce the checked-in file.

        The command a contributor is told to run has to be the command that
        produced what is on disk, or the instruction is a trap. Run it into a
        scratch root that only shadows the baseline path, and require byte
        equality with the tracked file.
        """
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            (root / inventory.STATIC_CASE_COUNTS_PATH).parent.mkdir(
                parents=True, exist_ok=True
            )
            with mock.patch.object(
                inventory, "static_case_counts", return_value=self.measured()
            ):
                written = inventory.write_static_case_counts(root)
            self.assertEqual(
                written.read_text(encoding="utf-8"),
                (REPO_ROOT / inventory.STATIC_CASE_COUNTS_PATH).read_text(
                    encoding="utf-8"
                ),
            )


class SuiteCaseCountPushGateTests(unittest.TestCase):
    """The baseline gate at the push boundary, exercised through real git.

    `StaticCaseCountBaselineTests` proves the CHECK is correct. These prove
    it is REACHED before a commit becomes everyone's problem -- which is the
    part that was missing, and the reason a stale baseline landed on the
    shared branch twice, each time leaving the next contributor to carry
    somebody else's regeneration in order to get their own change green.

    Nothing here is mocked. A real bare repository is the remote, a real
    working repository pushes to it, and the gate runs as a real
    `.git/hooks/pre-push`. The assertion that matters is not "the checker
    printed something" but "the remote ref did not move" -- a gate that
    reports a failure and lets the push through would be indistinguishable
    from no gate at all, and only a real push can tell the two apart.

    The gate's fifth check holds the `ct test` addressability ledger to the
    entry set, and measuring that ledger needs a CodeTracer `ct-test` build,
    which this build-free tree must not need. So the one stand-in in this
    class is `refresh_ledger`: it runs the ledger script's real producer
    (`measure`, `write_ledger`) over a hand-built discovery response in which
    the surface reports exactly the inventory's cases for every source. What
    these cases test is the push boundary; the ledger check's own verdicts are
    tested in `tests/unit/test_ct_test_surface_addressability.py`. The check
    itself runs for real, from the copied script, in every push below.
    """

    # The ledger script and the two files its check reads. Copied as they are
    # in this checkout, so the fixture starts with a ledger that is current
    # with the copied inventory, exactly as the real tree must.
    LEDGER_SCRIPT = Path("scripts/ct_test_surface_addressability.py")
    LEDGER_FILES = (
        Path("benchmarks/reports/ct-test-surface-addressability.json"),
        Path("benchmarks/reports/ct-test-surface-addressability.md"),
    )

    # The hook body git itself invokes. It drains the ref list git streams
    # to a pre-push hook's stdin and then delegates, which is exactly the
    # shape of the shim the dev shell installs; `check_suite_case_counts.sh`
    # -- the file this repository actually ships and that flake.nix and CI
    # both invoke -- stays stdin-agnostic and is the code under test.
    PRE_PUSH_HOOK = (
        "#!/usr/bin/env bash\n"
        "set -euo pipefail\n"
        "cat >/dev/null\n"
        'cd "$(git rev-parse --show-toplevel)"\n'
        "exec bash scripts/check_suite_case_counts.sh\n"
    )

    GATE_SCRIPT = Path("scripts/check_suite_case_counts.sh")

    def setUp(self):
        # Isolate from the developer's own git configuration: a global
        # `core.hooksPath` would silently disable the very hook under test,
        # and an absent user.name would fail the commit for an unrelated
        # reason.
        self.env = dict(os.environ)
        self.env.update(
            GIT_CONFIG_GLOBAL=os.devnull,
            GIT_CONFIG_SYSTEM=os.devnull,
            GIT_AUTHOR_NAME="Suite Gate Test",
            GIT_AUTHOR_EMAIL="suite-gate@example.invalid",
            GIT_COMMITTER_NAME="Suite Gate Test",
            GIT_COMMITTER_EMAIL="suite-gate@example.invalid",
            GIT_TERMINAL_PROMPT="0",
        )
        for leaked in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE"):
            self.env.pop(leaked, None)

    def git(self, repo, *args, check=True):
        result = subprocess.run(
            ["git", *args],
            cwd=str(repo),
            capture_output=True,
            text=True,
            env=self.env,
        )
        if check:
            self.assertEqual(
                result.returncode, 0, result.stdout + result.stderr
            )
        return result

    def head_of(self, repo, ref):
        return self.git(repo, "rev-parse", ref).stdout.strip()

    def populate(self, root):
        """A scratch tree both halves of the gate can measure for real.

        Every source the baseline names, plus `repro_tests.nim` (which
        declares them), the members of every consolidation bundle (whose own
        body is nothing but imports, so the scan reads THEM), and the two
        scripts under test. The scan is a pure function of exactly these
        files, so this is the whole input -- no build directory, no
        binaries, nothing compiled. The addressability ledger's script, JSON
        and markdown are copied too, because the gate checks them against
        the inventory (see the class docstring).

        The gate now also checks the tracked entry-set artifact, so its inputs
        are here too, and they are inputs rather than decoration:

          * `repro.nim` and the `repro_recipe_support.nim` it includes --
            `parse_graph_owned_artifacts` reads the test-helper and
            test-fixture edges out of them. Without them the scan reports zero
            graph-owned artifacts and disagrees with the artifact by all of
            them.
          * every `libs/<name>` DIRECTORY -- `project_module_prefixes` reads
            the tree, not a hardcoded list, to decide which module roots this
            repository owns. A library that owns no test source has no file in
            this scratch tree, so its directory is created empty; otherwise a
            test importing it is judged to import something unrecognized, and
            `pure unit` silently becomes `unclassified` for reasons that exist
            only in the fixture.
          * every file on a source's REPO-LOCAL IMPORT CLOSURE -- the pure-unit
            predicate follows a test's path imports (`./nlf_m6_fixture`, an
            `apps/` entry point, another library's `src/` reached relatively)
            and judges those files too. A fixture tree that copied only the
            declared sources made twenty `libs/repro_lock_gen` tests read as
            `pure unit` here and `unclassified` in the real tree, because the
            fixture module that starts their loopback server was not on disk to
            be found. That is the same fixture-only reclassification the
            `libs/<name>` note above describes, one hop further out; the fix is
            the same one, which is to make the fixture's input set match the
            scan's.

        All three are pure source reads. Nothing added here needs a build, which
        is the property `test_the_gate_needs_nothing_built` exists to hold.
        """
        recorded = inventory.load_static_case_counts(REPO_ROOT)
        wanted = [
            Path("repro_tests.nim"),
            Path("repro.nim"),
            Path("repro_recipe_support.nim"),
            Path("scripts/reprobuild_suite_inventory.py"),
            self.GATE_SCRIPT,
            inventory.STATIC_CASE_COUNTS_PATH,
            inventory.SOURCE_INVENTORY_PATH,
            # The shape-parity artifact. The gate refuses to run without it --
            # a parity check that passes when it has nothing to compare
            # against proves nothing -- so a scratch tree that omitted it
            # would fail for a fixture reason rather than a real one.
            #
            # It is copied rather than regenerated, and that is not a
            # shortcut: it is regenerated by `nim r
            # scripts/generate_test_edges.nim`, which this tree deliberately
            # cannot run, and it never needs to be. It goes stale when the
            # RULE changes, not when the tree does, and both sides of the rule
            # are copied here verbatim. `regenerate()` below therefore still
            # runs only the two commands the refusal actually prints.
            inventory.SHAPE_PARITY_PATH,
            self.LEDGER_SCRIPT,
            *self.LEDGER_FILES,
        ]
        wanted.extend(Path(source) for source in recorded)
        for source in recorded:
            members = inventory.bundle_member_paths(
                REPO_ROOT, source, inventory.read_text(REPO_ROOT / source)
            )
            wanted.extend(Path(member) for member in members)
        for relative in list(wanted):
            if relative.suffix != ".nim":
                continue
            absolute = REPO_ROOT / relative
            if not absolute.is_file():
                continue
            for reached in inventory.repo_local_import_closure(
                REPO_ROOT, absolute
            ):
                wanted.append(Path(reached).relative_to(REPO_ROOT.resolve()))
        for relative in wanted:
            target = root / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(REPO_ROOT / relative, target)
        for entry in (REPO_ROOT / "libs").iterdir():
            if entry.is_dir():
                (root / "libs" / entry.name).mkdir(parents=True, exist_ok=True)
        return recorded

    def regenerate(self, work):
        """Refresh both tracked artifacts the way a contributor is told to.

        The exact two commands the refusal prints, run from the scratch tree
        and asserted to succeed there. If either ever grew a dependency on a
        built binary this would fail here, in a tree that has none -- which is
        the whole bargain: the gate may only demand a fix the contributor can
        actually perform.
        """
        for flag in ("--write-static-case-counts", "--write-inventory-sources"):
            result = subprocess.run(
                [
                    sys.executable,
                    "scripts/reprobuild_suite_inventory.py",
                    flag,
                ],
                cwd=str(work),
                capture_output=True,
                text=True,
                env=self.env,
            )
            self.assertEqual(
                result.returncode,
                0,
                f"{flag} must succeed in a tree with nothing built:\n"
                + result.stdout
                + result.stderr,
            )

    def refresh_ledger(self, work):
        """Re-measure the addressability ledger against the current inventory.

        The stand-in the class docstring justifies: the real producer and
        writer, loaded from the scratch tree's own copy of the script, fed a
        discovery response that reports every tracked Nim source with exactly
        its inventory case count, in place of a `ct-test` run.
        """
        spec = importlib.util.spec_from_file_location(
            "ledger_under_test", work / self.LEDGER_SCRIPT
        )
        ledger = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(ledger)
        tracked = json.loads(
            (work / inventory.SOURCE_INVENTORY_PATH).read_text(encoding="utf-8")
        )
        items = []
        for entry in tracked["tests"]:
            if entry.get("language") != "nim":
                continue
            source = entry["source"]
            items.append({"kind": "suite", "file": source,
                          "id": source + "::s", "range": {"startLine": 1}})
            items += [
                {"kind": "case", "file": source, "id": f"{source}::s::c{i}",
                 "range": {"startLine": i + 2}}
                for i in range(entry.get("staticCaseCount", 0))
            ]
        surface = work.parent / "ct-test"
        surface.write_bytes(b"stand-in surface")
        response = {"catalogs": [{"provider": {"id": "nim-unittest"},
                                  "items": items}]}
        ledger.write_ledger(
            work, ledger.measure(work, str(surface), "environment", response)
        )
        self.assertEqual(ledger.check(work), [])

    def test_a_stale_baseline_cannot_reach_the_remote(self):
        """Fresh baseline pushes; stale baseline is refused; regenerate fixes it.

        One test rather than three because the three claims are only
        meaningful together: a gate that refuses everything also "refuses a
        stale baseline". The clean push at the start is what makes the
        refusal in the middle evidence of anything.
        """
        with tempfile.TemporaryDirectory() as scratch:
            scratch = Path(scratch)
            remote = scratch / "remote.git"
            work = scratch / "work"
            work.mkdir()
            subprocess.run(
                ["git", "init", "--bare", "-b", "main", str(remote)],
                check=True,
                capture_output=True,
                env=self.env,
            )
            self.git(work, "init", "-b", "main")
            recorded = self.populate(work)
            hook = work / ".git" / "hooks" / "pre-push"
            hook.parent.mkdir(parents=True, exist_ok=True)
            hook.write_text(self.PRE_PUSH_HOOK, encoding="utf-8")
            hook.chmod(0o755)
            self.git(work, "remote", "add", "origin", str(remote))
            self.git(work, "add", "-A")
            self.git(work, "commit", "-m", "import the tree")

            clean = self.git(work, "push", "origin", "main", check=False)
            self.assertEqual(
                clean.returncode,
                0,
                "a tree whose baseline matches its sources must push:\n"
                + clean.stdout
                + clean.stderr,
            )
            published = self.head_of(remote, "refs/heads/main")
            self.assertEqual(published, self.head_of(work, "HEAD"))

            # Add a case the way a contributor does, and forget the baseline.
            victim = next(
                source
                for source, (language, count) in sorted(recorded.items())
                if language == "nim" and count > 0
            )
            with (work / victim).open("a", encoding="utf-8") as handle:
                handle.write(
                    '\ntest "a case the baseline has never seen":\n'
                    "  check true\n"
                )
            self.git(work, "commit", "-am", "add a case, forget the baseline")

            stale = self.git(work, "push", "origin", "main", check=False)
            transcript = stale.stdout + stale.stderr
            self.assertNotEqual(
                stale.returncode,
                0,
                "a stale baseline must refuse the push:\n" + transcript,
            )
            self.assertIn(victim, transcript)
            self.assertIn(
                inventory.STATIC_CASE_COUNTS_REGENERATE_COMMAND,
                transcript,
                "the refusal must name the exact regeneration command; a "
                "contributor who has to go looking for it is a contributor "
                "who reaches for --no-verify.",
            )
            # The claim under test: refused, not merely complained about.
            self.assertEqual(
                self.head_of(remote, "refs/heads/main"),
                published,
                "the remote advanced despite the refusal",
            )

            # BOTH artifacts, because a new case moves both: the TSV records
            # the per-source count and the entry-set artifact records the same
            # count per entry. Neither regeneration needs anything built,
            # which is the property that makes the gate survivable.
            self.regenerate(work)
            self.git(work, "commit", "-am", "record the added case")

            fresh = self.git(work, "push", "origin", "main", check=False)
            self.assertEqual(
                fresh.returncode,
                0,
                "a regenerated baseline must push:\n"
                + fresh.stdout
                + fresh.stderr,
            )
            self.assertEqual(
                self.head_of(remote, "refs/heads/main"),
                self.head_of(work, "HEAD"),
            )

    def test_a_new_test_source_cannot_reach_the_remote_without_the_inventory(
        self,
    ):
        """The mutation proof for the entry-set half of the gate.

        Every one of the six times
        `benchmarks/reports/reprobuild-suite-m0-inventory.json` went stale, it
        went stale the same way: a test SOURCE joined or left
        `repro_tests.nim`. Nothing refused those pushes, because the only
        artifact that recorded the entry set could not be regenerated without
        a complete build of every test binary.

        So this does exactly that mutation -- enrols a new source the way the
        generator does, with a real test file behind it -- and requires the
        push to be refused, the refusal to name the source and the exact
        regeneration command, the remote ref not to have moved, and the same
        push to succeed once the artifact is regenerated. Nothing is built at
        any point.

        Deliberately a SOURCE and not a case: `test_a_stale_baseline_cannot_
        reach_the_remote` above already covers a case added to an existing
        source, and it is the source-set change that this half exists for.
        """
        with tempfile.TemporaryDirectory() as scratch:
            scratch = Path(scratch)
            remote = scratch / "remote.git"
            work = scratch / "work"
            work.mkdir()
            subprocess.run(
                ["git", "init", "--bare", "-b", "main", str(remote)],
                check=True,
                capture_output=True,
                env=self.env,
            )
            self.git(work, "init", "-b", "main")
            self.populate(work)
            hook = work / ".git" / "hooks" / "pre-push"
            hook.parent.mkdir(parents=True, exist_ok=True)
            hook.write_text(self.PRE_PUSH_HOOK, encoding="utf-8")
            hook.chmod(0o755)
            self.git(work, "remote", "add", "origin", str(remote))
            self.git(work, "add", "-A")
            self.git(work, "commit", "-m", "import the tree")

            clean = self.git(work, "push", "origin", "main", check=False)
            self.assertEqual(
                clean.returncode,
                0,
                "a tree whose artifacts match its sources must push:\n"
                + clean.stdout
                + clean.stderr,
            )
            published = self.head_of(remote, "refs/heads/main")

            # Enrol a new test source, exactly as `generate_test_edges.nim`
            # does: a real file, and a `TestSpec` row naming it.
            added = "tests/unit/t_entry_set_gate_mutation_probe.nim"
            (work / added).parent.mkdir(parents=True, exist_ok=True)
            (work / added).write_text(
                "import std/unittest\n"
                "\n"
                'suite "entry set gate mutation probe":\n'
                '  test "a source the tracked entry set has never seen":\n'
                "    check 1 + 1 == 2\n",
                encoding="utf-8",
            )
            declarations = (work / "repro_tests.nim").read_text(
                encoding="utf-8"
            )
            row = (
                "  TestSpec(\n"
                f'    source: "{added}",\n'
                '    binary: "build/test-bin/'
                't_entry_set_gate_mutation_probe",\n'
                "    defines: @[],\n"
                "    requiresReproBinary: false,\n"
                "    extraPassC: @[],\n"
                "    extraPassL: @[],\n"
                "    targetOs: soAny,\n"
                "    selfInterposes: false,\n"
                '    group: "",\n'
                '    singleReason: "")'
            )
            # Appended as the table's last row, whatever the current last
            # row's fields are (Test-Binary-Grouping M2 added two).
            table_end = declarations.find(
                "\n]\n", declarations.find("const reprobuildTestSpecs")
            )
            self.assertGreater(table_end, 0)
            (work / "repro_tests.nim").write_text(
                declarations[:table_end] + ",\n" + row + declarations[table_end:],
                encoding="utf-8",
            )
            # Refresh ONLY the case-count baseline, which is what a
            # contributor who knows about the pre-existing gate would do. The
            # entry-set artifact is the one under test and is left stale.
            counts = subprocess.run(
                [
                    sys.executable,
                    "scripts/reprobuild_suite_inventory.py",
                    "--write-static-case-counts",
                ],
                cwd=str(work),
                capture_output=True,
                text=True,
                env=self.env,
            )
            self.assertEqual(
                counts.returncode, 0, counts.stdout + counts.stderr
            )
            self.git(work, "add", "-A")
            self.git(work, "commit", "-m", "enrol a source, forget the entry set")

            stale = self.git(work, "push", "origin", "main", check=False)
            transcript = stale.stdout + stale.stderr
            self.assertNotEqual(
                stale.returncode,
                0,
                "a source missing from the tracked entry set must refuse the "
                "push:\n" + transcript,
            )
            self.assertIn(added, transcript)
            self.assertIn(
                inventory.SOURCE_INVENTORY_REGENERATE_COMMAND,
                transcript,
                "the refusal must name the exact regeneration command, and it "
                "must be one that works without a build.",
            )
            self.assertEqual(
                self.head_of(remote, "refs/heads/main"),
                published,
                "the remote advanced despite the refusal",
            )

            self.regenerate(work)
            self.git(work, "commit", "-am", "record the enrolled source")

            # The entry set is current now, and the push is still refused: the
            # `ct test` addressability ledger never measured the new source.
            # This is the failure that used to surface only in the surface-
            # driven integration test, at the next unrelated change.
            unmeasured = self.git(work, "push", "origin", "main", check=False)
            transcript = unmeasured.stdout + unmeasured.stderr
            self.assertNotEqual(
                unmeasured.returncode,
                0,
                "a source the addressability ledger never measured must "
                "refuse the push:\n" + transcript,
            )
            self.assertIn("never measured", transcript)
            self.assertIn(added, transcript)
            self.assertNotIn(
                inventory.SOURCE_INVENTORY_REGENERATE_COMMAND, transcript
            )
            self.assertEqual(
                self.head_of(remote, "refs/heads/main"),
                published,
                "the remote advanced despite the refusal",
            )

            self.refresh_ledger(work)
            self.git(work, "commit", "-am", "measure the enrolled source")

            fresh = self.git(work, "push", "origin", "main", check=False)
            self.assertEqual(
                fresh.returncode,
                0,
                "a regenerated entry set must push:\n"
                + fresh.stdout
                + fresh.stderr,
            )
            self.assertEqual(
                self.head_of(remote, "refs/heads/main"),
                self.head_of(work, "HEAD"),
            )

    def test_a_removed_test_source_is_refused_in_the_dangerous_direction(self):
        """A source LEAVING the suite must be refused too, and named as a loss.

        The gain direction is a contributor who forgot to regenerate. The loss
        direction is coverage leaving, and it is the one a summary statistic
        hides: an artifact that still lists a source the tree no longer
        declares reads exactly like a healthy one until someone counts.

        No build, no push machinery: this is the checker's own verdict, so it
        can state the direction rather than merely the failure.
        """
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            recorded = self.populate(root)
            victim = next(
                source
                for source, (language, _) in sorted(recorded.items())
                if language == "nim"
            )
            declarations = (root / "repro_tests.nim").read_text(
                encoding="utf-8"
            )
            row = re.search(
                r"(?ms)^  TestSpec\(\n    source: "
                + re.escape(f'"{victim}"')
                + r",\n.*?\),\n",
                declarations,
            )
            self.assertIsNotNone(
                row, f"no TestSpec row for {victim} to withdraw"
            )
            (root / "repro_tests.nim").write_text(
                declarations[: row.start()] + declarations[row.end():],
                encoding="utf-8",
            )
            result = subprocess.run(
                [
                    sys.executable,
                    "scripts/reprobuild_suite_inventory.py",
                    "--check-inventory",
                ],
                cwd=str(root),
                capture_output=True,
                text=True,
                env=self.env,
            )
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("RECORDED BUT NO LONGER DECLARED", result.stderr)
        self.assertIn(victim, result.stderr)

    def test_the_gate_is_wired_where_contributors_and_ci_will_run_it(self):
        """The hook body is only a gate if something installs and runs it.

        Asserted textually, next to the behavioural test above, so the two
        cannot drift apart: the previous incarnation of this gate was
        correct and simply never reached.
        """
        script = REPO_ROOT / self.GATE_SCRIPT
        self.assertTrue(script.is_file(), f"missing {self.GATE_SCRIPT}")
        self.assertTrue(
            os.access(script, os.X_OK),
            f"{self.GATE_SCRIPT} must be executable; a hook cannot run it "
            "otherwise",
        )

        flake = (REPO_ROOT / "flake.nix").read_text(encoding="utf-8")
        self.assertIsNotNone(
            re.search(
                r"hooks\.suite-case-counts\s*=.*?"
                r"stages\s*=\s*\[\s*\"pre-push\"\s*\].*?"
                + re.escape(str(self.GATE_SCRIPT)),
                flake,
                re.S,
            ),
            "flake.nix must declare the suite case-count hook at the "
            "pre-push stage and point it at "
            f"{self.GATE_SCRIPT}; without that the dev shell installs no "
            "push-time gate and a stale baseline reaches the branch again.",
        )

        ci = (REPO_ROOT / ".github/workflows/ci.yml").read_text(
            encoding="utf-8"
        )
        self.assertIn(
            str(self.GATE_SCRIPT),
            ci,
            "CI must run the gate too; a hook is bypassable with "
            "--no-verify, so it cannot be the only line of defence.",
        )

        # The uncancellable hosted job. `ci.yml` supersedes its own branch
        # runs, so on a busy day it is cancelled before it reaches a verdict;
        # this is the copy that always answers, and the entry-set check gets
        # its reach for free by living in the same script.
        standalone = (
            REPO_ROOT / ".github/workflows/suite-case-counts.yml"
        ).read_text(encoding="utf-8")
        self.assertIn(str(self.GATE_SCRIPT), standalone)

        # Both checks, in the one script every caller above invokes. Asserted
        # by FLAG rather than by prose: a rename that dropped one of them
        # would leave every wiring assertion above still passing while half
        # the gate silently stopped running.
        gate = script.read_text(encoding="utf-8")
        for flag in ("--check-static-case-counts", "--check-inventory"):
            self.assertIn(
                flag,
                gate,
                f"{self.GATE_SCRIPT} must run {flag}; it is the single place "
                "the hook, both workflows and `just lint` all reach.",
            )

        # …and in `just lint`, which is the surface a contributor runs by
        # hand and the one CI's lint job ends with.
        justfile = (REPO_ROOT / "Justfile").read_text(encoding="utf-8")
        for flag in ("--check-static-case-counts", "--check-inventory"):
            self.assertIn(flag, justfile)

    def test_the_gate_needs_nothing_built(self):
        """It must stay a source scan, or it stops being hook-affordable.

        Run it against a tree containing only the sources and the scripts --
        no `build/`, no test binaries, no compiler output of any kind. If
        this ever starts needing a build, the hook becomes a multi-minute
        tax and the next contributor disables it.

        This covers BOTH checks the script now runs. The entry-set check is
        the one with something to prove here: the artifact it guards used to
        be a slice of a document that could only be produced from a complete
        build, and the whole point of carving it out was that the slice does
        not need one. Asserting each check's own success line, rather than
        just the exit status, is what makes a check that silently stopped
        running distinguishable from one that passed.
        """
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            self.populate(root)
            self.assertFalse((root / "build").exists())
            result = subprocess.run(
                ["bash", str(self.GATE_SCRIPT), str(root)],
                cwd=str(root),
                capture_output=True,
                text=True,
                env=self.env,
            )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("as recorded", result.stdout)
        self.assertIn(
            str(inventory.STATIC_CASE_COUNTS_PATH), result.stdout
        )
        self.assertIn(str(inventory.SOURCE_INVENTORY_PATH), result.stdout)
        # The addressability ledger's check, which reads the ledger, the
        # inventory and the markdown and runs no `ct-test`.
        self.assertIn(
            f"{self.LEDGER_FILES[0]}: current with "
            f"{inventory.SOURCE_INVENTORY_PATH}",
            result.stdout,
        )


class SourceInventoryArtifactTests(unittest.TestCase):
    """The carved-out build-free half, and the line it was carved along.

    `benchmarks/reports/reprobuild-suite-m0-inventory.json` went stale six
    times. Every one was an entry-set change, and every one was invisible to
    every gate, because the only artifact recording the entry set could not be
    regenerated without a complete build of ~1,450 test binaries.

    The fix is a split, not another check on the same file: everything the
    inventory records that is a pure function of source text now lives in
    `SOURCE_INVENTORY_PATH`, which a contributor regenerates in a working tree
    in the time the case-count baseline takes.

    This class holds the split itself -- what is on each side of it, that the
    cheap side really is cheap, and that regenerating it is deterministic.
    `SuiteCaseCountPushGateTests` proves the gate is reached; `SuiteInventory
    Tests.test_the_tracked_inventory_is_current_with_this_tree` holds the
    expensive side, from the one place that can produce it.
    """

    # The fields whose values a BUILT BINARY reports, or that describe the
    # state of the build tree. Naming them here, rather than only naming the
    # ones that are admitted, is what makes the split a rule instead of a
    # habit: adding any of these to the projection would silently reintroduce
    # the build dependency the carve-out exists to remove, and the artifact
    # would go quietly back to being unregenerable.
    # One scan shared by every test that only needs to READ the result. The
    # scan tokenizes ~1,450 Nim sources twice over and costs about two
    # minutes, so paying for it once per test would make this class the
    # slowest thing in the suite for no added evidence.
    #
    # `test_regeneration_is_a_pure_function_of_the_tree` deliberately does NOT
    # use it: proving determinism requires two genuinely independent scans,
    # and a memo would turn that test into a tautology.
    _SOURCE_INVENTORY = None

    @classmethod
    def source_inventory(cls):
        if cls._SOURCE_INVENTORY is None:
            cls._SOURCE_INVENTORY = inventory.source_inventory(REPO_ROOT)
        return cls._SOURCE_INVENTORY

    BUILD_DERIVED_ENTRY_FIELDS = (
        "sourceCaseCount",
        "countSource",
        "catalogSuiteCount",
        "catalogCases",
        "sourceNewerThanBinary",
        "sourceMtime",
        "binaryMtime",
        "staleBySeconds",
        "quarantineReason",
    )

    def test_the_projection_admits_nothing_a_build_produces(self):
        self.assertEqual(
            set(inventory.SOURCE_INVENTORY_ENTRY_FIELDS)
            & set(self.BUILD_DERIVED_ENTRY_FIELDS),
            set(),
        )
        # The group total is the sum of a build-derived field, so it is out
        # too -- while the group MEMBERSHIP, which is not, stays in.
        self.assertNotIn(
            "sourceCaseCount", inventory.SOURCE_INVENTORY_GROUP_FIELDS
        )
        self.assertIn("sources", inventory.SOURCE_INVENTORY_GROUP_FIELDS)
        # `sourceCases` sums the catalog; the rest of the structural facts
        # count entries and classifications, which are source facts.
        self.assertNotIn(
            "sourceCases", inventory.SOURCE_INVENTORY_STRUCTURAL_FACTS
        )

        document = json.loads(
            (REPO_ROOT / inventory.SOURCE_INVENTORY_PATH).read_text(
                encoding="utf-8"
            )
        )
        self.assertTrue(document["tests"])
        for entry in document["tests"]:
            self.assertEqual(
                sorted(entry), sorted(inventory.SOURCE_INVENTORY_ENTRY_FIELDS)
            )
        for group in document["pureUnitConsolidationCandidates"]:
            self.assertEqual(
                sorted(group), sorted(inventory.SOURCE_INVENTORY_GROUP_FIELDS)
            )
        # Not merely absent from the entries: absent from the whole file. A
        # `du` figure or a nix store path in a tracked artifact rewrites it on
        # every host, which is the defect that makes a file unreviewable.
        for absent in ("footprint", "metadata", "timing", "catalogEnumeration"):
            self.assertNotIn(absent, document)

    def test_the_tracked_artifact_matches_the_tree_entry_for_entry(self):
        """The same question `--check-inventory` asks, asked in-process.

        Here as well as in the shell gate because a failure here names the
        offending source in a Python traceback a contributor can read, and
        because a check that exists only as a subprocess invocation cannot be
        debugged from the suite that is supposed to own it.
        """
        drift = inventory.source_inventory_drift(
            inventory.load_source_inventory(REPO_ROOT),
            self.source_inventory(),
        )
        self.assertTrue(
            drift["clean"],
            "\n" + inventory.format_source_inventory_drift(drift),
        )

    def test_regeneration_is_a_pure_function_of_the_tree(self):
        """Byte-identical, twice, and identical to what is checked in.

        A writer that embedded a timestamp, a `du`, an absolute path or an
        unordered dict would produce a diff on every regeneration, and a
        tracked file that always differs is one nobody reads -- which is
        exactly how the document this was carved out of stopped being read.
        """
        first = inventory.render_source_inventory(self.source_inventory())
        second = inventory.render_source_inventory(
            inventory.source_inventory(REPO_ROOT)
        )
        self.assertEqual(first, second)
        self.assertEqual(
            first,
            (REPO_ROOT / inventory.SOURCE_INVENTORY_PATH).read_text(
                encoding="utf-8"
            ),
        )

    def test_the_projection_is_idempotent(self):
        """Projecting a projection changes nothing.

        Load-bearing, not tidiness: the checker compares the projection of a
        FULL inventory against the projection of the TRACKED half, and reads
        the tracked half back through the same function that wrote it. If the
        two shapes projected differently, the gate would compare a document
        against a differently-shaped copy of itself and report drift that is
        not there -- or, worse, miss drift that is.
        """
        once = self.source_inventory()
        self.assertEqual(inventory.inventory_source_projection(once), once)

    def test_a_missing_field_is_an_error_and_not_a_default(self):
        """A truncated artifact must fail, not compare equal to nothing.

        `sum_field` earned this rule the hard way for the inventory's numeric
        fields; the same reasoning applies to a document that has never heard
        of a property. Filling in a default would make an artifact written by
        an older revision of this script -- or a hand-edited one -- pass a
        check it has no answer for.
        """
        document = json.loads(
            (REPO_ROOT / inventory.SOURCE_INVENTORY_PATH).read_text(
                encoding="utf-8"
            )
        )
        truncated = copy.deepcopy(document)
        del truncated["tests"][0]["class"]
        with self.assertRaises(inventory.InventoryProjectionError) as raised:
            inventory.inventory_source_projection(truncated)
        self.assertIn("class", str(raised.exception))

        without_section = copy.deepcopy(document)
        del without_section["observedStructuralFacts"]
        with self.assertRaises(inventory.InventoryProjectionError):
            inventory.inventory_source_projection(without_section)

    def test_the_regeneration_command_the_failure_prints_is_the_real_one(self):
        """The command in the message must be the command that works.

        A refusal naming a command that does not exist is worse than a
        refusal naming none: it costs the contributor the time to find out.
        """
        self.assertIn(
            "--write-inventory-sources",
            inventory.SOURCE_INVENTORY_REGENERATE_COMMAND,
        )
        parsed = inventory.parse_args(["--write-inventory-sources"])
        self.assertTrue(parsed.write_inventory_sources)
        self.assertTrue(inventory.parse_args(["--check-inventory"]).check_inventory)


class SuiteArtifactActionCompositionTests(unittest.TestCase):
    """Two action flags, two actions -- not the first one and a green exit.

    `main` used to be a chain of `if` arms each ending in `return 0`. That is
    the right shape for mutually exclusive SUBCOMMANDS and the wrong one for
    independent ACTIONS, and these are independent actions: every campaign
    brief in this repository tells an agent to run

        reprobuild_suite_inventory.py --write-static-case-counts \\
                                      --write-inventory-sources

    and under the chain of arms that regenerated the TSV, returned 0, and
    never reached the inventory writer. The second artifact stayed stale, the
    run reported success, and the next `--check-inventory` went red
    immediately after somebody had truthfully reported "regenerated, exit 0".
    Recorded as `reprobuild-pm/issues/2026-10-09-generate-test-edges-accepts-
    any-flag-and-reports-success.md`.

    What is settled here, and what each case below pins:

      * every requested action runs (case 1);
      * the order they RUN in is fixed by `SUITE_ARTIFACT_ACTIONS` and does
        not depend on the order they were TYPED (case 2) -- writes before
        checks, so that a write-then-check invocation is coherent rather than
        a race against argv;
      * a failing check does not stop the actions behind it, and the process
        status is the worst any action returned (case 3);
      * and the table cannot fall behind the parser, because a seventh action
        flag that nobody composed would fail case 4 rather than silently
        becoming unreachable.

    Real trees throughout, built by `write_synthetic_test_tree`: both writers
    are pure functions of the source tree plus `repro_tests.nim`, so a
    two-file tree exercises the real scan in under a second.
    """

    def scratch(self):
        root = Path(tempfile.mkdtemp(prefix="suite-artifact-actions-"))
        self.addCleanup(shutil.rmtree, root, ignore_errors=True)
        return root

    def tree(self):
        """A tree both writers can run against, with BOTH artifacts stale.

        Stale rather than absent on purpose: the failure this guards against
        is a writer that never ran, and a pre-existing wrong file makes that
        read as "stale" instead of as a missing-file exception somewhere
        downstream.
        """
        root = self.scratch()
        write_synthetic_test_tree(
            root,
            declared=["tests/unit/t_enrolled.nim"],
            present=["tests/unit/t_enrolled.nim"],
        )
        for path, stale in (
            (inventory.STATIC_CASE_COUNTS_PATH, "# stale\n"),
            (inventory.SOURCE_INVENTORY_PATH, "{}\n"),
        ):
            (root / path).parent.mkdir(parents=True, exist_ok=True)
            (root / path).write_text(stale, encoding="utf-8")
        return root

    def run_main(self, *argv):
        """`main` in-process, with its reporting captured rather than lost.

        Captured because the output IS part of what is being checked: an
        action that runs says so, and "both ran" is read off the two
        messages as well as off the two files.
        """
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            status = inventory.main(list(argv))
        return status, out.getvalue(), err.getvalue()

    def assert_both_artifacts_are_current(self, root, status, out):
        expected_counts = inventory.render_static_case_counts(
            inventory.static_case_counts(root)
        )
        expected_sources = inventory.render_source_inventory(
            inventory.source_inventory(root)
        )
        counts_path = root / inventory.STATIC_CASE_COUNTS_PATH
        sources_path = root / inventory.SOURCE_INVENTORY_PATH
        self.assertEqual(status, 0, out)
        self.assertEqual(
            counts_path.read_text(encoding="utf-8"),
            expected_counts,
            f"{inventory.STATIC_CASE_COUNTS_PATH} was not regenerated.",
        )
        self.assertEqual(
            sources_path.read_text(encoding="utf-8"),
            expected_sources,
            f"{inventory.SOURCE_INVENTORY_PATH} was left STALE by a run that "
            "was asked to regenerate it and exited 0. Both --write-* flags "
            "were given; only the first one was honoured, which is the "
            "defect this case exists for.",
        )
        self.assertIn(str(inventory.STATIC_CASE_COUNTS_PATH), out)
        self.assertIn(str(inventory.SOURCE_INVENTORY_PATH), out)

    def test_both_write_flags_regenerate_both_artifacts(self):
        """The invocation every brief uses, and the one that was broken."""
        root = self.tree()
        status, out, _ = self.run_main(
            "--repo-root", str(root),
            "--write-static-case-counts",
            "--write-inventory-sources",
        )
        self.assert_both_artifacts_are_current(root, status, out)

    def test_the_typing_order_does_not_decide_which_actions_run(self):
        """Same two artifacts with the flags typed the other way round.

        Paired with the case above deliberately. A `main` that honoured only
        the LAST arm instead of the first would satisfy that one and fail
        this one, and a reader of either case alone could not tell the
        difference between "both ran" and "argv happened to be in the lucky
        order".
        """
        root = self.tree()
        status, out, _ = self.run_main(
            "--repo-root", str(root),
            "--write-inventory-sources",
            "--write-static-case-counts",
        )
        self.assert_both_artifacts_are_current(root, status, out)

    def test_a_failing_check_does_not_suppress_the_actions_beside_it(self):
        """Three checks, the middle one red: all three report, status 1.

        A composition that stopped at the first non-zero would hide every
        later gate behind whichever one went red first -- so a contributor
        fixing a drift would discover the next one only on the next run. The
        passing checks still have to print, or "it ran" is unverifiable.

        The failing check is deliberately in the MIDDLE of the table order
        (`--check-static-case-counts`, then `--check-inventory`, then
        `--check-declared-sources`). With only a trailing failure, a `break`
        on the first non-zero is indistinguishable from running everything:
        the one action it would skip is one nobody asked about. The check
        behind the red one is what makes "does not stop the rest" an
        observation rather than a restatement of the table order.

        `--check-inventory` is the failing one, and it fails for a reason
        that cannot be mistaken for a flaky tree: the artifact it guards does
        not exist in this root at all.
        """
        root = self.scratch()
        write_synthetic_test_tree(
            root,
            declared=["tests/unit/t_enrolled.nim"],
            present=["tests/unit/t_enrolled.nim"],
        )
        inventory.write_static_case_counts(root)
        self.assertFalse((root / inventory.SOURCE_INVENTORY_PATH).exists())

        result = subprocess.run(
            [
                sys.executable,
                str(MODULE_PATH),
                "--repo-root",
                str(root),
                "--check-declared-sources",
                "--check-inventory",
                "--check-static-case-counts",
            ],
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn(
            "as recorded",
            result.stdout,
            "--check-static-case-counts produced no verdict; a failing "
            "sibling check must not stop it running.",
        )
        self.assertIn(
            str(inventory.SOURCE_INVENTORY_PATH),
            result.stderr,
            "--check-inventory produced no verdict.",
        )
        self.assertIn(
            "declared test sources:",
            result.stdout,
            "--check-declared-sources produced no verdict. It runs AFTER "
            "the failing --check-inventory in SUITE_ARTIFACT_ACTIONS, so a "
            "composition that stops at the first red swallows it -- and the "
            "exit status looks identical, which is why this case watches "
            "the verdicts and not only the status.",
        )

    def test_the_action_table_covers_the_action_flags_the_parser_declares(self):
        """The table and the parser, derived from the module, must agree.

        This is the part that keeps the fix from being a one-off. Both sides
        are read out of the module rather than listed here: the parser side
        is every boolean `--write-*` / `--check-*` destination `parse_args`
        declares, the table side is `SUITE_ARTIFACT_ACTIONS`. Adding a
        seventh action flag without composing it turns this red, instead of
        producing a flag that parses, prints nothing and is never reached.
        """
        declared = {
            name
            for name, value in vars(inventory.parse_args([])).items()
            if name.startswith(("write_", "check_")) and isinstance(value, bool)
        }
        self.assertEqual(
            declared,
            set(inventory.SUITE_ARTIFACT_ACTIONS),
            "every boolean --write-*/--check-* flag the parser declares must "
            "appear in SUITE_ARTIFACT_ACTIONS, and nothing else may.",
        )
        # The order is a documented property, not an accident of dict
        # construction: writes first, so --write-X --check-X is coherent.
        order = list(inventory.SUITE_ARTIFACT_ACTIONS)
        writes = [name for name in order if name.startswith("write_")]
        checks = [name for name in order if name.startswith("check_")]
        self.assertEqual(order, writes + checks)
        self.assertTrue(writes and checks)


class CatalogCurrencyProjectionTests(unittest.TestCase):
    """Pure catalog documents exercise the real normalization boundary.

    These fixtures are inputs to the document comparison, not fake binaries:
    real binary enumeration and exact case identities are checked separately
    by the built-tree gates. The assertions here pin both transformation
    directions and reject the exemptions that could otherwise hide lost cases.
    """

    CASES = {
        "gated.nim": {"linux": {"linux::one", "linux::two"}, "darwin": {"darwin::one"}},
        "macos.nim": {"linux": set(), "darwin": {"macos::one"}},
    }
    QUARANTINES = {"linux": {"macos.nim": "no-protocol-support"}, "darwin": {}}

    def document(self, os_name):
        linux = os_name == "linux"
        tests = [
            {"source": "common.nim", "sourceCaseCount": 3, "countSource": "catalog"},
            {"source": "gated.nim", "sourceCaseCount": 4 if linux else 3, "countSource": "catalog"},
            {"source": "macos.nim", "sourceCaseCount": 0 if linux else 1,
             "countSource": "quarantined" if linux else "catalog"},
        ]
        return {
            "metadata": {"catalogHost": {"os": os_name, "cpu": "x86_64" if linux else "arm64"}},
            "static": {"sourceCaseCount": sum(x["sourceCaseCount"] for x in tests)},
            "catalogEnumeration": {"countSourceCounts": {"catalog": 2, "quarantined": 1} if linux else {"catalog": 3}, "quarantine": [
                {"source": source, "reason": reason}
                for source, reason in self.QUARANTINES[os_name].items()
            ]},
            "tests": tests,
        }

    def projection(self, document):
        return inventory.catalog_currency_projection(document, self.CASES, self.QUARANTINES)

    def test_platform_counts_normalize_to_the_exact_common_cases(self):
        self.assertEqual(self.projection(self.document("linux")), {
            "common.nim": ("catalog", 3), "gated.nim": ("catalog", 2),
            "macos.nim": ("catalog", 0),
        })
        self.assertEqual(self.projection(self.document("linux")), self.projection(self.document("darwin")))

    def test_offsetting_count_losses_do_not_hide_in_the_total(self):
        original = self.document("darwin")
        damaged = copy.deepcopy(original)
        damaged["tests"][0]["sourceCaseCount"] += 1
        damaged["tests"][1]["sourceCaseCount"] -= 1
        self.assertNotEqual(self.projection(original), self.projection(damaged))

    def test_a_platform_gated_source_retains_its_common_case_guard(self):
        original = self.document("darwin")
        damaged = copy.deepcopy(original)
        damaged["tests"][1]["sourceCaseCount"] -= 1
        damaged["static"]["sourceCaseCount"] -= 1
        self.assertNotEqual(self.projection(original), self.projection(damaged))

    def test_a_count_below_the_named_platform_cases_is_refused(self):
        damaged = self.document("linux")
        damaged["tests"][1]["sourceCaseCount"] = 1
        damaged["static"]["sourceCaseCount"] -= 3
        with self.assertRaisesRegex(ValueError, "lacks pinned linux cases"):
            self.projection(damaged)

    def test_unexpected_quarantine_cannot_be_normalized_away(self):
        damaged = self.document("darwin")
        damaged["catalogEnumeration"]["quarantine"].append({
            "source": "gated.nim", "reason": "no-protocol-support"
        })
        with self.assertRaisesRegex(ValueError, "pinned membership"):
            self.projection(damaged)

    def test_known_quarantine_cannot_contribute_cases(self):
        damaged = self.document("linux")
        damaged["tests"][2]["sourceCaseCount"] = 1
        with self.assertRaisesRegex(ValueError, "quarantined source contributes cases"):
            self.projection(damaged)

    def test_missing_or_unknown_host_never_becomes_a_skip(self):
        for host in (None, {}, {"os": "darwin"}, {"os": "linux", "cpu": "arm64"}):
            damaged = self.document("darwin")
            damaged["metadata"]["catalogHost"] = host
            with self.subTest(host=host), self.assertRaises(ValueError):
                self.projection(damaged)

    def test_other_count_provenance_still_has_to_agree(self):
        original = self.document("darwin")
        damaged = copy.deepcopy(original)
        damaged["tests"][0]["countSource"] = "missing-binary"
        damaged["catalogEnumeration"]["countSourceCounts"] = {"catalog": 2, "missing-binary": 1}
        self.assertNotEqual(self.projection(original), self.projection(damaged))

    def test_published_provenance_census_must_count_the_entries(self):
        damaged = self.document("darwin")
        damaged["catalogEnumeration"]["countSourceCounts"]["catalog"] += 1
        with self.assertRaisesRegex(ValueError, "does not count its entries"):
            self.projection(damaged)

    def test_published_total_must_sum_the_binary_counts(self):
        damaged = self.document("darwin")
        damaged["static"]["sourceCaseCount"] += 1
        with self.assertRaisesRegex(ValueError, "does not sum its entries"):
            self.projection(damaged)


class SuiteInventoryTests(unittest.TestCase):
    def assert_nim_case_counter_lexes_declarations_not_fixture_text(self):
        source = r'''
import std/unittest

# test "line comment":
#[ test "block comment":
   #[ test "nested block comment": ]#
]#
const ordinary = "test \"escaped quote fixture\":"
const raw = r"test ""raw fixture"":"
const triple = """
test "generated Nim fixture":
  check false
test -n "$shell_fixture"
"""
const rawTriple = r"""
test "raw generated fixture":
  check false
"""
const generalized = fmt"""
test "interpolated generated fixture {value}":
  check false
"""

proc testHelper() = discard
testHelper()
testCase "false identifier prefix":
  discard
contest "false identifier suffix":
  discard
test = "assignment is not a declaration":
  discard
object.test "qualified call is not a declaration":
  discard
let invalid =
  test "continued expression is not a declaration":
    discard
let invalidWordOperator = condition and
  test "word-operator continuation is not a declaration":
    discard
call(
  test "nested call is not a declaration":
    discard
)

suite "real suite":
  test "literal":
    check true
  test "escaped quote: \"":
    check true
  test "multiline " &
       "concatenation":
    check true
  test dynamicName(value):
    check true
  test buildName(
      nestedCall(1, {"colon": otherCall(2, @[3, 4])}),
      suffix = "value"
    ):
    check true
  test
    nameFrom(
      "expression on the following line"
    ):
    check true
  test r"raw declaration name":
    check true
  test """triple declaration name""":
    check true
  test fmt"generalized {value} name":
    check true
  test "same-line body": check true
  t_e_s_t "style-insensitive identifier":
    check true
  `test` "quoted identifier":
    check true
  test condition and
       otherCondition:
    check true

test "symbolic operator cannot end a name" &:
  check false
test "word operator cannot end a name" and:
  check false
test "missing body":
test "missing colon"
test "real after truncation":
  check true
test "unbalanced name at EOF" & (
'''
        counted = inventory.count_nim_cases(source)
        self.assertEqual(counted["suiteCount"], 1)
        self.assertEqual(counted["caseCount"], 14)
        self.assertEqual(counted["suites"], ["real suite"])

    def run_nim_fixture(
        self,
        source: str,
        *,
        command: str = "c",
        run: bool = False,
        companions: dict[str, str] | None = None,
    ) -> subprocess.CompletedProcess:
        nim = subprocess.check_output(
            ["bash", "-c", "command -v nim"], text=True
        ).strip()
        with tempfile.TemporaryDirectory(prefix="repro-m0-nim-parser-") as tmp:
            root = Path(tmp)
            source_path = root / "fixture.nim"
            source_path.write_text(source, encoding="utf-8")
            for name, content in (companions or {}).items():
                (root / name).write_text(content, encoding="utf-8")
            args = [
                nim,
                command,
                "--colors:off",
                "--hints:off",
                "--verbosity:0",
                f"--nimcache:{root / 'nimcache'}",
                f"--path:{root}",
            ]
            if run:
                args.append("-r")
            args.append(str(source_path))
            return subprocess.run(
                args,
                cwd=root,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                check=False,
            )

    def assert_nim_case_counter_accepts_compiler_backed_statement_forms(self):
        source = r'''
import std/unittest

suite "inline suite": test "inline suite case": check true
if true: test "inline conditional": check true
test "semicolon first": check true; test "semicolon second": check true
test "continued " &
     "operator name":
  check true
test ("nested " & $(1 + 1)):
  check true
'''
        compiled = self.run_nim_fixture(source, run=True)
        self.assertEqual(compiled.returncode, 0, compiled.stdout)
        self.assertEqual(compiled.stdout.count("[OK]"), 6, compiled.stdout)
        counted = inventory.count_nim_cases(source)
        self.assertEqual(counted["suiteCount"], 1)
        self.assertEqual(counted["caseCount"], 6)
        self.assertEqual(counted["suites"], ["inline suite"])

    def assert_nim_case_counter_resolves_only_imported_unittest_receivers(self):
        standard_source = r'''
import std/unittest

unittest.suite "qualified standard suite":
  unittest.test "qualified standard case":
    check true
'''
        compiled = self.run_nim_fixture(standard_source, run=True)
        self.assertEqual(compiled.returncode, 0, compiled.stdout)
        self.assertEqual(compiled.stdout.count("[OK]"), 1, compiled.stdout)
        self.assertEqual(
            inventory.count_nim_cases(standard_source),
            {
                "suiteCount": 1,
                "caseCount": 1,
                "suites": ["qualified standard suite"],
            },
        )

        alias_source = r'''
import std/unittest as unit

unit.suite "qualified alias suite":
  unit.test "qualified alias case":
    doAssert true
'''
        compiled = self.run_nim_fixture(alias_source, run=True)
        self.assertEqual(compiled.returncode, 0, compiled.stdout)
        self.assertEqual(compiled.stdout.count("[OK]"), 1, compiled.stdout)
        self.assertEqual(
            inventory.count_nim_cases(alias_source),
            {
                "suiteCount": 1,
                "caseCount": 1,
                "suites": ["qualified alias suite"],
            },
        )

        arbitrary_receiver_source = r'''
import fake_receiver as unittest

unittest.test "custom receiver, not std/unittest":
  doAssert true
'''
        compiled = self.run_nim_fixture(
            arbitrary_receiver_source,
            run=True,
            companions={
                "fake_receiver.nim": r'''
template test*(name: string; body: untyped) =
  body
''',
            },
        )
        self.assertEqual(compiled.returncode, 0, compiled.stdout)
        self.assertEqual(
            inventory.count_nim_cases(arbitrary_receiver_source)["caseCount"],
            0,
        )

    def assert_nim_case_counter_rejects_compiler_rejected_operator_endings(self):
        invalid_sources = {
            "symbolic": r'''
import std/unittest
test "incomplete name" &:
  check false
''',
            "word": r'''
import std/unittest
test "incomplete name" and:
  check false
''',
        }
        for name, source in invalid_sources.items():
            with self.subTest(name=name):
                checked = self.run_nim_fixture(source, command="check")
                self.assertNotEqual(checked.returncode, 0, checked.stdout)
                self.assertIn("Error:", checked.stdout)
                counted = inventory.count_nim_cases(source)
                self.assertEqual(counted["suiteCount"], 0)
                self.assertEqual(counted["caseCount"], 0)

    def assert_inventory_case_counts_pin_multiline_and_fixture_regressions(
        self, data
    ):
        by_source = {item["source"]: item for item in data["tests"]}

        # ``sourceCaseCount`` is now the BUILT BINARY's own case count, read
        # from ``--list-json`` (spec §3.2/§6.5). ``staticCaseCount`` retains
        # the old source-text scan alongside it. The two pin blocks below are
        # therefore separate on purpose:
        #
        #  * ``expected_static_multiline_counts`` keeps this file's original
        #    coverage of the lexer, which must not count ``test "..."`` text
        #    appearing inside triple-quoted fixture strings or comments. That
        #    property lives in ``count_nim_cases`` and is still worth pinning
        #    even though it no longer decides the inventory's number.
        #  * ``expected_catalog_multiline_counts`` pins the authoritative
        #    number for the same sources.
        #
        # Where the two disagree, the static scanner is wrong by construction
        # (it sums every ``when``/``else`` branch when only one registers, and
        # it cannot see cases declared through a wrapper template), which is
        # exactly why the binary is now the authority.
        expected_static_multiline_counts = {
            "libs/repro_cli_support/tests/test_engine_publisher_wiring.nim": 5,
            "libs/repro_profile_compile/tests/t_template_in_template_named_args.nim": 2,
            # 1, not 71: the cases are registered by a `for` loop over a
            # 71-element const seq (`for example in PopulatedExamples: test
            # "example " & example & ...`), so there is exactly one literal
            # `test` declaration in the source text.
            "libs/repro_standard_provider/tests/test_examples_layout.nim": 1,
            "tests/e2e/m72/t_integration_stow_non_destructive_over_existing.nim": 4,
            # 8, not 4: this file gained a second ``when`` branch declaring
            # the SAME four case names, and the scanner sums both branches.
            # The static number moved; the real case count did not.
            "tests/e2e/m76/t_integration_stow_byte_identical_target_is_cache_hit.nim": 8,
            "tests/e2e/m79/t_integration_shell_integration_replan_idempotent.nim": 1,
            "tests/e2e/m83/t_e2e_profile_modules.nim": 7,
        }
        for source, expected in expected_static_multiline_counts.items():
            with self.subTest(static_source=source):
                self.assertEqual(by_source[source]["staticCaseCount"], expected)

        expected_catalog_multiline_counts = {
            "libs/repro_cli_support/tests/test_engine_publisher_wiring.nim": 5,
            "libs/repro_profile_compile/tests/t_template_in_template_named_args.nim": 2,
            # 71, not the static 1: catalog-sourced. A `for` loop registers
            # one case per element of a 71-element const seq; a static
            # scanner would have to evaluate the loop to see them.
            "libs/repro_standard_provider/tests/test_examples_layout.nim": 71,
            # 1, not the static 4: catalog-sourced. Only one ``when`` branch
            # registers on this platform.
            "tests/e2e/m72/t_integration_stow_non_destructive_over_existing.nim": 1,
            # 4, unchanged in value but no longer coincidental: the static
            # scanner now says 8 for this file (two branches x four names),
            # and it was this disagreement that exposed the whole defect.
            "tests/e2e/m76/t_integration_stow_byte_identical_target_is_cache_hit.nim": 4,
            "tests/e2e/m79/t_integration_shell_integration_replan_idempotent.nim": 1,
            "tests/e2e/m83/t_e2e_profile_modules.nim": 7,
        }
        for source, expected in expected_catalog_multiline_counts.items():
            with self.subTest(catalog_source=source):
                self.assertEqual(by_source[source]["countSource"], "catalog")
                self.assertEqual(by_source[source]["sourceCaseCount"], expected)

        # The three test files added while this scanner change was in review
        # contribute five real cases. The exact-destination ref-validation
        # change contributes one more case in its existing source. Pin each
        # source independently so aggregate drift cannot be accepted by merely
        # updating the totals below.
        #
        # Every value in this block is unchanged by the move to catalog
        # counting: the binary and the scanner agree on all nine sources.
        expected_rebased_source_counts = {
            # At 4f7d8624d7 the binary and source scan agree on nine cases,
            # including compressed publication and transparent extraction.
            "libs/repro_binary_cache_client/tests/"
            "test_publish_in_process.nim": 9,
            # The 13-case catalog includes client-over-daemon precedence,
            # defaults, namespace coverage and exact restoration of an unset;
            # de93be9f adds the 14th: the caller's IN_AGENT_SHELL governs the
            # progress default, not the daemon's.
            "libs/repro_cli_support/tests/t_daemon_carried_environment.nim": 14,
            "libs/repro_resources/tests/"
            "t_attr_missing_interface_diagnostic.nim": 1,
            "libs/repro_resources/tests/t_attr_ssz_envelope_roundtrip.nim": 3,
            "libs/repro_resources/tests/t_rss_ssz_envelope_roundtrip.nim": 18,
            "tests/integration/t_d6_runner_test_timeout.nim": 3,
            "tests/integration/t_extension_type_lifted_and_consumed.nim": 1,
            "tests/integration/t_local_daemons_control_plane_m10.nim": 7,
            "tests/integration/t_pre_push_protocol_v2_ref_validation.nim": 3,
            # 9, not 8: the refusal-outranks-document regression adds
            # "a refused per-case PASS document never overturns the
            # refusal" to this file's existing suite. Counted from the
            # rebuilt binary's own `--list-json` (9) and cross-checked
            # against the static scan (9), which agree.
            "tests/integration/"
            "t_repro_test_runner_process_group_cleanup.nim": 9,
        }
        for source, expected in expected_rebased_source_counts.items():
            with self.subTest(source=source):
                self.assertEqual(by_source[source]["sourceCaseCount"], expected)

        # M2 step 2 adds exactly three new test sources. Pin each one by
        # source path, count provenance and exact case count so a new file
        # can never be absorbed silently into the aggregate totals below.
        expected_m2_step2_sources = {
            # 4, not 3: the crash-before-the-document regression adds
            # "a child that dies before writing its document still
            # reports why" to this file. Counted from the rebuilt
            # binary's `--list-json` (4); the static scan agrees (4).
            "tests/integration/"
            "t_repro_test_runner_consumes_result_document.nim": 4,
            "tests/integration/"
            "t_repro_test_runner_suiteless_case_round_trip.nim": 1,
            "tests/unit/t_declared_package_deps_from_recipe.nim": 6,
        }
        for source, expected in expected_m2_step2_sources.items():
            with self.subTest(m2_source=source):
                self.assertTrue((REPO_ROOT / source).is_file())
                self.assertIn(source, by_source)
                self.assertEqual(by_source[source]["countSource"], "catalog")
                self.assertEqual(by_source[source]["sourceCaseCount"], expected)

        # The opaque out-of-tree resource regression landed after the scanner
        # work was merged. Pin its enrollment and classification independently
        # from the aggregate totals below: changing only the totals must not be
        # enough to hide a missing or miscounted catalog entry.
        opaque_out_of_tree = by_source[
            "tests/integration/t_run_consumes_opaque_out_of_tree.nim"
        ]
        self.assertEqual(opaque_out_of_tree["language"], "nim")
        self.assertEqual(opaque_out_of_tree["sourceSuiteCount"], 1)
        self.assertEqual(opaque_out_of_tree["sourceCaseCount"], 1)
        self.assertEqual(opaque_out_of_tree["class"], "integration")

        # These files generate test programs at runtime. Their declarations
        # inside triple-quoted fixture strings are not cases in the host file.
        self.assertEqual(
            by_source[
                "tests/integration/t_repro_test_runner_aggregate_exit_code.nim"
            ]["sourceCaseCount"],
            2,
        )
        self.assertEqual(
            by_source[
                "tests/integration/t_repro_test_runner_parallel_n_workers.nim"
            ]["sourceCaseCount"],
            2,
        )
        macho = REPO_ROOT / "tests/integration/t_macho_runtime_audit.nim"
        self.assertEqual(
            len(
                re.findall(
                    r"(?m)^\s*test\s",
                    macho.read_text(encoding="utf-8"),
                )
            ),
            # 55, not 53: two cases reject an LC_RPATH outside the package
            # closure, so the host file's own count is 20.
            55,
        )
        self.assertEqual(
            by_source[macho.relative_to(REPO_ROOT).as_posix()]["sourceCaseCount"],
            20,
        )

        nim_specs, python_specs = inventory.parse_repro_tests(REPO_ROOT)
        graph_sources = {spec.source for spec in nim_specs}
        graph_binaries = {spec.binary for spec in nim_specs}

        # Enrollment pins for sources that reached the tree without exact
        # inventory coverage: the ten-case workspace branch-fork integration
        # test (present in the generated graph but unpinned) and five
        # from-source recipe tests that were on disk but missing from the
        # generated graph entirely. Pin each by exact source path, exact
        # generated binary path, generated-graph membership, language, suite
        # count, per-source case count, and classification. Deleting an
        # enrollment, substituting a different source for it, or drifting a
        # per-source case count therefore fails this gate on its own, without
        # relying on the aggregate totals below.
        expected_enrollments = {
            "recipes/packages/source/dejavu-fonts/"
            "test_dejavu_fonts_source.nim": {
                "binary": "build/test-bin/test_dejavu_fonts_source",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 1,
                "class": "pure unit",
            },
            "recipes/packages/source/font-util/"
            "test_font_util_source.nim": {
                "binary": "build/test-bin/test_font_util_source",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 1,
                "class": "pure unit",
            },
            "recipes/packages/source/libpciaccess/"
            "test_libpciaccess_source.nim": {
                "binary": "build/test-bin/test_libpciaccess_source",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 1,
                "class": "pure unit",
            },
            "recipes/packages/source/util-macros/"
            "test_util_macros_source.nim": {
                "binary": "build/test-bin/test_util_macros_source",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 1,
                "class": "pure unit",
            },
            "recipes/packages/source/xorg-server/"
            "test_xorg_server_source.nim": {
                "binary": "build/test-bin/test_xorg_server_source",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 2,
                "class": "pure unit",
            },
            # 10 -> 14. The workspace-CLI verb split (`0b9205f7`) added four
            # cases to this file — `t_workspace_new_derives_branch_from_`
            # `basename`, `t_branch_refuses_destination_inside_workspace`,
            # `t_workspace_new_existing_branch_checks_out` and
            # `t_workspace_new_requires_a_destination_path` — and the pin was
            # not moved. It kept passing anyway, because the binary in
            # `build/test-bin/` was never rebuilt after that edit and went on
            # reporting the ten cases it was compiled from. A count read from
            # a stale artifact agrees with a stale pin indefinitely, which is
            # the one way this file's per-source pins can fail silently. The
            # binary is rebuilt and the source's static scan independently
            # reads 14, so the two surfaces now agree.
            "tests/integration/"
            "t_branch_forks_new_workspace_on_feature_branch.nim": {
                "binary": "build/test-bin/"
                "t_branch_forks_new_workspace_on_feature_branch",
                "language": "nim",
                "sourceSuiteCount": 1,
                # 14 -> 16. The source declares sixteen cases and has for some
                # time; the pin was simply not moved with it. Recomputed from
                # the tree, and the independent static scan behind
                # `scripts/reprobuild-suite-static-case-counts.tsv` agrees
                # (16), which is the second opinion this pin exists to have.
                # The two added cases are unconditional — no platform gate —
                # so they move Linux and Darwin alike and the exact delta
                # asserted further down is untouched.
                #
                # This sat behind the catalog-delta assertion, which runs
                # first in the same test and was itself failing, so the suite
                # never reached this line to report it. Exactly the shape the
                # comment at the M19b entry below warns about: a stale pin
                # hiding until something ahead of it stops failing.
                "sourceCaseCount": 16,
                "class": "integration",
            },
            "recipes/packages/source/grub/test_grub_source.nim": {
                "binary": "build/test-bin/test_grub_source",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 2,
                "class": "pure unit",
            },
            "libs/repro_cli_support/tests/"
            "t_lock_publish_push_race_classification.nim": {
                "binary": "build/test-bin/"
                "t_lock_publish_push_race_classification",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 7,
                "class": "pure unit",
            },
            # RA-32 — the lock record's repo component is ONE path
            # component; a record written before that rule is REFUSED and
            # reported by the publisher, never relocated by it, and repaired
            # only by the explicit ``repro workspace migrate-locks`` verb.
            # Drives the real ``GitCheckoutLockStore``,
            # ``CommittedFileLockStore`` and ``SeparateBranchLockStore``
            # against real ``git`` checkouts, so it classifies as integration
            # rather than pure unit despite living beside the pure-unit
            # classifier test above.
            "libs/repro_cli_support/tests/"
            "t_lock_record_repo_component_is_one_path_segment.nim": {
                "binary": "build/test-bin/"
                "t_lock_record_repo_component_is_one_path_segment",
                "language": "nim",
                "sourceSuiteCount": 2,
                "sourceCaseCount": 17,
                "class": "integration",
            },
            # The `repro infra apply` hung-lock-owner gate. Spawns a real
            # child process that holds the apply lock, so it classifies as
            # integration rather than pure unit.
            "tests/unit/t_infra_apply_lock_hung_owner.nim": {
                "binary": "build/test-bin/t_infra_apply_lock_hung_owner",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 5,
                "class": "integration",
            },
            "tests/integration/"
            "t_is_published_accepts_any_remote_name.nim": {
                "binary": "build/test-bin/"
                "t_is_published_accepts_any_remote_name",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 1,
                "class": "integration",
            },
            "libs/repro_interface_artifacts/tests/"
            "t_windows_dynlib_staging.nim": {
                "binary": "build/test-bin/t_windows_dynlib_staging",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 4,
                "class": "platform/destructive",
            },
            # The daemon accept-loop survival gate. Starts a real daemon
            # process and drives it over a real unix socket, so it
            # classifies as integration rather than pure unit.
            "tests/integration/"
            "t_daemon_accept_loop_survives_probe.nim": {
                "binary": "build/test-bin/"
                "t_daemon_accept_loop_survives_probe",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 3,
                "class": "integration",
            },
            # M2 step 1: catalog fidelity and hash-difference selection.
            # Compiles real fixture binaries with the real toolchain and
            # drives the real compiled runner as a subprocess, so it
            # classifies as integration rather than pure unit.
            "tests/integration/"
            "t_repro_test_runner_catalog_selection.nim": {
                "binary": "build/test-bin/"
                "t_repro_test_runner_catalog_selection",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 4,
                "class": "integration",
            },
            # The workspace-CLI verb split (`0b9205f7`). It renamed six
            # integration sources, added two, and added four cases to the
            # branch-fork source pinned above — so each of the nine affected
            # sources is pinned here individually, which is what makes the
            # aggregate reconciliation below checkable rather than asserted.
            #
            # RENAMED (six). A rename is a removal plus an addition, so it
            # can only be shown to net out by pinning the replacement's case
            # count against the count its predecessor carried. Each of these
            # six reports exactly what the pre-rename binary reported —
            # 2, 5, 7, 1, 2, 6 = 23 cases before and 23 after — so the
            # renames contribute 0 to both the spec count and the case total.
            #
            #   t_project_new_writes_and_pushes_manifest
            #     -> t_projects_add_writes_and_pushes_manifest       (2)
            #   t_project_repo_add_reuses_remotes_and_inherits_revision
            #     -> t_repos_add_reuses_remotes_and_inherits_revision (5)
            #   t_branch_checkout_marks_feature_branch
            #     -> t_switch_new_branch_marks_feature_branch        (7)
            #   t_checkout_stashes_and_restores_per_repo_wip
            #     -> t_switch_stashes_and_restores_per_repo_wip      (1)
            #   t_workspace_projects_add_clones_added_repos
            #     -> t_workspace_enable_materializes_added_projects  (2)
            #   t_workspace_checkout_switches_all_repos
            #     -> t_workspace_switch_switches_all_repos           (6)
            "tests/integration/"
            "t_projects_add_writes_and_pushes_manifest.nim": {
                "binary": "build/test-bin/"
                "t_projects_add_writes_and_pushes_manifest",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 2,
                "class": "integration",
            },
            "tests/integration/"
            "t_repos_add_reuses_remotes_and_inherits_revision.nim": {
                "binary": "build/test-bin/"
                "t_repos_add_reuses_remotes_and_inherits_revision",
                "language": "nim",
                "sourceSuiteCount": 1,
                # 5 -> 6. Re-measured on both surfaces independently: the
                # built binary's own `--list-json` reports 6 and the static
                # baseline TSV records 6. Unlike the aggregates this file has
                # just had cleaned out, a per-source pin like this one is
                # exactly what SHOULD be updated by hand — it names the file
                # that moved, so moving it is an attribution, not a bump.
                # 6 -> 7: the `--mainline` / `--profile` case.
                "sourceCaseCount": 7,
                "class": "integration",
            },
            "tests/integration/"
            "t_switch_new_branch_marks_feature_branch.nim": {
                "binary": "build/test-bin/"
                "t_switch_new_branch_marks_feature_branch",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 7,
                "class": "integration",
            },
            "tests/integration/"
            "t_switch_stashes_and_restores_per_repo_wip.nim": {
                "binary": "build/test-bin/"
                "t_switch_stashes_and_restores_per_repo_wip",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 1,
                "class": "integration",
            },
            "tests/integration/"
            "t_workspace_enable_materializes_added_projects.nim": {
                "binary": "build/test-bin/"
                "t_workspace_enable_materializes_added_projects",
                "language": "nim",
                "sourceSuiteCount": 2,
                "sourceCaseCount": 6,
                "class": "integration",
            },
            "tests/integration/"
            "t_workspace_switch_switches_all_repos.nim": {
                "binary": "build/test-bin/"
                "t_workspace_switch_switches_all_repos",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 6,
                "class": "integration",
            },
            # ADDED (two). `enable`/`disable` membership and the manifest
            # definition verbs are new behaviour, not a renaming of old
            # behaviour, so these two are the entire +2 on the spec count
            # and +9 of the +13 on the case total; the remaining +4 is the
            # branch-fork source above. Both drive the real `repro` binary
            # against real git repositories, hence `integration`.
            "tests/integration/"
            "t_workspace_definition_projects_repos.nim": {
                "binary": "build/test-bin/"
                "t_workspace_definition_projects_repos",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 5,
                "class": "integration",
            },
            "tests/integration/"
            "t_workspace_membership_enable_disable.nim": {
                "binary": "build/test-bin/"
                "t_workspace_membership_enable_disable",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 4,
                "class": "integration",
            },
            # The regression guard for a suite-body `echo` corrupting a
            # protocol document. Pinned per source so its four cases are the
            # whole of this change's delta on the aggregates below, rather
            # than a number the aggregates have to be trusted about.
            "tests/integration/"
            "t_protocol_document_survives_suite_body_echo.nim": {
                "binary": "build/test-bin/"
                "t_protocol_document_survives_suite_body_echo",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 4,
                "class": "integration",
            },
            # Upstream `7e503ddd2` adds the fully-qualified-tag regression to
            # this already-enrolled source (2 -> 3 cases). Pin its exact
            # source-to-binary mapping and current catalog count so the +1
            # static reconciliation below cannot be left as an unattributed
            # aggregate adjustment.
            # 3 -> 4: the discarded-checkout regression
            # (`t_sync_discards_a_checkout_that_failed_after_the_clone`)
            # landed in this source without moving this pin or either
            # aggregate, so `dev` has been failing its own inventory gate
            # since. Recomputed, not bumped: the binary was rebuilt from the
            # source that carries the fourth case and its own `--list-json`
            # counted (4); the independent static scan of the source agrees
            # (4). The case is unconditional — it `skip()`s when `git` is
            # absent rather than declaring itself away — so it moves Linux
            # and Darwin alike and the exact platform delta below is
            # untouched.
            "tests/integration/t_sync_clones_commit_pinned_repo.nim": {
                "binary": "build/test-bin/t_sync_clones_commit_pinned_repo",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 4,
                "class": "integration",
            },
            # Upstream 391a892a4 adds five independently enrolled `develop`
            # regressions. Pin every source-to-binary mapping and each built
            # catalog's one case here so the aggregate +5 below cannot hide a
            # missing enrollment behind an unrelated added case.
            "tests/integration/"
            "t_develop_all_clones_into_a_second_placement_root.nim": {
                "binary": "build/test-bin/"
                "t_develop_all_clones_into_a_second_placement_root",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 1,
                "class": "integration",
            },
            "tests/integration/"
            "t_develop_composes_lock_set_without_a_committed_lock.nim": {
                "binary": "build/test-bin/"
                "t_develop_composes_lock_set_without_a_committed_lock",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 1,
                "class": "integration",
            },
            "tests/integration/"
            "t_develop_refuses_inexact_revision_and_leaves_no_checkout.nim": {
                "binary": "build/test-bin/"
                "t_develop_refuses_inexact_revision_and_leaves_no_checkout",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 1,
                "class": "integration",
            },
            "tests/integration/"
            "t_develop_refuses_unreadable_backend_before_membership_degrades.nim": {
                "binary": "build/test-bin/"
                "t_develop_refuses_unreadable_backend_before_membership_degrades",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 1,
                "class": "integration",
            },
            "tests/integration/"
            "t_develop_refuses_unreadable_backend_of_any_kind.nim": {
                "binary": "build/test-bin/"
                "t_develop_refuses_unreadable_backend_of_any_kind",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 1,
                "class": "integration",
            },
            # Upstream 3b338d82c/e106faf6e extends two already-enrolled
            # runtime-loader sources by exactly three catalog cases. Pin both
            # source-to-binary mappings so the aggregate +3 cannot hide drift.
            "tests/unit/t_m9r14e_3_action_env_threading.nim": {
                "binary": "build/test-bin/t_m9r14e_3_action_env_threading",
                "language": "nim",
                "sourceSuiteCount": 2,
                "sourceCaseCount": 31,
                "class": "pure unit",
            },
            "libs/repro_build_engine/tests/"
            "test_tool_identity_env_plumbing.nim": {
                "binary": "build/test-bin/test_tool_identity_env_plumbing",
                "language": "nim",
                "sourceSuiteCount": 1,
                # The current catalog has 11 cases. Requiring the real repro
                # binary makes this integration coverage under the classifier.
                "sourceCaseCount": 11,
                "class": "integration",
            },
            # Upstream 11cea6789 enrolls six one-case develop-selection
            # integrations. Pin every source-to-binary mapping so a later
            # aggregate-preserving replacement cannot hide graph drift.
            "tests/integration/"
            "t_develop_dependency_modes_walk_a_real_depends_graph.nim": {
                "binary": "build/test-bin/"
                "t_develop_dependency_modes_walk_a_real_depends_graph",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 1,
                "class": "integration",
            },
            "tests/integration/"
            "t_develop_at_rev_walks_to_nearest_locked_ancestor.nim": {
                "binary": "build/test-bin/"
                "t_develop_at_rev_walks_to_nearest_locked_ancestor",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 1,
                "class": "integration",
            },
            "tests/integration/"
            "t_develop_list_reports_tier_and_backend.nim": {
                "binary": "build/test-bin/"
                "t_develop_list_reports_tier_and_backend",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 1,
                "class": "integration",
            },
            "tests/integration/"
            "t_develop_lock_store_supplies_private_route.nim": {
                "binary": "build/test-bin/"
                "t_develop_lock_store_supplies_private_route",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 1,
                "class": "integration",
            },
            "tests/integration/"
            "t_develop_only_except_refuse_unknown_names.nim": {
                "binary": "build/test-bin/"
                "t_develop_only_except_refuse_unknown_names",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 1,
                "class": "integration",
            },
            "tests/integration/"
            "t_develop_selectors_compose_in_fixed_order.nim": {
                "binary": "build/test-bin/"
                "t_develop_selectors_compose_in_fixed_order",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 1,
                "class": "integration",
            },
            # Four test sources already present at upstream 391a892a4 were
            # omitted from its checked-in generated graph. Regeneration enrolls
            # exactly these four; fresh binary catalogs account for all 29
            # cases (7 + 5 + 14 + 3).
            # The transitive peer-cache fixed port / agent httpclient imports
            # keep these three sources unclassified by the fail-closed purity
            # scan; exact case coverage remains pinned independently below.
            "libs/repro_deploy_agent/tests/"
            "t_repro_deploy_agent_manifest_v2_secrets.nim": {
                "binary": "build/test-bin/"
                "t_repro_deploy_agent_manifest_v2_secrets",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 7,
                "class": "unclassified",
            },
            "libs/repro_deploy_agent/tests/"
            "t_repro_deploy_agent_materialises_secrets.nim": {
                "binary": "build/test-bin/"
                "t_repro_deploy_agent_materialises_secrets",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 5,
                "class": "unclassified",
            },
            "libs/repro_deploy_agent/tests/"
            "t_repro_deploy_agent_secrets_seal_open.nim": {
                "binary": "build/test-bin/"
                "t_repro_deploy_agent_secrets_seal_open",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 14,
                "class": "unclassified",
            },
            "tests/integration/t_branch_fork_inherits_project_set.nim": {
                "binary": "build/test-bin/t_branch_fork_inherits_project_set",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 3,
                "class": "integration",
            },
            # e42ef05b22 replaced the cache-daemon/ring tests and helper peers
            # with direct shared action-index coverage. Pin each successor's
            # real graph entry and catalog rather than retaining deleted tests.
            "tests/integration/t_action_cache_index_first_lookup_decision_identical.nim": {
                "binary": "build/test-bin/t_action_cache_index_first_lookup_decision_identical",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 4,
                "class": "integration",
            },
            "tests/integration/t_action_cache_oversized_record_is_indexed.nim": {
                "binary": "build/test-bin/t_action_cache_oversized_record_is_indexed",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 2,
                "class": "integration",
            },
            "tests/integration/t_action_index_backpressure_and_tombstones.nim": {
                "binary": "build/test-bin/t_action_index_backpressure_and_tombstones",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 3,
                "class": "integration",
            },
            "tests/integration/t_action_index_flatten_retire_preserves_completeness.nim": {
                "binary": "build/test-bin/t_action_index_flatten_retire_preserves_completeness",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 3,
                "class": "integration",
            },
            # The linked-worktree hook regression's seven cases independently
            # cover the canonical scrub helper, Workspace-VCS selection under
            # a poisoned repository-local Git environment, a real protocol-v2
            # pre-push through a linked worktree, refusal when a declared
            # dependency is dirty, multi-project closure scoping, rejection of
            # a same-remote second clone, and ambiguous-remote fail-closed
            # behavior. Pin the exact source, generated binary, catalog size,
            # and classification so aggregate movement cannot mask a missing
            # or weakened enrollment.
            "tests/integration/"
            "t_linked_worktree_pre_push_repository_env.nim": {
                "binary": "build/test-bin/"
                "t_linked_worktree_pre_push_repository_env",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 7,
                "class": "integration",
            },
            # Upstream 19613ab39 adds one graph member for the routed-lock
            # repair. Its real binary advertises one suite and one case; this
            # explicit membership pin keeps the 1240 -> 1241 spec movement
            # attributable instead of hiding it in the aggregate below.
            "tests/integration/"
            "t_workspace_lock_partition_resolves_a_sibling_for_ci.nim": {
                "binary": "build/test-bin/"
                "t_workspace_lock_partition_resolves_a_sibling_for_ci",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 1,
                "class": "integration",
            },
            # These five existing graph members gained cases on upstream after
            # the last aggregate measurement. Pin each binary's catalog and
            # classification so their +9 cannot be represented by an opaque
            # total adjustment: 2 + 1 before 21f3318d6, then 1 + 2 + 3 after.
            "libs/repro_project_dsl/tests/test_library_macro.nim": {
                "binary": "build/test-bin/test_library_macro",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 12,
                "class": "pure unit",
            },
            "tests/bundles/bundle_repro_dsl_stdlib_catalogs_pure_unit.nim": {
                "binary": "build/test-bin/bundle_repro_dsl_stdlib_catalogs_pure_unit",
                "language": "nim",
                "sourceSuiteCount": 15,
                "sourceCaseCount": 110,
                "class": "pure unit",
            },
            "libs/repro_interface_artifacts/tests/"
            "t_multi_package_merge.nim": {
                "binary": "build/test-bin/t_multi_package_merge",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 2,
                "class": "pure unit",
            },
            "tests/unit/t_m9r13a_provider_compile_sharing.nim": {
                "binary": "build/test-bin/t_m9r13a_provider_compile_sharing",
                "language": "nim",
                "sourceSuiteCount": 2,
                # Twenty declarations now include provider/interface cache
                # serialization and the shared compilation parallelism bound.
                "sourceCaseCount": 20,
                "class": "graph-fixture",
            },
            "tests/unit/t_m9r14c_1_autotools_parallel_make.nim": {
                "binary": "build/test-bin/"
                "t_m9r14c_1_autotools_parallel_make",
                "language": "nim",
                "sourceSuiteCount": 1,
                # 10 -> 12, agreed by the built binary and the static baseline.
                "sourceCaseCount": 12,
                "class": "platform/destructive",
            },
            # The post-commit publication-reporting guard (M19b). An EXISTING
            # enrollment that gained a second suite and three cases: post-commit
            # must never report a locally-written, unpublished lock as success.
            # Pinned per source so those three cases are the whole of this
            # change's delta on the aggregates below — the source is otherwise
            # invisible to them, which is how the +4 on
            # `t_branch_forks_new_workspace_on_feature_branch.nim` once hid.
            # 1 suite / 5 cases -> 2 suites / 8 cases.
            # 8 -> 10 (RA-30): the two anchoring cases — a lock is filed under
            # the repo whose commit fired the hook, and an undeclared
            # triggering checkout writes none at all. Both land in the
            # existing M19b suite, so `sourceSuiteCount` is unchanged.
            "tests/integration/"
            # 10 -> 12: the two RA-31 cases pinning that the gate may
            # supersede its OWN unpublished lock draft but still refuses a
            # TRACKED record. Recomputed, not bumped: the binary was rebuilt
            # from the source that carries them and its own `--list-json`
            # counted (12); the independent static scan of the source agrees
            # (12). Both are unconditional -- they `skip()` when `git` is
            # absent rather than declaring themselves away -- so they move
            # Linux and Darwin alike and the exact platform delta is
            # untouched.
            # 12 -> 13: one case pinning that this file's own fixture seeds
            # three DISTINGUISHABLE repos. Identical seed content plus one
            # shared identity left the commit timestamp as the only input to
            # the seed SHAs, so three seeds made in one second hashed to a
            # single commit object -- and a case asserting a superseded
            # revision was gone from a lock record then read a sibling's
            # entry that carried the same SHA, failing 4 runs in 10 on a
            # correct record. Recomputed, not bumped: the binary was rebuilt
            # and its own `--list-json` counted (13 cases, 2 suites); the
            # independent static scan of the source agrees (13/2). The case
            # is unconditional -- it `skip()`s when `git` is absent rather
            # than declaring itself away -- so it moves Linux and Darwin
            # alike and the exact platform delta is untouched.
            "t_workspace_post_commit_lock_refresh_is_best_effort.nim": {
                "binary": "build/test-bin/"
                "t_workspace_post_commit_lock_refresh_is_best_effort",
                "language": "nim",
                "sourceSuiteCount": 2,
                "sourceCaseCount": 14,
                "class": "integration",
            },
            # The `repro develop --all` post-condition added by this branch.
            # One case, and it is the whole of this change's delta on the
            # aggregates: the command must not report a checkout it cannot
            # show you. Drives the real `repro` binary against real git
            # repositories, hence `integration`.
            "tests/integration/"
            "t_develop_all_refuses_to_report_an_absent_checkout.nim": {
                "binary": "build/test-bin/"
                "t_develop_all_refuses_to_report_an_absent_checkout",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 1,
                "class": "integration",
            },
            # A RECOVERED enrollment, not a new test. This source was already
            # on disk and already passing, but it was missing from the
            # checked-in generated graph, so it was never compiled and never
            # executed in CI. Regenerating the graph enrolls it. Pinned here
            # separately from the source above so the +2 on the spec count
            # below is two attributable facts rather than one rounded one.
            "tests/integration/t_branch_fork_clones_root_submodules.nim": {
                "binary": "build/test-bin/t_branch_fork_clones_root_submodules",
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": 1,
                "class": "integration",
            },
        }

        # Regenerating the authoritative edge table on bb1fbfffa recovered
        # fourteen tracked sources that were present in the tree but absent
        # from repro_tests.nim. Pin every recovered source, binary, suite
        # count, catalog count, and class individually: their 96 catalog cases
        # must not be represented by an unattributed aggregate bump. The
        # Autotools source was already one of the fourteen; bb1fbfffa grows it
        # from two to three cases and the generator marks it provider-mode so
        # those cases execute instead of taking their skip fallback.
        recovered_unregistered = {
            # Both require the real repro binary in the current graph, so
            # the classifier admits neither to shared-process pure-unit work.
            # The copy test now covers differing busy destinations as well.
            # Bypass's second declaration is Windows-only: it remains one
            # catalog case on both Linux and Darwin despite a static count 2.
            "libs/repro_build_engine/tests/test_builtin_copy_file_idempotent.nim":
                ("test_builtin_copy_file_idempotent", 1, 2, "integration"),
            "libs/repro_build_engine/tests/test_bypass_argv_fidelity.nim":
                ("test_bypass_argv_fidelity", 1, 1, "integration"),
            "libs/repro_core/tests/t_ambient_execution_external_import.nim":
                ("t_ambient_execution_external_import", 1, 1, "integration"),
            "libs/repro_dsl_stdlib/tests/t_prefix_layout.nim":
                ("t_prefix_layout", 2, 7, "pure unit"),
            "libs/repro_home_apply/tests/t_runtime_library_binding.nim":
                ("t_runtime_library_binding", 2, 8, "pure unit"),
            "libs/repro_home_apply/tests/t_runtime_library_launch_plan.nim":
                ("t_runtime_library_launch_plan", 1, 5, "pure unit"),
            "libs/repro_project_dsl/tests/dsl_port/"
            "t_dsl_library_body_unclaimed_members.nim":
                ("t_dsl_library_body_unclaimed_members", 1, 6, "pure unit"),
            "libs/repro_project_dsl/tests/dsl_port/"
            "t_dsl_provisioning_expression_setters.nim":
                ("t_dsl_provisioning_expression_setters", 3, 13, "pure unit"),
            "libs/repro_project_dsl/tests/dsl_port/"
            "t_dsl_provisioning_literal_unchanged.nim":
                ("t_dsl_provisioning_literal_unchanged", 4, 17, "pure unit"),
            "libs/repro_project_dsl/tests/dsl_port/"
            "t_dsl_runtime_library_declaration.nim":
                ("t_dsl_runtime_library_declaration", 2, 11, "pure unit"),
            "libs/repro_project_dsl/tests/dsl_port/"
            "t_dsl_runtime_library_resolution.nim":
                ("t_dsl_runtime_library_resolution", 1, 12, "pure unit"),
            "libs/repro_project_dsl/tests/dsl_port/"
            "t_dsl_service_expression_setters.nim":
                ("t_dsl_service_expression_setters", 1, 4, "pure unit"),
            "libs/repro_project_dsl/tests/dsl_port/"
            "t_dsl_versions_expression_values.nim":
                ("t_dsl_versions_expression_values", 1, 7, "pure unit"),
            "tests/unit/t_library_stage_alias.nim":
                ("t_library_stage_alias", 3, 3, "pure unit"),
        }
        for source, (binary, suites, cases, classification) in (
            recovered_unregistered.items()
        ):
            expected_enrollments[source] = {
                "binary": "build/test-bin/" + binary,
                "language": "nim",
                "sourceSuiteCount": suites,
                "sourceCaseCount": cases,
                "class": classification,
            }

        # The cleanup regression now executes provider-mode configure and
        # mutable-tree commands: its fresh catalog and source scan at 606a
        # agree on twelve cases. Keep its graph mode and subprocess class
        # explicit as well as the count.
        expected_enrollments[
            "tests/unit/t_configure_build_tree_cleanup.nim"
        ] = {
            "binary": "build/test-bin/t_configure_build_tree_cleanup",
            "language": "nim",
            "sourceSuiteCount": 1,
            "sourceCaseCount": 12,
            "defines": ["reproProviderMode"],
            "class": "integration",
        }

        # Upstream 4294d5763 adds the dependency-rerun cache-lookup
        # regression. The generator enrolls it as a standalone binary (bundle
        # membership remains explicit), and now requires the real repro
        # binary, which makes it integration work. Pin that graph dependency
        # alongside the unchanged one-suite/one-case protocol catalog.
        expected_enrollments[
            "libs/repro_build_engine/tests/"
            "test_dependency_rerun_cache_lookup.nim"
        ] = {
            "binary": "build/test-bin/test_dependency_rerun_cache_lookup",
            "language": "nim",
            "sourceSuiteCount": 1,
            "sourceCaseCount": 1,
            "class": "integration",
            "requiresReproBinary": True,
        }

        # Upstream 84dd86a35 adds three membership-model integration sources.
        # Pin each generated edge and catalog independently so their +3 graph
        # entries and +14 cases cannot be hidden in aggregate count bumps.
        for source, binary, cases in (
            (
                "tests/integration/"
                "t_membership_model_fork_upstream_remote_alignment.nim",
                "t_membership_model_fork_upstream_remote_alignment",
                2,
            ),
            (
                "tests/integration/"
                "t_membership_model_resolves_sets_and_prefixes.nim",
                "t_membership_model_resolves_sets_and_prefixes",
                8,
            ),
            (
                "tests/integration/t_membership_model_sets_cli.nim",
                "t_membership_model_sets_cli",
                # Fresh catalog and source baseline at 606a both report six.
                6,
            ),
        ):
            expected_enrollments[source] = {
                "binary": "build/test-bin/" + binary,
                "language": "nim",
                "sourceSuiteCount": 1,
                "sourceCaseCount": cases,
                "class": "integration",
            }

        for source, expected in expected_enrollments.items():
            with self.subTest(enrolled_source=source):
                self.assertTrue((REPO_ROOT / source).is_file())
                self.assertIn(source, graph_sources)
                self.assertIn(expected["binary"], graph_binaries)
                self.assertEqual(
                    [
                        spec.binary
                        for spec in nim_specs
                        if spec.source == source
                    ],
                    [expected["binary"]],
                )
                self.assertIn(source, by_source)
                entry = by_source[source]
                for field in (
                    "language",
                    "sourceSuiteCount",
                    "sourceCaseCount",
                    "class",
                ):
                    with self.subTest(field=field):
                        self.assertEqual(entry[field], expected[field])

        # The former cache daemon, unavailable-boot-id seam and legacy peers
        # were removed together by e42ef05b22. Their replacements use their own
        # binaries as subprocess peers and require no separate helper actions.
        repro_graph = inventory.read_recipe_text(REPO_ROOT)
        for source in (
            "tests/integration/t_cache_daemon_drains_dedups_persists_and_warms_from_disk.nim",
            "tests/integration/t_shm_index_boot_id_unavailable_fails_closed.nim",
        ):
            self.assertFalse((REPO_ROOT / source).exists())
            self.assertNotIn(source, graph_sources)
            self.assertNotIn(source, by_source)
        for obsolete in (
            "legacy_cache_peer_origin_dev", "legacy_cache_peer_legacy_wire",
            "generate_legacy_cache_peer_wire",
        ):
            self.assertNotIn(obsolete, repro_graph)
        self.assertNotIn(
            "reproShmIndexTestBootIdUnavailable",
            (REPO_ROOT / "repro_tests.nim").read_text(encoding="utf-8"),
        )
        for name in (
            "t_action_cache_index_first_lookup_decision_identical",
            "t_action_cache_oversized_record_is_indexed",
            "t_action_index_backpressure_and_tombstones",
            "t_action_index_flatten_retire_preserves_completeness",
        ):
            spec = next(spec for spec in nim_specs if spec.source == f"tests/integration/{name}.nim")
            self.assertEqual(spec.binary, f"build/test-bin/{name}")
            self.assertEqual(spec.defines, [])
            self.assertFalse(spec.requires_repro_binary)
            self.assertEqual(spec.target_os, "soAny")

        # The catalog audit is still five exact cases, now enumerated by its
        # declared bundle. Requiring the member and its qualified identities
        # prevents moving it out of the graph or hiding its loss in a total.
        audit_source = "libs/repro_dsl_stdlib/tests/t_smoke_catalog_audit_m29.nim"
        bundle_source = "tests/bundles/bundle_repro_dsl_stdlib_catalogs_pure_unit.nim"
        self.assertNotIn(audit_source, graph_sources)
        self.assertIn(audit_source, inventory.bundle_member_paths(
            REPO_ROOT, bundle_source, (REPO_ROOT / bundle_source).read_text(encoding="utf-8")
        ))
        self.assertEqual({
            case["name"] for case in by_source[bundle_source]["catalogCases"]
            if Path(case.get("file") or "").name == "t_smoke_catalog_audit_m29.nim"
        }, {
            "M29 Part B — catalog audit::all M29-flagged missing entries now exist",
            "M29 Part B — catalog audit::every catalog entry declares a provisioning shape",
            "M29 Part B — catalog audit::every nixpkgs# entry references the canonical pin, not a copy of it",
            "M29 Part B — catalog audit::the shared pin module holds well-formed values",
            "M29 Part B — catalog audit::no duplicate catalog entries (case-folded basename)",
        })

        # Exact generated-graph specification counts. An omitted, duplicated,
        # or substituted enrollment cannot be absorbed by the case totals.
        #
        # Recomputed from the inventory module, not bumped arithmetically.
        # Refreshed on the rebase of the hung-lock-owner work onto
        # metacraft-labs/dev @ c9569004 (1203 specs / 6768 nim cases /
        # 6799 total / 1207 entries). This branch adds exactly one spec
        # and 18 nim cases, every one of them attributed:
        #
        #   +1 spec / +5 cases  (new file, new enrollment)
        #     tests/unit/t_infra_apply_lock_hung_owner.nim            (5)
        #
        #   +13 cases in files that were already enrolled
        #     libs/repro_infra/tests/t_smoke_repro_infra.nim   (196->206)
        #     libs/repro_profile_compile/tests/
        #       t_smoke_phase_g_action_edges_integration.nim     (9->11)
        #     libs/repro_infra/tests/
        #       t_smoke_phase_g_runinfraapply_dispatch.nim         (8->9)
        #
        # 1203+1 = 1204 specs, 6768+18 = 6786 nim cases, 6799+18 = 6817
        # overall, 1207+1 = 1208 entries. Every changed source's case
        # count was diffed against dev individually and the four deltas
        # above sum to exactly 18, so there is no unexplained residue.
        #
        # The two sources the pre-rebase branch also enrolled
        # (t_is_published_accepts_any_remote_name.nim and
        # t_windows_dynlib_staging.nim) are NOT counted here: dev enrolled
        # them independently in 62a08fcb, so they are already in the 1203
        # baseline. They remain in the enrollment spot-checks above.
        #
        # ---------------------------------------------------------------
        # M2 step 2 update. Two independent things moved; they are kept
        # separate here so neither can absorb the other.
        #
        # (a) SPEC COUNT 1204 -> 1207. Exactly three new test sources, each
        #     pinned individually in `expected_m2_step2_sources` above:
        #       tests/integration/
        #         t_repro_test_runner_consumes_result_document.nim      (2)
        #       tests/integration/
        #         t_repro_test_runner_suiteless_case_round_trip.nim     (1)
        #       tests/unit/t_declared_package_deps_from_recipe.nim      (6)
        #     +9 cases from new files.
        #
        # (b) COUNT MECHANISM. `sourceCaseCount` is no longer the static
        #     source scan; it is the built binary's own `--list-json`
        #     catalog. This is a change of authority, not a change to the
        #     suite: 58 sources had a static count that disagreed with what
        #     their binary actually registers — 44 static over-counts from
        #     summed `when`/`else` branches, and 14 static under-counts, of
        #     which 13 come from a `gatedTest` wrapper template the scanner
        #     cannot expand and one (test_examples_layout.nim) from a `for`
        #     loop over a const seq the scanner cannot evaluate. The static
        #     scan is retained per entry as `staticCaseCount`.
        #
        # Reconciliation of the Nim case total, computed rather than
        # bumped:
        #     6786  previous pin (static scan, 1204 specs)
        #      -54  net effect of the M2 step-2 edits on the STATIC count
        #           of already-enrolled files (the modified e2e/m69 and
        #           stow files); static total on this tree is 6741 over
        #           1207 specs, of which +9 are the three new files, so
        #           the pre-existing files' static total moved 6786 -> 6732
        #      + 9  the three new files
        #     ----
        #     6741  static total on this tree (= sum of staticCaseCount)
        #      +80  net catalog-vs-static correction across the 58
        #           disagreeing sources
        #     ----
        #     6821  first catalog total on this tree
        #       -1  the quarantined source no longer contributes its
        #           static count. t_n7_multicast_windows_smoke.nim wraps
        #           its whole body in `when defined(windows)` with
        #           `else: discard`, so it registers 0 cases on Linux; the
        #           static scanner sees 1 and that 1 was being added.
        #           That single fallback was the last `when`-branch
        #           over-count in the total, which is precisely what the
        #           binary-as-authority rework exists to remove.
        #     ----
        #     6820  catalog total on this tree — and exactly the number the
        #           independent `--list` cross-check produces, which is why
        #           the two agree only after this correction.
        #
        # The +80 is pinned structurally below (per-source equality against
        # each binary's own `--list`), not asserted as a bare number.
        #
        # ---------------------------------------------------------------
        # Runner reporting-contract update. Exactly one new Nim source and
        # one new Python test method; both deltas are fully attributed and
        # nothing else in the tree moved.
        #
        #   SPECS 1207 -> 1208, NIM CASES 6820 -> 6824
        #     tests/integration/
        #       t_repro_test_runner_reporting_contract.nim            (+4)
        #   Its static and catalog counts agree (4 = 4), so the nim
        #   staticCaseCount aggregate moves by the same +4: 6741 -> 6745,
        #   and `countSourceCounts["catalog"]` 1206 -> 1207.
        #
        #   PYTHON CASES 42 -> 43
        #     test_runner_summary_names_every_case_and_splits_harness_errors
        #   in this file — the consumer half of the same contract.
        #
        #   STATIC TOTAL 6862 -> 6867 = +4 nim +1 python.
        #
        # ---------------------------------------------------------------
        # Per-case failure diagnostics. Exactly one new Nim case, in an
        # EXISTING source, so the spec count does not move:
        #
        #   NIM CASES 6824 -> 6825, SPECS 1208 (unchanged)
        #     tests/integration/
        #       t_repro_test_runner_consumes_result_document.nim      (+1)
        #         "a failing case's report carries the diagnosis, not
        #          just a count"
        #   Its static and catalog counts agree (3 = 3), so the nim
        #   staticCaseCount aggregate moves by the same +1: 6745 -> 6746.
        #
        #   PYTHON CASES 43 (unchanged).
        #   STATIC TOTAL 6867 -> 6868 = +1 nim.
        #
        # ---------------------------------------------------------------
        # Missing-result-document diagnostic. Exactly one new Nim case, in
        # an ALREADY-ENROLLED source, so the spec count does not move and
        # no new enrollment can hide in the totals:
        #
        #   NIM CASES 6825 -> 6826, SPECS 1208 (unchanged)
        #     tests/integration/
        #       t_repro_test_runner_consumes_result_document.nim     (+1)
        #         "a child that dies before writing its document still
        #          reports why"
        #   Recomputed, not bumped: the binary was rebuilt and its own
        #   `--list-json` counted (4, pinned per source above), and the
        #   source's static scan was counted separately and agrees (4).
        #   The delta is therefore +1 on BOTH the catalog aggregate and
        #   the staticCaseCount aggregate: 6746 -> 6747.
        #
        #   PYTHON CASES 43 (unchanged) — the regression adds no Python
        #   test.
        #   STATIC TOTAL 6868 -> 6869 = +1 nim.
        #
        # ---------------------------------------------------------------
        # Refusal outranks a passing document. Exactly one new Nim case,
        # again in an ALREADY-ENROLLED source, so the spec count still
        # does not move:
        #
        #   NIM CASES 6826 -> 6827, SPECS 1208 (unchanged)
        #     tests/integration/
        #       t_repro_test_runner_process_group_cleanup.nim        (+1)
        #         "a refused per-case PASS document never overturns the
        #          refusal"
        #   Recomputed, not bumped: the binary was rebuilt and its own
        #   `--list-json` counted (9, pinned per source above), and the
        #   source's static scan was counted separately and agrees (9).
        #   The delta is therefore +1 on BOTH the catalog aggregate and
        #   the staticCaseCount aggregate: 6747 -> 6748.
        #
        #   PYTHON CASES 43 (unchanged) — the regression adds no Python
        #   test.
        #   STATIC TOTAL 6869 -> 6870 = +1 nim.
        #
        # ---------------------------------------------------------------
        # Daemon accept-loop survival. Exactly one NEW Nim source, so this
        # is the first delta in a while that moves the spec count too:
        #
        #   SPECS 1208 -> 1209, NIM CASES 6827 -> 6830
        #     tests/integration/
        #       t_daemon_accept_loop_survives_probe.nim               (+3)
        #   Recomputed, not bumped: the binary's own `--list-json` reports
        #   3 cases in 1 suite (pinned per source in
        #   `expected_enrollments` above), and the source's static scan was
        #   counted separately and agrees (3). The delta is therefore +3 on
        #   BOTH the catalog aggregate and the staticCaseCount aggregate:
        #   6748 -> 6751, and `countSourceCounts["catalog"]` 1207 -> 1208.
        #
        #   PYTHON CASES 43 (unchanged) — the regression adds no Python
        #   test.
        #   STATIC TOTAL 6870 -> 6873 = +3 nim.
        #
        # ---------------------------------------------------------------
        # M2 step 1: catalog fidelity and hash-difference selection. One
        # NEW Nim source, so the spec count moves again:
        #
        #   SPECS 1209 -> 1210, NIM CASES 6830 -> 6834
        #     tests/integration/
        #       t_repro_test_runner_catalog_selection.nim             (+4)
        #   Recomputed, not bumped: `repro_tests.nim` was regenerated with
        #   `scripts/generate_test_edges.nim` (1209 -> 1210 Nim tests, one
        #   purely additive entry), the binary was built into
        #   `build/test-bin/`, and its own `--list-json` was counted (4
        #   cases in 1 suite, pinned per source in `expected_enrollments`
        #   above). The source's static scan was counted separately and
        #   agrees (4). The delta is therefore +4 on BOTH the catalog
        #   aggregate and the staticCaseCount aggregate: 6751 -> 6755, and
        #   `countSourceCounts["catalog"]` 1208 -> 1209.
        #
        #   PYTHON CASES 43 (unchanged) — the regression adds no Python
        #   test.
        #   STATIC TOTAL 6873 -> 6877 = +4 nim.
        #
        #   PYTHON FILES 4 -> 5, PYTHON CASES 43 -> 46
        #     tests/unit/test_package_root_anchor.py                   (+3)
        #   Recomputed, not bumped: read out of a live `build_inventory`
        #   (`python_total` 46, `pythonTestFileCount` 5). The file is the
        #   package-root-anchor guard added alongside the nim-fork bump to
        #   4e93a8a4; its three cases are
        #     test_fixtures_are_byte_identical_and_share_a_basename
        #     test_repository_declares_a_package_root_anchor_deliberately
        #     test_same_named_sources_in_different_directories_stay_distinct
        #   Its two Nim fixtures live under `tests/fixtures/`, which
        #   `generate_test_edges.nim` excludes, so the Nim counts are
        #   untouched by that change.
        #
        #   SPECS 1210 -> 1212, NIM CASES 6834 -> 6847
        #     tests/integration/
        #       t_workspace_definition_projects_repos.nim            (+5)
        #       t_workspace_membership_enable_disable.nim            (+4)
        #       t_branch_forks_new_workspace_on_feature_branch.nim   (+4)
        #   The workspace-CLI verb split (`0b9205f7`) landed without
        #   recomputing these pins, which is why this assertion has been
        #   failing on `dev` since. It touched the suite three ways:
        #     * RENAMED six integration sources. A rename is a removal plus
        #       an addition, and these net to zero on both numbers: each
        #       replacement reports exactly the case count its predecessor
        #       reported (2, 5, 7, 1, 2, 6 = 23 before and 23 after). All
        #       six are pinned individually in `expected_enrollments` above
        #       precisely so the netting-out is checked, not assumed.
        #     * ADDED two sources, +5 and +4 cases: the whole +2 on the
        #       spec count and +9 of the case delta.
        #     * ADDED four cases to an existing source, 10 -> 14, the
        #       remaining +4. That one hid: the pin passed because the
        #       binary was never rebuilt after the edit, so a stale artifact
        #       kept agreeing with a stale pin. See the note on its
        #       enrollment above.
        #   Recomputed, not bumped: every binary the count needs was built
        #   into `build/test-bin/` — the eight for the renamed and added
        #   sources plus every other binary older than its source — and each
        #   source's own `--list-json` was counted. That is also what empties
        #   the `missing-binary` bucket in `countSourceCounts` below. The
        #   static scan moves by the same +13 and is pinned separately.
        #
        #   The rebase onto `910cb956` brings a suite change that landed
        #   without moving these pins, so this commit carries both deltas and
        #   attributes each separately. `910cb956` is net zero on the spec
        #   count and -3 on the case count:
        #     - RETIRED tests/integration/
        #         t_workspace_branch_create_refuses_on_any_dirty_sibling.nim
        #       (-1 spec, -4 cases). Its subject — `repro branch <name>` in
        #       the create-without-switching form — no longer exists.
        #     + ADDED tests/integration/
        #         t_sync_clones_commit_pinned_repo.nim  (+1 spec, +2 cases)
        #     ~ tests/integration/
        #         t_workspace_branch_create_records_metadata.nim  3 -> 2
        #       trimmed to the one form still live.
        #     ~ t_gate_refusals_name_offender_and_remedy_command.nim and
        #       t_sync_clones_newly_declared_dependency_after_pull.nim were
        #       edited but their case counts are unchanged (9 and 1).
        #   1212 specs and 6847 cases -> 1212 specs and 6844 cases.
        #
        #   SPECS 1212 -> 1213, NIM CASES 6844 -> 6848
        #     tests/integration/
        #       t_protocol_document_survives_suite_body_echo.nim      (+4)
        #   One added source, and the whole delta on both numbers. It is the
        #   regression guard for "a stray `echo` in a suite body must not cost
        #   a binary its identity" — the consumer-side half of the corruptible
        #   protocol modes. Its four cases are
        #     the runner keeps every case of a binary that echoes on stdout
        #     --catalog FILE is immune to the same pollution
        #     --list has no frame and IS corrupted (upstream defect, pinned)
        #     the runner and the inventory recover the same document
        #   and it is pinned individually in `expected_enrollments` above.
        #   Recomputed, not bumped: read out of a live `build_inventory` with
        #   the binary rebuilt first, and re-derived again after the rebase
        #   with `910cb956`'s four changed binaries rebuilt too and the
        #   retired suite's stale binary deleted (`len(nim_specs)` 1213,
        #   `nim_total` 6848, `staticCaseCount` sum 6769,
        #   `testEntryCount` 1218). A count read
        #   from a stale binary agrees with a stale pin forever, which is how
        #   the +4 on `t_branch_forks_new_workspace_on_feature_branch.nim`
        #   above hid.
        #
        #   Its fixture, `tests/fixtures/protocol-echo/`, is under
        #   `tests/fixtures/`, which `generate_test_edges.nim` excludes, so it
        #   contributes nothing to any of these numbers — the regression test
        #   compiles it into a scratch directory at run time.
        #
        #   PYTHON unchanged (5 files, 46 cases). The 15 other sources this
        #   change edits — the failure-classifier removals and the VM-gate
        #   fixes — add and remove no case, so every number below moves by
        #   exactly the one new file's +1 / +4.
        #
        #   SPECS 1213 -> 1220, NIM CASES +7, STATIC NIM CASES +7
        #   `b2dabbc96` adds six one-case `repro develop` integration sources:
        #     t_develop_excludes_evidence_only_repos.nim
        #     t_develop_public_only_unchanged.nim
        #     t_develop_refuses_cross_backend_revision_conflict.nim
        #     t_develop_refuses_unreachable_team_backend.nim
        #     t_develop_set_is_union_of_all_backends.nim
        #     t_develop_warns_and_names_omitted_personal_repos.nim
        #   `6b342175e` adds the seventh one-case source:
        #     t_develop_ignores_sha_pinned_manifest_without_a_lock_record.nim
        #   Every one of the seven built binaries reports exactly one catalog
        #   case, and the independent static scan agrees. No Python source or
        #   case changed.
        #
        #   STATIC NIM CASES 6776 -> 6777, SPECS unchanged at 1220
        #   Upstream `7e503ddd2` adds one case to the already-enrolled
        #   `tests/integration/t_sync_clones_commit_pinned_repo.nim`:
        #     t_sync_clones_repo_pinned_to_a_fully_qualified_tag     (2 -> 3)
        #   Its exact mapping and three-case catalog are pinned above. No
        #   Python source or case changes in this step.
        #
        #   SPECS 1220 -> 1225, CATALOG/STATIC NIM CASES +5
        #   Upstream `391a892a4` adds the five one-case `repro develop`
        #   integration sources pinned individually above. Their freshly built
        #   binaries and the static scanner both report exactly one case each.
        #   The independently attributed static aggregate immediately before
        #   that upstream commit is therefore 6777, so 6777 + 5 = 6782.
        #   Python remains unchanged at five files and 46 cases.
        # Final reconciliation on 273e890f2: four already-present sources are
        # newly enrolled, the fail-closed gate is new (+5 specs), and upstream
        # 11cea6789 contributes the six pinned develop-selection specs above.
        # The e106faf6 runtime-loader edits add cases only, not specs.
        # This branch adds the linked-worktree regression pinned above: one
        # source with three independently cataloged and statically scanned
        # cases, moving 1236 -> 1237 specs.
        #
        # 1237 -> 1239. Regenerating the graph enrolls exactly two sources,
        # both pinned individually in `expected_enrollments` above:
        #   + tests/integration/
        #       t_develop_all_refuses_to_report_an_absent_checkout.nim   (1)
        #     the post-condition this change adds to `repro develop --all`.
        #   + tests/integration/t_branch_fork_clones_root_submodules.nim (1)
        #     ALREADY on disk and already passing, but absent from the
        #     checked-in generated graph — so it was never built and never run
        #     in CI. Regeneration recovers it. It is called out separately
        #     because it is not this change's subject: folding it into the
        #     "one new test" story would be exactly the unattributed aggregate
        #     adjustment these per-source pins exist to prevent.
        #
        # 1239 -> 1216. Suite-Modernization M4's first consolidation batch
        # folds the 24 `libs/repro_solver/tests/` pure-unit sources into the
        # single shared binary `tests/bundles/bundle_repro_solver_pure_unit.nim`
        # (-24 members, +1 bundle = -23). This is the ONE count that is
        # SUPPOSED to fall: the whole point of consolidation is fewer binaries.
        # The count that must NOT fall is `nim_total` below, and it does not —
        # the bundle's `--list-json` reports all 82 of its members' cases, so
        # 6916 is unchanged. A batch that moved this number without holding
        # that one would be dropping cases, which is the failure mode the
        # catalog authority exists to catch.
        # 1216 -> 1217: the solver-input rendering order-independence
        # regression, one source with nine cases.
        #
        # Merged with `dev`. MEASURED on the merged tree with
        # `parse_repro_tests`, which is a pure read of `repro_tests.nim` and
        # needs nothing built: 1234.
        #
        # It is stated as a measurement and not as `1240 - 24 + 2` because
        # that arithmetic does not reach it. The `1240` above was already
        # stale: `dev`'s own tip measures 1256 declared Nim sources against a
        # pin that still said 1240. This whole assertion sits behind an
        # earlier one that dies in any tree without a full build, so sixteen
        # enrolments reached `dev` without ever moving it. Composing a new
        # pin out of a stale one would have carried that error forward and
        # attributed it to this branch.
        #
        # This branch's own delta is separately checked and is exactly -22:
        # 24 `libs/repro_solver/tests/` sources leave, the bundle and the
        # solver-input regression arrive. 1256 - 22 = 1234.
        #
        # 1234 -> 1235: the develop-mode source-identity regression,
        # `libs/repro_dsl_stdlib/tests/`
        # `t_develop_dependency_source_is_read_not_solved.nim`. Regenerated
        # with `scripts/generate_test_edges.nim`, which reported exactly one
        # new Nim test and no other movement.
        # Upstream 4294d5763 adds one standalone dependency-rerun cache test.
        # Upstream 84dd86a35 then adds the three membership-model sources
        # pinned above, so the regenerated graph contains 1240 Nim sources.
        #
        # 1240 -> 1243: Named-Lock-Files NLF-M3 enrols three regressions for
        # the committed lock becoming a PIN rather than a bias, all under
        # `libs/repro_dsl_stdlib/tests/`:
        #   t_committed_lock_pins_versions.nim
        #   t_committed_lock_variants_are_hard.nim
        #   t_unsatisfiable_lock_reports_conflict.nim
        # Regenerated with `scripts/generate_test_edges.nim`, which reported
        # 1243 Nim tests and no other movement.
        #
        # THE LEDGER ABOVE ENDS HERE, and the pin it justified is gone.
        #
        # It said `len(nim_specs) == 1243` while the tree declared 1399, and
        # it could not be observed to be wrong: this whole method runs behind
        # `require_fully_built_test_tree`, so in every working checkout the
        # assertion was skipped rather than evaluated. Worse, the same test
        # asserted BOTH `len(nim_specs) == 1243` and, further down,
        # `declared_nim_count == 1240` together with
        # `len(nim_specs) == declared_nim_count`. Those three cannot hold at
        # once on any tree. A contradiction survived in a checked-in gate
        # because nothing ever ran it.
        #
        # Replacing it with `== 1399` would buy one week. The number is not
        # the property. The property is that the generated graph and the
        # checked-in per-source baseline describe the SAME set of test
        # sources — that is what "no test may silently leave the suite"
        # means — and that relation is checkable on any tree, needs nothing
        # built, and cannot go stale without something real having moved.
        #
        # The baseline is `scripts/reprobuild-suite-static-case-counts.tsv`,
        # one row per declared source, refreshed by
        # `--write-static-case-counts` and gated before every push by
        # `scripts/check_suite_case_counts.sh`. Dropping a source still fails
        # loudly — in `StaticCaseCountBaselineTests`, which never skips, and
        # in the pre-push hook — and it fails naming the file rather than
        # naming an integer nobody can attribute.
        recorded_specs = inventory.load_static_case_counts(REPO_ROOT)
        self.assertEqual(
            len(nim_specs),
            sum(
                1
                for language, _ in recorded_specs.values()
                if language == "nim"
            ),
        )
        # Per source, not merely in count: two offsetting errors sum to the
        # same total. `StaticCaseCountBaselineTests` asserts the same
        # membership without a built tree; asserting it here as well is what
        # makes the aggregates below attributable to a set this method has
        # itself checked.
        self.assertEqual(
            {spec.source for spec in nim_specs},
            {
                source
                for source, (language, _) in recorded_specs.items()
                if language == "nim"
            },
        )
        # The Python side stays enumerated by NAME rather than by count.
        # A count would not say which current policy gate had gone.
        self.assertEqual(
            {spec.source for spec in python_specs},
            {
                "tests/integration/test_nix_daemon_cache.py",
                "tests/test_dev_env_m9_policy.py",
                "tests/unit/test_build_report_attribution.py",
                "tests/unit/test_ci_bootstrap_logs.py",
                "tests/unit/test_ci_reconcile_lock_credentials.py",
                "tests/unit/test_ci_suite_coverage.py",
                "tests/unit/test_ci_test_budget.py",
                "tests/unit/test_cmake_generator_competitiveness_bench.py",
                "tests/unit/test_cmake_prereq_sdk.py",
                "tests/unit/test_continuous_benchmarking_policy.py",
                "tests/unit/test_ct_test_surface_addressability.py",
                "tests/unit/test_dev_shell_hook_scope.py",
                "tests/unit/test_generated_artifact_merge_policy.py",
                "tests/unit/test_graph_owned_test_artifacts.py",
                "tests/unit/test_install_nix_paths.py",
                "tests/unit/test_lint_gate_ordering.py",
                "tests/unit/test_nix_daemon_descriptors.py",
                "tests/unit/test_package_root_anchor.py",
                "tests/unit/test_prune_undeclared_test_binaries.py",
                "tests/unit/test_publish_surface_routing.py",
                "tests/unit/test_regenerate_suite_artifacts.py",
                "tests/unit/test_release_native_packages.py",
                "tests/unit/test_release_smoke_dev_exec.py",
                "tests/unit/test_reprobuild_suite_inventory.py",
                "tests/unit/test_source_revision.py",
                "tests/unit/test_suite_drift_attribution.py",
                "tests/unit/test_wrapper_default_provenance.py",
            },
        )

        nim_total = sum(
            item["sourceCaseCount"]
            for item in data["tests"]
            if item["language"] == "nim"
        )
        python_total = sum(
            item["sourceCaseCount"]
            for item in data["tests"]
            if item["language"] == "python"
        )
        implicit_framework_sources = []
        for spec in nim_specs:
            source = (REPO_ROOT / spec.source).read_text(
                encoding="utf-8", errors="replace"
            )
            has_std_unittest = (
                re.search(
                    r"(?m)^[ \t]*import[ \t]+std[ \t]*/[ \t]*unittest\b",
                    source,
                )
                is not None
                or re.search(
                    r"(?ms)^[ \t]*import[ \t]+std[ \t]*/[ \t]*"
                    r"\[[^\]]*\bunittest\b[^\]]*\]",
                    source,
                )
                is not None
            )
            has_parallel_unittest = (
                re.search(
                    r"(?m)^[ \t]*import[ \t]+ct_test_unittest_parallel\b",
                    source,
                )
                is not None
            )
            if (
                not has_std_unittest
                and not has_parallel_unittest
                and inventory.count_nim_cases(source)["caseCount"] > 0
            ):
                implicit_framework_sources.append(spec.source)
        # This is intentionally independent from the token scanner. It pins
        # that every statically counted source imports either std/unittest or
        # reprobuild's declared protocol provider directly. Upstream
        # a2e203d56 deliberately moved the portable platform gates to the
        # latter; an implicit import/re-export must still fail this audit.
        self.assertEqual(implicit_framework_sources, [])
        # Language totals and the overall total. These are the aggregate
        # backstop for the per-source pins above, not a substitute for them.
        #
        # 6786 -> 6820 nim: reconciled line by line in the comment above
        # (static effect of the M2 step-2 edits, +9 for three new files,
        # +80 for the static-vs-catalog correction, -1 for dropping the
        # quarantined source's static fallback). Python keeps the static
        # `unittest` scan because Python files have no built binary.
        #
        # 6834 -> 6847: `0b9205f7`, reconciled beside the spec-count pin —
        # +5 and +4 for the two sources it added, +4 for the four cases it
        # added to `t_branch_forks_new_workspace_on_feature_branch.nim`, and
        # 0 for its six renames. All three are pinned per source in
        # `expected_enrollments` above.
        #
        # 6844 -> 6848: the four cases of
        # `t_protocol_document_survives_suite_body_echo.nim`, pinned per
        # source in `expected_enrollments` above.
        #
        # 6847/6848 -> 6854/6855: the seven one-case develop sources listed
        # beside the spec-count pin. `7e503ddd2` then adds the third catalog
        # case to `t_sync_clones_commit_pinned_repo.nim` on both hosts, giving
        # 6855/6856; its exact mapping is pinned above. `391a892a4` adds the
        # same five catalog cases on both hosts, giving 6860/6861. The exact
        # Linux-vs-Darwin delta remains +1 and is independently derived from
        # every platform-exclusive qualified case below.
        # e106faf6 adds three pinned runtime-loader cases; the four recovered
        # enrollments add 29; legacy-wire + fail-closed add two host-visible
        # cases; 11cea6789 adds six. Darwin/Linux therefore move 6860/6861 to
        # 6900/6901. The linked-worktree source adds the same three catalog
        # cases on both platforms, producing the final 6903/6904.
        #
        # 6903/6904 -> 6906/6907: the three M19b publication cases added to
        # `t_workspace_post_commit_lock_refresh_is_best_effort.nim`, pinned
        # per source in `expected_enrollments` above. Recomputed, not bumped:
        # read out of a live `build_inventory` with that binary REBUILT first
        # (a count read from a stale binary agrees with a stale pin forever).
        # `len(nim_specs)` and the catalog bucket below are unchanged — the
        # change enrols no new source, it grows an existing one. All three
        # cases are unconditional, so the Linux-vs-Darwin delta stays +1 and
        # `assert_linux_darwin_catalog_delta_is_exact` is untouched.
        #
        # 6906/6907 -> 6907/6908: the one discarded-checkout case added to
        # `t_sync_clones_commit_pinned_repo.nim`, pinned per source in
        # `expected_enrollments` above. It arrived without either aggregate
        # moving, which is what that recompute repaired. Recomputed, not
        # bumped: that binary was rebuilt first and the number read out of a
        # live `build_inventory` (`nim_total` 6908 on Linux, with 1237 specs,
        # no missing binary and nothing source-newer-than-binary). The case is
        # unconditional, so the Linux-vs-Darwin delta is still +1.
        #
        # 6907/6908 -> 6909/6910: the two RA-30 anchoring cases added to
        # `t_workspace_post_commit_lock_refresh_is_best_effort.nim`, pinned per
        # source in `expected_enrollments` above. Recomputed the same way —
        # read out of a live `build_inventory` after rebuilding that binary,
        # never bumped by the size of the diff. On the rebase onto the repaired
        # base the whole measurement was taken again rather than the +2 carried
        # arithmetically over a moved baseline. Both cases are unconditional
        # too, so the Linux-vs-Darwin delta is still +1.
        #
        # 6909/6910 -> 6911/6912: the two one-case sources the graph
        # regeneration enrols, pinned per source in `expected_enrollments`
        # above — the `develop --all` post-condition (+1) and the recovered
        # `t_branch_fork_clones_root_submodules.nim` (+1). Recomputed, not
        # bumped: both binaries were built and each reported one case through
        # its own `--list-json`; the static scan agrees on both. Both are
        # unconditional, so the Linux-vs-Darwin delta is still +1.
        #
        # 6911/6912 -> 6913/6914: the two RA-31 cases added to
        # `t_workspace_post_commit_lock_refresh_is_best_effort.nim`, pinned per
        # source in `expected_enrollments` above. Recomputed, not bumped: that
        # binary was rebuilt first and the number read out of a live
        # `build_inventory` (`nim_total` 6914 on Linux, with 1244 specs, no
        # missing binary and nothing source-newer-than-binary). The catalog sum
        # over the REBUILT BINARIES independently reads 6914 too. Both cases
        # are unconditional, so the Linux-vs-Darwin delta is still +1.
        #
        # 6913/6914 -> 6915/6916: NOT this branch's doing. `5688d28e` added two
        # cases to `libs/repro_project_dsl/tests/test_library_macro.nim`
        # (`exportedPath survives to the emitted LibraryDef` and `an unset
        # exportedPath stays empty`) without moving either aggregate — the same
        # shape of omission `f3319113` made. It was invisible until now because
        # `build/test-bin/test_library_macro` had not been rebuilt: the stale
        # binary reported 8 cases, the pin said 8's worth, and the two agreed
        # with each other forever. The static scan of the SOURCE read 10 the
        # whole time, which is exactly the disagreement the two-surface design
        # exists to expose. Recomputed after rebuilding that binary: its own
        # `--list-json` now reports 10 and the catalog sum reads 6916, matching
        # the static scan's +2. Both cases are unconditional, so the
        # Linux-vs-Darwin delta is still +1.
        # 6915/6916 -> 6924/6925: the nine cases of the solver-input
        # order-independence regression. Read out of a live
        # `build_inventory` after rebuilding, not bumped arithmetically.
        #
        # 6915/6916 -> 6932/6933, SPECS 1239 -> 1240: the RA-32 suite,
        # `libs/repro_cli_support/tests/`
        # `t_lock_record_repo_component_is_one_path_segment.nim`, pinned per
        # source in `expected_enrollments` above. ONE purely additive
        # `repro_tests.nim` entry (regenerated with
        # `scripts/generate_test_edges.nim`, 1239 -> 1240 Nim tests) carrying
        # SEVENTEEN cases across TWO suites.
        #
        # Suite 1 (five) is the write/read path: component encoding at depth
        # four, publication of a slash-named repo, the refusal that names a
        # committed non-canonical record and its repair route, traversal +
        # reserved names, and encoder injectivity.
        #
        # Suite 2 (twelve) is refuse/report/repair: a stray that is NOT already
        # upstream not denying publication (the case the first version of this
        # suite avoided by pushing the stray first), an unresolvable twin not
        # denying publication, the publish moving and deleting nothing, the
        # append-only rule having NO exception (four commit shapes, two of them
        # the ones the withdrawn migration exception used to admit), the repair
        # verb planning without touching the store, refusing as a whole before
        # the first move, repairing into a chain that then publishes, refusing
        # an already-published record, every `locks/<project>/` reader using the
        # encoded component, and the two sibling backends' traversal. Two
        # more pin regressions found while reviewing this change: a refused
        # publish must not unstage the operator's own staged work (an empty
        # pathspec makes `git reset HEAD --` a FULL mixed reset), and the
        # repair must refuse a canonical PATH whose stem is not an object id
        # rather than rebuild a branch it knows would not publish.
        #
        # Recomputed, not bumped, on both surfaces independently: the freshly
        # built binary's own `--list-json` reports `"total":17,"suites":2`, and
        # the static scan of the SOURCE text (`count_nim_cases`) independently
        # reports `caseCount 17, suiteCount 2`. All seventeen cases are
        # unconditional, so the Linux-vs-Darwin delta is still +1.
        #
        # 6932/6933 -> 6933/6934: the one seed-distinctness case added to
        # `t_workspace_post_commit_lock_refresh_is_best_effort.nim`, pinned per
        # source in `expected_enrollments` above. It enrols no new source and
        # regenerates no `repro_tests.nim` entry, so `len(nim_specs)` and the
        # catalog bucket are unchanged; it grows an existing source by one.
        # Measured, not bumped, on both surfaces independently after rebuilding
        # that binary: its `--list-json` reports 13 cases in 2 suites and the
        # static scan of the source reports 13/2, so the delta is +1 on the
        # catalog aggregate and +1 on the static aggregate below. The case is
        # unconditional, so the Linux-vs-Darwin delta is still +1.
        #
        # A full-catalog read of `nim_total` was not available on the tree this
        # was measured on: 1143 of 1240 Nim specs had no built binary, so a
        # live `build_inventory` reports what the 81 built binaries enumerate
        # (154), not this total. The +1 is therefore attributed from the one
        # binary that WAS rebuilt for it, with the source's independent static
        # scan agreeing — the two-surface rule this file is built on — rather
        # than read off an aggregate the tree could not produce.
        #
        # Merged with this branch's +9: `dev` reached 6933/6934 and the
        # solver-input order-independence regression contributes nine cases
        # that `dev` never saw, so the merged total is 6942/6943. The two
        # contributions are disjoint sources and each is attributed on both
        # surfaces independently — `dev`'s +18 above, this branch's +9 from
        # `t_solver_inputs_render_order_independent.nim` — and the M4
        # consolidation contributes ZERO here by construction: the bundle's
        # `--list-json` reports all 82 of its members' cases, which is the
        # invariant that batch exists to hold. All nine cases are
        # unconditional, so the Linux-vs-Darwin delta is still +1.
        #
        # NOT FRESHLY MEASURED, and unlike every other pin in this method it
        # could not be: it is the sum over BUILT BINARIES' `--list-json`, so
        # producing it needs the whole ~1234-binary build phase. The two pins
        # above were re-measured and both turned out stale on `dev` by 16 and
        # 18 respectively; this one is composed from `dev`'s 6933/6934 plus
        # this branch's independently attributed +9, so it is very likely
        # stale by a similar unattributed amount inherited from `dev`.
        #
        # Recording that rather than presenting the composition as a
        # measurement, because the only thing worse than a stale pin is a
        # stale pin that reads as if someone had checked it.
        #
        # 6942/6943 -> 6953/6954: the eleven cases of the develop-mode
        # source-identity regression. This delta IS measured, on both surfaces
        # independently and after building the binary: its own `--list-json`
        # reports `"total": 11, "suites": 4`, and the static scan of the
        # source reports 11 in the baseline TSV. All eleven are
        # unconditional, so the Linux-vs-Darwin delta is still +1. The BASE it
        # is added to remains the composed number described above.
        # Freshly measured base: 7079 catalog cases on Darwin, including
        # upstream 4294d5763's one new case. Upstream 84dd86a35 contributes
        # 15 independently scanned/cataloged cases: 14 in its three new
        # sources and one added to the existing schema-round-trip source.
        # The independently pinned platform-qualified census retains the
        # exact one-case Linux delta.
        #
        # +21: Named-Lock-Files NLF-M3's three lock-pinning regressions, 8 + 7
        # + 6 cases. ATTRIBUTED FROM THE STATIC SCAN, not from a live catalog
        # read: `nim_total` here is the sum over BUILT BINARIES' `--list-json`,
        # and the three new binaries are built by the suite's own edges, which
        # a tree without a full build does not have. The static baseline TSV
        # was regenerated and reports exactly 8 / 7 / 6 for the three sources,
        # and every case is unconditional, so the Linux-vs-Darwin delta is
        # still +1. Recorded as an attribution rather than presented as a
        # measurement, on the same principle as the composed base above.
        # The Nix-daemon host-loader regression adds one unconditional case
        # to an existing source, so the platform delta remains exactly one.
        #
        # ------------------------------------------------------------------
        # SUPERSEDED, and kept because the retraction below only makes sense
        # against it. Everything from here to "THE LITERAL IS NOW REMOVED TOO"
        # is the previous pass's argument for keeping one integer, together
        # with the measurement it rested on. It survived exactly one upstream
        # week.
        # ------------------------------------------------------------------
        # THIS ONE STAYS NUMERIC, and it is the only aggregate in this method
        # that does. The three that surrounded it were removed or made
        # relational because each was a restatement of something the tree
        # already records per source. This one is not: it is the sum over the
        # BUILT BINARIES' own `--list-json`, and NO checked-in artefact
        # records that surface per source. The static baseline TSV cannot
        # stand in for it — on this tree 65 of the 1,398 catalog-counted
        # sources disagree with their static scan, by a net 94 cases, and
        # every one of those disagreements is legitimate: a `for` loop
        # registering 71 cases the scanner reads as one declaration, a
        # wrapper template the scanner cannot see at all, a `when`/`else`
        # pair whose branches the scanner sums but only one of which
        # registers. Deriving this total from the static scan would therefore
        # require a 65-row correction table that itself needs regenerating on
        # every `when`-branch edit, which is the churn this pass is removing,
        # not a cure for it.
        #
        # So it is kept, and its cost is stated instead of hidden: it can be
        # produced only from a complete build of all 1,399 test binaries plus
        # a `--list-json` probe of each, and it will go stale between two such
        # builds. What makes that acceptable is that it is now the ONLY thing
        # in this method that can, and that it no longer sits behind pins that
        # were stale for a different, avoidable reason.
        #
        # MEASURED, not composed: a live `build_inventory` on a tree where
        # `repro build .#test-builds` reported built=1401/1401 with zero
        # failures, all 1,399 declared binaries present, none source-newer-
        # than-binary, and `countSourceCounts` = 1,398 catalog / 1 quarantined
        # / 5 static (the five Python files). The value it read was 7,947 on
        # Linux; the previous pin said 7,119, which is what 828 unattributed
        # cases across roughly 160 unattributed sources look like when nothing
        # ever evaluates the assertion.
        #
        # THE LITERAL IS NOW REMOVED TOO, and the reasoning above is retracted
        # on one point of fact. It said "NO checked-in artefact records that
        # surface per source". That was wrong:
        # `benchmarks/reports/reprobuild-suite-m0-inventory.json` records
        # `countSource` and `sourceCaseCount` for all ~1,450 entries, and
        # `sourceCaseCount` on a catalog-counted entry IS the built binary's
        # own `--list-json` total for that source. The surface was checked in
        # the whole time.
        #
        # What was actually missing was not a record but a CHECK: nothing
        # compared that artifact to anything, `inventory_data()` builds a live
        # inventory, and so the file sat six commits stale while every
        # assertion in this class passed. An unverified record is not a record
        # you may derive from, and treating it as one is how a literal gets
        # replaced by something worse than a literal.
        #
        # That check now exists —
        # `test_the_tracked_inventory_is_current_with_this_tree`, above, holds
        # the artifact to a live inventory per entry on a fully built tree,
        # which is the same place and the same build this literal needed.
        # With it, the pin has moved there in its strongest form: not one
        # integer but the whole `{source: (countSource, sourceCaseCount)}` map,
        # so a change of 828 cases across 160 sources — the size of the drift
        # the last reconciliation found — cannot present as one number nobody
        # can attribute.
        #
        # The second data point the re-examination asked for is decisive on
        # its own. Twelve upstream PRs moved the tree between one
        # reconciliation and the next; the entry set went 1,399 -> 1,441 and
        # the static scan 8,025 -> 8,317. A hand-typed 7,947 does not survive
        # that, and re-measuring it costs a four-hour build to produce a value
        # whose only reader is an equality that the per-source map already
        # states more precisely.
        #
        # `assert_linux_darwin_catalog_delta_is_exact` is untouched and still
        # DERIVES the Linux/Darwin delta from the platform-qualified census
        # rather than asserting it as a constant; it no longer has a
        # `expected_nim_total` Darwin arm to carry, and it never needed one.
        #
        # The total is the sum of what the BINARIES report, with nothing
        # imputed for a binary that could not report. Kept — and now the only
        # statement of the aggregate here — so a future re-introduction of the
        # static fallback fails at this line.
        self.assertEqual(
            nim_total,
            sum(
                len(item.get("catalogCases", []))
                for item in data["tests"]
                if item["language"] == "nim"
                and item["countSource"] == "catalog"
            ),
        )
        # 31 -> 35: this file is itself one of the four enumerated Python
        # test files, and the catalog rework added four test methods to it:
        #   test_catalog_counts_match_each_binary_list_surface
        #   test_catalog_quarantine_is_pinned_by_size_and_membership
        #   test_static_fallback_is_labelled_when_a_binary_is_absent
        #   test_tracked_artifact_is_path_stable_and_carries_no_body_hashes
        #
        # 35 -> 41: the probe-gate and artifact-stability fixes add six
        # more (one of the four above was renamed, not added):
        #   test_catalog_index_memo_is_keyed_by_the_spec_set
        #   test_only_successful_probes_are_ever_cached
        #   test_environmental_probe_failure_aborts_instead_of_quarantining
        #   test_probe_never_runs_a_test_binary_inside_the_repository
        #   test_no_cache_flag_exists_and_reaches_the_catalog_index
        #   test_absolute_paths_are_redacted_to_their_basename
        # (`test_static_fallback_is_labelled_when_a_binary_is_absent` became
        #  `test_missing_binary_is_its_own_label_not_plain_static`.)
        #
        # 41 -> 42: holding the TRACKED MARKDOWN to the same stability rule
        # as the tracked JSON adds one more:
        #   test_tracked_markdown_report_is_stable_across_hosts_and_builds
        #
        # 43 -> 46: `tests/unit/test_package_root_anchor.py` adds three:
        #   test_fixtures_are_byte_identical_and_share_a_basename
        #   test_repository_declares_a_package_root_anchor_deliberately
        #   test_same_named_sources_in_different_directories_stay_distinct
        #
        # Python files have no built binary, so this number still comes from
        # the static `unittest` scan.
        #
        # 46 -> 47: `test_a_source_with_no_built_binary_contributes_nothing`
        # in this file — the rule-level guard for the `missing-binary` change.
        # Read out of a live `build_inventory` (`python_total` 47), not bumped.
        # 47 -> 50: the three cases pinning the stale-binary rule — that a
        # binary older than its source contributes nothing, that the detection
        # names both timestamps, and that summing an absent field raises
        # instead of returning zero. Read out of a live `build_inventory`
        # (`python_total` 50), not bumped.
        # 50 -> 51: `test_static_scan_follows_a_bundle_into_its_members` in
        # this file, the rule-level guard for M4's bundle expansion. This file
        # is itself one of the five counted Python test files, so a test added
        # here moves the suite's own totals — read out of a live
        # `build_inventory` (`python_total` 51), not bumped.
        # MEASURED on the merged tree: 69. Python sources have no built
        # binary, so this number is a static scan and is fully measurable in
        # a working checkout — there is no excuse for composing it.
        #
        # The `50`/`51` this replaces were both stale for the same reason as
        # `len(nim_specs)` above: `dev`'s tip measures 68 against a pin that
        # said 50. This branch adds exactly one Python case — the
        # bundle-expansion guard in this file — so 68 + 1 = 69, and the
        # measurement agrees with the attribution.
        #
        # THE LEDGER ABOVE ENDS HERE TOO. `69` was stale by nine — the tree
        # records 78 — and, like the spec count, it could not be observed to
        # be wrong from behind the built-tree guard.
        #
        # A Python entry's `countSource` is ALWAYS "static" (there is no
        # built binary to enumerate), so this aggregate is by construction
        # the sum of the same per-source static scan the checked-in baseline
        # records. Stating it that way is not a weakening: it is the identity
        # the literal was standing in for, and it moves itself when a Python
        # case is added and the baseline is regenerated — which the pre-push
        # hook already forces.
        self.assertEqual(
            python_total,
            sum(
                count
                for language, count in recorded_specs.values()
                if language == "python"
            ),
        )
        # …and the identity above is only meaningful because nothing else may
        # supply a Python count. Pinned separately so a future fallback that
        # imputed a number for a Python entry would fail here rather than
        # silently satisfy the sum.
        self.assertEqual(
            {
                item["countSource"]
                for item in data["tests"]
                if item["language"] == "python"
            },
            {"static"},
        )
        # 6856 -> 6862: -1 from the quarantined source no longer imputing a
        # static count, +7 from the new Python cases above.
        #
        # 6877 -> 6893 = 6847 nim + 46 python, and the two contributions are
        # kept apart deliberately because they come from different changes:
        #   +13 nim    `0b9205f7`: +5 and +4 for the two sources it added,
        #              +4 for the cases it added to an existing source; its
        #              six renames net to zero.
        #   +3 python  the package-root-anchor guard
        #              `tests/unit/test_package_root_anchor.py`.
        # Both halves are pinned separately above (`nim_total`,
        # `python_total`), so this aggregate is a backstop for them rather
        # than a place either delta can hide.
        #
        # The aggregate is `expected_nim_total` + 46 Python.
        # ``assert_linux_darwin_catalog_delta_is_exact`` pins every qualified
        # identity on both sides of that exact delta.
        #
        # The publication-reporting change moved it 6949/6950 -> 6952/6953 =
        # 6906/6907 nim + 46 python. All +3 was nim; the python half was
        # untouched, which is why the aggregate is stated relative to
        # `expected_nim_total` rather than as an independent literal that could
        # drift away from it.
        #
        # The discarded-checkout recompute moved it again, 6952/6953 ->
        # 6953/6954 = 6907/6908 nim + 46 python, and it moved without this line
        # being touched — which is the point of keeping it symbolic.
        #
        # The anchoring change moved it to 6955/6956 = 6909/6910 nim + 46
        # python. All +2 was nim (the two RA-30 anchoring cases); the python
        # half was untouched again, and this line still did not have to move
        # for it.
        #
        # The sibling-repos change moved it to 6957/6958 = 6911/6912 nim + 46
        # python — the two one-case sources the graph regeneration enrolled.
        #
        # The RA-31 recompute moved it again, 6957/6958 -> 6959/6960 =
        # 6913/6914 nim + 46 python, and it moved without this line being
        # touched — which is the point of keeping it symbolic.
        #
        # This change is the first in a while to move the PYTHON half instead:
        # 6962 -> 6963 = 6915/6916 nim + 47 python, the one new Python guard
        # for the `missing-binary` rule. The Nim half is untouched — the
        # `missing-binary` bucket is empty on a complete build, so making it
        # contribute zero changes no number on a tree that is fully built. That
        # is the point: the change is invisible until the build is incomplete,
        # which is exactly when the old behaviour was lying. The `+ 47` literal
        # is the python half only; the nim half stays symbolic so the two pins
        # cannot drift apart. Measured on the merged base rather than carried
        # arithmetically over it: `data["static"]["sourceCaseCount"]` on Linux
        # is 6963. (The nim half of that total moved under this branch while it
        # was open — see the `expected_nim_total` note — which is why it was
        # measured on the merged base instead of carried across.)
        #
        # The stale-binary rule moves the python half again, 47 -> 50, so the
        # aggregate measures 6966 = 6916 nim + 50 python on Linux. The NIM half
        # is deliberately untouched: a staleness check must not change any
        # count on a tree where nothing is stale, and this one does not. It DID
        # change them on the tree it was written on — three binaries were
        # behind their sources and `nim_total` came back 6884 until they were
        # rebuilt. That is the check working, not the pins moving.
        # M4's bundle-expansion guard adds one Python case in this file, so the
        # python half moves 50 -> 51 and the aggregate 6966 -> 6967. The NIM
        # half is again deliberately untouched: consolidating 24 sources into
        # one binary must not change any case count, and it does not.
        #
        # The `expected_nim_total + 69` form of this assertion is REMOVED, not
        # updated. It restated the line below with one half replaced by a
        # literal, so it could only ever fail in the one way the line below
        # already catches — and it carried a second, independently rotting
        # copy of the Python total to do it. One statement of a fact is a
        # gate; two statements of the same fact where one is a literal is a
        # gate plus a maintenance hazard.
        self.assertEqual(
            data["static"]["sourceCaseCount"], nim_total + python_total
        )
        # The static scan is retained per entry, and it is still pinned — but
        # by `scripts/reprobuild-suite-static-case-counts.tsv`, checked per
        # SOURCE in `StaticCaseCountBaselineTests`, not by a hand-typed total
        # here.
        #
        # What used to stand at this spot was `... == 6839`, the tail of an
        # eighty-line ledger reconciling every past bump. It did not work, and
        # the ledger is the evidence: the number could only be produced by a
        # full `build_inventory` over ~1240 built binaries, so no contributor
        # could regenerate it, and this assertion is not even REACHED in a
        # working tree — the same test dies earlier on `'missing-binary' !=
        # 'catalog'`. In CI it is reached at ~5h54m, after the build phase the
        # workflow's own budget note says usually consumes the job first.
        # Twenty-six statically visible cases reached `dev` without moving it.
        #
        # What survives, and is the reason this assertion is still here: the
        # cross-surface check. The baseline is scanned from the SOURCES, and
        # `nim_total` is enumerated from the BUILT BINARIES. Requiring the
        # inventory's own per-entry static scan to equal what the checked-in
        # baseline records means a scanner regression, or a spec
        # `build_inventory` silently drops, still fails here — while the
        # "which file moved" question is answered by a one-line diff instead
        # of by an integer nobody can attribute.
        #
        # Per ENTRY, not merely in aggregate: two offsetting errors sum to the
        # same total, and this document is the one place the source scan and
        # the binary catalog meet.
        recorded_static = inventory.load_static_case_counts(REPO_ROOT)
        self.assertEqual(len(data["tests"]), len(recorded_static))
        self.assertEqual(
            # This branch was written against the hand-typed aggregate that
            # used to stand here (`... == 6847`, 6838 + the nine solver-input
            # cases). `dev` replaced that aggregate with the per-ENTRY check
            # below while this branch was open, and the replacement is kept:
            # it is strictly stronger, and it is the surface the comment above
            # describes. The nine cases are therefore recorded per source in
            # `scripts/reprobuild-suite-static-case-counts.tsv` — refreshed
            # with `--write-static-case-counts`, which is a static scan and
            # needs nothing built — rather than folded into an integer.
            static_entry_baseline_mismatches(data["tests"], recorded_static),
            [],
        )

    def assert_runtime_compiler_flow_inventory(self, data):
        flows = data["staticallyDetectedRuntimeCompilerFlows"]
        by_source = {item["source"]: item for item in flows}
        explicit_sources = {
            item["source"]
            for item in flows
            if any(
                not pattern.startswith("repro-")
                for match in item["matches"]
                for pattern in match["patterns"]
            )
        }
        api_sources = {
            item["source"]
            for item in flows
            if any(
                pattern.startswith("repro-")
                for match in item["matches"]
                for pattern in match["patterns"]
            )
        }

        # Exact API-only consumers at 4f7d8624d7: each reaches an interface
        # artifact or provider compiler through a direct call or wrapper.
        provider_additions = {
            'tests/e2e/gm4b/t_e2e_home_profile_imports_contribution_catalog.nim',
            'tests/e2e/gm4b/t_e2e_home_profile_resolves_like_uses.nim',
            'tests/e2e/gm4c/t_e2e_home_profile_reaches_catalog_apps.nim',
            'tests/e2e/local-build-engine/t_e2e_repro_run_named_run_edge.nim',
            'tests/integration/t_interface_extraction_follows_the_selected_catalog.nim',
            'tests/integration/t_lease_reap_destroys_an_unlinked_type_over_a_session.nim',
            'tests/integration/t_lease_reap_session_transport_is_reachable_from_production.nim',
            'tests/integration/t_source_interface_openssl_runtime.nim',
            "tests/e2e/dev-env/t_e2e_provider_dev_env_implicit_floor.nim",
            "tests/e2e/dev-env/t_e2e_provider_dev_env_introspection.nim",
            "tests/integration/t_compiler_scratch_isolation.nim",
            "tests/integration/t_dev_env_artifact.nim",
            "tests/integration/t_rp1_provider_compile_edge_materializes.nim",
            "tests/integration/t_rp2_provider_session_invoke.nim",
            "tests/integration/t_rp5b_resource_driver_via_protocol.nim",
            "tests/integration/t_run_consumes_opaque_out_of_tree.nim",
            "tests/integration/t_run_consumes_session_store_out_of_tree.nim",
            "tests/integration/t_run_edge_session_resolver_auto.nim",
        }
        profile_additions = {
            'tests/e2e/gm7/t_e2e_home_apply_applies_declared_concerns.nim',
            'tests/e2e/m83/t_e2e_profile_compile_clang_first_run_published.nim',
            'tests/e2e/m83/t_e2e_profile_compile_ignores_ancestor_membership.nim',
            'tests/e2e/m83/t_e2e_profile_compile_staticread_payload_change.nim',
            'tests/e2e/m83/t_e2e_profile_resave_without_edit_does_not_recompile.nim',
            "libs/repro_profile_compile/tests/t_smoke_module_imports.nim",
            "libs/repro_profile_compile/tests/t_smoke_repro_profile_compile.nim",
            "libs/repro_profile_compile/tests/"
            "t_template_in_template_named_args.nim",
            "tests/e2e/m83/t_e2e_profile_modules.nim",
            "tests/e2e/m83/t_e2e_repro_profile_compile_via_action.nim",
        }
        equivalent_api_additions = {
            "libs/repro_interface_artifacts/tests/t_interface_artifact_provenance_is_recorded_by_the_lift.nim",
            "tests/e2e/m76/"
            "t_integration_stow_byte_identical_target_is_cache_hit.nim",
            "tests/integration/t_ti1_interface_artifact_edge.nim",
        }
        expected_additions = (
            provider_additions | profile_additions | equivalent_api_additions
        )
        self.assertEqual(api_sources - explicit_sources, expected_additions)

        for source in provider_additions:
            with self.subTest(provider_runtime_compiler_source=source):
                patterns = {
                    pattern
                    for match in by_source[source]["matches"]
                    for pattern in match["patterns"]
                }
                self.assertTrue(
                    patterns
                    & {
                        "repro-compile-provider-binary",
                        "repro-extract-interface",
                    }
                )
        for source in profile_additions:
            with self.subTest(profile_runtime_compiler_source=source):
                patterns = {
                    pattern
                    for match in by_source[source]["matches"]
                    for pattern in match["patterns"]
                }
                self.assertTrue(
                    patterns
                    & {
                        "repro-compile-profile-binary",
                        "repro-compile-profile-edge",
                    }
                )
        self.assertIn(
            "repro-compile-home-profile",
            {
                pattern
                for match in by_source[
                    "tests/e2e/m76/"
                    "t_integration_stow_byte_identical_target_is_cache_hit.nim"
                ]["matches"]
                for pattern in match["patterns"]
            },
        )
        self.assertIn(
            "repro-lift-interface-artifact",
            {
                pattern
                for match in by_source[
                    "tests/integration/t_ti1_interface_artifact_edge.nim"
                ]["matches"]
                for pattern in match["patterns"]
            },
        )

        # 042636f078 moved RP3's compiler work into five graph fixtures.
        # It must stay out of the runtime-compilation census while every
        # provider remains both produced and a typed dependency of the test.
        rp3_source = "tests/integration/t_rp3_bind_deps_and_sharing.nim"
        self.assertNotIn(rp3_source, by_source)
        graph = inventory.read_recipe_text(REPO_ROOT)
        references = re.search(
            r'TestGraphArtifacts\(\s*source:\s*"' + re.escape(rp3_source)
            + r'",\s*artifacts:\s*@\[(.*?)\]\)', graph, re.S
        )
        self.assertIsNotNone(references)
        for name in ("dep", "depv2", "consumer-a", "consumer-b", "plain"):
            action_id = "reprobuild.test_fixtures.rp3_provider_" + name.replace("-", "_")
            self.assertEqual(len(re.findall(
                r'actionId:\s*"' + re.escape(action_id) + r'"', references.group(1)
            )), 1)
            producer = (
                r'reprobuildTestFixturesActions\.add\(nim\.c\('
                r'(?:(?!reprobuildTestFixturesActions\.add).)*?'
                r'source\s*=\s*rp3FixtureRecipeRoot\s*&\s*"/' + re.escape(name) + r'/repro\.nim"'
                r'(?:(?!reprobuildTestFixturesActions\.add).)*?'
                r'binary\s*=\s*rp3FixtureProviderRoot\s*&\s*"/' + re.escape(name) + r'"'
                r'(?:(?!reprobuildTestFixturesActions\.add).)*?'
                r'actionId\s*=\s*"' + re.escape(action_id) + r'"'
            )
            self.assertEqual(len(re.findall(producer, graph, re.S)), 1)
        self.assertIn("repro-lift-interface-artifact", {
            pattern for match in by_source[
                "libs/repro_interface_artifacts/tests/t_interface_artifact_provenance_is_recorded_by_the_lift.nim"
            ]["matches"] for pattern in match["patterns"]
        })

        # The opaque-resource regression is pinned independently because it
        # landed after the original M0 report and exercises the same provider
        # materialization chain with a new resource representation.
        opaque = by_source[
            "tests/integration/t_run_consumes_opaque_out_of_tree.nim"
        ]
        self.assertTrue(opaque["matches"])
        self.assertEqual(opaque["class"], "integration")

        # Similar spellings in prose or fixture text are not runtime calls.
        self.assertNotIn(
            "tests/integration/"
            "t_rp5a_producer_exports_resource_contract_across_workspace.nim",
            api_sources,
        )
        self.assertNotIn(
            "tests/integration/"
            "t_sc_producer_exports_typed_cli_contract_across_workspace.nim",
            api_sources,
        )
        self.assertNotIn(
            "tests/e2e/m83/t_e2e_phase_g_action_edges.nim",
            api_sources,
        )

        # Derive the aggregate from independently pinned detector partitions.
        # Four sources have both a compiler command and an API flow, so
        # summing the two partitions would count those sources twice.
        cleanup_source = (
            "tests/integration/"
            "t_repro_test_runner_process_group_cleanup.nim"
        )
        self.assertIn(cleanup_source, explicit_sources)
        # 48 -> 50. Unrelated to the catalog rework (which does not touch
        # compiler-flow detection at all): M2 step 2 adds two new test
        # sources that each drive a real compiler, and both are new files
        # rather than changes to an already-counted source. Recomputed
        # against the HEAD content of every changed file: the HEAD-state
        # explicit set is exactly 48, the working-tree set is exactly 50,
        # the difference is exactly these two, and nothing left the set.
        #
        # 50 -> 51: the runner reporting-contract test compiles its own
        # fixtures with a real `nim c`, exactly as the two sources above
        # do. One new file, no already-counted source changed, and the
        # explicit/api intersection below is untouched.
        #
        # 51 -> 52: the M2 step-1 catalog-selection test, by the same
        # argument again — it compiles its own fixtures with a real
        # `nim c` (twice, to produce the edited rebuild). One new file, no
        # already-counted source changed, intersection untouched.
        #
        # 52 -> 53: the suite-body-echo protocol regression test, by the
        # same argument once more — it compiles its `tests/fixtures/
        # protocol-echo/` fixture with a real `nim c`, and rebuilds
        # `repro_test_runner` when that binary is older than its source.
        # One new file, no already-counted source changed, intersection
        # untouched. Recomputed from a live `build_inventory`, not bumped.
        for added in (
            "tests/integration/"
            "t_repro_test_runner_consumes_result_document.nim",
            "tests/integration/"
            "t_repro_test_runner_suiteless_case_round_trip.nim",
            "tests/integration/"
            "t_repro_test_runner_reporting_contract.nim",
            "tests/integration/"
            "t_repro_test_runner_catalog_selection.nim",
            "tests/integration/"
            "t_protocol_document_survives_suite_body_echo.nim",
        ):
            with self.subTest(added_explicit_source=added):
                self.assertIn(added, explicit_sources)
        #
        # THE THREE SIZE LITERALS HERE ARE REPLACED — `len(explicit_sources)
        # == 53`, `len(api_sources) == 21` and `derived_total == 71` — and the
        # reason is the most direct evidence in this file that a literal is
        # the wrong instrument for this job.
        #
        # The CHECKED-IN inventory artifact at this branch's base already
        # recorded 63 explicit / 21 api / 81 union. The literals said 53 and
        # 71. Both are produced by the same command from the same source
        # scan, so the artifact and the assertion that is supposed to guard it
        # had been ten sources apart, and neither noticed: the artifact is
        # regenerated by hand and checked by nothing, and this method only
        # runs on a fully built tree. The pin was not merely stale, it was
        # raising a false alarm about a document that was right.
        #
        # So the live partition is pinned against the artifact, per source.
        # That gives the detector's yield the same shape as the case-count
        # baseline: a change in what it finds fails here NAMING the sources,
        # and is repaired by regenerating the artifact and committing a diff a
        # reviewer can read. The detector is declared non-exhaustive
        # (asserted below), so its yield is a measurement that moves — which
        # is exactly the thing an integer in a test file cannot track.
        recorded_flows = json.loads(
            (REPO_ROOT / inventory.DEFAULT_JSON).read_text(encoding="utf-8")
        )["staticallyDetectedRuntimeCompilerFlows"]
        recorded_explicit = {
            item["source"]
            for item in recorded_flows
            if any(
                not pattern.startswith("repro-")
                for match in item["matches"]
                for pattern in match["patterns"]
            )
        }
        recorded_api = {
            item["source"]
            for item in recorded_flows
            if any(
                pattern.startswith("repro-")
                for match in item["matches"]
                for pattern in match["patterns"]
            )
        }
        self.assertEqual(explicit_sources, recorded_explicit)
        self.assertEqual(api_sources, recorded_api)
        self.assertEqual(
            explicit_sources & api_sources,
            {
                "tests/integration/"
                "t_extension_type_lifted_and_consumed.nim",
                "tests/integration/"
                "t_project_interface_artifact_import_modes.nim",
                "tests/integration/t_ti3_fingerprint_split.nim",
                "tests/unit/t_m9r13a_provider_compile_sharing.nim",
            },
        )
        derived_total = len(explicit_sources | api_sources)
        # 66 -> 68: the same two new M2 step-2 sources. The three-source
        # explicit/api intersection pinned above is unchanged, so the union
        # moves by exactly the two added explicit sources. 68 -> 69 for
        # the reporting-contract source, by the same argument, and
        # 69 -> 70 for the catalog-selection source, likewise. 70 -> 71
        # for the suite-body-echo protocol regression test, likewise again:
        # it is an explicit-compiler source, it is not in the intersection
        # pinned above, so the union moves by exactly one.
        #
        # The `== 71` literal is gone for the reason given above; the union is
        # now derived from the same artifact-pinned partitions, and the two
        # assertions that carry content are kept: the flow list has exactly
        # one entry per detected source (no source detected twice, none
        # dropped between detection and reporting), and the detector still
        # declares itself non-exhaustive, so a future change cannot quietly
        # start claiming completeness it has not earned.
        self.assertEqual(
            derived_total, len(recorded_explicit | recorded_api)
        )
        self.assertEqual(len(flows), derived_total)
        self.assertFalse(data["runtimeCompilerFlowDetection"]["exhaustive"])
        self.assertEqual(
            data["performanceAssessment"]["observedStructuralFacts"][
                "staticallyDetectedRuntimeCompilerFlowTests"
            ],
            derived_total,
        )

    def test_warm_monitor_shim_probe_is_portable_and_requires_an_artifact(self):
        probe = REPO_ROOT / "scripts" / "monitor_shim_probe.sh"
        probe_source = probe.read_text(encoding="utf-8")
        self.assertNotIn("compgen", probe_source)
        runner_source = (REPO_ROOT / "scripts" / "run_tests.sh").read_text(
            encoding="utf-8"
        )
        self.assertIn("source scripts/monitor_shim_probe.sh", runner_source)
        self.assertIn(
            'repro_monitor_shim_available "build/lib"', runner_source
        )
        self.assertNotIn("compgen", runner_source)

        bash = subprocess.check_output(
            ["bash", "-c", "command -v bash"], text=True
        ).strip()
        with tempfile.TemporaryDirectory(prefix="repro-m0-shim-probe-") as tmp:
            lib_dir = Path(tmp) / "lib"
            lib_dir.mkdir()
            env = os.environ.copy()
            env["PATH"] = ""

            missing = subprocess.run(
                [bash, str(probe), str(lib_dir)], env=env, check=False
            )
            self.assertNotEqual(missing.returncode, 0)

            # A matching directory is not a reusable library artifact.
            (lib_dir / "librepro_monitor_shim.fake-dir").mkdir()
            directory_only = subprocess.run(
                [bash, str(probe), str(lib_dir)], env=env, check=False
            )
            self.assertNotEqual(directory_only.returncode, 0)

            shim = lib_dir / "librepro_monitor_shim.so"
            shim.write_bytes(b"fixture")
            reusable = subprocess.run(
                [bash, str(probe), str(lib_dir)], env=env, check=False
            )
            self.assertEqual(reusable.returncode, 0)

    # -----------------------------------------------------------------
    # Parallelism policy (scripts/test_parallelism.sh)
    # -----------------------------------------------------------------
    #
    # The helper is a pure function of (cores, available memory,
    # CI-or-not), so it is tested by calling it — real bash, real
    # arithmetic, no stub. Every number below is the POLICY, asserted as
    # an exact table rather than an inequality: a cap nobody can name is
    # a cap nobody can review, and the previous version of this file was
    # throttling a 32-core workstation to the profile of the smallest CI
    # runner precisely because no test said what the numbers were for.

    def _parallelism(self, func, *args):
        helper = REPO_ROOT / "scripts" / "test_parallelism.sh"
        bash = subprocess.check_output(
            ["bash", "-c", "command -v bash"], text=True
        ).strip()
        script = 'set -euo pipefail; source "$1"; shift; "$0" "$@"'
        output = subprocess.check_output(
            [bash, "-c", script, func, str(helper), *[str(a) for a in args]],
            text=True,
        )
        return int(output.strip())

    def test_build_parallelism_keeps_the_conservative_ladder_when_unverifiable(
        self,
    ):
        # No memory figure means the host's capacity was not measured, and
        # an unmeasured host must not be handed a larger share. This is the
        # behaviour every host had before the budget existed, and it is
        # what CI and Windows still get; it is pinned here so a future
        # change to the memory-aware path cannot quietly move it.
        cases = {
            "invalid": 1,
            "0": 1,
            "1": 1,
            "2": 1,
            "7": 3,
            "8": 4,
            "23": 4,
            "24": 8,
            # cores/2 is 16 at 32 and 32 at 64; the 16 ceiling binds at both.
            "32": 16,
            "64": 16,
        }
        for cores, expected in cases.items():
            with self.subTest(cores=cores):
                self.assertEqual(
                    self._parallelism(
                        "reprobuild_default_test_build_parallelism", cores
                    ),
                    expected,
                )

    def test_build_parallelism_uses_real_host_capacity_off_ci(self):
        # (cores, available MiB) -> workers, on a developer host.
        #
        # The 32-core row is the load-bearing one. At 143 GiB available the
        # memory term does not bind, so the budget is three quarters of the
        # machine: 24 workers — the configuration measured at 1h25m for all
        # 1182 test-build actions, against 4h00m and an INCOMPLETE build at
        # the old ceiling of 8. The constraint the old cap named was memory
        # and it never once consulted memory.
        cases = {
            (32, 143000): 24,
            (64, 512000): 48,
            (16, 65536): 12,
            (8, 65536): 6,
            (4, 8192): 3,
            # Memory binds, not cores: a 32-core host with 8 GiB free gets
            # four workers, well UNDER the conservative ladder's 16. Keeping
            # small hosts safe is the same rule, not an exception to it.
            (32, 8192): 4,
            (32, 2048): 1,
            # Never zero, whatever the inputs.
            (1, 512): 1,
        }
        for (cores, mem_mb), expected in cases.items():
            with self.subTest(cores=cores, mem_mb=mem_mb):
                self.assertEqual(
                    self._parallelism(
                        "reprobuild_default_test_build_parallelism",
                        cores,
                        mem_mb,
                        "local",
                    ),
                    expected,
                )

    def test_ci_keeps_the_conservative_ladder_even_with_memory(self):
        # `nproc` on the shared bare-metal CI host reports the whole machine
        # while a dozen runner instances contend for it, so a host-derived
        # budget overstates one job's share by an order of magnitude. Under
        # CI the ladder applies no matter how much memory is free; CI that
        # wants more sets REPROBUILD_MAX_PARALLELISM explicitly.
        for cores, mem_mb, expected in [
            (32, 143000, 16),
            (24, 143000, 8),
            (8, 65536, 4),
        ]:
            with self.subTest(cores=cores):
                self.assertEqual(
                    self._parallelism(
                        "reprobuild_default_test_build_parallelism",
                        cores,
                        mem_mb,
                        "ci",
                    ),
                    expected,
                )

    def test_test_threads_default_is_never_one_on_a_capable_host(self):
        # The execution-phase default used to be a literal 1, justified by
        # nested builds. Measured: 293 of 1183 cases in 3h57m at one worker
        # (~16h implied) versus 1183/1183 in ~3h25m at eight. Eight is also
        # the ceiling, because eight is the largest full-suite execution
        # ever measured — above it there is no evidence, only the runner's
        # record of false failures at sixteen.
        for cores, mem_mb, expected in [
            (32, 143000, 8),
            (64, 512000, 8),
            (16, 65536, 4),
            (8, 65536, 2),
            (4, 8192, 1),
            (1, 512, 1),
        ]:
            with self.subTest(cores=cores):
                self.assertEqual(
                    self._parallelism(
                        "reprobuild_default_test_threads", cores, mem_mb, "local"
                    ),
                    expected,
                )

    def test_execution_phase_respects_a_combined_budget(self):
        # The nested-build concern behind the old single-threaded default is
        # real: concurrency in the execution phase is test workers TIMES the
        # workers each nested `repro build` may use. The answer is to split
        # one budget, not to surrender the machine. Assert the product never
        # exceeds the budget, for every shape of host.
        for cores, mem_mb, mode in [
            (32, 143000, "local"),
            (64, 512000, "local"),
            (16, 65536, "local"),
            (8, 65536, "local"),
            (4, 8192, "local"),
            (4, 4096, "local"),
            (2, 8192, "local"),
            (1, 512, "local"),
            (32, 8192, "local"),
            (32, 143000, "ci"),
            (8, 65536, "ci"),
        ]:
            with self.subTest(cores=cores, mem_mb=mem_mb, mode=mode):
                budget = self._parallelism(
                    "reprobuild_worker_budget", cores, mem_mb, mode
                )
                threads = self._parallelism(
                    "reprobuild_default_test_threads", cores, mem_mb, mode
                )
                nested = self._parallelism(
                    "reprobuild_default_nested_build_parallelism",
                    cores,
                    mem_mb,
                    mode,
                )
                self.assertGreaterEqual(threads, 1)
                self.assertGreaterEqual(nested, 1)
                self.assertLessEqual(threads * nested, budget)

    def test_exclusive_phase_spends_the_whole_budget_on_one_case(self):
        # The runner's exclusive phase runs ~50 cases strictly one at a time,
        # on the main thread, before any worker thread exists. The divide that
        # produces `nested` assumes `threads` cases in flight; at one case in
        # flight the same `concurrent * nested <= budget` invariant permits the
        # entire budget, and anything less idles the host. Assert the identity
        # (exclusive == budget), the invariant at a divisor of one, and that
        # this is never a DERATING relative to the parallel phase.
        for cores, mem_mb, mode in [
            (32, 143000, "local"),
            (64, 512000, "local"),
            (16, 65536, "local"),
            (8, 65536, "local"),
            (4, 8192, "local"),
            (4, 4096, "local"),
            (2, 8192, "local"),
            (1, 512, "local"),
            (32, 8192, "local"),
            (32, 143000, "ci"),
            (8, 65536, "ci"),
        ]:
            with self.subTest(cores=cores, mem_mb=mem_mb, mode=mode):
                budget = self._parallelism(
                    "reprobuild_worker_budget", cores, mem_mb, mode
                )
                nested = self._parallelism(
                    "reprobuild_default_nested_build_parallelism",
                    cores,
                    mem_mb,
                    mode,
                )
                exclusive = self._parallelism(
                    "reprobuild_default_exclusive_build_parallelism",
                    cores,
                    mem_mb,
                    mode,
                )
                self.assertGreaterEqual(exclusive, 1)
                # One case in flight: the invariant still holds, by identity.
                self.assertLessEqual(1 * exclusive, budget)
                self.assertEqual(exclusive, budget)
                # Never worse than what the parallel phase hands a worker.
                self.assertGreaterEqual(exclusive, nested)

    def test_exclusive_budget_beats_the_divided_share_on_a_big_host(self):
        # The exact numbers this change exists for. On the 32-core/143 GiB
        # host the measured full-suite run spent 3h17m of its 8h40m in the
        # exclusive phase at nested=3 — BELOW the value a nested build gives
        # itself when the variable is absent entirely
        # (`buildMaxParallelismResolved` defaults to 8). Pin the policy so a
        # future edit cannot silently reintroduce the derating.
        budget = self._parallelism(
            "reprobuild_worker_budget", 32, 143000, "local"
        )
        threads = self._parallelism(
            "reprobuild_default_test_threads", 32, 143000, "local"
        )
        nested = self._parallelism(
            "reprobuild_default_nested_build_parallelism", 32, 143000, "local"
        )
        exclusive = self._parallelism(
            "reprobuild_default_exclusive_build_parallelism",
            32,
            143000,
            "local",
        )
        self.assertEqual((budget, threads, nested), (24, 8, 3))
        self.assertEqual(exclusive, 24)
        self.assertGreater(exclusive, nested)

    def test_available_memory_probe_reports_a_usable_number(self):
        # The policy is only host-aware if the host can actually be probed.
        # On Linux and macOS this must return a positive MiB figure; the
        # empty answer is reserved for platforms with neither /proc/meminfo
        # nor sysctl, where the conservative ladder takes over.
        helper = REPO_ROOT / "scripts" / "test_parallelism.sh"
        bash = subprocess.check_output(
            ["bash", "-c", "command -v bash"], text=True
        ).strip()
        output = subprocess.check_output(
            [
                bash,
                "-c",
                'source "$1"; reprobuild_available_memory_mb',
                "parallelism-test",
                str(helper),
            ],
            text=True,
        ).strip()
        if sys.platform.startswith(("linux", "darwin")):
            self.assertTrue(
                output.isdigit() and int(output) > 0,
                f"expected a positive MiB figure on {sys.platform}, got {output!r}",
            )

    def _run_parallelism_helper(self, script):
        helper = REPO_ROOT / "scripts" / "test_parallelism.sh"
        return subprocess.run(
            ["bash", "-c", 'source "$1"; ' + script, "disk-test", str(helper)],
            text=True,
            capture_output=True,
        )

    def test_free_disk_guard_refuses_with_the_cause(self):
        # A full runner disk used to surface 25 minutes into the build as a
        # killed engine. The guard must refuse up front, naming free and
        # needed space, and must pass when there is room.
        probe = self._run_parallelism_helper(
            "reprobuild_available_disk_mb /"
        )
        self.assertTrue(probe.stdout.strip().isdigit(), probe.stdout)
        refused = self._run_parallelism_helper(
            "reprobuild_require_free_disk / 999999999999"
        )
        self.assertEqual(refused.returncode, 1, refused.stderr)
        self.assertIn("MiB free", refused.stderr)
        self.assertIn("needs at least 999999999999 MiB", refused.stderr)
        ok = self._run_parallelism_helper("reprobuild_require_free_disk / 1")
        self.assertEqual(ok.returncode, 0, ok.stderr)

    def test_run_tests_sh_checks_disk_and_reports_it_in_the_banner(self):
        text = (REPO_ROOT / "scripts" / "run_tests.sh").read_text(
            encoding="utf-8"
        )
        self.assertIn("reprobuild_require_free_disk", text)
        self.assertIn("MiB disk free", text)

    def test_run_tests_sh_passes_host_capacity_into_both_phases(self):
        # The policy is worthless if the caller does not use it. Assert the
        # wiring rather than only the pure function: run_tests.sh must feed
        # measured memory into the build-phase default, must derive the
        # runner's worker count from the same helper instead of the literal
        # `1` it used to hardcode, and must hand nested builds their share.
        text = (REPO_ROOT / "scripts" / "run_tests.sh").read_text(
            encoding="utf-8"
        )
        self.assertIn("reprobuild_available_memory_mb", text)
        self.assertIn("reprobuild_default_test_threads", text)
        self.assertIn("reprobuild_default_nested_build_parallelism", text)
        self.assertIn('--threads=${REPROBUILD_TEST_THREADS}', text)
        self.assertNotIn("--threads=${REPROBUILD_TEST_THREADS:-1}", text)
        # An operator who pins the build parallelism means it for the whole
        # run, so the execution phase must not overwrite an explicit value.
        self.assertIn("repro_parallelism_is_default", text)
        # The exclusive phase's undivided budget must actually be exported,
        # and under the SAME guard: a hand-pinned REPROBUILD_MAX_PARALLELISM
        # covers the exclusive cases too, so we must not smuggle a larger
        # value past it.
        self.assertIn("reprobuild_default_exclusive_build_parallelism", text)
        self.assertIn("export REPROBUILD_EXCLUSIVE_MAX_PARALLELISM=", text)
        guard_body = text.split("if (( repro_parallelism_is_default == 1 )); then", 1)[
            1
        ].split("\nfi\n", 1)[0]
        self.assertIn("REPROBUILD_EXCLUSIVE_MAX_PARALLELISM", guard_body)

    def test_runner_applies_the_exclusive_budget_only_to_the_serial_phase(self):
        # The runner is where the override lands, so assert the seam rather
        # than only the shell that feeds it: the exclusive loop must run its
        # cases with the overridden env, and the worker pool must keep the
        # un-overridden one. Getting this backwards would raise nested
        # parallelism for EVERY case at once — exactly the multiplicative
        # oversubscription the budget split exists to prevent.
        text = (
            REPO_ROOT / "tools" / "test-runner" / "repro_test_runner.nim"
        ).read_text(encoding="utf-8")
        self.assertIn('ExclusiveParallelismEnv = "REPROBUILD_EXCLUSIVE_MAX_PARALLELISM"', text)
        self.assertIn("var exclusiveEnv = baseEnv", text)
        # The serial loop consumes exclusiveEnv...
        exclusive_loop = text.split("for tc in exclusiveItems:", 1)[1].split(
            "let args = WorkerArgs(", 1
        )[0]
        self.assertIn("exclusiveEnv", exclusive_loop)
        self.assertNotIn("opts.resultsDir, baseEnv", exclusive_loop)
        # ...and the worker pool does not.
        worker_dispatch = text.split("proc workerLoop(", 1)[1].split(
            "proc workerMain(", 1
        )[0]
        self.assertIn("args.baseEnv[]", worker_dispatch)
        self.assertNotIn("exclusiveEnv", worker_dispatch)

    # -----------------------------------------------------------------
    # Catalog enumeration gates
    # -----------------------------------------------------------------
    #
    # `sourceCaseCount` is now taken from each built binary's `--list-json`
    # catalog, so the inventory's number has to be checked against the
    # binary itself and not merely against a previous copy of the same
    # number. `--list` is a different code path in the same binary from
    # `--list-json`, which makes it a genuine cross-check rather than a
    # restatement.
    #
    # Cost note: a cold cross-check runs every test binary once (a handful
    # of `recipes/packages/source/*` binaries do heavy module-init work
    # before argv parsing; one takes almost four minutes on its own), so
    # results are cached under build/ keyed by each binary's size and
    # mtime. A rebuild re-probes exactly the binaries that changed.

    LIST_CROSSCHECK_CACHE = Path("build/reprobuild-suite-list-crosscheck.json")
    # 2: entries keyed by hosting binary rather than by source.
    LIST_CROSSCHECK_VERSION = 2

    _INVENTORY = None

    @classmethod
    def inventory_data(cls):
        """One `build_inventory` result shared by every test in this class.

        `build_inventory` walks the whole source tree for the fingerprint,
        runs `du` over build/, and probes every test binary. Four tests need
        it, and it is a pure function of the tree, so building it once keeps
        the suite honest without paying that cost four times.
        """
        if cls._INVENTORY is None:
            cls._INVENTORY = inventory.build_inventory(REPO_ROOT, None)
        return cls._INVENTORY

    def require_fully_built_test_tree(self):
        """Real capability check for the per-binary assertions below.

        Everything guarded by this reads a catalog enumerated from BUILT test
        binaries: `--list-json` output, quarantine membership, probe caching,
        `countSource == "catalog"`. A tree with 97 of 1240 binaries cannot
        answer any of those questions, and the answers it gives instead are
        artefacts of the missing binaries — `AssertionError: 97 not greater
        than 1000`, `'missing-binary' != 'catalog'`. Those were being read as
        "environmental" and dismissed, one test at a time, until the whole
        file was noise and a real regression in it could not be seen.

        This is NOT a way to reach green. It stats every binary the checked-in
        graph declares and states the shortfall out loud, the reason is
        printed by unittest, and under `scripts/run_tests.sh` — which has just
        built `.#test-builds` — the same shortfall is a hard failure instead.

        The property these tests exist to protect, "a test case may not
        silently leave the catalog", is NOT behind this check: it lives in
        `StaticCaseCountBaselineTests`, which needs no binaries and never
        skips.
        """
        present, declared = built_test_binaries(REPO_ROOT)
        verdict, message = built_tree_verdict(
            present,
            declared,
            os.environ.get(REQUIRE_BUILT_TREE_ENV) == "1",
        )
        if verdict == "run":
            return
        # Name one of them, so "go build it" is actionable rather than a
        # number. The verdict itself stays in `built_tree_verdict`, which is
        # tested on its own.
        message = f"{message} First missing: {self._first_missing_binary()}."
        if verdict == "fail":
            self.fail(message)
        raise unittest.SkipTest(message)

    @staticmethod
    def _first_missing_binary():
        nim_specs, _ = inventory.parse_repro_tests(REPO_ROOT)
        for spec in nim_specs:
            if inventory.built_binary_for(REPO_ROOT, spec):
                continue
            if spec.group:
                group_binary = (Path(spec.binary).parent / spec.group).as_posix()
                return (
                    f"{group_binary} (the group binary of {spec.source}, "
                    "absent or not importing it)"
                )
            return spec.binary
        return "(none)"

    @classmethod
    def _list_names(cls, binary_path, env, cwd, timeout=None):
        """Case names as reported by the binary's `--list` surface.

        `cwd` is a scratch directory, never the repo root: this helper runs
        every test binary in the tree, and `source_fingerprint` hashes
        untracked files, so a binary that drops a stray file into its
        working directory would otherwise change the fingerprint the same
        run is recording. Same reason as `catalog_index`'s probe.

        The timeout defaults to the probe's own bound so the two surfaces
        cannot disagree merely because one of them was given less time on a
        loaded host.
        """
        if timeout is None:
            timeout = inventory.CATALOG_PROBE_TIMEOUT_SECONDS
        try:
            completed = subprocess.run(
                [str(binary_path), "--list"],
                capture_output=True,
                text=True,
                errors="replace",
                timeout=timeout,
                cwd=str(cwd),
                env=env,
            )
        except (subprocess.TimeoutExpired, OSError):
            return None
        if completed.returncode != 0:
            return None
        return [line for line in completed.stdout.splitlines() if line.strip()]

    def test_catalog_counts_match_each_binary_list_surface(self):
        """Every catalog-counted source equals its binary's own `--list`.

        This is the assertion that makes the catalog rework load-bearing: if
        a binary's registered case set drifts from what the inventory
        records, or a binary silently stops answering the protocol, the
        inventory can no longer quietly keep a stale number.
        """
        self.require_fully_built_test_tree()
        data = self.inventory_data()
        catalog_entries = [
            item
            for item in data["tests"]
            if item.get("countSource") == "catalog"
        ]
        self.assertGreater(len(catalog_entries), 1000)

        env = inventory.catalog_probe_env()
        cache_path = REPO_ROOT / self.LIST_CROSSCHECK_CACHE
        try:
            payload = json.loads(cache_path.read_text(encoding="utf-8"))
            cached = (
                payload.get("entries", {})
                if payload.get("version") == self.LIST_CROSSCHECK_VERSION
                else {}
            )
        except (OSError, ValueError):
            cached = {}

        # Test-Binary-Grouping: a grouped source has no binary of its own.
        # Its cases come from the GROUP binary, whose `--list` prints every
        # member's cases. So `--list` runs once per HOSTING binary, and a
        # group is checked from both sides. Per member: the catalog names,
        # in order, are a subsequence of the group's `--list`. Per binary:
        # the members' catalogs together are exactly the `--list` multiset.
        # A single source's binary must still match its catalog exactly.
        specs, _ = inventory.parse_repro_tests(REPO_ROOT)
        spec_by_source = {spec.source: spec for spec in specs}
        hosts = {}
        for item in catalog_entries:
            host = inventory.built_binary_for(
                REPO_ROOT, spec_by_source[item["source"]]
            )
            self.assertIsNotNone(
                host, f"catalog-counted binary is missing: {item['binary']}"
            )
            hosts.setdefault(host, []).append(item)

        pending = []
        resolved = {}
        for host in hosts:
            binary_path = REPO_ROOT / host
            key = inventory.binary_cache_key(binary_path)
            self.assertIsNotNone(key, f"catalog-counted binary is missing: {host}")
            entry = cached.get(host)
            # Only a POSITIVE entry may be reused. A cached `None` is a
            # cached failure, and a failure recorded on a loaded host is
            # not a fact about the binary — the same rule `catalog_index`
            # applies to its own cache.
            if (
                isinstance(entry, dict)
                and entry.get("key") == key
                and entry.get("names") is not None
            ):
                resolved[host] = entry.get("names")
            else:
                pending.append((host, binary_path, key))

        if pending:
            from concurrent.futures import ThreadPoolExecutor

            scratch = tempfile.TemporaryDirectory(prefix="repro-list-check-")
            self.addCleanup(scratch.cleanup)

            def run_one(job):
                host, binary_path, key = job
                return host, key, self._list_names(
                    binary_path, env, scratch.name
                )

            with ThreadPoolExecutor(max_workers=16) as pool:
                for host, key, names in pool.map(run_one, pending):
                    resolved[host] = names
                    if names is None:
                        # Never persist a negative result.
                        cached.pop(host, None)
                    else:
                        cached[host] = {"key": key, "names": names}
            try:
                cache_path.parent.mkdir(parents=True, exist_ok=True)
                cache_path.write_text(
                    json.dumps(
                        {
                            "version": self.LIST_CROSSCHECK_VERSION,
                            "entries": cached,
                        },
                        sort_keys=True,
                    ),
                    encoding="utf-8",
                )
            except OSError:
                pass

        def is_subsequence(needle, haystack):
            remaining = iter(haystack)
            return all(any(name == candidate for candidate in remaining)
                       for name in needle)

        mismatches = []
        listed_by_source = {}
        for host, items in sorted(hosts.items()):
            names = resolved.get(host)
            if names is None:
                for item in items:
                    mismatches.append(
                        f"{item['source']}: --list of {host} did not produce "
                        "a case list, but the inventory counted it from the "
                        "catalog"
                    )
                continue
            grouped = any(spec_by_source[item["source"]].group for item in items)
            combined = []
            for item in items:
                catalog_names = [case["name"] for case in item["catalogCases"]]
                combined.extend(catalog_names)
                if not grouped and catalog_names != names:
                    mismatches.append(
                        f"{item['source']}: catalog {len(catalog_names)} cases "
                        f"!= --list {len(names)} cases"
                    )
                    continue
                if grouped and not is_subsequence(catalog_names, names):
                    mismatches.append(
                        f"{item['source']}: its {len(catalog_names)} catalog "
                        f"cases are not, in order, in the --list of {host}"
                    )
                    continue
                if item["sourceCaseCount"] != len(catalog_names):
                    mismatches.append(
                        f"{item['source']}: sourceCaseCount "
                        f"{item['sourceCaseCount']} != --list "
                        f"{len(catalog_names)}"
                    )
                    continue
                listed_by_source[item["source"]] = catalog_names
            if grouped and sorted(combined) != sorted(names):
                mismatches.append(
                    f"{host}: its members' catalogs hold {len(combined)} cases, "
                    f"its --list {len(names)}"
                )
        self.assertEqual(mismatches, [], "\n".join(mismatches[:40]))

        # Spot pins for the three sources that motivated this rework. Each
        # is a case the static scanner got wrong in a different way, so a
        # regression to static counting fails here explicitly rather than
        # only in the aggregate.
        by_source = {item["source"]: item for item in data["tests"]}
        for source, expected in (
            # wrapper template: static scanner counted 0
            ("tests/e2e/m69/t_e2e_windows_vs_installer.nim", 16),
            # wrapper template: static scanner counted 0
            ("tests/e2e/m69/t_e2e_repro_infra_plan_apply_convergent.nim", 7),
            # summed when/else branches: static scanner counted 8
            (
                "tests/e2e/m76/"
                "t_integration_stow_byte_identical_target_is_cache_hit.nim",
                4,
            ),
        ):
            with self.subTest(source=source):
                self.assertEqual(by_source[source]["countSource"], "catalog")
                self.assertEqual(by_source[source]["sourceCaseCount"], expected)
                self.assertEqual(len(listed_by_source[source]), expected)

    @staticmethod
    def catalog_quarantine_by_os():
        """Sources that register no protocol on each catalog host, pinned by name.

        Linux exclusions come from explicit macOS-only whole-file branches;
        Darwin exclusions are checked against real built binaries on m1.
        A new member must be reviewed rather than absorbed into a count.

        The REASON follows the binary that carries the source. A source with
        a binary of its own registers no protocol (`no-protocol-support`). A
        source grouped into a test binary (Test-Binary-Grouping) sits in a
        binary that does enumerate, and declares none of its cases
        (`no-member-cases`). The membership is the same either way.
        """
        pinned = SuiteInventoryTests._pinned_catalog_quarantine_by_os()
        specs, _ = inventory.parse_repro_tests(REPO_ROOT)
        by_source = {spec.source: spec for spec in specs}

        def reason(source, base):
            spec = by_source.get(source)
            if spec is not None and inventory.hosting_binary(REPO_ROOT, spec) != spec.binary:
                return inventory.NO_MEMBER_CASES_STATUS
            return base

        return {
            host: {source: reason(source, base) for source, base in members.items()}
            for host, members in pinned.items()
        }

    @staticmethod
    def _pinned_catalog_quarantine_by_os():
        no_protocol = "no-protocol-support"
        windows_only = {
            "libs/repro_build_engine/tests/test_m10_observed_env_live_windows.nim": no_protocol,
            "libs/repro_peer_cache/tests/t_n7_multicast_windows_smoke.nim": no_protocol,
        }
        return {
            "linux": {
                **windows_only,
                "libs/repro_home_apply/tests/t_macos_archives.nim": no_protocol,
                "libs/repro_home_apply/tests/t_macos_installer_app_realize.nim": no_protocol,
                "libs/repro_home_resources/tests/t_macos_app_bundle_placement.nim": no_protocol,
                "libs/repro_home_resources/tests/t_macos_app_folder_placement.nim": no_protocol,
                "tests/e2e/gm4c/t_e2e_dmg_app_bundle_install_and_rollback.nim": no_protocol,
                "tests/e2e/gm4c/t_e2e_installer_app_install_and_rollback.nim": no_protocol,
                "tests/e2e/gm7/t_e2e_app_vendor_update_and_running_app.nim": no_protocol,
                "tests/e2e/gm7/t_e2e_home_apply_applies_declared_concerns.nim": no_protocol,
            },
            "darwin": {
                **windows_only,
                "tests/integration/t_install_mirror_atomic_patching.nim": no_protocol,
                "tests/integration/t_source_hash_runtime_paths.nim": no_protocol,
            },
        }

    def test_catalog_quarantine_is_pinned_by_size_and_membership(self):
        """The quarantine list is exhaustive, enumerated and pinned.

        A binary that silently loses protocol support must fail this test
        rather than quietly fall back to a static count. Membership is
        pinned, not just the size, so one binary dropping out and another
        dropping in cannot cancel out.
        """
        self.require_fully_built_test_tree()
        data = self.inventory_data()
        catalog = data["catalogEnumeration"]

        host_os = inventory.current_catalog_host()["os"]
        expected_quarantine = self.catalog_quarantine_by_os()[host_os]
        actual_quarantine = {
            item["source"]: item["reason"] for item in catalog["quarantine"]
        }
        self.assertEqual(actual_quarantine, expected_quarantine)
        self.assertEqual(catalog["quarantineCount"], len(expected_quarantine))
        # Derived from the pinned membership rather than restated, so the two
        # cannot disagree: the census above already fixes both the names and
        # the reasons, and this checks only that the published tally counts
        # the same set.
        reason_counts: dict[str, int] = {}
        for reason in expected_quarantine.values():
            reason_counts[reason] = reason_counts.get(reason, 0) + 1
        self.assertEqual(catalog["quarantineReasonCounts"], reason_counts)
        # An exclusion must be explained by a pinned foreign-platform case
        # set. The Windows-only pair is explicit; every Linux/macOS member
        # must also belong to the exact case ledger, with no cases here.
        exclusive, _ = self.linux_darwin_catalog_ledger()
        for source in expected_quarantine:
            with self.subTest(platform_exclusion=source):
                text = (REPO_ROOT / source).read_text(encoding="utf-8")
                if source in exclusive:
                    self.assertEqual(exclusive[source][host_os], set())
                    self.assertTrue(exclusive[source]["darwin" if host_os == "linux" else "linux"])
                else:
                    self.assertIn("when defined(windows):", text)

        # Every quarantine entry carries a machine-readable reason drawn
        # from the declared taxonomy, and every quarantined reason must be
        # INTRINSIC: an environmental failure aborts the run rather than
        # joining this set, so its presence here would be a defect in
        # `catalog_index`, not a fact about the tree.
        for item in catalog["quarantine"]:
            with self.subTest(quarantined=item["source"]):
                self.assertIn(
                    item["reason"],
                    inventory.QUARANTINE_REASON_DESCRIPTIONS,
                )
                self.assertIn(
                    item["reason"], inventory.INTRINSIC_QUARANTINE_REASONS
                )
                self.assertNotIn(
                    item["reason"],
                    inventory.ENVIRONMENTAL_QUARANTINE_REASONS,
                )
                self.assertTrue(item["reasonDescription"])
                self.assertIsInstance(item["staticCaseCount"], int)
                entry = next(
                    test
                    for test in data["tests"]
                    if test["source"] == item["source"]
                )
                self.assertEqual(entry["countSource"], "quarantined")
                # The authoritative count is 0, NOT the static fallback.
                self.assertEqual(entry["sourceCaseCount"], 0)
                self.assertEqual(
                    entry["staticCaseCount"], item["staticCaseCount"]
                )
        # Quarantined sources are phantom `when`-branch files, and their
        # static counts really are the non-zero ones that would leak into the
        # total if the fallback ever came back. Pinned so "0 cases
        # contributed" cannot be satisfied by the static scan quietly also
        # becoming 0 — and pinned BY SOURCE, not by list position: the
        # quarantine is sorted by source, so an index was a pin on
        # alphabetical order as much as on a count, and adding an entry that
        # sorts first silently moved it to a different file.
        #
        # The numbers are not typed here either. They come from the checked-in
        # per-source baseline, which a source scan regenerates and the
        # pre-push gate holds to the tree, so they move with the sources
        # instead of with this file.
        recorded_static_counts = inventory.load_static_case_counts(REPO_ROOT)
        for item in catalog["quarantine"]:
            with self.subTest(quarantined_static=item["source"]):
                self.assertGreater(item["staticCaseCount"], 0)
                self.assertEqual(
                    item["staticCaseCount"],
                    recorded_static_counts[item["source"]][1],
                )
        self.assertTrue(catalog["quarantinedCasesExcludedFromTotal"])
        # Published beside it: a source whose binary was never built imputes
        # nothing either, so the total reads BUILT BINARIES ONLY. Asserted on
        # the artifact rather than only in `authoritative_case_count`'s unit
        # test, because the artifact is what a reader who never opens this
        # repository actually sees.
        self.assertTrue(catalog["missingBinaryCasesExcludedFromTotal"])

        # The taxonomy partitions every declared reason. A reason belonging
        # to neither set (or both) would silently pick up whichever default
        # the code happened to apply.
        declared = set(inventory.QUARANTINE_REASON_DESCRIPTIONS)
        intrinsic = set(inventory.INTRINSIC_QUARANTINE_REASONS)
        environmental = set(inventory.ENVIRONMENTAL_QUARANTINE_REASONS)
        self.assertEqual(intrinsic | environmental, declared)
        self.assertEqual(intrinsic & environmental, set())
        # `timeout` is the reason that motivated the split: it is a fact
        # about how busy the host was, never about the test.
        self.assertIn("timeout", environmental)
        self.assertIn("dynamic-link-failure", environmental)
        self.assertIn("no-protocol-support", intrinsic)

        # A dynamic-link failure is an environment defect, not a coverage
        # fact. Probed correctly (inside the nix dev shell) there are none;
        # if this ever trips, the inventory was generated without the
        # dev-shell runtime library path and its counts are not evidence.
        self.assertEqual(catalog["dynamicLinkFailureCount"], 0)
        self.assertFalse(catalog["environmentDegraded"])

        # Count-provenance census. Every Nim entry is catalog-counted except
        # the single quarantined one; the five `static` entries are the
        # Python files, which have no built binary. `missing-binary` is a
        # distinct label from `static` and is absent here because every Nim
        # source in the tree currently has a built binary — if a build gap
        # appeared it would show up as its own bucket instead of hiding
        # among the Python files.
        #
        # 1208 -> 1209 catalog: the M2 step-1 catalog-selection regression
        # `tests/integration/t_repro_test_runner_catalog_selection.nim`.
        # Its binary was built and probed, so it joins the `catalog`
        # bucket rather than `missing-binary`; recomputed from a live
        # `build_inventory`, not bumped.
        #
        # 4 -> 5 static: `tests/unit/test_package_root_anchor.py`, the
        # package-root-anchor guard. The `static` bucket is exactly the
        # Python file set, so that key is attributable to it on its own.
        #
        # 1209 -> 1211 catalog: the six sources `0b9205f7` renamed and the
        # two it added. Before this change the six renamed sources and the
        # two new ones had no binary under their current names, so a live
        # probe reported `{"catalog": 1203, "missing-binary": 8,
        # "quarantined": 1, "static": 5}` — the `missing-binary` bucket the
        # `assertNotIn` below exists to forbid, showing up because the
        # binaries were never rebuilt after the rename rather than because
        # anything was wrong with the sources. All eight are built now, the
        # six stale binaries under the pre-rename names are gone, and the
        # bucket is empty again: 1211 = 1212 Nim specs - 1 quarantined.
        #
        # 1211 -> 1212 catalog: the one source this change adds,
        # `t_protocol_document_survives_suite_body_echo.nim`. Its binary is
        # built and probed, so it joins the `catalog` bucket and the
        # `missing-binary` bucket stays empty:
        # 1212 = 1213 Nim specs - 1 quarantined.
        #
        # 1212 -> 1219 catalog: `b2dabbc96` and `6b342175e` add the seven
        # one-case develop sources enumerated by the aggregate-count assertion.
        # All seven binaries speak the protocol and were probed successfully.
        # The one source outside this bucket remains the pre-existing
        # Windows-only multicast smoke test above, so 1219 = 1220 Nim specs -
        # 1 quarantined; none of the seven additions is outside the catalog.
        # 1219 -> 1224 catalog: upstream `391a892a4` adds the five one-case
        # sources pinned above. The sole quarantine and five Python-static
        # entries are unchanged, so 1224 = 1225 Nim specs - 1 quarantined.
        # Four recovered enrollments plus fail-closed bring that bucket to
        # 1229; upstream 11cea6789 adds six more. The sole quarantine and five
        # Python-static entries remain. The linked-worktree regression is a
        # normal built catalog entry, moving the catalog bucket 1235 -> 1236.
        # THE LITERAL BUCKET CENSUS IS REPLACED. It said
        # `{"catalog": 1239, "quarantined": 1, "static": 5}` against a tree
        # that measures 1,398 / 1 / 5, and it could not be observed to be
        # wrong because this test steps aside in any tree without a complete
        # build.
        #
        # The three facts it was standing in for are each pinned better
        # elsewhere or below: WHICH buckets may exist (here), WHO may be in
        # the static bucket (here, by name), and WHO is quarantined (by
        # source path, in this same test, immediately below). The `catalog`
        # size is then forced by those three plus the
        # sum-equals-`testEntryCount` assertion further down, so an integer
        # for it could only ever go stale — it could not fail for a reason
        # the others would miss.
        nim_specs, python_specs = inventory.parse_repro_tests(REPO_ROOT)
        self.assertEqual(
            set(catalog["countSourceCounts"]),
            {"catalog", "quarantined", "static"},
        )
        # A Nim entry may never be counted statically. That fallback is the
        # exact over-count the catalog rework removed, and its return would
        # otherwise show up only as an aggregate that still added up.
        self.assertEqual(
            {
                item["source"]
                for item in data["tests"]
                if item["countSource"] == "static"
            },
            {spec.source for spec in python_specs},
        )
        # Every Nim source is either enumerated by its own binary or named in
        # the quarantine. There is no third state and nothing may be absent.
        self.assertEqual(
            catalog["countSourceCounts"]["catalog"]
            + catalog["countSourceCounts"]["quarantined"],
            len(nim_specs),
        )
        self.assertNotIn("missing-binary", catalog["countSourceCounts"])
        # ...and no source outran its binary, which is now a statement that
        # CAN be false. While no such field existed, a reader summing it got
        # 0 from a healthy tree and 0 from a document that had never heard of
        # the property. `sum_field` raises on the second case; the field being
        # emitted for every spec, in every language, is the other half.
        self.assertEqual(catalog["staleBinaryCount"], 0)
        self.assertEqual(catalog["staleBinaries"], [])
        self.assertEqual(catalog["staleBinaryNote"], "")
        self.assertTrue(catalog["staleBinaryCasesExcludedFromTotal"])
        self.assertNotIn(
            inventory.STALE_BINARY_STATUS, catalog["countSourceCounts"]
        )
        self.assertEqual(
            inventory.sum_field(data["tests"], "sourceNewerThanBinary"), 0
        )
        for item in data["tests"]:
            self.assertIn("sourceNewerThanBinary", item)
        self.assertEqual(
            sum(catalog["countSourceCounts"].values()),
            data["static"]["testEntryCount"],
        )

        # Only the shim smoke intentionally lacks the std/unittest metadata.
        # 77b13be3c2 moved the 37 former platform exemptions back onto the
        # protocol-carrying stdlib; their complete fields are now mandatory.
        incomplete = sorted(
            {
                item["source"]
                for item in data["tests"]
                for case in item.get("catalogCases", [])
                if case.get("bodyHash") is None
            }
        )
        shim_source = "libs/ct_test_unittest_parallel/tests/t_smoke_ct_test_unittest_parallel.nim"
        self.assertEqual(incomplete, [shim_source])
        shim_cases = next(item["catalogCases"] for item in data["tests"] if item["source"] == shim_source)
        self.assertEqual({case["name"] for case in shim_cases}, {
            "t_smoke_ct_test_unittest_parallel::registry_populated_at_module_init",
            "t_smoke_ct_test_unittest_parallel::body_runs_under_any_protocol_mode",
        })
        # The shim's documented protocol emits these four fields only. Pin
        # both the retained fields and exact omissions so the exception cannot
        # hide a new source, lost cases or an unexpected provider regression.
        for case in shim_cases:
            for field in ("name", "suite", "file", "line"):
                self.assertIsNotNone(case[field])
            for field in ("bodyHash", "group", "threadsRequired", "xfail", "tags", "deterministic"):
                self.assertIsNone(case[field])
        # Every other catalog-counted case carries the full field set.
        for item in data["tests"]:
            if item["source"] in incomplete:
                continue
            for case in item.get("catalogCases", []):
                self.assertIsNotNone(case["bodyHash"])
                self.assertIsNotNone(case["group"])
                self.assertIsNotNone(case["threadsRequired"])
                self.assertIsNotNone(case["deterministic"])
                self.assertIsInstance(case["tags"], list)

    def test_tracked_artifact_is_path_stable_and_carries_no_body_hashes(self):
        """The TRACKED inventory must be reproducible across checkout paths.

        `bodyHash` is a function of the project's absolute path (campaign
        defect #52): any construct expanding to a string literal that
        carries the absolute source path is hashed verbatim by the
        compiler's `hashBodyTree`. Tracking 6,800+ such hashes would rewrite
        the whole artifact for every developer and CI runner whose checkout
        lives elsewhere — churn with no signal, and exactly the byte-level
        comparability that spec §16.4 protects when it forbids an embedded
        `compiled_at`.

        So the per-case detail goes to a build-local artifact instead, and
        this test is what keeps it there.

        The same argument disqualifies ephemeral host-dependent fields,
        and this test now checks all of them rather than naming a property
        it only partly enforced: no absolute path of ANY kind (not just the
        repo root), no timestamp, and no `footprint` / `host` / `tools` /
        `environment` / checkout-path block.
        """
        data = self.inventory_data()
        tracked, detail = inventory.split_case_catalog(
            data, inventory.DEFAULT_CASE_CATALOG
        )

        # No per-case payload survives into the tracked half.
        for item in tracked["tests"]:
            with self.subTest(source=item["source"]):
                self.assertNotIn("catalogCases", item)

        serialized = json.dumps(tracked, sort_keys=True)
        # `bodyHash` may appear as a FIELD NAME (retainedCaseFields) and in
        # the explanatory reason string, but never as a hash value. Real
        # hashes emitted by the protocol start with `__`.
        self.assertNotIn('"bodyHash": "__', serialized)
        for case in (
            case
            for item in data["tests"]
            for case in item.get("catalogCases", [])
            if case.get("bodyHash")
        ):
            self.assertNotIn(case["bodyHash"], serialized)

        # ---- the property this test is NAMED for -------------------------
        # "path-stable" previously meant one thing: `str(REPO_ROOT)` is
        # absent. That checked one of four channels. `/nix/store/...` is
        # not under REPO_ROOT, so seven absolute store paths in
        # `metadata.runtime.environment` sailed through, as did the
        # absolute `.so` path inside a loader-failure `quarantine[].detail`
        # and the absolute sibling-checkout paths in `sourceCheckouts`.
        #
        # The property asserted now is the real one: NO absolute path of
        # any kind, anywhere in the tracked document.
        self.assertNotIn(str(REPO_ROOT), serialized)
        absolute_paths = sorted(
            set(re.findall(r"(?<![\w:/])((?:/[A-Za-z0-9._+~@%-]+){2,})", serialized))
        )
        self.assertEqual(
            absolute_paths,
            [],
            "tracked inventory carries absolute host paths: "
            + ", ".join(absolute_paths[:10]),
        )

        # No timestamp, and no absolute repo root.
        self.assertNotIn("generatedAt", tracked["metadata"])
        self.assertEqual(tracked["metadata"]["repoRoot"], ".")
        # Stable platform identity survives the split so cross-host currency
        # can select an exact case ledger without retaining machine details.
        self.assertEqual(
            tracked["metadata"]["catalogHost"], inventory.current_catalog_host()
        )

        # The host-dependent block is GONE from the tracked half, not
        # merely sanitized in place. Each of these changes on every build
        # or every host, which is the same defect as an embedded
        # timestamp.
        self.assertNotIn("footprint", tracked)
        self.assertNotIn("runtime", tracked["metadata"])
        self.assertIsNotNone(detail["footprint"])
        self.assertTrue(detail["footprint"]["entries"])
        runtime = detail["runtime"]
        for moved in ("environment", "host", "tools", "sourceCheckouts"):
            with self.subTest(moved=moved):
                self.assertIn(moved, runtime)
        for leaked in ("argv", "cwd", "pythonExecutable"):
            with self.subTest(field=leaked):
                self.assertNotIn(leaked, runtime)

        # What survives is the part that is a fact about the INPUTS rather
        # than the host: each external checkout's revision, keyed by name,
        # carrying no path.
        revisions = tracked["metadata"]["sourceCheckoutRevisions"]
        self.assertIsInstance(revisions, dict)
        self.assertEqual(
            set(revisions),
            set(runtime.get("sourceCheckouts", {})),
        )
        for name, entry in revisions.items():
            with self.subTest(checkout=name):
                self.assertEqual(set(entry), {"head", "branch", "dirty"})
        self.assertFalse(tracked["metadata"]["runtimeDetailTracked"])
        self.assertTrue(tracked["metadata"]["runtimeDetailPath"])
        for pointer in (
            tracked["metadata"]["runtimeDetailPath"],
            tracked["metadata"]["environmentReportPath"],
            tracked["catalogEnumeration"]["caseDetailPath"],
        ):
            with self.subTest(pointer=pointer):
                self.assertFalse(Path(pointer).is_absolute())

        # The gate-relevant, path-stable data is retained.
        for item in tracked["tests"]:
            with self.subTest(source=item["source"]):
                self.assertIn("sourceCaseCount", item)
                self.assertIn("staticCaseCount", item)
                self.assertIn("countSource", item)
        self.assertIn("quarantine", tracked["catalogEnumeration"])
        self.assertFalse(tracked["catalogEnumeration"]["caseDetailTracked"])

        # The detail half is complete: every catalog-counted source, with
        # its full case list, is present and its counts agree with the
        # tracked half. The split must lose nothing.
        catalog_sources = {
            item["source"]
            for item in data["tests"]
            if item.get("countSource") == "catalog"
        }
        self.assertEqual(set(detail["sources"]), catalog_sources)
        self.assertEqual(detail["sourceCount"], len(catalog_sources))
        tracked_by_source = {item["source"]: item for item in tracked["tests"]}
        for source, entry in detail["sources"].items():
            with self.subTest(detail_source=source):
                self.assertEqual(
                    entry["caseCount"],
                    tracked_by_source[source]["sourceCaseCount"],
                )
                self.assertEqual(len(entry["cases"]), entry["caseCount"])
        self.assertEqual(
            detail["caseCount"],
            sum(
                item["sourceCaseCount"]
                for item in tracked["tests"]
                if item.get("countSource") == "catalog"
            ),
        )
        self.assertFalse(detail["tracked"])

    def test_tracked_markdown_report_is_stable_across_hosts_and_builds(self):
        """The TRACKED markdown is held to the same rule as the tracked JSON.

        `benchmarks/reports/reprobuild-suite-m0-baseline.md` is checked into
        git, and it used to render four host-dependent things: the recorded
        environment (absolute `/nix/store` values), the host's kernel and
        glibc version, the git/nim/nix/python versions, and a `du` over
        `build/` — `build/nimcache` alone is multi-GiB and moves whenever
        anything is compiled. So regenerating the report rewrote a tracked
        file even when nothing about the suite had changed, which is the
        same defect spec §16.4 forbids for an embedded build timestamp.

        The information is relocated, not deleted: this test asserts BOTH
        halves — absent from the tracked report, present in the build-local
        one — so a future "simplification" cannot satisfy it by dropping
        the data on the floor.
        """
        data = self.inventory_data()
        tracked, detail = inventory.split_case_catalog(
            data, inventory.DEFAULT_CASE_CATALOG
        )
        report = inventory.render_report(
            tracked, inventory.DEFAULT_JSON.as_posix(), detail
        )
        environment_report = inventory.render_environment_report(data, detail)

        # (1) No absolute path of any kind, same property as the JSON.
        absolute_paths = sorted(
            set(re.findall(r"(?<![\w:/])((?:/[A-Za-z0-9._+~@%-]+){2,})", report))
        )
        self.assertEqual(
            absolute_paths,
            [],
            "tracked markdown carries absolute host paths: "
            + ", ".join(absolute_paths[:10]),
        )
        self.assertNotIn(str(REPO_ROOT), report)
        self.assertNotIn("/nix/store", report)

        # (2) No host identity, no tool versions, no recorded environment.
        # Every value is read from the LIVE runtime block, so this cannot
        # pass by accident on a machine whose strings happen to differ.
        #
        # Live values are checked as whole rendered rows rather than as bare
        # substrings:
        # `logicalCpuCount` is "32" and so is more than one legitimate
        # count elsewhere in the report, while `machine` can be `arm64` and
        # legitimately occur in compiler arguments and test identities.
        # A second render with unique sentinels below additionally catches a
        # value leaked into prose rather than a table row.
        runtime = detail["runtime"]
        def environment_row(key, value):
            # Markdown table cells flatten newlines; the environment JSON
            # still retains the original value, including every line.
            return f"| {key} | {str(value).replace(chr(10), ' ')} |"

        volatile_rows = [
            environment_row(key, block[key])
            for block in (
                runtime["host"],
                runtime["tools"],
                runtime["environment"],
            )
            for key in sorted(block)
        ]
        self.assertTrue(volatile_rows)
        for rendered in volatile_rows:
            with self.subTest(volatile_row=rendered):
                self.assertNotIn(rendered, report)

        # Give one established field in the host and tool blocks, plus one
        # recorded-environment field, values that cannot legitimately occur
        # in the inventory. Keeping this as an independent render preserves
        # the relocation proof for every real live value above and below.
        sentinel_data = copy.deepcopy(data)
        runtime_sentinels = {
            "host": ("machine", "mcl-host-identity-7f3a620bd1b94fa6"),
            "tools": ("python", "mcl-tool-version-621ad98ce0d04e12"),
            "environment": (
                "MCL_TEST_RECORDED_ENVIRONMENT",
                "mcl-recorded-environment-8d29bf9d13e843e8\n"
                "mcl-recorded-environment-second-line-b8ea6102",
            ),
        }
        sentinel_input_runtime = sentinel_data["metadata"]["runtime"]
        for block_name, (key, value) in runtime_sentinels.items():
            sentinel_input_runtime[block_name][key] = value
        sentinel_tracked, sentinel_detail = inventory.split_case_catalog(
            sentinel_data, inventory.DEFAULT_CASE_CATALOG
        )
        sentinel_report = inventory.render_report(
            sentinel_tracked,
            inventory.DEFAULT_JSON.as_posix(),
            sentinel_detail,
        )
        sentinel_environment_report = inventory.render_environment_report(
            sentinel_data, sentinel_detail
        )

        def assert_sentinels_are_untracked(candidate_report):
            for block_name, (key, value) in runtime_sentinels.items():
                with self.subTest(volatile_sentinel=block_name):
                    self.assertNotIn(environment_row(key, value), candidate_report)
                    for line in value.splitlines():
                        self.assertNotIn(line, candidate_report)

        assert_sentinels_are_untracked(sentinel_report)
        # Architecture names are also suite vocabulary.  On an arm64 host,
        # prove the live machine value has a legitimate tracked occurrence;
        # this is why checking the bare live value would be a false positive.
        if runtime["host"].get("machine") == "arm64":
            self.assertIn('"arm64"', report)
        for block_name, (key, value) in runtime_sentinels.items():
            with self.subTest(relocated_sentinel=block_name):
                self.assertIn(
                    environment_row(key, value), sentinel_environment_report
                )
                for line in value.splitlines():
                    self.assertIn(line, sentinel_environment_report)
                self.assertEqual(
                    sentinel_detail["runtime"][block_name][key], value
                )

        # (3) No footprint SIZES. Which paths are measured is a property
        # of the script and stays; how big they are is a property of the
        # last build and goes. The whole rendered row is checked, not a
        # bare number: "| 15 |" legitimately occurs in the classification
        # table, and an assertion that trips on that would be noise
        # rather than signal.
        def footprint_row(entry):
            kib = entry["kib"]
            mib = "not present" if kib is None else f"{kib / 1024.0:.1f} MiB"
            exe = (
                "n/a"
                if entry["executableFiles"] is None
                else str(entry["executableFiles"])
            )
            return f"| {entry['path']} | {mib} | {exe} |"

        for entry in detail["footprint"]["entries"]:
            with self.subTest(footprint=entry["path"]):
                # The path is named — the reader still learns what is
                # measured.
                self.assertIn(entry["path"], report)
                self.assertNotIn(footprint_row(entry), report)
                if entry["kib"]:
                    self.assertNotIn(
                        f"{entry['kib'] / 1024.0:.1f} MiB", report
                    )

        # (4) The tracked report points at the build-local one, by a
        # relative path.
        pointer = tracked["metadata"]["environmentReportPath"]
        self.assertFalse(Path(pointer).is_absolute())
        self.assertIn(pointer, report)

        # (5) And the build-local report actually carries what was moved,
        # un-redacted. Relocation, not deletion — a future
        # "simplification" must not be able to satisfy (2) by dropping the
        # data on the floor.
        for rendered in volatile_rows:
            with self.subTest(relocated_row=rendered):
                self.assertIn(rendered, environment_report)
        for entry in detail["footprint"]["entries"]:
            with self.subTest(relocated_footprint=entry["path"]):
                self.assertIn(footprint_row(entry), environment_report)

    def test_missing_binary_is_its_own_label_not_plain_static(self):
        """A Nim source with no built binary gets a DISTINCT label.

        Every Nim source in the tree currently has a built binary, so this
        path has no natural example; it is exercised with a spec pointing at
        a binary that does not exist.

        `missing-binary` used to degrade to `countSource: "static"`, which
        made a BUILD GAP indistinguishable from a Python file that
        legitimately has no binary. Both said "static", so a Nim binary
        silently failing to build read as a language property.
        """
        missing = inventory.TestSpec(
            source="tests/unit/t_declared_package_deps_from_recipe.nim",
            binary="build/test-bin/definitely_not_built_binary",
            defines=[],
            requires_repro_binary=False,
            target_os="soAny",
        )
        index = inventory.catalog_index(
            REPO_ROOT, [missing], use_cache=False
        )
        self.assertEqual(index[missing.source]["status"], "missing-binary")
        # The label is what the inventory writes, and it is not "static".
        self.assertEqual(
            inventory.catalog_count_source(index[missing.source]),
            "missing-binary",
        )
        self.assertEqual(
            inventory.catalog_count_source({"status": "ok", "cases": []}),
            "catalog",
        )
        self.assertEqual(
            inventory.catalog_count_source({"status": "no-protocol-support"}),
            "quarantined",
        )
        # No probe attempted at all (`--no-catalog`) is the only `static`.
        self.assertEqual(inventory.catalog_count_source(None), "static")

    def test_static_scan_follows_a_bundle_into_its_members(self):
        """A shared pure-unit binary is scanned through, not scanned flat.

        Suite-Modernization M4 folds several pure-unit sources into one
        generated `tests/bundles/` aggregator whose body is nothing but
        `import` lines. Scanning that file literally reads ZERO cases, while
        the built binary enumerates every member's — and the static sum would
        silently drop the whole batch while `nim_total` held.

        The number is the smaller half of the problem. The static scan's job
        is to corroborate the catalog INDEPENDENTLY, so that two mechanisms
        moving together make a case-count change a fact about the suite rather
        than about one surface. A consolidation that zeroed one side would
        leave every total explainable and the cross-check gone.

        The negative arms are the ones that keep the expansion honest: it must
        refuse anything that is not demonstrably an aggregator, or an ordinary
        test opening with a quoted import would be credited with cases it does
        not own.
        """
        root = REPO_ROOT
        source = "tests/bundles/bundle_repro_solver_pure_unit.nim"
        text = (root / source).read_text(encoding="utf-8")

        members = inventory.bundle_member_paths(root, source, text)
        self.assertEqual(len(members), 24)
        for member in members:
            self.assertTrue((root / member).is_file(), member)

        # The expansion is load-bearing: flat, the aggregator declares nothing.
        self.assertEqual(inventory.count_nim_cases(text)["caseCount"], 0)
        summed = sum(
            inventory.count_nim_cases((root / member).read_text(encoding="utf-8"))[
                "caseCount"
            ]
            for member in members
        )
        self.assertEqual(summed, 85)

        # Follows the imports that are actually there, not a fixed count.
        one_fewer = "\n".join(
            line for line in text.splitlines() if "t_clingo_smoke" not in line
        )
        self.assertEqual(
            len(inventory.bundle_member_paths(root, source, one_fewer)), 23
        )

        # Same body, ordinary test path: never expanded.
        self.assertEqual(
            inventory.bundle_member_paths(
                root, "libs/repro_solver/tests/t_not_a_bundle.nim", text
            ),
            [],
        )
        # Bundle path, but it declares something of its own: never expanded.
        self.assertEqual(
            inventory.bundle_member_paths(
                root, source, text + '\nsuite "s":\n  test "t":\n    discard\n'
            ),
            [],
        )
        # Nothing to follow.
        self.assertEqual(
            inventory.bundle_member_paths(root, source, "# only comments\n"), []
        )

    def test_a_source_with_no_built_binary_contributes_nothing(self):
        """`missing-binary` votes zero, exactly as `quarantined` does.

        A source whose binary was never built has no enumeration to offer, so
        it must contribute NOTHING to a total documented as reading built
        binaries. It used to fall through to the static source scan instead,
        which is how a build gap donated its source-text count to the
        authoritative number.

        Why that mattered more than it looks: it made the aggregate pin
        unfalsifiable. Measured on this tree with 24 binaries moved aside --
        sources registering 60 catalog cases, static scan also 60 -- the total
        came back 6912, the pinned number to the case, while 24 binaries were
        absent. The pin agreed with reality because it could not disagree.

        Pinned here at the level of the rule rather than through a broken
        build, so the property survives without a 1200-binary fixture. The
        aggregate assertions in
        `assert_inventory_case_counts_pin_multiline_and_fixture_regressions`
        are the same property measured end to end: `nim_total` must equal
        `sum(len(catalogCases))` over catalog-counted sources, which is an
        identity only while nothing else contributes.
        """
        cases = [{"name": "a"}, {"name": "b"}, {"name": "c"}]

        # The binary answered: its own catalog, and nothing else.
        self.assertEqual(
            inventory.authoritative_case_count("catalog", cases, 99), 3
        )
        # Neither silence is allowed to speak with the source text's voice.
        for silent in ("missing-binary", "quarantined"):
            with self.subTest(count_source=silent):
                self.assertEqual(
                    inventory.authoritative_case_count(silent, None, 7), 0
                )
        self.assertEqual(
            set(inventory.CASE_COUNT_AUTHORITY_ZERO_SOURCES),
            # Three ways a binary can fail to represent its source, all
            # voting zero. `source-newer-than-binary` joined them after a
            # stale binary reached `dev` reporting 8 cases for a source that
            # had 10.
            {"missing-binary", "quarantined", "source-newer-than-binary"},
        )
        # `static` is the one label for which the scan IS the only surface:
        # `--no-catalog`, and Python files, which have no binary to ask.
        self.assertEqual(
            inventory.authoritative_case_count("static", None, 7), 7
        )

    def test_a_binary_older_than_its_source_contributes_nothing(self):
        """The third way a binary can fail to represent its source.

        Unlike the other two this one ANSWERS. A missing binary is silent
        and an unenumerable binary fails loudly, but a stale binary exits 0
        with a well-formed catalog describing a revision that no longer
        exists on disk -- and nothing in that answer says so.

        Measured instance, which is why this is a rule and not a warning:
        `5688d28e` added two cases to
        `libs/repro_project_dsl/tests/test_library_macro.nim`. Its binary
        was 18 hours older and reported 8 where the source had 10. The
        pinned Nim total agreed with the stale 8 exactly, and would have
        gone on agreeing for as long as nobody rebuilt that one binary.
        Only the independent static scan of the SOURCE read 10.

        Substituting the static scan here would look defensible and be the
        same defect in a different coat: it would report a count for a
        source that nothing current measured. Zero is the only honest
        contribution, and refusing to count is what turns the two surfaces'
        disagreement into a failure instead of a number.
        """
        cases = [{"name": "a"}, {"name": "b"}]
        self.assertEqual(
            inventory.authoritative_case_count(
                inventory.STALE_BINARY_STATUS, None, 7
            ),
            0,
        )
        # And it is its own label, not a quarantine reason: quarantine means
        # "could not answer", which is a different fact from "answered about
        # a different file".
        self.assertEqual(
            inventory.catalog_count_source(
                {"status": inventory.STALE_BINARY_STATUS}
            ),
            inventory.STALE_BINARY_STATUS,
        )
        self.assertNotEqual(
            inventory.STALE_BINARY_STATUS, "quarantined"
        )
        # A binary that DID answer and is current still wins, unchanged.
        self.assertEqual(
            inventory.authoritative_case_count("catalog", cases, 99), 2
        )

    def test_staleness_is_detected_and_names_both_timestamps(self):
        """mtime over-reports; the diagnostic has to make that legible.

        A branch switch rewrites source mtimes without touching binaries, so
        a switched tree can flag hundreds of sources that are not really
        stale. That direction is deliberate -- refusing to count costs a
        rebuild, while counting from a binary that does not match its source
        is silent and wrong. The price is that the diagnostic must let a
        developer tell the two apart in one read, which means naming every
        flagged source with BOTH timestamps.
        """
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            source = root / "t_thing.nim"
            binary = root / "t_thing"
            source.write_text("suite \"s\":\n  test \"t\":\n    check true\n")
            binary.write_text("binary")

            # Binary newer than source: believable, so no outcome at all.
            os.utime(source, (1_000_000, 1_000_000))
            os.utime(binary, (1_000_100, 1_000_100))
            self.assertIsNone(inventory.binary_staleness(source, binary))

            # Equal mtimes are also believable -- a rebuild that lands in the
            # same second must not be flagged.
            os.utime(binary, (1_000_000, 1_000_000))
            self.assertIsNone(inventory.binary_staleness(source, binary))

            # Source newer: refused, with both timestamps and the gap.
            os.utime(source, (1_000_500, 1_000_500))
            outcome = inventory.binary_staleness(source, binary)
            self.assertIsNotNone(outcome)
            self.assertEqual(
                outcome["status"], inventory.STALE_BINARY_STATUS
            )
            self.assertEqual(outcome["staleBySeconds"], 500.0)
            self.assertIn("Z", outcome["sourceMtime"])
            self.assertIn("Z", outcome["binaryMtime"])
            self.assertIn("rebuild it", outcome["detail"])

            # The aggregate note names the source and both timestamps, so the
            # classification can be checked rather than trusted.
            note = inventory.stale_binary_note(
                [
                    {
                        "source": "tests/integration/t_thing.nim",
                        "binary": "build/test-bin/t_thing",
                        "sourceMtime": outcome["sourceMtime"],
                        "binaryMtime": outcome["binaryMtime"],
                        "staleBySeconds": outcome["staleBySeconds"],
                        "staticCaseCount": 1,
                    }
                ]
            )
            self.assertIn("tests/integration/t_thing.nim", note)
            self.assertIn(outcome["sourceMtime"], note)
            self.assertIn(outcome["binaryMtime"], note)
            self.assertIn("REFUSED", note)
            # One source is not a branch switch, so it must not be blamed on
            # one.
            self.assertNotIn("branch switch", note)
            # Many at once is, and the hint has to appear or the developer
            # reads a wall of names with no interpretation.
            many = inventory.stale_binary_note(
                [
                    {
                        "source": f"tests/integration/t_{index}.nim",
                        "binary": f"build/test-bin/t_{index}",
                        "sourceMtime": outcome["sourceMtime"],
                        "binaryMtime": outcome["binaryMtime"],
                        "staleBySeconds": 1.0,
                        "staticCaseCount": 1,
                    }
                    for index in range(
                        inventory.STALE_BINARY_BRANCH_SWITCH_HINT_THRESHOLD
                    )
                ]
            )
            self.assertIn("branch switch", many)
            self.assertEqual(inventory.stale_binary_note([]), "")

    def test_summing_a_field_that_does_not_exist_is_an_error(self):
        """A missing field must not read as a zero count.

        This is the shape that let a fabricated measurement look verified in
        three separate places. `0 source-newer-than-binary` was reported as a
        measured property of the tree while `build_inventory` emitted no such
        field: every per-spec lookup returned `None`, `sum(... or 0)`
        returned 0, and 0 is exactly what a healthy tree reports too. The
        query and the passing check were indistinguishable.

        So the summing path indexes rather than `get`s, and says which record
        and which field when it cannot.
        """
        records = [{"sourceCaseCount": 2}, {"sourceCaseCount": 3}]
        self.assertEqual(inventory.sum_field(records, "sourceCaseCount"), 5)
        with self.assertRaises(KeyError) as caught:
            inventory.sum_field(records, "sourceNewerThanBinary")
        message = str(caught.exception)
        self.assertIn("sourceNewerThanBinary", message)
        self.assertIn("must not read as a zero count", message)
        # And it names the offending record, not just the field.
        named = [{"source": "tests/integration/t_x.nim"}]
        with self.assertRaises(KeyError) as caught_named:
            inventory.sum_field(named, "sourceCaseCount")
        self.assertIn("t_x.nim", str(caught_named.exception))

    def test_catalog_index_memo_is_keyed_by_the_spec_set(self):
        """A one-spec index must never satisfy a full-tree request.

        `_CATALOG_INDEX_MEMO` was keyed by
        `(root, timeout, workers, use_cache)` and IGNORED its `specs`
        argument. Only one caller passed `use_cache=False`, so nothing
        collided by luck. The moment `--no-cache` exists, a full-specs call
        and a one-spec call share a key: the first result wins, every real
        source degrades to `missing-binary`, and the whole inventory
        silently reverts to the static scan the catalog rework replaced.

        This reproduces the collision through the public entry point.
        """
        # Both arms of the collision have to be able to answer `ok`, which
        # means the real binary behind `other` must exist.
        self.require_fully_built_test_tree()
        one = inventory.TestSpec(
            source="tests/unit/t_declared_package_deps_from_recipe.nim",
            binary="build/test-bin/definitely_not_built_binary",
            defines=[],
            requires_repro_binary=False,
            target_os="soAny",
        )
        other = inventory.TestSpec(
            source="tests/unit/t_declared_package_deps_from_recipe.nim",
            binary="build/test-bin/t_declared_package_deps_from_recipe",
            defines=[],
            requires_repro_binary=False,
            target_os="soAny",
        )
        first = inventory.catalog_index(REPO_ROOT, [one], use_cache=False)
        second = inventory.catalog_index(REPO_ROOT, [other], use_cache=False)
        # Same root, same timeout, same workers, same use_cache — different
        # specs. The second call must reflect ITS OWN specs.
        self.assertEqual(first[one.source]["status"], "missing-binary")
        self.assertEqual(second[other.source]["status"], "ok")
        self.assertNotEqual(
            inventory.specs_digest([one]), inventory.specs_digest([other])
        )
        # And the memo still memoizes: an identical request is the same
        # object, so the fix did not simply disable caching.
        self.assertIs(
            inventory.catalog_index(REPO_ROOT, [other], use_cache=False),
            second,
        )

    def test_only_successful_probes_are_ever_cached(self):
        """A failed probe must not survive the condition that produced it.

        The on-disk cache is keyed by each binary's `size:mtime_ns`, and it
        used to store EVERY result. A `timeout` recorded on a loaded host
        was therefore replayed by every later run on that machine, forever,
        with no flag to bypass it — the observed failure that motivated
        this change (`plasma-workspace` needs ~230 s and the probe budget
        was 300 s).
        """
        # The cache key is `size:mtime_ns` of a REAL binary; without it there
        # is no key to write a negative entry under.
        self.require_fully_built_test_tree()
        source = "tests/unit/t_declared_package_deps_from_recipe.nim"
        binary = "build/test-bin/t_declared_package_deps_from_recipe"
        # An isolated cache file inside the repo, so the code under test
        # exercises its real `root / CATALOG_CACHE_PATH` join without
        # touching the suite's own cache.
        scratch_cache = Path("build") / "t-cache-policy-probe.json"
        cache_path = REPO_ROOT / scratch_cache
        cache_path.parent.mkdir(parents=True, exist_ok=True)
        self.addCleanup(cache_path.unlink, missing_ok=True)
        # Only the disk cache is under test here, so the runner's published
        # catalog must not be in play. `scripts/run_tests.sh` exports
        # RUN_CATALOG_ENV before it runs this module, and `catalog_index`
        # merges that catalog's `ok` entries OVER the disk cache. Inherited,
        # it answers every call below with `ok` whatever the cache or the
        # probe says: the two re-probe assertions pass without a probe, and
        # the write-side one fails because the mocked probe is never reached.
        run_catalog_env = mock.patch.dict(os.environ)
        run_catalog_env.start()
        self.addCleanup(run_catalog_env.stop)
        os.environ.pop(inventory.RUN_CATALOG_ENV, None)

        key = inventory.binary_cache_key(REPO_ROOT / binary)
        self.assertIsNotNone(key)
        # A hand-written cache holding a negative entry, exactly the shape
        # the old code produced and replayed.
        cache_path.write_text(
            json.dumps(
                {
                    "version": inventory.CATALOG_CACHE_VERSION,
                    "entries": {
                        source: {
                            "key": key,
                            "result": {
                                "status": "timeout",
                                "detail": "--list-json exceeded 300s",
                            },
                        }
                    },
                }
            ),
            encoding="utf-8",
        )

        spec = inventory.TestSpec(
            source=source,
            binary=binary,
            defines=[],
            requires_repro_binary=False,
            target_os="soAny",
        )
        with mock.patch.object(
            inventory, "CATALOG_CACHE_PATH", scratch_cache
        ), mock.patch.dict(inventory._CATALOG_INDEX_MEMO, {}, clear=True):
            index = inventory.catalog_index(REPO_ROOT, [spec], use_cache=True)
        # The negative entry was NOT replayed: the binary was re-probed and
        # answered. Under the old code this asserted "timeout" forever.
        self.assertEqual(index[spec.source]["status"], "ok")

        # The `ok` result from that run WAS persisted — the cache still
        # does its job.
        written = inventory.load_catalog_cache(cache_path)
        self.assertEqual(written[source]["result"]["status"], "ok")

        # The READ-side guard, isolated. The assertion above would also be
        # satisfied by the serial retry alone (an environmental reason is
        # re-probed even if it was replayed from cache), so it does not on
        # its own prove that the reader refuses a cached failure. An
        # INTRINSIC cached failure is never retried, so replaying one would
        # survive to the result — which is exactly what this catches.
        cache_path.write_text(
            json.dumps(
                {
                    "version": inventory.CATALOG_CACHE_VERSION,
                    "entries": {
                        source: {
                            "key": key,
                            "result": {
                                "status": "no-protocol-support",
                                "detail": "stale negative entry",
                            },
                        }
                    },
                }
            ),
            encoding="utf-8",
        )
        with mock.patch.object(
            inventory, "CATALOG_CACHE_PATH", scratch_cache
        ), mock.patch.dict(inventory._CATALOG_INDEX_MEMO, {}, clear=True):
            index = inventory.catalog_index(REPO_ROOT, [spec], use_cache=True)
        self.assertEqual(index[spec.source]["status"], "ok")

        # And the write side refuses to persist a non-ok result, including
        # an INTRINSIC one. Nothing about a failed probe is cacheable: the
        # cache key is size+mtime, so re-probing an unchanged binary is
        # cheap next to replaying a wrong answer.
        def never_enumerates(binary_path, cwd, env, timeout_seconds):
            return {
                "status": "no-protocol-support",
                "detail": "no protocol marker string present in the binary",
            }

        # Start from an empty cache so the probe actually runs (the `ok`
        # entry just written would otherwise be reused, correctly).
        cache_path.unlink()
        with mock.patch.object(
            inventory, "CATALOG_CACHE_PATH", scratch_cache
        ), mock.patch.object(
            inventory, "probe_binary_catalog", never_enumerates
        ), mock.patch.dict(inventory._CATALOG_INDEX_MEMO, {}, clear=True):
            index = inventory.catalog_index(REPO_ROOT, [spec], use_cache=True)
        self.assertEqual(index[spec.source]["status"], "no-protocol-support")
        written = inventory.load_catalog_cache(cache_path)
        self.assertNotIn(source, written)
        for cached_source, entry in written.items():
            with self.subTest(cached=cached_source):
                self.assertEqual(entry["result"]["status"], "ok")

    def test_environmental_probe_failure_aborts_instead_of_quarantining(self):
        """A timeout is not a fact about a test, so it may not become one.

        Before this change a probe `timeout` was cached AND recorded as a
        quarantine entry, which meant a busy afternoon permanently mutated
        the pinned quarantine set and the case totals derived from it.

        The required behaviour: retry serially with a longer budget, and if
        the retry also fails, ABORT with an explicit environment error.
        """
        self.require_fully_built_test_tree()
        # Run the real shim binary under the protocol variables supplied by an
        # outer per-case runner.  Those variables are not themselves the cause:
        # the codetracer Nim fork redirects descriptor 1 to stderr during
        # ``std/unittest`` module initialisation, before the shim's own exit hook
        # writes its catalog.  The old shim therefore returned zero with valid
        # JSON wholly on stderr and an empty stdout, which this exact consumer
        # boundary rejected as ``empty-output``.
        binary = (
            REPO_ROOT
            / "build/test-bin/t_smoke_ct_test_unittest_parallel"
        )
        self.assertTrue(binary.is_file(), f"missing built test binary: {binary}")
        with tempfile.TemporaryDirectory(
            prefix="repro-shim-catalog-"
        ) as scratch:
            env = inventory.catalog_probe_env()
            env.update(
                {
                    "NIMTEST_RESULT_FILE": str(Path(scratch) / "outer.json"),
                    "NIMTEST_OUTPUT_LVL": "PRINT_NONE",
                    "NIMTEST_COLOR": "never",
                }
            )
            completed = subprocess.run(
                [str(binary), "--list-json"],
                capture_output=True,
                text=True,
                errors="replace",
                timeout=30,
                cwd=scratch,
                env=env,
            )
            self.assertEqual(completed.returncode, 0, completed.stderr)
            self.assertNotEqual(completed.stdout.strip(), "")
            self.assertEqual(completed.stderr, "")
            document = json.loads(completed.stdout)
            self.assertEqual(document["summary"]["total"], 2)

            outcome = inventory.probe_binary_catalog(
                binary, Path(scratch), env, timeout_seconds=30
            )
            self.assertEqual(outcome["status"], "ok", outcome)
            self.assertEqual(len(outcome["cases"]), 2)

        # Darwin's nix dev shell publishes its runtime closure through the
        # Linux-named variable only. The inventory must translate that value
        # into the child environment BEFORE subprocess.run starts; mutating
        # os.environ after this snapshot cannot repair an already-created
        # probe environment.
        with mock.patch.object(sys, "platform", "darwin"), mock.patch.dict(
            os.environ,
            {
                "LD_LIBRARY_PATH": "/nix/store/clingo/lib:/nix/store/zstd/lib",
                "DYLD_LIBRARY_PATH": "/existing/dyld:/nix/store/clingo/lib",
                "DYLD_FALLBACK_LIBRARY_PATH": "/existing/fallback",
            },
            clear=True,
        ):
            probe_env = inventory.catalog_probe_env()
            self.assertEqual(
                probe_env["DYLD_LIBRARY_PATH"],
                "/nix/store/clingo/lib:/nix/store/zstd/lib:/existing/dyld",
            )
            self.assertEqual(
                probe_env["DYLD_FALLBACK_LIBRARY_PATH"],
                "/nix/store/clingo/lib:/nix/store/zstd/lib:/existing/fallback",
            )
            os.environ["LD_LIBRARY_PATH"] = "/too/late"
            self.assertNotIn("/too/late", probe_env["DYLD_LIBRARY_PATH"])

        spec = inventory.TestSpec(
            source="tests/unit/t_declared_package_deps_from_recipe.nim",
            binary="build/test-bin/t_declared_package_deps_from_recipe",
            defines=[],
            requires_repro_binary=False,
            target_os="soAny",
        )
        budgets: list[int] = []

        def always_times_out(binary_path, cwd, env, timeout_seconds):
            budgets.append(timeout_seconds)
            return {
                "status": "timeout",
                "detail": f"--list-json exceeded {timeout_seconds}s",
            }

        with mock.patch.object(
            inventory, "probe_binary_catalog", always_times_out
        ), mock.patch.dict(inventory._CATALOG_INDEX_MEMO, {}, clear=True):
            with self.assertRaises(inventory.CatalogEnvironmentError) as caught:
                inventory.catalog_index(REPO_ROOT, [spec], use_cache=False)
        message = str(caught.exception)
        self.assertIn("timeout", message)
        self.assertIn(spec.source, message)
        # It was retried, and the retry budget was LARGER than the
        # parallel-pass budget: a contended parallel pass is the dominant
        # cause of these failures, so re-measuring with the same bound
        # would prove nothing.
        self.assertEqual(len(budgets), 2)
        self.assertGreater(budgets[1], budgets[0])
        self.assertEqual(budgets[0], inventory.CATALOG_PROBE_TIMEOUT_SECONDS)
        self.assertEqual(
            budgets[1], inventory.CATALOG_PROBE_RETRY_TIMEOUT_SECONDS
        )

        # A transient failure that clears on the retry is NOT an abort and
        # NOT a quarantine: the serial pass is believed.
        attempts: list[int] = []

        def times_out_once(binary_path, cwd, env, timeout_seconds):
            attempts.append(timeout_seconds)
            if len(attempts) == 1:
                return {"status": "timeout", "detail": "transient"}
            return {"status": "ok", "cases": []}

        with mock.patch.object(
            inventory, "probe_binary_catalog", times_out_once
        ), mock.patch.dict(inventory._CATALOG_INDEX_MEMO, {}, clear=True):
            index = inventory.catalog_index(REPO_ROOT, [spec], use_cache=False)
        self.assertEqual(index[spec.source]["status"], "ok")
        self.assertEqual(len(attempts), 2)

        # Defence in depth on the timeout constant itself. The slowest
        # binary in the tree needs ~230 s at idle and the suite was
        # observed inflating ~7x under load (703 s against a ~104 s
        # baseline), so a bound below ~1610 s is a bound that load alone
        # can cross.
        self.assertGreaterEqual(inventory.CATALOG_PROBE_TIMEOUT_SECONDS, 1610)

    def test_probe_never_runs_a_test_binary_inside_the_repository(self):
        """The probe must not be able to change the fingerprint it records.

        `source_fingerprint` hashes `git ls-files --others
        --exclude-standard`, i.e. untracked files. The probe executes 1206
        test binaries 16 at a time; a recipe binary was observed dropping
        `test_kglobalaccel_source_linkerArgs.txt` into its working
        directory. With `cwd` at the repo root that stray file is an
        untracked file, so the measurement perturbed its own input.
        """
        # `catalog_index` only reaches the probe for a binary that EXISTS, so
        # with the binary absent `seen` stays empty and the assertion below
        # measures the missing build rather than the probe's working
        # directory.
        self.require_fully_built_test_tree()
        seen: list[Path] = []

        def record_cwd(binary_path, cwd, env, timeout_seconds):
            seen.append(Path(cwd))
            return {"status": "ok", "cases": []}

        spec = inventory.TestSpec(
            source="tests/unit/t_declared_package_deps_from_recipe.nim",
            binary="build/test-bin/t_declared_package_deps_from_recipe",
            defines=[],
            requires_repro_binary=False,
            target_os="soAny",
        )
        with mock.patch.object(
            inventory, "probe_binary_catalog", record_cwd
        ), mock.patch.dict(inventory._CATALOG_INDEX_MEMO, {}, clear=True):
            inventory.catalog_index(REPO_ROOT, [spec], use_cache=False)
        self.assertEqual(len(seen), 1)
        probe_cwd = seen[0].resolve()
        self.assertNotEqual(probe_cwd, REPO_ROOT.resolve())
        self.assertNotIn(REPO_ROOT.resolve(), probe_cwd.parents)

    def test_no_cache_flag_exists_and_reaches_the_catalog_index(self):
        """`--no-catalog` was the only escape hatch, and it is the wrong one.

        A poisoned cache could previously be cleared only by deleting the
        file by hand: `--no-catalog` disables probing altogether and falls
        back to the static scan, which is the known-broken counter. A
        cache bypass must keep the binary as the enumeration authority.
        """
        args = inventory.parse_args([])
        self.assertFalse(args.no_cache)
        args = inventory.parse_args(["--no-cache"])
        self.assertTrue(args.no_cache)
        # `--no-cache` is not `--no-catalog`: probing stays on.
        self.assertFalse(args.no_catalog)

        captured: dict[str, object] = {}

        def fake_index(root, specs, **kwargs):
            captured.update(kwargs)
            return {}

        with mock.patch.object(inventory, "catalog_index", fake_index):
            inventory.build_inventory(REPO_ROOT, None, use_catalog_cache=False)
        self.assertIs(captured.get("use_cache"), False)

    # -----------------------------------------------------------------
    # Run-catalog seed (the runner's probe, reused instead of repeated)
    # -----------------------------------------------------------------
    #
    # `scripts/run_tests.sh` runs the test runner and this inventory in the
    # same invocation, and both enumerated all ~1500 binaries through the
    # same `--list-json`. The runner now publishes its probe and this module
    # consumes it. Everything below is about the SAME property, stated from
    # both sides: the seed may remove work and may never invent a fact.
    #
    # These use synthetic documents rather than a live runner on purpose. The
    # property under test is what this module does with a document it is
    # handed, including documents a correct runner would never write, and
    # every one of those is reachable from a stale file, a half-written file,
    # or a different checkout. A real runner can produce the good case only.

    def _seed_document(self, stem, binary, cases, **overrides):
        """A minimal run catalog naming one binary, with real stat values."""
        info = binary.stat()
        node = {
            "protocol": True,
            "tests": {row["name"]: row.get("bodyHash", "") for row in cases},
            "cases": cases,
            "size": info.st_size,
            "mtimeNs": info.st_mtime_ns,
            "binary": str(binary),
        }
        node.update(overrides.pop("node", {}))
        document = {
            "version": 1,
            "caseDetailVersion": inventory.RUN_CATALOG_CASE_DETAIL_VERSION,
            "projectRoot": str(REPO_ROOT),
            "binDir": "build/test-bin",
            "binaries": {stem: node},
        }
        document.update(overrides)
        path = Path(tempfile.mkdtemp(prefix="repro-run-catalog-")) / "cat.json"
        path.write_text(json.dumps(document), encoding="utf-8")
        return path

    def _seed_spec(self):
        """A spec whose binary exists on this tree, or None."""
        nim_specs, _ = inventory.parse_repro_tests(REPO_ROOT)
        for spec in nim_specs:
            if (REPO_ROOT / spec.binary).is_file():
                return spec
        return None

    def test_the_seed_removes_the_probe_and_carries_every_retained_field(self):
        """The good case, and the only one a correct runner produces.

        Asserted through `catalog_index` rather than through the loader, so
        the thing measured is what the inventory ENDS UP WITH -- the same
        `{"status": "ok", "cases": [...]}` shape a live probe produces, with
        every `CATALOG_CASE_FIELDS` key present. A seed that dropped a field
        would still make the inventory faster and would be a regression.
        """
        spec = self._seed_spec()
        if spec is None:
            raise unittest.SkipTest("no built test binary on this tree")
        row = {field: None for field in inventory.CATALOG_CASE_FIELDS}
        row.update(
            {
                "name": "seeded suite::seeded case",
                "suite": "seeded suite",
                "test": "seeded case",
                "file": "t_seeded.nim",
                "line": 7,
                "column": 2,
                "kind": "in-process",
                "group": "@global",
                "threadsRequired": 1,
                "xfail": None,
                "tags": [],
                "bodyHash": "__seededhash",
                "deterministic": True,
            }
        )
        path = self._seed_document(
            Path(spec.binary).stem, REPO_ROOT / spec.binary, [row]
        )

        def refuse(*args, **kwargs):
            self.fail(
                "catalog_index probed a binary the run catalog already "
                "described; the seed is supposed to remove exactly this work"
            )

        with mock.patch.dict(
            os.environ, {inventory.RUN_CATALOG_ENV: str(path)}
        ), mock.patch.object(
            inventory, "probe_binary_catalog", refuse
        ), mock.patch.dict(
            inventory._CATALOG_INDEX_MEMO, {}, clear=True
        ), mock.patch.object(
            inventory, "CATALOG_CACHE_PATH", Path(path.parent / "cache.json")
        ):
            index = inventory.catalog_index(REPO_ROOT, [spec], use_cache=True)
        self.assertEqual(index[spec.source]["status"], "ok")
        self.assertEqual(index[spec.source]["cases"], [row])
        # Field coverage is the actual risk here, so it is asserted as a set
        # identity and not by spot-checking three keys.
        self.assertEqual(
            set(index[spec.source]["cases"][0]),
            set(inventory.CATALOG_CASE_FIELDS),
        )
        # `xfail: null` survives as None. The runner's own typed view renders
        # it to "", which is why the document republishes the producer's rows
        # rather than that view; if this ever reads "" the two have been
        # confused again.
        self.assertIsNone(index[spec.source]["cases"][0]["xfail"])

    def test_every_way_of_not_understanding_the_seed_means_probe_it(self):
        """Fail-closed, enumerated. None of these may reuse anything.

        The failure mode being excluded is a seed that answers "ok, zero
        cases" for a binary it did not understand: that is a coverage loss
        with a green shape, which is the exact class this whole module's
        quarantine taxonomy exists to prevent.
        """
        spec = self._seed_spec()
        if spec is None:
            raise unittest.SkipTest("no built test binary on this tree")
        stem = Path(spec.binary).stem
        binary = REPO_ROOT / spec.binary
        row = {
            "name": "s::c",
            "suite": "s",
            "test": "c",
            "bodyHash": "__h",
        }

        cases = {
            "future case-detail version": self._seed_document(
                stem, binary, [row], caseDetailVersion=99
            ),
            "no case-detail version at all": self._seed_document(
                stem, binary, [row], caseDetailVersion=None
            ),
            "another checkout's project root": self._seed_document(
                stem, binary, [row], projectRoot="/somewhere/else"
            ),
            "size moved since the runner looked": self._seed_document(
                stem, binary, [row], node={"size": 1}
            ),
            "mtime moved since the runner looked": self._seed_document(
                stem, binary, [row], node={"mtimeNs": 1}
            ),
            "no stat recorded": self._seed_document(
                stem, binary, [row], node={"size": None, "mtimeNs": None}
            ),
            "opaque to the runner": self._seed_document(
                stem, binary, [row], node={"protocol": False}
            ),
            "rows the runner could not shape": self._seed_document(
                stem, binary, [row], node={"cases": ["not an object"]}
            ),
            "a binary it does not mention": self._seed_document(
                "t_some_other_binary_entirely", binary, [row]
            ),
            "not a catalog at all": self._seed_document(
                stem, binary, [row], binaries="nope"
            ),
        }
        missing = Path(tempfile.mkdtemp(prefix="repro-run-catalog-")) / "absent.json"
        cases["no file there"] = missing
        malformed = missing.parent / "malformed.json"
        malformed.write_text("{not json", encoding="utf-8")
        cases["not JSON"] = malformed

        # Asserted through `catalog_index`, not through the loader, because
        # the two halves refuse in different places and the property is about
        # the OUTCOME, not about which half refused. The loader rejects a
        # document it cannot read; a document that reads fine but claims a
        # size or mtime the binary no longer has is rejected by the same gate
        # that rejects a stale on-disk cache entry. Testing each half against
        # its own half would let a case fall between them.
        for label, path in cases.items():
            with self.subTest(refusal=label):
                probed: list[Path] = []

                def record(binary_path, cwd, env, timeout_seconds):
                    probed.append(binary_path)
                    return {"status": "ok", "cases": []}

                with mock.patch.dict(
                    os.environ, {inventory.RUN_CATALOG_ENV: str(path)}
                ), mock.patch.object(
                    inventory, "probe_binary_catalog", record
                ), mock.patch.dict(
                    inventory._CATALOG_INDEX_MEMO, {}, clear=True
                ), mock.patch.object(
                    inventory,
                    "CATALOG_CACHE_PATH",
                    Path(path.parent / f"cache-{abs(hash(label))}.json"),
                ):
                    inventory.catalog_index(REPO_ROOT, [spec], use_cache=True)
                self.assertEqual(
                    [p.name for p in probed],
                    [Path(spec.binary).name],
                    f"{label!r} reused a catalog entry instead of probing; "
                    "every way of not understanding the catalog must resolve "
                    "to probing",
                )

    def test_no_cache_means_no_seed_either(self):
        """`--no-cache` means "do not reuse a probe result".

        A republished probe result is a probe result. Honouring the flag for
        the on-disk cache but not for the seed would leave the documented
        escape hatch quietly unable to force a real probe.
        """
        spec = self._seed_spec()
        if spec is None:
            raise unittest.SkipTest("no built test binary on this tree")
        path = self._seed_document(
            Path(spec.binary).stem,
            REPO_ROOT / spec.binary,
            [{"name": "s::c", "suite": "s", "test": "c", "bodyHash": "__h"}],
        )
        probed: list[Path] = []

        def record(binary_path, cwd, env, timeout_seconds):
            probed.append(binary_path)
            return {"status": "ok", "cases": []}

        with mock.patch.dict(
            os.environ, {inventory.RUN_CATALOG_ENV: str(path)}
        ), mock.patch.object(
            inventory, "probe_binary_catalog", record
        ), mock.patch.dict(
            inventory._CATALOG_INDEX_MEMO, {}, clear=True
        ):
            inventory.catalog_index(REPO_ROOT, [spec], use_cache=False)
        self.assertEqual(len(probed), 1)

    def test_the_suite_runner_wires_the_runner_to_the_inventory(self):
        """The wiring, not just the two halves.

        Three separate things have to be true at once for the duplicate probe
        to actually disappear, and each is invisible from the other two: the
        runner must be asked to publish, the inventory must be told where,
        and the Nim phase must run BEFORE the Python one. Any single one
        silently reverting leaves a suite that still works and is still
        paying twice, which is precisely the state this replaced.
        """
        runner = (REPO_ROOT / "scripts/run_tests.sh").read_text(
            encoding="utf-8"
        )
        self.assertIn("--catalog-write=", runner)
        self.assertIn(f"export {inventory.RUN_CATALOG_ENV}=", runner)
        nim_phase = runner.index("--catalog-write=")
        python_phase = runner.index("find tests -type f -name 'test_*.py'")
        self.assertLess(
            nim_phase,
            python_phase,
            "the Nim phase must run before the Python phase; the inventory "
            "consumes a catalog the runner has not written yet otherwise",
        )
        # The requirement that outlives the reorder: a missing binary is a
        # build defect here, never a skip.
        self.assertLess(
            runner.index(f"export {REQUIRE_BUILT_TREE_ENV}=1"),
            python_phase,
        )
        # A failing Nim phase must not delete the Python phase's measurement
        # now that the Python phase is downstream of it.
        self.assertIn("nim_phase_status", runner)

    def test_absolute_paths_are_redacted_to_their_basename(self):
        """The sanitizer keeps the signal and drops the host."""
        self.assertEqual(
            inventory.redact_absolute_paths(
                "error while loading shared libraries: "
                "/nix/store/abc-clingo/lib/libclingo.so.4"
            ),
            "error while loading shared libraries: <abs>/libclingo.so.4",
        )
        # Relative paths and URLs are untouched: over-redaction would
        # destroy the parts of the artifact that are legitimately stable.
        for kept in (
            "build/test-bin/t_thing",
            "libs/repro_peer_cache/tests/t_n7_multicast_windows_smoke.nim",
            "https://example.invalid/a/b/c",
        ):
            with self.subTest(kept=kept):
                self.assertEqual(inventory.redact_absolute_paths(kept), kept)

    def render_failed_tests_section(self, doc: dict) -> str:
        """Summarize a runner document and render its failure section.

        Goes through the real `summarize_runner` -> `render_failed_tests_section`
        path, so an assertion here covers the producer and the renderer
        together rather than a hand-built intermediate.
        """
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "parallel-run.json"
            path.write_text(json.dumps(doc), encoding="utf-8")
            summary = inventory.summarize_runner(path)
        return "\n".join(inventory.render_failed_tests_section(summary))

    def test_runner_summary_names_every_case_and_splits_harness_errors(self):
        """The consumer side of the runner's reporting contract.

        Two properties of ``test-logs/parallel-run.json`` that gates depend
        on, asserted here because this is the function every gate goes
        through:

        1. every entry is nameable from the artifact alone — an entry with
           a missing or blank ``name`` pushes verification back to grepping
           the console log, which is the practice that let a false "zero
           skips" conclusion survive three consecutive runs that each
           carried 176 skips; and
        2. ``ERROR`` (the harness could not run the case) is reported
           separately from ``FAIL`` (the case ran and failed). Merging them
           in the consumer would undo the split the runner makes, and the
           two demand different responses: one is a defect in the tree, the
           other is a defect in the run.
        """
        doc = {
            "summary": {
                "total": 4,
                "passed": 1,
                "failed": 1,
                "skipped": 1,
                "harness_errors": 1,
                "status_disagreements": 0,
            },
            "tests": [
                {
                    "binary_stem": "t_alpha",
                    "name": "passes",
                    "suite": "alpha",
                    "qualified_name": "alpha::passes",
                    "run_name": "alpha::passes",
                    "protocol_aware": True,
                    "status": "PASS",
                    "duration_ms": 5,
                },
                {
                    "binary_stem": "t_alpha",
                    "name": "fails",
                    "suite": "alpha",
                    "qualified_name": "alpha::fails",
                    "run_name": "alpha::fails",
                    "protocol_aware": True,
                    "status": "FAIL",
                    "duration_ms": 6,
                },
                {
                    "binary_stem": "t_alpha",
                    "name": "skips",
                    "suite": "alpha",
                    "qualified_name": "alpha::skips",
                    "run_name": "alpha::skips",
                    "protocol_aware": True,
                    "status": "SKIP",
                    "duration_ms": 0,
                },
                {
                    "binary_stem": "t_alpha",
                    "name": "never started",
                    "suite": "alpha",
                    "qualified_name": "alpha::never started",
                    "run_name": "alpha::never started",
                    "protocol_aware": True,
                    "status": "ERROR",
                    "harness_error": "spawn failed: Bad file descriptor",
                    "duration_ms": 83,
                },
            ],
        }
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "parallel-run.json"
            path.write_text(json.dumps(doc), encoding="utf-8")
            report = inventory.summarize_runner(path)

        self.assertIsNotNone(report)
        self.assertEqual(report["unnamedCaseCount"], 0)
        self.assertEqual([t["name"] for t in report["failedTests"]], ["fails"])
        self.assertEqual(
            [t["name"] for t in report["harnessErrorTests"]], ["never started"]
        )
        self.assertEqual(
            report["harnessErrorTests"][0]["harness_error"],
            "spawn failed: Bad file descriptor",
        )
        self.assertEqual(report["unrecognizedStatusTests"], [])

        # And the detection side: a nameless entry must be counted, not
        # quietly tolerated. This is the regression the artifact had —
        # every entry carried only ``qualified_name`` and consumers
        # reading ``name`` saw ``None`` across the whole run.
        damaged = json.loads(json.dumps(doc))
        del damaged["tests"][0]["name"]
        damaged["tests"][1]["name"] = "   "
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "parallel-run.json"
            path.write_text(json.dumps(damaged), encoding="utf-8")
            report = inventory.summarize_runner(path)
        self.assertEqual(report["unnamedCaseCount"], 2)
        self.assertEqual(
            [t["qualified_name"] for t in report["unnamedCases"]],
            ["alpha::passes", "alpha::fails"],
        )

        # ---- and the RENDERED half of the same contract ----------------
        # Splitting ERROR out of FAIL in `summarize_runner` closed a hole
        # in the runner and opened the same hole one layer up: the
        # "## Failed Tests" section rendered `failedTests` only, so a run
        # that exited NON-ZERO purely on harness errors printed a green
        # "No failed tests were reported" sentence into the tracked
        # baseline. `harnessErrorTests` and `unrecognizedStatusTests`
        # rendered nowhere at all.
        rendered = self.render_failed_tests_section(doc)
        # Every non-passing outcome is named.
        self.assertIn("alpha::fails", rendered)
        self.assertIn("alpha::never started", rendered)
        # ...and the ERROR carries its reason, not just its name: a fixed
        # category in this tracked report, and the digest of the harness's
        # text. The text itself is the run's, not the tree's, and stays in
        # the build-local case catalog.
        harness_text = b"spawn failed: Bad file descriptor"
        self.assertIn("| ERROR | harness-error |", rendered)
        self.assertIn(
            f"harness_error: {len(harness_text)} bytes, sha256 "
            + hashlib.sha256(harness_text).hexdigest()[:16],
            rendered,
        )
        self.assertNotIn("spawn failed", rendered)
        # The green sentence must not appear while anything is red.
        self.assertNotIn("No failed tests", rendered)

        # A run whose ONLY non-passing outcome is a harness error is the
        # exact shape that used to render green. Assert it directly:
        # zero FAILs must not buy a clean report.
        errors_only = json.loads(json.dumps(doc))
        errors_only["tests"] = [
            t for t in errors_only["tests"] if t["status"] != "FAIL"
        ]
        rendered_errors_only = self.render_failed_tests_section(errors_only)
        self.assertIn("alpha::never started", rendered_errors_only)
        self.assertNotIn("No failed tests", rendered_errors_only)

        # An unrecognized status is a protocol violation and must also
        # reach the page rather than being silently dropped.
        weird = json.loads(json.dumps(doc))
        weird["tests"][1]["status"] = "BANANA"
        rendered_weird = self.render_failed_tests_section(weird)
        self.assertIn("alpha::fails", rendered_weird)
        self.assertIn("BANANA", rendered_weird)

        # Only an entirely clean run may say so.
        clean = json.loads(json.dumps(doc))
        clean["tests"] = [t for t in clean["tests"] if t["status"] == "PASS"]
        self.assertIn("No failed tests", self.render_failed_tests_section(clean))

        # The excerpt column must survive a per-case failure, whose
        # `stdout` is empty by construction (a `--run` child registers no
        # console formatter, so it prints nothing). Before this, the
        # column rendered blank for exactly those failures.
        per_case = {
            "status": "FAIL",
            "qualified_name": "alpha::fails",
            "checkpoints": ["t_x.nim(9, 12): Check failed: 1 == 2", "1 was 1"],
            "exception": None,
            "stdout": "",
        }
        self.assertIn("Check failed: 1 == 2", inventory.failure_excerpt(per_case))

    def test_nim_case_counter_reads_declarations_not_fixture_text(self):
        """The lexer's own properties, lifted out of the binary-gated test.

        These four assertions read fixture STRINGS, not the tree: they need
        no built binary and no inventory. They used to be reached only
        through `test_static_inventory_covers_every_declared_test`, which
        dies on the first missing binary — so in a working tree the scanner
        had no coverage at all. They now run unconditionally, and the
        capability check below can no longer take them down with it.
        """
        self.assert_nim_case_counter_lexes_declarations_not_fixture_text()
        self.assert_nim_case_counter_accepts_compiler_backed_statement_forms()
        self.assert_nim_case_counter_resolves_only_imported_unittest_receivers()
        self.assert_nim_case_counter_rejects_compiler_rejected_operator_endings()

    def test_the_tracked_inventory_is_current_with_this_tree(self):
        """The other half of the split: the artifact only a build can produce.

        `SourceInventoryArtifactTests` holds the build-free half to the tree
        with a check a contributor can run and fix in seconds. This holds the
        REST of `benchmarks/reports/reprobuild-suite-m0-inventory.json` -- the
        authoritative per-binary case counts, the count-source census and the
        quarantine -- and it is here, behind the built-tree guard, because
        here is the only place in the repository where the artifact can be
        both evaluated and regenerated. `scripts/run_tests.sh` has just built
        `.#test-builds` when this runs, so a disagreement is a stale artifact
        and not a working-tree state.

        Nothing checked this before. That is why the document was six commits
        stale: `inventory_data()` builds a LIVE inventory, so every assertion
        in this class was about the tree and none was about the file. A
        tracked artifact nothing compares to anything is a document, not
        evidence.

        `timing`, `runnerSummaries`, `footprint` and ephemeral metadata are
        excluded. `metadata.catalogHost` is retained because it identifies
        which exact platform cases to subtract before comparing catalogs.
        """
        self.require_fully_built_test_tree()
        live = self.inventory_data()
        tracked = inventory.load_tracked_inventory(REPO_ROOT)

        # The build-free half, compared through the same projection the cheap
        # gate uses -- so the two tracked artifacts cannot describe different
        # suites.
        self.assertEqual(
            inventory.inventory_source_projection(tracked),
            inventory.inventory_source_projection(live),
            "the tracked inventory's build-free half disagrees with this "
            "tree; regenerate it: python3 "
            "scripts/reprobuild_suite_inventory.py",
        )

        # Resolve platform differences through the SAME exact-name gate this
        # assertion relies on, so running only currency still validates its
        # normalization oracle. No platform-conditioned source is exempted.
        self.assert_linux_darwin_catalog_delta_is_exact(live)
        exclusive, _ = self.linux_darwin_catalog_ledger()
        quarantine_by_os = self.catalog_quarantine_by_os()
        self.assertEqual(
            inventory.catalog_currency_projection(tracked, exclusive, quarantine_by_os),
            inventory.catalog_currency_projection(live, exclusive, quarantine_by_os),
            "the tracked inventory's catalog differs after exact platform "
            "normalization; regenerate it on a fully built tree",
        )
        if tracked["metadata"]["catalogHost"] == live["metadata"]["catalogHost"]:
            # On the recording host, even normalization is unnecessary: keep
            # the original exact totals, provenance census and quarantine.
            self.assertEqual(tracked["static"]["sourceCaseCount"], live["static"]["sourceCaseCount"])
            self.assertEqual(tracked["catalogEnumeration"]["countSourceCounts"], live["catalogEnumeration"]["countSourceCounts"])
            self.assertEqual(
                [(item["source"], item["reason"]) for item in tracked["catalogEnumeration"]["quarantine"]],
                [(item["source"], item["reason"]) for item in live["catalogEnumeration"]["quarantine"]],
            )

    def test_static_inventory_covers_every_declared_test(self):
        self.require_fully_built_test_tree()
        data = self.inventory_data()
        self.assert_nde0a_catalog_preserves_real_cross_platform_and_linux_coverage(
            data
        )
        self.assert_linux_darwin_catalog_delta_is_exact(data)
        self.assert_inventory_case_counts_pin_multiline_and_fixture_regressions(data)
        self.assert_runtime_compiler_flow_inventory(data)
        nim_specs, python_specs = inventory.parse_repro_tests(REPO_ROOT)
        declarations = (REPO_ROOT / "repro_tests.nim").read_text(encoding="utf-8")
        declared_nim_count = len(
            re.findall(r"(?m)^\s*TestSpec\(\s*$", declarations)
        )
        python_block = re.search(
            r"const\s+pythonTestPaths\*:\s*seq\[string\]\s*=\s*@\[(.*?)\]",
            declarations,
            re.S,
        )
        self.assertIsNotNone(python_block)
        declared_python_count = len(
            re.findall(r'(?m)^\s*"[^"]+\.py",?\s*$', python_block.group(1))
        )
        # Exact checked-in graph specification counts, read textually from
        # repro_tests.nim. This is an independent reading of the same
        # generated file as the parse_repro_tests pins above, so a dropped,
        # duplicated, or hand-edited specification fails here too.
        # Same +1 (upstream) / +4 (this branch) split as the
        # parse_repro_tests pin above; see the comment there.
        # 1204 -> 1207 for M2 step 2's three new test sources, each pinned
        # individually in `expected_m2_step2_sources`.
        # 1208 -> 1209 for the daemon accept-loop survival regression,
        # pinned individually in `expected_enrollments`.
        # 1209 -> 1210 for the M2 step-1 catalog-selection regression,
        # pinned individually in `expected_enrollments`.
        # 1210 -> 1212 for the two integration sources the workspace-CLI
        # verb split (`0b9205f7`) added, each pinned individually in
        # `expected_enrollments`; its six renames net to zero and are
        # pinned there too.
        # 4 -> 5: `tests/unit/test_package_root_anchor.py`, the
        # package-root-anchor guard added with the nim-fork bump to 4e93a8a4.
        # 1212 -> 1213: the one source this change adds,
        # `t_protocol_document_survives_suite_body_echo.nim`.
        # 1213 -> 1220: the six one-case develop sources from `b2dabbc96` and
        # the one-case SHA-pinned-manifest regression from `6b342175e`, listed
        # beside the parsed-spec aggregate assertion above.
        # 1220 -> 1225: the five one-case develop regressions from upstream
        # `391a892a4`, pinned individually in `expected_enrollments` above.
        # Four recovered graph enrollments plus fail-closed: 1225 -> 1230;
        # upstream 11cea6789 then adds six: 1236. The linked-worktree source
        # is the one new generated graph entry, producing 1237.
        # 1237 -> 1239: the `develop --all` post-condition source and the
        # recovered `t_branch_fork_clones_root_submodules.nim`, both pinned
        # individually beside the parsed-spec aggregate above.
        # 1239 -> 1216: M4's solver consolidation batch (-24 members, +1
        # bundle). See the `len(nim_specs)` pin above for why this number
        # falling is the intent and `nim_total` holding is the check.
        # 1216 -> 1217: the order-independence regression.
        #
        # THE TWO LITERALS THAT STOOD HERE ARE REMOVED. They said 1240 and 5
        # while the parse-side pin fifty lines of ledger earlier said 1243,
        # so the two readings this block exists to CROSS-CHECK disagreed with
        # each other by three — an impossible state that survived because the
        # whole method sits behind the built-tree guard and never ran.
        #
        # What the block is actually for survives intact, and is the next two
        # lines: `repro_tests.nim` is read twice by two unrelated mechanisms —
        # `parse_repro_tests`, which understands the file's structure, and a
        # flat `^\s*TestSpec\($` / `"…\.py"` regex, which does not — and the
        # two must agree. A hand-edited, duplicated or truncated specification
        # breaks that agreement whatever the totals happen to be. The absolute
        # size of the set is pinned per source against the checked-in baseline
        # in `assert_inventory_case_counts_pin_multiline_and_fixture_regressions`
        # above and in `StaticCaseCountBaselineTests`, which needs no build.
        self.assertEqual(len(nim_specs), declared_nim_count)
        self.assertEqual(len(python_specs), declared_python_count)
        for enrolled in (
            "recipes/packages/source/dejavu-fonts/"
            "test_dejavu_fonts_source.nim",
            "recipes/packages/source/font-util/test_font_util_source.nim",
            "recipes/packages/source/libpciaccess/"
            "test_libpciaccess_source.nim",
            "recipes/packages/source/util-macros/test_util_macros_source.nim",
            "recipes/packages/source/xorg-server/test_xorg_server_source.nim",
            "recipes/packages/source/grub/test_grub_source.nim",
            "tests/integration/"
            "t_branch_forks_new_workspace_on_feature_branch.nim",
        ):
            with self.subTest(enrolled_source=enrolled):
                self.assertIn(enrolled, {spec.source for spec in nim_specs})
        self.assertEqual(
            len({spec.source for spec in nim_specs}), declared_nim_count
        )
        self.assertEqual(
            len({spec.binary for spec in nim_specs}), declared_nim_count
        )
        self.assertTrue(
            all((REPO_ROOT / spec.source).is_file() for spec in nim_specs + python_specs)
        )
        self.assertEqual(
            data["static"]["testEntryCount"],
            declared_nim_count + declared_python_count,
        )
        # 1211 -> 1212: the one new Nim spec above (1208 nim + 4 python).
        # 1212 -> 1213: the daemon accept-loop survival regression
        # (1209 nim + 4 python).
        # 1213 -> 1214: the M2 step-1 catalog-selection regression
        # (1210 nim + 4 python).
        #
        # 1214 -> 1217 = 1212 nim + 5 python: +2 nim for the sources
        # `0b9205f7` added (its six renames net to zero), +1 python for the
        # package-root-anchor guard.
        # 1217 -> 1218 = 1213 nim + 5 python: the one new nim source.
        # 1218 -> 1225 = 1220 nim + 5 python: the seven develop sources above.
        # 1225 -> 1230 = 1225 nim + 5 python: upstream `391a892a4`'s five
        # additional, individually pinned develop sources.
        # The recovered graph enrollments plus fail-closed move 1230 -> 1235;
        # upstream 11cea6789's six pinned sources move 1235 -> 1241.
        # The linked-worktree regression then adds one Nim entry: 1242.
        # Final graph: 1239 Nim + 5 Python = 1244 entries — the two sources
        # the graph regeneration enrols.
        # 1244 -> 1221 = 1216 Nim + 5 Python: M4's solver consolidation batch.
        # 1221 -> 1222 = 1217 Nim + 5 Python.
        # Upstream 84dd86a35 adds three membership-model sources: 1245.
        #
        # THE LITERAL IS REMOVED. `1245` was a third writing of the same fact
        # the assertion immediately above already states relationally —
        # `testEntryCount == declared_nim_count + declared_python_count` —
        # and the only thing it added was a second place to go stale. It had
        # gone stale: the tree's entry count is 1404.
        #
        # The three lines that remain are the ones that carry content. The
        # inventory must have exactly one entry per declared source (not one
        # per BUILT source — that distinction is the whole `missing-binary`
        # bucket), the entry list must be that long, and every entry must be
        # classified exactly once.
        self.assertEqual(len(data["tests"]), data["static"]["testEntryCount"])
        self.assertEqual(
            sum(data["static"]["classificationCounts"].values()),
            data["static"]["testEntryCount"],
        )
        self.assertTrue(data["staticallyDetectedRuntimeCompilerFlows"])
        self.assertTrue(data["pureUnitConsolidationCandidates"])
        self.assertTrue(data["static"]["graphOwnedTestArtifacts"])
        self.assertFalse(data["timing"]["complete"])
        self.assertFalse(data["slowTestReview"]["complete"])
        self.assertEqual(data["slowTestReview"]["candidateCount"], 0)
        self.assertGreater(
            data["slowTestReview"]["retainedDiagnosticReviewCount"], 0
        )
        self.assertEqual(
            data["performanceAssessment"]["status"],
            "structural-inference-only",
        )
        self.assertIsNone(
            data["performanceAssessment"]["measured"]["coldRunMs"]
        )
        self.assertEqual(
            data["performanceAssessment"]["measured"]["warmRunMs"], []
        )
        self.assertIsNone(
            data["performanceAssessment"]["measured"]["speedupFactor"]
        )
        report = inventory.render_report(data, inventory.DEFAULT_JSON.as_posix())
        self.assertIn("structural inventory and correctness facts only", report)
        self.assertIn("No numeric speedup is claimed", report)
        self.assertIn("Deferred empirical command", report)
        tests_by_source = {item["source"]: item for item in data["tests"]}
        for group in data["pureUnitConsolidationCandidates"]:
            self.assertTrue(
                all(tests_by_source[source]["language"] == "nim" for source in group["sources"])
            )
            self.assertTrue(
                all(
                    tests_by_source[source]["localDependencyShape"]
                    == group["dependencyShape"]
                    for source in group["sources"]
                )
            )
            if group["owner"] == "tests/unit":
                self.assertTrue(group["dependencyShape"])
        helper_sources = {
            item["source"] for item in data["staticallyDetectedRuntimeCompilerFlows"]
        }
        self.assertIn(
            "tests/integration/t_stackable_hooks_extracted_process_tree.nim",
            helper_sources,
        )
        self.assertIn(
            "tests/e2e/io-monitor/t_debug_io_monitor_reads_monitor_depfile.nim",
            helper_sources,
        )
        self.assertIn(
            "tests/unit/t_m9r13a_provider_compile_sharing.nim", helper_sources
        )
        self.assertIn(
            "tests/unit/t_m9r14f_2_rpath_patching.nim", helper_sources
        )
        self.assertIn(
            "tests/integration/t_e2e_cross_compilation_aarch64.nim",
            helper_sources,
        )
        self.assertIn(
            "libs/repro_home_apply/tests/t_builtin_adapter_installer.nim",
            helper_sources,
        )
        self.assertIn(
            "tests/integration/t_ti2_separate_module_producer.nim",
            helper_sources,
        )
        self.assertIn(
            "tests/integration/t_ti2_thin_interface_consumer_reads_cached_artifact.nim",
            helper_sources,
        )

    def test_compiler_detection_tracks_transitive_command_composition(self):
        compile_fragment = "c " + "--compileOnly --hints:off"
        executor = "execCmd" + "Ex"
        source = f"""
proc compileFixture() =
  let nimExe = findExe("nim")
  let compileVerb =
    if false:
      "check --hints:off"
    else:
      "{compile_fragment}"
  let cmd = nimExe & " " & compileVerb & " fixture.nim"
  discard {executor}("cd /tmp && " & cmd)
"""
        matches = inventory.compiler_invocations("tests/integration/example.nim", source)
        # BOTH arms of the branch are compile-verb fragments, and both are
        # expected. This assertion used to read `len(matches) == 1`, from a
        # time when `check` was not a nim compile verb and the `if false:` arm
        # was inert filler. It is a verb now, by an accepted spec clause:
        # CodeTracer-Test-Runner-And-Reprobuild-Suite-Modernization.milestones.org,
        # M3 / "The detector's blind spots as they now stand" —
        #
        #   "Closed — and the reason to expect more rather than fewer: three
        #    spellings that were never declared at all. `nim check` matched no
        #    pattern; ... Ten declared test sources spawned a real compiler
        #    through those three and appeared in neither the detected set nor
        #    the baseline."
        #
        # `nim check` runs the whole front end, so a body that shells out to it
        # pays the undeclared-input and uncached-rebuild costs this ratchet
        # exists to refuse. The detector is a STATIC scan and does not evaluate
        # `if false:`; pruning an unreachable arm is not in its remit, and the
        # arm here carries `--hints`, which is in nim's own switch vocabulary
        # rather than the product's (`repro check --mode=...` still must not
        # match — that arm is pinned in TheRatchetHasNoWalkableBypass).
        #
        # The contract this case is NAMED for is the dataflow one, and it is
        # asserted below for BOTH fragments rather than only the first: each is
        # attributed to the `compileVerb` binding, and that binding is tracked
        # through `cmd` into the executor.
        self.assertEqual(len(matches), 2)
        self.assertEqual(
            [match["snippet"] for match in matches],
            ['"check --hints:off"', f'"{compile_fragment}"'],
        )
        for match in matches:
            with self.subTest(snippet=match["snippet"]):
                self.assertEqual(match["patterns"], ["nim-compile-verb"])
                self.assertEqual(match["assignedCommandVariable"], "compileVerb")
                self.assertTrue(match["commandVariableExecuted"])
                self.assertEqual(match["executedVariables"], ["cmd"])
        self.assert_runtime_compiler_api_detection_resolves_imports_and_wrappers()
        self.assert_runtime_compiler_api_detection_rejects_non_runtime_text()

    def assert_runtime_compiler_api_detection_resolves_imports_and_wrappers(self):
        source = r'''
import std/unittest
import repro_interface_artifacts as artifacts
from repro_profile_compile import compileProfileBinary

proc providerLeaf() =
  artifacts.compileProviderBinary()

proc providerMiddle() =
  providerLeaf()

suite "runtime compiler API detector":
  test "follows module aliases, selective imports, and local call closure":
    providerMiddle()
    compileProfileBinary()
'''
        compiled = self.run_nim_fixture(
            source,
            run=True,
            companions={
                "repro_interface_artifacts.nim": r'''
proc compileProviderBinary*() =
  discard
''',
                "repro_profile_compile.nim": r'''
proc compileProfileBinary*() =
  discard
''',
            },
        )
        self.assertEqual(compiled.returncode, 0, compiled.stdout)
        self.assertEqual(compiled.stdout.count("[OK]"), 1, compiled.stdout)
        matches = inventory.nim_runtime_compiler_api_invocations(
            "tests/integration/example.nim", source
        )
        self.assertEqual(
            [item["runtimeCompilerApi"] for item in matches],
            ["compileProviderBinary", "compileProfileBinary"],
        )
        self.assertEqual(matches[0]["enclosingCallable"], "providerLeaf")
        self.assertTrue(matches[0]["callableReachable"])
        self.assertEqual(matches[1]["enclosingCallable"], "")

    def assert_runtime_compiler_api_detection_rejects_non_runtime_text(self):
        source = r'''
import std/unittest
import repro_interface_artifacts as artifacts

const generatedFixture = """
import repro_interface_artifacts
discard compileProviderBinary()
"""

# artifacts.extractInterfaceFromModule()
proc unusedWrapper() =
  artifacts.extractInterfaceFromModule()

static:
  artifacts.compileProviderBinary()

when false:
  artifacts.liftInterfaceArtifact()

suite "runtime compiler API detector negatives":
  test "fixture text and unreachable declarations are not runtime flows":
    check generatedFixture.len > 0
'''
        compiled = self.run_nim_fixture(
            source,
            run=True,
            companions={
                "repro_interface_artifacts.nim": r'''
proc compileProviderBinary*() =
  discard
proc extractInterfaceFromModule*() =
  discard
proc liftInterfaceArtifact*() =
  discard
''',
            },
        )
        self.assertEqual(compiled.returncode, 0, compiled.stdout)
        self.assertEqual(compiled.stdout.count("[OK]"), 1, compiled.stdout)
        self.assertEqual(
            inventory.nim_runtime_compiler_api_invocations(
                "tests/integration/example.nim", source
            ),
            [],
        )

        unrelated = r'''
import unrelated_compiler
proc wrapper() =
  compileProviderBinary()
wrapper()
'''
        unrelated_checked = self.run_nim_fixture(
            unrelated,
            command="check",
            companions={
                "unrelated_compiler.nim": r'''
proc compileProviderBinary*() =
  discard
''',
            },
        )
        self.assertEqual(
            unrelated_checked.returncode, 0, unrelated_checked.stdout
        )
        self.assertEqual(
            inventory.nim_runtime_compiler_api_invocations(
                "tests/integration/unrelated.nim", unrelated
            ),
            [],
        )

        shadowed = r'''
import repro_profile_compile
proc compileProfileBinary() =
  discard
compileProfileBinary()
'''
        self.assertEqual(
            inventory.nim_runtime_compiler_api_invocations(
                "tests/integration/shadowed.nim", shadowed
            ),
            [],
        )

    def assert_nde0a_catalog_preserves_real_cross_platform_and_linux_coverage(
        self, data
    ):
        """NDE0-A enumerates real host coverage instead of a zero-case stub.

        The Debian archive/layout cases are intentionally Linux-only.  The
        recipe registry assertions are pure DSL behavior and must remain real
        cases on every supported host.  Pin both sets by exact catalog name:
        on Darwin this proves the binary did not merely gain a protocol
        sentinel, while Linux CI proves all archive cases still build and
        enumerate rather than being traded away to repair the Darwin count.
        """
        source = "libs/repro_dsl_stdlib/tests/t_nde0a_apt_jammy.nim"
        entry = next(item for item in data["tests"] if item["source"] == source)

        dsl_names = {
            "NDE0-A apt-jammy DSL surface::"
            "recipe registers exactly one version via the DSL versions: block",
            "NDE0-A apt-jammy DSL surface::"
            "recorded version string matches AptJammyAdapterVersion constant",
            "NDE0-A apt-jammy DSL surface::"
            "recorded version carries the snapshot pin as sourceRevision",
        }
        linux_names = {
            "NDE0-A apt-jammy adapter::"
            "sha256 verification: matching sha succeeds",
            "NDE0-A apt-jammy adapter::"
            "sha256 verification: wrong sha raises AptVerifyError",
            "NDE0-A apt-jammy adapter::"
            "content-addressed store path: different debs → different paths",
            "NDE0-A apt-jammy adapter::"
            "content-addressed store path: same deb twice → same path",
            "NDE0-A apt-jammy adapter::"
            "expectedFiles failure: missing entry raises AptExpectedFileMissing",
            "NDE0-A apt-jammy adapter::"
            "expectedFiles success: present entry produces output",
            "NDE0-A apt-jammy adapter::"
            "installSystemdUnit: normalises lib/systemd/system/ -> "
            "usr/lib/systemd/system/",
            "NDE0-A apt-jammy adapter::"
            "determinism: extract same deb twice into separate roots → "
            "byte-identical trees",
            "NDE0-A apt-jammy adapter::"
            "fingerprint composition: install hash is order-independent",
            "NDE0-A apt-jammy adapter::"
            "fingerprint composition: install hash changes when a .deb's "
            "sha256 changes",
            "NDE0-A apt-jammy adapter::"
            "extractFingerprint: changes with sha256, stable with same sha256",
            "NDE0-A apt-jammy adapter::"
            "malformed input is refused before any store path is named",
        }
        expected_names = dsl_names | linux_names if sys.platform.startswith(
            "linux"
        ) else dsl_names

        self.assertEqual(entry["countSource"], "catalog")
        self.assertEqual(entry["sourceSuiteCount"], 2)
        self.assertEqual(entry["staticCaseCount"], 15)
        self.assertEqual(entry["sourceCaseCount"], len(expected_names))
        self.assertEqual(
            {case["name"] for case in entry["catalogCases"]}, expected_names
        )
        self.assertNotIn(
            source,
            {item["source"] for item in data["catalogEnumeration"]["quarantine"]},
        )

    def platform_gated_test_sources(self, data):
        """Find enrolled sources whose platform gate owns a real test.

        This uses the inventory's Nim lexer and declaration resolver, so
        comments, fixture strings, and unrelated platform-specific helpers do
        not turn into census entries.  A complete ``when``/``elif``/``else``
        chain is considered because a platform condition can select a test in
        its fallback branch.
        """

        def next_non_newline(tokens, position):
            position += 1
            while position < len(tokens) and tokens[position].kind == "newline":
                position += 1
            return position

        def mentions_linux_or_macos(tokens):
            for position, token in enumerate(tokens):
                if not inventory.nim_identifier_matches(token, "defined"):
                    continue
                value = next_non_newline(tokens, position)
                if value < len(tokens) and tokens[value].value == "(":
                    value = next_non_newline(tokens, value)
                if value < len(tokens) and (
                    inventory.nim_identifier_matches(tokens[value], "linux")
                    or inventory.nim_identifier_matches(tokens[value], "macosx")
                ):
                    return True
            return False

        def branch(tokens, depths, header):
            base_depth = depths[header]
            colon = header + 1
            while colon < len(tokens):
                if tokens[colon].value == ":" and depths[colon] == base_depth:
                    break
                colon += 1
            if colon == len(tokens):
                return None
            body = inventory.nim_next_token(tokens, colon)
            if body is None:
                return None
            end = len(tokens)
            for position in range(body + 1, len(tokens)):
                token = tokens[position]
                # A ``when`` inside brackets is an expression; its branch
                # ends where the enclosing bracket closes, even when the
                # expression wraps onto further lines.
                if 0 <= depths[position] < base_depth:
                    end = position
                    break
                if (
                    token.kind != "newline"
                    and token.line > tokens[body].line
                    and token.column <= tokens[header].column
                    and depths[position] == base_depth
                ):
                    end = position
                    break
            return colon, body, end

        result = set()
        for item in data["tests"]:
            if item["language"] != "nim":
                continue
            source = item["source"]
            tokens = inventory.nim_tokens(
                (REPO_ROOT / source).read_text(encoding="utf-8", errors="replace")
            )
            depths = inventory.nim_outer_depths(tokens)
            test_tokens = {
                (declaration.token.line, declaration.token.column)
                for declaration in inventory.nim_declarations(tokens)
                if declaration.kind == "test"
            }
            for header, token in enumerate(tokens):
                if not (
                    inventory.nim_identifier_matches(token, "when")
                    or inventory.nim_identifier_matches(token, "elif")
                ):
                    continue
                current = branch(tokens, depths, header)
                if current is None or not mentions_linux_or_macos(
                    tokens[header + 1 : current[0]]
                ):
                    continue
                chain_has_test = False
                while current is not None:
                    _, body, end = current
                    chain_has_test = chain_has_test or any(
                        (tokens[position].line, tokens[position].column)
                        in test_tokens
                        for position in range(body, end)
                    )
                    if end == len(tokens) or not (
                        inventory.nim_identifier_matches(tokens[end], "elif")
                        or inventory.nim_identifier_matches(tokens[end], "else")
                    ):
                        break
                    current = branch(tokens, depths, end)
                if chain_has_test:
                    result.add(source)
                    break
        return result

    @staticmethod
    def linux_darwin_catalog_ledger():
        """Exact source-scoped platform cases; Linux expectations are source-derived.

        Darwin additions are measured through real --list-json binaries at
        4f7d8624d7; their Linux exclusions are read from explicit when branches.
        The census and live-name gate below validate both sides on their host.
        """
        exclusive = {
            # The system-file driver runs as root over a throwaway /etc built
            # with Linux user and mount namespaces; every other host registers
            # the one skipping placeholder that names why. ADDED with the
            # source: one more source, eight Linux-only and one darwin-only
            # name.
            "libs/repro_elevation/tests/"
            "t_fs_system_file_writes_never_follow_links.nim": {
                "linux": {
                    "fs.systemFile as root over a real /etc::a plain write lands, with its directories, mode 0644, atomically",
                    "fs.systemFile as root over a real /etc::a link as the file is refused and its target is untouched",
                    "fs.systemFile as root over a real /etc::a link as a directory on the path is refused, naming it",
                    "fs.systemFile as root over a real /etc::a world-writable directory under /etc is refused, naming it",
                    "fs.systemFile as root over a real /etc::a world-writable ancestor of an allowlisted root is refused",
                    "fs.systemFile as root over a real /etc::an allowlisted root an ordinary user can write is refused",
                    "fs.systemFile as root over a real /etc::a directory writable by root's group is trusted",
                    "fs.systemFile as root over a real /etc::destroy removes the file, and never through a link",
                },
                "darwin": {
                    "fs.systemFile as root over a real /etc::the driver cases need Linux namespaces",
                },
            },
            # The shared-root flock observation is declared only on Linux;
            # the remaining retention cases are common to both hosts.
            "tests/integration/t_local_store_prune_keeps_newest_and_head_tree.nim": {
                "linux": {
                    "TC-8c — local store retention::a native publish holds the shared root lock through rename",
                },
                "darwin": set(),
            },
            # Linux runs the four link cases; every other host registers the
            # one skipping placeholder that names why. ADDED when the source
            # was enrolled (66e10bc1a) without a ledger row: it moves the
            # census from 74 to 75 sources and the totals from (128, 150) to
            # (132, 151), a net -22 -> -19.
            "libs/repro_profile_compile/tests/"
            "t_profile_compile_links_in_its_own_directory.nim": {
                "linux": {
                    "the profile compile links in its own directory::an "
                    "occupied response-file path in the source root does not "
                    "stop the link",
                    "the profile compile links in its own directory::the "
                    "response file is written in the compile's own nimcache",
                    "the profile compile links in its own directory::"
                    "workspace siblings beside the source root do not break "
                    "the compile",
                    "the profile compile links in its own directory::a nim "
                    "found through a relative PATH entry is named absolutely",
                },
                "darwin": {
                    "the profile compile links in its own directory::Linux "
                    "only",
                },
            },
            # ADDED for run 52's census: three enrolled sources whose platform
            # gate owns real test declarations and had no row. They move the
            # census from 75 to 78 sources and, with the three Linux names run
            # 52 also found missing from existing rows (t_source_hash_runtime_
            # paths, t_m9r30_transitive_rpath_propagation), the totals from
            # (132, 151) to (146, 152), a net -19 -> -6. The names are what
            # `source_platform_case_names` derives from each gate.
            #
            # Same shape as the link test above: Linux runs the four lock
            # cases, every other host registers one placeholder.
            "tests/e2e/m83/"
            "t_e2e_profile_compiles_of_one_profile_are_serialised.nim": {
                "linux": {
                    "profile compiles of one profile in one state directory::"
                    "a second `repro home plan` waits for the compile in "
                    "flight",
                    "profile compiles of one profile in one state directory::"
                    "a second `repro home export` waits for the platform "
                    "probe in flight",
                    "profile compiles of one profile in one state directory::"
                    "a `repro home plan` in another state directory waits for "
                    "the compile in flight over the same profile directory",
                    "profile compiles of one profile in one state directory::"
                    "a `repro home export` in another state directory waits "
                    "for the platform probe in flight over the same profile "
                    "directory",
                },
                "darwin": {
                    "profile compiles of one profile in one state directory::"
                    "Linux only",
                },
            },
            # One case nested `when defined(linux):` inside the file's
            # `when isIoMonitorSupported:` block (true on both hosts).
            "tests/e2e/dev-env/t_e2e_repro_dev_sessions.nim": {
                "linux": {
                    "e2e_repro_dev_sessions::"
                    "e2e_repro_up_reports_a_supervisor_that_died_after_its_"
                    "control_api",
                },
                "darwin": set(),
            },
            # Linux registers eight cases; every other host registers only the
            # first of them, under the same name, as a skip.
            "tests/integration/t_auto_runquota_shared_per_user_daemon.nim": {
                "linux": {
                    "the shared per-user runquotad::two concurrent "
                    "invocations start one daemon",
                    "the shared per-user runquotad::the daemon exits by itself "
                    "after the idle period",
                    "the shared per-user runquotad::a stale socket left by a "
                    "killed daemon is replaced",
                    "the shared per-user runquotad::a directory owned by "
                    "another uid is refused",
                    "the shared per-user runquotad::a directory with a wrong "
                    "mode the user cannot fix is refused",
                    "the shared per-user runquotad::the error of a daemon that "
                    "exits before listening carries its log",
                    "the shared per-user runquotad::a daemon that refuses this "
                    "client fails at once, quoting the refusal",
                },
                "darwin": set(),
            },
            "libs/repro_build_engine/tests/"
            "t_engine_macos_sip_safe_launch.nim": {
                "linux": set(),
                "darwin": {
                    "Portable-Macos-Sandbox-Tools B1: macOS SIP-safe "
                    "monitored launch::fail-safe: monitored action fails when "
                    "no non-SIP shell is resolvable",
                    "Portable-Macos-Sandbox-Tools B1: macOS SIP-safe "
                    "monitored launch::positive: monitored action launches "
                    "via a non-SIP wrapper shell",
                    "Portable-Macos-Sandbox-Tools B1: macOS SIP-safe "
                    "monitored launch::resolveNonSipShell never returns a "
                    "SIP-protected shell",
                    "Portable-Macos-Sandbox-Tools B1: macOS SIP-safe "
                    "monitored launch::resolveNonSipShell prefers the "
                    "CT_SANDBOX_TOOLS_DIR drop-in",
                    "Portable-Macos-Sandbox-Tools B1: macOS SIP-safe "
                    "monitored launch::resolveNonSipShell accepts a non-SIP "
                    "bash when PATH has no `sh`",
                    "Portable-Macos-Sandbox-Tools B1: macOS SIP-safe "
                    "monitored launch::nonSipShellSearchReport explains an "
                    "unresolvable PATH",
                },
            },
            "libs/repro_dsl_stdlib/tests/t_nde0a_apt_jammy.nim": {
                "linux": {
                    "NDE0-A apt-jammy adapter::content-addressed store path: "
                    "different debs → different paths",
                    "NDE0-A apt-jammy adapter::content-addressed store path: "
                    "same deb twice → same path",
                    "NDE0-A apt-jammy adapter::determinism: extract same deb "
                    "twice into separate roots → byte-identical trees",
                    "NDE0-A apt-jammy adapter::expectedFiles failure: missing "
                    "entry raises AptExpectedFileMissing",
                    "NDE0-A apt-jammy adapter::expectedFiles success: present "
                    "entry produces output",
                    "NDE0-A apt-jammy adapter::extractFingerprint: changes "
                    "with sha256, stable with same sha256",
                    "NDE0-A apt-jammy adapter::fingerprint composition: "
                    "install hash changes when a .deb's sha256 changes",
                    "NDE0-A apt-jammy adapter::fingerprint composition: "
                    "install hash is order-independent",
                    "NDE0-A apt-jammy adapter::installSystemdUnit: normalises "
                    "lib/systemd/system/ -> usr/lib/systemd/system/",
                    "NDE0-A apt-jammy adapter::malformed input is refused "
                    "before any store path is named",
                    "NDE0-A apt-jammy adapter::sha256 verification: matching "
                    "sha succeeds",
                    "NDE0-A apt-jammy adapter::sha256 verification: wrong sha "
                    "raises AptVerifyError",
                },
                "darwin": set(),
            },
            "libs/repro_elevation/tests/t_m2_nixos_darwin_modules.nim": {
                "linux": {
                    "Dotfiles-Migration-Completion M2 — "
                    "macos.darwinSystemModule::observe + apply raise "
                    "ENotImplementedPlatform off-macOS"
                },
                "darwin": {
                    "Dotfiles-Migration-Completion M2 — "
                    "linux.nixosSystemModule::observe + apply raise "
                    "ENotImplementedPlatform off-Linux"
                },
            },
            "libs/repro_elevation/tests/"
            "t_sandbox_m1_fhssandbox_driver.nim": {
                "linux": set(),
                "darwin": {
                    "Linux-Third-Party-Sandbox-MVP M1 — off-platform "
                    "stubs::destroy raises ENotImplementedPlatform off-Linux",
                    "Linux-Third-Party-Sandbox-MVP M1 — off-platform "
                    "stubs::observe + apply raise ENotImplementedPlatform "
                    "off-Linux",
                },
            },
            "tests/e2e/hcr-debug-unwind/"
            "t_e2e_hcr_direct_patch_debug_unwind_replay.nim": {
                "linux": {
                    "e2e_hcr_direct_patch_debug_unwind_replay::M28 "
                    "debug/unwind/replay gate is macOS arm64-only"
                },
                "darwin": {
                    "e2e_hcr_direct_patch_debug_unwind_replay::direct patch "
                    "registers debugger and unwind metadata and replays IPC "
                    "bytes"
                },
            },
            "tests/e2e/hcr-direct-linker/"
            "t_e2e_hcr_in_target_link_and_trampoline.nim": {
                "linux": {
                    "e2e_hcr_in_target_link_and_trampoline::M27 real direct "
                    "trampoline gate is macOS arm64-only"
                },
                "darwin": {
                    "e2e_hcr_in_target_link_and_trampoline::shared direct-HCR "
                    "transaction applies to fake and real target process"
                },
            },
            "tests/e2e/macos-monitor/"
            "t_macos_monitor_shim_event_taxonomy.nim": {
                "linux": {
                    "e2e_macos_monitor_shim_event_taxonomy::macOS monitor shim "
                    "event taxonomy is unsupported on non-macOS"
                },
                "darwin": {
                    "e2e_macos_monitor_shim_event_taxonomy::real macOS shim "
                    "records supported taxonomy and structured gaps"
                },
            },
            "tests/e2e/watch/t_e2e_repro_watch.nim": {
                "linux": {
                    "e2e_repro_watch::event-driven watch E2E is macOS "
                    "kqueue-only in M31"
                },
                "darwin": {
                    "e2e_repro_watch::local project no-target watch uses "
                    "current project default action",
                    "e2e_repro_watch::local project watch rebuilds selected "
                    "target from depfile event",
                    "e2e_repro_watch::local project watch reruns provider root "
                    "after enumerated directory add",
                },
            },
            "tests/integration/"
            "t_integration_hcr_linkgraph_relocation_classification.nim": {
                "linux": {
                    "integration_hcr_linkgraph_relocation_classification::M26 "
                    "Mach-O arm64 gate is macOS-only"
                },
                "darwin": {
                    "integration_hcr_linkgraph_relocation_classification::"
                    "Mach-O arm64 objects produce LinkGraph facts, diffs, "
                    "relocation classes, and pure plans"
                },
            },
            "tests/integration/t_m9r22b_2_apply_loopback.nim": {
                "linux": {
                    "M9.R.22b.2: loopback end-to-end (Linux, --loopback "
                    "gated)::Test#5 (loopback): simple-ext4 against a 1G image"
                },
                "darwin": set(),
            },
            "tests/integration/"
            "t_stackable_hooks_extracted_process_tree.nim": {
                "linux": {
                    "integration_stackable_hooks_extracted_process_tree::"
                    "linux preload runtime dispatches registered hooks in "
                    "priority order"
                },
                "darwin": set(),
            },
            # REMOVED by the 2026-10-14 reconciliation:
            # `tests/integration/t_cache_daemon_drains_dedups_persists_and_`
            # `warms_from_disk.nim` was deleted (e42ef05b2) together with its
            # one-for-one Linux/Darwin swap, so it is cardinality-neutral to
            # drop and it can no longer be in the census.
            "tests/unit/t_hcr_agent_process_target.nim": {
                "linux": {
                    # Renamed by 23685c648 (the skip now names the lane that
                    # covers it); still the one Linux sentinel.
                    "HCR process target runtime::process target runtime is "
                    "covered by the macOS arm64 lane, not this host"
                },
                "darwin": {
                    "HCR process target runtime::agent runtime patches "
                    "executable memory in the current process"
                },
            },
            "tests/unit/t_m9r14f_2_rpath_patching.nim": {
                "linux": {
                    "DSL-port M9.R.14f.2 — install-mirror RPATH patching::"
                    "linux_end_to_end_patchelf_against_synthetic_elf",
                    "DSL-port M9.R.14f.2 — install-mirror RPATH patching::"
                    "linux_preserves_prelinked_libc_from_matching_link_directory",
                },
                "darwin": {
                    "DSL-port M9.R.14f.2 — install-mirror RPATH patching::"
                    "non_linux_host_documents_runtime_skip"
                },
            },
            "tests/unit/t_m9r15q_5_rpath_nix_stub_deps.nim": {
                "linux": {
                    "DSL-port M9.R.15q.5.1 — RPATH resolution for nix-stub "
                    "deps::linux_end_to_end_rpath_excludes_dangling_includes_real"
                },
                "darwin": {
                    "DSL-port M9.R.15q.5.1 — RPATH resolution for nix-stub "
                    "deps::non_linux_host_documents_runtime_skip_q5"
                },
            },
            # ADDED by this reconciliation. The census below found it and the
            # table did not have it, which is the census doing its job: this
            # source grew a `when defined(linux):` branch with NO `else`, so
            # unlike every cardinality-neutral swap above it is a genuine
            # asymmetry — one extra Linux case and nothing on the Darwin side.
            # It is therefore the reason `linux_only - darwin_only` moves from
            # 1 to 2 below.
            "tests/unit/t_m9r30_transitive_rpath_propagation.nim": {
                "linux": {
                    "DSL-port M9.R.30.2 — transitive RPATH propagation::"
                    "stale propagated path is rewritten before its existence "
                    "check",
                    # ADDED for run 52: 2cbdf923b2a added these two, one per
                    # root name of the loop that declares them.
                    "RPATH patch script size does not scale with the checkout "
                    "path::sibling lib dirs are folded into the RPATH only when "
                    "they exist, in order, under a root named active",
                    "RPATH patch script size does not scale with the checkout "
                    "path::sibling lib dirs are folded into the RPATH only when "
                    "they exist, in order, under a root named ac tive's root",
                },
                "darwin": set(),
            },
            # ADDED by the 2026-10-14 reconciliation: forty-one sources the
            # census found and this table did not have. The table had not
            # been reconciled since the built-tree guard last let this method
            # run -- the full runs in between had a failed `.#test-builds`,
            # so the guard skipped it -- and in that time the whole HLX
            # (Linux x86_64 HCR) series landed. Two shapes, both genuine
            # asymmetries:
            #
            # * thirty-four `when defined(linux) and defined(amd64):` gates
            #   with a one-case `else:` sentinel. The published Darwin host
            #   is arm64, so it registers the sentinel and Linux registers
            #   the real cases;
            # * seven `when defined(linux):` gates with no `else:` at the
            #   gate's indentation (daemon transient unit, nix-daemon helper
            #   sockets, install-mirror ELF patching and action shapes,
            #   bootstrap hash-library runtime paths, tarball PT_INTERP
            #   refusal). Darwin registers nothing in their place.
            #
            # The Linux names are the ones the Linux catalog registers; the
            # Darwin names are read off each `else:` branch's literal suite
            # and test.
            "libs/repro_daemon_core/tests/t_daemon_transient_unit_name.nim": {
                "linux": {
                    "a transient unit name identifies the endpoint, not its "
                    "basename::systemd itself starts both units for two "
                    "same-basename endpoints",
                },
                "darwin": set(),
            },
            "tests/e2e/hcr-linux-direct/"
            "t_e2e_hcr_linux_repatch_code_patch_event_reports_the_replaced_word.nim": {
                "linux": {
                    "e2e_hcr_linux_repatch_code_patch_event_reports_the_replaced_word::a "
                    "re-patch's codeWordBefore and codeHashBefore are the previous "
                    "generation's after-word and after-hash",
                },
                "darwin": {
                    "e2e_hcr_linux_repatch_code_patch_event_reports_the_replaced_word::linux/amd64 "
                    "only",
                },
            },
            "tests/e2e/hcr-linux-direct/"
            "t_e2e_hcr_linux_x86_64_single_threaded_direct_patch.nim": {
                "linux": {
                    "e2e_hcr_linux_x86_64_single_threaded_direct_patch::linux "
                    "x86_64 target returns 11, is patched over the wire, "
                    "returns 77",
                },
                "darwin": {
                    "e2e_hcr_linux_x86_64_single_threaded_direct_patch::HLX-M0 "
                    "direct patch gate is linux-x86_64-only",
                },
            },
            "tests/e2e/hcr-linux-far/"
            "t_e2e_hcr_linux_far_target_island_patch.nim": {
                "linux": {
                    "e2e_hcr_linux_far_target_island_patch::a body beyond 2 "
                    "GiB is reached through an island, store still 5 bytes",
                },
                "darwin": {
                    "e2e_hcr_linux_far_target_island_patch::HLX-M2 island gate "
                    "is linux-x86_64-only",
                },
            },
            "tests/e2e/hcr-linux-far/"
            "t_integration_hcr_linux_island_exhaustion_refuses.nim": {
                "linux": {
                    "integration_hcr_linux_island_exhaustion_refuses::an "
                    "exhausted +/-2 GiB region refuses by name and writes "
                    "nothing",
                },
                "darwin": {
                    "integration_hcr_linux_island_exhaustion_refuses::HLX-M2 "
                    "island exhaustion gate is linux-x86_64-only",
                },
            },
            "tests/e2e/hcr-linux-hardening/"
            "t_e2e_hcr_linux_text_left_writable_reaches_the_wire.nim": {
                "linux": {
                    "e2e_hcr_linux_text_left_writable_reaches_the_wire::target "
                    "text is never left writable, and a failed protection step "
                    "is a clean refusal",
                },
                "darwin": {
                    "e2e_hcr_linux_text_left_writable_reaches_the_wire::requires "
                    "linux x86_64",
                },
            },
            "tests/e2e/hcr-linux-hardening/"
            "t_integration_hcr_linux_hardened_host_refuses_at_negotiation.nim": {
                "linux": {
                    "integration_hcr_linux_hardened_host_refuses_at_negotiation::a "
                    "host that cannot regain PROT_EXEC is refused during "
                    "negotiation",
                },
                "darwin": {
                    "integration_hcr_linux_hardened_host_refuses_at_negotiation::the "
                    "hardened-host negotiation gate is linux-x86_64-only",
                },
            },
            "tests/e2e/hcr-linux-hardening/"
            "t_integration_hcr_linux_provider_code_pages_are_sealed_dual_mappings.nim": {
                "linux": {
                    "integration_hcr_linux_provider_code_pages_are_sealed_dual_mappings::a "
                    "real patch body executes from a sealed memfd with no "
                    "writable alias",
                    "integration_hcr_linux_provider_code_pages_are_sealed_dual_mappings::the "
                    "dual mapping allocates executable pages where the "
                    "anonymous path cannot",
                },
                "darwin": {
                    "integration_hcr_linux_provider_code_pages_are_sealed_dual_mappings::the "
                    "provider code-page gate is linux-x86_64-only",
                },
            },
            "tests/e2e/hcr-linux-prepare/"
            "t_e2e_hcr_linux_prepare_object_expands_compressed_debug_sections.nim": {
                "linux": {
                    "e2e_hcr_linux_prepare_object_expands_compressed_debug_sections::prepare-object "
                    "expands SHF_COMPRESSED debug sections and agrees with "
                    "objcopy",
                    "e2e_hcr_linux_prepare_object_expands_compressed_debug_sections::the "
                    "prepared object registers where the compiler's own output "
                    "cannot",
                },
                "darwin": {
                    "e2e_hcr_linux_prepare_object_expands_compressed_debug_sections::the "
                    "ELF prepare-object expansion gate is linux-x86_64-only",
                },
            },
            "tests/e2e/hcr-linux-prepare/"
            "t_integration_hcr_linux_phase_i_refusal_reports_an_applied_patch.nim": {
                "linux": {
                    "integration_hcr_linux_phase_i_refusal_reports_an_applied_patch::a "
                    "Phase I registration refusal reports an applied patch, "
                    "not a failed one",
                },
                "darwin": {
                    "integration_hcr_linux_phase_i_refusal_reports_an_applied_patch::the "
                    "Phase I degraded-publication gate is linux-x86_64-only",
                },
            },
            "tests/e2e/hcr-linux-rbhcr/"
            "t_e2e_hcr_linux_isonim_shim_against_real_agent.nim": {
                "linux": {
                    "e2e_hcr_linux_isonim_shim_against_real_agent::IsoNim's "
                    "shim links the real agent and a real patch reaches it",
                },
                "darwin": {
                    "e2e_hcr_linux_isonim_shim_against_real_agent::HLX-M8 "
                    "IsoNim shim gate is linux-x86_64-only",
                },
            },
            "tests/e2e/hcr-linux-rbhcr/"
            "t_integration_hcr_linux_late_load_failure_still_reaches_after_reload.nim": {
                "linux": {
                    "integration_hcr_linux_late_load_failure_still_reaches_after_reload::a "
                    "Phase F failure after before-reload still reaches "
                    "after-reload",
                },
                "darwin": {
                    "integration_hcr_linux_late_load_failure_still_reaches_after_reload::HLX-M8 "
                    "step-38 gate is linux-x86_64-only",
                },
            },
            "tests/e2e/hcr-linux-rbhcr/"
            "t_integration_hcr_linux_managed_type_layout_change_lifecycle.nim": {
                "linux": {
                    "integration_hcr_linux_managed_type_layout_change_lifecycle::a "
                    "managed layout change runs the lifecycle; an unmanaged "
                    "one is refused",
                },
                "darwin": {
                    "integration_hcr_linux_managed_type_layout_change_lifecycle::HLX-M8 "
                    "managed-type lifecycle gate is linux-x86_64-only",
                },
            },
            "tests/e2e/hcr-linux-rbhcr/"
            "t_integration_hcr_linux_rejected_patch_never_fires_before_reload.nim": {
                "linux": {
                    "integration_hcr_linux_rejected_patch_never_fires_before_reload::a "
                    "patch refused in prepare fires no callback and moves no "
                    "byte",
                },
                "darwin": {
                    "integration_hcr_linux_rejected_patch_never_fires_before_reload::HLX-M8 "
                    "rejected-patch gate is linux-x86_64-only",
                },
            },
            "tests/e2e/hcr-linux-rbhcr/"
            "t_integration_hcr_linux_threaded_synchronized_reload.nim": {
                "linux": {
                    "integration_hcr_linux_threaded_synchronized_reload::a "
                    "threaded agent parks the patch until the application "
                    "applies it",
                },
                "darwin": {
                    "integration_hcr_linux_threaded_synchronized_reload::HLX-M8 "
                    "threaded synchronized-mode gate is linux-x86_64-only",
                },
            },
            "tests/e2e/hcr-linux-shared/"
            "t_e2e_hcr_linux_shared_library_sled_patch.nim": {
                "linux": {
                    "e2e_hcr_linux_shared_library_sled_patch::a function "
                    "inside a dlopen'd .so is patched: 11 -> 77",
                },
                "darwin": {
                    "e2e_hcr_linux_shared_library_sled_patch::HLX-M2 "
                    "shared-library sled gate is linux-x86_64-only",
                },
            },
            "libs/repro_home_resources/tests/t_smoke_home_resources.nim": {
                "linux": {
                    "Test home fence: drivers refuse writes into a fenced "
                    "home::systemd user-unit apply and destroy refuse before "
                    "touching a fenced home",
                },
                "darwin": set(),
            },
            "tests/e2e/hcr-linux-threads/"
            "t_integration_hcr_linux_stack_mapping_changes_do_not_fault.nim": {
                "linux": {
                    "integration_hcr_linux_stack_mapping_changes_do_not_fault::"
                    "stale readable ranges never license a faulting stack load",
                },
                "darwin": set(),
            },
            "libs/repro_interface_artifacts/tests/"
            "t_sqlite_lib_dir_prefers_the_toolchain_sqlite.nim": {
                "linux": {
                    "sqlite lib dir prefers the toolchain's sqlite::built_prefix_wins_over_the_first_sorted_store_sqlite",
                    "sqlite lib dir prefers the toolchain's sqlite::nix_ldflags_wins_over_the_first_sorted_store_sqlite",
                    "sqlite lib dir prefers the toolchain's sqlite::missing_built_prefix_falls_through_to_nix_ldflags",
                    "sqlite lib dir prefers the toolchain's sqlite::explicit_libdir_and_prefix_win_over_everything",
                    "sqlite lib dir prefers the toolchain's sqlite::store_glob_remains_the_fallback",
                    "sqlite lib dir prefers the toolchain's sqlite::host_dirs_only_without_a_nix_store",
                    "sqlite lib dir prefers the toolchain's sqlite::real_provider_flags_link_the_build_shells_sqlite",
                },
                "darwin": {
                    "sqlite lib dir prefers the toolchain's sqlite::sqlite_resolution_is_linux_only",
                },
            },
            # Darwin side measured through the real --list-json at
            # 41fb62a125b: 35 cases, none of the four below.
            "libs/repro_profile_compile/tests/"
            "t_smoke_repro_profile_compile.nim": {
                "linux": {
                    "profile C compiler capability check "
                    "(requireProfileCCompiler)::a first gcc on PATH that "
                    "cannot compile <stddef.h> is refused by name",
                    "profile C compiler capability check "
                    "(requireProfileCCompiler)::a working gcc later on PATH "
                    "does not stand in for the refused one",
                    "profile C compiler capability check "
                    "(requireProfileCCompiler)::a configured compiler is "
                    "probed too, and named as configured",
                    "profile C compiler capability check "
                    "(requireProfileCCompiler)::a working gcc is accepted and "
                    "returned as an absolute image",
                },
                "darwin": set(),
            },
            "tests/e2e/hcr-linux-threads/"
            "t_e2e_hcr_linux_concurrent_patch_no_torn_instruction.nim": {
                "linux": {
                    "e2e_hcr_linux_concurrent_patch_no_torn_instruction::the "
                    "AGENT chooses tier 2 over the wire for a multithreaded "
                    "target",
                    "e2e_hcr_linux_concurrent_patch_no_torn_instruction::tier-2 "
                    "publication survives concurrent execution; tier-1 does "
                    "not",
                },
                "darwin": {
                    "e2e_hcr_linux_concurrent_patch_no_torn_instruction::HLX-M4 "
                    "concurrency gate is linux-x86_64-only",
                },
            },
            "tests/e2e/hcr-linux-threads/"
            "t_e2e_hcr_linux_quiescence_handshake_and_release.nim": {
                "linux": {
                    "e2e_hcr_linux_quiescence_handshake_and_release::every "
                    "thread parks, publishes its PC, and is released",
                },
                "darwin": {
                    "e2e_hcr_linux_quiescence_handshake_and_release::HLX-M4 "
                    "quiescence gate is linux-x86_64-only",
                },
            },
            "tests/e2e/hcr-linux-threads/"
            "t_integration_hcr_linux_on_stack_function_reported_skipped.nim": {
                "linux": {
                    "integration_hcr_linux_on_stack_function_reported_skipped::a "
                    "frame inside the patched function is detected and "
                    "completes in the old body",
                },
                "darwin": {
                    "integration_hcr_linux_on_stack_function_reported_skipped::HLX-M4 "
                    "on-stack gate is linux-x86_64-only",
                },
            },
            "tests/e2e/hcr-linux-threads/"
            "t_integration_hcr_linux_quiescence_timeout_aborts_without_writing.nim": {
                "linux": {
                    "integration_hcr_linux_quiescence_timeout_aborts_without_writing::an "
                    "unresponsive thread aborts the patch and changes nothing",
                },
                "darwin": {
                    "integration_hcr_linux_quiescence_timeout_aborts_without_writing::HLX-M4 "
                    "quiescence timeout gate is linux-x86_64-only",
                },
            },
            "tests/e2e/hcr-linux-threads/"
            "t_integration_hcr_linux_signal_blocked_thread_refused_by_name.nim": {
                "linux": {
                    "integration_hcr_linux_signal_blocked_thread_refused_by_name::a late "
                    "handler's implicit signal mask is not permanent blocking",
                    "integration_hcr_linux_signal_blocked_thread_refused_by_name::a "
                    "thread that blocks the quiescence signal is refused by "
                    "NAME, not as a timeout",
                },
                "darwin": {
                    "integration_hcr_linux_signal_blocked_thread_refused_by_name::HLX-M4 "
                    "signal-blocked quiescence gate is linux-x86_64-only",
                },
            },
            "tests/e2e/hcr-linux-txn/"
            "t_integration_hcr_linux_commit_failure_after_repatch_keeps_previous_generation.nim": {
                "linux": {
                    "integration_hcr_linux_commit_failure_after_repatch_keeps_previous_generation::a "
                    "generation-2 re-patch of a committed three-function set commits",
                    "integration_hcr_linux_commit_failure_after_repatch_keeps_previous_generation::a "
                    "generation-2 commit failing after N of 3 leaves every function "
                    "on generation 1, for N = 0, 1 and 2",
                    "integration_hcr_linux_commit_failure_after_repatch_keeps_previous_generation::the "
                    "same arm goes RED against a provider whose rollback restores the "
                    "ORIGINAL word",
                },
                "darwin": {
                    "integration_hcr_linux_commit_failure_after_repatch_keeps_previous_generation::linux/amd64 "
                    "only",
                },
            },
            "tests/e2e/hcr-linux-txn/"
            "t_integration_hcr_linux_commit_failure_rolls_back_published_sites.nim": {
                "linux": {
                    "integration_hcr_linux_commit_failure_rolls_back_published_sites::a "
                    "commit failing after N of M restores all N, for N = 0, 1 "
                    "and 2",
                    "integration_hcr_linux_commit_failure_rolls_back_published_sites::a "
                    "three-function set commits, which is what makes a failure "
                    "mean something",
                    "integration_hcr_linux_commit_failure_rolls_back_published_sites::the "
                    "same arm goes RED against a provider with no undo path",
                },
                "darwin": {
                    "integration_hcr_linux_commit_failure_rolls_back_published_sites::linux/amd64 "
                    "only",
                },
            },
            "tests/e2e/hcr-linux-txn/"
            "t_integration_hcr_linux_prepare_failure_leaves_process_byte_identical.nim": {
                "linux": {
                    "integration_hcr_linux_prepare_failure_leaves_process_byte_identical::every "
                    "prepare-phase failure class leaves the text "
                    "byte-identical",
                    "integration_hcr_linux_prepare_failure_leaves_process_byte_identical::the "
                    "same arm goes RED against a provider without the unwind",
                },
                "darwin": {
                    "integration_hcr_linux_prepare_failure_leaves_process_byte_identical::linux/amd64 "
                    "only",
                },
            },
            "tests/e2e/hcr-linux-txn/"
            "t_integration_hcr_linux_repeated_patch_of_same_function.nim": {
                "linux": {
                    "integration_hcr_linux_repeated_patch_of_same_function::a "
                    "window modified behind the provider's back is REFUSED",
                    "integration_hcr_linux_repeated_patch_of_same_function::rollback "
                    "goes RED against a provider that restores the ORIGINAL word",
                    "integration_hcr_linux_repeated_patch_of_same_function::three "
                    "generations, retained bodies, rollback to generation 2",
                },
                "darwin": {
                    "integration_hcr_linux_repeated_patch_of_same_function::linux/amd64 "
                    "only",
                },
            },
            "tests/e2e/hcr-linux-unwind/"
            "t_e2e_hcr_linux_backtrace_through_patched_function.nim": {
                "linux": {
                    "e2e_hcr_linux_backtrace_through_patched_function::GDB, "
                    "LLDB and the in-process unwinder all cross the patched "
                    "frame",
                },
                "darwin": {
                    "e2e_hcr_linux_backtrace_through_patched_function::[platform "
                    "N/A] the HLX-M5 backtrace gate is linux-x86_64-only",
                },
            },
            "tests/e2e/hcr-linux-unwind/"
            "t_e2e_hcr_linux_registration_payloads_travel_over_the_production_wire.nim": {
                "linux": {
                    "e2e_hcr_linux_registration_payloads_travel_over_the_production_wire::a "
                    "non-empty debug object and .eh_frame reach the agent over "
                    "the wire",
                },
                "darwin": {
                    "e2e_hcr_linux_registration_payloads_travel_over_the_production_wire::HLX-M5 "
                    "wire registration gate is linux-x86_64-only",
                },
            },
            "tests/e2e/hcr-linux-unwind/"
            "t_integration_hcr_linux_jit_symfile_accepted_by_gdb.nim": {
                "linux": {
                    "integration_hcr_linux_jit_symfile_accepted_by_gdb::GDB "
                    "accepts the ELF ET_REL symfile and resolves lines inside "
                    "the patch",
                },
                "darwin": {
                    "integration_hcr_linux_jit_symfile_accepted_by_gdb::[platform "
                    "N/A] the HLX-M5 JIT symfile gate is linux-x86_64-only",
                },
            },
            "tests/e2e/hcr-linux-unwind/"
            "t_integration_hcr_linux_register_frame_abi_detection.nim": {
                "linux": {
                    "integration_hcr_linux_register_frame_abi_detection::the "
                    "__register_frame convention is measured, not guessed, "
                    "under both unwinders",
                },
                "darwin": {
                    "integration_hcr_linux_register_frame_abi_detection::[platform "
                    "N/A] the HLX-M5 __register_frame ABI gate is "
                    "linux-x86_64-only",
                },
            },
            "tests/integration/t_install_mirror_atomic_patching.nim": {
                "linux": {
                    "atomic install mirror ELF normalization::ELF inspection "
                    "errors fail before changing the original",
                    "atomic install mirror ELF normalization::OpenMP runtime "
                    "is resolved through the declared compiler",
                    "atomic install mirror ELF normalization::a dependency "
                    "loader reached through a store symlink is recorded by its "
                    "store name",
                    "atomic install mirror ELF normalization::a failed patch "
                    "preserves the original ELF and fails the action",
                    "atomic install mirror ELF normalization::a published "
                    "mirror survives being restored under a DIFFERENT checkout",
                    "atomic install mirror ELF normalization::a selected "
                    "source patchelf can normalize its own mirror",
                    "atomic install mirror ELF normalization::loader "
                    "normalization preserves symlinks and read-only "
                    "permissions",
                    "atomic install mirror ELF normalization::shared-only "
                    "mirrors retain their declared prelinked C runtime",
                    "atomic install mirror ELF normalization::static "
                    "executables are left byte-identical without a runtime "
                    "path",
                },
                "darwin": set(),
            },
            "tests/integration/"
            "t_integration_hcr_linux_build_id_mismatch_refused.nim": {
                "linux": {
                    "integration_hcr_linux_build_id_mismatch_refused::a shared "
                    "library rebuilt under a running process is refused, not "
                    "mis-resolved",
                },
                "darwin": {
                    "integration_hcr_linux_build_id_mismatch_refused::HLX-M1 "
                    "build-id verification gate is linux-x86_64-only",
                },
            },
            "tests/integration/"
            "t_integration_hcr_linux_cf_protection_sled_layout.nim": {
                "linux": {
                    "integration_hcr_linux_cf_protection_sled_layout::GCC and "
                    "Clang patchable-entry layouts under -fcf-protection",
                },
                "darwin": {
                    "integration_hcr_linux_cf_protection_sled_layout::HLX-M0 "
                    "sled layout gate is linux-x86_64-only",
                },
            },
            "tests/integration/"
            "t_integration_hcr_linux_elf_object_parsing_and_patch_plan.nim": {
                "linux": {
                    "integration_hcr_linux_elf_object_parsing_and_patch_plan::real "
                    "ELF relocatable objects produce facts, diffs, classified "
                    "relocations and plans",
                },
                "darwin": {
                    "integration_hcr_linux_elf_object_parsing_and_patch_plan::HLX-M1 "
                    "ELF object parsing gate is linux-x86_64-only",
                },
            },
            "tests/integration/"
            "t_integration_hcr_linux_elf_symbol_resolution.nim": {
                "linux": {
                    "integration_hcr_linux_elf_symbol_resolution::static, "
                    "hidden and exported functions resolve to their real "
                    "runtime addresses",
                },
                "darwin": {
                    "integration_hcr_linux_elf_symbol_resolution::HLX-M1 ELF "
                    "symbol resolution gate is linux-x86_64-only",
                },
            },
            "tests/integration/"
            "t_integration_hcr_linux_static_local_symbol_ambiguity_refused.nim": {
                "linux": {
                    "integration_hcr_linux_static_local_symbol_ambiguity_refused::an "
                    "ambiguous static name is refused and the qualified form "
                    "resolves",
                },
                "darwin": {
                    "integration_hcr_linux_static_local_symbol_ambiguity_refused::HLX-M1 "
                    "static-local ambiguity gate is linux-x86_64-only",
                },
            },
            "tests/integration/t_nix_daemon_ipc.nim": {
                "linux": {
                    "Python Nix Evaluation Daemon IPC Integration Tests::a "
                    "helper going idle unlinks only its own socket",
                    "Python Nix Evaluation Daemon IPC Integration Tests::a "
                    "helper started beside a live one leaves the live socket "
                    "alone",
                    "Python Nix Evaluation Daemon IPC Integration Tests::a "
                    "stopped helper releases its socket",
                },
                "darwin": set(),
            },
            "tests/integration/t_nix_daemon_provisioner.nim": {
                "linux": {
                    "Nix Evaluation Daemon and Foreign Provisioner Integration Tests::an "
                    "edge with a relative or empty cwd sends an absolute root",
                    "Nix Evaluation Daemon and Foreign Provisioner Integration "
                    "Tests::a helper slower to start than two seconds is "
                    "waited for",
                    "Nix Evaluation Daemon and Foreign Provisioner Integration "
                    "Tests::concurrent clients are served while helpers are "
                    "stopped under them",
                    "Nix Evaluation Daemon and Foreign Provisioner Integration "
                    "Tests::failed daemon startup does not leak connection or "
                    "process descriptors",
                    "Nix Evaluation Daemon and Foreign Provisioner Integration "
                    "Tests::the helper socket is keyed by the helper's "
                    "identity",
                },
                "darwin": set(),
            },
            "tests/integration/t_source_hash_runtime_paths.nim": {
                "linux": {
                    "Source bootstrap hash-library runtime paths::portable "
                    "hash sources compile outside the SDK configuration",
                    "Source bootstrap hash-library runtime paths::portable "
                    "release helpers load the clingo staged beside them",
                    "Source bootstrap hash-library runtime paths::real hash "
                    "libraries load without ambient paths; missing RPATH fails",
                    # ADDED for run 52: a07aed3294a added this Linux case.
                    "Source bootstrap hash-library runtime paths::portable "
                    "release helpers load a clingo built for a newer runtime",
                },
                "darwin": set(),
            },
            "tests/unit/t_m9r83_install_mirror_action_shapes.nim": {
                "linux": {
                    "M9.R.83 install mirror emitted action shape::custom "
                    "libexec closure executes and rejects missing libraries",
                    "M9.R.83 install mirror emitted action shape::custom "
                    "libexec resolves provisioned runtime libraries",
                    "M9.R.83 install mirror emitted action shape::custom "
                    "nested executables resolve their own relocatable "
                    "libraries",
                    "M9.R.83 install mirror emitted action shape::typed "
                    "libexec closure executes and rejects missing libraries",
                    "M9.R.83 install mirror emitted action shape::typed nested "
                    "executables resolve their own relocatable libraries",
                },
                "darwin": set(),
            },
            "tests/unit/t_tarball_refuses_binary_host_cannot_start.nim": {
                "linux": {
                    "tarball executables the host cannot start::PT_INTERP of a "
                    "host binary is read, and a script has none",
                    "tarball executables the host cannot start::a binary whose "
                    "existing loader accepts it resolves",
                    "tarball executables the host cannot start::a binary whose "
                    "loader exists but refuses is refused by name",
                    "tarball executables the host cannot start::a binary whose "
                    "loader exists resolves as before",
                    "tarball executables the host cannot start::a binary whose "
                    "loader is missing is refused by name",
                    "tarball executables the host cannot start::a loader that "
                    "does not answer is refused, not waited on",
                    "tarball executables the host cannot start::the refusal is "
                    "a distinct, inspectable error",
                },
                "darwin": set(),
            },
            "tests/unit/"
            "t_unit_hcr_linux_x86_64_trampoline_encoding_and_atomicity_preconditions.nim": {
                "linux": {
                    "unit_hcr_linux_x86_64_trampoline_encoding_and_atomicity_preconditions::E9 "
                    "rel32 encoder matches hand-computed bytes for "
                    "representative displacements",
                    "unit_hcr_linux_x86_64_trampoline_encoding_and_atomicity_preconditions::NOP "
                    "predicate decodes real GCC and Clang sled encodings by "
                    "length",
                    "unit_hcr_linux_x86_64_trampoline_encoding_and_atomicity_preconditions::each "
                    "refusal cause has a distinct named diagnostic",
                    "unit_hcr_linux_x86_64_trampoline_encoding_and_atomicity_preconditions::far "
                    "targets select an island, and islands are packed and "
                    "reused",
                    "unit_hcr_linux_x86_64_trampoline_encoding_and_atomicity_preconditions::host "
                    "provides SYNC_CORE membarrier and an mprotect RW/RX round "
                    "trip",
                    "unit_hcr_linux_x86_64_trampoline_encoding_and_atomicity_preconditions::island "
                    "exhaustion refuses by name rather than widening the store",
                    "unit_hcr_linux_x86_64_trampoline_encoding_and_atomicity_preconditions::portable "
                    "Nim encoder agrees with the C agent byte for byte",
                    "unit_hcr_linux_x86_64_trampoline_encoding_and_atomicity_preconditions::publication "
                    "is one aligned store, and re-patching the same site works",
                    "unit_hcr_linux_x86_64_trampoline_encoding_and_atomicity_preconditions::the "
                    "GCC sled yields an 8-byte-aligned window wholly inside it",
                },
                "darwin": {
                    "unit_hcr_linux_x86_64_trampoline_encoding_and_atomicity_preconditions::HLX-M0 "
                    "x86_64 trampoline gate is linux-x86_64-only",
                },
            },
        }

        # Reconciled at 4f7d8624d7: Darwin names measured from real binaries,
        # Linux names/exclusions read from each explicit compile-time branch.
        # The live-name gate below checks the expectations on either host.
        exclusive.update({
            "libs/repro_daemon_core/tests/t_daemon_launchd_label.nim": {
                "linux": set(),
                "darwin": {
                    "a launchd label identifies the endpoint, not its basename::cleaning up one endpoint leaves another endpoint's daemon running",
                    "a launchd label identifies the endpoint, not its basename::cleanup given a relative endpoint stops the job of its absolute form",
                    "a launchd label identifies the endpoint, not its basename::cleanup leaves a basename-labelled registration for another endpoint",
                    "a launchd label identifies the endpoint, not its basename::cleanup removes a basename-labelled registration for its own endpoint",
                    "a launchd label identifies the endpoint, not its basename::launchd keeps two same-basename daemons alive side by side",
                },
            },
            "libs/repro_daemon_core/tests/t_daemon_writer_identity.nim": {
                "linux": set(),
                "darwin": {
                    "writer identity recognises a live writer and only a dead one::a denied process is unknown while a denied Darwin boot probe permits liveness",
                    "writer identity recognises a live writer and only a dead one::calendar correction still requires evidence of absence or pid reuse",
                    "writer identity recognises a live writer and only a dead one::calendar corrections in either direction preserve a real live writer",
                    "writer identity recognises a live writer and only a dead one::legacy writers survive denied boot probes and retain denied process probes",
                },
            },
            "libs/repro_home_apply/tests/t_macos_archives.nim": {
                "linux": set(),
                "darwin": {
                    "GM4c: app bundles out of archives::a APFS disk image yields the intact bundle and is detached",
                    "GM4c: app bundles out of archives::a HFS+ disk image yields the intact bundle and is detached",
                    "GM4c: app bundles out of archives::a bundle in an installer package's payload is copied out without running the package",
                    "GM4c: app bundles out of archives::a busy volume is detached by the forced fallback",
                    "GM4c: app bundles out of archives::a corrupt disk image fails to attach and nothing is attached",
                    "GM4c: app bundles out of archives::a disk image with a licence agreement is declined, not accepted",
                    "GM4c: app bundles out of archives::a gzip tarball yields the intact bundle",
                    "GM4c: app bundles out of archives::a missing bundle path fails naming what the image holds, and the image is detached",
                    "GM4c: app bundles out of archives::a package on a disk image is expanded on the way to its bundle",
                    "GM4c: app bundles out of archives::a path through the image's Applications symlink is refused (it would read the host's /Applications)",
                    "GM4c: app bundles out of archives::a zip is expanded with ditto and keeps the signature intact",
                    "GM4c: app bundles out of archives::bundle paths that leave the archive are refused before any work",
                },
            },
            "libs/repro_home_apply/tests/t_macos_installer_app_realize.nim": {
                "linux": set(),
                "darwin": {
                    "installer applications: confined realization::a product whose bundle identifier differs from the record is refused and nothing is published",
                    "installer applications: confined realization::a stray file in the prefix root is refused",
                    "installer applications: confined realization::a zip-delivered installer is realized the same way",
                    "installer applications: confined realization::an installer signed by another team is never run",
                    "installer applications: confined realization::an installer that exits 0 without installing the product is refused and nothing is published",
                    "installer applications: confined realization::an installer that exits non-zero is refused, quoting its output",
                    "installer applications: confined realization::an installer whose product is a single bundle places the bundle",
                    "installer applications: confined realization::another bundle in the product signed by another team is refused",
                    "installer applications: confined realization::network access is refused by the sandbox",
                    "installer applications: confined realization::the installer's arguments are part of the prefix identity",
                    "installer applications: confined realization::the installer's product is realized as a folder, verified, placed, re-observed and removed",
                    "installer applications: confined realization::writes outside the prefix and preference writes are refused by the sandbox, and the realization still succeeds",
                    "installer applications: the confined runner::a host without sandbox-exec refuses to run the installer",
                    "installer applications: the confined runner::an installer still running at the timeout is killed and fails",
                    "installer applications: the confined runner::the policy names every writable path resolved and escaped",
                },
            },
            "libs/repro_home_resources/tests/t_macos_app_bundle_placement.nim": {
                "linux": set(),
                "darwin": {
                    "GM4c: macos.appBundle placement::a bundle placed at home scope lands in the scratch home only",
                    "GM4c: macos.appBundle placement::a bundle placed at system scope lands under the system root",
                    "GM4c: macos.appBundle placement::a bundle whose executable is named by its directory survives staging",
                    "GM4c: macos.appBundle placement::a managed bundle is replaced by a new version",
                    "GM4c: macos.appBundle placement::a pinned identity refuses a different bundle",
                    "GM4c: macos.appBundle placement::a refused replacement leaves the managed bundle in place",
                    "GM4c: macos.appBundle placement::a tampered bundle is refused and nothing is placed",
                    "GM4c: macos.appBundle placement::an unmanaged bundle at the target path is never replaced",
                    "GM4c: macos.appBundle placement::bundles staged together are committed or discarded without touching their targets until committed",
                    "GM4c: macos.appBundle placement::home scope is ~/Applications and system scope is /Applications",
                    "GM4c: macos.appBundle placement::removal removes only the bundle",
                    "GM4c: macos.appBundle placement::the identity distinguishes versions and survives a copy",
                    "GM4c: macos.appBundle trust verification::a bundle matching its declarations passes the relaxed policy",
                    "GM4c: macos.appBundle trust verification::a declared team id that is not a team id is refused",
                    "GM4c: macos.appBundle trust verification::a team-id mismatch is refused",
                    "GM4c: macos.appBundle trust verification::an unsigned bundle is refused at the signature check",
                    "GM4c: macos.appBundle trust verification::bundle identifier and version mismatches are refused",
                    "GM4c: macos.appBundle trust verification::the strict policy refuses an ad-hoc team id (real codesign -R)",
                    "GM4c: macos.appBundle trust verification::the strict policy refuses an un-notarized bundle (real spctl)",
                },
            },
            "libs/repro_home_resources/tests/t_macos_app_folder_placement.nim": {
                "linux": set(),
                "darwin": {
                    "installer applications: folder identity and placement::a folder is placed whole and observed with its folder identity",
                    "installer applications: folder identity and placement::a folder without its product bundle is refused",
                    "installer applications: folder identity and placement::a pinned folder is re-placed against its recorded identity (rollback) and replaces the managed one",
                    "installer applications: folder identity and placement::a pinned folder refuses a folder with a different second bundle",
                    "installer applications: folder identity and placement::a pinned folder whose bundle was tampered with is refused",
                    "installer applications: folder identity and placement::a product bundle not directly in the folder is refused",
                    "installer applications: folder identity and placement::a staged folder whose product bundle mismatches is refused and nothing is placed",
                    "installer applications: folder identity and placement::a tampered second bundle refuses the folder",
                    "installer applications: folder identity and placement::an unmanaged folder at the target is never replaced",
                    "installer applications: folder identity and placement::the folder identity lists the top-level bundles in byte order",
                    "installer applications: folder identity and placement::the installer check needs Contents/Info.plist and the team",
                },
            },
            "libs/repro_home_resources/tests/t_macos_app_vendor_updates.nim": {
                "linux": set(),
                "darwin": {
                    "GM7: running applications::a process started from inside a bundle is found, and only there",
                    "GM7: what a vendor update is::a downgrade is never a vendor update",
                    "GM7: what a vendor update is::a newer build of the same application and team is a candidate",
                    "GM7: what a vendor update is::a tampered newer build is refused (signature check)",
                    "GM7: what a vendor update is::another application, another team or an unsigned copy is not",
                    "GM7: what a vendor update is::identity bytes round-trip; a folder identity is not a bundle",
                    "GM7: what a vendor update is::the bytes must be the bundle's own",
                    "GM7: what a vendor update is::the relaxed policy accepts the newer build on disk",
                    "GM7: what a vendor update is::the strict policy refuses an ad-hoc vendor update",
                },
            },
            "libs/repro_interface_artifacts/tests/t_recipe_c_compiler_selection_is_loud.nim": {
                "linux": set(),
                "darwin": {
                    "Darwin recipe compilers reach platform frameworks::a cached clang success is invalidated when wrapper header flags change",
                    "Darwin recipe compilers reach platform frameworks::an unwrapped Nix clang that relies on ambient SDKROOT is refused while its wrapper succeeds",
                    "Darwin recipe compilers reach platform frameworks::disk probe markers preserve case-sensitive compiler flags",
                    "Darwin recipe compilers reach platform frameworks::framework-incompatible GCC is refused with compiler SDK and remedy",
                    "Darwin recipe compilers reach platform frameworks::implicit selection prefers real clang over an earlier nixpkgs gcc cc",
                },
            },
            "tests/e2e/gm4c/t_e2e_dmg_app_bundle_install_and_rollback.nim": {
                "linux": set(),
                "darwin": {
                    "GM4c: e2e_dmg_app_bundle_install_and_rollback::a DMG-realized package installs its app bundle into ~/Applications, upgrades, and rollback restores then removes it",
                    "GM4c: e2e_dmg_app_bundle_install_and_rollback::a declared command the bundle does not carry is refused at realization; nothing is placed or published",
                    "GM4c: e2e_dmg_app_bundle_install_and_rollback::a profile `binaries` name the application does not provide is refused at plan time, before anything is realized",
                    "GM4c: e2e_dmg_app_bundle_install_and_rollback::a rollback whose earlier bundle fails verification fails with a structured error and leaves the current generation intact",
                    "GM4c: e2e_dmg_app_bundle_install_and_rollback::a staged copy that fails verification fails the apply with a structured error naming package, bundle and check; nothing is placed and nothing is left behind",
                    "GM4c: e2e_dmg_app_bundle_install_and_rollback::an app the user placed at the same path is never replaced",
                    "GM4c: e2e_dmg_app_bundle_install_and_rollback::an application's declared command runs from the profile bin directory against the placed bundle, and leaves with it",
                    "GM4c: e2e_dmg_app_bundle_install_and_rollback::negative control: a DMG whose bundle's signature does not verify is refused, nothing is placed, nothing stays attached",
                },
            },
            "tests/e2e/gm4c/t_e2e_installer_app_install_and_rollback.nim": {
                "linux": set(),
                "darwin": {
                    "installer applications: e2e_installer_app_install_and_rollback::an installer application's product folder is installed into ~/Applications, upgraded, and rollback restores then removes it",
                    "installer applications: e2e_installer_app_install_and_rollback::the plan names the folder an installer application places",
                },
            },
            "tests/e2e/gm7/t_e2e_app_vendor_update_and_running_app.nim": {
                "linux": set(),
                "darwin": {
                    "GM7: e2e_app_vendor_update_and_running_app::a running application is not replaced until it quits",
                    "GM7: e2e_app_vendor_update_and_running_app::a vendor update is kept, replaced by a newer declared version, and an older copy is still drift",
                    "GM7: the profile bin directory the export publishes::is the directory the apply writes launchers into",
                },
            },
            "tests/e2e/gm7/t_e2e_home_apply_applies_declared_concerns.nim": {
                "linux": set(),
                "darwin": {
                    "GM7: e2e_home_apply_applies_declared_concerns::applies: [applications] on a profile every package of which realizes still writes no stow link, user file or block",
                    "GM7: e2e_home_apply_applies_declared_concerns::applies: [applications] places the application and writes nothing of the other concerns, a package with no realization included",
                    "GM7: e2e_home_apply_applies_declared_concerns::narrowing releases, rollback restores, and rolling back to the narrowed generation releases instead of removing",
                    "GM7: e2e_home_apply_applies_declared_concerns::negative control: without the declaration the same profile fails at step 7, and applies every concern once it can",
                },
            },
            "tests/e2e/hcr-linux-threads/t_integration_hcr_linux_concurrent_patch_gate_conditions.nim": {
                "linux": {
                    "HLX-M4 fixture: a §6.3 quiescence timeout is retried, counted and writes nothing::a deadline nobody can meet is an abort on every attempt, never a lost write",
                    "HLX-M4 fixture: a §6.3 quiescence timeout is retried, counted and writes nothing::the host condition is readable",
                },
                "darwin": {
                    "HLX-M4 fixture: a §6.3 quiescence timeout is retried, counted and writes nothing::the HLX-M4 fixture is linux-x86_64-only",
                },
            },
            # The `passwd.user` driver drives `getent`/`id`/`useradd`, so
            # both of its suites are declared only on Linux.
            "libs/repro_elevation/tests/t_passwd_user_driver_group_collision.nim": {
                "linux": {
                    "passwd.group: the plan compares what the resource declares::a pinned gid still counts; an unpinned one does not",
                    "passwd.group: the plan compares what the resource declares::an undeclared live member is a no-op; a missing declared one is not",
                    "passwd.user driver: an existing same-named group::declared: the group becomes the primary and the account converges",
                    "passwd.user driver: an existing same-named group::no such group (USERGROUPS_ENAB no, or none yet): plain useradd",
                    "passwd.user driver: an existing same-named group::undeclared: refused, and useradd never runs",
                },
                "darwin": set(),
            },
            # MAX_ARG_STRLEN is a Linux exec limit; the Windows-only case is
            # outside this Linux/Darwin ledger.
            "tests/integration/t_compiler_args_transport.nim": {
                "linux": {
                    "compiler argument transport::a single argument over MAX_ARG_STRLEN exceeds the exec limit",
                },
                "darwin": set(),
            },
        })

        catalog_identical = {
            "tests/e2e/m83/t_e2e_home_facts_from_isolated_plan.nim",
            "tests/e2e/m83/t_e2e_nix_reads_data_like_profile.nim",
            "tests/e2e/m83/t_e2e_nix_reads_intent_like_export.nim",
            "tests/e2e/local-build-engine/"
            "t_e2e_local_reprobuild_project_build.nim",
            "tests/e2e/watch/t_e2e_repro_watch_multiple_named_targets.nim",
            "tests/integration/"
            "t_integration_scheduler_dependency_gathering_policies.nim",
            # ADDED by this reconciliation, and all five for the same reason:
            # their gate is `when defined(linux) or defined(macosx):`, which is
            # true on BOTH published hosts, and none of them carries an `else:`
            # at the gate's own indentation. So the gate owns real test
            # declarations — which is why the lexer census names them — but it
            # selects the identical catalog on Linux and Darwin and contributes
            # nothing to the delta. Checked per file at the gate's indentation,
            # not by grepping for `else` anywhere in the body: several of these
            # files have `else:` inside a test, and one has a `when not
            # defined(linux):` nested six columns deep INSIDE a test body,
            # which changes what a case asserts and not whether it registers.
            "libs/repro_build_engine/tests/"
            "test_monitor_depfile_flush_is_async_and_atomic.nim",
            "libs/repro_build_engine/tests/"
            "test_umask_wrap_both_spawn_paths.nim",
            "tests/integration/t_every_launch_path_is_monitored.nim",
            "tests/integration/"
            "t_inline_launch_refuses_unhostable_monitor_hosting.nim",
            "tests/integration/"
            "t_monitor_fault_fails_the_action_not_the_daemon.nim",
            # ADDED at the merged head, same disposition and same evidence:
            # `test_engine_worker_pool.nim` gates exactly one of its four
            # declarations on `when defined(linux) or defined(macosx):`, with
            # no `else:` at the gate's indentation, so the gate selects the
            # same four cases on both published hosts. It is one of the 42
            # sources the twelve upstream PRs merged here added, and it is the
            # only one of the 42 that joined this census at all.
            "libs/repro_build_engine/tests/test_engine_worker_pool.nim",
            # Same disposition as the eight above, reached through the
            # INVERTED spelling of their gate. This file writes
            # `when not (defined(linux) or defined(macosx)):` — a skip-only
            # suite for hosts that are neither — and puts every real
            # declaration under an `else:` at the gate's own indentation.
            #
            # So the "no `else:` at the gate's indentation" evidence the eight
            # above are held to is literally false here, and reading that rule
            # as a syntactic test would file this source under `exclusive`.
            # The rule is a proxy for the property, and the property is what
            # decides: Linux and Darwin both fail `not (linux or macosx)` and
            # both take the `else:`, so both select the identical catalog and
            # the source contributes nothing to the delta. Cardinality-neutral,
            # which is why the (24, 22) assertion below does not move.
            "libs/repro_build_engine/tests/test_monitor_finish_is_pooled.nim",
            # ADDED by the 2026-10-14 reconciliation, same disposition as
            # the entries above, through gates both published hosts take the
            # same way: `when defined(linux) or defined(macosx):` with no
            # `else:` at the gate's indentation (wrapped monitor evidence,
            # mirror relocation) or with an `else:` neither host takes (watch
            # arming on cache-hit evidence); and `when defined(linux):`
            # chains whose every branch declares the SAME suite and test
            # names -- the off-platform branch skips, it does not rename (the
            # runner-binary-replacement test and the two auto-started-daemon
            # stdio / working-directory tests, whose `elif not
            # defined(windows):` arm is the Darwin one). Checked per file by
            # comparing the branches' literal names.
            "libs/repro_build_engine/tests/"
            "test_wrapped_monitor_evidence_ownership.nim",
            "tests/e2e/watch/t_e2e_repro_watch_arms_on_cache_hit_evidence.nim",
            "tests/integration/"
            "t_repro_test_runner_survives_its_binary_being_replaced.nim",
            "tests/unit/t_install_mirror_relocation.nim",
            "libs/repro_daemon_core/tests/"
            "t_auto_started_daemon_does_not_hold_callers_pipe.nim",
            "libs/repro_daemon_core/tests/"
            "t_auto_started_daemon_does_not_hold_callers_working_directory.nim",
            # Both hosts take the native branch and declare the same four
            # cases; their inner platform gates select artifact names only.
            "tests/integration/t_hcr_native_library_prerequisite.nim",
        }
        return exclusive, catalog_identical

    @staticmethod
    def source_platform_case_names(source, defines=()):
        """Derive literal identities selected by each supported host's gates.

        This is independent of the live host: a new Linux-only declaration
        must invalidate the ledger on Darwin too. Every condition enclosing
        a platform-owned declaration is evaluated; unknown expressions fail
        rather than disappear. Other declarations remain catalog-checked.
        """
        text = (REPO_ROOT / source).read_text()
        tokens = inventory.nim_tokens(text)
        depths = inventory.nim_outer_depths(tokens)
        declarations = inventory.nim_declarations(tokens)

        def extent(header, colon=None):
            if colon is None:
                colon = header + 1
                while colon < len(tokens) and not (
                    tokens[colon].value == ":" and depths[colon] == depths[header]
                ):
                    colon += 1
            body = inventory.nim_next_token(tokens, colon)
            if body is None:
                raise AssertionError((source, tokens[header], "empty branch"))
            end = len(tokens)
            for position in range(body + 1, len(tokens)):
                token = tokens[position]
                # An expression ``when`` wrapped onto further lines inside
                # brackets ends with its bracket, not at the next token that
                # happens to share its depth and column.
                if 0 <= depths[position] < depths[header]:
                    end = position
                    break
                if (token.kind != "newline" and token.line > tokens[body].line
                        and token.column <= tokens[header].column
                        and depths[position] == depths[header]):
                    end = position
                    break
            return colon, body, end

        positions = {id(token): index for index, token in enumerate(tokens)}

        # Bind only lexer-visible literal consts and literal for-loop values.
        # Fixture strings/comments must never supply an identifier's value.
        bindings = []
        constant_positions = set()
        line_heads = []
        previous_line = None
        for index, token in enumerate(tokens):
            if token.kind != "newline" and token.line != previous_line:
                line_heads.append(index)
                previous_line = token.line

        def lexical_scope_end(header):
            parents = []
            for position in line_heads:
                if position >= header:
                    break
                if tokens[position].column >= tokens[header].column:
                    continue
                end = next((candidate for candidate in line_heads
                            if candidate > position and
                            tokens[candidate].column <= tokens[position].column),
                           len(tokens))
                if header < end:
                    parents.append((position, end))
            return parents[-1][1] if parents else len(tokens)

        for position, token in enumerate(tokens):
            if inventory.nim_identifier_matches(token, "const"):
                name = inventory.nim_next_token(tokens, position)
                if name is None:
                    continue
                candidates = [name]
                if tokens[name].line != token.line:
                    candidates = []
                    for cursor in range(name, len(tokens)):
                        current = tokens[cursor]
                        if (current.kind != "newline" and current.line > tokens[name].line
                                and current.column <= token.column):
                            break
                        if (current.kind == "identifier"
                                and cursor + 2 < len(tokens)
                                and tokens[cursor + 1].value == "="):
                            candidates.append(cursor)
                for cursor in candidates:
                    if (cursor + 2 < len(tokens) and tokens[cursor+1].value == "="
                            and tokens[cursor+2].kind == "string"):
                        tail = inventory.nim_next_token(tokens, cursor+2)
                        if tail is None or tokens[tail].line > tokens[cursor+2].line:
                            bindings.append((tokens[cursor].value,
                                             [ast.literal_eval(tokens[cursor+2].value)],
                                             cursor, lexical_scope_end(position)))
                            constant_positions.add(cursor)
            elif inventory.nim_identifier_matches(token, "for"):
                if position + 4 >= len(tokens):
                    continue
                name, keyword, bracket = tokens[position+1:position+4]
                if (name.kind != "identifier" or keyword.value != "in"
                        or bracket.value != "["):
                    continue
                cursor = position + 4
                values = []
                while cursor < len(tokens) and tokens[cursor].value != "]":
                    item = tokens[cursor]
                    if item.kind == "string":
                        values.append(ast.literal_eval(item.value))
                    elif item.value != "," and item.kind != "newline":
                        break
                    cursor += 1
                if (cursor + 1 < len(tokens) and tokens[cursor].value == "]"
                        and tokens[cursor+1].value == ":"):
                    _, body, end = extent(position, cursor+1)
                    bindings.append((name.value, values, body, end))

        def literal_names(expression, position):
            values = [""]
            for index, token in enumerate(expression):
                if index % 2:
                    if token.value != "&":
                        return None
                    continue
                if token.kind == "string":
                    parts = [ast.literal_eval(token.value)]
                elif token.kind == "identifier":
                    # An additional nonliteral binding makes lexical name
                    # resolution ambiguous; never infer its runtime value.
                    if any(candidate.kind == "identifier"
                           and candidate.value == token.value
                           and index + 1 < len(tokens)
                           and tokens[index+1].value == "="
                           and index not in constant_positions
                           for index, candidate in enumerate(tokens)):
                        return None
                    matches = [values for name, values, body, end in bindings
                               if name == token.value and body <= position < end]
                    if len(matches) != 1:
                        return None
                    parts = matches[0]
                else:
                    return None
                values = [prefix + part for prefix in values for part in parts]
            return values if expression and len(expression) % 2 else None

        suites = []
        tests = []
        for declaration in declarations:
            header = positions[id(declaration.token)]
            expression = [token for token in
                          tokens[declaration.expression_start:declaration.colon]
                          if token.kind != "newline"]
            names = literal_names(expression, header)
            _, body, end = extent(header, declaration.colon)
            if declaration.kind == "suite":
                suites.append((header, body, end, names))
            else:
                enclosing = [suite for suite in suites
                             if suite[1] <= header < suite[2]]
                suite_names = enclosing[-1][3] if enclosing else [""]
                qualified = ([f"{suite}::{name}" for suite in suite_names
                              for name in names] if suite_names and names else None)
                # An opaque declaration common to both hosts cancels out;
                # an opaque exclusive declaration is rejected below.
                tests.append((header, qualified or [("nonliteral", header)]))

        chains = []
        for header, token in enumerate(tokens):
            if not inventory.nim_identifier_matches(token, "when"):
                continue
            branches = []
            cursor = header
            while True:
                colon, body, end = extent(cursor)
                condition = " ".join(token.value for token in tokens[cursor+1:colon]
                                     if token.kind != "newline")
                branches.append((condition, body, end))
                if end == len(tokens) or not any(
                    inventory.nim_identifier_matches(tokens[end], keyword)
                    for keyword in ("elif", "else")
                ):
                    break
                cursor = end
            platform_chain = any(
                re.search(r"\bdefined\s*\(?\s*(?:linux|macosx)\b", condition)
                for condition, _, _ in branches)
            chains.append((platform_chain, branches))

        result = {}
        # The audited consumers wrap a platform branch in one of the shared
        # literal platform constants (`isNixSupported`, and
        # `isIoMonitorSupported` in t_e2e_repro_dev_sessions.nim). Read each
        # definition rather than assume that an arbitrary named condition is
        # true on either host.
        support_tokens = inventory.nim_tokens((REPO_ROOT /
            "libs/repro_test_support/src/repro_test_support.nim").read_text())
        support_names = ("isNixSupported", "isIoMonitorSupported")
        support_conditions = {name: [] for name in support_names}
        for index, token in enumerate(support_tokens):
            if token.value not in support_conditions:
                continue
            cursor = index + 1
            if support_tokens[cursor].value == "*":
                cursor += 1
            if support_tokens[cursor].value != "=":
                continue
            end = cursor + 1
            while end < len(support_tokens) and support_tokens[end].kind != "newline":
                end += 1
            support_conditions[token.value].append(" ".join(
                token.value for token in support_tokens[cursor+1:end]))
        for name in support_names:
            if len(support_conditions[name]) != 1:
                raise AssertionError(name + " must retain one literal definition")
        for host in ("linux", "darwin"):
            defined = set(defines) | {"posix", "unix"} | (
                {"linux", "amd64", "x86_64"} if host == "linux"
                else {"macosx", "arm64", "aarch64"})

            def evaluate(condition, resolving_support=False):
                expression = re.sub(
                    r"\bdefined\s*(?:\(\s*(\w+)\s*\)|(\w+))",
                    lambda match: str((match[1] or match[2]) in defined), condition)
                expression = re.sub(r"\btrue\b", "True", expression)
                expression = re.sub(r"\bfalse\b", "False", expression)
                node = ast.parse(expression, mode="eval")
                allowed = (ast.Expression, ast.BoolOp, ast.UnaryOp, ast.And,
                           ast.Or, ast.Not, ast.Constant, ast.Load, ast.Name)
                if any(not isinstance(item, allowed) for item in ast.walk(node)):
                    raise AssertionError((source, host, "unsupported gate", condition))
                def boolean(item):
                    if isinstance(item, ast.Expression):
                        return boolean(item.body)
                    if isinstance(item, ast.Constant) and isinstance(item.value, bool):
                        return item.value
                    if isinstance(item, ast.Name):
                        if item.id in support_conditions and not resolving_support:
                            return evaluate(support_conditions[item.id][0], True)
                        raise AssertionError((source, host, "unsupported gate", condition))
                    if isinstance(item, ast.UnaryOp):
                        return not boolean(item.operand)
                    values = [boolean(child) for child in item.values]
                    return all(values) if isinstance(item.op, ast.And) else any(values)
                return boolean(node)

            selected = set()
            for position, names in tests:
                included = True
                platform_owned = any(
                    platform_chain and any(body <= position < end
                                           for _, body, end in branches)
                    for platform_chain, branches in chains)
                if not platform_owned:
                    selected.update(names)
                    continue
                for _, branches in chains:
                    if not any(body <= position < end for _, body, end in branches):
                        continue
                    taken = False
                    for condition, body, end in branches:
                        active = not taken and (not condition or evaluate(condition))
                        taken = taken or active
                        if body <= position < end:
                            included = included and active
                if included:
                    selected.update(names)
            result[host] = selected
        if any(not isinstance(name, str) for name in
               result["linux"] ^ result["darwin"]):
            raise AssertionError((source, "nonliteral platform-exclusive declaration"))
        return result

    def assert_platform_catalog_ledger_census(self, data):
        exclusive, identical = self.linux_darwin_catalog_ledger()
        self.assertEqual(self.platform_gated_test_sources(data), set(exclusive) | identical)
        self.assertEqual(len(exclusive), 78)
        self.assertEqual(len(identical), 20)
        # The per-host totals are pure ledger arithmetic, so they are checked
        # here, where no built binary is needed: a ledger entry added without
        # updating them fails the cheap census, not only the post-build one.
        # The net platform difference is derived from source-scoped names,
        # never used as a substitute for their exact per-source assertions.
        linux_only = sum(len(item["linux"]) for item in exclusive.values())
        darwin_only = sum(len(item["darwin"]) for item in exclusive.values())
        self.assertEqual((linux_only, darwin_only), (146, 152))
        self.assertEqual(linux_only - darwin_only, -6)
        specs, _ = inventory.parse_repro_tests(REPO_ROOT)
        defines_by_source = {spec.source: spec.defines for spec in specs}
        for source in sorted(set(exclusive) | identical):
            names = self.source_platform_case_names(source, defines_by_source[source])
            expected = exclusive.get(source, {"linux": set(), "darwin": set()})
            self.assertEqual(names["linux"] - names["darwin"], expected["linux"], source)
            self.assertEqual(names["darwin"] - names["linux"], expected["darwin"], source)

    def test_platform_catalog_ledger_covers_every_gated_source(self):
        """A stale platform ledger fails even before all binaries can be built."""
        nim_specs, _ = inventory.parse_repro_tests(REPO_ROOT)
        self.assert_platform_catalog_ledger_census({"tests": [
            {"source": spec.source, "language": "nim"} for spec in nim_specs
        ]})
        # Adversarial source controls: an unknown condition or an unrelated
        # literal must not manufacture a supposedly exact exclusive name.
        fixtures = {
            "unknown_nested_gate": (
                'suite "scope":\n'
                '  when defined(linux):\n'
                '    when compilerOption("threads"):\n'
                '      test "literal": discard\n', "unsupported gate"),
            "unrelated_local_constant": (
                'proc other() =\n'
                '  const name = "decoy"\n'
                'let name = runtimeName()\n'
                'suite "scope":\n'
                '  when defined(linux):\n'
                '    test name: discard\n', "nonliteral platform-exclusive"),
            "shadowed_module_constant": (
                'const name = "decoy"\n'
                'suite "scope":\n'
                '  when defined(linux):\n'
                '    let name = runtimeName()\n'
                '    test name: discard\n', "nonliteral platform-exclusive"),
            "comment_and_fixture_decoy": (
                'let fixture = "const name = \\"decoy\\""\n'
                '# const name = "comment"\n'
                'let name = runtimeName()\n'
                'suite "scope":\n'
                '  when defined(linux):\n'
                '    test name: discard\n', "nonliteral platform-exclusive"),
        }
        with tempfile.TemporaryDirectory(prefix="platform-ledger-controls-") as tmp:
            # A wrapped expression-level ``when`` inside parentheses must end
            # with its bracket: the tests after it run on every host, and
            # neither scanner may file them under the platform branch.
            wrapped = Path(tmp) / "wrapped_expression_when.nim"
            wrapped.write_text(
                "import std/unittest\n"
                'suite "scope":\n'
                '  test "first":\n'
                '    check "a" == "a" &\n'
                '      (when defined(macosx): "b" &\n'
                '        "c" else: "")\n'
                '  test "common":\n'
                '    check f(g(\n'
                '      1))\n'
                '  test "later":\n'
                '    check h(\n'
                '      2)\n')
            names = self.source_platform_case_names(str(wrapped))
            self.assertEqual(names["linux"], names["darwin"])
            self.assertEqual(
                names["linux"],
                {"scope::first", "scope::common", "scope::later"},
            )
            self.assertEqual(
                self.platform_gated_test_sources({"tests": [
                    {"source": str(wrapped), "language": "nim"}]}),
                set(),
            )
            for label, (text, reason) in fixtures.items():
                with self.subTest(unsupported_source=label):
                    source = Path(tmp) / f"{label}.nim"
                    source.write_text("import std/unittest\n" + text)
                    with self.assertRaisesRegex(AssertionError, reason):
                        self.source_platform_case_names(str(source))

    def assert_linux_darwin_catalog_delta_is_exact(self, data):
        """Validate the ledger against this host's real catalog and source census.

        The ledger currently covers 75 asymmetric sources and 20 sources
        whose platform gates select identical names. Its 132 Linux-only and
        151 Darwin-only identities yield a net 19 extra Darwin cases. Newly
        reconciled Darwin names are measured at 4f7d8624d7; their explicit
        Linux branches supply expectations checked by a Linux run, rather
        than a claim that Linux was measured on m1.
        """
        if sys.platform.startswith("linux"):
            host = "linux"
        elif sys.platform == "darwin":
            host = "darwin"
        else:
            # This invariant describes the two hosts that publish the exact
            # suite totals below.  Other hosts retain the aggregate guard and
            # their own platform-specific catalog assertions.
            return

        exclusive, catalog_identical = self.linux_darwin_catalog_ledger()
        self.assert_platform_catalog_ledger_census(data)

        expected_quarantine = self.catalog_quarantine_by_os()[host]
        quarantine = data["catalogEnumeration"]["quarantine"]
        self.assertEqual({item["source"]: item["reason"] for item in quarantine},
                         expected_quarantine)
        self.assertEqual(len(quarantine), len(expected_quarantine))

        by_source = {item["source"]: item for item in data["tests"]}
        for source, expected_by_host in exclusive.items():
            all_platform_names = (
                expected_by_host["linux"] | expected_by_host["darwin"]
            )
            entry = by_source[source]
            if source in expected_quarantine:
                self.assertEqual(expected_by_host[host], set(), source)
                self.assertEqual(entry["countSource"], "quarantined", source)
                self.assertEqual(entry["sourceCaseCount"], 0, source)
                self.assertNotIn("catalogCases", entry, source)
                actual_names = set()
            else:
                self.assertEqual(entry["countSource"], "catalog", source)
                actual_names = {case["name"] for case in entry["catalogCases"]}
            self.assertEqual(
                actual_names & all_platform_names,
                expected_by_host[host],
                source,
            )

    def test_completed_clean_attempt_requires_one_coherent_three_run_attempt(self):
        fingerprint = "same-source"
        timing = {
            "sourceFingerprint": fingerprint,
            "runs": [
                {
                    "attemptIndex": 4,
                    "attemptKind": "clean",
                    "cleanFirst": True,
                    "label": label,
                    "exitCode": 0,
                    "timedOut": False,
                    "elapsedMs": 1000 + index,
                    "summaryJson": f"evidence/{label}.json",
                    "summarySha256": f"{index + 1:064x}",
                    "sourceFingerprint": fingerprint,
                    "runnerSummary": {
                        "summary": {
                            "total": 10,
                            "passed": 10,
                            "failed": 0,
                            "skipped": 0,
                        }
                    },
                }
                for index, label in enumerate(
                    ["clean-cold", "clean-warm-1", "clean-warm-2"]
                )
            ],
        }
        self.assertEqual(inventory.completed_clean_attempt(timing), 4)
        self.assertEqual(
            inventory.measured_timing(timing),
            {
                "coldRunMs": 1000,
                "warmRunMs": [1001, 1002],
                "speedupFactor": round(1000 / 1002, 3),
            },
        )

        def clone():
            return json.loads(json.dumps(timing))

        rejected = clone()
        rejected["runs"][0].pop("runnerSummary")
        self.assertIsNone(inventory.completed_clean_attempt(rejected))

        rejected = clone()
        rejected["runs"][2]["sourceFingerprint"] = "different-source"
        self.assertIsNone(inventory.completed_clean_attempt(rejected))

        for field, value in [
            ("exitCode", 1),
            ("timedOut", True),
        ]:
            with self.subTest(field=field):
                rejected = clone()
                rejected["runs"][1][field] = value
                self.assertIsNone(inventory.completed_clean_attempt(rejected))

        for summary_update in [
            {"passed": 9, "failed": 1},
            # Still rejected, but no longer because skips are banned: this
            # record carries no ``skippedWithoutReasonCount``, and for a
            # record predating that field the only safe reading is the old
            # one. The explained-skip path is exercised below.
            {"passed": 9, "skipped": 1},
        ]:
            with self.subTest(summary_update=summary_update):
                rejected = clone()
                rejected["runs"][1]["runnerSummary"]["summary"].update(
                    summary_update
                )
                self.assertIsNone(inventory.completed_clean_attempt(rejected))

        rejected = clone()
        rejected["runs"][2]["attemptIndex"] = 5
        self.assertIsNone(inventory.completed_clean_attempt(rejected))

        for missing in ["elapsedMs", "summaryJson", "summarySha256"]:
            with self.subTest(missing=missing):
                rejected = clone()
                rejected["runs"][2].pop(missing)
                self.assertIsNone(inventory.completed_clean_attempt(rejected))

        rejected = clone()
        rejected["runs"].append(json.loads(json.dumps(rejected["runs"][2])))
        self.assertIsNone(inventory.completed_clean_attempt(rejected))

    def test_completed_clean_runs_admits_explained_skips_but_not_bare_ones(self):
        """A skip that says why is not an incompleteness; a silent one is.

        The predicate used to require ``passed == total``, which — because
        the runner's four statuses partition ``total`` — meant every single
        case had to PASS. A suite with any honest platform gate in it could
        therefore never be recorded as complete or measured, and every
        conversion of a vacuous pass into a real skip pushed the suite
        further out of reach. The rule is now "pass or explained skip".
        """
        fingerprint = "same-source"

        def timing_with(summary: dict, rollup_extra: dict | None = None) -> dict:
            runner_summary: dict = {"summary": dict(summary)}
            runner_summary.update(rollup_extra or {})
            return {
                "sourceFingerprint": fingerprint,
                "runs": [
                    {
                        "attemptIndex": 1,
                        "attemptKind": "clean",
                        "cleanFirst": True,
                        "label": label,
                        "exitCode": 0,
                        "timedOut": False,
                        "elapsedMs": 1000 + index,
                        "summaryJson": f"evidence/{label}.json",
                        "summarySha256": f"{index + 1:064x}",
                        "sourceFingerprint": fingerprint,
                        "runnerSummary": json.loads(json.dumps(runner_summary)),
                    }
                    for index, label in enumerate(
                        ["clean-cold", "clean-warm-1", "clean-warm-2"]
                    )
                ],
            }

        # Nine passes and one skip, and the run states that every skip it
        # contains carries a reason. That is a complete run.
        explained = timing_with(
            {"total": 10, "passed": 9, "failed": 0, "skipped": 1,
             "harness_errors": 0},
            {"skippedWithoutReasonCount": 0},
        )
        self.assertEqual(inventory.completed_clean_attempt(explained), 1)
        self.assertEqual(inventory.measured_timing(explained)["coldRunMs"], 1000)

        # The same counts, but one of those skips never said why. The run
        # cannot be distinguished from one that quietly stopped running a
        # case, so it does not count as complete.
        bare = timing_with(
            {"total": 10, "passed": 9, "failed": 0, "skipped": 1,
             "harness_errors": 0},
            {"skippedWithoutReasonCount": 1},
        )
        self.assertIsNone(inventory.completed_clean_attempt(bare))

        # An all-pass run stays complete — this rule loosens what counts as
        # complete, it does not change the meaning of a passing suite.
        all_pass = timing_with(
            {"total": 10, "passed": 10, "failed": 0, "skipped": 0,
             "harness_errors": 0},
            {"skippedWithoutReasonCount": 0},
        )
        self.assertEqual(inventory.completed_clean_attempt(all_pass), 1)

        # A harness error is NOT an explained skip. Under the old rule
        # ``passed == total`` excluded it for free; now that the rule is
        # arithmetic, a case that never started must still disqualify the
        # run, whether it shows up as an unaccounted-for case...
        unaccounted = timing_with(
            {"total": 10, "passed": 8, "failed": 0, "skipped": 1,
             "harness_errors": 1},
            {"skippedWithoutReasonCount": 0},
        )
        self.assertIsNone(inventory.completed_clean_attempt(unaccounted))

        # ...or as an artifact whose own counts contradict each other
        # (buckets sum to ``total``, yet a non-zero error is reported).
        self_contradictory = timing_with(
            {"total": 10, "passed": 9, "failed": 0, "skipped": 1,
             "harness_errors": 1},
            {"skippedWithoutReasonCount": 0},
        )
        self.assertIsNone(inventory.completed_clean_attempt(self_contradictory))

    def test_summarize_runner_counts_skips_that_never_said_why(self):
        """The reason must come from the cases, not from a producer's claim."""
        doc = {
            "summary": {"total": 3, "passed": 1, "failed": 0, "skipped": 2,
                        "harness_errors": 0},
            "tests": [
                {"name": "runs here", "status": "PASS"},
                {"name": "explained", "status": "SKIP",
                 "skip_reason": "platform N/A: requires Windows"},
                {"name": "silent", "status": "SKIP"},
            ],
        }
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "summary.json"
            path.write_text(json.dumps(doc), encoding="utf-8")
            report = inventory.summarize_runner(path)

        self.assertEqual(report["skippedWithoutReasonCount"], 1)
        self.assertEqual(
            [case["name"] for case in report["skippedWithoutReasonCases"]],
            ["silent"],
        )

        # Whitespace is not a reason. A caller that writes " " to satisfy
        # the field would otherwise buy completeness with an empty string.
        doc["tests"][1]["skip_reason"] = "   "
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "summary.json"
            path.write_text(json.dumps(doc), encoding="utf-8")
            report = inventory.summarize_runner(path)
        self.assertEqual(report["skippedWithoutReasonCount"], 2)

    def test_timed_runs_force_and_record_live_benchmark_policy(self):
        captured_environments = []

        def fake_run_logged_command(
            root, command, log_path, timeout_seconds, env=None
        ):
            self.assertIsNotNone(env)
            captured_environments.append(dict(env))
            return 0, False

        with tempfile.TemporaryDirectory(prefix="repro-m0-live-policy-") as tmp:
            root = Path(tmp)
            with (
                mock.patch.object(
                    inventory, "source_fingerprint", return_value="same-source"
                ),
                mock.patch.object(
                    inventory,
                    "run_logged_command",
                    side_effect=fake_run_logged_command,
                ),
                mock.patch.object(
                    inventory, "external_source_checkouts", return_value={}
                ),
            ):
                timing = inventory.run_suite(
                    root,
                    warm_runs=2,
                    clean_first=False,
                    timeout_seconds=60,
                )

        self.assertEqual(len(captured_environments), 3)
        self.assertTrue(
            all(env["REPROBUILD_BENCH_LIVE"] == "1"
                for env in captured_environments)
        )
        self.assertNotIn("REPROBUILD_TEST_WARM_REUSE", captured_environments[0])
        self.assertEqual(captured_environments[1]["REPROBUILD_TEST_WARM_REUSE"], "1")
        self.assertEqual(captured_environments[2]["REPROBUILD_TEST_WARM_REUSE"], "1")
        self.assertEqual(len(timing["runs"]), 3)
        for run in timing["runs"]:
            self.assertEqual(
                run["environment"]["REPROBUILD_BENCH_LIVE"], "1"
            )

    def test_slow_reviews_require_exact_authoritative_final_warm_provenance(self):
        fingerprint = "measured-source"
        summary_hash = "a" * 64
        timing = {
            "sourceFingerprint": fingerprint,
            "currentSourceFingerprint": fingerprint,
            "runs": [
                {
                    "attemptIndex": 7,
                    "attemptKind": "clean",
                    "cleanFirst": True,
                    "label": label,
                    "exitCode": 0,
                    "timedOut": False,
                    "elapsedMs": 2000 + index,
                    "summaryJson": f"evidence/{label}.json",
                    "summarySha256": summary_hash if index == 2 else f"{index + 1:064x}",
                    "sourceFingerprint": fingerprint,
                    "runnerSummary": {
                        "summary": {
                            "total": 1,
                            "passed": 1,
                            "failed": 0,
                            "skipped": 0,
                        }
                    },
                }
                for index, label in enumerate(
                    ["clean-cold", "clean-warm-1", "clean-warm-2"]
                )
            ],
        }
        review = {
            "classification": "runtime compilation",
            "justification": "The production compiler path is the contract.",
            "followUp": "Move reusable setup into a graph-owned artifact.",
        }
        with tempfile.TemporaryDirectory(prefix="repro-m0-reviews-") as tmp:
            root = Path(tmp)
            review_path = root / inventory.DEFAULT_SLOW_REVIEWS
            review_path.parent.mkdir(parents=True)

            def write_review(provenance):
                review_path.write_text(
                    json.dumps(
                        {
                            "schema": "reprobuild.test-suite-m0-slow-review.v2",
                            "provenance": provenance,
                            "reviews": {"slow_case": review},
                        }
                    ),
                    encoding="utf-8",
                )

            write_review(
                {
                    "measurementStatus": "diagnostic-only",
                    "sourceFingerprint": None,
                }
            )
            self.assertFalse(inventory.slow_review_provenance_matches(root, timing))
            self.assertEqual(inventory.authoritative_slow_reviews(root, timing), {})

            exact = {
                "measurementStatus": "authoritative",
                "sourceFingerprint": fingerprint,
                "attemptIndex": 7,
                "summaryLabel": "clean-warm-2",
                "summaryJson": "evidence/clean-warm-2.json",
                "summarySha256": summary_hash,
            }
            write_review(exact)
            self.assertTrue(inventory.slow_review_provenance_matches(root, timing))
            self.assertEqual(
                inventory.authoritative_slow_reviews(root, timing),
                {"slow_case": review},
            )

            for field, value in [
                ("sourceFingerprint", "stale-source"),
                ("attemptIndex", 6),
                ("summaryLabel", "clean-warm-1"),
                ("summaryJson", "evidence/other.json"),
                ("summarySha256", "b" * 64),
            ]:
                with self.subTest(field=field):
                    stale = dict(exact)
                    stale[field] = value
                    write_review(stale)
                    self.assertFalse(
                        inventory.slow_review_provenance_matches(root, timing)
                    )
                    self.assertEqual(
                        inventory.authoritative_slow_reviews(root, timing), {}
                    )

    def test_source_fingerprint_survives_evidence_commit_but_tracks_source(self):
        with tempfile.TemporaryDirectory(prefix="repro-m0-fingerprint-") as tmp:
            root = Path(tmp)
            subprocess.run(["git", "init", "-q"], cwd=root, check=True)
            subprocess.run(
                ["git", "config", "user.email", "tester@example.invalid"],
                cwd=root,
                check=True,
            )
            subprocess.run(
                ["git", "config", "user.name", "M0 Tester"], cwd=root, check=True
            )
            (root / "source.txt").write_text("one\n", encoding="utf-8")
            subprocess.run(["git", "add", "source.txt"], cwd=root, check=True)
            subprocess.run(["git", "commit", "-qm", "seed"], cwd=root, check=True)

            first = inventory.source_fingerprint(root)
            report = root / inventory.DEFAULT_REPORT
            report.parent.mkdir(parents=True)
            report.write_text("generated\n", encoding="utf-8")
            json_path = root / inventory.DEFAULT_JSON
            json_path.write_text(json.dumps({"generated": True}), encoding="utf-8")
            reviews_path = root / inventory.DEFAULT_SLOW_REVIEWS
            reviews_path.write_text(json.dumps({"reviews": {}}), encoding="utf-8")
            self.assertEqual(first, inventory.source_fingerprint(root))

            subprocess.run(["git", "add", "."], cwd=root, check=True)
            subprocess.run(
                ["git", "commit", "-qm", "record generated evidence"],
                cwd=root,
                check=True,
            )
            self.assertEqual(first, inventory.source_fingerprint(root))

            source_path = root / "source.txt"
            source_path.chmod(0o755)
            self.assertNotEqual(first, inventory.source_fingerprint(root))
            source_path.chmod(0o644)
            self.assertEqual(first, inventory.source_fingerprint(root))

            source_path.write_text("two\n", encoding="utf-8")
            self.assertNotEqual(first, inventory.source_fingerprint(root))

            source_path.unlink()
            deleted_before_commit = inventory.source_fingerprint(root)
            subprocess.run(["git", "add", "-u"], cwd=root, check=True)
            subprocess.run(
                ["git", "commit", "-qm", "delete source"], cwd=root, check=True
            )
            self.assertEqual(
                deleted_before_commit, inventory.source_fingerprint(root)
            )

    def test_completed_attempt_is_stale_when_current_source_changes(self):
        fingerprint = "measured-source"
        timing = {
            "sourceFingerprint": fingerprint,
            "currentSourceFingerprint": "changed-source",
            "runs": [
                {
                    "attemptIndex": 1,
                    "attemptKind": "clean",
                    "cleanFirst": True,
                    "label": label,
                    "exitCode": 0,
                    "timedOut": False,
                    "sourceFingerprint": fingerprint,
                }
                for label in ["clean-cold", "clean-warm-1", "clean-warm-2"]
            ],
        }
        self.assertIsNone(inventory.completed_clean_attempt(timing))

    def test_missing_warm_summary_never_completes_slow_review_gate(self):
        data = self.inventory_data()
        self.assertFalse(data["timing"]["complete"])
        self.assertEqual(data["runnerSummaries"], [])
        self.assertEqual(data["slowTestReview"]["candidateCount"], 0)
        self.assertFalse(data["slowTestReview"]["complete"])

    def test_external_source_metadata_records_exact_checkout_revisions(self):
        with tempfile.TemporaryDirectory(prefix="repro-m0-external-") as tmp:
            workspace = Path(tmp)
            expected: dict[str, str] = {}
            for name in [
                "codetracer",
                "isonim",
                "nim-shm-gset",
                "nim-stackable-hooks",
            ]:
                root = workspace / name
                root.mkdir()
                subprocess.run(["git", "init", "-q"], cwd=root, check=True)
                subprocess.run(
                    ["git", "config", "user.email", "tester@example.invalid"],
                    cwd=root,
                    check=True,
                )
                subprocess.run(
                    ["git", "config", "user.name", "M0 Tester"],
                    cwd=root,
                    check=True,
                )
                source_root = root / "src"
                source_root.mkdir()
                (source_root / "source.txt").write_text(
                    name + "\n", encoding="utf-8"
                )
                subprocess.run(["git", "add", "src/source.txt"], cwd=root, check=True)
                subprocess.run(["git", "commit", "-qm", "seed"], cwd=root, check=True)
                expected[name] = subprocess.check_output(
                    ["git", "rev-parse", "HEAD"], cwd=root, text=True
                ).strip()

            with mock.patch.dict(
                os.environ,
                {
                    "CODETRACER_ROOT": str(workspace / "codetracer"),
                    "CODETRACER_SRC": str(workspace / "codetracer" / "src"),
                    "CODETRACER_TEST_ISONIM_ROOT": str(workspace / "isonim"),
                    "SHM_GSET_SRC": str(workspace / "nim-shm-gset" / "src"),
                    "STACKABLE_HOOKS_SRC": str(
                        workspace / "nim-stackable-hooks" / "src"
                    ),
                },
                clear=False,
            ):
                metadata = inventory.runtime_metadata()

            self.assertEqual(
                metadata["sourceCheckouts"]["codetracer"]["head"],
                expected["codetracer"],
            )
            self.assertEqual(
                metadata["sourceCheckouts"]["isonim"]["head"],
                expected["isonim"],
            )
            self.assertEqual(
                metadata["sourceCheckouts"]["nim-shm-gset"]["head"],
                expected["nim-shm-gset"],
            )
            self.assertEqual(
                metadata["sourceCheckouts"]["nim-stackable-hooks"]["head"],
                expected["nim-stackable-hooks"],
            )
            self.assertFalse(metadata["sourceCheckouts"]["codetracer"]["dirty"])
            self.assertEqual(
                metadata["environment"]["CODETRACER_ROOT"],
                str(workspace / "codetracer"),
            )
            self.assertEqual(
                metadata["environment"]["CODETRACER_TEST_ISONIM_ROOT"],
                str(workspace / "isonim"),
            )

            # Where those values END UP. `runtime_metadata` still records
            # the exact revisions and the exact environment — that is what
            # the assertions above pin and it is unchanged. What changed is
            # the destination: the absolute paths (`environment` values,
            # `sourceCheckouts[*].path`) are build-local, while the
            # revisions survive into the tracked artifact WITHOUT paths.
            #
            # Asserted here rather than left to the split's own test,
            # because this is the test that knows what the values are.
            document = {
                "metadata": {"runtime": metadata},
                "tests": [],
                "catalogEnumeration": {},
            }
            tracked, detail = inventory.split_case_catalog(
                document, inventory.DEFAULT_CASE_CATALOG
            )
            self.assertEqual(
                detail["runtime"]["environment"]["CODETRACER_ROOT"],
                str(workspace / "codetracer"),
            )
            self.assertEqual(
                detail["runtime"]["sourceCheckouts"]["codetracer"]["head"],
                expected["codetracer"],
            )
            self.assertNotIn("runtime", tracked["metadata"])
            revisions = tracked["metadata"]["sourceCheckoutRevisions"]
            for name in ("codetracer", "isonim", "nim-shm-gset",
                         "nim-stackable-hooks"):
                with self.subTest(revision=name):
                    self.assertEqual(revisions[name]["head"], expected[name])
                    self.assertNotIn("path", revisions[name])
            self.assertNotIn(
                str(workspace), json.dumps(tracked, sort_keys=True)
            )


class DeclaredSourceGateTests(unittest.TestCase):
    """The only gate whose universe is the filesystem.

    Every other check in this file starts from `repro_tests.nim`, so a test
    file that was never enrolled is outside all of them by construction: not
    reported as missing, not reported at all, and -- because nothing gives it
    a build edge -- never compiled and never run either. Two files sat in the
    tree in exactly that state (`apps/repro-harvest-apt/tests/
    t_c2_signature.nim`, 6 cases, and `recipes/sandbox-tools/
    test_sandbox_tools.nim`, 12 cases), both passing, while
    `check_suite_case_counts.sh` reported green.

    The cases below are negative-first: each one is written so that the thing
    it asserts is FALSE in a tree where the gate is broken.
    """

    def scratch(self):
        root = Path(tempfile.mkdtemp(prefix="declared-sources-"))
        self.addCleanup(shutil.rmtree, root, ignore_errors=True)
        return root

    SPEC = SYNTHETIC_TEST_SPEC

    def write_tree(self, root, declared, present):
        """Declare `declared`, put `present` on disk. Returns the root."""
        return write_synthetic_test_tree(root, declared, present)

    def test_an_unenrolled_test_file_is_reported(self):
        """The defect itself: a file on disk that nothing builds."""
        root = self.scratch()
        self.write_tree(
            root,
            declared=["tests/unit/t_enrolled.nim"],
            present=["tests/unit/t_enrolled.nim", "tests/unit/t_orphan.nim"],
        )
        drift = inventory.declared_source_drift(root)
        self.assertFalse(drift["clean"])
        self.assertEqual(drift["undeclared"], ["tests/unit/t_orphan.nim"])
        self.assertEqual(drift["unreachable"], [])
        self.assertIn(
            "tests/unit/t_orphan.nim",
            inventory.format_declared_source_drift(drift),
        )

    def test_a_fully_enrolled_tree_is_clean(self):
        """...and the same tree without the orphan is not reported.

        Paired with the case above on purpose. A gate that fired on
        everything would satisfy that one while being useless.
        """
        root = self.scratch()
        self.write_tree(
            root,
            declared=["tests/unit/t_enrolled.nim"],
            present=["tests/unit/t_enrolled.nim"],
        )
        drift = inventory.declared_source_drift(root)
        self.assertTrue(drift["clean"], drift)
        self.assertEqual(drift["candidateCount"], 1)

    def test_the_rule_reaches_every_root_the_generator_walks_and_apps(self):
        """`apps/` was the missing root, and it is asserted BY NAME.

        Adding a root is a one-line change that is just as easy to lose
        again, and losing it is silent -- the tree simply stops being looked
        at. So each root gets its own orphan and each has to be reported.
        """
        locations = {
            "tests": "tests/unit/t_a.nim",
            "libs": "libs/some_lib/tests/t_b.nim",
            "tools": "tools/some-tool/tests/test_c.nim",
            "recipes": "recipes/packages/source/pkg/test_d.nim",
            "recipes-outside-packages-source": (
                "recipes/sandbox-tools/test_e.nim"
            ),
            "apps": "apps/some-app/tests/t_f.nim",
        }
        root = self.scratch()
        self.write_tree(root, declared=[], present=sorted(locations.values()))
        drift = inventory.declared_source_drift(root)
        for label, source in locations.items():
            with self.subTest(root=label):
                self.assertIn(source, drift["undeclared"])

    def test_a_module_that_merely_starts_with_test_is_not_a_test(self):
        """`libs/<lib>/src/.../test_*.nim` is a module, not a test case file.

        Two such modules exist in this repository. Reporting them would make
        the gate wrong on day one, and a gate that is wrong on day one gets
        an allowlist, which is where the next orphan hides.
        """
        root = self.scratch()
        self.write_tree(
            root,
            declared=[],
            present=[
                "libs/ct_test_interface/src/ct_test_interface/test_ext.nim",
                "tests/fixtures/packaging/thing/tests/t_fixture.nim",
            ],
        )
        drift = inventory.declared_source_drift(root)
        self.assertTrue(drift["clean"], drift)
        self.assertEqual(drift["candidateCount"], 0)

    def test_a_walk_that_reaches_nothing_fails_instead_of_passing(self):
        """NON-VACUITY. An empty result must not read as "no orphans".

        This is the failure the gate is most likely to have and least likely
        to notice: a root renamed, a case difference between a developer's
        filesystem and the CI runner's, a prune that swallowed the tree. The
        undeclared list would be empty and the gate would exit 0 with an
        answer it never computed. So a declared source the walk's own rule
        says it should have seen, and did not, is itself a failure.
        """
        root = self.scratch()
        self.write_tree(
            root,
            declared=["tests/unit/t_enrolled.nim"],
            present=[],  # declared, but NOT on disk -- an unreachable walk
        )
        drift = inventory.declared_source_drift(root)
        self.assertFalse(drift["clean"])
        self.assertEqual(drift["unreachable"], ["tests/unit/t_enrolled.nim"])
        self.assertEqual(drift["undeclared"], [])
        self.assertIn(
            "The walk is broken",
            inventory.format_declared_source_drift(drift),
        )

    def test_a_bundle_member_is_declared_by_its_bundle(self):
        """A source folded into a pure-unit bundle is not an orphan.

        Its cases are carried by the bundle's own TestSpec; emitting it
        separately would double-count it. Sixty-seven sources are in this
        state in the real tree, so getting this wrong would bury the two real
        orphans under sixty-seven false ones.
        """
        root = self.scratch()
        member = "libs/some_lib/tests/t_member.nim"
        bundle = "tests/bundles/bundle_some_lib_pure_unit.nim"
        self.write_tree(root, declared=[bundle], present=[member])
        (root / bundle).parent.mkdir(parents=True, exist_ok=True)
        (root / bundle).write_text(
            '# AUTO-GENERATED\nimport "../../libs/some_lib/tests/t_member"\n',
            encoding="utf-8",
        )
        self.assertEqual(
            inventory.bundled_test_sources(
                root, inventory.parse_repro_tests(root)[0]
            ),
            [member],
        )
        drift = inventory.declared_source_drift(root)
        self.assertTrue(drift["clean"], drift)
        self.assertEqual(drift["bundledCount"], 1)

    def test_the_real_tree_is_clean(self):
        """The repository itself, which is the claim being made by landing it."""
        drift = inventory.declared_source_drift(REPO_ROOT)
        self.assertTrue(
            drift["clean"], inventory.format_declared_source_drift(drift)
        )
        # Non-vacuity for THIS case: a walk that found nothing would also be
        # "clean" if the guard above were removed, so pin the magnitude too.
        self.assertGreater(drift["candidateCount"], 1000)

    def test_the_push_gate_runs_it(self):
        """Wiring, asserted at the call site rather than assumed.

        A check nothing invokes is not a gate. `check_suite_case_counts.sh`
        is what flake.nix's pre-push hook, the CI lint job and `just lint`
        all run.
        """
        text = (REPO_ROOT / "scripts" / "check_suite_case_counts.sh").read_text(
            encoding="utf-8"
        )
        self.assertIn("--check-declared-sources", text)
        self.assertIn("sources_status", text)

    def test_an_unreferenced_shell_script_not_on_baseline_is_reported(self):
        """Shell test scripts under tests/ must be referenced or on the baseline."""
        root = self.scratch()
        self.write_tree(
            root,
            declared=["tests/unit/t_enrolled.nim"],
            present=["tests/unit/t_enrolled.nim"],
        )
        baseline_file = root / "scripts" / "uninvoked-shell-tests-baseline.txt"
        baseline_file.parent.mkdir(parents=True, exist_ok=True)
        baseline_file.write_text("# baseline\n", encoding="utf-8")

        orphan_shell = root / "tests" / "unit" / "t_unreferenced_shell_gate.sh"
        orphan_shell.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")

        drift = inventory.declared_source_drift(root)
        self.assertFalse(drift["clean"])
        self.assertIn("tests/unit/t_unreferenced_shell_gate.sh", drift.get("undeclared", []))
        self.assertIn(
            "tests/unit/t_unreferenced_shell_gate.sh",
            inventory.format_declared_source_drift(drift),
        )

    def test_an_unreferenced_shell_script_on_baseline_is_accepted(self):
        """An unreferenced shell script recorded in the baseline is accepted debt."""
        root = self.scratch()
        self.write_tree(
            root,
            declared=["tests/unit/t_enrolled.nim"],
            present=["tests/unit/t_enrolled.nim"],
        )
        baseline_file = root / "scripts" / "uninvoked-shell-tests-baseline.txt"
        baseline_file.parent.mkdir(parents=True, exist_ok=True)
        baseline_file.write_text(
            "# baseline\ntests/unit/t_debt_shell_gate.sh\n", encoding="utf-8"
        )

        debt_shell = root / "tests" / "unit" / "t_debt_shell_gate.sh"
        debt_shell.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")

        drift = inventory.declared_source_drift(root)
        self.assertTrue(drift["clean"], drift)
        self.assertEqual(drift.get("shellBaselineCount"), 1)
        self.assertEqual(drift.get("shellCandidateCount"), 1)
        self.assertEqual(drift.get("shellReferencedCount"), 0)

    def test_a_referenced_shell_script_is_accepted_without_baseline(self):
        """A shell script referenced by Justfile/scripts/tests/repro_tests is accepted."""
        root = self.scratch()
        self.write_tree(
            root,
            declared=["tests/unit/t_enrolled.nim"],
            present=["tests/unit/t_enrolled.nim"],
        )
        baseline_file = root / "scripts" / "uninvoked-shell-tests-baseline.txt"
        baseline_file.parent.mkdir(parents=True, exist_ok=True)
        baseline_file.write_text("# baseline\n", encoding="utf-8")

        ref_shell = root / "tests" / "unit" / "t_invoked_shell_gate.sh"
        ref_shell.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")

        justfile = root / "Justfile"
        justfile.write_text("test:\n  bash tests/unit/t_invoked_shell_gate.sh\n", encoding="utf-8")

        drift = inventory.declared_source_drift(root)
        self.assertTrue(drift["clean"], drift)
        self.assertEqual(drift.get("shellReferencedCount"), 1)
        self.assertEqual(drift.get("shellBaselineCount"), 0)

    def test_missing_uninvoked_shell_tests_baseline_fails_when_shell_tests_present(self):
        """When shell test scripts exist, missing baseline is a fatal failure."""
        root = self.scratch()
        self.write_tree(
            root,
            declared=["tests/unit/t_enrolled.nim"],
            present=["tests/unit/t_enrolled.nim"],
        )
        shell_script = root / "tests" / "unit" / "t_some_shell_gate.sh"
        shell_script.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")

        drift = inventory.declared_source_drift(root)
        self.assertFalse(drift["clean"])
        self.assertTrue(drift.get("shellBaselineMissing"))
        self.assertIn(
            "uninvoked-shell-tests-baseline.txt",
            inventory.format_declared_source_drift(drift),
        )




class ShapeParityGateTests(unittest.TestCase):
    """One rule, two implementations, agreement by measurement.

    `_is_test_shaped_source` in `scripts/reprobuild_suite_inventory.py` and
    `isTestShapedSource` in `scripts/generate_test_edges.nim` decide the same
    question in two languages. Nothing about writing the same words twice
    makes them stay the same words, and while they disagree one of two things
    is true, both bad: the undeclared-source gate names an orphan that
    regenerating cannot enrol -- a gate demanding a fix the contributor cannot
    perform -- or a test is built and run that the gate never audits.

    They agreed on the tree as it stood and on nothing else.
    `tests/unit/test_foo.nim` and `libs/<name>/<sub>/tests/t_foo.nim` were both
    accepted here and refused there; neither existed, and nothing stopped one
    being added.

    Every case below is negative-first: each asserts something that is FALSE
    when the machinery is broken in the specific way the case names.
    """

    def test_the_corpus_is_a_real_product_of_its_four_lists(self):
        """A corpus that silently shrank would silently compare less.

        The check's whole strength is the SET it compares, so the set is
        pinned to its own construction rather than to a number: it is the
        cartesian product of the four lists, with no duplicates.
        """
        corpus = inventory.shape_parity_corpus()
        expected = (
            len(inventory.SHAPE_CORPUS_ROOTS)
            * len(inventory.SHAPE_CORPUS_MIDDLES)
            * len(inventory.SHAPE_CORPUS_STEMS)
            * len(inventory.SHAPE_CORPUS_EXTS)
        )
        self.assertEqual(len(corpus), expected)
        self.assertEqual(len(set(corpus)), expected, "the corpus has duplicates")

    def test_the_corpus_exercises_both_answers_on_every_axis(self):
        """A corpus every row of which answers the same way compares nothing.

        This is the vacuity that would make the whole check green and
        worthless, so it is asserted directly rather than inferred from the
        gate passing.
        """
        corpus = inventory.shape_parity_corpus()
        accepted = [r for r in corpus if inventory.gate_accepts_source(r)]
        refused = [r for r in corpus if not inventory.gate_accepts_source(r)]
        self.assertTrue(accepted, "no corpus row is accepted")
        self.assertTrue(refused, "no corpus row is refused")
        # And the axes the two rules actually diverged on are present. A
        # tautological membership assertion here would be exactly the vacuity
        # this case exists to rule out, so each is a real search of `accepted`
        # or `refused`.
        self.assertTrue(
            any(r.endswith("/test_x.nim") and r.startswith("tests/") for r in accepted),
            "the `tests/` + `test_` stem shape is not exercised",
        )
        self.assertTrue(
            any("/src/tests/" in r and r.endswith("/t_x.nim") for r in accepted),
            "a tests directory below src/ is not exercised",
        )
        self.assertTrue(
            any(r.startswith("tests/fixtures/") for r in refused),
            "the shared fixture skip prefix is not exercised",
        )

    def test_the_recorded_artifact_agrees_with_this_files_rule(self):
        """The gate itself, on the checked-in artifact."""
        drift = inventory.shape_parity_drift(REPO_ROOT)
        self.assertTrue(drift["clean"], inventory.format_shape_parity_drift(drift))
        self.assertFalse(drift["degenerate"])

    def test_a_disagreement_is_reported_and_named(self):
        """Negative control: the check can fail, and says which path.

        Written against a fabricated artifact rather than the real one so the
        assertion does not depend on ever breaking the tree.
        """
        root = Path(tempfile.mkdtemp(prefix="shape-parity-"))
        self.addCleanup(shutil.rmtree, root, ignore_errors=True)
        target = root / inventory.SHAPE_PARITY_PATH
        target.parent.mkdir(parents=True, exist_ok=True)
        rows = []
        flipped = None
        for rel in inventory.shape_parity_corpus():
            verdict = "ACCEPT" if inventory.gate_accepts_source(rel) else "REJECT"
            if flipped is None and verdict == "ACCEPT":
                flipped = rel
                verdict = "REJECT"
            rows.append(f"{rel}\t{verdict}")
        target.write_text("\n".join(rows) + "\n", encoding="utf-8")

        drift = inventory.shape_parity_drift(root)
        self.assertFalse(drift["clean"])
        self.assertEqual(len(drift["disagreements"]), 1)
        self.assertEqual(drift["disagreements"][0][0], flipped)
        self.assertIn(flipped, inventory.format_shape_parity_drift(drift))

    def test_a_drifted_corpus_says_it_proves_nothing(self):
        """Negative control, and the one that matters most.

        If the two sides stop describing the same corpus, the rows being
        compared are not the rows either side thinks it is classifying. That
        must read as "this run proves nothing", never as agreement -- the
        exact failure a sibling gate was rewritten to avoid.
        """
        root = Path(tempfile.mkdtemp(prefix="shape-parity-"))
        self.addCleanup(shutil.rmtree, root, ignore_errors=True)
        target = root / inventory.SHAPE_PARITY_PATH
        target.parent.mkdir(parents=True, exist_ok=True)
        corpus = inventory.shape_parity_corpus()
        rows = [
            f"{rel}\t{'ACCEPT' if inventory.gate_accepts_source(rel) else 'REJECT'}"
            for rel in corpus[:-1]
        ]
        target.write_text("\n".join(rows) + "\n", encoding="utf-8")

        drift = inventory.shape_parity_drift(root)
        self.assertFalse(drift["clean"])
        self.assertEqual(drift["corpusOnlyHere"], [corpus[-1]])
        self.assertIn("proves nothing", inventory.format_shape_parity_drift(drift))

    def test_a_degenerate_corpus_is_a_failure_not_a_pass(self):
        """Negative control: uniform verdicts compare nothing.

        An artifact that says ACCEPT for every row would produce zero
        disagreements against a gate that also accepted everything. That is a
        green off a comparison that was never made, so it is refused.
        """
        root = Path(tempfile.mkdtemp(prefix="shape-parity-"))
        self.addCleanup(shutil.rmtree, root, ignore_errors=True)
        target = root / inventory.SHAPE_PARITY_PATH
        target.parent.mkdir(parents=True, exist_ok=True)
        corpus = inventory.shape_parity_corpus()
        target.write_text(
            "\n".join(f"{rel}\tACCEPT" for rel in corpus) + "\n", encoding="utf-8"
        )
        with mock.patch.object(inventory, "gate_accepts_source", return_value=True):
            drift = inventory.shape_parity_drift(root)
        self.assertFalse(drift["clean"])
        self.assertTrue(drift["degenerate"])
        self.assertEqual(drift["disagreements"], [])
        self.assertIn("degenerate", inventory.format_shape_parity_drift(drift))

    def test_a_missing_artifact_is_fatal_rather_than_skipped(self):
        """Negative control: an absent input must not report green.

        A check that passes when the artifact it guards is absent proves
        nothing, and is how a stale baseline reaches a branch.
        """
        root = Path(tempfile.mkdtemp(prefix="shape-parity-"))
        self.addCleanup(shutil.rmtree, root, ignore_errors=True)
        drift = inventory.shape_parity_drift(root)
        self.assertFalse(drift["clean"])
        self.assertTrue(drift["missing"])
        self.assertIn("not found", inventory.format_shape_parity_drift(drift))

    def test_the_generator_no_longer_carries_a_narrower_shape_rule(self):
        """The structural half of the fix, asserted in the generator's source.

        The five per-root accept predicates are what the gate could be wider
        than. With them gone there is no narrower rule left for the two to
        disagree about, and this case pins that: if someone reintroduces one,
        the corpus may or may not happen to contain a path that exposes it,
        but this fails immediately.
        """
        text = (REPO_ROOT / "scripts" / "generate_test_edges.nim").read_text(
            encoding="utf-8"
        )
        for gone in (
            "proc acceptTestsTree",
            "proc acceptLibsTree",
            "proc acceptToolsTree",
            "proc acceptRecipesTree",
            "proc acceptAppsTree",
        ):
            self.assertNotIn(gone, text, f"{gone} is back; the rules can diverge again")
        self.assertIn("proc isTestShapedSource", text)
        self.assertIn("proc walkAcceptsSource", text)
        # The roots the two sides walk must be the same roots.
        for root in inventory.DECLARED_SOURCE_ROOTS:
            self.assertIn(f'"{root}"', text)

    def test_the_push_gate_runs_it(self):
        """Wiring, asserted at the call site rather than assumed.

        A check nothing invokes is not a gate.
        """
        text = (REPO_ROOT / "scripts" / "check_suite_case_counts.sh").read_text(
            encoding="utf-8"
        )
        self.assertIn("--check-shape-parity", text)
        self.assertIn("parity_status", text)
        justfile = (REPO_ROOT / "Justfile").read_text(encoding="utf-8")
        self.assertIn("--check-shape-parity", justfile)


class PythonImportScanTests(unittest.TestCase):
    """The purity import scan reads a Python source's code, not its prose.

    The defect: the scan ran the Nim import regex over
    the raw text of a Python test, so a docstring line that began with
    "from " was recorded as a module the file imports, and rewording that
    prose moved the tracked inventory artifact.

    No mocks: each case writes a real source into a temporary repository
    root and runs the real `pure_unit_verdict` over it.
    """

    SOURCE = "tests/unit/test_prose_probe.py"

    def verdict(self, text):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            path = root / self.SOURCE
            path.parent.mkdir(parents=True)
            path.write_text(text, encoding="utf-8")
            spec = inventory.TestSpec(
                source=self.SOURCE,
                binary="",
                defines=[],
                requires_repro_binary=False,
                target_os="soAny",
                language="python",
            )
            return inventory.pure_unit_verdict(root, spec, text)

    # The docstring line the issue observed, verbatim, plus the other places
    # prose lives in a Python file: an assigned string constant (the second
    # recorded instance, tests/unit/test_test_group_fallback.py) and a comment.
    PROSE = (
        '"""Regenerate the suite artifacts.\n'
        "\n"
        "The fixture is built\n"
        "from a hand-built discovery response that reports exactly the inventory's\n"
        "import surface, and nothing else.\n"
        '"""\n'
        "\n"
        "import importlib.util\n"
        "import unittest\n"
        "\n"
        "HELP = '''\n"
        "from this repository per case (CPU-hours on the shared host)\n"
        "'''\n"
        "# from a comment that also reads like an import\n"
    )

    def test_a_docstring_line_starting_with_from_is_not_an_import(self):
        pure, reason = self.verdict(self.PROSE)
        self.assertFalse(pure)
        self.assertNotIn("hand-built discovery response", reason)
        self.assertNotIn("this repository per case", reason)
        self.assertNotIn("a comment", reason)
        # The reason names the first module the file really imports.
        self.assertIn("imports `importlib.util`", reason)

    def test_rewording_a_docstring_does_not_move_the_recorded_reason(self):
        reworded = self.PROSE.replace(
            "from a hand-built discovery response",
            "out of a hand-built discovery response",
        ).replace("from this repository", "out of this repository")
        self.assertEqual(self.verdict(self.PROSE), self.verdict(reworded))

    def test_real_python_import_forms_are_all_still_read(self):
        # Every form the regex scan recognised, including an import nested in
        # a function body, stays visible to the scan.
        cases = {
            "import pathlib\n": "pathlib",
            "import os, pathlib\n": "pathlib",
            "import pathlib as p\n": "pathlib",
            "from __future__ import annotations\n": "__future__",
            "from importlib import machinery\n": "importlib",
            "def f():\n    import hashlib\n": "hashlib",
        }
        for text, module in cases.items():
            with self.subTest(text=text):
                pure, reason = self.verdict(text)
                self.assertFalse(pure)
                self.assertIn(f"imports `{module}`", reason)
        # A relative import is in-package and is skipped, as before, so a
        # source whose other imports are all allowed stays pure.
        pure, reason = self.verdict("from . import sibling\nimport json\n")
        self.assertTrue(pure, reason)

    def test_a_source_that_does_not_parse_is_refused_not_scanned_as_text(self):
        pure, reason = self.verdict("import json\ndef broken(:\n")
        self.assertFalse(pure)
        self.assertIn("cannot be parsed as Python", reason)

    def test_the_verdict_does_not_depend_on_the_warnings_filter(self):
        # `"\d"` is an invalid escape: `ast.parse` warns about it, and with
        # warnings promoted to errors the warning becomes a SyntaxError. The
        # recorded verdict must be the same however the interpreter was run.
        text = "PATTERN = '\\d+'\nimport pathlib\n"
        with warnings.catch_warnings():
            warnings.simplefilter("error")
            strict = self.verdict(text)
        with warnings.catch_warnings(record=True) as seen:
            warnings.simplefilter("always")
            lenient = self.verdict(text)
        self.assertEqual(strict, lenient)
        self.assertIn("imports `pathlib`", strict[1])
        self.assertEqual(
            [w for w in seen if issubclass(w.category, SyntaxWarning)], []
        )


class RecordedEnvironmentTests(unittest.TestCase):
    """The recorded environment never carries a credential.

    Every document the inventory writes is written to be read by someone
    else: the inventory is committed, and the build-local detail and reports
    are what a measurement is shared with. `NIX_CONFIG` is how a forge
    credential reaches Nix (`access-tokens = github.com=<token>`), so the
    inventory records whether it is set and which settings it names, never
    a value.
    """

    SENTINEL = "mcl-fake-credential-a7d3e91c05b2"

    def assert_sentinel_absent(self, where, text):
        if isinstance(text, bytes):
            text = text.decode("utf-8", "replace")
        self.assertNotIn(
            self.SENTINEL, text, f"{where} carries a credential value"
        )

    def test_no_output_document_carries_a_credential_from_the_environment(self):
        token = self.SENTINEL
        nix_config = "\n".join(
            [
                "# CI credential for GitHub " + token + "-comment",
                "experimental-features = nix-command flakes",
                "access-tokens = github.com=" + token + "-nix-config",
                "!include /run/credentials/" + token + "-include.conf",
                "access-tokens github.com=" + token + "-malformed",
                # One setting to Nix, which ends a line only at `\n`.
                "access-tokens = github.com=x\r" + token + " = y",
                "",
            ]
        )

        def fake_run_logged_command(
            root, command, log_path, timeout_seconds, env=None
        ):
            self.assertEqual(env["NIX_CONFIG"], nix_config)
            return 0, False

        with tempfile.TemporaryDirectory(prefix="repro-m0-environment-") as tmp:
            root = Path(tmp) / "repo"
            root.mkdir()
            subprocess.run(["git", "init", "-q"], cwd=root, check=True)
            (root / "repro_tests.nim").write_text("", encoding="utf-8")
            # A `nix` that does what Nix does with a mangled configuration:
            # it warns on stderr, quoting part of it, and still prints its
            # version on stdout.
            fake_bin = Path(tmp) / "bin"
            fake_bin.mkdir()
            (fake_bin / "nix").write_text(
                "#!/bin/sh\n"
                "printf \"warning: unknown experimental feature '%s'\\n\" "
                "\"$NIX_CONFIG\" >&2\n"
                "echo 'nix (Nix) 2.99.0-fake'\n",
                encoding="utf-8",
            )
            (fake_bin / "nix").chmod(0o755)
            environment = {
                "NIX_CONFIG": nix_config,
                # A credential in a variable that should hold something
                # else: a checkout URL with a token where a path belongs, a
                # token where a count belongs.
                "RUNQUOTA_SRC": (
                    "https://x-access-token:" + token + "-path@github.com/o/r"
                ),
                "REPROBUILD_TEST_THREADS": token + "-count",
            }
            # A run recorded with the values copied verbatim, the way the
            # script used to write them. Regeneration carries earlier runs
            # forward, so this one is written out again too.
            json_path = root / inventory.DEFAULT_JSON
            json_path.parent.mkdir(parents=True)
            json_path.write_text(
                json.dumps(
                    {
                        "timing": {
                            "sourceFingerprint": inventory.source_fingerprint(root),
                            "runs": [
                                {
                                    "label": "continuation",
                                    "command": "bash scripts/run_tests.sh",
                                    "attemptIndex": 1,
                                    "attemptKind": "continuation",
                                    "exitCode": 0,
                                    "timedOut": False,
                                    "elapsedMs": 1000,
                                    "log": "bench-results/continuation.log",
                                    "summaryJson": None,
                                    "environment": dict(environment),
                                }
                            ],
                        }
                    }
                ),
                encoding="utf-8",
            )

            stdout = io.StringIO()
            with (
                mock.patch.dict(
                    os.environ,
                    {
                        **environment,
                        "PATH": str(fake_bin) + os.pathsep + os.environ.get("PATH", ""),
                    },
                ),
                mock.patch.object(
                    inventory,
                    "run_logged_command",
                    side_effect=fake_run_logged_command,
                ),
                contextlib.redirect_stdout(stdout),
            ):
                status = inventory.main(
                    [
                        "--repo-root",
                        str(root),
                        "--run-suite",
                        "--no-catalog",
                        "--warm-runs",
                        "1",
                    ]
                )
            self.assertEqual(status, 0)
            self.assert_sentinel_absent("standard output", stdout.getvalue())

            written = sorted(
                path
                for path in root.rglob("*")
                if path.is_file() and ".git" not in path.relative_to(root).parts
            )
            self.assertIn(json_path, written)
            self.assertIn(root / inventory.DEFAULT_CASE_CATALOG, written)
            self.assertIn(root / inventory.DEFAULT_REPORT, written)
            self.assertIn(root / inventory.DEFAULT_ENVIRONMENT_REPORT, written)
            for path in written:
                with self.subTest(document=path.relative_to(root).as_posix()):
                    self.assert_sentinel_absent(
                        path.relative_to(root).as_posix(), path.read_bytes()
                    )

            # Not vacuous: the variables are still recorded, as set, with
            # the names of the Nix settings.
            expected_nix_config = {
                "set": True,
                "settingNames": [
                    "!include",
                    "access-tokens",
                    "experimental-features",
                ],
            }
            tracked = json.loads(json_path.read_text(encoding="utf-8"))
            runs = tracked["timing"]["runs"]
            self.assertEqual(len(runs), 3)
            for run in runs:
                with self.subTest(run=run["label"]):
                    self.assertEqual(
                        run["environment"]["NIX_CONFIG"], expected_nix_config
                    )
                    self.assertTrue(run["environment"]["RUNQUOTA_SRC"]["set"])
                    self.assertTrue(
                        run["environment"]["REPROBUILD_TEST_THREADS"]["set"]
                    )
            detail = json.loads(
                (root / inventory.DEFAULT_CASE_CATALOG).read_text(encoding="utf-8")
            )
            self.assertEqual(
                detail["runtime"]["environment"]["NIX_CONFIG"],
                expected_nix_config,
            )
            # The fake `nix` above is the one that ran, and only its version
            # line was kept.
            self.assertEqual(
                detail["runtime"]["tools"]["nix"], "nix (Nix) 2.99.0-fake"
            )
            self.assertIn(
                "settings: !include, access-tokens, experimental-features",
                (root / inventory.DEFAULT_ENVIRONMENT_REPORT).read_text(
                    encoding="utf-8"
                ),
            )

    def test_every_tracked_variable_records_only_a_value_of_its_kind(self):
        """A value is copied only when it has its variable's declared shape.

        Every tracked variable is set to a credential where its own kind of
        value belongs, and must come back as set with the value left out.
        Values of the right shape are what a reader of the measurement
        needs, and are recorded as they are.
        """
        token = self.SENTINEL
        wrong_shape = {
            "count": [token, "4 " + token],
            "flag": [token],
            "path": [
                "https://x-access-token:" + token + "@github.com/o/r",
                "//" + token + "@github.com/o/r",
                "/x access-tokens = github.com=" + token,
                "relative/" + token,
                "/tmp/x\n" + token,
            ],
            "nix-settings": [
                "access-tokens = github.com=" + token,
                # One setting to Nix, which ends a line only at `\n`:
                # splitting at `\r` would make the token a setting name.
                "access-tokens = github.com=x\r" + token + " = y",
            ],
        }
        right_shape = {
            "count": ["4", "0", ""],
            "flag": ["1", "true", ""],
            "path": [
                "/nix/store/0123456789abcdfghijklmnpqrsvwxyz-src",
                "/Users/Jane Doe/Dropbox (Personal)/runquota",
                "C:\\Users\\RUNNER~1\\AppData\\Local\\Temp",
                "C:/msys64/tmp",
                "~/src/runquota",
                "",
            ],
        }
        kinds = set(inventory.TRACKED_ENVIRONMENT.values())
        self.assertEqual(kinds, set(wrong_shape))
        self.assertEqual(kinds - {"nix-settings"}, set(right_shape))

        for name, kind in inventory.TRACKED_ENVIRONMENT.items():
            for value in wrong_shape[kind]:
                with self.subTest(variable=name, value=value):
                    recorded = inventory.recorded_environment({name: value})
                    self.assert_sentinel_absent(name, json.dumps(recorded))
                    if kind == "nix-settings":
                        self.assertEqual(
                            recorded[name],
                            {"set": True, "settingNames": ["access-tokens"]},
                        )
                    else:
                        self.assertEqual(
                            recorded[name],
                            {"set": True, "valueWithheld": f"not a {kind}"},
                        )
            for value in right_shape.get(kind, []):
                with self.subTest(variable=name, value=value):
                    self.assertEqual(
                        inventory.recorded_environment({name: value}),
                        {name: value},
                    )

        environment = {
            name: wrong_shape[kind][0]
            for name, kind in inventory.TRACKED_ENVIRONMENT.items()
        }
        metadata = inventory.runtime_metadata(environment)
        self.assert_sentinel_absent(
            "runtime_metadata", json.dumps(metadata, sort_keys=True)
        )
        self.assertEqual(
            set(metadata["environment"]), set(inventory.TRACKED_ENVIRONMENT)
        )

        # Reading a record back (a run carried forward) changes nothing,
        # the `include` directives included.
        mixed = inventory.recorded_environment(
            {
                "NIX_CONFIG": (
                    "include /etc/nix/extra.conf\n"
                    "!include /run/nix/tokens.conf\n"
                    "substituters = https://cache.nixos.org\n"
                ),
                "TMPDIR": "/Users/Jane Doe/tmp",
                "REPROBUILD_TEST_THREADS": "4",
                "REPROBUILD_BENCH_LIVE": "",
                "RUNQUOTA_SRC": "relative/" + token,
            }
        )
        self.assertEqual(
            mixed["NIX_CONFIG"]["settingNames"],
            ["!include", "include", "substituters"],
        )
        for record in (metadata["environment"], mixed):
            self.assertEqual(inventory.recorded_environment(record), record)



def json_items(value):
    """Every (key, value) pair of a JSON tree."""
    if isinstance(value, dict):
        for key, item in value.items():
            yield key, item
            yield from json_items(item)
    elif isinstance(value, list):
        for item in value:
            yield from json_items(item)


class CapturedOutputTests(unittest.TestCase):
    """A case's captured output never reaches a tracked document.

    For a case that did not pass, the runner records the text the case
    produced: its merged stdout, the runner's diagnosis, and the result
    document's checkpoints, exception, harness error and status
    disagreement. A test prints what it is given, and Nix, warned about a
    malformed NIX_CONFIG line, prints the line back with its access token.
    The inventory and the baseline report are committed, so they name that
    text by digest and a fixed category; the text goes to the build-local
    case catalog only.
    """

    SENTINEL = "mcl-fake-credential-5c41e0b7d9a2"

    def case(self, name, status, **fields):
        return {
            "source": "tests/unit/t_alpha.nim",
            "binary": "build/test-bin/t_alpha",
            "binary_stem": "t_alpha",
            "protocol_aware": True,
            "name": name,
            "suite": "alpha",
            "qualified_name": "alpha::" + name,
            "run_name": "alpha::" + name,
            "status": status,
            "duration_ms": 10,
            "result_file": "test-logs/results/alpha-" + name.replace(" ", "-") + ".json",
            **fields,
        }

    def runner_document(self):
        token = self.SENTINEL
        malformed = "access-tokens github.com=" + token
        return {
            "summary": {
                "total": 6,
                "passed": 1,
                "failed": 3,
                "skipped": 1,
                "harness_errors": 1,
                "status_disagreements": 1,
            },
            "tests": [
                self.case("passes", "PASS"),
                self.case(
                    "asserts",
                    "FAIL",
                    duration_ms=25_000,
                    checkpoint_count=2,
                    checkpoints=[
                        "t_alpha.nim(9, 12): Check failed: config == expected",
                        "config was " + malformed + "-checkpoint",
                    ],
                    exception="ValueError: unexpected setting " + token + "-exception",
                    stdout="warning: unknown setting '" + malformed + "-stdout'\n",
                ),
                self.case(
                    "hangs",
                    "FAIL",
                    runner_diagnosis=(
                        "repro_test_runner: this case was killed on its own deadline.\n"
                        "  kill reason: IDLE TIMEOUT after 300s without output; SIGKILLed\n"
                        "  last line: " + token + "-diagnosis\n"
                    ),
                    stdout="progress " + token + "-timeout-stdout\n",
                ),
                self.case(
                    "never started",
                    "ERROR",
                    harness_error="spawn failed: NIX_CONFIG holds " + token + "-harness",
                ),
                self.case(
                    "disagrees",
                    "FAIL",
                    status_disagreement="exit 0 but the document says FAIL: " + token,
                    stdout="repro_test_runner: protocol disagreement: " + token + "\n",
                ),
                self.case("skips", "SKIP", skip_reason="needs " + token + "-skip"),
            ],
        }

    def assert_sentinel_absent(self, where, text):
        if isinstance(text, bytes):
            text = text.decode("utf-8", "replace")
        self.assertNotIn(self.SENTINEL, text, f"{where} carries captured output")

    def test_failing_case_output_reaches_only_build_local_documents(self):
        token = self.SENTINEL
        document = self.runner_document()
        raw = {case["name"]: case for case in document["tests"]}

        def fake_run_logged_command(root, command, log_path, timeout_seconds, env=None):
            logs = Path(root) / "test-logs"
            logs.mkdir(parents=True, exist_ok=True)
            (logs / "parallel-run.json").write_text(json.dumps(document), encoding="utf-8")
            log_path.write_text(
                "[FAIL] alpha::asserts (protocol) (25000ms)\n" + raw["asserts"]["stdout"],
                encoding="utf-8",
            )
            return 1, False

        with tempfile.TemporaryDirectory(prefix="repro-m0-captured-") as tmp:
            root = Path(tmp)
            subprocess.run(["git", "init", "-q"], cwd=root, check=True)
            (root / "repro_tests.nim").write_text("", encoding="utf-8")
            # A run an earlier version of the script recorded with a failing
            # case's output copied in. Regeneration carries earlier runs
            # forward, so it is written out again too.
            json_path = root / inventory.DEFAULT_JSON
            json_path.parent.mkdir(parents=True)
            json_path.write_text(
                json.dumps(
                    {
                        "timing": {
                            "sourceFingerprint": inventory.source_fingerprint(root),
                            "runs": [
                                {
                                    "label": "continuation",
                                    "command": "bash scripts/run_tests.sh",
                                    "attemptIndex": 1,
                                    "attemptKind": "continuation",
                                    "exitCode": 1,
                                    "timedOut": False,
                                    "elapsedMs": 1000,
                                    "log": "bench-results/continuation.log",
                                    "summaryJson": None,
                                    "runnerSummary": {
                                        "summary": {"total": 1, "failed": 1},
                                        "failedTests": [dict(raw["asserts"])],
                                    },
                                }
                            ],
                        }
                    }
                ),
                encoding="utf-8",
            )

            stdout = io.StringIO()
            with (
                mock.patch.object(
                    inventory, "run_logged_command", side_effect=fake_run_logged_command
                ),
                contextlib.redirect_stdout(stdout),
            ):
                status = inventory.main(
                    ["--repo-root", str(root), "--run-suite", "--no-catalog", "--warm-runs", "0"]
                )
            # The run failed, and every document was still written.
            self.assertEqual(status, 1)
            self.assert_sentinel_absent("standard output", stdout.getvalue())

            report_path = root / inventory.DEFAULT_REPORT
            detail_path = root / inventory.DEFAULT_CASE_CATALOG
            for tracked_path in (json_path, report_path):
                with self.subTest(tracked=tracked_path.relative_to(root).as_posix()):
                    self.assert_sentinel_absent(
                        tracked_path.relative_to(root).as_posix(), tracked_path.read_bytes()
                    )
                    self.assertEqual(
                        inventory.scan_report_path(tracked_path), []
                    )
            tracked = json.loads(json_path.read_text(encoding="utf-8"))
            # A captured field's name survives only as the key of its digest.
            captured_values = [
                value
                for key, value in json_items(tracked)
                if key in inventory.CAPTURED_OUTPUT_FIELDS
            ]
            self.assertTrue(captured_values)
            for value in captured_values:
                self.assertTrue(inventory.is_digest_record(value), value)

            # Not vacuous: each case is still there, by name, with a fixed
            # category and the digest of every field it produced.
            latest = tracked["runnerSummaries"][-1]
            by_name = {
                record["name"]: record
                for key in inventory.RUNNER_RECORD_LISTS
                for record in latest.get(key, [])
            }
            expected = {
                "asserts": ("assertion", {"checkpoints", "exception", "stdout"}),
                "hangs": ("timeout", {"runner_diagnosis", "stdout"}),
                "never started": ("harness-error", {"harness_error"}),
                "disagrees": ("status-disagreement", {"status_disagreement", "stdout"}),
                "skips": (None, {"skip_reason"}),
                "passes": (None, set()),
            }
            self.assertEqual(set(by_name), set(expected))
            for name, (category, fields) in expected.items():
                with self.subTest(case=name):
                    record = by_name[name]
                    self.assertEqual(record.get("failureCategory"), category)
                    self.assertEqual(set(record.get("capturedOutput", {})), fields)
                    for field in fields:
                        self.assertEqual(
                            record["capturedOutput"][field],
                            inventory.captured_output_digest(raw[name][field]),
                        )
            stdout_digest = hashlib.sha256(raw["asserts"]["stdout"].encode("utf-8")).hexdigest()
            self.assertEqual(
                by_name["asserts"]["capturedOutput"]["stdout"]["sha256"], stdout_digest
            )
            carried = tracked["timing"]["runs"][0]["runnerSummary"]["failedTests"][0]
            self.assertEqual(carried["failureCategory"], "assertion")
            self.assertEqual(carried["capturedOutput"]["stdout"]["sha256"], stdout_digest)

            report = report_path.read_text(encoding="utf-8")
            self.assertIn("| alpha::asserts | t_alpha |", report)
            self.assertIn("| FAIL | assertion |", report)
            self.assertIn("| FAIL | timeout |", report)
            self.assertIn("| ERROR | harness-error |", report)
            self.assertIn("stdout: ", report)
            self.assertIn(stdout_digest[:16], report)
            self.assertIn(inventory.DEFAULT_CASE_CATALOG.as_posix(), report)

            # The text is kept, in the build-local case catalog and in the
            # runner summary copy, both untracked.
            detail = json.loads(detail_path.read_text(encoding="utf-8"))
            entries = {
                (entry["run"], entry["qualified_name"]): entry
                for entry in detail["capturedOutput"]
            }
            entry = entries[("continuation", "alpha::asserts")]
            self.assertEqual(entry["output"]["stdout"], raw["asserts"]["stdout"])
            self.assertEqual(entry["digest"]["stdout"]["sha256"], stdout_digest)
            self.assertIn(token, detail_path.read_text(encoding="utf-8"))
            copies = list((root / inventory.GENERATED_RESULTS_DIR).glob("*-parallel-run.json"))
            self.assertTrue(copies)
            self.assertIn(token, copies[0].read_text(encoding="utf-8"))
            # ...and both places are git-ignored in this repository.
            for local in (
                inventory.DEFAULT_CASE_CATALOG,
                inventory.GENERATED_RESULTS_DIR / "continuation-parallel-run.json",
            ):
                with self.subTest(ignored=local.as_posix()):
                    ignored = subprocess.run(
                        ["git", "-C", str(REPO_ROOT), "check-ignore", "-q", local.as_posix()],
                        check=False,
                    )
                    self.assertEqual(ignored.returncode, 0)

    def test_reduction_is_idempotent_and_never_copies_an_unlisted_field(self):
        token = self.SENTINEL
        for case in self.runner_document()["tests"] + [
            # A field the runner might add later is reduced, not copied.
            self.case("future", "FAIL", stdout_tail="tail " + token, exit_detail={"text": token}),
        ]:
            with self.subTest(case=case["name"]):
                once = inventory.tracked_runner_record(case)
                self.assertEqual(inventory.tracked_runner_record(once), once)
                self.assert_sentinel_absent(case["name"], json.dumps(once))
                self.assertLessEqual(
                    set(once),
                    inventory.TRACKED_RUNNER_RECORD_FIELDS | {"capturedOutput", "failureCategory"},
                )
                if case["status"] not in ("PASS", "SKIP"):
                    self.assertIn(once["failureCategory"], inventory.FAILURE_CATEGORIES)

    def test_failure_category_is_read_from_the_runners_fixed_text(self):
        token = self.SENTINEL
        cases = {
            "memory-limit": self.case(
                "m", "FAIL",
                runner_diagnosis=inventory.RUNNER_DEADLINE_DIAGNOSIS + ".\n  "
                + inventory.RUNNER_MEMORY_KILL_REASON + ": 9 > 8 bytes; SIGKILLed\n" + token,
            ),
            "cancelled": self.case("c", "ERROR", cancelled=True, runner_diagnosis=token),
            "no-result-document": self.case(
                "n", "FAIL", runner_diagnosis=inventory.RUNNER_NO_DOCUMENT_DIAGNOSIS + ".\n" + token
            ),
            "exception": self.case("e", "FAIL", exception=token),
            "unrecognized-status": self.case("u", "BANANA", stdout=token),
            "failed": self.case("f", "FAIL", stdout=token),
        }
        for category, case in cases.items():
            with self.subTest(category=category):
                self.assertEqual(inventory.failure_category(case), category)
                self.assertEqual(
                    inventory.tracked_runner_record(case)["failureCategory"], category
                )


class CatalogProbeOutputTests(unittest.TestCase):
    """What a test binary prints to a failed `--list-json` probe never
    reaches a tracked document.

    A binary that cannot enumerate its cases is quarantined, and its
    quarantine record is carried into the tracked inventory and the baseline
    report. The probe used to put the first line the binary printed into
    that record's `detail`, and the binary runs with the whole user
    environment, NIX_CONFIG included, so the line can hold anything it was
    given. The record now carries the probe's status, a fixed description
    and the digest of the line; the line goes to the build-local case
    catalog.
    """

    SENTINEL = "mcl-fake-credential-7a3e19c04b5d"
    SOURCE = "tests/unit/t_probe_output.nim"

    def write_probed_binary(self, path, script):
        """A stand-in test binary: a shell script carrying the protocol marker
        the probe looks for before it runs a binary."""
        path.parent.mkdir(parents=True, exist_ok=True)
        marker = inventory.CATALOG_PROTOCOL_MARKERS[0].decode("ascii")
        path.write_text(f"#!/bin/sh\n# {marker}\n{script}", encoding="utf-8")
        path.chmod(0o755)
        return path

    def make_tree(self, root, script):
        write_synthetic_test_tree(root, [self.SOURCE], [self.SOURCE])
        subprocess.run(["git", "init", "-q"], cwd=root, check=True)
        binary = self.write_probed_binary(
            root / "build" / "test-bin" / Path(self.SOURCE).stem, script
        )
        # Newer than its source, or the probe would rightly refuse it.
        newer = (root / self.SOURCE).stat().st_mtime + 60
        os.utime(binary, (newer, newer))
        return binary

    def run_main(self, root):
        stdout, stderr = io.StringIO(), io.StringIO()
        with (
            mock.patch.dict(inventory._CATALOG_INDEX_MEMO, {}, clear=True),
            contextlib.redirect_stdout(stdout),
            contextlib.redirect_stderr(stderr),
        ):
            status = inventory.main(["--repo-root", str(root), "--no-cache"])
        return status, stdout.getvalue(), stderr.getvalue()

    def test_a_quarantined_binarys_output_reaches_only_build_local_documents(self):
        # A shape no redaction rule knows -- no prefix, no credential-named
        # key, no `user:pass@` -- so only keeping the line out can pass.
        printed = "probe noise " + self.SENTINEL
        self.assertEqual(inventory.scan_credentials(printed), [])
        with tempfile.TemporaryDirectory(prefix="repro-m0-probe-output-") as tmp:
            root = Path(tmp)
            # Exit 0 with no catalog document on stdout: `unparseable-json`,
            # an intrinsic reason, so the source is quarantined rather than
            # the run aborted, and the record reaches the tracked documents.
            self.make_tree(
                root,
                'if [ "$1" = "--list-json" ]; then\n'
                f'  echo "{printed}"\n'
                "  exit 0\n"
                "fi\n"
                "exit 1\n",
            )
            status, stdout, _stderr = self.run_main(root)
            self.assertEqual(status, 0, _stderr)
            self.assertNotIn(self.SENTINEL, stdout)

            json_path = root / inventory.DEFAULT_JSON
            report_path = root / inventory.DEFAULT_REPORT
            detail_path = root / inventory.DEFAULT_CASE_CATALOG
            for tracked_path in (json_path, report_path):
                with self.subTest(tracked=tracked_path.relative_to(root).as_posix()):
                    self.assertNotIn(
                        self.SENTINEL.encode(), tracked_path.read_bytes(),
                        "a tracked document carries what the probed binary printed",
                    )
                    self.assertEqual(inventory.scan_report_path(tracked_path), [])

            digest = {
                "sha256": hashlib.sha256(printed.encode()).hexdigest(),
                "bytes": len(printed.encode()),
            }
            tracked = json.loads(json_path.read_text(encoding="utf-8"))
            [record] = tracked["catalogEnumeration"]["quarantine"]
            self.assertEqual(
                record,
                {
                    "source": self.SOURCE,
                    "binary": "build/test-bin/t_probe_output",
                    "reason": "unparseable-json",
                    "reasonDescription": inventory.QUARANTINE_REASON_DESCRIPTIONS[
                        "unparseable-json"
                    ],
                    "detail": inventory.PROBE_DETAIL_UNPARSEABLE,
                    "staticCaseCount": 1,
                    "capturedOutput": {"stdout": digest},
                },
            )
            report = report_path.read_text(encoding="utf-8")
            self.assertIn(
                f"| `{self.SOURCE}` | `unparseable-json` | 1 | "
                f"{inventory.PROBE_DETAIL_UNPARSEABLE}; stdout: {digest['bytes']} "
                f"bytes, sha256 {digest['sha256'][:16]} |",
                report,
            )
            self.assertIn("(`catalogProbeOutput`)", report)

            # The line itself is kept, where it belongs: in the build-local,
            # git-ignored case catalog, under the same digest.
            detail = json.loads(detail_path.read_text(encoding="utf-8"))
            self.assertEqual(
                detail["catalogProbeOutput"],
                [
                    {
                        "source": self.SOURCE,
                        "binary": "build/test-bin/t_probe_output",
                        "reason": "unparseable-json",
                        "output": {"stdout": printed},
                        "digest": {"stdout": digest},
                    }
                ],
            )
            ignored = subprocess.run(
                ["git", "-C", str(REPO_ROOT), "check-ignore", "-q",
                 inventory.DEFAULT_CASE_CATALOG.as_posix()],
            )
            self.assertEqual(ignored.returncode, 0, "the case catalog must be git-ignored")

    def test_an_environmental_probe_failure_writes_no_tracked_document(self):
        """A non-zero exit is environmental: re-probed, then the run aborts
        before anything is written, so its stderr cannot reach a tracked
        document either."""
        with tempfile.TemporaryDirectory(prefix="repro-m0-probe-abort-") as tmp:
            root = Path(tmp)
            self.make_tree(
                root,
                f'echo "nix: access-tokens github.com={self.SENTINEL}" >&2\nexit 1\n',
            )
            status, stdout, stderr = self.run_main(root)
            self.assertEqual(status, 2)
            self.assertIn("ENVIRONMENT ERROR", stderr)
            self.assertIn("nonzero-exit (exit 1;", stderr)
            self.assertNotIn(self.SENTINEL, stdout)
            for tracked in (inventory.DEFAULT_JSON, inventory.DEFAULT_REPORT):
                self.assertFalse((root / tracked).exists(), tracked)

    def test_every_probe_failure_keeps_the_binarys_words_out_of_detail(self):
        token = self.SENTINEL
        scripts = {
            "dynamic-link-failure": (
                "echo 'error while loading shared libraries: lib"
                + token + ".so: cannot open shared object file' >&2\nexit 127\n",
                "stderr",
            ),
            "nonzero-exit": (f"echo 'boom {token}' >&2\nexit 3\n", "stderr"),
            "empty-output": (f"echo 'quiet {token}' >&2\nexit 0\n", "stderr"),
            "unparseable-json": (f"echo 'noise {token}'\nexit 0\n", "stdout"),
        }
        with tempfile.TemporaryDirectory(prefix="repro-m0-probe-statuses-") as tmp:
            scratch = Path(tmp)
            env = dict(os.environ)
            for status, (script, field) in scripts.items():
                with self.subTest(status=status):
                    binary = self.write_probed_binary(scratch / status / "t_bin", script)
                    outcome = inventory.probe_binary_catalog(binary, scratch, env, 30)
                    self.assertEqual(outcome["status"], status)
                    self.assertTrue(
                        inventory.CATALOG_QUARANTINE_DETAIL_RE.fullmatch(outcome["detail"]),
                        outcome["detail"],
                    )
                    self.assertNotIn(token, outcome["detail"])
                    self.assertIn(token, outcome[field])
            self.assertEqual(
                inventory.probe_binary_catalog(
                    scratch / "nonzero-exit" / "t_bin", scratch, env, 30
                )["detail"],
                "exit 3",
            )
            # A binary that cannot be started: the OS's message is kept
            # beside the fixed description, not in it.
            unrunnable = self.write_probed_binary(scratch / "unrunnable" / "t_bin", "exit 0\n")
            unrunnable.chmod(0o644)
            outcome = inventory.probe_binary_catalog(unrunnable, scratch, env, 30)
            self.assertEqual(
                (outcome["status"], outcome["detail"]),
                ("nonzero-exit", inventory.PROBE_DETAIL_NOT_EXECUTED),
            )
            self.assertTrue(outcome["exception"])

    def test_the_quarantine_record_keeps_only_fixed_fields(self):
        token = self.SENTINEL
        record = {
            "source": self.SOURCE,
            "binary": "build/test-bin/t_probe_output",
            "reason": "dynamic-link-failure",
            "reasonDescription": "the dynamic loader could not resolve a shared library",
            "detail": inventory.PROBE_DETAIL_LOADER,
            "staticCaseCount": 2,
            "stderr": "libfoo.so: " + token,
            "stdout": "out " + token,
            "exception": "OSError " + token,
            "hint": "a field added later " + token,
        }
        reduced = inventory.tracked_quarantine_record(record)
        self.assertNotIn(token, json.dumps(reduced))
        self.assertEqual(
            set(reduced), inventory.TRACKED_QUARANTINE_FIELDS | {"capturedOutput"}
        )
        self.assertEqual(
            reduced["capturedOutput"],
            {
                field: inventory.captured_output_digest(record[field])
                for field in ("exception", "hint", "stderr", "stdout")
            },
        )
        self.assertEqual(inventory.tracked_quarantine_record(reduced), reduced)
        self.assertEqual(
            inventory.scan_report_json(
                "inventory.json", {"catalogEnumeration": {"quarantine": [reduced]}}
            ),
            [],
        )


class ReportCredentialCheckTests(unittest.TestCase):
    """`scripts/check_report_credentials.py` refuses what must not be committed.

    The generator writes the tracked suite reports with captured output and
    environment values left out and credential-shaped text redacted; this
    check reads them as committed. Each rule is planted, found, located
    without being echoed, and removed by the generator's redaction.
    """

    TOKEN = "mcl-fake-credential-0f9e8d7c6b5a"

    def samples(self):
        """One planted string per text rule, with the part no output may repeat."""
        t = self.TOKEN
        forge = "ghp_" + "A1b2C3d4E5f6G7h8I9j0K1l2M3n4O5p6Q7r8"
        cloud = "AKIA" + "Q2W3E4R5T6Y7U8I9"
        return {
            "pem-block": (
                "-----BEGIN OPENSSH PRIVATE KEY-----\n" + t + "\n-----END OPENSSH PRIVATE KEY-----",
                t,
            ),
            "authorization-header": ("curl -H 'Authorization: token " + t + "'", t),
            "bearer-credential": ("sent Bearer " + t + " upstream", t),
            "url-credentials": ("https://x-access-token:" + t + "@github.com/o/r.git", t),
            "forge-token": ("pushed with " + forge, forge),
            "cloud-key": ("aws id " + cloud, cloud),
            "service-token": ("slack xoxb-" + t, t),
            "json-web-token": (
                "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0." + t.replace("-", ""),
                t.replace("-", ""),
            ),
            "nix-access-tokens": (
                "warning: unknown setting 'access-tokens github.com=" + t + "'",
                t,
            ),
            "nix-config-value": ("NIX_CONFIG=extra-substituters = " + t, t),
            "credential-variable": ("GH_TOKEN=" + t, t),
            "credential-assignment": ('{"apiKey": "' + t + '"}', t),
        }

    def test_every_rule_refuses_its_planted_string_and_redaction_removes_it(self):
        samples = self.samples()
        # A rule cannot be dropped, or added without a planted string here.
        self.assertEqual(set(samples), set(inventory.CREDENTIAL_RULE_NAMES))
        for rule, (text, secret) in samples.items():
            with self.subTest(rule=rule):
                as_markdown = inventory.scan_report_text("report.md", "# Report\n\n" + text + "\n")
                as_json = inventory.scan_report_json(
                    "inventory.json", {"timing": {"runs": [{"log": text}]}}
                )
                for findings in (as_markdown, as_json):
                    self.assertIn(rule, {finding.rule for finding in findings})
                    for finding in findings:
                        self.assertNotIn(secret, finding.render())
                self.assertIn("line 3", {f.location for f in as_markdown if f.rule == rule})
                self.assertIn("/timing/runs/0/log", {f.location for f in as_json if f.rule == rule})
                redacted = inventory.redact_credentials(text)
                self.assertNotIn(secret, redacted)
                self.assertEqual(inventory.scan_credentials(redacted), [])
                self.assertEqual(inventory.redact_credentials(redacted), redacted)
                self.assertEqual(
                    inventory.scan_report_json("x.json", inventory.redact_credentials_deep({"log": text})), []
                )

    def test_structural_rules_refuse_captured_output_and_environment_values(self):
        t = self.TOKEN
        refused = {
            "captured-output": {"runnerSummaries": [{"failedTests": [{"stdout": "x"}]}]},
            "environment-value": {"timing": {"runs": [{"environment": {"NIX_CONFIG": "x"}}]}},
            "credential-key": {"metadata": {"uploadToken": t}},
        }
        for rule, document in refused.items():
            with self.subTest(rule=rule):
                findings = inventory.scan_report_json("inventory.json", document)
                self.assertIn(rule, {finding.rule for finding in findings})
        for field in sorted(inventory.CAPTURED_OUTPUT_FIELDS):
            with self.subTest(field=field):
                self.assertTrue(inventory.scan_report_json("i.json", {"tests": [{field: "x"}]}))
        for name, value in {
            "GH_TOKEN": "x",
            "REPROBUILD_TEST_THREADS": "four " + t,
            "RUNQUOTA_SRC": "https://github.com/o/r",
            "TMPDIR": {"set": True, "valueWithheld": "not a path " + t},
            "NIX_CONFIG": {"set": True, "settingNames": ["access-tokens = " + t]},
        }.items():
            with self.subTest(variable=name):
                findings = inventory.scan_report_json("i.json", {"environment": {name: value}})
                self.assertIn("environment-value", {finding.rule for finding in findings})
        # What `recorded_environment` writes, after path redaction, passes.
        recorded = {
            "REPROBUILD_TEST_THREADS": "4",
            "REPROBUILD_BENCH_LIVE": "1",
            "TMPDIR": "<abs>/tmp",
            "TEMP": "",
            "RUNQUOTA_SRC": {"set": True, "valueWithheld": "not a path"},
            "NIX_CONFIG": {"set": True, "settingNames": ["!include", "access-tokens"]},
        }
        self.assertEqual(inventory.scan_report_json("i.json", {"environment": recorded}), [])

    def test_ordinary_report_text_is_not_refused(self):
        for text in (
            "| alpha::fails | t_alpha | 0.01 s (6 ms) | FAIL | assertion | stdout: 12 bytes, sha256 0123456789abcdef |",
            "Check failed: 1 == 2",
            "the token count was 12",
            "settings: !include, access-tokens, experimental-features",
            "error while loading shared libraries: <abs>/libclingo.so.4",
            "https://example.invalid/a/b/c",
            "authorized_keys",
            "access-tokens = <redacted>",
        ):
            with self.subTest(text=text):
                self.assertEqual(inventory.scan_credentials(text), [])

    def test_a_quarantine_detail_is_one_of_the_probes_fixed_descriptions(self):
        def findings(detail):
            document = {"catalogEnumeration": {"quarantine": [{"detail": detail}]}}
            return {f.rule for f in inventory.scan_report_json("i.json", document)}

        for detail in (
            inventory.PROBE_DETAIL_NO_PROTOCOL,
            inventory.PROBE_DETAIL_NOT_EXECUTED,
            inventory.PROBE_DETAIL_LOADER,
            inventory.PROBE_DETAIL_EMPTY,
            inventory.PROBE_DETAIL_UNPARSEABLE,
            inventory.PROBE_DETAIL_MALFORMED,
            inventory.PROBE_DETAIL_MISSING_BINARY,
            "",
            "exit 3",
            "exit -11",
            "--list-json exceeded 300s (process group killed)",
            "build/test-bin/t_group_shell enumerates, and none of its cases is "
            "declared by t_probe.nim on this host",
        ):
            with self.subTest(fixed=detail):
                self.assertEqual(findings(detail), set())
        for detail in (
            "exit 1: warning: unknown setting 'access-tokens github.com=x'",
            "warning: something the binary printed",
            "libfoo.so: cannot open shared object file",
            7,
        ):
            with self.subTest(printed=detail):
                self.assertEqual(findings(detail), {"probe-detail"})
        # Only a quarantine record's `detail` is held to the fixed set.
        self.assertEqual(
            inventory.scan_report_json("i.json", {"staleBinaries": [{"detail": "free text"}]}),
            [],
        )

    def test_an_environment_value_is_read_with_the_generators_own_shapes(self):
        """A recorded value is held to `ENVIRONMENT_VALUE_SHAPES` for its
        variable's kind, read through the path redaction: `~/src/runquota`
        is recorded, and redacted to `~<abs>/runquota`."""
        for name, value in {
            "RUNQUOTA_SRC": "~<abs>/runquota",
            "TMPDIR": "<abs>/tmp",
            "TMP": "/tmp",
            "TEMP": "C:\\Temp",
            "NIX_BUILD_CORES": "16",
            "REPROBUILD_BENCH_LIVE": "on",
            "CODETRACER_ROOT": "",
        }.items():
            with self.subTest(recorded=name):
                self.assertIsNone(inventory.environment_value_problem(name, value))
                recorded = inventory.recorded_environment({name: value.replace("<abs>", "/a/b")})
                self.assertEqual(
                    inventory.redact_absolute_paths_deep(recorded)[name], value
                )
        for name, value in {
            "NIX_BUILD_CORES": "<abs>/cores",
            "REPROBUILD_BENCH_LIVE": "/tmp",
            "TMPDIR": "tmp",
            "RUNQUOTA_SRC": "~<abs>/x=y",
        }.items():
            with self.subTest(refused=name):
                self.assertIsNotNone(inventory.environment_value_problem(name, value))

    def test_a_token_as_a_url_user_is_refused_and_a_user_name_is_not(self):
        t = self.TOKEN
        for text in (
            "https://" + t + "@github.com/o/r.git",
            "https://ghp_" + "A1b2C3d4E5f6G7h8I9j0K1l2" + "@github.com/o/r",
        ):
            with self.subTest(text=text):
                self.assertIn(
                    "url-credentials", {rule for rule, _, _ in inventory.scan_credentials(text)}
                )
                self.assertNotIn(t, inventory.redact_credentials(text))
        for text in ("ssh://git@github.com/o/r.git", "https://user@example.invalid/x"):
            with self.subTest(text=text):
                self.assertEqual(inventory.scan_credentials(text), [])

    def test_the_committed_suite_reports_pass(self):
        """The check over the documents as committed finds nothing."""
        self.assertIn(inventory.SOURCE_INVENTORY_PATH, inventory.TRACKED_SUITE_REPORTS)
        for path in inventory.TRACKED_SUITE_REPORTS:
            self.assertTrue((REPO_ROOT / path).is_file(), path)
        stdout = io.StringIO()
        with contextlib.redirect_stdout(stdout):
            self.assertEqual(
                inventory.check_report_credentials_main(["--root", str(REPO_ROOT)]), 0
            )
        self.assertIn("3 document(s) clean", stdout.getvalue())

    def test_the_cli_refuses_a_planted_document_without_printing_it(self):
        t = self.TOKEN
        with tempfile.TemporaryDirectory(prefix="repro-report-check-") as tmp:
            root = Path(tmp)
            (root / "report.md").write_text("ok\nnix: access-tokens = github.com=" + t + "\n", encoding="utf-8")
            (root / "inventory.json").write_text(
                json.dumps({"failedTests": [{"stdout": "x " + t}]}), encoding="utf-8"
            )
            (root / "clean.md").write_text("nothing to see\n", encoding="utf-8")
            script = REPO_ROOT / "scripts" / "check_report_credentials.py"
            refused = subprocess.run(
                [sys.executable, str(script), "--root", str(root), "report.md", "inventory.json"],
                capture_output=True, text=True, timeout=120, check=False,
            )
            self.assertEqual(refused.returncode, 1, refused.stderr)
            self.assertIn("report.md: line 2: nix-access-tokens", refused.stderr)
            self.assertIn("inventory.json: /failedTests/0/stdout: captured-output", refused.stderr)
            self.assertNotIn(t, refused.stdout + refused.stderr)
            clean = subprocess.run(
                [sys.executable, str(script), "--root", str(root), "clean.md"],
                capture_output=True, text=True, timeout=120, check=False,
            )
            self.assertEqual(clean.returncode, 0, clean.stderr)
            missing = subprocess.run(
                [sys.executable, str(script), "--root", str(root), "absent.md"],
                capture_output=True, text=True, timeout=120, check=False,
            )
            self.assertEqual(missing.returncode, 2, missing.stderr)


if __name__ == "__main__":
    unittest.main()
