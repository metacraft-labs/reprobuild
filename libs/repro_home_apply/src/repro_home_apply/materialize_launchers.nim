## Apply pipeline step 9: materialize one launcher artifact per
## exported command into the user-visible bin directory.
##
## Per [Launch-Plans-And-Platform-Launchers.md] "Materialization Into
## Home Profile Bin Dirs":
##
##   * Linux/macOS: a symlink to the realized executable when no
##     environment shaping is required, or a generated POSIX launcher
##     script for strategy 3.
##   * Windows: always a copy of the Reprobuild native launcher
##     binary plus a sidecar named `<command>.repro-launch`. The launcher
##     comes from the installed distribution, beside the running `repro`
##     image (`launcherBinaryCandidates`), never from the directory the
##     command was started in. Without one, the apply fails for a command
##     whose target is an `.exe` instead of writing anything else for it.
##
## Pre-conditions: the `LaunchPlan` envelope has already been stored
## in the M56 CAS (the pipeline calls `storeLaunchPlan` before invoking
## this module). This module locates the bin dir for the generation
## being applied, writes the artifacts, and returns one
## `MaterializedLauncherRecord` per command for the manifest writer.
##
## The bin dir may belong to a generation that is already committed:
## generation ids are content-addressed, so re-applying an earlier profile
## (A, then B, then A) or re-applying the active one after drift
## materializes into a directory that retention keeps, and partial-apply
## recovery keeps it even when the apply dies. So no entry is ever written
## in place: each launcher, sidecar and shim is staged under a temporary
## name and renamed over the old one (`replaceLauncherEntry`), and a kill
## at any instant leaves every entry either its old bytes or its new ones.
## This module is step 9 of the home apply pipeline.

import std/[os, strutils]
from repro_core/paths import extendedPath
from repro_core/durable_replace import replaceFileDurably,
  removeStaleDurableTemps

import repro_home_generations
import repro_local_store
import repro_launch_plan
# Runtime-library binding: `registeredRuntimeDeps` (the consumer half) and
# `resolveRuntimeLibraryDirs` (the join with the producer half). The registry
# these read is populated at module init by the `package` blocks in
# `repro_dsl_stdlib/packages/*`, which `package_registry` already imports —
# so this adds no new link-time surface, only a use of what is already there.
import repro_project_dsl

import repro_home_resources/test_home_fence
import ./app_activation
import ./errors
import ./plan
import ./realize

const
  LauncherBinaryEnvVar* = "REPRO_LAUNCHER_BINARY"
    ## Operator/test override for the path to the Reprobuild Windows
    ## launcher binary. When it is unset, the launcher is the one the
    ## distribution installs beside the running `repro` image
    ## (`launcherBinaryCandidates`); tests pre-position the same binary the
    ## M57 gates produce.
  LauncherBinaryName* = "repro-launcher.exe"
    ## The file name of the Reprobuild Windows launcher binary.

type
  MaterializedLauncherRecord* = object
    commandName*: string
    binDirRelativePath*: string
    binDirArtifactKind*: string
    launchPlanDigest*: Digest256

  LauncherArtifactStyle* = enum
    ## The kind of entry step 9 writes into a generation's bin dir.
    lasPosixScript      ## Linux/macOS: a POSIX launcher script.
    lasWindowsLauncher  ## Windows: a copy of the native launcher binary
                        ## plus its `.repro-launch` sidecar (a `.cmd`
                        ## entry for a target that is not an `.exe`).

  LauncherBinarySearch* = object
    ## The inputs that decide which launcher binary step 9 copies.
    override*: string  ## `$REPRO_LAUNCHER_BINARY`; "" when unset.
    appDir*: string    ## The directory of the running `repro` image.

proc hostLauncherArtifactStyle*(): LauncherArtifactStyle =
  ## The launcher style of the platform this image was built for.
  when defined(windows): lasWindowsLauncher
  else: lasPosixScript

proc hostLauncherBinarySearch*(): LauncherBinarySearch =
  ## The launcher binary search of this process: the override variable and
  ## the directory of the running image.
  LauncherBinarySearch(override: getEnv(LauncherBinaryEnvVar),
    appDir: getAppDir())

proc launcherBinaryCandidates*(override, appDir: string): seq[string] =
  ## Every place step 9 may take the launcher binary from, in order.
  ##
  ## ``override`` alone when it is set. Otherwise only places the installed
  ## distribution owns, beside the running image (``appDir``): its own
  ## directory, where `scripts/build_apps.sh` and the release stage the
  ## launcher beside `repro`, then the directory above it, where the
  ## `repro_launcher_binary` recipe writes `build/repro-launcher.exe` for a
  ## development tree's `build/bin`. Never the working directory: what the
  ## directory a command is started from holds is not part of the
  ## installation, yet the launcher runs every command of the profile. So an
  ## image directory that is unknown or relative names no candidate, rather
  ## than names that would resolve against the working directory.
  if override.len > 0:
    @[override]
  elif appDir.len == 0 or not appDir.isAbsolute:
    @[]
  else:
    @[appDir / LauncherBinaryName, appDir.parentDir / LauncherBinaryName]

proc selectLauncherBinary*(override, appDir: string;
                           exists: proc (path: string): bool): string =
  ## The launcher binary step 9 copies: the first of
  ## `launcherBinaryCandidates` that ``exists`` accepts. "" when none does.
  for c in launcherBinaryCandidates(override, appDir):
    if exists(c):
      return c
  ""

proc missingLauncherBinaryMessage*(search: LauncherBinarySearch): string =
  ## Why step 9 has no launcher binary, naming where it was expected.
  let expected = launcherBinaryCandidates(search.override, search.appDir)
  if search.override.len > 0:
    "the launcher binary $" & LauncherBinaryEnvVar & " names does not " &
      "exist: " & search.override
  elif expected.len == 0:
    "the Reprobuild launcher binary is missing: the directory of the " &
      "running repro image is not known ('" & search.appDir & "'), so " &
      "there is no installed launcher to take; set $" &
      LauncherBinaryEnvVar & " to the launcher binary"
  else:
    "the Reprobuild launcher binary is missing: expected " &
      expected.join(" or ") & ", beside the running repro image; " &
      "install a Reprobuild distribution that ships " & LauncherBinaryName &
      ", or set $" & LauncherBinaryEnvVar & " to the launcher binary"

proc launcherFileExists(path: string): bool =
  fileExists(extendedPath(path))

proc hostArch(): string =
  when defined(amd64) or defined(x86_64):
    "x86_64"
  elif defined(arm64) or defined(aarch64):
    "arm64"
  elif defined(arm):
    "arm32"
  else:
    "unknown"

proc dslCpuToken*(): string =
  ## The host CPU in the taxonomy the DSL's `cpu = "..."` fields use.
  ##
  ## NOT the same strings as `hostArch()` above, which reports `arm64` for the
  ## same machine the DSL calls `aarch64`. Feeding `hostArch()` straight into
  ## the matcher would make every `cpu = "aarch64"` declaration match no host —
  ## silently, since a non-matching slice is indistinguishable from an absent
  ## one. The two vocabularies are kept separate and converted here rather than
  ## conflated.
  when defined(amd64) or defined(x86_64):
    "x86_64"
  elif defined(arm64) or defined(aarch64):
    "aarch64"
  else:
    ""

proc dslOsToken*(): string =
  ## The host OS in the DSL's taxonomy. Mirrors `hostOsToken` in
  ## `repro_tool_profiles`; the DSL accepts `darwin` as an alias for `macos`
  ## and `runtimeLibraryMatchesHost` handles that, so reporting `macos` here is
  ## enough.
  when defined(windows): "windows"
  elif defined(macosx): "macos"
  elif defined(linux): "linux"
  else: ""

proc runtimeDepSelectors*(packageName: string): seq[string] =
  ## The package names a consumer's `runtimeDeps:` entries refer to.
  ##
  ## Entries are constraint strings (`"glib2 >=2.70"`), and the selector is the
  ## leading token — the same rule `selectorFromConstraint` applies at macro
  ## time when it fills `PackageUseDef.packageSelector`.
  for constraint in registeredRuntimeDeps(packageName):
    let parts = constraint.strip().splitWhitespace()
    if parts.len > 0 and parts[0].len > 0:
      result.add(parts[0])

proc buildLaunchPlan(rec: RealizedRecord; commandName, executablePath: string;
                     runtimeLibraryDirs: seq[string]): LaunchPlan =
  ## Synthesize a LaunchPlan. Environment shaping and executable bindings are
  ## still empty (phase A); `runtimeLibraryDirs` is now supplied by the caller,
  ## which is the only party holding every realized prefix. The binding
  ## decision is platform-driven and recorded so the launcher can pick the
  ## right materialization at activation time.
  result.schemaVersion = LaunchPlanCurrentSchemaVersion
  result.realizedPrefix = rec.prefixAbsolutePath
  result.exportedCommand = commandName
  result.executablePath = executablePath
  result.arguments = @[]
  result.hasWorkingDirectory = false
  result.environmentBindings = @[]
  result.executableBindings = @[]
  result.runtimeLibraryDirs = runtimeLibraryDirs
  result.projectedRuntimeImage = ProjectedRuntimeImage(present: false)
  result.executionProfile = ExecutionProfileChecksum(present: false)
  when defined(windows):
    result.supportProfile = newSupportProfile("windows", hostArch(), "msvc", "")
    result.binding = lbkWindowsLauncher
  elif defined(macosx):
    result.supportProfile = newSupportProfile("macos", hostArch(), "darwin", "")
    result.binding = lbkMacosScript
  else:
    result.supportProfile = newSupportProfile("linux", hostArch(), "gnu", "")
    result.binding = lbkLinuxScript
  result.provenance = LaunchPlanProvenance(
    adapter: $rec.adapter,
    packageId: rec.packageId,
    realizationHashHex: prefixIdHex(rec.prefixId))

const LauncherScriptMode* = {fpUserExec, fpUserWrite, fpUserRead,
  fpGroupExec, fpGroupRead, fpOthersExec, fpOthersRead}
  ## 0o755: the mode of a POSIX launcher script.

proc replaceLauncherFile*(dest, content: string;
                          mode: set[FilePermission] = {}) =
  ## Replace one entry of a generation's ``bin/`` atomically and durably: a
  ## synced temporary file beside it, given ``mode`` and then renamed over
  ## it (``repro_core/durable_replace``). Never truncates or removes the old
  ## entry first, so a kill leaves the old bytes or the new ones, never a
  ## torn launcher. Temporaries a killed writer left behind
  ## (``.<name>.<unique>.tmp``) are swept once they are an hour old.
  ##
  ## Every writer of a generation's ``bin/`` uses this: apply step 9 below,
  ## rollback re-materializing a missing script, and remote activation. A
  ## generation id is content-addressed, so any of them may be writing into
  ## a generation that is already committed. Raises ``IOError`` /
  ## ``OSError``, leaving ``dest`` unchanged.
  discard removeStaleDurableTemps(dest)
  replaceFileDurably(dest, content, mode = mode)

proc replaceLauncherEntry(dest, content: string;
                          mode: set[FilePermission] = {}) =
  try:
    replaceLauncherFile(dest, content, mode)
  except CatchableError as err:
    raiseLauncherFailed(extractFilename(dest),
      "could not replace launcher entry '" & dest & "': " & err.msg)

proc digestFromKey(key: PrefixIdBytes): Digest256 =
  for i in 0 ..< 32:
    result[i] = key[i]

proc isNativeExe(path: string): bool =
  let lower = path.toLowerAscii()
  lower.endsWith(".exe")

proc materializeWindowsLauncher(binDir, commandName, launcherBytes,
                                launcherMissing, storeRoot, idHex,
                                exePath: string;
                                prefix: string): MaterializedLauncherRecord =
  ## ``launcherMissing`` says why ``launcherBytes`` is empty, for the
  ## failure of a command that needs the launcher.
  let cmdExe = binDir / (commandName & ".exe")
  let sidecar = cmdExe & LaunchPlanSidecarSuffix
  createDir(extendedPath(binDir))
  # The Reprobuild native launcher binary launches via CreateProcessW,
  # which on Windows only spawns native PE executables (.exe). When
  # the realized executable is a `.cmd` or `.bat` script (typical for
  # Scoop apps that ship shims, and for Phase A path-adapter fixtures),
  # the launcher binary cannot start it directly. We fall back to a
  # `.cmd` shim that delegates through `cmd.exe /c`. The activation
  # manifest records `launcher-script` in that case so the on-disk
  # artifact and the manifest record stay consistent.
  if isNativeExe(exePath):
    # Only the launcher applies the launch plan (runtime library
    # directories, environment, arguments, working directory). A `.cmd`
    # entry in its place would run the target without any of it and the
    # apply would still report success, so a missing launcher fails the
    # apply, before anything is written for this command.
    if launcherBytes.len == 0:
      raiseLauncherFailed(commandName, launcherMissing)
    # The launcher binary first, then its sidecar: each is replaced
    # atomically, so a kill between them pairs the new binary with the
    # sidecar it replaced, never a torn file. Within one generation id the
    # sidecar records the same launch plan either way; the pair stays
    # readable as long as a launcher binary reads the sidecar version an
    # earlier one wrote.
    replaceLauncherEntry(cmdExe, launcherBytes)
    let sidecarRec = LaunchSidecar(
      schemaVersion: LaunchSidecarCurrentVersion,
      launchPlanIdHex: idHex,
      storeRoot: storeRoot,
      realizedPrefix: prefix,
      exportedCommand: commandName,
      requiresExecutionProfile: false,
      executionProfileHex: "")
    let sidecarBytes = encodeLaunchSidecar(sidecarRec)
    var sidecarText = newString(sidecarBytes.len)
    for i, b in sidecarBytes:
      sidecarText[i] = char(b)
    replaceLauncherEntry(sidecar, sidecarText)
    result.binDirArtifactKind = "windows-launcher"
  else:
    # Fallback: a thin `.cmd` shim that calls through to the resolved
    # executable via cmd.exe. Used only for a target that is not an
    # `.exe` (`.cmd`/`.bat` fixtures), whatever the launcher binary.
    let cmdShim = binDir / (commandName & ".cmd")
    let body = "@echo off\r\n\"" & exePath & "\" %*\r\n"
    replaceLauncherEntry(cmdShim, body)
    result.binDirArtifactKind = "launcher-script"

proc materializeLaunchersFor*(style: LauncherArtifactStyle;
                              search: LauncherBinarySearch;
                              store: var Store; binDir: string;
                              realized: seq[RealizedRecord];
                              launchers: seq[PlannedLauncher];
                              applicationsDir = ""):
    seq[MaterializedLauncherRecord] =
  ## `materializeLaunchers` with the platform's choices made explicit:
  ## ``style`` is the kind of entry written, and ``search`` decides which
  ## launcher binary a `lasWindowsLauncher` entry copies. The launch plans
  ## keep the host's support profile and binding whatever ``style`` is.
  ## `materializeLaunchers` passes the host's own values; tests drive either
  ## style on any platform.
  enforceTestHomeFence(binDir, "home.launcher write")
  createDir(extendedPath(binDir))
  # Build a quick lookup from package id → realized record.
  var byPkg: seq[(string, RealizedRecord)]
  for r in realized:
    byPkg.add((r.packageId, r))
  proc lookup(pkg: string): RealizedRecord =
    for (k, v) in byPkg:
      if k == pkg:
        return v
    raiseLauncherFailed(pkg,
      "no realized record for package while materializing launchers " &
      "(planner/realize-step bug)")
  # The launcher binary is copied once per command; read it once.
  var launcherBytes = ""
  var launcherMissing = ""
  if style == lasWindowsLauncher:
    let launcherBinary = selectLauncherBinary(search.override,
      search.appDir, launcherFileExists)
    if launcherBinary.len == 0:
      launcherMissing = missingLauncherBinaryMessage(search)
    else:
      launcherBytes = readFile(extendedPath(launcherBinary))
      if launcherBytes.len == 0:
        launcherMissing = "the launcher binary " & launcherBinary &
          " is empty"
  for l in launchers:
    let rec = lookup(l.fromPackageId)
    # M74: a Scoop package whose manifest declares no `bin` field (a
    # library / `env_add_path`-only app) realizes a prefix but exposes
    # no executable — `resolvedExecutablePath` is empty. Such a package
    # gets NO launcher: skip it gracefully, it is not an error.
    if rec.resolvedExecutablePath.len == 0:
      continue
    # Runtime-library binding. The consumer's `runtimeDeps:` entries are joined
    # to the producers' `runtimeLibrary` declarations; a dependency contributes
    # a directory exactly when the package providing it declares one for this
    # host, so an ordinary tool dependency contributes nothing without needing
    # to be told apart by name.
    #
    # `prefixOf` closes over the realized set rather than consulting the store:
    # every prefix for this apply is already in `byPkg`, and a package that was
    # not realized has no prefix by definition.
    let resolution = resolveRuntimeLibraryDirs(
      runtimeDepSelectors(l.fromPackageId), dslCpuToken(), dslOsToken(),
      proc(pkg: string): string {.raises: [].} =
        for (k, v) in byPkg:
          if k == pkg:
            return v.prefixAbsolutePath
        "")
    if resolution.unresolved.len > 0:
      # A dependency that DECLARES a runtime library for this host but has no
      # realized prefix. Refusing here is the point: omitting the directory
      # would produce a launcher that looks complete and dies at load time with
      # the "could not load: <lib>" this model exists to prevent — the original
      # bug, moved somewhere harder to find.
      raiseLauncherFailed(l.fromPackageId,
        "runtime library dependencies declared but not realized: " &
        resolution.unresolved.join(", ") &
        " (planner/realize-step bug — the dependency was not planned)")
    let exePath = launcherExecutablePath(rec, l.executableRelPath,
      applicationsDir)
    let plan = buildLaunchPlan(rec, l.commandName, exePath, resolution.dirs)
    let key = storeLaunchPlan(store, plan)
    let digest = digestFromKey(key)
    let idHex = prefixIdHex(key)
    var matRec: MaterializedLauncherRecord
    matRec.commandName = l.commandName
    matRec.launchPlanDigest = digest
    case style
    of lasWindowsLauncher:
      let winRec = materializeWindowsLauncher(binDir, l.commandName,
        launcherBytes, launcherMissing, store.root, idHex, exePath,
        rec.prefixAbsolutePath)
      matRec.binDirArtifactKind = winRec.binDirArtifactKind
      matRec.binDirRelativePath =
        if winRec.binDirArtifactKind == "windows-launcher":
          l.commandName & ".exe"
        else:
          l.commandName & ".cmd"
    of lasPosixScript:
      # POSIX: write a strategy-3 script. Even for symlinkable
      # binaries the script form is the lowest-friction path for the
      # phase-A gates; M64+ can specialize to direct symlinks for the
      # `lbkLinuxRunpathExact` strategy.
      let scriptPath = binDir / l.commandName
      let scriptBody =
        block:
          let posixPlan =
            block:
              var p = plan
              p.binding = when defined(macosx): lbkMacosScript else: lbkLinuxScript
              p
          generatePosixLauncherScript(posixPlan,
            when defined(macosx): "DYLD_LIBRARY_PATH" else: "LD_LIBRARY_PATH")
      # 0o755, set on the staged file before it is renamed into place.
      replaceLauncherEntry(scriptPath, scriptBody, LauncherScriptMode)
      matRec.binDirRelativePath = l.commandName
      matRec.binDirArtifactKind = "launcher-script"
    result.add(matRec)

proc materializeLaunchers*(store: var Store; binDir: string;
                           realized: seq[RealizedRecord];
                           launchers: seq[PlannedLauncher];
                           applicationsDir = ""):
    seq[MaterializedLauncherRecord] =
  ## ``applicationsDir`` is where this apply places application bundles:
  ## a launcher of an application runs the placed copy there
  ## (``app_activation.launcherExecutablePath``). "" keeps every launcher
  ## on the realized prefix.
  materializeLaunchersFor(hostLauncherArtifactStyle(),
    hostLauncherBinarySearch(), store, binDir, realized, launchers,
    applicationsDir)

proc removeLauncher*(binDir, commandName: string) =
  ## Drop the launcher artifact for a command removed from the plan.
  enforceTestHomeFence(binDir, "home.launcher remove")
  when defined(windows):
    let cmdExe = binDir / (commandName & ".exe")
    let sidecar = cmdExe & LaunchPlanSidecarSuffix
    let cmdShim = binDir / (commandName & ".cmd")
    if fileExists(extendedPath(cmdExe)): removeFile(extendedPath(cmdExe))
    if fileExists(extendedPath(sidecar)): removeFile(extendedPath(sidecar))
    if fileExists(extendedPath(cmdShim)): removeFile(extendedPath(cmdShim))
  else:
    let scriptPath = binDir / commandName
    if fileExists(extendedPath(scriptPath)): removeFile(extendedPath(scriptPath))
