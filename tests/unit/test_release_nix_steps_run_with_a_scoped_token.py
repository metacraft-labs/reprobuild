"""Every Nix step of a release leg runs with a token of its own, scoped by name.

`build-release` runs Nix in its Bootstrap, its Build and every check and
packaging step after them. Nix sends the job's GitHub token on each fetch from
github.com, and an App installation token lives one hour
(https://docs.github.com/en/apps/creating-github-apps/authenticating-with-a-github-app/generating-an-installation-access-token-for-a-github-app),
while one release leg runs for many hours. So each such step is a call of
`metacraft-labs/metacraft-github-actions/refresh-build-auth` that names the
command (`run:`) and the repositories the token may read (`repositories:`).
The action mints a token for that command alone, hands it to the command's
environment only, and revokes it when the command ends; no process holding
the App key runs beside the command. A call with neither input runs in the
action's compatibility mode instead, which mints a token for every repository
the App can see and leaves it to the job's later steps. These tests refuse
that form, and any POSIX step that runs Nix outside such a call.

Every flake input, sibling source and nixpkgs tarball those steps fetch from
github.com is public, so the token is needed only to make the fetches
authenticated; `reprobuild`, the calling repository, is the least the action
accepts. A private repository a step comes to read must be added to that
step's list by name, and `EXPECTED_REPOSITORIES` with it.

Windows legs run no Nix (there is no `dev-exec` on windows-diy), so steps
limited to Windows are left out.

No mocks: the tests read the checked-in workflow text. The reader is
deliberately small, as in test_release_pipeline_identity.py. It cuts jobs at
the next top-level job and steps at the next `      - ` item, reads a step's
`with:` inputs at their indentation (a `|` block to its end), and ignores
comment lines when it looks for Nix. The repository's lint runs actionlint
over the same file, so a structurally broken workflow cannot reach these
tests.

The script of every call (`with: run:`) is an action input, which
actionlint does not hand to shellcheck as it does a step's own `run:`. So
these tests run shellcheck over each such script themselves, as bash (the
action runs it with `bash -eo pipefail -c`), and fail on any finding at
warning level or above. shellcheck must be on PATH (the dev shell and the
`just lint` hook carry it); without it the test fails rather than skips.

Every job that runs setup-dev-env mints the token it clones siblings with
(`build-release`, `build-addon-static`). Each of those mints names exactly
the private repositories of `.github/sibling-repos` and this one.

What the reader cannot see, by construction: Nix started through a variable
(`$n build`), through another tool (`just <recipe>`, a repository script), or
inside a remote action. A step of that kind must name its Nix use in its own
text to be held to the rule. A local action is read from its `action.yml`. It errs the other way on prose that names Nix as
a word (`echo "install nix"`), which only asks for one call more.
"""

from pathlib import Path
import re
import shutil
import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[2]
PIPELINE_YML = ROOT / ".github" / "workflows" / "release-pipeline.yml"
JOB = "build-release"
REFRESH = "metacraft-labs/metacraft-github-actions/refresh-build-auth@"
APP_ID = "${{ secrets.CI_TOKEN_PROVIDER_APP_ID }}"
APP_KEY = "${{ secrets.CI_TOKEN_PROVIDER_PRIVATE_KEY }}"
EXPECTED_REPOSITORIES = "reprobuild"
# The private repositories of .github/sibling-repos. Privacy is not in the
# file, so a sibling that turns private must be added here and to the job's
# first token, whose list is these and this repository.
PRIVATE_SIBLINGS = {"codetracer-native-recorder", "infra"}
WINDOWS_ONLY = "matrix.os-name == 'windows'"
# Steps the rule must reach, as a floor for the reader: the two long ones and
# the check whose 401 lost v0.2.37. A rename must update this, which is the
# point.
MUST_BE_SCOPED = {
    "Bootstrap (POSIX)",
    "Build (POSIX)",
    "Verify the archive builds a project from its own sources (POSIX)",
}
# A Nix command: `dev-exec`, or any `nix` / `nix-*` command word (nix build,
# nix --extra-experimental-features ..., nix-shell, nix-build, nix-store),
# also behind a path (`/nix/var/nix/profiles/default/bin/nix`), in quotes, or
# as a variable's default (`${NIX:-nix}`). Not a word that only contains it
# (`nixpkgs#dpkg`, `--tool-provisioning=nix`, `/nix/store/...`).
NIX = re.compile(
    r"(?:(?<![\w.=#:/-])|(?<=/)|(?<=:-))(?:dev-exec|nix(?:-[a-z]+)*)(?=[\s;)|&\"'}]|$)", re.M)
# A local action (`uses: ./...`, quoted or not): the reader reads its
# `action.yml` and holds the step to what that file runs. One it cannot find
# is taken to run Nix.
LOCAL_ACTION = re.compile(r"^(?:      - |        )uses: [\"']?\./([^\"'\s]*)", re.M)


def _job(text: str, name: str) -> str:
    body = text[text.index("\njobs:\n") + len("\njobs:\n"):]
    heads = list(re.finditer(r"^  ([A-Za-z0-9_-]+):\n", body, re.M))
    for i, head in enumerate(heads):
        if head.group(1) == name:
            end = heads[i + 1].start() if i + 1 < len(heads) else len(body)
            return body[head.start():end]
    raise AssertionError(f"no job {name!r} in {PIPELINE_YML.name}")


def _steps(job: str) -> list:
    """[(name, step text)], each step from its `      - ` line on."""
    steps = []
    for step in re.split(r"\n(?=      - )", job)[1:]:
        m = re.search(r"^      - name: (.*)$", step, re.M) or \
            re.search(r"^        name: (.*)$", step, re.M)
        steps.append((m.group(1).strip() if m else "", step))
    return steps


def _field(step: str, key: str):
    m = re.search(r"^(?:      - |        )" + re.escape(key) + r": (.*)$", step, re.M)
    return m.group(1).strip() if m else None


def _with(step: str) -> dict:
    """The step's `with:` inputs; a `|` block input is its lines, unindented."""
    m = re.search(r"^        with:\n((?:(?:          .*)?\n)*)", step + "\n", re.M)
    inputs, block = {}, None
    for line in (m.group(1).splitlines() if m else []):
        km = re.match(r"^          ([A-Za-z0-9_-]+):\s*(.*)$", line)
        if km:
            block = None
            value = km.group(2).strip()
            if value in ("|", "|-", ">", ">-"):
                block = km.group(1)
                inputs[block] = ""
            else:
                inputs[km.group(1)] = value
        elif block is not None:
            inputs[block] += line[12:] + "\n"
    return inputs


def _is_refresh(step: str) -> bool:
    return (_field(step, "uses") or "").startswith(REFRESH)


def _code(text: str) -> str:
    # Neither comment lines nor a step's name make it run Nix.
    return "\n".join(line for line in text.splitlines()
                     if not line.lstrip().startswith("#")
                     and not re.match(r"^(?:      - |        )name: ", line))


def _local_action_runs_nix(path: str) -> bool:
    for name in ("action.yml", "action.yaml"):
        action = ROOT / path / name
        if action.is_file():
            return bool(NIX.search(_code(action.read_text(encoding="utf-8"))))
    return True


def _runs_nix(text: str) -> bool:
    code = _code(text)
    if NIX.search(code):
        return True
    return any(_local_action_runs_nix(m.group(1)) for m in LOCAL_ACTION.finditer(code))


def _windows_only(step: str) -> bool:
    return (_field(step, "if") or "") == WINDOWS_ONLY


def _secrets(step: str) -> set:
    """Every `secrets.<NAME>` the step's text names."""
    return set(re.findall(r"\$\{\{\s*secrets\.([A-Za-z0-9_]+)\s*\}\}", _code(step)))


def _first_token_repositories(text: str, job: str = JOB) -> list:
    mint = [step for _, step in _steps(_job(text, job))
            if (_field(step, "uses") or "").startswith("actions/create-github-app-token@")]
    if len(mint) != 1:
        raise AssertionError(f"{job} has {len(mint)} create-github-app-token steps, not one")
    return _with(mint[0]).get("repositories", "").split()


def _jobs(text: str) -> list:
    body = text[text.index("\njobs:\n") + len("\njobs:\n"):]
    return re.findall(r"^  ([A-Za-z0-9_-]+):\n", body, re.M)


def _setup_dev_env_jobs(text: str) -> list:
    return [job for job in _jobs(text)
            if any((_field(step, "uses") or "").startswith(
                "metacraft-labs/metacraft-github-actions/setup-dev-env@")
                for _, step in _steps(_job(text, job)))]


SHELLCHECK_SEVERITY = "warning"


def _shellcheck(script: str) -> str:
    """shellcheck's findings at SHELLCHECK_SEVERITY or above, as bash.

    `${{ ... }}` is replaced first, the way GitHub substitutes it before the
    script runs; the placeholder is a plain word.
    """
    exe = shutil.which("shellcheck")
    if exe is None:
        raise AssertionError("shellcheck is not on PATH; the dev shell and the `just lint` hook carry it")
    text = re.sub(r"\$\{\{.*?\}\}", "GITHUB_EXPRESSION", script)
    done = subprocess.run([exe, "--shell=bash", f"--severity={SHELLCHECK_SEVERITY}",
                           "--format=gcc", "-"],
                          input=text, capture_output=True, text=True)
    if done.returncode not in (0, 1):
        raise AssertionError(f"shellcheck failed to run: {done.stderr}")
    return done.stdout


def _sibling_repositories() -> list:
    lines = (ROOT / ".github" / "sibling-repos").read_text(encoding="utf-8").splitlines()
    return [line.split("=")[0].strip() for line in lines
            if line.strip() and not line.lstrip().startswith("#")]


def _bare_nix_steps(text: str) -> list:
    """Names of POSIX steps that run Nix themselves, outside a scoped call."""
    return [name for name, step in _steps(_job(text, JOB))
            if not _is_refresh(step) and not _windows_only(step) and _runs_nix(step)]


def _refresh_calls(text: str) -> list:
    return [(name, step) for name, step in _steps(_job(text, JOB)) if _is_refresh(step)]


class ReleaseNixStepsRunWithAScopedToken(unittest.TestCase):
    def setUp(self):
        self.text = PIPELINE_YML.read_text(encoding="utf-8")
        self.calls = _refresh_calls(self.text)

    def test_the_reader_finds_the_scoped_nix_steps(self):
        # Anti-vacuity: the rules below loop over what the reader finds.
        found = {name for name, step in self.calls if _runs_nix(_with(step).get("run", ""))}
        self.assertTrue(MUST_BE_SCOPED <= found, f"the reader found only {sorted(found)}")
        self.assertGreaterEqual(len(found), 8, sorted(found))

    def test_no_posix_step_runs_nix_outside_a_scoped_call(self):
        self.assertEqual(_bare_nix_steps(self.text), [])

    def test_no_call_uses_the_compatibility_mode(self):
        for name, step in self.calls:
            inputs = _with(step)
            self.assertTrue(inputs.get("run", "").strip(), f"{name!r} names no command (`run:`)")
            self.assertTrue(inputs.get("repositories", "").strip(),
                            f"{name!r} names no repositories (`repositories:`)")

    def test_every_call_names_only_the_expected_repositories(self):
        for name, step in self.calls:
            self.assertEqual(_with(step).get("repositories"), EXPECTED_REPOSITORIES, name)

    def test_every_call_mints_with_the_ci_token_provider_app_for_reading(self):
        for name, step in self.calls:
            inputs = _with(step)
            self.assertEqual(inputs.get("app-id"), APP_ID, name)
            self.assertEqual(inputs.get("private-key"), APP_KEY, name)
            self.assertIn(inputs.get("contents-permission", "read"), ("read",), name)
            self.assertEqual(inputs.get("permissions", ""), "", name)

    def test_no_call_holds_a_secret_beside_the_app_key(self):
        # The mint step of the action runs with the calling step's `env:`, so
        # a secret there would sit beside the App key. The installer's signing
        # and notary secrets stay in a step of their own.
        for name, step in self.calls:
            self.assertEqual(_secrets(step), {"CI_TOKEN_PROVIDER_APP_ID", "CI_TOKEN_PROVIDER_PRIVATE_KEY"}, name)
        signing = [name for name, step in _steps(_job(self.text, JOB))
                   if "REPRO_PKG_SIGNING_P12_BASE64" in _secrets(step)]
        self.assertEqual(len(signing), 1, signing)

    def test_the_first_token_names_the_private_siblings_and_this_repository(self):
        siblings = _sibling_repositories()
        self.assertGreater(len(siblings), 10, siblings)
        self.assertLessEqual(PRIVATE_SIBLINGS, set(siblings))
        named = _first_token_repositories(self.text)
        self.assertEqual(len(named), len(set(named)), named)
        self.assertEqual(set(named), {"reprobuild", *PRIVATE_SIBLINGS})

    def test_every_job_that_clones_siblings_names_the_same_repositories(self):
        jobs = _setup_dev_env_jobs(self.text)
        self.assertEqual(set(jobs), {"build-release", "build-addon-static"}, jobs)
        for job in jobs:
            named = _first_token_repositories(self.text, job)
            self.assertEqual(len(named), len(set(named)), (job, named))
            self.assertEqual(set(named), {"reprobuild", *PRIVATE_SIBLINGS}, job)

    def test_every_call_script_passes_shellcheck(self):
        scripts = [(name, _with(step).get("run", "")) for name, step in self.calls]
        self.assertEqual(len(scripts), 9, [name for name, _ in scripts])
        for name, script in scripts:
            self.assertTrue(script.strip(), name)
            self.assertEqual(_shellcheck(script), "", name)

    def test_shellcheck_sees_a_fragile_script(self):
        # Negative control for the test above: a finding at error level in a
        # call script, and one at warning level.
        name, step = self.calls[0]
        script = _with(step)["run"]
        self.assertIn("SC2045", _shellcheck(script + "for f in $(ls); do echo \"$f\"; done\n"))
        self.assertIn("SC2154", _shellcheck(script + 'echo "$never_assigned_9f2"\n'))

    def test_the_rules_see_a_secret_in_a_call_and_an_unnamed_first_token(self):
        # Negative controls for the two tests above.
        name, step = self.calls[0]
        with_secret = step.replace("        with:\n",
                                   "        env:\n          K: ${{ secrets.REPRO_NOTARY_API_KEY_P8 }}\n        with:\n", 1)
        self.assertIn("REPRO_NOTARY_API_KEY_P8", _secrets(with_secret))
        unnamed = re.sub(r"\n          repositories: \|\n(?:            [^\n]*\n)+", "\n", self.text, count=1)
        self.assertNotEqual(unnamed, self.text, "the control found no repositories list to remove")
        self.assertEqual(_first_token_repositories(unnamed), [])

    def test_the_rules_see_a_bare_nix_step_and_a_compatibility_call(self):
        # Negative controls. (1) The Build turned back into a plain step must
        # be found running Nix outside a call. (2) A call without
        # `repositories:` must be found in compatibility mode.
        build = dict(self.calls)["Build (POSIX)"]
        run = _with(build)["run"]
        bare = ("      - name: Build (POSIX)\n        if: matrix.os-name != 'windows'\n"
                "        shell: bash\n        run: |\n" +
                "".join("          " + line + "\n" for line in run.splitlines()))
        stripped = self.text.replace(build, bare.rstrip("\n"), 1)
        self.assertNotEqual(stripped, self.text, "the control found no Build call to replace")
        self.assertIn("Build (POSIX)", _bare_nix_steps(stripped))
        unscoped = re.sub(r"\n          repositories: [^\n]*", "", build, count=1)
        self.assertNotEqual(unscoped, build, "the control found no repositories input to remove")
        self.assertFalse(_with(unscoped).get("repositories", "").strip())

    def test_the_reader_knows_a_nix_step_when_it_sees_one(self):
        def step(body):
            return "      - name: x\n        run: |\n          " + body + "\n"
        for runs in ("dx nix shell nixpkgs#rpm -c true", "nix build .#x", "nix-build -A x",
                     "nix-shell -p hello --run true", "nix-store -r /nix/store/x",
                     "nix --extra-experimental-features nix-command build", "nix profile list",
                     "(cd x && dev-exec true)", "nix",
                     "/nix/var/nix/profiles/default/bin/nix build", "${NIX:-nix} build",
                     '"nix" build'):
            self.assertTrue(_runs_nix(step(runs)), runs)
        # A local action this checkout does not have counts as running Nix;
        # one it has is judged by its own file.
        self.assertTrue(_runs_nix("      - name: x\n        uses: ./.github/actions/absent-x\n"))
        self.assertTrue(_runs_nix('      - name: x\n        uses: "./.github/actions/absent-x"\n'))
        self.assertFalse(_runs_nix("      - name: x\n        uses: ./.github/actions/setup-repro-publish\n"))
        self.assertTrue(_runs_nix("      - run: nix build .#x\n"))
        for idle in ("# dev-exec is not run", "echo nixpkgs#dpkg", "repro build --tool-provisioning=nix",
                     "cp unix.txt out", "ls /nix/store/x", "true"):
            self.assertFalse(_runs_nix(step(idle)), idle)
        self.assertFalse(_runs_nix("      - name: nix build\n        run: true\n"))


if __name__ == "__main__":
    unittest.main()
