"""The bootstrap phases' cache-key gates, run by the suite.

The gates are shell scripts under tests/integration/binary_cache/, and a gate
nothing runs proves nothing (scripts/list_standalone_shell_gates.sh). This
module runs the ones that hold the bootstrap phases' cache keys to
recipes/cache/CACHE-KEY-SCHEMA.md, "Determination rules per R4-R9 phase":

  * t_a3_bootstrap_key_covers_patches_and_env.sh: a phase's key covers the
    patches and archives it reads, its environment and its earlier phases;
  * t_a3_bootstrap_key_file_follows_output.sh: the key file a phase leaves
    for the next one stands beside a finished or restored output, and only
    there.

Each gate runs the phase scripts themselves on stand-in inputs, through the
cache client CLI that the suite's `.#test-helpers` collection builds into
build/test-bin. Without that CLI a gate fails and says how to build it; it
does not pass on nothing. Linux only, as the gates are.
"""

import os
import subprocess
import sys
import unittest
from pathlib import Path


REPO = Path(__file__).resolve().parents[2]
GATES = REPO / "tests/integration/binary_cache"
TEST_BIN = REPO / "build/test-bin"
GATE_TIMEOUT_SECONDS = 300


def first_file(*candidates):
    return next((path for path in candidates if path.is_file()), None)


@unittest.skipUnless(sys.platform.startswith("linux"),
                     "the bootstrap phase scripts and their gates are Linux-only")
class BootstrapCacheKeyGates(unittest.TestCase):
    def run_gate(self, name):
        cli = first_file(TEST_BIN / "repro_binary_cache_client_cli",
                         TEST_BIN / "repro_binary_cache_client_cli.exe")
        self.assertIsNotNone(
            cli, f"no cache client CLI in {TEST_BIN}; build it with "
            "`repro build .#test-helpers` (as `just test` does) or "
            "`nim c -o:build/test-bin/repro_binary_cache_client_cli "
            "libs/repro_binary_cache_client/tests/repro_binary_cache_client_cli.nim`")
        environment = dict(os.environ)
        # The suite's `.#test-helpers` builds the daemon without the `.exe`
        # that lib/common.sh looks for by default.
        daemon = first_file(TEST_BIN / "repro_binary_cache",
                            TEST_BIN / "repro_binary_cache.exe")
        if daemon is not None and "A2_DAEMON_BINARY" not in environment:
            environment["A2_DAEMON_BINARY"] = str(daemon)
        result = subprocess.run(
            ["bash", str(GATES / name)], cwd=REPO, env=environment,
            stdin=subprocess.DEVNULL, capture_output=True, text=True,
            timeout=GATE_TIMEOUT_SECONDS)
        self.assertEqual(
            result.returncode, 0,
            f"{name} exited {result.returncode}\n--- stdout\n{result.stdout}"
            f"--- stderr\n{result.stderr}")
        self.assertIn(f"PASS: {name.removesuffix('.sh')}", result.stdout)

    def test_key_covers_patches_archives_environment_and_earlier_phases(self):
        self.run_gate("t_a3_bootstrap_key_covers_patches_and_env.sh")

    def test_key_file_stands_beside_a_finished_or_restored_output(self):
        self.run_gate("t_a3_bootstrap_key_file_follows_output.sh")


if __name__ == "__main__":
    unittest.main()
