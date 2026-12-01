## Path mode looks up the program a package's realizations name, not the
## `uses:` selector.
##
## WHY. External-Package-Catalog-Adapters.md, "PATH-Only Bootstrap Mode":
## path mode keeps "the same typed executable surface" as the provisioning
## modes and changes only where the executable comes from. A `uses:` selector
## is a package name. GuiAssert-ElevenLabs declares `elevenlabs_ffmpeg` with a
## `nixPackage` realization whose `executablePath` is `bin/ffmpeg`; nix mode
## realized `bin/ffmpeg`, while path mode searched PATH for
## `elevenlabs_ffmpeg` and refused with ffmpeg on PATH (measured on repro
## 0.2.35, aarch64-darwin, 2026-11-28).
##
## WHAT IS PINNED (`pathModeExecutableName`, through the real path-mode
## resolution `toolBuildIdentity` runs):
##   * a realization naming another program than the selector: path mode
##     finds that program (fails before the fix: "elevenlabs_ffmpeg ... was not
##     found in PATH");
##   * a realization naming the selector, and a tarball whose
##     `executableAlias` is the selector: the selector, as before;
##   * an explicit `executable <selector>: name:` that a realization agrees
##     with: that name; one a realization contradicts: refused, naming both;
##   * two realizations for this host naming different programs: refused,
##     naming the remedy.
##
## NO MOCKS: the PATH entries are real executables in a temp directory and the
## resolution is the production path-mode lookup.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[os, strutils, tempfiles, unittest]
import repro_interface_artifacts
import repro_tool_profiles
import repro_test_support/reasoned_skip

proc toolFileName(name: string): string =
  when defined(windows): name & ".cmd" else: name

proc writeTool(dir, name: string) =
  createDir(dir)
  let path = dir / toolFileName(name)
  when defined(windows):
    writeFile(path, "@echo off\r\necho " & name & " version 7.1\r\n")
  else:
    writeFile(path, "#!/bin/sh\necho '" & name & " version 7.1'\n")
    setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec,
      fpGroupRead, fpGroupExec, fpOthersRead, fpOthersExec})

proc tarballArm(executablePath: string; alias = ""): InterfaceTarballProvisioning =
  ## A host-agnostic archive arm. Path mode never realizes it; only its
  ## `executablePath` and coordinate are read.
  InterfaceTarballProvisioning(url: "file:///nonexistent.tar.gz",
    sha256: repeat('0', 64), archiveType: "tar.gz",
    executablePath: executablePath, executableAlias: alias,
    packageId: "fixture@7.1", cpu: "any", os: "any",
    lockIdentity: "fixture:7.1",
    location: SourceLocation(file: "tools.nim", line: 12))

proc nixArm(executablePath: string): InterfaceNixProvisioning =
  InterfaceNixProvisioning(selector: "ffmpeg", executablePath: executablePath,
    location: SourceLocation(file: "tools.nim", line: 20))

proc use(selector: string; executableName = ""): InterfaceToolUse =
  InterfaceToolUse(packageSelector: selector,
    executableName: (if executableName.len > 0: executableName else: selector),
    rawConstraint: selector)

proc pathProfile(useDef: InterfaceToolUse; pathValue: string):
    PathOnlyToolProfile =
  let artifact = ProjectInterfaceArtifact(projectInterface: ProjectInterface(
    projectName: "path-name-fixture", packageName: "path-name-fixture",
    toolUses: @[useDef]))
  let identity = toolBuildIdentity(artifact, tpmPathOnly,
    pathValue = pathValue, storeRoot = pathValue.parentDir / "store")
  require identity.profiles.len == 1
  identity.profiles[0]

proc refusal(useDef: InterfaceToolUse; pathValue: string): string =
  try:
    let profile = pathProfile(useDef, pathValue)
    checkpoint("expected a refusal, got " & profile.resolvedExecutablePath)
    check false
  except OSError as err:
    result = err.msg
  checkpoint("message: " & result)

suite "path mode probes the binary a realization names":
  setup:
    let root = createTempDir("repro-path-name-", "")
    let savedCacheDisable = getEnv("REPRO_CACHE_DISABLE")
    putEnv("REPRO_CACHE_DISABLE", "1")
    let bin = root / "bin"
    writeTool(bin, "ffmpeg")
    writeTool(bin, "fixture")

  teardown:
    if savedCacheDisable.len > 0:
      putEnv("REPRO_CACHE_DISABLE", savedCacheDisable)
    else:
      delEnv("REPRO_CACHE_DISABLE")
    removeDir(root)

  test "a tarball realization's program is the one looked up":
    var useDef = use("elevenlabs_ffmpeg")
    useDef.tarballProvisioning.add(tarballArm("bin/ffmpeg"))
    check pathModeExecutableName(useDef) == "ffmpeg"
    let profile = pathProfile(useDef, bin)
    check profile.resolvedExecutablePath.extractFilename ==
      toolFileName("ffmpeg")

  test "a nix realization's program is the one looked up":
    when defined(windows):
      skip("Nix realizations apply to POSIX hosts only")
    else:
      var useDef = use("elevenlabs_ffmpeg")
      useDef.nixProvisioning.add(nixArm("bin/ffmpeg"))
      let profile = pathProfile(useDef, bin)
      check profile.resolvedExecutablePath == bin / "ffmpeg"

  test "a realization that names the selector keeps it":
    var useDef = use("fixture")
    useDef.tarballProvisioning.add(tarballArm("bin/fixture"))
    check pathModeExecutableName(useDef) == "fixture"
    var aliased = use("fixture")
    aliased.tarballProvisioning.add(tarballArm("bin/fixture-x86_64", "fixture"))
    check pathModeExecutableName(aliased) == "fixture"
    check pathModeExecutableName(use("fixture")) == "fixture"

  test "an explicit executable name a realization agrees with is used":
    var useDef = use("elevenlabs_ffmpeg", "ffmpeg")
    useDef.tarballProvisioning.add(tarballArm("bin/ffmpeg"))
    check pathProfile(useDef, bin).resolvedExecutablePath.extractFilename ==
      toolFileName("ffmpeg")

  test "an explicit executable name a realization contradicts is refused":
    var useDef = use("elevenlabs_ffmpeg", "ffmpeg2")
    useDef.tarballProvisioning.add(tarballArm("bin/ffmpeg"))
    let message = refusal(useDef, bin)
    check "\"ffmpeg2\"" in message
    check "bin/ffmpeg" in message
    check "tools.nim:12" in message

  test "realizations naming different programs are refused":
    when defined(windows):
      skip("the disagreement case pairs a Nix arm, which applies to POSIX hosts only")
    else:
      var useDef = use("elevenlabs_ffmpeg")
      useDef.nixProvisioning.add(nixArm("bin/ffmpeg"))
      useDef.tarballProvisioning.add(tarballArm("bin/avconv"))
      let message = refusal(useDef, bin)
      check "ffmpeg, avconv" in message
      check "executable elevenlabs_ffmpeg: name:" in message
