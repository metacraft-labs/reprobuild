## A recipe compiled in a package's OWN repository takes that repository as
## the package's source, ahead of a checkout of the same package beside the
## engine's source tree, and without judging it against any pin. A lock's
## self entry -- the repository's record of its own revision -- is never read
## as a pin of a sibling; the lock's real sibling pins still are.
##
## Spec: Unified-Locking-And-Hooks.md §13.5, "The sources a recipe compile
## reads"; Cross-Repo-Source-Consumption.md §9.2b.
##
## The case it guards, measured 2026-12-07 on runquota PR #54 (head
## fc29a7db), engine pin f4029128: setup-reprobuild clones runquota at
## Reprobuild's pin (db54aaff, depth 1) beside the engine's source tree,
## because the engine build needs it. `resolveRunquotaRoot` tried that clone
## (`<anchor>/../runquota`) before the consumer's own checkout, and the
## clone was then judged against runquota's own lock, whose self entry
## (6d739bdc) was read as runquota's pin of runquota. The shallow clone lacked
## it, and `repro exec` refused on macos-arm64, linux-arm64 and
## windows-arm64. With full history the clone would have been accepted, and
## runquota's CI would have compiled Reprobuild's runquota instead of the
## checkout under test -- what the runs under engine pin bfcb795f did.
##
## Fixture: CI's layout, with real git repositories. A reprobuild checkout
## (the SDK, `rbsrc/reprobuild`) with external clones beside it
## (`rbsrc/runquota`, `rbsrc/io-mon`), each a repository of its own sharing
## no history with the consumer, and pinned by the SDK at its own HEAD. The
## consumer is the package's own checkout (`work/<pkg>/<pkg>`), whose
## `repro.lock` holds a self entry at a revision the clone lacks. Every step
## is the engine's own resolver (`bootstrapSiblingPackagePathFlagsFor`). The
## process environment and working directory are mutated, so this binary runs
## on its own.

import std/[os, osproc, strutils, tempfiles, unittest]

import repro_interface_artifacts

const
  ClearedVariables = ["IO_MON_SRC", "SHM_GSET_SRC", "STACKABLE_HOOKS_SRC",
    "CLI_SPEC_SRC", "RUNQUOTA_SRC", "REPRO_SIBLING_POLICY",
    "REPRO_SIBLING_PINNED", "REPROBUILD_SOURCE_ROOT", "REPROBUILD_REPO_ROOT",
    "REPROBUILD_LIBS_DIR", SeededSourceEnvironmentVar]
  RunquotaMarker = "libs" / "runquota_core" / "src" / "runquota_core.nim"
  # A revision no repository of the fixture has: the consumer's record of
  # its own last landing, as runquota's lock held 6d739bdc.
  SelfRevision = "6d739bdcb68527a20a21470b5e1de07c6965d79e"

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

type Fixture = object
  root, sdk, sdkParent: string
  identity: EngineSourceIdentity

proc makeSdk(): Fixture =
  ## setup-reprobuild's `rbsrc`: a reprobuild CHECKOUT, built into an engine
  ## this test's identity does not name, so a sibling it calls stale is
  ## refused rather than replaced.
  result.root = createTempDir("repro-own-tree-", "")
  result.sdkParent = result.root / "rbsrc"
  result.sdk = result.sdkParent / "reprobuild"
  initRepo(result.sdk)
  createDir(result.sdk / "libs" / "repro_project_dsl" / "src")
  writeFile(result.sdk / "libs" / "repro_project_dsl" / "src" /
    "repro_project_dsl.nim", "")
  writeFile(result.sdk / "repro.nim", "")
  discard commitAll(result.sdk, "reprobuild")
  result.identity = EngineSourceIdentity(roots: @[result.root / "elsewhere"])
  putEnv("REPROBUILD_REPO_ROOT", result.sdk)

proc pinInSdk(fx: Fixture; name, revision: string) =
  createDir(fx.sdk / ".github")
  let path = fx.sdk / ".github" / "sibling-repos"
  let text = if fileExists(path): readFile(path) else: ""
  writeFile(path, text & name & "=" & revision & "\n")

proc makeClone(fx: Fixture; name, markerPath: string): string =
  ## An external clone of ``name`` beside the SDK, at a revision of its own.
  let clone = fx.sdkParent / name
  initRepo(clone)
  createDir(parentDir(clone / markerPath))
  writeFile(clone / markerPath, "const side* = \"engine's clone\"\n")
  result = commitAll(clone, "clone")

proc makeLibraries(fx: Fixture) =
  ## io-mon's libraries beside the SDK, pinned by no one: the side io-mon is
  ## taken from (`BootstrapPackageLibraries`).
  for (name, marker) in [("nim-stackable-hooks", "stackable_hooks.nim"),
      ("nim-shm-gset", "shm_gset.nim"), ("nim-cli-spec", "clispec.nim")]:
    let checkout = fx.sdkParent / name
    initRepo(checkout)
    createDir(checkout / "src")
    writeFile(checkout / "src" / marker, "")
    discard commitAll(checkout, "library")

proc makeOwnCheckout(fx: Fixture; name, markerPath: string): string =
  ## The package's own checkout under test, CI's `work/<name>/<name>`, with a
  ## recipe and a lock whose self entry is at `SelfRevision`.
  result = fx.root / "work" / name / name
  initRepo(result)
  createDir(parentDir(result / markerPath))
  writeFile(result / markerPath, "const side* = \"under test\"\n")
  writeFile(result / "repro.nim", "discard\n")
  writeLock(result, [lockEntry(name, SelfRevision, self = true)])
  discard commitAll(result, "own")
  setCurrentDir(result)

proc resolve(fx: Fixture; checkout: string): SiblingPackagePaths =
  let recipe = checkout / "repro.nim"
  bootstrapSiblingPackagePathFlagsFor(fx.sdk, checkout.parentDir,
    fx.identity, recipeConfigurationWorkspaceRoots(recipe),
    recipeRepositoryRoot(recipe))

proc rootOf(paths: SiblingPackagePaths; envName: string): string =
  for (name, root) in paths.chosenRoots:
    if name == envName: return root
  ""

suite "a recipe in a package's own repository takes its own tree":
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

  test "runquota's own checkout wins over the engine's runquota clone":
    fx = makeSdk()
    # The SDK pins runquota at its clone's HEAD, so judged against the SDK's
    # pin the clone is acceptable: only the own-tree rule keeps it out.
    fx.pinInSdk("runquota", fx.makeClone("runquota", RunquotaMarker))
    let own = fx.makeOwnCheckout("runquota", RunquotaMarker)
    check recipeRepositoryRoot(own / "repro.nim") == own
    var paths: SiblingPackagePaths
    var refusal = ""
    try:
      paths = fx.resolve(own)
    except SiblingSourceUnavailableError as err:
      refusal = err.msg
    checkpoint("refusal: " & refusal)
    checkpoint("resolved: " & $paths.flags)
    check refusal == ""
    check paths.rootOf("RUNQUOTA_SRC") == own
    check ("--path:" & own / "libs" / "runquota_core" / "src") in paths.flags
    for flag in paths.flags:
      check (fx.sdkParent / "runquota") notin flag
    # The clone is displaced: no other `--path` may reach into it.
    check (fx.sdkParent / "runquota") in paths.displaced
    check paths.notices.len == 0

  test "the own tree is not judged against the engine's pin":
    # The SDK pins a runquota revision the checkout under test does not have
    # (a PR's merge commit diverges from the engine's pin): still taken.
    fx = makeSdk()
    discard fx.makeClone("runquota", RunquotaMarker)
    fx.pinInSdk("runquota", "1111111111111111111111111111111111111111")
    let own = fx.makeOwnCheckout("runquota", RunquotaMarker)
    var refusal = ""
    var paths: SiblingPackagePaths
    try:
      paths = fx.resolve(own)
    except SiblingSourceUnavailableError as err:
      refusal = err.msg
    checkpoint("refusal: " & refusal)
    check refusal == ""
    check paths.rootOf("RUNQUOTA_SRC") == own

  test "an io-mon recipe takes its own io-mon over the engine's clone":
    # The same order for a bootstrap package resolved by the plain replay.
    fx = makeSdk()
    fx.makeLibraries()
    fx.pinInSdk("io-mon", fx.makeClone("io-mon", "src" / "io_mon.nim"))
    let own = fx.makeOwnCheckout("io-mon", "src" / "io_mon.nim")
    var paths: SiblingPackagePaths
    var refusal = ""
    try:
      paths = fx.resolve(own)
    except SiblingSourceUnavailableError as err:
      refusal = err.msg
    checkpoint("refusal: " & refusal)
    checkpoint("resolved: " & $paths.flags)
    check refusal == ""
    check paths.rootOf("IO_MON_SRC") == own / "src"
    check ("--path:" & own / "src") in paths.flags
    check ("--path:" & fx.sdkParent / "io-mon" / "src") notin paths.flags

  test "the lock's real sibling pins are still honoured beside its self entry":
    # runquota's lock pins io-mon at B; the io-mon checkout beside the SDK is
    # at A, B after it. Judged against the consumer's pin it is stale, and
    # refused naming that pin; at the pin it is taken.
    fx = makeSdk()
    fx.makeLibraries()
    discard fx.makeClone("runquota", RunquotaMarker)
    let ioMon = fx.sdkParent / "io-mon"
    initRepo(ioMon)
    createDir(ioMon / "src")
    writeFile(ioMon / "src" / "io_mon.nim", "const revision* = \"A\"\n")
    let revA = commitAll(ioMon, "A")
    writeFile(ioMon / "src" / "io_mon.nim", "const revision* = \"B\"\n")
    let revB = commitAll(ioMon, "B")
    sh("git checkout -q " & revA, ioMon)
    fx.pinInSdk("io-mon", revA)
    let own = fx.makeOwnCheckout("runquota", RunquotaMarker)
    writeLock(own, [lockEntry("runquota", SelfRevision, self = true),
      lockEntry("io-mon", revB)])
    discard commitAll(own, "pin-io-mon")
    var refusal = ""
    try:
      discard fx.resolve(own)
    except SiblingSourceUnavailableError as err:
      refusal = err.msg
    checkpoint("refusal: " & refusal)
    check "IO_MON_SRC" in refusal
    check (own & " pins 'io-mon' at " & revB) in refusal
    # The control: at the consumer's pin, the same checkout is taken.
    sh("git checkout -q " & revB, ioMon)
    let paths = fx.resolve(own)
    check paths.rootOf("IO_MON_SRC") == ioMon / "src"
    check paths.rootOf("RUNQUOTA_SRC") == own
