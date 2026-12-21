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
## Libraries at the ENGINE's own pins: every recipe load in a workspace whose
## io-mon checkout sat behind the engine's pin, beside libraries at exactly
## the engine's pins, was refused, and only REPRO_SIBLING_POLICY=sibling got
## past it. When io-mon is judged against this engine's pin (its project pins none),
## found stale and replaced by the engine's copy, a library whose clean
## workspace checkout is at exactly the revision the engine's source tree
## pins for it -- the tree the engine's io-mon was built with -- is the
## engine's revision set, not another one, and the compile goes ahead. A
## library at another revision, or with uncommitted changes, is still
## refused, and the refusal names both revisions. Unfixed (reprobuild
## `agents` 920407b5f): "a project that pins no io-mon compiles its libraries
## at the engine's pins beside the engine's io-mon" is refused with
## "refusing to compile one package against a library from another revision
## set: IO_MON_SRC ... this engine's own copy ... STACKABLE_HOOKS_SRC ...
## the workspace checkout", and the refusal of a library off the engine's pin
## names only io-mon's pin.
##
## Unfixed (reprobuild `agents` e91f4daf90): the first case is refused with
## "refusing to compile one package against a library from another revision
## set: IO_MON_SRC ... this engine's own copy" and takes the engine's runquota
## in place of the checkout at the project's pin, the provider compile of the
## second is refused with "no acceptable source for IO_MON_SRC", and the
## sibling stale against the project's own pin is taken.

import std/[os, osproc, strutils, tempfiles, unittest]

import repro_interface_artifacts
import repro_core/sibling_source_policy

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

proc makeProducer(fx: Fixture; ioMonPin = ""): string =
  ## A cross-repo producer of the project in the same workspace: its own
  ## repository and configuration, pinning io-mon at ``ioMonPin`` ("" pins
  ## nothing at all, as isonim pins none of io-mon and its libraries).
  ## Answers its recipe.
  let producer = fx.ws / "producer"
  initRepo(producer)
  writeFile(producer / "config.nims", readFile(fx.project / "config.nims"))
  writeFile(producer / "repro.nim", "import io_mon\ndiscard revision\n")
  if ioMonPin.len > 0:
    writeFile(producer / "repro.lock", "version = 1\ndeps = [" &
      lockEntry("io-mon", ioMonPin) & "]\n")
  discard commitAll(producer, "producer")
  producer / "repro.nim"

proc resolveForBuild(fx: Fixture; recipe, buildRoot: string):
    SiblingPackagePaths =
  ## ``recipe`` compiled for the build of the project at ``buildRoot``.
  bootstrapSiblingPackagePathFlagsFor(fx.sdk, fx.ws, fx.identity,
    recipeConfigurationWorkspaceRoots(recipe), recipeRepositoryRoot(recipe),
    buildRoot)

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

  test "a project that pins no io-mon compiles its libraries at the engine's pins beside the engine's io-mon":
    # The issue's case: io-mon's checkout (A) is judged against the engine's
    # pin (B), found stale, and the engine's copy -- built for B -- stands in.
    # The three libraries sit clean at exactly the revisions the engine's
    # source tree pins for them, so they ARE the trees the engine's io-mon was
    # built with: one revision set, compiled without a refusal and without
    # `REPRO_SIBLING_POLICY=sibling`.
    fx = makeFixture()
    fx.writeProjectPins("")
    var paths: SiblingPackagePaths
    var refusal = ""
    try:
      paths = fx.resolve(fx.recipe)
    except SiblingSourceUnavailableError as err:
      refusal = err.msg
    checkpoint("refusal: " & refusal)
    checkpoint("resolved: " & $paths.flags)
    checkpoint("notices: " & $paths.notices)
    check refusal == ""
    check ("--path:" & fx.engineIoMon) in paths.flags
    check ("--path:" & fx.wsSrc("io-mon")) notin paths.flags
    check ("IO_MON_SRC", fx.engineIoMon) in paths.chosenRoots
    # The stale io-mon checkout is displaced, so no other layer of the
    # compile reaches it.
    check fx.ioMon in paths.displaced
    for (name, rev) in fx.libraryRevs:
      check ("--path:" & fx.wsSrc(name)) in paths.flags
      var said = false
      for notice in paths.notices:
        if (fx.ws / name) in notice and rev in notice and
            "one revision set" in notice:
          said = true
      check said

  test "a library off the engine's pin is still refused, naming both revisions":
    # The one-side rule's protection is kept: the engine's io-mon beside a
    # library checkout one commit past the revision it was built with is a
    # mix, and the refusal now says so in the engine's terms -- the revision
    # the engine was built with, and where the checkout is.
    fx = makeFixture()
    fx.writeProjectPins("")
    let shmGset = fx.ws / "nim-shm-gset"
    let pinned = headOf(shmGset)
    writeFile(shmGset / "src" / "shm_gset.nim", "const newer* = true\n")
    let ahead = commitAll(shmGset, "ahead")
    let refusal = fx.refusalOf(fx.recipe)
    checkpoint("refusal: " & refusal)
    check "refusing to compile one package against a library from another " &
      "revision set" in refusal
    check "SHM_GSET_SRC" in refusal
    check fx.engineIoMon in refusal
    # io-mon's verdict, as before: which pin it was judged against, and why.
    check ("its workspace checkout " & fx.ioMon & " was judged against the " &
      "revision " & fx.revB & " that " & fx.sdk & " pins for 'io-mon'") in
      refusal
    check "rejected: " in refusal
    check ("git -C " & quoteShell(fx.ioMon) & " checkout " & fx.revB) in
      refusal
    # The misleading remedy is gone: the checkout is already beside the recipe.
    check "check its repository out beside the recipe's" notin refusal
    # The library's side: both revisions, and the way to the engine's.
    check ("its checkout " & shmGset & " is at " & ahead & ", not the " &
      "revision " & pinned & " that " & fx.sdk & " pins for 'nim-shm-gset' " &
      "and this engine was built with") in refusal
    check ("git -C " & quoteShell(shmGset) & " checkout " & pinned) in refusal
    # The libraries still at the engine's pins are not refused.
    check "STACKABLE_HOOKS_SRC" notin refusal
    check "CLI_SPEC_SRC" notin refusal
    # The control: back at the engine's pin, the set compiles.
    sh("git checkout -q " & pinned, shmGset)
    check ("--path:" & fx.wsSrc("nim-shm-gset")) in fx.resolve(fx.recipe).flags

  test "a library at the engine's pin with uncommitted changes is refused":
    # HEAD alone does not make a checkout the engine's tree: an uncommitted
    # edit to a tracked file is not what the engine was built with.
    fx = makeFixture()
    fx.writeProjectPins("")
    let hooks = fx.ws / "nim-stackable-hooks"
    let pinned = headOf(hooks)
    writeFile(hooks / "src" / "stackable_hooks.nim", "const edited* = true\n")
    let refusal = fx.refusalOf(fx.recipe)
    checkpoint("refusal: " & refusal)
    check "STACKABLE_HOOKS_SRC" in refusal
    check ("its checkout " & hooks & " is at " & pinned & ", the revision " &
      fx.sdk & " pins for 'nim-stackable-hooks' and this engine was built " &
      "with, but its work tree is not that commit's tree: it carries " &
      "uncommitted changes or untracked files") in refusal
    # The control: without the edit, the set compiles.
    sh("git checkout -q -- .", hooks)
    check ("--path:" & fx.wsSrc("nim-stackable-hooks")) in
      fx.resolve(fx.recipe).flags

  test "a library at the engine's pin with a file git does not show is refused":
    # HEAD at the pin and a clean `git status --untracked-files=no` are not
    # enough: whatever else sits in the work tree is compiled too, and a
    # workspace root comes early on the search path, so a stray module there
    # could shadow one of another member or of the engine's io-mon. Each
    # way of holding such a file is refused, with a control after it.
    fx = makeFixture()
    fx.writeProjectPins("")
    let hooks = fx.ws / "nim-stackable-hooks"
    let marker = hooks / "src" / "stackable_hooks.nim"
    template refusedBecause(why: string) =
      block:
        let refusal = fx.refusalOf(fx.recipe)
        checkpoint("refusal: " & refusal)
        check "STACKABLE_HOOKS_SRC" in refusal
        check ("its work tree is not that commit's tree: " & why) in refusal
    template accepted() =
      check ("--path:" & fx.wsSrc("nim-stackable-hooks")) in
        fx.resolve(fx.recipe).flags
    accepted()
    # An untracked module.
    writeFile(hooks / "src" / "io_mon.nim", "const revision* = \"shadow\"\n")
    refusedBecause("it carries uncommitted changes or untracked files")
    removeFile(hooks / "src" / "io_mon.nim")
    accepted()
    # An ignored one: `git status` does not show it at all.
    writeFile(hooks / ".git" / "info" / "exclude", "*.nim\n")
    writeFile(hooks / "src" / "shadow.nim", "")
    refusedBecause("it holds ignored Nim sources or configuration " &
      "(src/shadow.nim)")
    removeFile(hooks / "src" / "shadow.nim")
    writeFile(hooks / ".git" / "info" / "exclude", "")
    accepted()
    # An edit git is told not to look at.
    sh("git update-index --assume-unchanged src/stackable_hooks.nim", hooks)
    writeFile(marker, "const edited* = true\n")
    refusedBecause("git is told to ignore changes to " &
      "src/stackable_hooks.nim (assume-unchanged or skip-worktree)")
    sh("git update-index --no-assume-unchanged src/stackable_hooks.nim", hooks)
    sh("git checkout -q -- .", hooks)
    accepted()
    sh("git update-index --skip-worktree src/stackable_hooks.nim", hooks)
    refusedBecause("git is told to ignore changes to " &
      "src/stackable_hooks.nim (assume-unchanged or skip-worktree)")
    sh("git update-index --no-skip-worktree src/stackable_hooks.nim", hooks)
    accepted()

  test "the engine's own recipe is judged against the engine's pins as before":
    fx = makeFixture()
    # The SDK's own recipe: its repository is the SDK. Judged against the
    # SDK's pin B, the sibling at A is replaced by the engine's copy built
    # for B; the libraries sit at the SDK's own pins, the trees that copy was
    # built with, so the set is one revision set and compiles.
    var own = ""
    var ownPaths: SiblingPackagePaths
    try:
      ownPaths = bootstrapSiblingPackagePathFlagsFor(fx.sdk, fx.sdk.parentDir,
        fx.identity, recipeConfigurationWorkspaceRoots(fx.recipe), fx.sdk)
    except SiblingSourceUnavailableError as err:
      own = err.msg
    checkpoint("own recipe: " & own)
    check own == ""
    check ("--path:" & fx.engineIoMon) in ownPaths.flags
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
    let paths = fx.resolve(checkout / "repro.nim")
    checkpoint("notices: " & $paths.notices)
    check ("--path:" & fx.engineIoMon) in paths.flags
    check ("--path:" & fx.wsSrc("io-mon")) notin paths.flags
    var judged = false
    for notice in paths.notices:
      if "IO_MON_SRC" in notice and fx.revB in notice and fx.sdk in notice:
        judged = true
    check judged

  test "a library's own recipe takes an io-mon checkout that passes the pin":
    # The measured case (2026-12-11, packaged engine without the fix, under
    # strace): `repro lock refresh` of a reprobuild checkout compiles the
    # provider of nim-stackable-hooks' OWN recipe, from a work directory in
    # the action cache, with the engine's store copy of its sources as the
    # SDK. The recipe's own root is the workspace's nim-stackable-hooks; io-mon's
    # candidates (beside the SDK, beside the work directory) name no
    # workspace checkout, so io-mon fell to the engine's copy and the set was
    # refused as mixed, although io-mon's checkout sat at the engine's pin
    # and the recipe's configuration reaches it. It is now looked for where
    # the configuration looks, judged against the pin, and taken.
    fx = makeFixture()
    sh("git checkout -q " & fx.revB, fx.ioMon)
    let lib = fx.ws / "nim-stackable-hooks"
    writeFile(lib / "config.nims", readFile(fx.project / "config.nims"))
    writeFile(lib / "repro.nim", "")
    discard commitAll(lib, "recipe")
    let recipe = lib / "repro.nim"
    # The other libraries, named by the caller, so only io-mon varies.
    putEnv("SHM_GSET_SRC", fx.wsSrc("nim-shm-gset"))
    putEnv("CLI_SPEC_SRC", fx.wsSrc("nim-cli-spec"))
    createDir(fx.root / "scratch")
    setCurrentDir(fx.root / "scratch")
    proc libResolve(): SiblingPackagePaths =
      bootstrapSiblingPackagePathFlagsFor(fx.sdk, fx.sdk.parentDir,
        fx.identity, recipeConfigurationWorkspaceRoots(recipe), lib)
    var paths: SiblingPackagePaths
    var refusal = ""
    try:
      paths = libResolve()
    except SiblingSourceUnavailableError as err:
      refusal = err.msg
    checkpoint("refusal: " & refusal)
    checkpoint("resolved: " & $paths.flags)
    check refusal == ""
    check ("--path:" & fx.wsSrc("io-mon")) in paths.flags
    check ("--path:" & fx.engineIoMon) notin paths.flags
    check ("IO_MON_SRC", fx.wsSrc("io-mon")) in paths.chosenRoots
    # Taken, so not displaced: the provider compile keeps it on the path.
    check fx.ioMon notin paths.displaced
    for (name, _) in paths.displacedRoots:
      check name != "IO_MON_SRC"
    # The control: io-mon's checkout behind the engine's pin is stale; the
    # engine's copy stands in and the mixed set is refused.
    sh("git checkout -q " & fx.revA, fx.ioMon)
    var behind = ""
    try:
      discard libResolve()
    except SiblingSourceUnavailableError as err:
      behind = err.msg
    checkpoint("behind the pin: " & behind)
    check fx.engineIoMon in behind

  test "a configuration-root io-mon switched to the engine's copies is displaced":
    # io-mon is found at a configuration root and passes the pin, but
    # nim-cli-spec has no workspace checkout, so the whole set switches to
    # this engine's copies. The workspace io-mon must then be displaced, as
    # any sibling the resolver passed over is: the provider compile excludes
    # it and hands the child `$IO_MON_SRC` = the engine's copy. Otherwise a
    # configuration that adds `../io-mon/src` puts the workspace io-mon
    # beside the engine's nim-shm-gset, the 2026-12-03 mix.
    fx = makeFixture()
    sh("git checkout -q " & fx.revB, fx.ioMon)
    removeDir(fx.ws / "nim-cli-spec")
    let lib = fx.ws / "nim-stackable-hooks"
    writeFile(lib / "config.nims", readFile(fx.project / "config.nims"))
    writeFile(lib / "repro.nim", "")
    discard commitAll(lib, "recipe")
    let recipe = lib / "repro.nim"
    # This engine's copies of every member, seeded as the packaged engine
    # seeds them, so the test binary's own build roots play no part.
    var built = fx.identity.builtRoots
    var seeds: seq[(string, string)]
    for (env, marker) in [("STACKABLE_HOOKS_SRC", "stackable_hooks.nim"),
                          ("SHM_GSET_SRC", "shm_gset.nim"),
                          ("CLI_SPEC_SRC", "clispec.nim")]:
      let copy = fx.root / "store" / ("engine-" & marker) / "src"
      createDir(copy)
      writeFile(copy / marker, "")
      built.add((env, copy))
      seeds.add((env, copy))
    seedSourcePackageEnvironment(seeds)
    let identity = EngineSourceIdentity(roots: fx.identity.roots,
      builtRoots: built)
    createDir(fx.root / "scratch")
    setCurrentDir(fx.root / "scratch")
    var paths: SiblingPackagePaths
    var refusal = ""
    try:
      paths = bootstrapSiblingPackagePathFlagsFor(fx.sdk, fx.sdk.parentDir,
        identity, recipeConfigurationWorkspaceRoots(recipe), lib)
    except SiblingSourceUnavailableError as err:
      refusal = err.msg
    checkpoint("refusal: " & refusal)
    checkpoint("resolved: " & $paths.flags)
    checkpoint("displaced: " & $paths.displaced)
    checkpoint("displacedRoots: " & $paths.displacedRoots)
    check refusal == ""
    check ("--path:" & fx.engineIoMon) in paths.flags
    check ("--path:" & fx.wsSrc("io-mon")) notin paths.flags
    check fx.ioMon in paths.displaced
    var named = false
    for (name, _) in paths.displacedRoots:
      if name == "IO_MON_SRC": named = true
    check named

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

  test "a producer that pins nothing takes the siblings at the consumer's pins":
    # isonim's shape inside codetracer's build: the producer pins none of
    # io-mon and its libraries, the consumer pins io-mon at A, the engine at B.
    fx = makeFixture()
    let producerRecipe = fx.makeProducer()
    var paths: SiblingPackagePaths
    var refusal = ""
    try:
      paths = fx.resolveForBuild(producerRecipe, fx.project)
    except SiblingSourceUnavailableError as err:
      refusal = err.msg
    checkpoint("refusal: " & refusal)
    checkpoint("resolved: " & $paths.flags)
    check refusal == ""
    check ("--path:" & fx.wsSrc("io-mon")) in paths.flags
    for (name, _) in Libraries:
      check ("--path:" & fx.wsSrc(name)) in paths.flags
    check ("--path:" & fx.engineIoMon) notin paths.flags
    check ("RUNQUOTA_SRC", fx.runquota) in paths.chosenRoots
    # The same through the build's scope (`withBuildProjectRoot`), as the
    # extraction helper runs it from `--build-project-root`.
    var scoped: SiblingPackagePaths
    var scopedRefusal = ""
    withBuildProjectRoot(fx.project):
      try:
        scoped = bootstrapSiblingPackagePathFlagsFor(fx.sdk, fx.ws,
          fx.identity, recipeConfigurationWorkspaceRoots(producerRecipe),
          recipeRepositoryRoot(producerRecipe))
      except SiblingSourceUnavailableError as err:
        scopedRefusal = err.msg
    checkpoint("scoped refusal: " & scopedRefusal)
    check scopedRefusal == ""
    check ("--path:" & fx.wsSrc("io-mon")) in scoped.flags
    # And through the build's own scope, as `repro build` sets it for every
    # compile it runs in-process (`enterBuildProjectRoot`): the outermost
    # build wins, so a producer's own sub-build keeps its consumer.
    let outer = enterBuildProjectRoot(fx.project)
    check outer == ""
    let nested = enterBuildProjectRoot(fx.ws / "producer")
    check buildProjectRoot() == fx.project
    var inBuild: SiblingPackagePaths
    var inBuildRefusal = ""
    try:
      inBuild = bootstrapSiblingPackagePathFlagsFor(fx.sdk, fx.ws,
        fx.identity, recipeConfigurationWorkspaceRoots(producerRecipe),
        recipeRepositoryRoot(producerRecipe))
    except SiblingSourceUnavailableError as err:
      inBuildRefusal = err.msg
    finally:
      leaveBuildProjectRoot(nested)
      leaveBuildProjectRoot(outer)
    checkpoint("in-build refusal: " & inBuildRefusal)
    check inBuildRefusal == ""
    check ("--path:" & fx.wsSrc("io-mon")) in inBuild.flags
    check buildProjectRoot() == ""

  test "a producer and a consumer that pin nothing are judged against the engine's pins":
    fx = makeFixture()
    fx.writeProjectPins("")
    let producerRecipe = fx.makeProducer()
    var paths: SiblingPackagePaths
    var refusal = ""
    try:
      paths = fx.resolveForBuild(producerRecipe, fx.project)
    except SiblingSourceUnavailableError as err:
      refusal = err.msg
    checkpoint("refusal: " & refusal)
    # The engine's copy stands in for io-mon, judged stale against the
    # engine's pin B; the libraries sit at the engine's own pins, so they go
    # with it.
    check refusal == ""
    check ("--path:" & fx.engineIoMon) in paths.flags
    var judged = false
    for notice in paths.notices:
      if "IO_MON_SRC" in notice and fx.revB in notice and fx.sdk in notice:
        judged = true
    check judged

  test "a producer's own pin wins over the consumer's":
    # The producer pins io-mon at A, its checkout's revision; the consumer
    # pins B. Judged against the consumer's pin the sibling would be stale.
    fx = makeFixture()
    fx.writeProjectPins(fx.revB)
    let producerRecipe = fx.makeProducer(fx.revA)
    var paths: SiblingPackagePaths
    var refusal = ""
    try:
      paths = fx.resolveForBuild(producerRecipe, fx.project)
    except SiblingSourceUnavailableError as err:
      refusal = err.msg
    checkpoint("refusal: " & refusal)
    check refusal == ""
    check ("--path:" & fx.wsSrc("io-mon")) in paths.flags
    # The control: the consumer's own recipe, judged against its pin B, is
    # refused with the same checkout.
    check (fx.project & " pins 'io-mon' at " & fx.revB) in
      fx.refusalOf(fx.recipe)

  test "a pin that is not a commit id or branch name never reaches git as an option":
    fx = makeFixture()
    # The parser: commit ids and (from sibling-repos) branch names only.
    let hex40 = repeat('a', 40)
    check isValidSiblingPin(hex40, false)
    check isValidSiblingPin(repeat('b', 64), false)
    check isValidSiblingPin("dev", true)
    check not isValidSiblingPin("dev", false)
    for bad in ["-c", "--version", "-c core.pager=touch x", "a b", "",
                "x;y", "$(id)"]:
      check not isValidSiblingPin(bad, true)
    let fromLock = pinnedSiblingRevisionCheckedIn("deps = [" &
      lockEntry("io-mon", "--version") & "]", [], "", "io-mon")
    check fromLock.pin == ""
    check fromLock.rejected == "--version"
    check fromLock.source == "repro.lock"
    let fromRepos = pinnedSiblingRevisionCheckedIn("", [],
      "io-mon=-c core.pager=x\n", "io-mon")
    check fromRepos.pin == ""
    # Entries split on whitespace, as clone-siblings splits them, so the
    # value of `io-mon` is `-c` (and `core.pager=x` is an entry of its own).
    check fromRepos.rejected == "-c"
    check fromRepos.source == ".github/sibling-repos"
    # A rejected pin pins nothing: the project's `--version` for io-mon
    # leaves the engine's pin B, so the sibling at A is replaced by the
    # engine's copy -- the notice naming the engine's pin, never `--version`.
    fx.writeProjectPins("--version")
    let paths = fx.resolve(fx.recipe)
    checkpoint("notices: " & $paths.notices)
    check ("--path:" & fx.engineIoMon) in paths.flags
    var judged = false
    for notice in paths.notices:
      check "--version" notin notice
      if "IO_MON_SRC" in notice and fx.revB in notice: judged = true
    check judged
    # git itself: even handed such a value, the observation passes it after
    # `--end-of-options`, so git reads it as a revision, never as an option.
    # A `git` in front of the real one records every argv it is given.
    let realGit = findExe("git")
    let shim = fx.root / "git-shim"
    createDir(shim)
    let argvLog = fx.root / "git-argv.log"
    writeFile(shim / "git", "#!/bin/sh\nprintf '%s\\037' \"$@\" >> " &
      quoteShell(argvLog) & "\necho >> " & quoteShell(argvLog) &
      "\nexec " & quoteShell(realGit) & " \"$@\"\n")
    setFilePermissions(shim / "git", {fpUserRead, fpUserWrite, fpUserExec})
    let savedPath = getEnv("PATH")
    putEnv("PATH", shim & PathSep & savedPath)
    let obs =
      try:
        observeSiblingCheckout(fx.ioMon, "-c", siblingPresent = true,
          envPinPresent = false)
      finally:
        putEnv("PATH", savedPath)
    check not obs.atOrAhead
    check obs.pinMissing
    var probed = 0
    for line in readFile(argvLog).splitLines():
      let argv = line.split('\x1F')
      let at = argv.find("-c")
      if at < 0 or argv.find("merge-base") < 0 and argv.find("cat-file") < 0:
        continue
      inc probed
      checkpoint("git argv: " & argv.join(" "))
      check at > 0 and argv[at - 1] == "--end-of-options"
    check probed == 2

  test "a library with no workspace checkout takes the whole set from the engine":
    # The workspace checks out io-mon (at the project's pin) and two of its
    # libraries, but not nim-cli-spec. nim-cli-spec can then only be the
    # engine's copy, and the workspace io-mon beside it is a mix of two
    # revision sets that was refused, failing every pre-push of such a
    # workspace with a remedy that named no path. The engine has its own copy
    # of all four, built together, so the set comes from there, with a notice
    # that names the package with no checkout.
    fx = makeFixture()
    removeDir(fx.ws / "nim-cli-spec")
    var builtRoots = fx.identity.builtRoots
    var engineLibs: seq[(string, string)]
    for (envName, name, marker) in [
        ("STACKABLE_HOOKS_SRC", "nim-stackable-hooks", "stackable_hooks.nim"),
        ("SHM_GSET_SRC", "nim-shm-gset", "shm_gset.nim"),
        ("CLI_SPEC_SRC", "nim-cli-spec", "clispec.nim")]:
      let copy = fx.root / "store" / ("engine-" & name) / "src"
      createDir(copy)
      writeFile(copy / marker, "")
      builtRoots.add((envName, copy))
      engineLibs.add((envName, copy))
    fx.identity.builtRoots = builtRoots
    var paths: SiblingPackagePaths
    var refusal = ""
    try:
      paths = fx.resolve(fx.recipe)
    except SiblingSourceUnavailableError as err:
      refusal = err.msg
    checkpoint("refusal: " & refusal)
    checkpoint("resolved: " & $paths.flags)
    checkpoint("notices: " & $paths.notices)
    check refusal == ""
    check ("--path:" & fx.engineIoMon) in paths.flags
    check ("--path:" & fx.wsSrc("io-mon")) notin paths.flags
    for (envName, copy) in engineLibs:
      check ("--path:" & copy) in paths.flags
      check (envName, copy) in paths.chosenRoots
    var named = false
    for notice in paths.notices:
      if "CLI_SPEC_SRC" in notice and "no workspace checkout" in notice:
        named = true
    check named

  test "an io-mon with no workspace checkout takes its libraries from the engine too":
    # The mirror case: the workspace checks out io-mon's libraries but not
    # io-mon itself (a fresh `repro branch --projects=agent-harbor`). io-mon
    # can then only be the engine's copy, and the workspace libraries beside it
    # were refused as another revision set on every first push. The engine has
    # its own copy of all four, built together, so the set comes from there,
    # with a notice that names io-mon as the package with no checkout.
    fx = makeFixture()
    removeDir(fx.ws / "io-mon")
    var engineLibs: seq[(string, string)]
    for (envName, name, marker) in [
        ("STACKABLE_HOOKS_SRC", "nim-stackable-hooks", "stackable_hooks.nim"),
        ("SHM_GSET_SRC", "nim-shm-gset", "shm_gset.nim"),
        ("CLI_SPEC_SRC", "nim-cli-spec", "clispec.nim")]:
      let copy = fx.root / "store" / ("engine-" & name) / "src"
      createDir(copy)
      writeFile(copy / marker, "")
      fx.identity.builtRoots.add((envName, copy))
      engineLibs.add((envName, copy))
    var paths: SiblingPackagePaths
    var refusal = ""
    try:
      paths = fx.resolve(fx.recipe)
    except SiblingSourceUnavailableError as err:
      refusal = err.msg
    checkpoint("refusal: " & refusal)
    checkpoint("resolved: " & $paths.flags)
    checkpoint("notices: " & $paths.notices)
    check refusal == ""
    check ("--path:" & fx.engineIoMon) in paths.flags
    for (envName, copy) in engineLibs:
      check ("--path:" & copy) in paths.flags
    for name in ["nim-stackable-hooks", "nim-shm-gset", "nim-cli-spec"]:
      check ("--path:" & fx.ws / name / "src") notin paths.flags
    var named = false
    for notice in paths.notices:
      if "IO_MON_SRC" in notice and "no workspace checkout" in notice:
        named = true
    check named

  test "io-mon and one of its libraries absent take the whole set from the engine":
    # agent-harbor's workspaces check out nim-stackable-hooks and nim-cli-spec
    # but neither io-mon nor nim-shm-gset. Both absent members can only be the
    # engine's copies, so the two workspace libraries must be too: taking
    # io-mon alone from the engine still left SHM_GSET_SRC (or the workspace
    # libraries) on the other side and was refused.
    fx = makeFixture()
    removeDir(fx.ws / "io-mon")
    removeDir(fx.ws / "nim-shm-gset")
    var engineLibs: seq[(string, string)]
    for (envName, name, marker) in [
        ("STACKABLE_HOOKS_SRC", "nim-stackable-hooks", "stackable_hooks.nim"),
        ("SHM_GSET_SRC", "nim-shm-gset", "shm_gset.nim"),
        ("CLI_SPEC_SRC", "nim-cli-spec", "clispec.nim")]:
      let copy = fx.root / "store" / ("engine-" & name) / "src"
      createDir(copy)
      writeFile(copy / marker, "")
      fx.identity.builtRoots.add((envName, copy))
      engineLibs.add((envName, copy))
    var paths: SiblingPackagePaths
    var refusal = ""
    try:
      paths = fx.resolve(fx.recipe)
    except SiblingSourceUnavailableError as err:
      refusal = err.msg
    checkpoint("refusal: " & refusal)
    checkpoint("resolved: " & $paths.flags)
    check refusal == ""
    check ("--path:" & fx.engineIoMon) in paths.flags
    for (envName, copy) in engineLibs:
      check ("--path:" & copy) in paths.flags
    for name in ["nim-stackable-hooks", "nim-cli-spec"]:
      check ("--path:" & fx.ws / name / "src") notin paths.flags

  test "a caller-named io-mon beside an absent library is still refused":
    # The switch to the engine's set is only for a dependent the resolver
    # found on its own. One the caller named in `$IO_MON_SRC` is the
    # caller's choice, so the one-side refusal stands.
    fx = makeFixture()
    removeDir(fx.ws / "nim-cli-spec")
    let cliCopy = fx.root / "store" / "engine-nim-cli-spec" / "src"
    createDir(cliCopy)
    writeFile(cliCopy / "clispec.nim", "")
    fx.identity.builtRoots.add(("CLI_SPEC_SRC", cliCopy))
    putEnv("IO_MON_SRC", fx.wsSrc("io-mon"))
    let refusal = fx.refusalOf(fx.recipe)
    checkpoint("refusal: " & refusal)
    check "refusing to compile one package against a library from another " &
      "revision set" in refusal
