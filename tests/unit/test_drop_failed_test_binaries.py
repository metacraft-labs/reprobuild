#!/usr/bin/env python3
"""A failed test compile drops its own binary and lets the rest of the suite run.

WHAT THIS PROTECTS
------------------
``scripts/run_tests.sh`` hands the ``.#test-builds`` failure report to
``scripts/drop_failed_test_binaries.py``, which deletes the binaries of the
failed compiles so a copy from an earlier run is never executed, and returns
0 so every test that did build still runs. A test compile declares two
outputs: its binary (``build/test-bin/<name>``) and its nimcache directory
(``build/nimcache/<name>``). When the script refused any output outside
``build/test-bin``, every failed test compile stopped the whole suite -- the
outcome the script exists to prevent -- because of the nimcache output.

The script must still stop when it cannot tell which binaries are stale: an
output anywhere else, or a failed action with no binary in the bin dir.

NO MOCKS: each case runs the real script as a subprocess against a report
written in the engine's ``failedActions`` shape and real files in a temporary
directory.
"""

from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts" / "drop_failed_test_binaries.py"


class DropFailedTestBinaries(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="drop-failed-")
        self.root = Path(self._tmp.name)
        self.bin_dir = self.root / "build" / "test-bin"
        self.nimcache = self.root / "build" / "nimcache"
        self.bin_dir.mkdir(parents=True)
        self.nimcache.mkdir(parents=True)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def run_script(self, outputs: list[str]) -> subprocess.CompletedProcess:
        report = self.root / "report.json"
        report.write_text(json.dumps({
            "failedActions": [{"id": "nim-c-1", "status": "asFailed",
                               "outputs": outputs}],
            "blockedActions": [],
        }))
        return subprocess.run(
            [sys.executable, str(SCRIPT), str(report), "build/test-bin"],
            cwd=self.root, capture_output=True, text=True, check=False)

    def test_binary_and_nimcache_outputs_drop_the_binary_and_continue(self):
        stale = self.bin_dir / "t_x"
        stale.write_text("an earlier run's binary")
        cache = self.nimcache / "t_x"
        cache.mkdir()
        (cache / "@mt_x.nim.c").write_text("/* generated */")
        done = self.run_script(["build/test-bin/t_x", "build/nimcache/t_x"])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertFalse(stale.exists())
        self.assertIn("test binary NOT BUILT (nim-c-1): build/test-bin/t_x",
                      done.stderr)
        # The nimcache is the compiler's scratch, never executed: left alone.
        self.assertTrue((cache / "@mt_x.nim.c").exists())

    def test_an_output_elsewhere_still_stops_the_suite(self):
        done = self.run_script(["build/test-bin/t_x", "build/other/t_x"])
        self.assertEqual(done.returncode, 1)
        self.assertIn("writes build/other/t_x", done.stderr)

    def test_nimcache_escapes_and_nested_outputs_still_stop_the_suite(self):
        # Only an entry directly in the nimcache directory is the compile's
        # own scratch; a ``../`` escape or a deeper path is "cannot tell",
        # and nothing is deleted when the script stops.
        stale = self.bin_dir / "t_x"
        stale.write_text("an earlier run's binary")
        for other in ("build/nimcache/../t_x", "build/nimcache/t_x/t_x.deps",
                      "build/nimcache"):
            with self.subTest(output=other):
                done = self.run_script(["build/test-bin/t_x", other])
                self.assertEqual(done.returncode, 1, done.stderr)
                self.assertIn(f"writes {other}, not directly in", done.stderr)
                self.assertTrue(stale.exists())

    def test_an_action_with_no_binary_in_the_bin_dir_stops_the_suite(self):
        done = self.run_script(["build/nimcache/t_x"])
        self.assertEqual(done.returncode, 1)
        self.assertIn("records no output in build/test-bin", done.stderr)


if __name__ == "__main__":
    unittest.main()
