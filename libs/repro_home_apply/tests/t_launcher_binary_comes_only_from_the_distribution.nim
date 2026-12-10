## Step 9 of a home apply on Windows copies the Reprobuild launcher binary
## into every command of the new generation, and that binary is part of the
## installed Reprobuild: it comes from `$REPRO_LAUNCHER_BINARY` when that is
## set, and otherwise only from beside the running `repro` image. The
## directory the command happens to be started from is not part of the
## installation, so nothing in it is ever taken as the launcher.
##
## A command whose target is an `.exe` needs the launcher to apply its launch
## plan (runtime library directories, environment, arguments, working
## directory). Without one the apply fails, naming where the launcher was
## expected, and writes no entry for that command. A target that is not an
## `.exe` keeps its `.cmd` entry exactly as before.
##
## The Windows materialization path is platform-neutral code chosen by a
## `LauncherArtifactStyle`, so these tests drive it on every platform through
## `materializeLaunchersFor`, the function `materializeLaunchers` delegates
## to with the host's style and search. The store is a real scratch store.

import std/[algorithm, os, sequtils, strutils, tempfiles, unittest]

import repro_local_store
import repro_home_apply/[errors, materialize_launchers, plan, realize]

const
  ShippedLauncher = "the launcher binary shipped beside repro"
  OverrideLauncher = "the launcher binary the override names"
  StrayLauncher = "a program that happens to be in the working directory"
  SidecarSuffix = ".repro-launch"

proc realized(pkg, prefix, exe: string): RealizedRecord =
  result.packageId = pkg
  result.prefixAbsolutePath = prefix
  result.resolvedExecutablePath = exe

proc isUnder(path, dir: string): bool =
  let p = normalizedPath(path)
  let d = normalizedPath(dir)
  p == d or p.startsWith(d & DirSep)

proc entries(dir: string): seq[string] =
  if dirExists(dir):
    for kind, path in walkDir(dir, relative = true):
      result.add(path)
  result.sort()

proc onDisk(path: string): bool = fileExists(path)

template inDirectory(dir: string; body: untyped) =
  let saved = getCurrentDir()
  setCurrentDir(dir)
  try:
    body
  finally:
    setCurrentDir(saved)

type Layout = object
  root, work, appDir, binDir, exe: string

proc layout(prefix, target: string): Layout =
  ## A scratch tree: an empty working directory, the running image's
  ## directory (`install/bin`, holding no launcher yet), the generation's
  ## bin dir and the realized target.
  result.root = createTempDir(prefix, "")
  result.work = result.root / "work"
  result.appDir = result.root / "install" / "bin"
  result.binDir = result.root / "generations" / "g" / "bin"
  result.exe = result.root / "prefix" / "bin" / target
  createDir(result.work)
  createDir(result.appDir)

proc applyWindowsLaunchers(l: Layout; search: LauncherBinarySearch):
    seq[MaterializedLauncherRecord] =
  var store = openStore(l.root / "store")
  materializeLaunchersFor(lasWindowsLauncher, search, store, l.binDir,
    @[realized("tool", l.root / "prefix", l.exe)],
    @[PlannedLauncher(commandName: "tool", fromPackageId: "tool")])

suite "the launcher binary comes only from the installed distribution":

  test "a launcher binary in the working directory is never selected":
    let l = layout("repro-launcher-cwd-", "tool.exe")
    defer: removeDir(l.root)
    createDir(l.work / "build")
    writeFile(l.work / "build" / LauncherBinaryName, StrayLauncher)
    writeFile(l.work / LauncherBinaryName, StrayLauncher)
    inDirectory(l.work):
      let here = getCurrentDir()
      let selected = selectLauncherBinary("", l.appDir, onDisk)
      check selected == ""
      # Whatever the working directory holds: with a launcher at every path
      # under it, none of them is selected either.
      let anyHeld = selectLauncherBinary("", l.appDir,
        proc (p: string): bool = p.isUnder(here) or p.isUnder(l.work))
      check anyHeld == ""
      check not anyHeld.isUnder(here)

  test "only the override and the running image's directories are consulted":
    let l = layout("repro-launcher-candidates-", "tool.exe")
    defer: removeDir(l.root)
    inDirectory(l.work):
      var probed: seq[string]
      let selected = selectLauncherBinary("", l.appDir,
        proc (p: string): bool =
          probed.add(p)
          false)
      check selected == ""
      check probed.len > 0
      check probed[0] == l.appDir / LauncherBinaryName
      for p in probed:
        checkpoint("consulted " & p)
        check p.parentDir in [l.appDir, l.appDir.parentDir]
      var consulted: seq[string]
      discard selectLauncherBinary(l.root / "elsewhere" / LauncherBinaryName,
        l.appDir,
        proc (p: string): bool =
          consulted.add(p)
          false)
      check consulted.allIt(it == l.root / "elsewhere" / LauncherBinaryName)

  test "an unknown or relative image directory names no candidate":
    # The places beside such an image would resolve against the working
    # directory, so none of them is consulted.
    let l = layout("repro-launcher-nodir-", "tool.exe")
    defer: removeDir(l.root)
    inDirectory(l.work):
      for appDir in ["", "install" / "bin"]:
        var probed: seq[string]
        let selected = selectLauncherBinary("", appDir,
          proc (p: string): bool =
            probed.add(p)
            true)
        checkpoint("image directory '" & appDir & "' consulted " & $probed)
        check selected == ""
        check probed.len == 0

  test "without a launcher binary the apply fails and writes nothing for an .exe target":
    let l = layout("repro-launcher-missing-", "tool.exe")
    defer: removeDir(l.root)
    inDirectory(l.work):
      var failure = ""
      var mats: seq[MaterializedLauncherRecord]
      try:
        mats = applyWindowsLaunchers(l, LauncherBinarySearch(appDir: l.appDir))
      except EApplyLauncherFailed as err:
        failure = err.msg
      checkpoint("apply wrote " & $entries(l.binDir) & " recorded as " &
        $mats.mapIt(it.binDirArtifactKind))
      check failure.len > 0
      # The error names where the launcher was expected.
      check failure.contains(l.appDir / LauncherBinaryName)
      check failure.contains("'tool'")
      # No launcher copy, no sidecar, no `.cmd` entry for the `.exe` target.
      check entries(l.binDir).len == 0

  test "an override naming a missing launcher binary fails the apply, naming it":
    let l = layout("repro-launcher-override-missing-", "tool.exe")
    defer: removeDir(l.root)
    writeFile(l.appDir / LauncherBinaryName, ShippedLauncher)
    let override = l.root / "nowhere" / LauncherBinaryName
    inDirectory(l.work):
      var failure = ""
      try:
        discard applyWindowsLaunchers(l,
          LauncherBinarySearch(override: override, appDir: l.appDir))
      except EApplyLauncherFailed as err:
        failure = err.msg
      checkpoint("apply wrote " & $entries(l.binDir))
      check failure.contains(override)
      check entries(l.binDir).len == 0

  test "control: a launcher beside the running image is selected and copied":
    let l = layout("repro-launcher-beside-", "tool.exe")
    defer: removeDir(l.root)
    writeFile(l.appDir / LauncherBinaryName, ShippedLauncher)
    inDirectory(l.work):
      check selectLauncherBinary("", l.appDir, onDisk) ==
        l.appDir / LauncherBinaryName
      let mats = applyWindowsLaunchers(l,
        LauncherBinarySearch(appDir: l.appDir))
      check mats.len == 1
      check mats[0].binDirArtifactKind == "windows-launcher"
      check mats[0].binDirRelativePath == "tool.exe"
      check readFile(l.binDir / "tool.exe") == ShippedLauncher
      check fileExists(l.binDir / ("tool.exe" & SidecarSuffix))
      check entries(l.binDir) == @["tool.exe", "tool.exe" & SidecarSuffix]

  test "control: REPRO_LAUNCHER_BINARY still wins over the launcher beside the image":
    let l = layout("repro-launcher-override-", "tool.exe")
    defer: removeDir(l.root)
    writeFile(l.appDir / LauncherBinaryName, ShippedLauncher)
    let override = l.root / "override" / LauncherBinaryName
    createDir(override.parentDir)
    writeFile(override, OverrideLauncher)
    let previous = getEnv(LauncherBinaryEnvVar)
    let hadPrevious = existsEnv(LauncherBinaryEnvVar)
    putEnv(LauncherBinaryEnvVar, override)
    defer:
      if hadPrevious: putEnv(LauncherBinaryEnvVar, previous)
      else: delEnv(LauncherBinaryEnvVar)
    check hostLauncherBinarySearch().override == override
    inDirectory(l.work):
      check selectLauncherBinary(override, l.appDir, onDisk) == override
      let mats = applyWindowsLaunchers(l,
        LauncherBinarySearch(override: override, appDir: l.appDir))
      check mats.len == 1
      check mats[0].binDirArtifactKind == "windows-launcher"
      check readFile(l.binDir / "tool.exe") == OverrideLauncher

  test "control: a target that is not an .exe keeps its .cmd entry":
    for withLauncher in [false, true]:
      let l = layout("repro-launcher-cmd-", "tool.cmd")
      defer: removeDir(l.root)
      if withLauncher:
        writeFile(l.appDir / LauncherBinaryName, ShippedLauncher)
      checkpoint("launcher beside the image: " & $withLauncher)
      inDirectory(l.work):
        let mats = applyWindowsLaunchers(l,
          LauncherBinarySearch(appDir: l.appDir))
        check mats.len == 1
        check mats[0].binDirArtifactKind == "launcher-script"
        check mats[0].binDirRelativePath == "tool.cmd"
        check readFile(l.binDir / "tool.cmd") ==
          "@echo off\r\n\"" & l.exe & "\" %*\r\n"
        check entries(l.binDir) == @["tool.cmd"]
