## A Python environment provisioned from one dependency group of a
## `uv.lock` -- the PEP 517 build backend of a wheel build, pinned by the
## project's own lock.
##
## ## What it is for
##
## A project that builds its wheels in a `build:` block runs a PEP 517
## frontend (`uv build`, `maturin build`, `python -m build`). Run with build
## isolation, the frontend installs `[build-system].requires` from the
## package index into a throwaway environment, at whatever versions the index
## serves that day, inside the build edge. Run without it
## (`--no-build-isolation`), the frontend imports the backend from the
## interpreter it is given, so the backend is whatever that interpreter's
## installation happens to carry. Neither is pinned by the project.
##
## This module gives the backend the same treatment as the project's other
## locked dependencies. The project lists the backend in a
## `[dependency-groups]` entry of its `pyproject.toml` (conventionally
## `build`), `uv lock` resolves it into `uv.lock` with a SHA-256 for every
## distribution, and `uvLockedGroupEnv` emits the one action that installs
## exactly that group into a virtual environment the project owns. The wheel
## builds then run offline against that environment's interpreter with build
## isolation off, so the backend they import is the locked one.
##
## ## The action
##
## `uv sync` (https://docs.astral.sh/uv/reference/cli/#uv-sync) with:
##
## * `--locked`: refuse a `uv.lock` that no longer matches the
##   `pyproject.toml` files, instead of re-resolving it;
## * `--only-group <group>`: install the group's closure and nothing else,
##   neither the project nor any other group
##   (https://docs.astral.sh/uv/concepts/projects/dependencies/#dependency-groups);
## * `--no-install-workspace`: no workspace member either, in a uv workspace;
## * `--no-build`: install wheels only. A distribution the lock has only as
##   a source archive would otherwise be built, by a backend nothing pins;
## * no `--no-config`: that flag discards the project's own `[tool.uv]` table
##   too (https://docs.astral.sh/uv/reference/cli/#uv-sync--no-config), and
##   `--locked` then compares the lock with index and source settings that
##   are not the project's, so the project's configuration must apply;
## * `--no-managed-python --no-python-downloads`: use the interpreter the
##   caller names, never one uv downloads;
## * `--link-mode copy`: the environment holds its own copies, so it does not
##   depend on the download cache, which is a scratch directory emptied
##   before every run.
##
## uv verifies every distribution against the hash `uv.lock` records for it
## and refuses one that differs
## (https://docs.astral.sh/uv/concepts/resolution/#lockfile). A
## distribution from a package index (PyPI, or any PEP 503 index that
## serves `#sha256=` fragments) carries a hash in the lock. One taken from a
## `find-links` location does not: uv records a local `find-links` wheel by
## path and an HTML `find-links` page's wheel by URL, both without a hash
## (measured with uv 0.9.30), so a project that wants its backend pinned by
## content takes it from an index.
## `UV_PROJECT_ENVIRONMENT` names the environment directory
## (https://docs.astral.sh/uv/reference/environment/#uv_project_environment),
## and the action's declared output is that directory, removed before every
## run so nothing an earlier run left in it survives.
##
## The environment is a virtual environment of the named interpreter with
## `include-system-site-packages = false`
## (https://docs.python.org/3/library/venv.html), so a package the base
## interpreter's own installation carries is not importable from it.
## `uvLockedEnvIsolation` returns the variables that also keep the ambient
## `PYTHONPATH`, `PYTHONHOME` and the user site directory out of a process
## that runs the environment's interpreter; the action itself sets them too.
##
## The action reaches the network (unless the cache holds every
## distribution), so it is not cacheable and runs in the `fetch` pool. The
## environment it writes holds the interpreter's absolute path, so it is not
## a fixed output either. The builds that read the environment reach no
## network: give them `--offline` and no build isolation.

import std/[os, strutils]

import repro_project_dsl

const
  UvLockedEnvDefaultGroup* = "build"
    ## The conventional name of the group that holds a project's build
    ## backend.

proc uvEnvBinDir*(envDir: string): string =
  ## The environment's scripts directory: `Scripts` on Windows, `bin`
  ## elsewhere (https://docs.python.org/3/library/venv.html#how-venvs-work).
  when defined(windows): envDir / "Scripts"
  else: envDir / "bin"

proc uvEnvPython*(envDir: string): string =
  ## The environment's interpreter.
  when defined(windows): uvEnvBinDir(envDir) / "python.exe"
  else: uvEnvBinDir(envDir) / "python"

proc uvLockedEnvIsolation*(): seq[(string, string)] =
  ## Environment variables for any process that runs the environment's
  ## interpreter. CPython ignores an empty `PYTHONPATH` or `PYTHONHOME`
  ## (https://docs.python.org/3/using/cmdline.html#environment-variables),
  ## so setting them empty removes whatever the caller's environment held;
  ## `PYTHONNOUSERSITE` keeps `~/.local/lib/pythonX.Y/site-packages` off
  ## `sys.path`.
  @[("PYTHONPATH", ""), ("PYTHONHOME", ""), ("PYTHONNOUSERSITE", "1")]

type
  UvLockedGroupEnv* = object
    ## What `uvLockedGroupEnv` emits: the action, and where the environment
    ## it writes is. Every path is as the caller gave it (relative to the
    ## project root when the caller's was).
    action*: BuildActionDef
    envDir*: string
    binDir*: string
    python*: string

proc uvLockedGroupSyncArgs*(group, interpreter: string): seq[string] =
  ## The `uv` argv after the executable. Exposed so a test can run exactly
  ## what the action runs.
  if group.len == 0:
    raise newException(ValueError, "uvLockedGroupEnv: the dependency group " &
      "is empty; name the `[dependency-groups]` entry to install")
  if interpreter.len == 0:
    raise newException(ValueError, "uvLockedGroupEnv: no interpreter; name " &
      "the Python the environment is created from")
  @["sync", "--locked", "--only-group", group,
    "--no-install-workspace", "--no-build", "--no-managed-python",
    "--no-python-downloads", "--link-mode", "copy", "--python", interpreter]

proc uvLockedGroupEnv*(id: string;
                       envDir: string;
                       uvPackage: string;
                       pythonPackage: string;
                       group = UvLockedEnvDefaultGroup;
                       interpreter = "python";
                       uvExecutable = "";
                       lockFile = "uv.lock";
                       projectFiles: openArray[string] = ["pyproject.toml"];
                       cacheDir = "";
                       root = activeProviderProjectRoot();
                       deps: openArray[string] = []): UvLockedGroupEnv =
  ## Emit the action that installs dependency group `group` of `lockFile`
  ## into the virtual environment `envDir`.
  ##
  ## * `uvPackage` / `uvExecutable`: the `uses:` tool that supplies `uv`
  ##   (`uvExecutable` defaults to `uvPackage`).
  ## * `pythonPackage` / `interpreter`: the `uses:` tool that supplies the
  ##   interpreter the environment is created from, and the name or path uv
  ##   is given for it. The tool's directory leads the action's `PATH`, so
  ##   the default `python` finds it.
  ## * `projectFiles`: every `pyproject.toml` `uv lock` read, the workspace
  ##   members' included. `--locked` compares the lock with all of them, so
  ##   each is an input.
  ## * `cacheDir`: uv's download cache, a scratch directory. Defaults to
  ##   `<envDir>.uv-cache`.
  ## * `root`: the project root; relative paths are resolved against it for
  ##   the variables uv reads. Defaults to the active provider's.
  if id.len == 0:
    raise newException(ValueError, "uvLockedGroupEnv: empty action id")
  if envDir.len == 0:
    raise newException(ValueError, "uvLockedGroupEnv: empty environment " &
      "directory")
  if uvPackage.len == 0 or pythonPackage.len == 0:
    raise newException(ValueError, "uvLockedGroupEnv: name both the uv and " &
      "the Python tool")
  let exe = if uvExecutable.len > 0: uvExecutable else: uvPackage
  let cache = if cacheDir.len > 0: cacheDir else: envDir & ".uv-cache"
  proc anchored(path: string): string =
    if root.len == 0 or isAbsolute(path): path else: root / path
  var env = @[
    ("UV_PROJECT_ENVIRONMENT", anchored(envDir)),
    ("UV_CACHE_DIR", anchored(cache))]
  env.add(uvLockedEnvIsolation())
  var inputs = @[lockFile]
  for f in projectFiles:
    if f notin inputs: inputs.add(f)
  let call = publicCliCall(uvPackage, exe, "", id, @[
    cliArgSeq("args", uvLockedGroupSyncArgs(group, interpreter),
      kind = cpkPositional)])
  result.envDir = envDir
  result.binDir = uvEnvBinDir(envDir)
  result.python = uvEnvPython(envDir)
  result.action = buildAction(id, call,
    deps = deps,
    inputs = inputs,
    outputs = @[envDir],
    declaredOutputs = @[envDir],
    removeBeforeRun = @[envDir],
    scratchDirs = @[cache],
    pool = "fetch",
    # It reaches the package index; see the module documentation.
    cacheable = false,
    dependencyPolicy = automaticMonitorPolicy(),
    commandStatsId = "uv-locked-group-env." & group.replace('/', '_'),
    env = env,
    toolIdentityRefs = @[uvPackage, pythonPackage])
