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

    # ---- scripts/install-git-hooks.sh in a linked worktree --------------------

    def installer_fixture(self):
        """A committed checkout with a config asking for two hook types, a
        Reprobuild dispatcher in the pre-commit slot, and a linked worktree."""
        self.git("init", "-q")
        (self.root / ".pre-commit-config.yaml").write_text(
            "default_install_hook_types: [pre-commit, pre-push]\nrepos: []\n",
            encoding="ascii")
        self.git("add", ".pre-commit-config.yaml")
        self.git("-c", "user.email=t@example.invalid", "-c", "user.name=T",
                 "commit", "-q", "--no-verify", "-m", "fixture")
        hooks = self.root / ".git" / "hooks"
        for sample in hooks.glob("*.sample"):
            sample.unlink()
        dispatcher = hooks / "pre-commit"
        dispatcher.write_text("#!/bin/sh\n# reprobuild hook dispatcher protocol=2\n",
                              encoding="ascii")
        dispatcher.chmod(0o755)
        worktree = self.root / "linked"
        self.git("worktree", "add", "-q", str(worktree))
        return hooks, worktree

    @staticmethod
    def hook_bytes(hooks):
        return {path.name: path.read_bytes() for path in sorted(hooks.iterdir())
                if path.is_file()}

    def install(self, cwd, env=None):
        return subprocess.run(
            [self.bash, str(ROOT / "scripts/install-git-hooks.sh"),
             str(self.root / "fake pre-commit")],
            cwd=cwd, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True)

    def test_installer_in_a_linked_worktree_writes_no_shared_hook(self):
        # SEC-1015: a linked worktree's hooks directory is the main
        # checkout's. Writing the pre-commit framework's hooks from there
        # makes every worktree run this one's pre-commit, so the installer
        # only reports what it would write.
        hooks, worktree = self.installer_fixture()
        before = self.hook_bytes(hooks)
        result = self.install(worktree)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.hook_bytes(hooks), before)
        for target in ("pre-commit.repro-local", "pre-push"):
            self.assertIn(f"not writing {hooks / target} ", result.stderr)
        # The same from inside a hook running in the worktree, where Git
        # exports GIT_DIR (and GIT_INDEX_FILE) naming the worktree's git
        # directory.
        git_dir = subprocess.run(
            ["git", "-C", str(worktree), "rev-parse", "--absolute-git-dir"],
            check=True, stdout=subprocess.PIPE, text=True).stdout.strip()
        env = dict(os.environ, GIT_DIR=git_dir,
                   GIT_INDEX_FILE=os.path.join(git_dir, "index"), GIT_PREFIX="")
        result = self.install(worktree, env)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.hook_bytes(hooks), before)

    def test_installer_in_the_main_checkout_installs(self):
        # Control for the linked-worktree case: the same fixture, run from the
        # main checkout, writes both hooks.
        hooks, _ = self.installer_fixture()
        before = self.hook_bytes(hooks)
        result = self.install(self.root)
        self.assertEqual(result.returncode, 0, result.stderr)
        after = self.hook_bytes(hooks)
        self.assertEqual(after["pre-commit"], before["pre-commit"])
        marker = b"# git-hooks: generated by scripts/install-git-hooks.sh"
        for target in ("pre-commit.repro-local", "pre-push"):
            self.assertIn(target, after)
            self.assertIn(marker, after[target])

    # ---- scripts/pre_push_suite_checks.sh inside a real `git push` ----------

    def pre_push_fixture(self, script_text):
        """A checkout carrying pre_push_suite_checks.sh (as given), the real
        git_hook_env.sh and a stand-in rooted_dev_shell.sh whose exec records
        what the dev shell would start with; a linked worktree of it; a bare
        remote; and a pre-push hook running the script."""
        self.git("init", "-q")
        scripts = self.root / "scripts"
        (scripts / "lib").mkdir(parents=True)
        (scripts / "pre_push_suite_checks.sh").write_text(script_text, encoding="utf-8")
        shutil.copy(ROOT / "scripts/lib/git_hook_env.sh", scripts / "lib/git_hook_env.sh")
        (scripts / "lib/rooted_dev_shell.sh").write_text(
            'rooted_dev_shell_profile() { printf \'%s\\n\' "$1/profile"; }\n'
            "rooted_dev_shell_exec() {\n"
            '  { env | grep "^GIT_" || :; printf \'answer: \'\n'
            '    git -C "$SEC1015_PROBE_REPO" rev-parse --absolute-git-dir; } >"$SEC1015_PROBE_LOG" 2>&1\n'
            "  exit 0\n"
            "}\n", encoding="ascii")
        self.git("add", "-A")
        self.git("-c", "user.email=t@example.invalid", "-c", "user.name=T",
                 "commit", "-q", "--no-verify", "-m", "fixture")
        hooks = self.root / ".git" / "hooks"
        for sample in hooks.glob("*.sample"):
            sample.unlink()
        hook = hooks / "pre-push"
        hook.write_text('#!/bin/sh\nexec bash "$PWD/scripts/pre_push_suite_checks.sh"\n',
                        encoding="ascii")
        hook.chmod(0o755)
        worktree = self.root / "linked"
        self.git("worktree", "add", "-q", "-b", "work", str(worktree))
        remote = self.root / "remote.git"
        self.git("init", "-q", "--bare", str(remote))
        probe_repo = self.root / "probe repository"
        self.git("init", "-q", str(probe_repo))
        return hooks, worktree, remote, probe_repo

    def push_from_worktree(self, script_text):
        hooks, worktree, remote, probe_repo = self.pre_push_fixture(script_text)
        log = self.root / "probe.log"
        before = self.hook_bytes(hooks)
        env = dict(os.environ, SEC1015_PROBE_LOG=str(log),
                   SEC1015_PROBE_REPO=str(probe_repo))
        result = subprocess.run(
            ["git", "-C", str(worktree), "-c", "sec1015.injected=yes",
             "push", "-q", str(remote), "HEAD:refs/heads/work"],
            env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.hook_bytes(hooks), before)
        return log.read_text(encoding="utf-8"), probe_repo

    def test_pre_push_checks_enter_the_shell_without_the_hooks_git_env(self):
        # SEC-1015: the push-time checks enter the dev shell from scripts/ as
        # the commit-time lint does, so they must drop the repository
        # bindings Git exports to the pre-push hook first. The shell is a
        # stand-in that records its environment and asks `git -C` about a
        # repository of its own.
        script = (ROOT / "scripts/pre_push_suite_checks.sh").read_text(encoding="utf-8")
        recorded, probe_repo = self.push_from_worktree(script)
        self.assertIn(f"answer: {probe_repo / '.git'}\n", recorded)
        for name in ("GIT_DIR=", "GIT_INDEX_FILE=", "GIT_PREFIX=",
                     "GIT_CONFIG_PARAMETERS=", "GIT_WORK_TREE="):
            self.assertNotIn(name, recorded)

    def test_pre_push_probe_sees_the_hooks_git_env_without_the_scrub(self):
        # Control: the same push with the scrub taken out of the script. The
        # stand-in shell then starts with the hook's bindings, so the probe
        # above can tell the two apart.
        script = (ROOT / "scripts/pre_push_suite_checks.sh").read_text(encoding="utf-8")
        self.assertEqual(script.count("\nscrub_git_hook_env\n"), 1)
        recorded, _ = self.push_from_worktree(
            script.replace("\nscrub_git_hook_env\n", "\n"))
        self.assertIn("GIT_CONFIG_PARAMETERS=", recorded)
        self.assertIn("GIT_DIR=", recorded)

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
