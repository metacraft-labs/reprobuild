## `uvLockedGroupEnv`: a PEP 517 build backend provisioned from one
## dependency group of a real `uv.lock`, run with the real `uv` and the real
## Python interpreter. No mock stands in for either.
##
## The fixture is a complete, offline Python package world: a minimal PEP 517
## backend (`fixture_backend`) built as a real wheel, a PEP 503 simple index
## for it with the wheel's `#sha256=` fragment
## (https://peps.python.org/pep-0503/), and a consumer project whose
## `[build-system]` names that backend, whose `build` dependency group lists
## it and whose only index is that one. `uv lock` resolves the group into a
## real `uv.lock` carrying the wheel's SHA-256, and the action's own argv and
## environment then install it. The index is a `file://` URL rather than PyPI
## only so the test reaches no network; uv reads it exactly as it reads a
## remote simple index, hashes included. (A `find-links` directory would not
## do: uv records no hash for a wheel found that way.)
##
## What is checked, each of which has a way of being quietly wrong:
##
## * the environment holds the locked backend, and the base interpreter does
##   not: a wheel build run with no build isolation against the
##   environment's interpreter imports the backend from the environment;
## * a distribution whose bytes differ from the hash `uv.lock` records is
##   refused, not installed;
## * a `uv.lock` that no longer matches `pyproject.toml` is refused, not
##   re-resolved;
## * the action declares what it reads and writes: the lock and every
##   pyproject file as inputs, the environment as an output removed before
##   each run, the download cache as scratch, and it is not cacheable.

import std/[os, osproc, strutils, tempfiles, unittest]

from repro_core/process_streams import drainStream
import repro_test_support/reasoned_skip

import repro_project_dsl/uv_locked_env

const
  BackendInit = """
import os, zipfile, base64, hashlib

def _record_line(name, data):
    digest = base64.urlsafe_b64encode(hashlib.sha256(data).digest()).rstrip(b"=")
    return "%s,sha256=%s,%d" % (name, digest.decode(), len(data))

def build_wheel(wheel_directory, config_settings=None, metadata_directory=None):
    files = {
        "consumer/__init__.py": b"",
        "consumer/backend_origin.txt": os.path.abspath(__file__).encode(),
        "consumer-0.1.0.dist-info/METADATA":
            b"Metadata-Version: 2.1\nName: consumer\nVersion: 0.1.0\n",
        "consumer-0.1.0.dist-info/WHEEL":
            b"Wheel-Version: 1.0\nGenerator: fixture\nRoot-Is-Purelib: true\nTag: py3-none-any\n",
    }
    name = "consumer-0.1.0-py3-none-any.whl"
    record = [_record_line(k, v) for k, v in files.items()]
    record.append("consumer-0.1.0.dist-info/RECORD,,")
    files["consumer-0.1.0.dist-info/RECORD"] = ("\n".join(record) + "\n").encode()
    with zipfile.ZipFile(os.path.join(wheel_directory, name), "w") as z:
        for k, v in files.items():
            z.writestr(k, v)
    return name
"""

  ## Writes the backend's own wheel, a real one, into the flat index.
  MakeBackendWheel = """
import base64, hashlib, sys, zipfile
out, init = sys.argv[1], open(sys.argv[2], "rb").read()
files = {
    "fixture_backend/__init__.py": init,
    "fixture_backend-1.0.dist-info/METADATA":
        b"Metadata-Version: 2.1\nName: fixture-backend\nVersion: 1.0\n",
    "fixture_backend-1.0.dist-info/WHEEL":
        b"Wheel-Version: 1.0\nGenerator: fixture\nRoot-Is-Purelib: true\nTag: py3-none-any\n",
}
def line(k, v):
    d = base64.urlsafe_b64encode(hashlib.sha256(v).digest()).rstrip(b"=").decode()
    return "%s,sha256=%s,%d" % (k, d, len(v))
rec = [line(k, v) for k, v in files.items()] + ["fixture_backend-1.0.dist-info/RECORD,,"]
files["fixture_backend-1.0.dist-info/RECORD"] = ("\n".join(rec) + "\n").encode()
with zipfile.ZipFile(out, "w") as z:
    for k, v in files.items():
        z.writestr(k, v)
"""

  BackendWheelName = "fixture_backend-1.0-py3-none-any.whl"

proc pyproject(root: string; extraBuildDeps = ""): string =
  "[project]\nname = \"consumer\"\nversion = \"0.1.0\"\n" &
    "requires-python = \">=3.8\"\n\n" &
    "[build-system]\nrequires = [\"fixture-backend\"]\n" &
    "build-backend = \"fixture_backend\"\n\n" &
    "[dependency-groups]\nbuild = [\"fixture-backend\"" & extraBuildDeps &
    "]\n\n" &
    # The fixture's simple index replaces PyPI as the default: the lock
    # records the wheel and its hash exactly as it would from PyPI.
    "[[tool.uv.index]]\nname = \"fixture\"\nurl = \"file://" &
    (root / "simple").replace("\\", "/") & "\"\ndefault = true\n"

proc run(cmd: string; args: openArray[string]; dir: string;
         env: openArray[(string, string)] = []): tuple[output: string,
         code: int] =
  ## Runs `cmd` with the caller's environment plus `env`, output captured.
  var saved: seq[(string, string, bool)] = @[]
  for (k, v) in env:
    saved.add((k, getEnv(k), existsEnv(k)))
    putEnv(k, v)
  defer:
    for (k, v, had) in saved:
      if had: putEnv(k, v) else: delEnv(k)
  let p = startProcess(cmd, workingDir = dir, args = args,
    options = {poStdErrToStdOut})
  # drainStream, not readAll: readAll stops at the first short read of the
  # pipe and would truncate uv's output.
  result.output = drainStream(p.outputStream)
  result.code = p.waitForExit()
  p.close()

proc publishBackend(root, python, initSource: string) =
  ## Builds the backend wheel from `initSource` and publishes it in the
  ## simple index, under the SHA-256 of the bytes just built.
  writeFile(root / "backend_init.py", initSource)
  let made = run(python, ["make_backend_wheel.py",
    root / "wheels" / BackendWheelName, root / "backend_init.py"], root)
  doAssert made.code == 0, made.output
  let sha = run(python, ["-c", "import hashlib, sys; print(hashlib.sha256(" &
    "open(sys.argv[1], 'rb').read()).hexdigest())",
    root / "wheels" / BackendWheelName], root)
  doAssert sha.code == 0, sha.output
  createDir(root / "simple" / "fixture-backend")
  writeFile(root / "simple" / "fixture-backend" / "index.html",
    "<html><body><a href=\"../../wheels/" & BackendWheelName & "#sha256=" &
    sha.output.strip() & "\">" & BackendWheelName & "</a></body></html>\n")

proc writeWorld(root, python: string) =
  createDir(root / "wheels")
  writeFile(root / "make_backend_wheel.py", MakeBackendWheel)
  publishBackend(root, python, BackendInit)
  writeFile(root / "pyproject.toml", pyproject(root))

proc lockWorld(uv, python, root: string): tuple[output: string, code: int] =
  ## `uv lock` against the flat index, with a cache of the test's own.
  run(uv, ["lock", "--offline", "--python", python,
    "--no-managed-python", "--no-python-downloads"], root,
    [("UV_CACHE_DIR", root / "lock-cache")])

proc syncEnv(act: UvLockedGroupEnv; uv, root: string):
    tuple[output: string, code: int] =
  ## Runs exactly the action's argv and environment, after emptying what the
  ## engine empties.
  removeDir(root / act.envDir)
  for d in act.action.scratchDirs:
    removeDir(root / d)
  let argv = act.action.call.arguments[0].encodedValue.split('\x1f')
  run(uv, argv, root, act.action.env)

suite "uv locked group environment":
  let uv = findExe("uv")
  let python = findExe("python3")

  test "the action declares the lock, the pyproject files and its outputs":
    let act = uvLockedGroupEnv("py.build-env", ".repro/build/env",
      "fixture-uv", "fixture-python", root = "/project",
      projectFiles = ["pyproject.toml", "member/pyproject.toml"])
    check act.action.inputs == @["uv.lock", "pyproject.toml",
      "member/pyproject.toml"]
    check act.action.outputs == @[".repro/build/env"]
    check act.action.declaredOutputs == @[".repro/build/env"]
    check act.action.removeBeforeRun == @[".repro/build/env"]
    check act.action.scratchDirs == @[".repro/build/env.uv-cache"]
    check not act.action.cacheable
    check act.action.pool == "fetch"
    check act.action.toolIdentityRefs == @["fixture-uv", "fixture-python"]
    check ("UV_PROJECT_ENVIRONMENT", "/project/.repro/build/env") in
      act.action.env
    check ("PYTHONPATH", "") in act.action.env
    let argv = act.action.call.arguments[0].encodedValue.split('\x1f')
    check "--no-config" notin argv
    for flag in ["--locked", "--no-install-workspace",
                 "--no-build", "--no-managed-python", "--no-python-downloads"]:
      check flag in argv
    check argv[argv.find("--only-group") + 1] == "build"
    when defined(windows):
      check act.python == ".repro/build/env" / "Scripts" / "python.exe"
    else:
      check act.python == ".repro/build/env/bin/python"

  test "the environment carries the locked backend and a wheel build uses it":
    if uv.len == 0 or python.len == 0:
      skip("uv and python3 must both be on PATH: this case locks and installs " &
        "a real backend wheel with them")
    else:
      let root = createTempDir("repro-uv-locked-env-", "")
      defer:
        try: removeDir(root) except CatchableError: discard
      writeWorld(root, python)
      let locked = lockWorld(uv, python, root)
      check locked.code == 0
      if locked.code != 0: echo locked.output
      let lockText = readFile(root / "uv.lock")
      check "name = \"fixture-backend\"" in lockText
      check "sha256:" in lockText

      let act = uvLockedGroupEnv("py.build-env", "env", "uv", "python3",
        interpreter = python, root = root)
      let synced = syncEnv(act, uv, root)
      check synced.code == 0
      if synced.code != 0: echo synced.output
      let envPython = root / act.python
      check fileExists(envPython)

      # The backend is importable from the environment, and not from the
      # interpreter it was created from.
      let probe = "import fixture_backend; print(fixture_backend.__file__)"
      let inEnv = run(envPython, ["-c", probe], root, uvLockedEnvIsolation())
      check inEnv.code == 0
      check inEnv.output.strip().startsWith(root / "env")
      let inBase = run(python, ["-I", "-c", probe], root)
      check inBase.code != 0

      # A wheel build with no build isolation and no network imports the
      # backend from the environment.
      var buildEnv = @[("UV_CACHE_DIR", root / "build-cache")]
      buildEnv.add(uvLockedEnvIsolation())
      let built = run(uv, ["build", "--wheel", "--no-build-isolation",
        "--offline", "--python", envPython, "--out-dir",
        root / "dist"], root, buildEnv)
      check built.code == 0
      if built.code != 0: echo built.output
      let wheel = root / "dist" / "consumer-0.1.0-py3-none-any.whl"
      check fileExists(wheel)
      let origin = run(python, ["-c",
        "import sys, zipfile; print(zipfile.ZipFile(sys.argv[1])" &
        ".read('consumer/backend_origin.txt').decode())", wheel], root)
      check origin.code == 0
      check origin.output.strip().startsWith(root / "env")

  test "a distribution whose bytes differ from the lock's hash is refused":
    if uv.len == 0 or python.len == 0:
      skip("uv and python3 must both be on PATH: this case locks and installs " &
        "a real backend wheel with them")
    else:
      let root = createTempDir("repro-uv-locked-env-", "")
      defer:
        try: removeDir(root) except CatchableError: discard
      writeWorld(root, python)
      check lockWorld(uv, python, root).code == 0
      # Same name, different bytes: what a substituted mirror serves. The
      # lock keeps the original hash.
      let lockBefore = readFile(root / "uv.lock")
      publishBackend(root, python, BackendInit & "\n# substituted\n")
      let act = uvLockedGroupEnv("py.build-env", "env", "uv", "python3",
        interpreter = python, root = root)
      let synced = syncEnv(act, uv, root)
      check synced.code != 0
      check "hash" in synced.output.toLowerAscii()
      check readFile(root / "uv.lock") == lockBefore
      if fileExists(root / act.python):
        check run(root / act.python, ["-c", "import fixture_backend"], root,
          uvLockedEnvIsolation()).code != 0

  test "a lock that no longer matches pyproject.toml is refused":
    if uv.len == 0 or python.len == 0:
      skip("uv and python3 must both be on PATH: this case locks and installs " &
        "a real backend wheel with them")
    else:
      let root = createTempDir("repro-uv-locked-env-", "")
      defer:
        try: removeDir(root) except CatchableError: discard
      writeWorld(root, python)
      check lockWorld(uv, python, root).code == 0
      let before = readFile(root / "uv.lock")
      # The group grows; the lock is not regenerated.
      writeFile(root / "pyproject.toml",
        pyproject(root, ", \"fixture-backend>=1.0\""))
      let act = uvLockedGroupEnv("py.build-env", "env", "uv", "python3",
        interpreter = python, root = root)
      let synced = syncEnv(act, uv, root)
      check synced.code != 0
      check readFile(root / "uv.lock") == before
