"""The release publishes the static add-on binary together with its sandbox launcher.

A `linux.addOnTool` wrapper execs `reprobuild-sandbox-launcher`, which the
apply resolves beside the engine that applies and without which it refuses
to write a tool. On an add-on host that engine is the static `repro`
bootstrap installed into the add-on's store prefix, and bootstrap installs
the launcher there only from beside the binary the operator fetched. So the
release must publish each architecture's launcher with its binary:
`scripts/build_addon_static.sh` builds both, and before this the
`build-addon-static` job attached only `build/addon/<arch>/repro`.

These tests run the checked-in workflow text, unchanged:

- the `plan` job's "Derive matrix and expected asset set" script under node
  (through the harness `test_release_plan_matrix.py` documents), against the
  real `.github/release-platforms.json`: the asset set a tag must publish
  holds both executables of every add-on architecture;
- the `build-addon-static` job's "Build the static add-on binaries" `run:`
  body under bash, in a scratch directory holding what
  `scripts/build_addon_static.sh` leaves in `build/addon/<arch>/`: it must
  produce exactly the add-on assets the plan expects (each with its
  `.sha256`), launcher bytes included, under the job's upload glob.

What is stubbed, and why: `dev-exec` (the dev environment's entry, which
here would run the real cross build) is a script that records its argv and
does nothing; the build outputs are files with distinct bytes. The workflow
text, the platform declaration, node, bash and the filesystem are real.
"""

from pathlib import Path
import fnmatch
import hashlib
import importlib.util
import json
import os
import re
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
PLATFORMS_JSON = ROOT / ".github" / "release-platforms.json"
PIPELINE_YML = ROOT / ".github" / "workflows" / "release-pipeline.yml"
BUILD_STEP = "Build the static add-on binaries"
UPLOAD_STEP = "Upload build artifact"
VERSION = "9.8.7"
LAUNCHER = "reprobuild-sandbox-launcher"

_spec = importlib.util.spec_from_file_location(
    "release_plan_matrix", Path(__file__).with_name("test_release_plan_matrix.py"))
_matrix = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(_matrix)
NODE = _matrix.NODE


def _addon():
    return json.loads(PLATFORMS_JSON.read_text(encoding="utf-8"))["addon_static"]


def _name(template, arch):
    return template.replace("{version}", VERSION).replace("{arch}", arch)


def _job(name):
    text = PIPELINE_YML.read_text(encoding="utf-8")
    start = text.index(f"\n  {name}:\n") + 1
    nxt = re.search(r"\n  [A-Za-z0-9_-]+:\n", text[start + len(f"  {name}:\n"):])
    return text[start:] if nxt is None else text[start: start + len(f"  {name}:\n") + nxt.start() + 1]


def _step(job, name):
    for chunk in re.split(r"\n(?=      - )", job)[1:]:
        if re.search(rf"^      - name: {re.escape(name)}$", chunk, re.M):
            return chunk
    raise AssertionError(f"no step '{name}'")


def _run_body(step):
    m = re.search(r"^        run: \|\n((?:          .*\n|\s*\n)+)", step + "\n", re.M)
    if m is None:
        raise AssertionError(f"step has no `run: |` block:\n{step}")
    return "\n".join(line[10:] for line in m.group(1).splitlines()) + "\n"


class DeclarationTests(unittest.TestCase):
    def test_addon_static_declares_the_launcher_asset(self):
        addon = _addon()
        self.assertIn("launcher_asset", addon,
                      "addon_static publishes no sandbox launcher beside the binary")
        for a in addon["arches"]:
            self.assertNotEqual(_name(addon["launcher_asset"], a), _name(addon["asset"], a))


@unittest.skipIf(NODE is None, "needs node on PATH (the dev shell provides it)")
class PlanTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="repro-test-release-addon-plan-")
        self.addCleanup(tmp.cleanup)
        work = Path(tmp.name)
        self.checkout = work / "checkout"
        (self.checkout / ".github").mkdir(parents=True)
        (self.checkout / "reprobuild.nimble").write_text(f'version       = "{VERSION}"\n')
        self.spec = json.loads(PLATFORMS_JSON.read_text(encoding="utf-8"))
        self.script_path = work / "script.js"
        self.script_path.write_text(
            _matrix._identity._step_script(_matrix._identity._plan_step(_matrix.STEP)),
            encoding="utf-8")
        self.harness_path = work / "harness.js"
        self.harness_path.write_text(_matrix.HARNESS, encoding="utf-8")

    def plan(self):
        (self.checkout / ".github" / "release-platforms.json").write_text(json.dumps(self.spec))
        env = dict(os.environ, FIXTURE_JSON=json.dumps({"ref": f"refs/tags/v{VERSION}"}),
                   SCRIPT_PATH=str(self.script_path), PLATFORM_FILTER="",
                   PKG_SIGNING_CONFIGURED="false", MSI_SIGNING_CONFIGURED="false")
        proc = subprocess.run([NODE, str(self.harness_path)], cwd=self.checkout, env=env,
                              capture_output=True, text=True, check=False)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        return json.loads(proc.stdout)

    def test_a_tag_expects_the_launcher_beside_every_addon_binary(self):
        r = self.plan()
        self.assertIsNone(r["failed"], r)
        assets = r["outputs"]["expected-assets"].splitlines()
        addon = self.spec["addon_static"]
        for a in addon["arches"]:
            self.assertIn(_name(addon["asset"], a), assets)
            self.assertIn(_name(addon.get("launcher_asset", "<none>"), a), assets,
                          f"a release would publish no sandbox launcher for {a}")

    def test_a_declaration_without_the_launcher_is_refused(self):
        self.spec["addon_static"].pop("launcher_asset", None)
        r = self.plan()
        self.assertIsNotNone(r["failed"], "the plan accepted an add-on binary without its launcher")
        self.assertIn("launcher_asset", r["failed"])


class BuildStepTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="repro-test-release-addon-build-")
        self.addCleanup(tmp.cleanup)
        self.work = Path(tmp.name)
        self.addon = _addon()
        self.arches = list(self.addon["arches"])
        self.bytes = {}
        for a in self.arches:
            d = self.work / "build" / "addon" / a
            d.mkdir(parents=True)
            for exe in ("repro", LAUNCHER):
                data = f"{exe} for {a}\n".encode()
                (d / exe).write_bytes(data)
                self.bytes[(a, exe)] = data
        stub = self.work / "stub-bin"
        stub.mkdir()
        self.calls = self.work / "dev-exec.calls"
        (stub / "dev-exec").write_text(
            "#!/usr/bin/env bash\nprintf '%s\\n' \"$*\" >> " + str(self.calls) + "\n")
        (stub / "dev-exec").chmod(0o755)
        job = _job("build-addon-static")
        body = _run_body(_step(job, BUILD_STEP))
        self.upload_glob = re.search(r"^          path: (\S+)$", _step(job, UPLOAD_STEP), re.M).group(1)
        env = dict(os.environ, VERSION=VERSION, ARCHES=" ".join(self.arches),
                   PATH=f"{stub}{os.pathsep}{os.environ['PATH']}")
        self.proc = subprocess.run(["bash", "-c", body], cwd=self.work, env=env,
                                   capture_output=True, text=True, check=False)

    def uploaded(self):
        return sorted(p.name for p in self.work.iterdir()
                      if p.is_file() and fnmatch.fnmatch(p.name, self.upload_glob))

    def test_the_step_runs_the_build_script_once(self):
        self.assertEqual(self.proc.returncode, 0, self.proc.stderr)
        self.assertEqual(self.calls.read_text().splitlines(),
                         ["bash scripts/build_addon_static.sh " + " ".join(self.arches)])

    def test_the_uploaded_set_is_both_executables_of_every_architecture(self):
        self.assertEqual(self.proc.returncode, 0, self.proc.stderr)
        expected = []
        for a in self.arches:
            for key in ("asset", "launcher_asset"):
                name = _name(self.addon.get(key, "<none>"), a)
                expected += [name, name + ".sha256"]
        self.assertEqual(self.uploaded(), sorted(expected))

    def test_the_launcher_asset_is_the_launcher_built_with_the_binary(self):
        self.assertEqual(self.proc.returncode, 0, self.proc.stderr)
        for a in self.arches:
            for key, exe in (("asset", "repro"), ("launcher_asset", LAUNCHER)):
                name = _name(self.addon.get(key, "<none>"), a)
                published = self.work / name
                self.assertTrue(published.is_file(), f"{name} is not published")
                self.assertEqual(published.read_bytes(), self.bytes[(a, exe)])
                digest = hashlib.sha256(self.bytes[(a, exe)]).hexdigest()
                self.assertEqual((self.work / (name + ".sha256")).read_text().split(),
                                 [digest, name])


if __name__ == "__main__":
    unittest.main()
