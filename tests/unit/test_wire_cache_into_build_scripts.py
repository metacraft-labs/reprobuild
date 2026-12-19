"""The bootstrap cache wiring tool's --check refuses what it is there to refuse.

recipes/cache/scripts/wire-cache-into-build-scripts.py renders each bootstrap
build script's cache identity block (its prelude) and publish step (its
postlude), and `--check` refuses a script whose blocks differ from what it
renders. A phase's key file, <out>/.cache-key.hex, is what the phase after it
reads as its --dep-key-file, so it must name a finished output: the prelude
drops an earlier run's key before anything else, and only a restored cache
hit or the postlude, once the build has finished, writes the new one. The
hand-wired R4 scripts are not rendered, so `--check` holds them to that order
directly. And since a missing earlier-phase key file stops the phase that
names it, `--check` refuses a phase keyed on a key file no wired script
writes, and a PHASE_TABLE that has drifted from the scripts on disk.

Each case below feeds the tool a scratch copy of the recipe tree with one
script broken the way the check exists to catch, and asserts the refusal.
Pure Python: no build, no CLI.
"""

import importlib.util
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


REPO = Path(__file__).resolve().parents[2]
TOOL = REPO / "recipes/cache/scripts/wire-cache-into-build-scripts.py"
SCRIPTS_REL = Path("recipes/bootstrap/tcc-chain/scripts")
HAND_WIRED = ("build-hex0.sh", "build-stage0-posix.sh", "build-mescc-tools.sh",
              "build-mes.sh", "build-tcc.sh")

_spec = importlib.util.spec_from_file_location("wire_cache", TOOL)
wire = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(wire)


def replace_once(text, old, new):
    if text.count(old) != 1:
        raise AssertionError(f"fixture: expected {old!r} once, found it "
                             f"{text.count(old)} times")
    return text.replace(old, new)


class ScratchTree(unittest.TestCase):
    """A scratch copy of the bootstrap script directories the tool reads."""

    def setUp(self):
        self.root = Path(tempfile.mkdtemp(prefix="wire-cache-check-"))
        self.addCleanup(shutil.rmtree, self.root)
        for sub in ("tcc-chain", "kernel", "systemd"):
            source = REPO / "recipes/bootstrap" / sub / "scripts"
            if source.is_dir():
                shutil.copytree(source, self.root / "recipes/bootstrap" / sub / "scripts")

    def script(self, name):
        return self.root / SCRIPTS_REL / name

    def edit(self, name, old, new):
        path = self.script(name)
        path.write_text(replace_once(path.read_text(), old, new))

    def check(self, *extra):
        return subprocess.run(
            [sys.executable, str(TOOL), "--repo-root", str(self.root), "--check",
             *extra],
            capture_output=True, text=True, timeout=120)

    def assert_refused(self, result, *needles):
        self.assertEqual(result.returncode, 1,
                         f"--check accepted the tree:\n{result.stdout}{result.stderr}")
        for needle in needles:
            self.assertIn(needle, result.stdout)


class TheTreeAsCommitted(ScratchTree):
    def test_check_accepts_an_unchanged_copy(self):
        # The control for every refusal below: the same copy, unedited.
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_each_hand_wired_script_drops_then_writes_its_key_in_order(self):
        for name in HAND_WIRED:
            with self.subTest(script=name):
                content = self.script(name).read_text()
                self.assertEqual(wire.key_file_lifecycle_errors(content), [])


class HandWiredKeyFile(ScratchTree):
    """build-hex0.sh stands for the five hand-wired R4 scripts."""

    WRITE_ON_HIT = ('      echo "${CACHE_KEY_HEX}" > "${OUT_ABS}/.cache-key.hex"\n'
                    '      echo "[cache hit] hex0 from cache')
    DERIVED = '  echo "[build-hex0] cache-entry-key=${CACHE_KEY_HEX}"\n'

    def test_a_key_written_before_the_build_is_refused(self):
        # The shape the key file had when a build that clears its output
        # directory lost it: written as soon as it is derived.
        self.edit("build-hex0.sh", self.DERIVED,
                  self.DERIVED + '  echo "${CACHE_KEY_HEX}" > "${OUT_ABS}/.cache-key.hex"\n')
        self.assert_refused(self.check(), "error build-hex0.sh",
                            "writes .cache-key.hex before the build")

    def test_a_prelude_that_keeps_an_earlier_key_is_refused(self):
        self.edit("build-hex0.sh", 'rm -f "${OUT_ABS}/.cache-key.hex"\n', "")
        self.assert_refused(self.check(), "error build-hex0.sh",
                            "does not drop an earlier .cache-key.hex")

    def test_a_drop_after_the_client_check_is_refused(self):
        # Without the CLI the client check fails and the identity block is
        # skipped: a drop behind it would keep an earlier run's key.
        self.edit("build-hex0.sh", 'rm -f "${OUT_ABS}/.cache-key.hex"\n', "")
        self.edit("build-hex0.sh",
                  "if cache_repro_binary_cache_client_bin >/dev/null 2>&1; then\n",
                  "if cache_repro_binary_cache_client_bin >/dev/null 2>&1; then\n"
                  '  rm -f "${OUT_ABS}/.cache-key.hex"\n')
        self.assert_refused(self.check(), "error build-hex0.sh",
                            "does not drop an earlier .cache-key.hex")

    def test_a_postlude_that_writes_no_key_is_refused(self):
        self.edit("build-hex0.sh",
                  '  cache_phase_publish "${OUT_ABS}/hex0"\n'
                  '  echo "${CACHE_KEY_HEX}" > "${OUT_ABS}/.cache-key.hex"\n',
                  '  cache_phase_publish "${OUT_ABS}/hex0"\n')
        self.assert_refused(self.check(), "error build-hex0.sh",
                            "postlude does not write .cache-key.hex")

    def test_the_key_written_on_a_restored_hit_is_accepted(self):
        content = self.script("build-hex0.sh").read_text()
        self.assertIn(self.WRITE_ON_HIT, content)
        self.assertEqual(wire.key_file_lifecycle_errors(content), [])


class AutoWiredBlocks(ScratchTree):
    """build-binutils-tcc.sh stands for the auto-wired OUT_ABS shape and
    build-bash.sh for the R7 one."""

    def test_a_postlude_that_writes_no_key_is_stale(self):
        for name, publish in (
                ("build-binutils-tcc.sh", '  cache_phase_publish "${OUT_ABS}"\n'),
                ("build-bash.sh", '  cache_phase_publish "${OUT_ABS}" || true\n')):
            with self.subTest(script=name):
                self.edit(name,
                          publish + '  echo "${CACHE_KEY_HEX}" > "${OUT_ABS}/.cache-key.hex"\n',
                          publish)
                self.assert_refused(self.check("--only", name), f"stale {name}")

    def test_refresh_restores_the_postlude(self):
        name = "build-binutils-tcc.sh"
        original = self.script(name).read_text()
        self.edit(name, '  echo "${CACHE_KEY_HEX}" > "${OUT_ABS}/.cache-key.hex"\n'
                        "fi\n# ---- /A3 P5 cache postlude",
                  "fi\n# ---- /A3 P5 cache postlude")
        status, _ = wire.refresh_one(self.script(name),
                                     wire.PHASE_TABLE[name], write=True)
        self.assertEqual(status, "refreshed")
        self.assertEqual(self.script(name).read_text(), original)

    def test_a_key_written_before_the_build_is_stale(self):
        name = "build-tcc-shim.sh"
        derived = '  echo "[cache] tcc-shim cache-entry-key=${CACHE_KEY_HEX}"\n'
        self.edit(name, derived,
                  derived + '  echo "${CACHE_KEY_HEX}" > "${OUT_ABS}/.cache-key.hex"\n')
        self.assert_refused(self.check("--only", name), f"stale {name}")

    def test_a_prelude_without_its_end_marker_is_an_error(self):
        name = "build-binutils-tcc.sh"
        self.edit(name, wire.PRELUDE_MARKER_END + "\n", "")
        self.assert_refused(self.check("--only", name), f"error {name}",
                            "without its end marker")

    def test_an_auto_wired_prelude_without_a_postlude_is_an_error(self):
        name = "build-binutils-tcc.sh"
        path = self.script(name)
        content = path.read_text()
        start = content.index(wire.POSTLUDE_MARKER_START)
        path.write_text(content[:start])
        self.assert_refused(self.check("--only", name), f"error {name}",
                            "without its postlude")


class PhaseTableAgainstTheScripts(ScratchTree):
    def producers(self):
        scripts = {path.name: path.read_text()
                   for path in (self.root / "recipes/bootstrap").glob("*/scripts/build-*.sh")}
        return wire.key_file_producers(scripts)

    def test_every_fixed_dependency_in_the_table_is_a_key_file_a_wired_script_writes(self):
        producers = self.producers()
        for name, spec in wire.PHASE_TABLE.items():
            with self.subTest(script=name):
                self.assertEqual(wire.unwritten_dep_key_files(spec, producers), [])

    def test_a_dependency_on_the_hand_built_ncurses_is_refused(self):
        # util-linux reads the ncurses in /tmp/r7-build/ncurses, which is
        # built by hand: no wired script writes its key file, and a phase
        # that names it as a --dep-key-file can never derive its key.
        spec = wire.r7_phase("util-linux", "2.41", "util-linux-2.42.tar.xz",
                             deps=["/tmp/r7-build/ncurses/.cache-key.hex"])
        self.assertEqual(wire.unwritten_dep_key_files(spec, self.producers()),
                         ["/tmp/r7-build/ncurses/.cache-key.hex"])

    def test_a_dependency_whose_producer_is_gone_is_refused(self):
        # linux-pam and shadow build on libxcrypt's key file.
        self.script("build-libxcrypt.sh").unlink()
        self.assert_refused(
            self.check(), "error build-linux-pam.sh", "error build-shadow.sh",
            "no wired script writes the earlier-phase key file "
            "/tmp/r7-build/libxcrypt/.cache-key.hex")

    def test_a_dependency_whose_producer_is_unwired_is_refused(self):
        # Every R7 phase builds on glibc's key file, which only a wired
        # build-glibc.sh writes.
        path = self.script("build-glibc.sh")
        content = path.read_text()
        start = content.index(wire.PRELUDE_MARKER_START)
        end = content.index(wire.PRELUDE_MARKER_END)
        path.write_text(content[:start] + content[end + len(wire.PRELUDE_MARKER_END):]
                        .replace("cache_phase_publish", "true"))
        self.assertFalse(wire.already_wired(path.read_text()))
        self.assert_refused(self.check("--only", "build-bash.sh"),
                            "error build-bash.sh",
                            "/tmp/r6-build/glibc/.cache-key.hex")

    def test_an_entry_whose_script_does_not_exist_is_refused(self):
        self.script("build-coreutils.sh").unlink()
        self.assert_refused(self.check(), "error build-coreutils.sh",
                            "PHASE_TABLE entry for a script that does not exist")

    def test_a_wired_script_without_an_entry_is_refused(self):
        self.script("build-extra.sh").write_text(
            '#!/bin/bash\ncache_phase_prepare "${BASH_SOURCE[0]}" "${OUT_ABS}"\n')
        self.assert_refused(self.check(), "error build-extra.sh",
                            "carries cache wiring but has no PHASE_TABLE entry")

    def test_an_only_that_names_no_script_is_refused(self):
        self.assert_refused(self.check("--only", "build-nosuch.sh"),
                            "error build-nosuch.sh")


if __name__ == "__main__":
    unittest.main()
