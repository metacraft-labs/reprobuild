## A recipe compile whose io-mon resolved to this engine's own copy, while a
## library io-mon builds on is on the project's side, takes io-mon from the
## project's workspace checkout instead -- found where the recipe's
## configuration finds it and judged against the pins like any sibling the
## resolver takes -- and compiles the whole set from the workspace. Only a
## package with no such checkout, or one stale against its pin, keeps the
## one-side refusal.
##
## Spec: Cross-Repo-Source-Consumption.md §9.2b, "One side per package and
## the libraries it builds on" (amended 2026-12-13: "The engine's package
## with a project library").
##
## The case it guards, measured 2026-12-13 with the pinned engine 0.2.38
## (reprobuild 988974bf): `repro lock refresh` in reprobuild compiles the
## nim-stackable-hooks producer recipe (`<ws>/nim-stackable-hooks/repro.nim`,
## read because reprobuild depends on it). The SDK is the engine's store copy
## of its sources and the compile runs from a scratch directory, so the
## resolver never anchors at `<ws>`. nim-stackable-hooks resolved to the
## recipe's own tree, the project's side; io-mon found no candidate and took
## the engine's seeded copy, although `<ws>/io-mon` sat clean at the pin. The
## one-side rule refused the set with "IO_MON_SRC (io_mon.nim) resolves to
## <store>, this engine's own copy (its workspace checkout <ws>/io-mon was
## judged against the revision 5693a90f… and not taken), but
## STACKABLE_HOOKS_SRC (stackable_hooks.nim) … resolves to
## <ws>/nim-stackable-hooks/src, the workspace checkout", and its remedy --
## bring io-mon to the pin -- changed nothing: the checkout was already
## there.
##
## Fixture: a reprobuild-shaped SDK tree outside the workspace (not a
## checkout), named as this engine's own source tree by the identity the test
## passes; its `.github/sibling-repos` pins io-mon at P and each library at
## its checkout's first revision. This engine's copies of io-mon,
## nim-stackable-hooks, nim-shm-gset and nim-cli-spec lie outside the
## workspace, are the roots the identity says the engine was built with, and
## are SEEDED (`seedSourcePackageEnvironment`) as the packaged engine seeds
## them. In the workspace: io-mon (a real git checkout, clean at P),
## nim-shm-gset and nim-cli-spec (at their pins), and nim-stackable-hooks,
## the recipe's repository, holding its package, a `config.nims` that reaches
## `../io-mon/src` and the other siblings, and a `repro.nim` importing io_mon.
## The compile runs from a scratch directory outside the workspace. Every
## step is the engine's own: the resolver
## (`bootstrapSiblingPackagePathFlagsFor`) and the provider compile's source
## selection (`providerCompileSourceSelection`), with real git repositories.
## No mocks. The process environment and working directory are mutated, so
## this binary runs on its own.
##
## Unfixed (reprobuild `agents` fa007a2bc): the first case is refused with
## "refusing to compile one package against a library from another revision
## set: IO_MON_SRC (io_mon.nim) resolves to <store>/engine-io-mon/src, this
## engine's own copy (its workspace checkout <ws>/io-mon was judged against
## the revision P that <sdk> pins for 'io-mon', and not taken), but
## STACKABLE_HOOKS_SRC … resolves to <ws>/nim-stackable-hooks/src, the
## workspace checkout" -- the issue's failure.

import std/[os, osproc, strutils, tempfiles, unittest]

import repro_interface_artifacts

const
  ClearedVariables = ["IO_MON_SRC", "SHM_GSET_SRC", "STACKABLE_HOOKS_SRC",
    "CLI_SPEC_SRC", "RUNQUOTA_SRC", "REPRO_SIBLING_POLICY",
    "REPRO_SIBLING_PINNED", "REPROBUILD_SOURCE_ROOT", "REPROBUILD_REPO_ROOT",
    "REPROBUILD_LIBS_DIR", SeededSourceEnvironmentVar]
  Packages = [
    ("IO_MON_SRC", "io-mon", "io_mon.nim"),
    ("STACKABLE_HOOKS_SRC", "nim-stackable-hooks", "stackable_hooks.nim"),
    ("SHM_GSET_SRC", "nim-shm-gset", "shm_gset.nim"),
    ("CLI_SPEC_SRC", "nim-cli-spec", "clispec.nim")]
  PinnedLibraries = [("nim-shm-gset", "shm_gset.nim"),
    ("nim-cli-spec", "clispec.nim")]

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

type Fixture = object
  root, ws, sdk, hooks, recipe: string
  ioMon: string                     ## the workspace checkout of io-mon
  ioMonBase, ioMonPin: string       ## io-mon's revisions: base < P
  engineCopies: seq[(string, string)]
    ## `(envName, root)`: this engine's own copy of each package
  identity: EngineSourceIdentity

proc engineCopyOf(fx: Fixture; envName: string): string =
  for (name, root) in fx.engineCopies:
    if name == envName: return root

proc wsSrc(fx: Fixture; name: string): string = fx.ws / name / "src"

proc makeFixture(): Fixture =
  result.root = createTempDir("repro-io-mon-beside-own-library-", "")
  result.ws = result.root / "ws"
  # The SDK lies OUTSIDE the workspace, as the engine's store copy of its
  # sources does: the DSL marker, not a checkout.
  result.sdk = result.root / "store" / "reprobuild-source"
  createDir(result.sdk / "libs" / "repro_project_dsl" / "src")
  writeFile(result.sdk / "libs" / "repro_project_dsl" / "src" /
    "repro_project_dsl.nim", "")
  writeFile(result.sdk / "repro.nim", "")
  # io-mon's workspace checkout: a base revision, then the pin P, at P.
  result.ioMon = result.ws / "io-mon"
  initRepo(result.ioMon)
  createDir(result.ioMon / "src")
  writeFile(result.ioMon / "src" / "io_mon.nim", "const revision* = \"base\"\n")
  result.ioMonBase = commitAll(result.ioMon, "base")
  writeFile(result.ioMon / "src" / "io_mon.nim", "const revision* = \"P\"\n")
  result.ioMonPin = commitAll(result.ioMon, "pin")
  # nim-shm-gset and nim-cli-spec: one commit each, which the SDK pins.
  var pins = "io-mon=" & result.ioMonPin & "\n"
  for (name, marker) in PinnedLibraries:
    let checkout = result.ws / name
    initRepo(checkout)
    createDir(checkout / "src")
    writeFile(checkout / "src" / marker, "")
    pins.add(name & "=" & commitAll(checkout, "pin") & "\n")
  # nim-stackable-hooks: the recipe's repository, holding its own package, a
  # configuration that reaches its siblings as `../<name>/src` (as the real
  # one reaches `../io-mon/src`), and a recipe that imports io-mon.
  result.hooks = result.ws / "nim-stackable-hooks"
  initRepo(result.hooks)
  createDir(result.hooks / "src")
  writeFile(result.hooks / "src" / "stackable_hooks.nim", "")
  writeFile(result.hooks / "config.nims", """
import std/os
let workspaceRoot = currentSourcePath().parentDir().parentDir()
for name in ["io-mon", "nim-shm-gset", "nim-cli-spec"]:
  if dirExists(workspaceRoot / name / "src"):
    switch("path", workspaceRoot / name / "src")
""")
  result.recipe = result.hooks / "repro.nim"
  writeFile(result.recipe, "import io_mon\ndiscard revision\n")
  pins.add("nim-stackable-hooks=" & commitAll(result.hooks, "hooks") & "\n")
  createDir(result.sdk / ".github")
  writeFile(result.sdk / ".github" / "sibling-repos", pins)
  # This engine's own copies, outside the workspace: io-mon of revision P,
  # and each library. They are the roots the engine was built with, and
  # they are seeded as the packaged engine seeds them.
  for (envName, name, marker) in Packages:
    let copy = result.root / "store" / ("engine-" & name) / "src"
    createDir(copy)
    writeFile(copy / marker,
      if envName == "IO_MON_SRC": "const revision* = \"P\"\n" else: "")
    result.engineCopies.add((envName, copy))
  result.identity = EngineSourceIdentity(roots: @[result.sdk],
    builtRoots: result.engineCopies)
  seedSourcePackageEnvironment(result.engineCopies)
  doAssert getEnv("IO_MON_SRC") == result.engineCopyOf("IO_MON_SRC")
  # The provider compile's SDK is this tree, not the checkout this test
  # binary was built in.
  putEnv("REPROBUILD_REPO_ROOT", result.sdk)
  # The compile runs from its own scratch directory, outside the workspace.
  createDir(result.root / "scratch")
  setCurrentDir(result.root / "scratch")

proc resolve(fx: Fixture): SiblingPackagePaths =
  bootstrapSiblingPackagePathFlagsFor(fx.sdk, fx.sdk.parentDir, fx.identity,
    recipeConfigurationWorkspaceRoots(fx.recipe),
    recipeRepositoryRoot(fx.recipe))

suite "a recipe compile takes io-mon from the workspace beside its own library":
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

  test "io-mon at its pin is taken from the workspace, with the recipe's own nim-stackable-hooks":
    fx = makeFixture()
    check recipeRepositoryRoot(fx.recipe) == fx.hooks
    var paths: SiblingPackagePaths
    var refusal = ""
    try:
      paths = fx.resolve()
    except SiblingSourceUnavailableError as err:
      refusal = err.msg
    checkpoint("refusal: " & refusal)
    checkpoint("resolved: " & $paths.flags)
    checkpoint("notices: " & $paths.notices)
    checkpoint("displaced: " & $paths.displaced)
    check refusal == ""
    # All four from the workspace: the project's side.
    for (_, name, _) in Packages:
      check ("--path:" & fx.wsSrc(name)) in paths.flags
    for (_, copy) in fx.engineCopies:
      check ("--path:" & copy) notin paths.flags
    check fx.ioMon notin paths.displaced
    check ("IO_MON_SRC", fx.wsSrc("io-mon")) in paths.chosenRoots
    # The switch is said, naming both roots.
    var said = false
    for notice in paths.notices:
      if "IO_MON_SRC" in notice and fx.wsSrc("io-mon") in notice and
          fx.engineCopyOf("IO_MON_SRC") in notice:
        said = true
    check said
    # The provider compile's child is told the workspace io-mon, never the
    # engine's seeded copy, and no workspace checkout is displaced.
    let selection = providerCompileSourceSelection(fx.sdk, fx.recipe)
    checkpoint("child environment: " & $selection.env)
    check ("IO_MON_SRC", fx.engineCopyOf("IO_MON_SRC")) notin selection.env
    var told = false
    for (name, root) in selection.env:
      if name == "IO_MON_SRC":
        told = true
        check root == fx.wsSrc("io-mon")
    check told
    check fx.ioMon notin selection.displaced

  test "an io-mon checkout stale against its pin is still refused":
    # The negative control the issue names: io-mon's checkout sits on a side
    # branch that does not contain the pin P (its content is otherwise
    # fine, so only the pin verdict tells it apart), and nim-stackable-hooks
    # is the recipe's own tree, moved off any pin. The engine's copy stood in
    # for io-mon because the checkout is stale; taking that checkout anyway
    # would undo the verdict. The set is refused, naming both packages.
    fx = makeFixture()
    sh("git checkout -q -b side " & fx.ioMonBase, fx.ioMon)
    writeFile(fx.ioMon / "src" / "io_mon.nim", "const revision* = \"P\"\n")
    writeFile(fx.ioMon / "src" / "stale.txt", "stale\n")
    discard commitAll(fx.ioMon, "stale")
    writeFile(fx.hooks / "src" / "stackable_hooks.nim", "# moved on\n")
    discard commitAll(fx.hooks, "moved")
    var refusal = ""
    var flags: seq[string]
    try:
      flags = fx.resolve().flags
    except SiblingSourceUnavailableError as err:
      refusal = err.msg
    checkpoint("resolved: " & $flags)
    checkpoint("refusal: " & refusal)
    check flags.len == 0
    check "refusing to compile one package against a library from another " &
      "revision set" in refusal
    check "IO_MON_SRC" in refusal
    check "STACKABLE_HOOKS_SRC" in refusal
    check fx.engineCopyOf("IO_MON_SRC") in refusal
    check ("its workspace checkout " & fx.ioMon & " was judged against the " &
      "revision " & fx.ioMonPin) in refusal
    check "rejected: " in refusal

  test "a library of the switched io-mon stale against its pin is refused, naming that library":
    # io-mon's checkout is taken, so its libraries are settled as for any
    # project package: nim-cli-spec (at its pin) is replaced by its
    # checkout, while nim-shm-gset, whose checkout is on a history that
    # does not contain its pin, keeps the engine's copy and the set is
    # refused -- against the switched io-mon, not against
    # nim-stackable-hooks.
    fx = makeFixture()
    # io-mon one commit past P: still taken (at or ahead of its pin), but no
    # longer the revision the engine was built with. At P it would be the
    # engine's revision set beside the engine's nim-shm-gset (the control at
    # the end).
    writeFile(fx.ioMon / "src" / "ahead.txt", "ahead\n")
    let ahead = commitAll(fx.ioMon, "ahead")
    let gset = fx.ws / "nim-shm-gset"
    sh("git checkout -q --orphan elsewhere", gset)
    writeFile(gset / "src" / "unrelated.txt", "unrelated\n")
    discard commitAll(gset, "elsewhere")
    var refusal = ""
    var flags: seq[string]
    try:
      flags = fx.resolve().flags
    except SiblingSourceUnavailableError as err:
      refusal = err.msg
    checkpoint("resolved: " & $flags)
    checkpoint("refusal: " & refusal)
    check flags.len == 0
    check "refusing to compile one package against a library from another " &
      "revision set" in refusal
    check ("IO_MON_SRC (io_mon.nim) resolves to " & fx.wsSrc("io-mon") &
      ", the workspace checkout") in refusal
    check "SHM_GSET_SRC" in refusal
    check fx.engineCopyOf("SHM_GSET_SRC") in refusal
    check ("its workspace checkout " & gset & " was judged") in refusal
    check "STACKABLE_HOOKS_SRC" notin refusal
    check "CLI_SPEC_SRC" notin refusal
    # Both revisions of io-mon are named: where it is, and the engine's.
    check ("its checkout " & fx.ioMon & " is at " & ahead & ", not the " &
      "revision " & fx.ioMonPin) in refusal
    # The control: io-mon back at P, the engine's own revision, goes with
    # the engine's nim-shm-gset.
    sh("git checkout -q " & fx.ioMonPin, fx.ioMon)
    var atPin: SiblingPackagePaths
    var atPinRefusal = ""
    try:
      atPin = fx.resolve()
    except SiblingSourceUnavailableError as err:
      atPinRefusal = err.msg
    checkpoint("io-mon at P: " & atPinRefusal)
    check atPinRefusal == ""
    check ("--path:" & fx.wsSrc("io-mon")) in atPin.flags
    check ("--path:" & fx.engineCopyOf("SHM_GSET_SRC")) in atPin.flags

  test "REPRO_SIBLING_POLICY decides the io-mon checkout as it decides any sibling":
    # `=sibling` compiles a checkout as it is, so even the stale io-mon of
    # the negative control is taken; `=pin` takes only a checkout AT the
    # pin, so an io-mon one commit ahead of it -- which the default policy
    # takes, as the developer's intent -- is refused.
    fx = makeFixture()
    sh("git checkout -q -b side " & fx.ioMonBase, fx.ioMon)
    writeFile(fx.ioMon / "src" / "stale.txt", "stale\n")
    discard commitAll(fx.ioMon, "stale")
    putEnv("REPRO_SIBLING_POLICY", "sibling")
    var refusal = ""
    var paths: SiblingPackagePaths
    try:
      paths = fx.resolve()
    except SiblingSourceUnavailableError as err:
      refusal = err.msg
    checkpoint("=sibling refusal: " & refusal)
    check refusal == ""
    check ("IO_MON_SRC", fx.wsSrc("io-mon")) in paths.chosenRoots

    sh("git checkout -q main", fx.ioMon)
    writeFile(fx.ioMon / "src" / "ahead.txt", "ahead\n")
    discard commitAll(fx.ioMon, "ahead")
    delEnv("REPRO_SIBLING_POLICY")
    refusal = ""
    try:
      paths = fx.resolve()
    except SiblingSourceUnavailableError as err:
      refusal = err.msg
    checkpoint("default refusal: " & refusal)
    check refusal == ""
    check ("IO_MON_SRC", fx.wsSrc("io-mon")) in paths.chosenRoots

    putEnv("REPRO_SIBLING_POLICY", "pin")
    # `=pin` does not take the io-mon checkout ahead of P: the engine's copy
    # of P stands in. nim-stackable-hooks, the recipe's own tree, is clean at
    # exactly the revision the engine's source tree pins for it, so beside
    # the engine's io-mon it is the engine's revision set -- the very tree
    # that io-mon was built with -- and the set compiles.
    refusal = ""
    paths = SiblingPackagePaths()
    try:
      paths = fx.resolve()
    except SiblingSourceUnavailableError as err:
      refusal = err.msg
    checkpoint("=pin at the engine's pins: " & refusal)
    check refusal == ""
    check ("IO_MON_SRC", fx.engineCopyOf("IO_MON_SRC")) in paths.chosenRoots
    check ("--path:" & fx.wsSrc("io-mon")) notin paths.flags
    # Moved off its pin, nim-stackable-hooks is another revision set, and
    # the io-mon `=pin` passed over is named.
    writeFile(fx.hooks / "src" / "stackable_hooks.nim", "# moved on\n")
    discard commitAll(fx.hooks, "moved")
    refusal = ""
    paths = SiblingPackagePaths()
    try:
      paths = fx.resolve()
    except SiblingSourceUnavailableError as err:
      refusal = err.msg
    checkpoint("=pin refusal: " & refusal)
    check paths.flags.len == 0
    check "IO_MON_SRC" in refusal
    check fx.engineCopyOf("IO_MON_SRC") in refusal
    check "STACKABLE_HOOKS_SRC" in refusal
    check "REPRO_SIBLING_POLICY=pin" in refusal
