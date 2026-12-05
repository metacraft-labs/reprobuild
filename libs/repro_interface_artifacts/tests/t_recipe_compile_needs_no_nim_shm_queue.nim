## A recipe compile against a reprobuild source CHECKOUT neither needs nor
## carries nim-shm-queue: no module reprobuild compiles imports `shm_queue`,
## so a checkout that pins it and has no `../nim-shm-queue` sibling and no
## `$SHM_QUEUE_SRC` compiles, and a sibling that is present is not put on the
## search path.
##
## THE DEFECT. The engine kept `SHM_QUEUE_SRC` among the packages it resolves
## sibling-first (`SiblingFirstPackageEnvNames`) after io-mon, the only
## reason it was there, stopped importing `shm_queue`. A checkout-built engine
## then refused every recipe compile of a reprobuild checkout that pins
## nim-shm-queue (as reprobuild's own `flake.lock` and `repro.lock` did) when
## neither the sibling nor the variable was present: "no acceptable source for
## SHM_QUEUE_SRC (shm_queue.nim)". Every job compiling a recipe against such a
## checkout had to provide a tree nothing compiles.
##
## Fixture: a real reprobuild-shaped git checkout whose `flake.lock` pins
## `nim-shm-queue` through the input reprobuild used to declare
## (`nim-shm-queue-src`), and, for the second case, a real `nim-shm-queue`
## sibling holding the package's marker module. The flags come from the real
## `consumerCompilePathFlags`, the assembly the interface extraction and the
## provider compile use.
##
## Cases, and what the unfixed code (reprobuild 236ef8764) does:
##   1. no sibling, `$SHM_QUEUE_SRC` unset: the flags are produced (unfixed:
##      `SiblingSourceUnavailableError`, "no acceptable source for
##      SHM_QUEUE_SRC");
##   2. a sibling at the pin: no `--path` root holds `shm_queue.nim` (unfixed:
##      the sibling's `src` is on the path).
##
## No mocks: real git repositories and directories and the real flag
## assembly. The process environment and working directory are mutated, so
## this binary runs on its own.

import std/[os, osproc, strutils, tempfiles, unittest]

import repro_interface_artifacts

const
  QueueMarker = "shm_queue.nim"
  ClearedVariables = ["SHM_QUEUE_SRC", "REPRO_SIBLING_POLICY",
    "REPROBUILD_SOURCE_ROOT", "REPROBUILD_REPO_ROOT", "REPROBUILD_LIBS_DIR",
    SeededSourceEnvironmentVar]

proc sh(cmd, cwd: string) =
  let res = execCmdEx(cmd, workingDir = cwd)
  if res.exitCode != 0:
    checkpoint(cmd & " failed:\n" & res.output)
    raise newException(OSError, cmd & " failed: " & res.output)

proc initRepo(dir: string) =
  createDir(dir)
  sh("git init -q -b main", dir)
  sh("git config user.email tester@example.invalid", dir)
  sh("git config user.name Tester", dir)
  sh("git config commit.gpgsign false", dir)

proc commitFile(dir, rel, content, message: string): string =
  createDir(parentDir(dir / rel))
  writeFile(dir / rel, content)
  sh("git add -A", dir)
  sh("git commit -q -m " & quoteShell(message), dir)
  execCmdEx("git rev-parse HEAD", workingDir = dir).output.strip()

proc rootsHolding(flags: seq[string]; marker: string): seq[string] =
  ## The distinct `--path` roots that hold ``marker``.
  for flag in flags:
    if flag.startsWith("--path:"):
      let dir = flag["--path:".len .. ^1]
      if fileExists(dir / marker) and dir notin result:
        result.add(dir)

proc githubNode(repo, rev: string): string =
  "{ \"locked\": { \"lastModified\": 1, \"narHash\": \"sha256-x=\", " &
    "\"owner\": \"metacraft-labs\", \"repo\": \"" & repo & "\", \"rev\": \"" &
    rev & "\", \"type\": \"github\" }, \"original\": { \"owner\": " &
    "\"metacraft-labs\", \"repo\": \"" & repo & "\", \"type\": \"github\" } }"

type Fixture = object
  root, ws, reprobuild, queueSibling, pin: string

proc buildFixture(withSibling: bool): Fixture =
  result.root = createTempDir("repro-no-shm-queue-", "")
  result.ws = result.root / "ws"
  result.reprobuild = result.ws / "reprobuild"
  result.queueSibling = result.ws / "nim-shm-queue"
  if withSibling:
    initRepo(result.queueSibling)
    result.pin = commitFile(result.queueSibling, "src" / QueueMarker,
      "# pin\n", "pin")
  else:
    # A revision no checkout holds: there is nothing to compare it with.
    result.pin = "4ef19fef4ed433a1286b5b7f555dd70293d69191"
  createDir(result.reprobuild / "libs" / "repro_project_dsl" / "src")
  writeFile(result.reprobuild / "libs" / "repro_project_dsl" / "src" /
    "repro_project_dsl.nim", "")
  writeFile(result.reprobuild / "repro.lock",
    "schema = \"reprobuild.solved-graph-lock.v2\"\n\n[lock]\ndeps = []\n")
  writeFile(result.reprobuild / "flake.lock",
    "{\n  \"nodes\": {\n" &
    "    \"nim-shm-queue-src\": " & githubNode("nim-shm-queue", result.pin) &
    ",\n    \"root\": { \"inputs\": { \"nim-shm-queue-src\": " &
    "\"nim-shm-queue-src\" } }\n  },\n  \"root\": \"root\",\n" &
    "  \"version\": 7\n}\n")
  initRepo(result.reprobuild)
  discard commitFile(result.reprobuild, "README", "fixture\n", "seed")

proc flagsFor(fx: Fixture): tuple[message: string; flags: seq[string]] =
  ## The real flag assembly for the checkout, run from inside the fixture so
  ## no checkout of the host workspace can answer for a sibling.
  setCurrentDir(fx.reprobuild)
  try:
    result.flags = consumerCompilePathFlags(fx.reprobuild)
  except SiblingSourceUnavailableError as err:
    result.message = err.msg

suite "a recipe compile needs no nim-shm-queue":
  var fx: Fixture
  var savedDir: string
  var saved: seq[(string, string)]

  setup:
    savedDir = getCurrentDir()
    saved = @[]
    for name in ClearedVariables:
      if existsEnv(name): saved.add((name, getEnv(name)))
      delEnv(name)
    clearSeededSourcePackageEnvironment()

  teardown:
    for name in ClearedVariables: delEnv(name)
    for (name, value) in saved: putEnv(name, value)
    setCurrentDir(savedDir)
    removeDir(fx.root)

  test "a checkout pinning it compiles with no sibling and no variable":
    fx = buildFixture(withSibling = false)
    let (message, flags) = fx.flagsFor()
    checkpoint("refusal: " & message)
    check message.len == 0
    check flags.len > 0
    check rootsHolding(flags, QueueMarker).len == 0

  test "a sibling checkout of it is not put on the search path":
    fx = buildFixture(withSibling = true)
    let (message, flags) = fx.flagsFor()
    checkpoint("refusal: " & message)
    check message.len == 0
    let roots = rootsHolding(flags, QueueMarker)
    checkpoint("roots: " & $roots)
    check roots.len == 0
