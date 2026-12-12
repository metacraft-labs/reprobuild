## A consumer for which runquota is an ordinary dependency compiles its recipe
## against ITS OWN runquota sibling (`<consumer workspace>/runquota`), not the
## runquota checkout that sits beside the engine's source tree. The
## engine-adjacent checkout is there because the engine build needs it, at
## the engine's pin; it stays the fallback for a consumer with no runquota of
## its own.
##
## Spec: Unified-Locking-And-Hooks.md §13.5, "The sources a recipe compile
## reads" (amended 2026-12-12, runquota's candidate order).
##
## The case it guards, measured 2026-12-09 on reprobuild-test-adapters PR #10
## (CI run 48284160463, macos-arm64): setup-reprobuild built the engine from
## source and cloned runquota beside it at the engine's lock pin (db54aaff);
## setup-dev-env cloned the consumer's `../runquota` at the consumer's own
## pin (f3ef47f9). `resolveRunquotaRoot` tried the engine-adjacent clone
## first, `pinCheckedSiblingRoot` judged it against the consumer's pin, and
## `repro exec` refused with "no acceptable source for RUNQUOTA_SRC ... the
## sibling is at db54aaff ... lacks the revision f3ef47f9" -- while the
## consumer's own sibling sat at exactly that revision.
##
## Fixture: CI's layout, with real git repositories and no mocks. A
## reprobuild checkout (the SDK, `rbsrc/reprobuild`) with a runquota clone
## beside it that the SDK pins at its HEAD, and a consumer checkout
## (`work/consumer/consumer`) whose `repro.lock` pins runquota at the HEAD of
## its own sibling (`work/consumer/runquota`), a repository sharing no
## history with the clone. Every step is the engine's own resolver
## (`bootstrapSiblingPackagePathFlagsFor`). The process environment and
## working directory are mutated, so this binary runs on its own.

import std/[os, osproc, strutils, tempfiles, unittest]

import repro_interface_artifacts

const
  ClearedVariables = ["IO_MON_SRC", "SHM_GSET_SRC", "STACKABLE_HOOKS_SRC",
    "CLI_SPEC_SRC", "RUNQUOTA_SRC", "REPRO_SIBLING_POLICY",
    "REPRO_SIBLING_PINNED", "REPROBUILD_SOURCE_ROOT", "REPROBUILD_REPO_ROOT",
    "REPROBUILD_LIBS_DIR", SeededSourceEnvironmentVar]
  RunquotaMarker = "libs" / "runquota_core" / "src" / "runquota_core.nim"

proc sh(cmd, cwd: string) =
  let res = execCmdEx(cmd, workingDir = cwd)
  if res.exitCode != 0:
    raise newException(OSError, cmd & " failed: " & res.output)

proc headOf(checkout: string): string =
  execCmdEx("git rev-parse HEAD", workingDir = checkout).output.strip()

proc initRepo(checkout: string) =
  createDir(checkout)
  sh("git init -q -b main", checkout)
  sh("git config user.email tester@example.invalid", checkout)
  sh("git config user.name Tester", checkout)
  sh("git config commit.gpgsign false", checkout)

proc commitAll(checkout, message: string): string =
  sh("git add -A && git commit -q -m " & message, checkout)
  headOf(checkout)

proc lockEntry(name, revision: string; self = false): string =
  "{ name = \"" & name & "\"" & (if self: ", self = \"true\"" else: "") &
    ", coord_kind = \"vcs\", url = \"https://example.invalid/" & name &
    "\", revision = \"" & revision & "\", integrity = \"git-sha1:" &
    revision & "\", version = \"\", visibility = \"public\", " &
    "participation = \"\", depends = \"\", tags = \"\" }"

proc writeLock(checkout: string; entries: openArray[string]) =
  writeFile(checkout / "repro.lock",
    "schema = \"reprobuild.solved-graph-lock.v3\"\n\n[lock]\ndeps = [" &
    entries.join(", ") & "]\n")

proc makeRunquota(checkout, side: string): string =
  ## A runquota repository of its own at one commit; its HEAD.
  initRepo(checkout)
  createDir(parentDir(checkout / RunquotaMarker))
  writeFile(checkout / RunquotaMarker, "const side* = \"" & side & "\"\n")
  commitAll(checkout, side.replace(" ", "-"))

type Fixture = object
  root, sdk, sdkParent, engineRunquota, consumer: string
  identity: EngineSourceIdentity

proc makeFixture(): Fixture =
  ## setup-reprobuild's `rbsrc`: a reprobuild CHECKOUT built into an engine
  ## this test's identity does not name (so a stale sibling is refused rather
  ## than replaced), with runquota cloned beside it at the SDK's own pin.
  result.root = createTempDir("repro-consumer-runquota-", "")
  result.sdkParent = result.root / "rbsrc"
  result.sdk = result.sdkParent / "reprobuild"
  initRepo(result.sdk)
  createDir(result.sdk / "libs" / "repro_project_dsl" / "src")
  writeFile(result.sdk / "libs" / "repro_project_dsl" / "src" /
    "repro_project_dsl.nim", "")
  writeFile(result.sdk / "repro.nim", "")
  discard commitAll(result.sdk, "reprobuild")
  result.engineRunquota = result.sdkParent / "runquota"
  let enginePin = makeRunquota(result.engineRunquota, "engine clone")
  createDir(result.sdk / ".github")
  writeFile(result.sdk / ".github" / "sibling-repos",
    "runquota=" & enginePin & "\n")
  result.identity = EngineSourceIdentity(roots: @[result.root / "elsewhere"])
  putEnv("REPROBUILD_REPO_ROOT", result.sdk)

proc makeConsumer(fx: var Fixture; lockEntries: openArray[string]) =
  ## The consumer under test, CI's `work/<name>/<name>`: a recipe and a lock.
  fx.consumer = fx.root / "work" / "consumer" / "consumer"
  initRepo(fx.consumer)
  writeFile(fx.consumer / "repro.nim", "discard\n")
  writeLock(fx.consumer, lockEntries)
  discard commitAll(fx.consumer, "consumer")
  setCurrentDir(fx.consumer)

proc resolve(fx: Fixture): SiblingPackagePaths =
  let recipe = fx.consumer / "repro.nim"
  bootstrapSiblingPackagePathFlagsFor(fx.sdk, fx.consumer.parentDir,
    fx.identity, recipeConfigurationWorkspaceRoots(recipe),
    recipeRepositoryRoot(recipe))

proc rootOf(paths: SiblingPackagePaths; envName: string): string =
  for (name, root) in paths.chosenRoots:
    if name == envName: return root
  ""

suite "a consumer's runquota sibling outranks the engine's runquota clone":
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
    fx = Fixture()

  teardown:
    clearSeededSourcePackageEnvironment()
    for name in ClearedVariables: delEnv(name)
    for (name, value) in saved: putEnv(name, value)
    setCurrentDir(savedDir)
    if fx.root.len > 0: removeDir(fx.root)

  test "the consumer's runquota at its pin is taken over the engine's clone":
    fx = makeFixture()
    let ownRunquota = fx.root / "work" / "consumer" / "runquota"
    let consumerPin = makeRunquota(ownRunquota, "consumer sibling")
    fx.makeConsumer([lockEntry("runquota", consumerPin)])
    var paths: SiblingPackagePaths
    var refusal = ""
    try:
      paths = fx.resolve()
    except SiblingSourceUnavailableError as err:
      refusal = err.msg
    checkpoint("refusal: " & refusal)
    checkpoint("resolved: " & $paths.flags)
    check refusal == ""
    check paths.rootOf("RUNQUOTA_SRC") == ownRunquota
    check ("--path:" & ownRunquota / "libs" / "runquota_core" / "src") in
      paths.flags
    for flag in paths.flags:
      check fx.engineRunquota notin flag
    # The engine's clone is displaced: no other `--path` may reach into it.
    check fx.engineRunquota in paths.displaced
    check paths.notices.len == 0

  test "the consumer's stale runquota is refused, naming it, not the clone":
    # The consumer's sibling is judged against the consumer's pin; the
    # engine's clone does not stand in for it.
    fx = makeFixture()
    let ownRunquota = fx.root / "work" / "consumer" / "runquota"
    discard makeRunquota(ownRunquota, "consumer sibling")
    let missing = "2222222222222222222222222222222222222222"
    fx.makeConsumer([lockEntry("runquota", missing)])
    var refusal = ""
    try:
      discard fx.resolve()
    except SiblingSourceUnavailableError as err:
      refusal = err.msg
    checkpoint("refusal: " & refusal)
    check "RUNQUOTA_SRC" in refusal
    check (fx.consumer & " pins 'runquota' at " & missing) in refusal
    check ownRunquota in refusal
    check fx.engineRunquota notin refusal

  test "with no runquota of its own, the consumer takes the engine's clone":
    # The fallback: the clone, at the SDK's pin, which the consumer does
    # not contradict.
    fx = makeFixture()
    fx.makeConsumer([])
    var refusal = ""
    var paths: SiblingPackagePaths
    try:
      paths = fx.resolve()
    except SiblingSourceUnavailableError as err:
      refusal = err.msg
    checkpoint("refusal: " & refusal)
    check refusal == ""
    check paths.rootOf("RUNQUOTA_SRC") == fx.engineRunquota
