#!/usr/bin/env python3
"""`.github/sibling-repos` must not pin what `repro.lock` pins, and must agree
with `flake.lock`.

Under test: ``scripts/check_sibling_lock_pins.py``, the gate for reprobuild-pm
issue
``2026-10-21-release-ci-clones-reprobuild-test-adapters-at-a-revision-repro-lock-refuses``.
``.github/sibling-repos`` cloned ``reprobuild-test-adapters`` at 72962c60
while both locks pinned b0fc1bcb; the engine refused the clone with
``cross-repo producer "reprobuild-test-adapters" source revision mismatch`` and
the v0.2.13 release (run 39574741678) failed before compiling anything.

A sibling `repro.lock` pins is listed as a bare `name`: `clone-siblings`
resolves it from the committed `repro.lock`, so an explicit ref is a second
source of truth, the one that drifted in reprobuild-pm issue
``2026-10-31-lock-update-does-not-move-the-package-default-or-the-ci-sibling-pin``
(`repro lock update` moved both locks and left the clone pin behind). A ref
for a sibling only `flake.lock` pins must equal that lock's revision.

No mocks. The rule-by-rule cases need lock files that are wrong in exactly one
way, which the real ones are not, so they write minimal ``repro.lock`` /
``flake.lock`` / ``sibling-repos`` files in the real formats to a temporary
directory. The remaining cases run against the REAL committed files: the tree
agrees (with a positive control that the comparison is not vacuous), and the
tree with the 72962c60 line put back is refused, naming both revisions.
"""
import json
from pathlib import Path
import re
import sys
import tempfile
import tomllib
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
from check_sibling_lock_pins import DERIVED_SOURCES, check, parse_derived  # noqa: E402

ADAPTERS = 'reprobuild-test-adapters'
STALE_ADAPTERS_PIN = '72962c60f12426ba00b621fda5ab76b0f89ba912'


def write_tree(root: Path, siblings: str, repro_lock: str, flake_lock: str) -> None:
    """A minimal checkout: the three files the gate reads."""
    (root / '.github').mkdir(exist_ok=True)
    (root / '.github/sibling-repos').write_text(siblings)
    (root / 'repro.lock').write_text(repro_lock)
    (root / 'flake.lock').write_text(flake_lock)


class SiblingLockPinFixtures(unittest.TestCase):
    old, current = '7' * 40, 'b' * 40

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.repro = ('[lock]\ndeps = [{name = "adapter", coord_kind = "vcs", revision = "'
                      + self.current + '"}]\n')
        self.flake = json.dumps({'root': 'root', 'nodes': {
            'root': {'inputs': {'adapter-src': 'adapter-node', 'queue-src': 'queue-node',
                                'nixpkgs': ['other', 'nixpkgs']}},
            'adapter-node': {'locked': {'type': 'github', 'owner': 'metacraft-labs',
                                        'repo': 'adapter', 'rev': self.current}},
            'queue-node': {'locked': {'type': 'github', 'owner': 'metacraft-labs',
                                      'repo': 'queue', 'rev': self.current}},
            # A transitive input may carry another version; only direct root
            # inputs describe what this project consumes.
            'transitive': {'locked': {'type': 'github', 'owner': 'metacraft-labs',
                                      'repo': 'adapter', 'rev': self.old}}}})

    def tearDown(self):
        self.temp.cleanup()

    def errors_for(self, siblings: str) -> list[str]:
        write_tree(self.root, siblings, self.repro, self.flake)
        return check(self.root)

    def test_any_ref_of_a_repro_lock_pinned_repo_is_refused_naming_the_bare_form(self):
        # A stale commit, the locked commit itself, and a branch (which the
        # engine refuses as soon as it moves past the lock) are all a second
        # source of truth for a revision repro.lock already records.
        for entry, ref in ((f'  adapter={self.old} # drift', self.old),
                           (f'adapter!={self.old}', self.old),
                           (f'adapter={self.current.upper()}', self.current.upper()),
                           (f'adapter!={self.current}', self.current),
                           ('adapter=agents', 'agents')):
            with self.subTest(entry=entry):
                errors = self.errors_for(entry + '\n')
                self.assertEqual(len(errors), 1, errors)
                self.assertIn('.github/sibling-repos:1', errors[0])
                self.assertIn(f'adapter={ref}', errors[0])
                self.assertIn(f'repro.lock pins adapter at revision {self.current}', errors[0])
                self.assertIn('list it as the bare name `adapter`', errors[0])

    def test_sha_of_a_flake_only_repo_must_match_in_both_forms(self):
        for operator in ('=', '!='):
            with self.subTest(operator=operator):
                self.assertEqual(self.errors_for(f'queue{operator}{self.current.upper()}\n'), [])
                errors = self.errors_for(f'queue{operator}{self.old}\n')
                self.assertEqual(len(errors), 1, errors)
                self.assertIn('flake.lock', errors[0])
                self.assertIn(self.old, errors[0])
                self.assertIn(self.current, errors[0])

    def test_entries_are_read_as_clone_siblings_reads_them(self):
        # A trailing comment is not part of a revision, and a line may hold
        # several entries, as clone-siblings reads them.
        self.assertEqual(self.errors_for(f'queue={self.current}  # why it is pinned\n'), [])
        errors = self.errors_for(f'other=dev queue={self.old}#stale\n')
        self.assertEqual(len(errors), 1)
        self.assertIn(f'.github/sibling-repos:1: queue={self.old} conflicts with flake.lock', errors[0])

    def test_an_entry_spaced_around_its_equals_sign_is_refused(self):
        # clone-siblings reads `adapter != dev` as the tokens `adapter`, `!=`
        # and `dev`: a bare `adapter` and two entries that clone nothing
        # meant. The gate names the token rather than accept the line.
        errors = self.errors_for(' adapter != dev  # why\n')
        self.assertEqual(len(errors), 1, errors)
        self.assertIn('.github/sibling-repos:1: `!=` names no sibling', errors[0])

    def test_branch_ref_of_a_flake_only_repo_is_allowed(self):
        self.assertEqual(self.errors_for('queue=dev\n'), [])
        errors = self.errors_for(f'queue={self.old}\n')
        self.assertEqual(len(errors), 1, errors)
        self.assertIn('flake.lock', errors[0])

    def test_bare_and_unlocked_entries_are_not_checked(self):
        self.assertEqual(self.errors_for(f'adapter\nunlocked={self.old}\nunlocked2=dev\n'), [])

    def test_each_lock_is_read_alone(self):
        # Without repro.lock the sibling is flake-only: its ref is compared.
        write_tree(self.root, f'adapter={self.old}\n', self.repro, self.flake)
        (self.root / 'repro.lock').unlink()
        errors = check(self.root)
        self.assertEqual(len(errors), 1, errors)
        self.assertIn('flake.lock', errors[0])
        # Without flake.lock repro.lock alone makes any ref redundant.
        write_tree(self.root, f'adapter={self.current}\n', self.repro, self.flake)
        (self.root / 'flake.lock').unlink()
        errors = check(self.root)
        self.assertEqual(len(errors), 1, errors)
        self.assertIn('repro.lock pins adapter', errors[0])

    def test_unreadable_lock_is_an_error_not_a_pass(self):
        write_tree(self.root, f'adapter={self.old}\n', self.repro, '{bad json')
        with self.assertRaises(ValueError):
            check(self.root)


class RunquotaCoupledPinFixtures(unittest.TestCase):
    """repro.lock's runquota-coupled siblings (nim-shm-lease, the package catalog) are runquota's revisions."""
    runquota_pin, ahead = '4' * 40, '0' * 40

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)

    def tearDown(self):
        self.temp.cleanup()

    def flake_doc(self, lease_rev: str = None, catalog_rev: str = None, *, runquota_src: bool = True,
                  catalog_input: bool = True) -> str:
        """flake.lock with a runquota-src root input whose inputs lock nim-shm-lease and the catalog."""
        lease_rev = lease_rev or self.runquota_pin
        catalog_rev = catalog_rev or self.runquota_pin
        doc = {'root': 'root', 'version': 7, 'nodes': {
            'root': {'inputs': {}},
            'runquota-node': {'inputs': {'nim-shm-lease': 'lease-node'},
                              'locked': {'type': 'github', 'owner': 'metacraft-labs',
                                         'repo': 'runquota', 'rev': '8' * 40}},
            'lease-node': {'locked': {'type': 'github', 'owner': 'metacraft-labs',
                                      'repo': 'nim-shm-lease', 'rev': lease_rev}},
            'catalog-node': {'locked': {'type': 'github', 'owner': 'metacraft-labs',
                                        'repo': 'reprobuild-packages', 'rev': catalog_rev}}}}
        if runquota_src:
            doc['nodes']['root']['inputs']['runquota-src'] = 'runquota-node'
        if catalog_input:
            doc['nodes']['runquota-node']['inputs']['runquota-package-catalog'] = 'catalog-node'
        return json.dumps(doc)

    def run_check(self, deps: dict[str, str], flake: str) -> list[str]:
        repro = '[lock]\ndeps = [' + ', '.join(
            f'{{name = "{name}", coord_kind = "vcs", revision = "{rev}"}}' for name, rev in deps.items()) + ']\n'
        write_tree(self.root, 'runquota\n' + ''.join(f'{name}\n' for name in deps), repro, flake)
        return check(self.root)

    def lease_check(self, lease_rev: str, runquota_rev: str) -> list[str]:
        return self.run_check({'nim-shm-lease': lease_rev}, self.flake_doc(lease_rev=runquota_rev))

    def catalog_check(self, catalog_rev: str, runquota_rev: str) -> list[str]:
        return self.run_check({'reprobuild-packages': catalog_rev}, self.flake_doc(catalog_rev=runquota_rev))

    def test_runquotas_revision_passes(self):
        from check_sibling_lock_pins import COUPLED_FOUND
        self.assertEqual(self.run_check({'nim-shm-lease': self.runquota_pin,
                                         'reprobuild-packages': self.runquota_pin}, self.flake_doc()), [])
        self.assertEqual(COUPLED_FOUND, {'nim-shm-lease': self.runquota_pin,
                                         'reprobuild-packages': self.runquota_pin})

    def test_a_pin_that_moved_away_from_runquotas_is_refused_naming_both(self):
        errors = self.lease_check(self.ahead, self.runquota_pin)
        self.assertEqual(len(errors), 1, errors)
        self.assertIn(self.ahead, errors[0])
        self.assertIn(self.runquota_pin, errors[0])
        self.assertIn('runquota-src', errors[0])

    def test_the_named_lease_pair_warns_and_does_not_fail(self):
        from check_sibling_lock_pins import NOTICES, REPORT_ONLY_PAIRS
        ours, theirs, condition = REPORT_ONLY_PAIRS['nim-shm-lease']
        self.assertEqual(self.lease_check(ours, theirs), [], 'the one named pair is report-only')
        self.assertEqual(len(NOTICES), 1, NOTICES)
        self.assertIn('WARNING (report-only pair)', NOTICES[0])
        self.assertIn(condition, NOTICES[0])
        self.assertIn('034e641d or later', NOTICES[0])
        self.assertIn('runquota should follow', NOTICES[0])
        self.assertNotRegex(NOTICES[0], r'\.md\b', 'a public notice cites no private record')

    def test_any_other_lease_mismatch_is_still_refused(self):
        from check_sibling_lock_pins import REPORT_ONLY_PAIRS
        ours, theirs, _ = REPORT_ONLY_PAIRS['nim-shm-lease']
        for lease, runquota in ((ours, self.runquota_pin), (self.ahead, theirs), (theirs, ours)):
            with self.subTest(lease=lease, runquota=runquota):
                errors = self.lease_check(lease, runquota)
                self.assertEqual(len(errors), 1, errors)
                self.assertIn(lease, errors[0])
                self.assertIn(runquota, errors[0])

    def test_the_lease_pair_is_clean_once_runquota_follows(self):
        from check_sibling_lock_pins import NOTICES, REPORT_ONLY_PAIRS
        ours = REPORT_ONLY_PAIRS['nim-shm-lease'][0]
        self.assertEqual(self.lease_check(ours, ours), [])
        self.assertEqual(NOTICES, [])

    def test_the_named_catalog_pair_warns_and_does_not_fail(self):
        from check_sibling_lock_pins import NOTICES, REPORT_ONLY_PAIRS
        ours, theirs, condition = REPORT_ONLY_PAIRS['reprobuild-packages']
        self.assertEqual(self.catalog_check(ours, theirs), [], 'the catalog pair is report-only')
        self.assertEqual(len(NOTICES), 1, NOTICES)
        self.assertIn('WARNING (report-only pair)', NOTICES[0])
        self.assertIn(condition, NOTICES[0])
        self.assertIn('841891bc or later', NOTICES[0])
        self.assertNotRegex(NOTICES[0], r'\.md\b', 'a public notice cites no private record')

    def test_any_other_catalog_mismatch_is_refused(self):
        from check_sibling_lock_pins import REPORT_ONLY_PAIRS
        ours, theirs, _ = REPORT_ONLY_PAIRS['reprobuild-packages']
        # runquota moved elsewhere; reprobuild moved elsewhere; reprobuild moved BACK to runquota's
        # old catalog while runquota took 841891bc
        for catalog, runquota in ((ours, self.runquota_pin), (self.ahead, theirs), (theirs, ours)):
            with self.subTest(catalog=catalog, runquota=runquota):
                errors = self.catalog_check(catalog, runquota)
                self.assertEqual(len(errors), 1, errors)
                self.assertIn(catalog, errors[0])
                self.assertIn(runquota, errors[0])

    def test_the_catalog_pair_is_clean_once_runquota_follows(self):
        from check_sibling_lock_pins import NOTICES, REPORT_ONLY_PAIRS
        ours = REPORT_ONLY_PAIRS['reprobuild-packages'][0]
        self.assertEqual(self.catalog_check(ours, ours), [])
        self.assertEqual(NOTICES, [])

    def test_named_pairs_alone_exit_0_and_another_lease_drift_exits_1(self):
        import check_sibling_lock_pins as gate
        lease_ours, lease_theirs, _ = gate.REPORT_ONLY_PAIRS['nim-shm-lease']
        cat_ours, cat_theirs, _ = gate.REPORT_ONLY_PAIRS['reprobuild-packages']
        flake = self.flake_doc(lease_rev=lease_theirs, catalog_rev=cat_theirs)
        for lease, want in ((lease_ours, 0), (self.ahead, 1)):
            deps = {'reprobuild-packages': cat_ours, 'nim-shm-lease': lease}
            repro = '[lock]\ndeps = [' + ', '.join(
                f'{{name = "{n}", coord_kind = "vcs", revision = "{r}"}}' for n, r in deps.items()) + ']\n'
            write_tree(self.root, 'runquota\nreprobuild-packages\nnim-shm-lease\n', repro, flake)
            saved = (gate.flake_derived, sys.argv)
            gate.flake_derived = lambda root, nix='nix': {}
            sys.argv = ['check_sibling_lock_pins.py', str(self.root)]
            try:
                with self.subTest(lease=lease):
                    self.assertEqual(gate.main(), want)
            finally:
                gate.flake_derived, sys.argv = saved

    def test_a_missing_runquota_src_input_is_an_error_not_a_pass(self):
        errors = self.run_check({'nim-shm-lease': self.runquota_pin}, self.flake_doc(runquota_src=False))
        self.assertEqual(len(errors), 1, errors)
        self.assertIn('no runquota-src root input', errors[0])
        self.assertIn('nim-shm-lease', errors[0])

    def test_a_missing_coupled_input_of_runquota_src_is_an_error(self):
        errors = self.run_check({'reprobuild-packages': self.runquota_pin}, self.flake_doc(catalog_input=False))
        self.assertEqual(len(errors), 1, errors)
        self.assertIn('runquota-package-catalog', errors[0])

    def test_no_coupled_pin_needs_no_runquota_src(self):
        self.assertEqual(self.run_check({'runquota': self.ahead}, self.flake_doc(runquota_src=False)), [])


class SiblingPinDerivedFixtures(unittest.TestCase):
    """CodeTracer and its trace-format source are derived from the CodeTracer
    pin, not locked by name, so neither lock can catch a stale entry; the
    revisions the flake evaluation gives are what the entries must equal."""
    pinned_ct, pinned_tf, stale = 'a' * 40, 'c' * 40, '0' * 40

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.derived = {'codetracer': self.pinned_ct,
                        'codetracer-trace-format-nim': self.pinned_tf}

    def tearDown(self):
        self.temp.cleanup()

    def errors_for(self, siblings: str) -> list[str]:
        write_tree(self.root, siblings, '[lock]\ndeps = []\n',
                   json.dumps({'root': 'root', 'nodes': {'root': {'inputs': {}}}}))
        return check(self.root, self.derived)

    def test_entries_at_the_derived_revisions_pass(self):
        self.assertEqual(self.errors_for(
            f'codetracer={self.pinned_ct}  # why\n'
            f'codetracer-trace-format-nim={self.pinned_tf.upper()}\n'), [])

    def test_a_stale_entry_is_refused_naming_both_revisions(self):
        # The defect this rule exists for: the pin moved (`nix flake update
        # metacraft-github-actions`) and the clone list did not.
        for name in self.derived:
            with self.subTest(name=name):
                lines = {n: f'{n}={self.stale if n == name else rev}'
                         for n, rev in self.derived.items()}
                errors = self.errors_for('\n'.join(lines.values()) + '\n')
                self.assertEqual(len(errors), 1, errors)
                self.assertIn(f'{name}={self.stale}', errors[0])
                self.assertIn(self.derived[name], errors[0])
                self.assertIn('CodeTracer pin', errors[0])

    def test_a_branch_or_bare_entry_is_refused(self):
        for entry in ('codetracer=dev', 'codetracer', 'codetracer!=agents'):
            with self.subTest(entry=entry):
                errors = self.errors_for(f'{entry}\ncodetracer-trace-format-nim={self.pinned_tf}\n')
                self.assertEqual(len(errors), 1, errors)
                self.assertIn(f'set `codetracer={self.pinned_ct}`', errors[0])

    def test_a_missing_or_duplicated_entry_is_refused(self):
        errors = self.errors_for(f'codetracer={self.pinned_ct}\n')
        self.assertEqual(len(errors), 1, errors)
        self.assertIn('lists codetracer-trace-format-nim 0 times', errors[0])
        errors = self.errors_for(f'codetracer={self.pinned_ct}\ncodetracer={self.pinned_ct}\n'
                                 f'codetracer-trace-format-nim={self.pinned_tf}\n')
        self.assertEqual(len(errors), 1, errors)
        self.assertIn('lists codetracer 2 times', errors[0])

    def test_without_derived_revisions_the_rule_is_not_applied(self):
        # Positive control for the cases above: the same stale list passes
        # when nothing is derived, so the refusals came from this rule.
        write_tree(self.root, f'codetracer={self.stale}\n', '[lock]\ndeps = []\n',
                   json.dumps({'root': 'root', 'nodes': {'root': {'inputs': {}}}}))
        self.assertEqual(check(self.root), [])

    def test_the_evaluation_output_is_validated(self):
        good = {name: self.pinned_ct for name in DERIVED_SOURCES}
        self.assertEqual(parse_derived(json.dumps(good)), good)
        for bad in ({'codetracer': self.pinned_ct},
                    {**good, 'codetracer': 'dev'},
                    {**good, 'codetracer': None},
                    {**good, 'extra': self.pinned_ct},
                    [self.pinned_ct]):
            with self.subTest(bad=bad):
                with self.assertRaises(ValueError):
                    parse_derived(json.dumps(bad))


class SiblingLockPinsRealTree(unittest.TestCase):
    def setUp(self):
        self.siblings = (ROOT / '.github/sibling-repos').read_text()
        self.repro = (ROOT / 'repro.lock').read_text()
        self.flake = (ROOT / 'flake.lock').read_text()
        deps = tomllib.loads(self.repro)['lock']['deps']
        self.locked = {d['name']: d['revision'] for d in deps
                       if d.get('coord_kind') == 'vcs' and d.get('self') != 'true'}
        self.locked_adapters = self.locked[ADAPTERS]

    def entries(self) -> dict[str, str]:
        """Each listed sibling and its ref ('' for a bare name)."""
        result = {}
        for raw in self.siblings.splitlines():
            entry = raw.split('#', 1)[0].strip()
            if entry:
                name, _, ref = entry.partition('=')
                result[name.strip().removesuffix('!')] = ref.strip()
        return result

    def test_committed_tree_lists_every_repro_lock_sibling_bare(self):
        self.assertEqual(check(ROOT), [])
        # Positive control: repro.lock pins siblings that CI clones, so "no
        # errors" above came from a real comparison, not an empty one.
        listed = self.entries()
        cloned = sorted(name for name in self.locked if name in listed)
        self.assertGreaterEqual(len(cloned), 5, cloned)
        for name in cloned:
            self.assertEqual(listed[name], '', f'{name} carries a ref: {listed[name]}')

    def test_committed_tree_compares_both_runquota_coupled_revisions(self):
        # The coupled rule is not vacuous on the real tree: flake.lock's runquota-src input is
        # present and records runquota's revision of every coupled sibling, and repro.lock pins each.
        from check_sibling_lock_pins import COUPLED_FOUND, RUNQUOTA_COUPLED
        self.assertEqual(check(ROOT), [])
        self.assertEqual(set(COUPLED_FOUND), set(RUNQUOTA_COUPLED), COUPLED_FOUND)
        for name, rev in COUPLED_FOUND.items():
            self.assertRegex(rev, r'^[0-9a-f]{40}$', name)
            self.assertIn(name, self.locked, f'repro.lock does not pin {name}')

    def test_committed_tree_with_the_v0_2_13_defect_put_back_is_refused(self):
        self.assertNotEqual(self.locked_adapters, STALE_ADAPTERS_PIN)
        stale, count = re.subn(rf'^{re.escape(ADAPTERS)}[ \t]*$',
                               f'{ADAPTERS}={STALE_ADAPTERS_PIN}', self.siblings, flags=re.M)
        self.assertEqual(count, 1)
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            write_tree(root, stale, self.repro, self.flake)
            errors = check(root)
        self.assertEqual(len(errors), 1, errors)
        self.assertIn(f'{ADAPTERS}={STALE_ADAPTERS_PIN}', errors[0])
        self.assertIn(f'repro.lock pins {ADAPTERS} at revision {self.locked_adapters}', errors[0])

    def test_codetracer_pair_is_pinned_to_revisions_not_branches(self):
        # reprobuild-pm issue
        # 2026-11-01-reprobuild-pins-codetracer-trace-format-nim-to-dev-while-its-work-accumulates-on-agents:
        # `=dev` named a branch that lagged the repository's `agents` line by
        # 131 commits and jumped when a promotion landed. Both entries are
        # exact revisions: CodeTracer's is pins/codetracer.json's, the
        # trace-format's is the one that CodeTracer revision's repro.lock
        # names. Neither is in flake.lock (both are read from the pin), so the
        # equality is the flake check `ct-trace-format-pin-coherence`'s; this
        # asks only that they are commits, and that flake.lock does not lock
        # either by name, which would make the gate above compare them to a
        # second record.
        flake = json.loads(self.flake)
        root_inputs = flake['nodes'][flake['root']]['inputs']
        self.assertNotIn('ct-trace-format-src', root_inputs)
        self.assertIsInstance(root_inputs.get('codetracer-src'), list)
        entries = self.entries()
        for name in ('codetracer', 'codetracer-trace-format-nim'):
            self.assertRegex(entries.get(name, ''), r'^[0-9a-f]{40}$', name)
        # The gate compares them with what the flake derives; the fixtures
        # above show that comparison refusing a stale entry.
        gate = (ROOT / 'scripts/check_sibling_lock_pins.py').read_text()
        self.assertIn('derived = flake_derived(args.root)', gate)
        self.assertIn('errors = check(args.root, derived)', gate)

    def test_lint_runs_the_gate_and_this_test(self):
        workflows = (ROOT / 'scripts/check_workflows.sh').read_text()
        self.assertRegex(workflows, r'(?m)^python3 tests/unit/test_sibling_lock_pins\.py$')
        self.assertRegex(workflows, r'(?m)^python3 scripts/check_sibling_lock_pins\.py$')


if __name__ == '__main__':
    unittest.main()
