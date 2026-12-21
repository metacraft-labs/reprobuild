"""A borrowed toolchain must not install another project's repository hooks."""

from pathlib import Path
import os
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
PROBE = ROOT / "scripts/is_reprobuild_checkout.sh"
MARKERS = ("flake.nix", "repro.nim", "scripts/pre_commit_hook_handoff.sh")


@unittest.skipIf(os.name == "nt", "Nix dev-shell hooks execute on Unix hosts")
class DevShellHookScopeTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="repro-hook-scope-")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.bash = shutil.which("bash")
        self.assertIsNotNone(self.bash, "Bash is required by this shell-hook test")

    def git(self, *arguments):
        subprocess.run(["git", *arguments], cwd=self.root, check=True,
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE)

    def initialize(self, tracked=True):
        self.git("init", "-q")
        for name in MARKERS:
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("fixture\n", encoding="ascii")
        if tracked:
            self.git("add", "--", *MARKERS)

    def allowed(self, cwd=None):
        result = subprocess.run([self.bash, str(PROBE)], cwd=cwd or self.root,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.assertEqual(result.stdout, b"")
        self.assertEqual(result.stderr, b"")
        return result.returncode == 0

    def test_own_checkout_allows_repository_hooks(self):
        self.initialize()
        self.assertTrue(self.allowed())

    def test_foreign_repository_is_untouched(self):
        self.git("init", "-q")
        self.assertFalse(self.allowed())

    def test_untracked_lookalike_is_not_a_checkout(self):
        self.initialize(tracked=False)
        self.assertFalse(self.allowed())

    def test_subdirectory_cannot_receive_root_configuration(self):
        self.initialize()
        self.assertFalse(self.allowed(self.root / "scripts"))

    def test_subdirectory_of_a_linked_worktree_inside_a_hook_is_refused(self):
        # SEC-1015: Git exports GIT_DIR (and GIT_INDEX_FILE) to a hook running
        # in a linked worktree, and with GIT_DIR set `rev-parse
        # --show-toplevel` answers the current directory. The commit-time
        # lint enters the dev shell from <worktree>/scripts inside the
        # pre-commit hook, so the probe must still refuse there.
        self.initialize()
        self.git("-c", "user.email=t@example.invalid", "-c", "user.name=T",
                 "commit", "-q", "--no-verify", "-m", "fixture")
        worktree = self.root / "linked"
        self.git("worktree", "add", "-q", str(worktree))
        git_dir = subprocess.run(
            ["git", "-C", str(worktree), "rev-parse", "--absolute-git-dir"],
            check=True, stdout=subprocess.PIPE, text=True).stdout.strip()
        env = dict(os.environ, GIT_DIR=git_dir,
                   GIT_INDEX_FILE=os.path.join(git_dir, "index"), GIT_PREFIX="")
        result = subprocess.run([self.bash, str(PROBE)],
                                cwd=worktree / "scripts", env=env,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.assertNotEqual(result.returncode, 0)
        # Control: the worktree's own top level, in the same environment.
        result = subprocess.run([self.bash, str(PROBE)], cwd=worktree, env=env,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.assertEqual(result.returncode, 0)

    def test_probe_runs_git_without_injected_configuration(self):
        # SEC-1015: `git -c <key>=<value> commit` reaches the hook as
        # GIT_CONFIG_PARAMETERS, and GIT_CONFIG_COUNT / GIT_CONFIG_KEY_<n> /
        # GIT_CONFIG_VALUE_<n> inject configuration the same way; either
        # changes what every `git` the probe runs reads. A `git` first on
        # PATH records the GIT_* environment of each call it receives (other
        # than the scrub's own `rev-parse --local-env-vars`, which runs
        # before anything is dropped) and hands it to the real one.
        self.initialize()
        real_git = shutil.which("git")
        stubs = self.root / "stub-bin"
        stubs.mkdir()
        log = self.root / "git-env.log"
        wrapper = stubs / "git"
        wrapper.write_text(
            "#!/bin/sh\n"
            'case "$*" in "rev-parse --local-env-vars") ;; *)\n'
            f'  {{ echo "call: $*"; env | grep "^GIT_"; }} >> "{log}" ;;\n'
            "esac\n"
            f'exec "{real_git}" "$@"\n', encoding="ascii")
        wrapper.chmod(0o755)
        injected = dict(
            GIT_CONFIG_PARAMETERS="'safe.directory'='*'",
            GIT_CONFIG_COUNT="2",
            GIT_CONFIG_KEY_0="safe.directory", GIT_CONFIG_VALUE_0="*",
            GIT_CONFIG_KEY_1="core.worktree", GIT_CONFIG_VALUE_1=str(self.root),
            GIT_GRAFT_FILE=str(self.root / "grafts"),
            GIT_REPLACE_REF_BASE="refs/elsewhere/",
            GIT_NO_REPLACE_OBJECTS="1",
            GIT_SHALLOW_FILE=str(self.root / "shallow"))
        env = dict(os.environ, PATH=f"{stubs}{os.pathsep}{os.environ['PATH']}",
                   **injected)
        # Control: the recorder does see the injection when nothing drops it.
        subprocess.run(["git", "rev-parse", "--show-toplevel"], cwd=self.root,
                       env=env, check=True, stdout=subprocess.PIPE)
        recorded = log.read_text(encoding="ascii")
        for name in injected:
            self.assertIn(f"{name}=", recorded)
        log.unlink()
        result = subprocess.run([self.bash, str(PROBE)], cwd=self.root, env=env,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.assertEqual(result.returncode, 0, result.stderr)
        recorded = log.read_text(encoding="ascii")
        self.assertIn("call: rev-parse --show-toplevel", recorded)
        for name in injected:
            self.assertNotIn(f"{name}=", recorded)

    def test_non_repository_is_untouched(self):
        self.assertFalse(self.allowed())

    def test_guard_encloses_the_hook_installer_and_dispatcher_assertion(self):
        flake = (ROOT / "flake.nix").read_text(encoding="utf-8")
        # The default shell's hook is the one the repository guard opens.
        hook = flake[flake.index("devShells"):]
        guard = hook.index("${./scripts/is_reprobuild_checkout.sh}; then")
        installer = hook.index("${./scripts/install-git-hooks.sh}")
        # The dispatcher assertion lives in a script the hook runs.
        ensure = hook.index("${./scripts/assert-managed-hooks.sh}")
        end = hook.index("\n              fi", ensure)
        self.assertLess(guard, installer)
        self.assertLess(installer, ensure)
        self.assertLess(ensure, end)

    def test_upstream_installer_is_not_used(self):
        # git-hooks.nix's installer refuses to replace the committed
        # .pre-commit-config.yaml and then installs no hook at all.
        flake = (ROOT / "flake.nix").read_text(encoding="utf-8")
        shells = flake[flake.index("devShells"):]
        self.assertNotIn("pre-commit-check.shellHook", shells)
        self.assertNotIn("installationScript", shells)

if __name__ == "__main__":
    unittest.main()
