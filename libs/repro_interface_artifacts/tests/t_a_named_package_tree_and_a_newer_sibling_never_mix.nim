## A recipe compile whose caller names a package tree (`$IO_MON_SRC`) while
## the recipe's workspace also holds a NEWER sibling checkout of that package
## takes every module of the package from one root -- in the interface
## extraction and in the provider compile.
##
## The rule: a recipe compile puts one root of each bootstrap package on its
## search path, and a tree the caller names in `$<NAME>_SRC` ranks above the
## workspace sibling. The case it guards: codetracer's `config.nims` adds
## `../io-mon/src` and then
## `$IO_MON_SRC`, and a development shell exported `$IO_MON_SRC` as the store
## copy reprobuild pins, five commits behind the sibling. The compile then had
## both roots; Nim resolved each `import` on its own, `io_mon/types` from the
## store copy (searched first) and `io_mon/inline_site_table`, which only the
## sibling has, from the sibling, and failed with `cannot export:
## types.SiteTableServedDetail`.
##
## Fixture: a reprobuild-shaped SDK tree in the workspace whose `flake.lock`
## pins io-mon at the OLDER revision; a real io-mon sibling repository AHEAD
## of that pin, carrying a module the older revision lacks; a copy of the
## older revision OUTSIDE the workspace, named by `$IO_MON_SRC` the way a
## development shell names its store input (set by the caller, not seeded
## by this engine); and a consumer recipe whose `config.nims` is codetracer's
## shape -- the sibling, then `$IO_MON_SRC`. Every step is the engine's own:
## the resolver (`bootstrapSiblingPackagePathFlagsFor`), the configuration
## replay (`recipeConfigSearchPathFlags`, the real `nim dump`), the
## extraction's last search-path step (`applyRecipeConfigurationSearchPaths`)
## and launch split (`splitSearchPathReassertion`); for the provider compile,
## the launch step (`providerCompileLaunchCommand`: the child environment
## and the command it launches) and the compiler's own evaluation
## of that configuration in a child given that environment and those flags
## (`nim dump`), with the launch step's own command
## (`providerCompileLaunchCommand`). No mocks. The process environment and working directory are
## mutated, so this binary runs on its own.
##
## Then the compile itself (`nim check`): the consumer recipe imports the
## module only the sibling has, which `export`s a symbol only the sibling's
## `types` defines -- the issue's failure, reduced. With both roots it fails
## on that symbol; with one root per package the module is a missing file of
## the named tree (the precedence §9.2b states), never a mixed pair.
##
## Run twice: with the consumer's configuration as its workspace-level
## `config.nims` (codetracer's shape), and as the recipe's own `repro.nims`,
## which Nim also evaluates for the main module `repro.nim`; the launch step
## must recognise either as a configuration that can add a root.
##
## Unfixed (the provider launch excludes nothing): the provider compile's
## search path holds `<ws>/io-mon/src` beside the named tree, and the compile
## fails on `SiteTableServedDetail`.

import std/[json, os, osproc, strutils, tempfiles, unittest]

import repro_interface_artifacts
import repro_interface_artifacts/nim_search_path_script

const
  IoMonMarker = "io_mon.nim"
  ModuleArg = "\x00extract-runner\x00"
  ClearedVariables = ["IO_MON_SRC", "RUNQUOTA_SRC", "REPRO_SIBLING_POLICY",
    "REPRO_SIBLING_PINNED", "REPROBUILD_SOURCE_ROOT", "REPROBUILD_REPO_ROOT",
    "REPROBUILD_LIBS_DIR", SeededSourceEnvironmentVar]

proc sh(cmd, cwd: string) =
  let res = execCmdEx(cmd, workingDir = cwd)
  if res.exitCode != 0:
    raise newException(OSError, cmd & " failed: " & res.output)

proc normal(dir: string): string = normalizedPath(absolutePath(dir))

proc writeOlderIoMon(src: string) =
  ## The older revision: `types` without the newer symbol, no
  ## `inline_site_table`.
  createDir(src / "io_mon")
  writeFile(src / IoMonMarker, "import io_mon/types\nexport types\n")
  writeFile(src / "io_mon" / "types.nim", "type SiteTable* = object\n")

proc writeNewerIoMon(src: string) =
  writeOlderIoMon(src)
  writeFile(src / "io_mon" / "types.nim",
    "type\n  SiteTable* = object\n  SiteTableServedDetail* = object\n")
  writeFile(src / "io_mon" / "inline_site_table.nim",
    "import io_mon/types\nexport types.SiteTableServedDetail\n")

proc searchPathDirs(args: openArray[string]): seq[string] =
  for arg in args:
    if arg.startsWith("--path:"): result.add(normal(arg["--path:".len .. ^1]))

proc scriptPathDirs(script: string): seq[string] =
  for line in script.splitLines():
    let head = "switch(\"path\", \""
    if line.startsWith(head):
      result.add(normal(line[head.len ..< line.rfind('"')]))

proc ioMonRootsIn(dirs: openArray[string]): seq[string] =
  for dir in dirs:
    if fileExists(dir / IoMonMarker) and dir notin result:
      result.add(dir)

template oneIoMonRootFor(root: untyped; configName: string) =
  ## The whole scenario, with the consumer's configuration written to
  ## ``configName`` in the recipe's directory.
  root = createTempDir("repro-named-tree-newer-sibling-", "")
  let ws = root / "ws"
  let sdk = ws / "reprobuild"
  let ioMon = ws / "io-mon"
  let consumer = ws / "consumer"
  let storeCopy = root / "store" / "io-mon-source" / "src"
  # The sibling: the pinned (older) revision, then one commit ahead of it.
  createDir(ioMon / "src")
  sh("git init -q -b main", ioMon)
  sh("git config user.email tester@example.invalid", ioMon)
  sh("git config user.name Tester", ioMon)
  sh("git config commit.gpgsign false", ioMon)
  writeOlderIoMon(ioMon / "src")
  sh("git add -A && git commit -q -m older", ioMon)
  let pin = execCmdEx("git rev-parse HEAD",
    workingDir = ioMon).output.strip()
  writeNewerIoMon(ioMon / "src")
  sh("git add -A && git commit -q -m newer", ioMon)
  # The store copy of the pinned revision, outside the workspace.
  writeOlderIoMon(storeCopy)
  # The SDK: the DSL marker and a flake.lock pinning the older io-mon.
  createDir(sdk / "libs" / "repro_project_dsl" / "src")
  writeFile(sdk / "libs" / "repro_project_dsl" / "src" /
    "repro_project_dsl.nim", "")
  writeFile(sdk / "flake.lock", "{ \"nodes\": { \"io-mon-src\": " &
    "{ \"locked\": { \"owner\": \"metacraft-labs\", \"repo\": " &
    "\"io-mon\", \"rev\": \"" & pin & "\", \"type\": \"github\" } }, " &
    "\"root\": { \"inputs\": { \"io-mon-src\": \"io-mon-src\" } } }, " &
    "\"root\": \"root\", \"version\": 7 }\n")
  writeFile(sdk / "repro.nim", "")
  # The consumer: codetracer's configuration shape, in ``configName``.
  createDir(consumer)
  writeFile(consumer / configName, """
import std/os
proc addPathIfDir(path: string) =
  if path.len > 0 and dirExists(path):
    switch("path", path)
let workspaceRoot = currentSourcePath().parentDir().parentDir()
addPathIfDir(workspaceRoot / "io-mon" / "src")
addPathIfDir(getEnv("IO_MON_SRC"))
""")
  let recipe = consumer / "repro.nim"
  writeFile(recipe, "import io_mon/inline_site_table\n" &
    "var detail: SiteTableServedDetail\ndiscard detail\n")
  # Named by the caller, as a development shell exports it.
  putEnv("IO_MON_SRC", storeCopy)
  createDir(root / "scratch")
  setCurrentDir(consumer)

  let configRoots = recipeConfigurationWorkspaceRoots(recipe)
  let packagePaths = bootstrapSiblingPackagePathFlagsFor(sdk, ws,
    runningEngineSourceIdentity(), configRoots)
  checkpoint("resolved: " & $packagePaths.flags)
  checkpoint("displaced: " & $packagePaths.displaced)
  # The precedence §9.2b states: the caller's `$IO_MON_SRC` first.
  check ioMonRootsIn(searchPathDirs(packagePaths.flags)) ==
    @[normal(storeCopy)]

  # The interface extraction.
  let recipeConfig = recipeConfigSearchPathFlags(recipe, cwd = root)
  checkpoint("recipe configuration: " & $recipeConfig)
  # The control: the configuration names both roots.
  check (ioMon / "src") in searchPathDirs(recipeConfig)
  check normal(storeCopy) in searchPathDirs(recipeConfig)
  var command = @["nim", "c"] & packagePaths.flags & @[ModuleArg]
  applyRecipeConfigurationSearchPaths(command, sdk, ModuleArg,
    recipeConfig, packagePaths)
  let extraction = splitSearchPathReassertion(command, ModuleArg)
  let extractionDirs = searchPathDirs(extraction.argv) &
    scriptPathDirs(extraction.script)
  checkpoint("extraction search path: " & $extractionDirs)
  check ioMonRootsIn(extractionDirs) == @[normal(storeCopy)]
  for dir in extractionDirs:
    check not (dir == ioMon or dir.startsWith(ioMon & "/"))

  # The provider compile: the recipe is the main module, so the compiler
  # evaluates the recipe's configuration itself. The planned command is the
  # engine's own (`providerCompileCommand`: the resolver's roots, the SDK
  # roots reasserted last), its nimcache moved into the fixture; what is
  # launched is that command through the launch step, in the child
  # environment that step yields.
  var planned = providerCompileCommand(recipe,
    root / "out" / "project-provider", consumer)
  for arg in planned.mitems:
    if arg.startsWith("--nimcache:"): arg = "--nimcache:" & root / "nimcache"
  checkpoint("planned: " & $planned)
  # The control: the planned command reasserts the named tree.
  check ("--excludePath:" & storeCopy) in planned
  let launch = providerCompileLaunchCommand(planned, recipe, consumer,
    root / "scratch")
  checkpoint("provider launch: " & $launch.argv)
  checkpoint("provider environment: " & $launch.env)
  proc asVerb(argv: openArray[string]; verb: openArray[string]): seq[string] =
    result = @[argv[0]] & @verb & argv[2 .. ^1]
  let dump = runCommand(asVerb(launch.argv, ["dump", "--dump.format:json",
    "--hints:off", "--warnings:off"]), cwd = root / "scratch",
    raiseOnFailure = false, withEnv = launch.env)
  check dump.exitCode == 0
  var providerDirs: seq[string]
  let first = dump.output.find('{')
  let last = dump.output.rfind('}')
  check first >= 0 and last > first
  if first >= 0 and last > first:
    for item in parseJson(dump.output[first .. last]){"lib_paths"}.getElems():
      providerDirs.add(normal(item.getStr()))
  checkpoint("provider search path: " & $providerDirs)
  check ioMonRootsIn(providerDirs) == @[normal(storeCopy)]
  for dir in providerDirs:
    check not (dir == ioMon or dir.startsWith(ioMon & "/"))

  # And the compile itself: one root, so `inline_site_table` is a missing
  # file of the named tree, never a symbol missing from a mixed pair. The
  # control first: without the launch step, the issue's failure.
  let mixed = runCommand(asVerb(planned, ["check", "--hints:off",
    "--warnings:off"]), cwd = root / "scratch", raiseOnFailure = false,
    withEnv = launch.env)
  checkpoint("compile without the launch step: " & mixed.output)
  check "cannot export: types.SiteTableServedDetail" in mixed.output
  check "cannot open file: io_mon/inline_site_table" notin mixed.output
  let compile = runCommand(asVerb(launch.argv, ["check", "--hints:off",
    "--warnings:off"]), cwd = root / "scratch", raiseOnFailure = false,
    withEnv = launch.env)
  checkpoint("compile: " & compile.output)
  check compile.exitCode != 0
  check "cannot export" notin compile.output
  check "cannot open file: io_mon/inline_site_table" in compile.output

suite "a named package tree and a newer sibling never mix":
  var root, savedDir: string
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
    if root.len > 0: removeDir(root)

  test "the extraction and the provider compile each take one io-mon root":
    # codetracer's shape: the workspace-level `config.nims`.
    oneIoMonRootFor(root, "config.nims")

  test "the same holds when the recipe's own `repro.nims` adds both roots":
    # Nim also reads the main module's own `<name>.nims`; a launch that
    # looked only for `config.nims` / `nim.cfg` left this case mixed.
    oneIoMonRootFor(root, "repro.nims")
