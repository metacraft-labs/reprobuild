## Gradual-Nix-To-Reprobuild-Migration GM1w gate:
## `e2e_windows_bundle_compiles_profile`.
##
## The EXTRACTED Windows release bundle of this tree plans a minimal home
## profile with no `REPROBUILD_*` and no `*_SRC` variable set.
##
## The failures this pins down
## ---------------------------
## Measured 2026-10-13 on eli-pc (Windows 11) against reprobuild 0.2.10 and
## against this tree at 8617c3ff before the fix, with the same scrubbed
## environment this test builds:
##
## * The bundle found its sources -- the image seeds `$REPROBUILD_SOURCE_ROOT`
##   from `<prefix>\share\repro\source` and GM1 made the profile compile read
##   it -- but the archive shipped only `share\repro\source\libs`, not the
##   `config.nims` the profile compile includes to turn the `*_SRC` roots into
##   search paths. Nim saw only `libs\*\src`:
##     repro_project_dsl.nim(48, 23) Error: cannot open file: nimcrypto/sha2
##   0.2.10 with zah/dotfiles' `Set-ReproBundleSourceEnv` variables fails the
##   same way.
## * With `config.nims` shipped, the vendored hash headers' `-I` flags were
##   spliced into the C command line unquoted, so a bundle under a path with a
##   space (`C:\Users\First Last\...`) failed in gcc on a stray `vendor` input.
## * With `share\repro` removed, a binary built in a checkout that still exists
##   (this one) silently compiled against that checkout through the
##   compiled-in source root, so "the bundle works" could not be told apart
##   from "the build host's checkout works".
##
## How the bundle is produced
## --------------------------
## By `scripts/release/package_windows_release.ps1 -Zip`, the script the
## release job (`.github/workflows/release.yml`, "Package release assets
## (Windows)") runs: runtime-DLL staging into `build\bin`, the `bin\` and
## `lib\` copy, `stage_release_runquota.sh` for `bin\runquotad.exe` and
## `bin\runquota.exe`, `stage_release_sources.sh` for `share\repro`, and the
## zip. It is unzipped with `Expand-Archive` into a directory whose path has a
## space.
## One deviation from the release: the binaries are this checkout's
## `build\bin` (`bash scripts/build_apps.sh`), not the output of the release
## job's `repro build .#release`; the packaging steps are identical. The DLL
## staging writes into `build\bin`, as it does in the release job.
##
## What the environment looks like
## -------------------------------
## Every `REPROBUILD_*` and `*_SRC` variable is REMOVED (asserted), with
## `REPRO_BOOTSTRAP_SOURCE_ENV`, `REPRO_PUBLIC_CLI_PATH`,
## `REPRO_NIM_COMPILER` and the home state overrides. Every `PATH` directory
## holding a `repro.exe` or `reprobuild.exe` is removed -- this checkout's
## `build\bin` and any installed bundle -- and no `PATH` entry may lie inside
## the workspace this checkout belongs to (asserted). `nim` comes from `PATH`
## (the Nim the reprobuild Windows environment, `env.ps1`, provisions; the
## bundle ships none). HOME / USERPROFILE / LOCALAPPDATA point at scratch
## directories, so the state directory is `%LOCALAPPDATA%\repro\home` under a
## spaced scratch base, and the working directory is outside any reprobuild
## tree.
##
## Proving which sources were used
## -------------------------------
## Nim's debug-mode C output embeds the absolute path of every Nim module it
## compiled (stack-frame file names), and `profile-build.json` records the
## compile's working directory and its C compile commands. The test reads
## them: the compile included the bundle's `share\repro\source\config.nims`,
## used modules from its `share\repro\source\libs` AND from `share\repro\src`
## (the profile imports `repro_test_adapters/test_runner`, which exists only
## in `share\repro\src\reprobuild-test-adapters`), and nothing under the
## workspace root -- neither this checkout nor its sibling repositories.
##
## Which `config.nims` was included is read from the C commands: it anchors
## the vendored hash headers' `-I` on its own location (`reproRepoRoot`), so
## `-I...\share\repro\source\libs\blake3\src\blake3\vendor` names the
## source root whose `config.nims` the compile ran. The working directory is
## NOT that root: since `478890f088` the compile runs nim in its own nimcache,
## because nim writes its linker response file into its working directory and
## a shared one raced (reprobuild-pm issue
## 2026-10-20-concurrent-profile-compiles-race-on-the-nim-linker-response-file-in-the-source-root).
## The test asserts that too: the recorded `currentDir` is the profile's
## private nimcache, the directory holding `profile-build.json`. Before
## `478890f088` this gate read the source root from `currentDir`
## (reprobuild-pm issue
## 2026-11-15-windows-bundle-gate-still-expects-the-profile-compile-to-run-in-the-source-root).
##
## Vacuity guard: the plan names the profile's one `fs.userFile` resource,
## exactly one `.rbpi` is published under the state directory, and the planned
## file is not written.
##
## The same bundle also plans a profile whose package reference only the
## catalog it ships defines (`bfg-repo-cleaner`): reprobuild-pm issue
## 2026-10-27-installed-repro-profile-package-lookup-never-reaches-the-
## shipped-catalog, where the engine looked for that catalog beside the
## checkout the RELEASE was built in, and reported the name unknown. That case
## requires a missing realization or a resolution, never `unknown-package`,
## and a `catalog-projection` whose recorded inputs name the bundle's
## `share\repro\reprobuild-packages`; its control deletes that directory and
## requires `unknown-package`.
##
## Negative control: the same run after deleting `share\repro` from the
## extracted bundle fails, and its diagnostic names the probed
## `...\share\repro\source` and the variables that would select a tree -- it
## does NOT fall back to this checkout, which exists on this host.
##
## Mocks: none. The release packaging script, a real zip, the real extracted
## `repro.exe` (thin client) and `reprobuild.exe` (engine), the real build
## engine spawning the real `__repro-compile-profile` helper, a real `nim c`
## and the real planner.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[json, os, osproc, streams, strtabs, strutils, tempfiles, unittest]
from repro_core/paths import extendedPath
from repro_core/process_streams import drainStream

import repro_test_support/reasoned_skip

const ProjectRoot = currentSourcePath().parentDir().parentDir().parentDir()
  .parentDir()
const WorkspaceRoot = ProjectRoot.parentDir()
  ## The workspace this checkout sits in; its sibling repositories (io-mon,
  ## runquota, ...) are the dev copies of the bundle's `share\repro\src`.

const MarkerName = "gm1w-bundle-marker.txt"
const ProfileBody = """
import repro_profile
# Lives only in the bundle's share\repro\src\reprobuild-test-adapters: proves
# the compile resolved a source-only input from the installed layout.
import repro_test_adapters/test_runner

discard defaultTestRunner()

profile "gm1wWindowsBundle":
  resources:
    fsUserFile(hostFile = "~/""" & MarkerName & """",
      content = "planned by the extracted Windows bundle\n")
"""

const CatalogOnlyPackage = "bfg-repo-cleaner"
  ## Defined by the catalog the bundle ships and by no linked definition.
const CatalogProfileBody = """
import repro_profile

profile "gm1wShippedCatalog":
  activity default:
    `bfg-repo-cleaner`
    just
"""

type RunResult = tuple[exitCode: int; output: string]

proc run(exe: string; args: openArray[string]; cwd: string;
         env: StringTableRef = nil): RunResult =
  let p = startProcess(exe, workingDir = cwd, args = @args, env = env,
    options = {poStdErrToStdOut})
  let output = drainStream(p.outputStream)
  let code = p.waitForExit()
  p.close()
  (exitCode: code, output: output)

proc lower(path: string): string =
  ## Windows paths compare case-insensitively and with either separator.
  path.replace('/', '\\').toLowerAscii()

proc isUnder(path, root: string): bool =
  let p = lower(path)
  let r = lower(root).strip(leading = false, chars = {'\\'})
  p == r or p.startsWith(r & "\\")

when not defined(windows):
  suite "GM1w: e2e_windows_bundle_compiles_profile":
    test "e2e_windows_bundle_compiles_profile":
      skip("[platform N/A] the Windows release bundle (a zip of " &
        "scripts/release/package_windows_release.ps1's tree) is built and " &
        "run only on Windows; the POSIX installed-package gate is GM1's " &
        "e2e_nix_package_compiles_profile")
else:
  proc powershellExe(): string =
    ## pwsh when present (the release job's shell), else Windows PowerShell
    ## 5.1, which the packaging script also supports.
    result = findExe("pwsh")
    if result.len == 0:
      result = findExe("powershell")
    doAssert result.len > 0, "no PowerShell to run the packaging script"

  proc runPowerShell(script: string; cwd: string): RunResult =
    run(powershellExe(), ["-NoProfile", "-NonInteractive", "-Command",
      script], cwd)

  proc psQuote(s: string): string = "'" & s.replace("'", "''") & "'"

  proc packageAndExtract(scratch: string): string =
    ## Package this tree exactly as the release does, zip it, and unzip it
    ## under a spaced directory. Returns the extracted
    ## `reprobuild-<ver>-windows-x86_64` directory.
    for image in ["repro.exe", "reprobuild.exe"]:
      doAssert fileExists(ProjectRoot / "build" / "bin" / image),
        image & " not found in " & ProjectRoot / "build" / "bin" &
        "; build with `bash ./scripts/build_apps.sh` (after `. .\\env.ps1`)"
    let outDir = scratch / "pkg"
    let pack = runPowerShell("& ./scripts/release/package_windows_release.ps1" &
      " -OutDir " & psQuote(outDir) & " -Zip", ProjectRoot)
    doAssert pack.exitCode == 0, "packaging failed:\n" & pack.output
    var lines: seq[string]
    for line in pack.output.splitLines:
      if line.strip().len > 0:
        lines.add line.strip()
    doAssert lines.len >= 2, "packaging printed no paths:\n" & pack.output
    let zipPath = lines[^1]
    doAssert zipPath.endsWith(".zip") and fileExists(zipPath),
      "packaging printed no zip path:\n" & pack.output
    let pkgName = zipPath.extractFilename.changeFileExt("")
    doAssert pkgName.startsWith("reprobuild-") and
      pkgName.endsWith("-windows-x86_64"), pkgName
    let extractRoot = scratch / "x b"
    let expand = runPowerShell("Expand-Archive -LiteralPath " &
      psQuote(zipPath) & " -DestinationPath " & psQuote(extractRoot),
      scratch)
    doAssert expand.exitCode == 0, "Expand-Archive failed:\n" & expand.output
    result = extractRoot / pkgName
    # The archive's one top-level entry is the package directory, and it
    # carries what the release ships.
    var entries: seq[string]
    for kind, path in walkDir(extractRoot):
      entries.add path.extractFilename
    doAssert entries == @[pkgName], $entries
    for rel in ["bin\\repro.exe", "bin\\reprobuild.exe", "bin\\runquotad.exe",
                "share\\repro\\source\\config.nims",
                "share\\repro\\source\\libs\\repro_profile\\src\\repro_profile.nim",
                "share\\repro\\src\\reprobuild-test-adapters\\src\\" &
                  "repro_test_adapters\\test_runner.nim"]:
      doAssert fileExists(result / rel), "extracted bundle lacks " & rel

  proc scrubbedEnv(homeDir, stateBase, profileDir, storeRoot: string):
      StringTableRef =
    result = newStringTable(modeCaseInsensitive)
    for k, v in envPairs():
      let name = k.toUpperAscii()
      if name.startsWith("REPROBUILD_") or name.endsWith("_SRC"):
        continue
      if name in ["REPRO_BOOTSTRAP_SOURCE_ENV", "REPRO_PUBLIC_CLI_PATH",
                  "REPRO_NIM_COMPILER", "REPRO_HOME_STATE_DIR",
                  "REPRO_HOME_GENERATION_DIR"]:
        continue
      result[k] = v
    var kept: seq[string]
    for dir in getEnv("PATH").split(PathSep):
      if dir.len == 0:
        continue
      if fileExists(dir / "repro.exe") or fileExists(dir / "reprobuild.exe"):
        continue
      kept.add dir
    result["PATH"] = kept.join($PathSep)
    result["HOME"] = homeDir
    result["USERPROFILE"] = homeDir
    result["LOCALAPPDATA"] = stateBase
    result["XDG_STATE_HOME"] = stateBase
    result["REPRO_HOME_PROFILE_DIR"] = profileDir
    result["REPRO_STORE_ROOT"] = storeRoot
    result["REPRO_HOST"] = "gm1w-windows-bundle"

  proc assertScrubbed(env: StringTableRef) =
    ## The premise of the test, checked rather than assumed.
    for k, v in env.pairs:
      let name = k.toUpperAscii()
      doAssert not name.startsWith("REPROBUILD_"), "child env keeps " & k
      doAssert not name.endsWith("_SRC"), "child env keeps " & k
    for dir in env["PATH"].split(PathSep):
      doAssert not isUnder(dir, WorkspaceRoot),
        "child PATH reaches into the workspace: " & dir
    var nimFound = false
    for dir in env["PATH"].split(PathSep):
      if dir.len > 0 and fileExists(dir / "nim.exe"):
        nimFound = true
        break
    doAssert nimFound, "no nim.exe on the child PATH; run under `. .\\env.ps1`"

  type Scenario = object
    root, homeDir, stateDir, profileDir: string
    res: RunResult

  proc planWithBundle(bundle, label: string; profileBody = ProfileBody;
                      extraArgs: openArray[string] = []): Scenario =
    ## One `repro home apply --plan` of the minimal profile with the
    ## extracted bundle's `bin\repro.exe`, in fresh scratch state.
    result.root = createTempDir("gm1w-" & label & "-", "")
    result.homeDir = result.root / "home"
    let stateBase = result.root / "state home"
    result.profileDir = result.root / "profile"
    let storeRoot = result.root / "store"
    for dir in [result.homeDir, stateBase, result.profileDir, storeRoot]:
      createDir(extendedPath(dir))
    doAssert not isUnder(result.root, WorkspaceRoot)
    writeFile(extendedPath(result.profileDir / "home.nim"), profileBody)
    result.stateDir = stateBase / "repro" / "home"
    doAssert ' ' in result.stateDir
    let env = scrubbedEnv(result.homeDir, stateBase, result.profileDir,
      storeRoot)
    assertScrubbed(env)
    result.res = run(bundle / "bin" / "repro.exe",
      @["home", "apply", "--plan"] & @extraArgs, result.root, env)

  proc rbpiCount(stateDir: string): int =
    let cacheDir = stateDir / "profile-cache"
    if not dirExists(cacheDir):
      return 0
    for kind, path in walkDir(cacheDir):
      if kind == pcFile and path.endsWith(".rbpi"):
        inc result

  proc packageLine(output, packageId: string): string =
    for line in output.splitLines():
      let t = line.strip()
      for action in ["realize  ", "cache-hit  ", "missing  "]:
        if t.startsWith(action & packageId & "  "):
          return t
    ""

  proc nimcacheDirOf(stateDir: string): string =
    for path in walkDirRec(stateDir / "profile-cache" / "nimcache"):
      if path.extractFilename == "profile-build.json":
        return path.parentDir

  suite "GM1w: e2e_windows_bundle_compiles_profile":

    let scratch = createTempDir("gm1w-pkg-", "")
    doAssert not isUnder(scratch, WorkspaceRoot)
    let bundle = packageAndExtract(scratch)
    let bundleSource = bundle / "share" / "repro" / "source"
    let bundleSrc = bundle / "share" / "repro" / "src"

    test "e2e_windows_bundle_compiles_profile: the extracted bundle plans " &
        "a profile with no REPROBUILD_* or *_SRC variable set":
      let s = planWithBundle(bundle, "plan")
      defer:
        try: removeDir(s.root) except OSError: discard
      checkpoint(s.res.output)
      check s.res.exitCode == 0
      check not s.res.output.contains("profile compilation failed")
      # Vacuity: the plan carries the profile's one resource, one envelope
      # was published, and a plan applies nothing.
      check s.res.output.contains("create  fs.userFile:~/" & MarkerName)
      check rbpiCount(s.stateDir) == 1
      check not fileExists(s.homeDir / MarkerName)

      # Which sources the compile used.
      let nimcache = nimcacheDirOf(s.stateDir)
      check nimcache.len > 0
      if nimcache.len > 0:
        let buildJson = readFile(nimcache / "profile-build.json")
        let doc = parseJson(buildJson)
        # The compile ran nim in its own nimcache (`478890f088`), not in a
        # source root and not in the workspace ...
        check lower(doc["currentDir"].getStr()) == lower(nimcache)
        # ... with the bundle's config.nims: the vendored hash headers' `-I`,
        # which config.nims anchors on its own directory, names the bundle's
        # source root. Every C command carries config.nims's `passC`, so one
        # missing it would mean a compile that did not include it at all.
        let vendorInclude = lower(bundleSource / "libs" / "blake3" / "src" /
          "blake3" / "vendor")
        var commands, withBundleVendor: int
        for entry in doc["compile"]:
          inc commands
          if vendorInclude in lower(entry[1].getStr()):
            inc withBundleVendor
        # Printed, like the module counts below, so a passing run records them.
        echo "    C commands: ", commands, "; with the bundle's vendored -I: ",
          withBundleVendor
        check commands > 0
        check withBundleVendor == commands
        # ... and nothing it recorded (its `{.compile.}` C sources, the
        # include flags config.nims passed) lies in the workspace.
        check not lower(buildJson.replace("\\\\", "\\")).contains(
          lower(WorkspaceRoot) & "\\")
        # Every Nim module's absolute path, as the generated C embeds it.
        var fromLibs, fromSrc, fromWorkspace: seq[string]
        for path in walkDir(nimcache):
          if path.kind != pcFile or not path.path.endsWith(".nim.c"):
            continue
          let text = lower(readFile(path.path).replace("\\\\", "\\"))
          if text.contains(lower(bundleSource / "libs") & "\\"):
            fromLibs.add path.path.extractFilename
          if text.contains(lower(bundleSrc / "reprobuild-test-adapters") &
              "\\"):
            fromSrc.add path.path.extractFilename
          if text.contains(lower(WorkspaceRoot) & "\\"):
            fromWorkspace.add path.path.extractFilename
        # Printed, not only checkpointed, so a passing run records the counts.
        echo "    modules from share\\repro\\source\\libs: ", fromLibs.len,
          "; from share\\repro\\src: ", fromSrc,
          "; from the workspace: ", fromWorkspace.len
        check fromLibs.len > 0
        check fromSrc.len > 0
        check fromWorkspace.len == 0

    test "the extracted bundle plans a catalog-only package from the " &
        "catalog it ships":
      let shipped = bundle / "share" / "repro" / "reprobuild-packages"
      require fileExists(shipped / "packages" / "interfaces" /
        CatalogOnlyPackage / "repro.nim")
      let s = planWithBundle(bundle, "catalog", CatalogProfileBody,
        ["--allow-drift"])
      defer:
        try: removeDir(s.root) except OSError: discard
      checkpoint(s.res.output)
      # Vacuity: the profile compiled and a stdlib package was planned.
      check packageLine(s.res.output, "just").startsWith("realize  just  ")
      let line = packageLine(s.res.output, CatalogOnlyPackage)
      checkpoint(line)
      check line.len > 0
      check "unknown-package" notin line
      check line.startsWith("realize  ") or "missing-realization" in line
      # A missing realization fails the plan even under `--allow-drift`.
      check s.res.exitCode == (if line.startsWith("realize  "): 0 else: 1)
      # The projection's recorded inputs name the shipped catalog, not this
      # workspace's sibling.
      let projection = s.stateDir / "catalog-projection"
      check dirExists(projection)
      var fromShipped, fromWorkspace = false
      if dirExists(projection):
        for path in walkDirRec(projection):
          let text = lower(readFile(path).replace("\\\\", "\\"))
          if lower(shipped) in text: fromShipped = true
          if lower(WorkspaceRoot / "reprobuild-packages") in text:
            fromWorkspace = true
      check fromShipped
      check not fromWorkspace

    test "negative control: without share\\repro\\reprobuild-packages the " &
        "catalog-only package is unknown":
      let shipped = bundle / "share" / "repro" / "reprobuild-packages"
      removeDir(shipped)
      doAssert not dirExists(shipped)
      let s = planWithBundle(bundle, "nocatalog", CatalogProfileBody,
        ["--allow-drift"])
      defer:
        try: removeDir(s.root) except OSError: discard
      checkpoint(s.res.output)
      # The unknown package fails the plan even under `--allow-drift`.
      check s.res.exitCode == 1
      check packageLine(s.res.output, "just").startsWith("realize  just  ")
      check packageLine(s.res.output, CatalogOnlyPackage).startsWith(
        "missing  " & CatalogOnlyPackage & "  (unknown-package: ")
      check ("so the apply would fail: " & CatalogOnlyPackage) in
        s.res.output
      check not dirExists(s.stateDir / "catalog-projection")

    test "e2e_windows_bundle_compiles_profile: negative control - without " &
        "share\\repro the bundle refuses and names the missing sources":
      removeDir(bundle / "share" / "repro")
      doAssert not dirExists(bundleSource)
      let s = planWithBundle(bundle, "noshare")
      defer:
        try: removeDir(s.root) except OSError: discard
      checkpoint(s.res.output)
      check s.res.exitCode != 0
      check s.res.output.contains("no reprobuild sources")
      # The probed installed-layout root, and the variables that would
      # select a tree instead.
      check lower(s.res.output).contains(lower(bundleSource))
      check s.res.output.contains("$REPROBUILD_SOURCE_ROOT")
      check s.res.output.contains("$REPROBUILD_REPO_ROOT")
      # Not a compile that got as far as nim, and not this checkout.
      check not s.res.output.contains("cannot open file")
      check s.res.output.contains("does not run from that checkout")
      check rbpiCount(s.stateDir) == 0

    try: removeDir(scratch) except OSError: discard
