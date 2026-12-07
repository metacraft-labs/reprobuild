## Xcode as a foreign execution profile.
##
## A package may declare an `xcode` arm: the `xcodebuild -version` build
## numbers it accepts, the SDK it uses and the further Xcode tools it answers
## for (`notarytool`, `xcodebuild`). A per-tool provisioning override to
## `xcode` realizes the tool from the host's Xcode: the `xcode-select` choice
## (never the ambient `DEVELOPER_DIR`), checked against the accepted builds,
## recorded as the profile's identity, and handed to the tool's actions as
## `DEVELOPER_DIR` and `SDKROOT`. Nothing is fetched, substituted or
## published.
##
## WHAT IS FAKED, AND WHY. Off macOS there is no `/usr/bin/xcode-select` or
## `/usr/bin/xcrun`, so the resolution cases run the REAL resolver against two
## stand-in front ends written into a temporary directory: POSIX shell
## scripts that answer the four questions the resolver asks (`xcode-select
## -p`; `xcrun xcodebuild -version`, `--sdk <sdk> --show-sdk-version` /
## `--show-sdk-path`, `-f <tool>`) from a fake developer directory, and log
## the `DEVELOPER_DIR` / `SDKROOT` each invocation saw. They are real
## processes started through the same process boundary production uses;
## only Apple's answers are scripted. That is the point of the cases that
## need it: the build-number check, the refusal wording, the scrubbed probe
## environment and the recorded identity are the engine's, and they are the
## same whoever answers. The last suite runs the same resolver against the
## real Xcode on a macOS host.
##
## The interface codec cases use the real encoder and decoder; nothing is
## mocked there.

import std/[os, osproc, strtabs, strutils, tables, unittest]

import repro_core/ambient_execution
import repro_interface_artifacts
import repro_project_dsl
import repro_tool_profiles
import repro_test_support/process_fixtures
import repro_test_support/reasoned_skip

const
  AcceptedBuild = "16C5032a"
  OtherBuild = "16E140"

package xcrun:
  provisioning:
    xcode acceptedBuilds = @["16C5032a", "16B40"], sdk = "macosx",
      selectors = @["notarytool", "xcodebuild"]

proc consumer(): ProjectInterfaceArtifact =
  ProjectInterfaceArtifact(projectInterface: toProjectInterface(PackageDef(
    packageName: "xcodeConsumer",
    toolUses: @[PackageUseDef(rawConstraint: "xcrun",
      packageSelector: "xcrun", executableName: "xcrun",
      depKind: DepKindNative)]), registeredPackages()))

proc xcrunUse(): InterfaceToolUse =
  consumer().projectInterface.toolUses[0]

var counter = 0
proc freshTmp(): string =
  inc counter
  result = getTempDir() / ("t_xcode_profile_" & $getCurrentProcessId() &
    "_" & $counter)
  releaseDirAtProcessExit(result)
  createDir(result)

type FakeXcode = object
  ## A stand-in installation: its developer directory, SDK, the two front
  ## ends and the log every invocation appends `<tool> DEVELOPER_DIR=…
  ## SDKROOT=…` to.
  root, developerDir, sdkPath, log: string
  commands: XcodeHostCommands

proc writeScript(path, body: string) =
  writeFile(path, "#!/bin/sh\n" & body)
  setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})

proc fakeXcode(build: string; fullXcode = true; sdkVersion = "15.2";
               installDir = "Xcode.app"): FakeXcode =
  ## A fake Xcode reporting `build`. Without `fullXcode` it is a Command Line
  ## Tools installation: `xcrun xcodebuild` fails as Apple's does.
  let root = freshTmp()
  result.root = root
  result.developerDir = root / installDir / "Contents" / "Developer"
  result.sdkPath = result.developerDir / "Platforms" / "MacOSX.platform" /
    "Developer" / "SDKs" / ("MacOSX" & sdkVersion & ".sdk")
  result.log = root / "invocations.log"
  createDir(result.developerDir / "usr" / "bin")
  createDir(result.sdkPath)
  for tool in ["xcrun", "notarytool", "xcodebuild"]:
    writeScript(result.developerDir / "usr" / "bin" / tool, "exit 0\n")
  createDir(root / "bin")
  let logLine = "echo \"$(basename \"$0\") DEVELOPER_DIR=${DEVELOPER_DIR-<unset>}" &
    " SDKROOT=${SDKROOT-<unset>}\" >> " & quoteShell(result.log) & "\n"
  writeScript(root / "bin" / "xcode-select", logLine &
    "[ \"$1\" = -p ] && { echo " & quoteShell(result.developerDir) &
    "; exit 0; }\nexit 2\n")
  let xcodebuildAnswer =
    if fullXcode: "echo 'Xcode 16.2'; echo 'Build version " & build &
      "'; exit 0"
    else: "echo \"xcode-select: error: tool 'xcodebuild' requires Xcode, " &
      "but active developer directory '$DEVELOPER_DIR' is a command line " &
      "tools instance\" >&2; exit 1"
  writeScript(root / "bin" / "xcrun", logLine &
    "case \"$1\" in\n" &
    "  xcodebuild) " & xcodebuildAnswer & " ;;\n" &
    "  --sdk)\n" &
    "    case \"$3\" in\n" &
    "      --show-sdk-version) echo " & sdkVersion & "; exit 0 ;;\n" &
    "      --show-sdk-path) echo " & quoteShell(result.sdkPath) &
      "; exit 0 ;;\n" &
    "    esac; exit 1 ;;\n" &
    "  -f)\n" &
    "    p=\"$DEVELOPER_DIR/usr/bin/$2\"\n" &
    "    [ -f \"$p\" ] && { echo \"$p\"; exit 0; }\n" &
    "    echo \"xcrun: error: unable to find utility \\\"$2\\\"\" >&2; exit 1 ;;\n" &
    "esac\nexit 1\n")
  result.commands = XcodeHostCommands(xcodeSelect: root / "bin" / "xcode-select",
    xcrun: root / "bin" / "xcrun")

proc withEnv(name, value: string; body: proc()) =
  let had = existsEnv(name)
  let saved = getEnv(name)
  if value.len > 0: putEnv(name, value) else: delEnv(name)
  try: body()
  finally:
    if had: putEnv(name, saved) else: delEnv(name)

suite "the xcode arm is declared on the package":
  test "the package macro records the arm, and the interface carries it":
    var found = false
    for pkg in registeredPackages():
      if pkg.packageName == "xcrun":
        check pkg.xcodeProvisioning.len == 1
        check pkg.xcodeProvisioning[0].acceptedBuilds == @["16C5032a", "16B40"]
        check pkg.xcodeProvisioning[0].sdk == "macosx"
        check pkg.xcodeProvisioning[0].selectors == @["notarytool", "xcodebuild"]
        found = true
    check found
    let use = xcrunUse()
    check use.xcodeProvisioning.len == 1
    check use.xcodeProvisioning[0].packageName == "xcrun"
    check use.xcodeProvisioning[0].acceptedBuilds == @["16C5032a", "16B40"]
    check use.xcodeProvisioning[0].selectors == @["notarytool", "xcodebuild"]

  test "the arm survives the interface envelope and keys the realization":
    let pi = consumer().projectInterface
    let back = decodeInterfacePayload(encodeInterfacePayload(pi))
    check back.toolUses[0].xcodeProvisioning == pi.toolUses[0].xcodeProvisioning
    # A change of the accepted builds is a different realization (it keys
    # the tool-identity cache), while the interface fingerprint, which
    # leaves every realization out, does not move.
    var changed = pi
    changed.toolUses[0].xcodeProvisioning[0].acceptedBuilds = @[OtherBuild]
    check toolUseRealizationDigest(changed.toolUses[0]) !=
      toolUseRealizationDigest(pi.toolUses[0])
    check interfaceFingerprint(changed) == interfaceFingerprint(pi)

  test "an envelope too old to carry the arm refuses it rather than drop it":
    let pi = consumer().projectInterface
    expect CatchableError:
      discard encodeInterfacePayload(pi, interfaceEnvelopeVersion() - 1)
    var plain = pi
    plain.toolUses[0].xcodeProvisioning = @[]
    let back = decodeInterfacePayload(encodeInterfacePayload(plain,
      interfaceEnvelopeVersion() - 1), interfaceEnvelopeVersion() - 1)
    check back.toolUses[0].xcodeProvisioning.len == 0
    check back.toolUses[0].packageSelector == "xcrun"

suite "a verified Xcode is recorded as the tool's profile":
  test "an accepted build is recorded: build, developer directory, SDK, " &
      "every selector, and the arm's strength":
    let fake = fakeXcode(AcceptedBuild)
    let profile = resolveXcodeTool(xcrunUse(), fake.commands)
    check profile.installMethod == XcodeInstallMethod
    check profile.packageId == "xcode@" & AcceptedBuild
    check profile.lockIdentity == "xcode:" & AcceptedBuild & ":sdk:macosx@15.2"
    check profile.selectedStorePath == fake.developerDir
    check profile.realizedStorePaths == @[fake.developerDir, fake.sdkPath]
    # `xcrun` is the front end the realization asked, not a tool inside the
    # bundle; the selectors are located inside it.
    check profile.resolvedExecutablePath == fake.commands.xcrun
    check profile.exportedExecutables == @[
      fake.developerDir / "usr" / "bin" / "notarytool",
      fake.developerDir / "usr" / "bin" / "xcodebuild"]
    check profile.adapterStrength == asWeak
    check profile.cachePortability == cpLocalOnly
    check profile.probes.len == 2
    check "Build version " & AcceptedBuild in profile.probes[0].output
    check fake.sdkPath in profile.probes[1].output

  test "the ambient DEVELOPER_DIR and SDKROOT never choose the toolchain":
    let fake = fakeXcode(AcceptedBuild)
    let decoy = freshTmp()
    var profile: PathOnlyToolProfile
    withEnv("DEVELOPER_DIR", decoy, proc() =
      withEnv("SDKROOT", decoy / "Decoy.sdk", proc() =
        profile = resolveXcodeTool(xcrunUse(), fake.commands)))
    check profile.selectedStorePath == fake.developerDir
    let lines = readFile(fake.log).strip().splitLines()
    checkpoint(lines.join("\n"))
    # `xcode-select` is asked with neither variable; every `xcrun` question
    # is asked with the selected developer directory and no SDKROOT.
    check lines[0] == "xcode-select DEVELOPER_DIR=<unset> SDKROOT=<unset>"
    check lines.len > 1
    for line in lines[1 .. ^1]:
      check line == "xcrun DEVELOPER_DIR=" & fake.developerDir &
        " SDKROOT=<unset>"
    for line in lines:
      check decoy notin line

  test "two hosts on the same build are the same tool; another build is " &
      "refused, by name":
    let hostA = fakeXcode(AcceptedBuild, installDir = "Xcode.app")
    let hostB = fakeXcode(AcceptedBuild, installDir = "Xcode-16.2.app")
    let a = resolveXcodeTool(xcrunUse(), hostA.commands)
    let b = resolveXcodeTool(xcrunUse(), hostB.commands)
    check a.lockIdentity == b.lockIdentity
    let hostC = fakeXcode(OtherBuild)
    var refusal = ""
    try:
      discard resolveXcodeTool(xcrunUse(), hostC.commands)
    except XcodeBuildRefused as e:
      refusal = e.msg
      check e.observed == OtherBuild
      check e.accepted == @["16C5032a", "16B40"]
      check e.developerDir == hostC.developerDir
    checkpoint(refusal)
    check "reports build " & OtherBuild in refusal
    check "accepts Xcode build 16C5032a, 16B40" in refusal
    check hostC.developerDir in refusal
    check "\"xcrun\"" in refusal

  test "the Command Line Tools alone are not an Xcode":
    let fake = fakeXcode(AcceptedBuild, fullXcode = false)
    var refusal = ""
    try:
      discard resolveXcodeTool(xcrunUse(), fake.commands)
    except XcodeUnavailable as e:
      refusal = e.msg
    checkpoint(refusal)
    check "a full Xcode" in refusal
    check "requires Xcode" in refusal

  test "a selector the installation lacks is refused, naming it":
    let fake = fakeXcode(AcceptedBuild)
    removeFile(fake.developerDir / "usr" / "bin" / "notarytool")
    var refusal = ""
    try:
      discard resolveXcodeTool(xcrunUse(), fake.commands)
    except XcodeUnavailable as e:
      refusal = e.msg
    checkpoint(refusal)
    check "`notarytool`" in refusal
    check fake.developerDir in refusal

  test "the resolution signature follows the installed Xcode":
    let fake = fakeXcode(AcceptedBuild)
    let first = xcodeResolutionSignature(xcrunUse(), fake.commands)
    check first.startsWith("realized\x1fxcode:" & AcceptedBuild)
    check first == xcodeResolutionSignature(xcrunUse(), fake.commands)
    # Another Xcode at another path, same build: a different realization
    # (its developer directory reaches the action), so a different key.
    let moved = fakeXcode(AcceptedBuild, installDir = "Xcode-beta.app")
    check xcodeResolutionSignature(xcrunUse(), moved.commands) != first
    # An unaccepted build is keyed as its refusal, never as a stale identity.
    let other = fakeXcode(OtherBuild)
    check xcodeResolutionSignature(xcrunUse(), other.commands).startsWith(
      "refused\x1f")

suite "an Xcode tool's actions run with the profile's DEVELOPER_DIR and SDKROOT":
  test "the action environment comes from the profile, for that arm only":
    let fake = fakeXcode(AcceptedBuild)
    let profile = resolveXcodeTool(xcrunUse(), fake.commands)
    let env = xcodeActionEnvironment(profile.installMethod,
      profile.realizedStorePaths)
    check env == @[("DEVELOPER_DIR", fake.developerDir),
                   ("SDKROOT", fake.sdkPath)]
    check xcodeActionEnvironment("tarball", @["/prefix", "/other"]).len == 0
    check xcodeActionEnvironment("path", @[]).len == 0

suite "the xcode mode is per tool and an override is exact":
  test "an override to xcode on a host with no Xcode arm is refused before " &
      "anything is realized":
    when defined(macosx):
      skip("this case is the non-macOS refusal; on macOS the arm exists and " &
        "the real-Xcode suite below covers the realization")
    else:
      var selections = initTable[string, ToolModeSelection]()
      selections["xcrun"] = ToolModeSelection(mode: tpmXcode,
        overriddenBy: "flag", location: "--tool-provisioning-for=xcrun=xcode")
      var refusal = ""
      try:
        discard toolBuildIdentity(consumer(), tpmPathOnly,
          selections = selections)
      except ToolProvisioningNoArm as e:
        refusal = e.msg
        check e.mode == "xcode"
        check "xcode" notin e.declaredModes
      checkpoint(refusal)
      check "has no xcode arm on " & hostPlatformName() in refusal
      check "--tool-provisioning-for=xcrun=xcode" in refusal

  test "xcode is not an invocation's mode":
    var refusal = ""
    try:
      discard toolBuildIdentity(consumer(), tpmXcode)
    except CatchableError as e:
      refusal = e.msg
    checkpoint(refusal)
    check "per-tool mode" in refusal or "has no xcode arm" in refusal

  test "a use realized under an xcode override is logged by name":
    # The notice the override path writes, built from the profile the arm
    # realized, so the line and the profile cannot disagree.
    let fake = fakeXcode(AcceptedBuild)
    let profile = resolveXcodeTool(xcrunUse(), fake.commands)
    let line = formatToolFallbackNotice(ToolFallbackNotice(
      packageSelector: "xcrun", mode: "path", fallback: ToolFallbackOverride,
      installMethod: profile.installMethod,
      adapterStrength: profile.adapterStrength,
      cachePortability: profile.cachePortability,
      reason: "per-tool override --tool-provisioning-for=xcrun=xcode " &
        "selected --tool-provisioning=xcode"))
    checkpoint(line)
    check "\"xcrun\" under --tool-provisioning=path" in line
    check "realized by its xcode arm" in line
    check "adapterStrength=weak" in line
    check "cachePortability=local-only" in line

suite "a real Xcode on a macOS host":
  proc hostXcode(): tuple[ok: bool; build, why: string] =
    when defined(macosx):
      let env = xcodeProbeEnvironment("")
      let ran = uncontrolledExecArgvEx(["/usr/bin/xcrun", "xcodebuild",
        "-version"], options = {poStdErrToStdOut}, env = env)
      if ran.exitCode != 0:
        return (false, "", "no full Xcode is selected on this host (" &
          ran.output.strip() & ")")
      let parsed = parseXcodebuildVersion(ran.output)
      (parsed.build.len > 0, parsed.build, "`xcodebuild -version` reported " &
        "no build")
    else:
      (false, "", "needs a macOS host with Xcode installed")

  proc hostUse(build: string): InterfaceToolUse =
    result = xcrunUse()
    result.xcodeProvisioning[0].acceptedBuilds = @[build]

  test "the host's Xcode is verified, recorded and logged under an override":
    let host = hostXcode()
    if not host.ok:
      skip(host.why)
    else:
      clearToolFallbackNotices()
      var artifact = consumer()
      artifact.projectInterface.toolUses[0] = hostUse(host.build)
      var selections = initTable[string, ToolModeSelection]()
      selections["xcrun"] = ToolModeSelection(mode: tpmXcode,
        overriddenBy: "flag", location: "--tool-provisioning-for=xcrun=xcode")
      withEnv("DEVELOPER_DIR", getTempDir(), proc() =
        let identity = toolBuildIdentity(artifact, tpmPathOnly,
          selections = selections)
        let profile = identity.profiles[0]
        check profile.installMethod == XcodeInstallMethod
        check profile.kind == "xcode"
        check profile.overriddenBy == "flag"
        check profile.lockIdentity.startsWith("xcode:" & host.build & ":sdk:")
        check profile.selectedStorePath != getTempDir()
        check dirExists(profile.realizedStorePaths[1])
        check profile.exportedExecutables.len == 2
        let notices = toolFallbackNotices()
        check notices.len == 1
        check notices[0].installMethod == XcodeInstallMethod)

  test "the host's Xcode is refused when its build is not accepted":
    let host = hostXcode()
    if not host.ok:
      skip(host.why)
    else:
      expect XcodeBuildRefused:
        discard resolveXcodeTool(hostUse("0A000-not-a-build"))
