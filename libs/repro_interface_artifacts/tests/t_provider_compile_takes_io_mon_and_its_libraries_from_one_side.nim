## A recipe compile takes io-mon and the libraries io-mon builds on
## (`nim-stackable-hooks`, `nim-shm-gset`, `nim-cli-spec`) from ONE side: the
## project's (a tree the caller names in `$<NAME>_SRC`, or the workspace
## sibling checkout) or this engine's own copy. A set that takes some from
## each is refused before anything compiles, naming both libraries and where
## each came from.
##
## Spec: Cross-Repo-Source-Consumption.md §9.2b, "One side per package and
## the libraries it builds on" (the resolver's root is the one EVERY layer
## takes, the recipe's own configuration included; a set that takes io-mon
## and one of its libraries from different sides is refused).
##
## The case it guards, measured 2026-12-03 with repro 0.2.38 on codetracer's
## provider compile: codetracer's development shell names its own io-mon in
## `$IO_MON_SRC`, and its `config.nims` adds `../nim-shm-gset/src` and then
## `$SHM_GSET_SRC`. The engine had seeded `$SHM_GSET_SRC` with its own copy of
## nim-shm-gset, and the provider compile hands the child its environment, so
## the file put the engine's copy AHEAD of the sibling the resolver had
## chosen. The compile then took the project's io-mon with the engine's
## nim-shm-gset, two revisions never built together, and failed with a type
## mismatch on `readPolicyWord`, a routine only the newer nim-shm-gset has.
##
## Fixture: a reprobuild-shaped SDK tree in the workspace (not a checkout);
## the project's io-mon OUTSIDE the workspace, named by the caller in
## `$IO_MON_SRC` the way a development shell names its store input; its
## `io_mon` module calls `readPolicyWord` on a producer, which only the newer
## nim-shm-gset defines. A workspace sibling of nim-shm-gset carries that
## newer revision; this engine's own copy (the older one, without the
## routine) lies outside the workspace and is SEEDED into `$SHM_GSET_SRC`
## (`seedSourcePackageEnvironment`), as the packaged engine seeds it. The
## other libraries io-mon builds on are named by the caller as well, so only
## nim-shm-gset varies. The consumer's `config.nims` is codetracer's shape.
## Every step is the engine's own: the resolver
## (`bootstrapSiblingPackagePathFlagsFor`), the provider compile's planned
## command (`providerCompileCommand`) and its launch step
## (`providerCompileLaunchCommand`: the command and the child's environment),
## and the compiler's own evaluation (`nim dump`, `nim check`) in a child
## given that environment. No mocks. The process environment and working
## directory are mutated, so this binary runs on its own.
##
## A workspace checkout replaces the engine's copy only when it passes the
## pin judgement every sibling the resolver takes passes: a sibling stale
## against the pin of the engine's own source tree, for which the engine's
## built root stood in, is refused, not substituted.
##
## Unfixed (reprobuild `agents` 236ef8764): the SDK is a store copy outside
## the workspace, so the resolver anchored there never sees the recipe
## workspace's nim-shm-gset; it takes the engine's seeded copy, marks the
## sibling displaced, hands the child `$SHM_GSET_SRC` = that copy and excludes
## the sibling, and `nim check` of the launched compile fails with a type
## mismatch on `readPolicyWord` -- the issue's failure. With no sibling of
## nim-shm-gset at all it silently takes the engine's copy beside the caller's
## io-mon instead of refusing, and the reverse mix is accepted too.

import std/[json, os, osproc, strutils, tempfiles, unittest]

import repro_interface_artifacts

const
  GsetMarker = "shm_gset.nim"
  ClearedVariables = ["IO_MON_SRC", "SHM_GSET_SRC", "STACKABLE_HOOKS_SRC",
    "CLI_SPEC_SRC", "SHM_QUEUE_SRC", "RUNQUOTA_SRC", "REPRO_SIBLING_POLICY",
    "REPRO_SIBLING_PINNED", "REPROBUILD_SOURCE_ROOT", "REPROBUILD_REPO_ROOT",
    "REPROBUILD_LIBS_DIR", SeededSourceEnvironmentVar]

proc sh(cmd, cwd: string) =
  let res = execCmdEx(cmd, workingDir = cwd)
  if res.exitCode != 0:
    raise newException(OSError, cmd & " failed: " & res.output)

proc normal(dir: string): string = normalizedPath(absolutePath(dir))

proc writeOlderGset(src: string) =
  ## The engine's revision: a producer, and a policy word only a HOST reads.
  createDir(src / "shm_gset")
  writeFile(src / GsetMarker, "import shm_gset/transport\nexport transport\n")
  writeFile(src / "shm_gset" / "transport.nim", """
type
  SetHostT*[K] = object
  SetProducerT*[K] = object
  PolicyWordRead* = object
proc readPolicyWord*[K](h: var SetHostT[K]; word: int): PolicyWordRead =
  discard
""")

proc writeNewerGset(src: string) =
  ## The newer revision: a producer reads a policy word too.
  writeOlderGset(src)
  writeFile(src / "shm_gset" / "transport.nim",
    readFile(src / "shm_gset" / "transport.nim") & """
proc readPolicyWord*[K](p: var SetProducerT[K]; word: int): PolicyWordRead =
  discard
""")

proc writeProjectIoMon(src: string) =
  ## The project's io-mon, which needs the newer nim-shm-gset.
  createDir(src / "io_mon")
  writeFile(src / "io_mon.nim", """
import shm_gset/transport
proc blessedPinWord*(): PolicyWordRead =
  var p: SetProducerT[int]
  readPolicyWord(p, 0)
""")

proc writeMarkedTree(src, marker: string) =
  createDir(parentDir(src / marker))
  writeFile(src / marker, "")

proc libPaths(output: string): seq[string] =
  let first = output.find('{')
  let last = output.rfind('}')
  if first >= 0 and last > first:
    for item in parseJson(output[first .. last]){"lib_paths"}.getElems():
      result.add(normal(item.getStr()))

proc gsetRootsIn(dirs: openArray[string]): seq[string] =
  for dir in dirs:
    if fileExists(dir / GsetMarker) and dir notin result:
      result.add(dir)

proc asVerb(argv: openArray[string]; verb: openArray[string]): seq[string] =
  @[argv[0]] & @verb & argv[2 .. ^1]

type Fixture = object
  root, ws, sdk, consumer, recipe, projectIoMon, engineGset, siblingGset: string

proc makeFixture(withGsetSibling: bool): Fixture =
  result.root = createTempDir("repro-io-mon-one-side-", "")
  result.ws = result.root / "ws"
  # The SDK lies OUTSIDE the workspace, as the engine's store copy of its
  # sources does in a development environment: its resolver anchors there
  # and sees no sibling of the recipe's workspace.
  result.sdk = result.root / "store" / "reprobuild-source"
  result.consumer = result.ws / "consumer"
  result.projectIoMon = result.root / "store" / "project-io-mon" / "src"
  result.engineGset = result.root / "store" / "engine-shm-gset" / "src"
  result.siblingGset = result.ws / "nim-shm-gset" / "src"
  writeProjectIoMon(result.projectIoMon)
  writeOlderGset(result.engineGset)
  if withGsetSibling:
    let checkout = result.ws / "nim-shm-gset"
    createDir(checkout)
    sh("git init -q -b main", checkout)
    sh("git config user.email tester@example.invalid", checkout)
    sh("git config user.name Tester", checkout)
    sh("git config commit.gpgsign false", checkout)
    writeNewerGset(result.siblingGset)
    sh("git add -A && git commit -q -m newer", checkout)
  # The other libraries io-mon builds on, named by the caller.
  let hooks = result.root / "store" / "project-hooks" / "src"
  let cliSpec = result.root / "store" / "project-cli-spec" / "src"
  writeMarkedTree(hooks, "stackable_hooks.nim")
  writeMarkedTree(cliSpec, "clispec.nim")
  putEnv("STACKABLE_HOOKS_SRC", hooks)
  putEnv("CLI_SPEC_SRC", cliSpec)
  # The SDK: the DSL marker, no pins, not a checkout.
  createDir(result.sdk / "libs" / "repro_project_dsl" / "src")
  writeFile(result.sdk / "libs" / "repro_project_dsl" / "src" /
    "repro_project_dsl.nim", "")
  writeFile(result.sdk / "repro.nim", "")
  # The provider compile's SDK is this tree, not the checkout this test
  # binary was built in (whose workspace has siblings of its own).
  putEnv("REPROBUILD_REPO_ROOT", result.sdk)
  # The consumer: codetracer's configuration shape.
  createDir(result.consumer)
  writeFile(result.consumer / "config.nims", """
import std/os
proc addPathIfDir(path: string) =
  if path.len > 0 and dirExists(path):
    switch("path", path)
let workspaceRoot = currentSourcePath().parentDir().parentDir()
addPathIfDir(workspaceRoot / "io-mon" / "src")
addPathIfDir(getEnv("IO_MON_SRC"))
addPathIfDir(workspaceRoot / "nim-shm-gset" / "src")
addPathIfDir(getEnv("SHM_GSET_SRC"))
""")
  result.recipe = result.consumer / "repro.nim"
  writeFile(result.recipe,
    "import io_mon\nlet word = blessedPinWord()\ndiscard word\n")
  # The project's io-mon, named by the caller as a development shell names
  # it; the engine's nim-shm-gset, seeded as the packaged engine seeds it.
  putEnv("IO_MON_SRC", result.projectIoMon)
  seedSourcePackageEnvironment([("SHM_GSET_SRC", result.engineGset)])
  doAssert getEnv("SHM_GSET_SRC") == result.engineGset
  # The compile runs from its own scratch directory, outside the workspace.
  createDir(result.root / "scratch")
  setCurrentDir(result.root / "scratch")

suite "the provider compile takes io-mon and its libraries from one side":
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

  test "the caller's io-mon takes the recipe workspace's nim-shm-gset":
    fx = makeFixture(withGsetSibling = true)
    let packagePaths = bootstrapSiblingPackagePathFlagsFor(fx.sdk,
      fx.sdk.parentDir, runningEngineSourceIdentity(),
      recipeConfigurationWorkspaceRoots(fx.recipe))
    checkpoint("resolved: " & $packagePaths.flags)
    checkpoint("displaced: " & $packagePaths.displaced)
    # io-mon is the project's, so the library it builds on is too: the
    # project's develop-mode checkout, not the engine's seeded copy.
    check ("--path:" & fx.projectIoMon) in packagePaths.flags
    check ("--path:" & fx.siblingGset) in packagePaths.flags
    check ("--path:" & fx.engineGset) notin packagePaths.flags
    check (fx.ws / "nim-shm-gset") notin packagePaths.displaced

    var planned = providerCompileCommand(fx.recipe,
      fx.root / "out" / "project-provider", fx.sdk)
    for arg in planned.mitems:
      if arg.startsWith("--nimcache:"):
        arg = "--nimcache:" & fx.root / "nimcache"
    let launch = providerCompileLaunchCommand(planned, fx.recipe,
      fx.sdk, fx.root / "scratch")
    checkpoint("provider launch: " & $launch.argv)
    checkpoint("provider environment: " & $launch.env)
    # The child is told the resolver's root, not left the seeded one.
    check ("SHM_GSET_SRC", fx.siblingGset) in launch.env

    let dump = runCommand(asVerb(launch.argv, ["dump", "--dump.format:json",
      "--hints:off", "--warnings:off"]), cwd = fx.root / "scratch",
      raiseOnFailure = false, withEnv = launch.env)
    check dump.exitCode == 0
    let dirs = libPaths(dump.output)
    checkpoint("provider search path: " & $dirs)
    # The search path holds the sibling, and the configuration did not put
    # the engine's copy ahead of it.
    let gsetRoots = gsetRootsIn(dirs)
    check gsetRoots.len > 0
    if gsetRoots.len > 0:
      check gsetRoots[0] == normal(fx.siblingGset)

    # The control (anti-vacuity): the same launch with the set the unfixed
    # resolver chose -- the engine's copy of nim-shm-gset in place of the
    # sibling, on the command and in the child's `$SHM_GSET_SRC` -- fails
    # as the issue did, so the fixture tells the two sets apart.
    var mixedArgv: seq[string]
    for arg in launch.argv:
      mixedArgv.add(arg.replace(fx.siblingGset, fx.engineGset))
    var mixedEnv: seq[(string, string)]
    for entry in launch.env:
      if entry[0] != "SHM_GSET_SRC": mixedEnv.add(entry)
    mixedEnv.add(("SHM_GSET_SRC", fx.engineGset))
    let mixed = runCommand(asVerb(mixedArgv, ["check", "--hints:off",
      "--warnings:off"]), cwd = fx.root / "scratch", raiseOnFailure = false,
      withEnv = mixedEnv)
    checkpoint("compile with the engine's copy: " & mixed.output)
    check mixed.exitCode != 0
    check "readPolicyWord" in mixed.output

    let compile = runCommand(asVerb(launch.argv, ["check", "--hints:off",
      "--warnings:off"]), cwd = fx.root / "scratch", raiseOnFailure = false,
      withEnv = launch.env)
    checkpoint("compile: " & compile.output)
    check compile.exitCode == 0

  test "the caller's io-mon with only the engine's nim-shm-gset is refused":
    fx = makeFixture(withGsetSibling = false)
    var message = ""
    try:
      discard bootstrapSiblingPackagePathFlagsFor(fx.sdk,
        fx.sdk.parentDir, runningEngineSourceIdentity(),
        recipeConfigurationWorkspaceRoots(fx.recipe))
    except SiblingSourceUnavailableError as err:
      message = err.msg
    checkpoint("refusal: " & message)
    check "IO_MON_SRC" in message
    check "SHM_GSET_SRC" in message
    check fx.projectIoMon in message
    check fx.engineGset in message
    # The provider compile is refused before its compiler starts: planning
    # its command already resolves the packages.
    expect SiblingSourceUnavailableError:
      discard providerCompileCommand(fx.recipe,
        fx.root / "out" / "project-provider", fx.sdk)

  test "the same set is accepted once the caller names nim-shm-gset too":
    # The negative control: one side (the caller's) for every library.
    fx = makeFixture(withGsetSibling = false)
    let named = fx.root / "store" / "project-shm-gset" / "src"
    writeNewerGset(named)
    putEnv("SHM_GSET_SRC", named)
    let packagePaths = bootstrapSiblingPackagePathFlagsFor(fx.sdk,
      fx.sdk.parentDir, runningEngineSourceIdentity(),
      recipeConfigurationWorkspaceRoots(fx.recipe))
    check ("--path:" & named) in packagePaths.flags
    check ("--path:" & fx.projectIoMon) in packagePaths.flags

  test "a sibling stale against the pin does not replace the engine's copy":
    # The engine's copy of nim-shm-gset stands in for a workspace sibling
    # that is stale against the pin of the engine's own source tree
    # (`staleSiblingRoot`). The caller's io-mon is the project's, so the set
    # is mixed -- but the stale sibling is not an acceptable replacement:
    # taking it would undo the pin verdict and pair io-mon with a revision
    # of its library older than the pin. The set is refused instead.
    fx = makeFixture(withGsetSibling = false)
    let checkout = fx.ws / "nim-shm-gset"
    createDir(checkout)
    sh("git init -q -b main", checkout)
    sh("git config user.email tester@example.invalid", checkout)
    sh("git config user.name Tester", checkout)
    sh("git config commit.gpgsign false", checkout)
    writeOlderGset(fx.siblingGset)
    sh("git add -A && git commit -q -m base", checkout)
    let base = execCmdEx("git rev-parse HEAD", workingDir = checkout).output.strip()
    writeNewerGset(fx.siblingGset)
    sh("git add -A && git commit -q -m pin", checkout)
    let pin = execCmdEx("git rev-parse HEAD", workingDir = checkout).output.strip()
    # Stale: on a side branch off `base`, not containing the pin. Its
    # content would satisfy io-mon, so only the pin verdict tells it apart.
    sh("git checkout -q -b side " & base, checkout)
    writeNewerGset(fx.siblingGset)
    writeFile(fx.siblingGset / "stale.txt", "stale\n")
    sh("git add -A && git commit -q -m stale", checkout)
    # The SDK is this engine's own source tree, and pins nim-shm-gset.
    writeFile(fx.sdk / "flake.lock", "{ \"nodes\": { \"nim-shm-gset\": " &
      "{ \"locked\": { \"owner\": \"metacraft-labs\", \"repo\": " &
      "\"nim-shm-gset\", \"rev\": \"" & pin & "\", \"type\": \"github\" } }, " &
      "\"root\": { \"inputs\": { \"nim-shm-gset\": \"nim-shm-gset\" } } }, " &
      "\"root\": \"root\", \"version\": 7 }\n")
    let identity = EngineSourceIdentity(roots: @[fx.sdk],
      builtRoots: @[("SHM_GSET_SRC", fx.engineGset)])
    var message = ""
    var flags: seq[string]
    try:
      flags = bootstrapSiblingPackagePathFlagsFor(fx.sdk, fx.sdk.parentDir,
        identity, recipeConfigurationWorkspaceRoots(fx.recipe)).flags
    except SiblingSourceUnavailableError as err:
      message = err.msg
    checkpoint("resolved: " & $flags)
    checkpoint("refusal: " & message)
    check ("--path:" & fx.siblingGset) notin flags
    check "IO_MON_SRC" in message
    check "SHM_GSET_SRC" in message
    check fx.engineGset in message
    # The control: the same sibling at the pin replaces the engine's copy.
    sh("git checkout -q main", checkout)
    let atPin = bootstrapSiblingPackagePathFlagsFor(fx.sdk, fx.sdk.parentDir,
      identity, recipeConfigurationWorkspaceRoots(fx.recipe))
    check ("--path:" & fx.siblingGset) in atPin.flags
    check ("--path:" & fx.engineGset) notin atPin.flags

  test "the engine's io-mon with the caller's nim-shm-gset is refused":
    # The other direction: io-mon is the engine's own copy, the library it
    # builds on is the caller's.
    fx = makeFixture(withGsetSibling = false)
    let engineIoMon = fx.root / "store" / "engine-io-mon" / "src"
    writeProjectIoMon(engineIoMon)
    delEnv("IO_MON_SRC")
    seedSourcePackageEnvironment([("IO_MON_SRC", engineIoMon)])
    let named = fx.root / "store" / "project-shm-gset" / "src"
    writeNewerGset(named)
    putEnv("SHM_GSET_SRC", named)
    var message = ""
    try:
      discard bootstrapSiblingPackagePathFlagsFor(fx.sdk,
        fx.sdk.parentDir, runningEngineSourceIdentity(),
        recipeConfigurationWorkspaceRoots(fx.recipe))
    except SiblingSourceUnavailableError as err:
      message = err.msg
    checkpoint("refusal: " & message)
    check "IO_MON_SRC" in message
    check "SHM_GSET_SRC" in message
    check engineIoMon in message
    check named in message

  test "the engine's io-mon with the engine's libraries is accepted":
    # The negative control on the engine's side: every library its own copy.
    fx = makeFixture(withGsetSibling = false)
    let engineIoMon = fx.root / "store" / "engine-io-mon" / "src"
    writeProjectIoMon(engineIoMon)
    let engineHooks = fx.root / "store" / "engine-hooks" / "src"
    let engineCliSpec = fx.root / "store" / "engine-cli-spec" / "src"
    writeMarkedTree(engineHooks, "stackable_hooks.nim")
    writeMarkedTree(engineCliSpec, "clispec.nim")
    for name in ["IO_MON_SRC", "STACKABLE_HOOKS_SRC", "CLI_SPEC_SRC"]:
      delEnv(name)
    seedSourcePackageEnvironment([("IO_MON_SRC", engineIoMon),
      ("STACKABLE_HOOKS_SRC", engineHooks), ("CLI_SPEC_SRC", engineCliSpec)])
    let packagePaths = bootstrapSiblingPackagePathFlagsFor(fx.sdk,
      fx.sdk.parentDir, runningEngineSourceIdentity(),
      recipeConfigurationWorkspaceRoots(fx.recipe))
    check ("--path:" & engineIoMon) in packagePaths.flags
    check ("--path:" & fx.engineGset) in packagePaths.flags
