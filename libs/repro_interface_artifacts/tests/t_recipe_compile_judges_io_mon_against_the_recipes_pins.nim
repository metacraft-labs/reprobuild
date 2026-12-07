## A recipe compile of ANOTHER project judges the workspace checkouts of the
## packages it resolves -- io-mon, the libraries io-mon builds on
## (`nim-stackable-hooks`, `nim-shm-gset`, `nim-cli-spec`), runquota and the
## rest -- against the pins of the recipe's own repository whenever it pins
## them, not against the pins of this engine's source tree. The engine's own copy stands in only when the recipe's
## repository pins none of them or has no checkout of one; the one-side rule
## (io-mon and its libraries from one side) still holds, and the engine
## compiling its own recipe is judged against its own pins as before.
##
## Spec: Cross-Repo-Source-Consumption.md §9.2b, "One side per package and
## the libraries it builds on"; Unified-Locking-And-Hooks.md §13.5, "The
## sources a recipe compile reads".
##
## The case it guards, measured 2026-12-06 on codetracer's pre-push with an
## engine built from reprobuild d525c28bd5: the workspace's io-mon sat at
## 0e76510, exactly codetracer's lock pin, and its three libraries sat at
## codetracer's pins too. The engine's source tree pins io-mon at 82e4ce5.
## io-mon's sibling was judged against THAT pin, called stale, and replaced by
## the engine's copy, while the libraries -- also judged against the engine's
## pins, which they happened to meet -- stayed the workspace checkouts. The
## one-side rule then refused the set, and its remedy told the reader to
## check io-mon out beside the recipe, where it already was. runquota was
## judged against the engine's pin the same way (codetracer 607f48d9936 pins
## 8160685d8856, the engine 19a616f2ef07).
##
## Fixture: a reprobuild-shaped SDK tree outside the workspace (not a
## checkout), named as this engine's own source tree by the identity the test
## passes, which pins io-mon at revision B and builds with an io-mon copy of
## revision B. A project repository in the workspace whose `repro.lock` pins
## io-mon at revision A and each library at its checkout's revision. Workspace
## checkouts of io-mon (at A, with B in its history after it) and of the three
## libraries, clean and at the project's pins; and the same two-revision
## arrangement for runquota (project pin A, engine pin and built copy B). Every step is the engine's own
## resolver (`bootstrapSiblingPackagePathFlagsFor`) and the provider compile's
## planned command (`providerCompileCommand`), with real git repositories. The
## process environment and working directory are mutated, so this binary runs
## on its own.
##
## Unfixed (reprobuild `agents` e91f4daf90): the first case is refused with
## "refusing to compile one package against a library from another revision
## set: IO_MON_SRC ... this engine's own copy" and takes the engine's runquota
## in place of the checkout at the project's pin, the provider compile of the
## second is refused with "no acceptable source for IO_MON_SRC", and the
## sibling stale against the project's own pin is taken.

import std/[os, osproc, strutils, tempfiles, unittest]

import repro_interface_artifacts

const
  ClearedVariables = ["IO_MON_SRC", "SHM_GSET_SRC", "STACKABLE_HOOKS_SRC",
    "CLI_SPEC_SRC", "RUNQUOTA_SRC", "REPRO_SIBLING_POLICY",
    "REPRO_SIBLING_PINNED", "REPROBUILD_SOURCE_ROOT", "REPROBUILD_REPO_ROOT",
    "REPROBUILD_LIBS_DIR", SeededSourceEnvironmentVar]
  Libraries = [("nim-stackable-hooks", "stackable_hooks.nim"),
    ("nim-shm-gset", "shm_gset.nim"), ("nim-cli-spec", "clispec.nim")]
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

proc lockEntry(name, revision: string): string =
  "{ name = \"" & name & "\", coord_kind = \"vcs\", url = " &
    "\"https://example.invalid/" & name & "\", ref = \"agents\", " &
    "revision = \"" & revision & "\", integrity = \"git-sha1:" & revision &
    "\", version = \"\", visibility = \"public\", participation = \"\", " &
    "depends = \"\", tags = \"\" }"

type Fixture = object
  root, ws, sdk, project, recipe, engineIoMon, engineRunquota: string
  ioMon: string                ## the workspace checkout of io-mon
  revA, revB: string           ## io-mon's two revisions: A < B
  runquota: string             ## the workspace checkout of runquota
  runquotaA, runquotaB: string ## runquota's two revisions: A < B
  libraryRevs: seq[(string, string)]
  identity: EngineSourceIdentity

proc writeProjectPins(fx: Fixture; ioMonPin: string) =
  ## The project's `repro.lock`: io-mon at ``ioMonPin`` ("" pins none), each
  ## library at its checkout's revision.
  var entries: seq[string]
  if ioMonPin.len > 0:
    entries.add(lockEntry("io-mon", ioMonPin))
  entries.add(lockEntry("runquota", fx.runquotaA))
  for (name, rev) in fx.libraryRevs:
    entries.add(lockEntry(name, rev))
  writeFile(fx.project / "repro.lock", "version = 1\ndeps = [" &
    entries.join(", ") & "]\n")

proc writeSdkPins(fx: Fixture; ioMonPin: string) =
  ## The SDK's `.github/sibling-repos`: io-mon at ``ioMonPin``, each library
  ## at the revision the project pins too (as reprobuild's and codetracer's
  ## pins of them agreed in the measured case).
  var text = "io-mon=" & ioMonPin & "\nrunquota=" & fx.runquotaB & "\n"
  for (name, rev) in fx.libraryRevs:
    text.add(name & "=" & rev & "\n")
  createDir(fx.sdk / ".github")
  writeFile(fx.sdk / ".github" / "sibling-repos", text)

proc makeFixture(): Fixture =
  result.root = createTempDir("repro-io-mon-recipe-pins-", "")
  result.ws = result.root / "ws"
  # The SDK lies OUTSIDE the workspace, as the engine's store copy of its
  # sources does: the DSL marker, not a checkout.
  result.sdk = result.root / "store" / "reprobuild-source"
  createDir(result.sdk / "libs" / "repro_project_dsl" / "src")
  writeFile(result.sdk / "libs" / "repro_project_dsl" / "src" /
    "repro_project_dsl.nim", "")
  writeFile(result.sdk / "repro.nim", "")
  # io-mon's workspace checkout: revision A, then revision B, back at A.
  result.ioMon = result.ws / "io-mon"
  initRepo(result.ioMon)
  createDir(result.ioMon / "src")
  writeFile(result.ioMon / "src" / "io_mon.nim", "const revision* = \"A\"\n")
  result.revA = commitAll(result.ioMon, "A")
  writeFile(result.ioMon / "src" / "io_mon.nim", "const revision* = \"B\"\n")
  result.revB = commitAll(result.ioMon, "B")
  sh("git checkout -q " & result.revA, result.ioMon)
  # The engine's own copy of io-mon, of revision B.
  result.engineIoMon = result.root / "store" / "engine-io-mon" / "src"
  createDir(result.engineIoMon)
  writeFile(result.engineIoMon / "io_mon.nim", "const revision* = \"B\"\n")
  # runquota's workspace checkout, the same way: the project pins A, the
  # engine B, and the engine was built with a copy of B.
  result.runquota = result.ws / "runquota"
  initRepo(result.runquota)
  createDir(parentDir(result.runquota / RunquotaMarker))
  writeFile(result.runquota / RunquotaMarker, "const revision* = \"A\"\n")
  result.runquotaA = commitAll(result.runquota, "A")
  writeFile(result.runquota / RunquotaMarker, "const revision* = \"B\"\n")
  result.runquotaB = commitAll(result.runquota, "B")
  sh("git checkout -q " & result.runquotaA, result.runquota)
  result.engineRunquota = result.root / "store" / "engine-runquota"
  createDir(parentDir(result.engineRunquota / RunquotaMarker))
  writeFile(result.engineRunquota / RunquotaMarker,
    "const revision* = \"B\"\n")
  # The three libraries, each one commit, which both repositories pin.
  for (name, marker) in Libraries:
    let checkout = result.ws / name
    initRepo(checkout)
    createDir(checkout / "src")
    writeFile(checkout / "src" / marker, "")
    result.libraryRevs.add((name, commitAll(checkout, "pin")))
  # The project: codetracer's shape, a repository with a configuration that
  # reaches its siblings as `../<name>`, and its own pins.
  result.project = result.ws / "project"
  initRepo(result.project)
  writeFile(result.project / "config.nims", """
import std/os
let workspaceRoot = currentSourcePath().parentDir().parentDir()
for name in ["io-mon", "nim-stackable-hooks", "nim-shm-gset", "nim-cli-spec"]:
  if dirExists(workspaceRoot / name / "src"):
    switch("path", workspaceRoot / name / "src")
""")
  result.recipe = result.project / "repro.nim"
  writeFile(result.recipe, "import io_mon\ndiscard revision\n")
  result.writeProjectPins(result.revA)
  discard commitAll(result.project, "project")
  result.writeSdkPins(result.revB)
  # The SDK is this engine's own source tree, built with io-mon B.
  result.identity = EngineSourceIdentity(roots: @[result.sdk],
    builtRoots: @[("IO_MON_SRC", result.engineIoMon),
      ("RUNQUOTA_SRC", result.engineRunquota)])
  # The provider compile's SDK is this tree, not the checkout this test
  # binary was built in.
  putEnv("REPROBUILD_REPO_ROOT", result.sdk)
  # The compile runs from the project's checkout, as `repro lock refresh`
  # and the pre-push gate do.
  setCurrentDir(result.project)

proc resolve(fx: Fixture; recipe: string): SiblingPackagePaths =
  # The consumer's workspace is the parent of the project's checkout, as
  # for a compile whose work directory is the project.
  bootstrapSiblingPackagePathFlagsFor(fx.sdk, fx.ws, fx.identity,
    recipeConfigurationWorkspaceRoots(recipe), recipeRepositoryRoot(recipe))

proc refusalOf(fx: Fixture; recipe: string): string =
  try:
    discard fx.resolve(recipe)
  except SiblingSourceUnavailableError as err:
    result = err.msg

proc wsSrc(fx: Fixture; name: string): string = fx.ws / name / "src"

suite "a recipe compile judges io-mon against the recipe's pins":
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

  test "siblings at the project's pins are taken although the engine pins another io-mon":
    fx = makeFixture()
    check recipeRepositoryRoot(fx.recipe) == fx.project
    var paths: SiblingPackagePaths
    var refusal = ""
    try:
      paths = fx.resolve(fx.recipe)
    except SiblingSourceUnavailableError as err:
      refusal = err.msg
    checkpoint("refusal: " & refusal)
    checkpoint("resolved: " & $paths.flags)
    check refusal == ""
    # All four from the workspace: the project's side.
    check ("--path:" & fx.wsSrc("io-mon")) in paths.flags
    for (name, _) in Libraries:
      check ("--path:" & fx.wsSrc(name)) in paths.flags
    check ("--path:" & fx.engineIoMon) notin paths.flags
    check paths.notices.len == 0
    check ("IO_MON_SRC", fx.wsSrc("io-mon")) in paths.chosenRoots
    # runquota too: its checkout at the project's pin A is taken, not the
    # engine's copy built for its own pin B.
    check ("RUNQUOTA_SRC", fx.runquota) in paths.chosenRoots
    for flag in paths.flags:
      check fx.engineRunquota notin flag

  test "the provider compile of the project's recipe takes the workspace io-mon":
    # The engine's real call chain from a recipe path (`providerCompileCommand`
    # finds the recipe's repository itself), with this process's own identity:
    # the SDK is not this engine's tree here, so a sibling judged stale
    # against the SDK's pin is refused rather than replaced.
    fx = makeFixture()
    var command: seq[string]
    var refusal = ""
    try:
      command = providerCompileCommand(fx.recipe,
        fx.root / "out" / "project-provider", fx.sdk)
    except SiblingSourceUnavailableError as err:
      refusal = err.msg
    checkpoint("refusal: " & refusal)
    checkpoint("command: " & $command)
    check refusal == ""
    check ("--path:" & fx.wsSrc("io-mon")) in command
    check ("--path:" & fx.engineIoMon) notin command
    # The child is told the workspace io-mon, not another tree.
    let selection = providerCompileSourceSelection(fx.sdk, fx.recipe)
    for (name, root) in selection.env:
      if name == "IO_MON_SRC":
        check root == fx.wsSrc("io-mon")

  test "a sibling stale against the project's own pin is refused, naming that pin":
    # The project pins io-mon at B; its checkout is at A. The SDK pins A, so
    # judged against the SDK's pin the sibling would have been taken.
    fx = makeFixture()
    fx.writeProjectPins(fx.revB)
    fx.writeSdkPins(fx.revA)
    let refusal = fx.refusalOf(fx.recipe)
    checkpoint("refusal: " & refusal)
    check "IO_MON_SRC" in refusal
    check (fx.project & " pins 'io-mon' at " & fx.revB) in refusal
    check fx.ioMon in refusal
    # The control: at the project's pin, the same sibling is taken.
    sh("git checkout -q " & fx.revB, fx.ioMon)
    check ("--path:" & fx.wsSrc("io-mon")) in fx.resolve(fx.recipe).flags

  test "a project that pins no io-mon is judged against the engine's pins":
    # The engine's copy stands in for an io-mon the recipe's repository does
    # not pin, and the libraries are the workspace's: still refused as a
    # mixed set, and the refusal now says which pin the sibling was judged
    # against and why it was rejected.
    fx = makeFixture()
    fx.writeProjectPins("")
    let refusal = fx.refusalOf(fx.recipe)
    checkpoint("refusal: " & refusal)
    check "refusing to compile one package against a library from another " &
      "revision set" in refusal
    check fx.engineIoMon in refusal
    check ("its workspace checkout " & fx.ioMon & " was judged against the " &
      "revision " & fx.revB & " that " & fx.sdk & " pins for 'io-mon'") in
      refusal
    check "rejected: " in refusal
    check ("git -C " & quoteShell(fx.ioMon) & " checkout " & fx.revB) in
      refusal
    # The misleading remedy is gone: the checkout is already beside the recipe.
    check "check its repository out beside the recipe's" notin refusal

  test "the engine's own recipe is judged against the engine's pins as before":
    fx = makeFixture()
    # The SDK's own recipe: its repository is the SDK. Judged against the
    # SDK's pin B, the sibling at A is replaced by the engine's copy built
    # for B; the libraries meet the SDK's pins, so the set is mixed and
    # refused -- what an engine always did here.
    var own = ""
    try:
      discard bootstrapSiblingPackagePathFlagsFor(fx.sdk, fx.sdk.parentDir,
        fx.identity, recipeConfigurationWorkspaceRoots(fx.recipe), fx.sdk)
    except SiblingSourceUnavailableError as err:
      own = err.msg
    checkpoint("own recipe: " & own)
    check fx.engineIoMon in own
    check "STACKABLE_HOOKS_SRC" in own
    # A reprobuild checkout in the workspace, pinning io-mon at A: its pins
    # are not consulted either; the engine's source tree's are.
    let checkout = fx.ws / "reprobuild"
    initRepo(checkout)
    createDir(checkout / "libs" / "repro_project_dsl" / "src")
    writeFile(checkout / "libs" / "repro_project_dsl" / "src" /
      "repro_project_dsl.nim", "")
    writeFile(checkout / "repro.lock", "version = 1\ndeps = [" &
      lockEntry("io-mon", fx.revA) & "]\n")
    writeFile(checkout / "repro.nim", "")
    discard commitAll(checkout, "reprobuild")
    let refusal = fx.refusalOf(checkout / "repro.nim")
    checkpoint("refusal: " & refusal)
    check fx.engineIoMon in refusal
    check ("that " & fx.sdk & " pins for 'io-mon'") in refusal

  test "an IO_MON_SRC naming the workspace checkout is judged as that checkout":
    # The remedy the measured refusal suggested: set `IO_MON_SRC` to the
    # workspace's io-mon. A variable naming the sibling IS the sibling, and
    # is judged as one -- against the project's pin, which it meets.
    fx = makeFixture()
    putEnv("IO_MON_SRC", fx.wsSrc("io-mon"))
    var paths: SiblingPackagePaths
    var refusal = ""
    try:
      paths = fx.resolve(fx.recipe)
    except SiblingSourceUnavailableError as err:
      refusal = err.msg
    checkpoint("refusal: " & refusal)
    check refusal == ""
    check ("--path:" & fx.wsSrc("io-mon")) in paths.flags
    check ("--path:" & fx.engineIoMon) notin paths.flags

  test "a caller's IO_MON_SRC is honoured as the caller's pinned tree":
    # The project pins io-mon at B and its checkout is at A (stale against
    # both repositories' pins); the caller names a tree of its own.
    fx = makeFixture()
    fx.writeProjectPins(fx.revB)
    let named = fx.root / "elsewhere" / "io-mon" / "src"
    createDir(named)
    writeFile(named / "io_mon.nim", "const revision* = \"B\"\n")
    putEnv("IO_MON_SRC", named)
    var paths: SiblingPackagePaths
    var refusal = ""
    try:
      paths = fx.resolve(fx.recipe)
    except SiblingSourceUnavailableError as err:
      refusal = err.msg
    checkpoint("refusal: " & refusal)
    checkpoint("resolved: " & $paths.flags)
    check refusal == ""
    check ("--path:" & named) in paths.flags
    check ("--path:" & fx.wsSrc("io-mon")) notin paths.flags
    check ("--path:" & fx.engineIoMon) notin paths.flags
    for (name, _) in Libraries:
      check ("--path:" & fx.wsSrc(name)) in paths.flags
