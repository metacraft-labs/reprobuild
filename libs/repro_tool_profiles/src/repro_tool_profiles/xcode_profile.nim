## repro_tool_profiles/xcode_profile.nim
##
## Xcode as a FOREIGN EXECUTION PROFILE: the realization of a tool whose
## package declares an ``xcode`` arm (``xcrun``, with ``notarytool`` and
## ``xcodebuild`` as its selectors).
##
## Xcode is installed by the host's operator, is not redistributable and is
## not a prefix reprobuild built, so this arm is never downloaded, never
## substituted from a binary cache and never published to one. What the
## engine does instead is VERIFY it and RECORD it:
##
## * the developer directory is the ``xcode-select`` choice, asked with
##   ``DEVELOPER_DIR`` and ``SDKROOT`` removed, so the ambient environment
##   (a Nix dev shell names Nix's Apple SDK there) never chooses the
##   toolchain;
## * ``xcodebuild -version`` must report one of the build numbers the arm
##   accepts, or the tool is refused with the observed build, the accepted
##   ones and the developer directory. Two hosts on the same build are the
##   same tool; a host on another build is refused by name, never accepted;
## * the SDK's version and path are read with the same environment
##   (``xcrun --sdk <sdk> --show-sdk-version`` / ``--show-sdk-path``), and
##   every selector is located with ``xcrun -f <tool>``;
## * the tool's actions then run with that ``DEVELOPER_DIR`` and that SDK as
##   ``SDKROOT`` (``xcodeActionEnvironment``), never the ambient ones, so the
##   action and the monitor's Apple toolchain drop-ins resolve the same
##   toolchain.
##
## The commands are run by their fixed paths (``/usr/bin/xcode-select``,
## ``/usr/bin/xcrun``): they answer questions about the installation and
## build nothing. ``XcodeHostCommands`` names them, so a caller can point the
## realization at another installation's front ends; the tests use that to
## run the real resolution against stand-in programs on any host.
##
## The documents this follows: ``man xcode-select``, ``man xcrun`` and
## ``xcodebuild -version`` (Apple, "Xcode command-line tools",
## https://developer.apple.com/documentation/xcode/installing-the-command-line-tools/).

import std/[os, osproc, strtabs, strutils]

import repro_core/ambient_execution
import repro_interface_artifacts

const
  XcodeInstallMethod* = "xcode"
    ## The ``installMethod`` of every profile this arm realizes. The CLI's
    ## tool-identity projection keys the action environment on it.
  XcodeDefaultSdk* = "macosx"
    ## The SDK an arm that names none resolves (``xcrun --sdk macosx``).
  XcodeScrubbedVariables* = ["DEVELOPER_DIR", "SDKROOT"]
    ## Removed from every probe: they would let the caller's environment,
    ## not the ``xcode-select`` choice, pick the toolchain and the SDK.
  XcodeFrontEndSelector* = "xcrun"
    ## The selector that names the front end itself. ``xcrun`` is part of
    ## macOS (``/usr/bin/xcrun``), not of the Xcode bundle, so it is not
    ## located with ``xcrun -f``: it is the front end the realization asked.
  HostSystemBinDirs* = ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
    ## macOS's own (SIP-protected) program directories. A tool of the Xcode
    ## profile that lives there is a host binary: an action finds it on its
    ## ordinary ``PATH``, and the directory is never put in FRONT of that
    ## ``PATH``, where it would shadow every provisioned tool of the same
    ## name (``/usr/bin/clang`` before a provisioned clang).

type
  XcodeHostCommands* = object
    ## The host programs the realization asks. Defaults are Apple's fixed
    ## paths (``defaultXcodeHostCommands``).
    xcodeSelect*: string
    xcrun*: string

  XcodeRealization* = object
    ## What a verified Xcode answered for one arm.
    developerDir*: string
      ## ``xcode-select -p``.
    xcodeVersion*: string
      ## ``Xcode 16.2`` -> ``16.2``.
    build*: string
      ## ``Build version 16C5032a`` -> ``16C5032a``: the identity.
    versionOutput*: string
      ## ``xcodebuild -version`` verbatim (trimmed), recorded as a probe.
    sdkName*: string
    sdkVersion*: string
    sdkPath*: string
    tools*: seq[tuple[selector, path: string]]
      ## Each tool the arm answers for and where ``xcrun -f`` located it, in
      ## declaration order: the use's own executable first, then the
      ## selectors.

  XcodeUnavailable* = object of OSError
    ## The host has no Xcode the arm can use: no ``xcode-select`` choice, the
    ## Command Line Tools only (no ``xcodebuild``), an SDK or a tool the
    ## installation does not have.

  XcodeBuildRefused* = object of OSError
    ## The installed Xcode's build is not one the arm accepts.
    observed*: string
    accepted*: seq[string]
    developerDir*: string

proc defaultXcodeHostCommands*(): XcodeHostCommands =
  XcodeHostCommands(xcodeSelect: "/usr/bin/xcode-select",
    xcrun: "/usr/bin/xcrun")

proc xcodeProbeEnvironment*(developerDir: string;
                            base: StringTableRef = nil): StringTableRef =
  ## The environment of every probe: ``base`` (this process's environment
  ## when nil) without ``DEVELOPER_DIR`` and ``SDKROOT``, then
  ## ``DEVELOPER_DIR`` = ``developerDir`` when that is non-empty.
  result = newStringTable(modeCaseSensitive)
  if base.isNil:
    for name, value in envPairs():
      result[name] = value
  else:
    for name, value in base.pairs:
      result[name] = value
  for name in XcodeScrubbedVariables:
    if result.hasKey(name):
      result.del(name)
  if developerDir.len > 0:
    result["DEVELOPER_DIR"] = developerDir

proc parseXcodebuildVersion*(output: string):
    tuple[version, build: string] =
  ## ``Xcode <version>`` and ``Build version <build>`` from
  ## ``xcodebuild -version``. Either is empty when its line is absent.
  for raw in output.splitLines():
    let line = raw.strip()
    if line.startsWith("Xcode "):
      result.version = line["Xcode ".len .. ^1].strip()
    elif line.startsWith("Build version "):
      result.build = line["Build version ".len .. ^1].strip()

proc lastLine(output: string): string =
  for raw in output.splitLines():
    if raw.strip().len > 0:
      result = raw.strip()

proc ask(argv: openArray[string]; env: StringTableRef; what: string):
    string =
  ## Run ``argv`` (by absolute path, no shell, no PATH lookup) and return its
  ## trimmed output; a non-zero exit is ``XcodeUnavailable`` naming the
  ## command, its exit and what it printed.
  var display = ""
  for i, arg in argv:
    if i > 0: display.add(' ')
    display.add(arg)
  var ran: tuple[output: string, exitCode: int]
  try:
    ran = uncontrolledExecArgvEx(argv, options = {poStdErrToStdOut},
      env = env)
  except OSError as e:
    raise newException(XcodeUnavailable, "the xcode arm could not run `" &
      display & "` (" & what & "): " & e.msg)
  if ran.exitCode != 0:
    raise newException(XcodeUnavailable, "the xcode arm needs " & what &
      ", and `" & display & "` exited " & $ran.exitCode &
      (if ran.output.strip().len > 0: ": " & ran.output.strip() else: ""))
  ran.output.strip()

proc xcodeBuildRefusal*(packageSelector, observed: string;
                        accepted: openArray[string];
                        developerDir: string): ref XcodeBuildRefused =
  ## The refusal for an installed Xcode whose build the arm does not accept:
  ## it names the package, the observed build, every accepted one and the
  ## developer directory it was read from, and the remedy.
  result = newException(XcodeBuildRefused, "tool-resolution failed: \"" &
    packageSelector & "\" is realized by its xcode arm, which accepts " &
    "Xcode build " & accepted.join(", ") & ", but the Xcode at " &
    developerDir & " reports build " &
    (if observed.len > 0: observed else: "<none>") & " (`xcodebuild " &
    "-version`). Install or select (`xcode-select -s`) an Xcode of an " &
    "accepted build, or add this build to the package's xcode arm once it " &
    "is verified.")
  result.observed = observed
  result.accepted = @accepted
  result.developerDir = developerDir

proc resolveXcodeRealization*(packageSelector, executableName: string;
                              arm: InterfaceXcodeProvisioning;
                              commands = defaultXcodeHostCommands();
                              base: StringTableRef = nil): XcodeRealization =
  ## Verify the host's Xcode against ``arm`` and record it. Raises
  ## ``XcodeUnavailable`` when there is no usable Xcode and
  ## ``XcodeBuildRefused`` when its build is not accepted. ``base`` is the
  ## environment the probes start from (this process's when nil); its
  ## ``DEVELOPER_DIR`` and ``SDKROOT`` are never consulted.
  if arm.acceptedBuilds.len == 0:
    raise newException(XcodeUnavailable, "tool-resolution failed: the " &
      "xcode arm of \"" & packageSelector & "\" (" & arm.location.file & ":" &
      $arm.location.line & ") accepts no Xcode build")
  let scrubbed = xcodeProbeEnvironment("", base)
  result.developerDir = lastLine(ask([commands.xcodeSelect, "-p"], scrubbed,
    "an `xcode-select` choice"))
  if result.developerDir.len == 0 or not result.developerDir.isAbsolute:
    raise newException(XcodeUnavailable, "tool-resolution failed: " &
      "`xcode-select -p` answered \"" & result.developerDir & "\", which " &
      "is not a developer directory")
  let env = xcodeProbeEnvironment(result.developerDir, base)
  result.versionOutput = ask([commands.xcrun, "xcodebuild", "-version"], env,
    "a full Xcode (the Command Line Tools have no `xcodebuild`)")
  let parsed = parseXcodebuildVersion(result.versionOutput)
  result.xcodeVersion = parsed.version
  result.build = parsed.build
  if result.build notin arm.acceptedBuilds:
    raise xcodeBuildRefusal(packageSelector, result.build, arm.acceptedBuilds,
      result.developerDir)
  result.sdkName = if arm.sdk.len > 0: arm.sdk else: XcodeDefaultSdk
  result.sdkVersion = lastLine(ask([commands.xcrun, "--sdk", result.sdkName,
    "--show-sdk-version"], env, "the " & result.sdkName & " SDK"))
  result.sdkPath = lastLine(ask([commands.xcrun, "--sdk", result.sdkName,
    "--show-sdk-path"], env, "the " & result.sdkName & " SDK"))
  if not result.sdkPath.isAbsolute or not dirExists(result.sdkPath):
    raise newException(XcodeUnavailable, "tool-resolution failed: the " &
      result.sdkName & " SDK of the Xcode at " & result.developerDir &
      " is \"" & result.sdkPath & "\", which is not a directory")
  var wanted: seq[string] = @[]
  for tool in @[executableName] & arm.selectors:
    if tool.len > 0 and tool notin wanted:
      wanted.add(tool)
  for tool in wanted:
    if tool == XcodeFrontEndSelector:
      result.tools.add((selector: tool, path: commands.xcrun))
      continue
    let path = lastLine(ask([commands.xcrun, "-f", tool], env,
      "`" & tool & "` from the Xcode at " & result.developerDir))
    if not path.isAbsolute or not fileExists(path):
      raise newException(XcodeUnavailable, "tool-resolution failed: " &
        "`xcrun -f " & tool & "` under the Xcode at " & result.developerDir &
        " answered \"" & path & "\", which is not an existing file")
    result.tools.add((selector: tool, path: path))

proc isHostSystemBinDir*(dir: string): bool =
  ## Whether ``dir`` is one of ``HostSystemBinDirs``.
  dir.strip(leading = false, chars = {'/'}) in HostSystemBinDirs or
    dir in HostSystemBinDirs

proc xcodeLockIdentity*(realization: XcodeRealization): string =
  ## The recorded identity: the verified build and the SDK it supplies. The
  ## developer directory is not part of it, so two hosts on one build with
  ## Xcode installed at different paths name the same tool here; the path is
  ## still recorded beside it (and keys the action through the profile).
  "xcode:" & realization.build & ":sdk:" & realization.sdkName & "@" &
    realization.sdkVersion

proc xcodeActionEnvironment*(installMethod: string;
                             realizedStorePaths: openArray[string]):
    seq[(string, string)] =
  ## The variables an action that uses an Xcode-realized tool runs with:
  ## ``DEVELOPER_DIR`` = the verified developer directory and ``SDKROOT`` =
  ## its SDK, both from the profile (``realizedStorePaths`` is
  ## ``[developerDir, sdkPath]`` for this arm). Empty for any other arm, so
  ## no other tool's action gains either variable.
  if installMethod != XcodeInstallMethod or realizedStorePaths.len < 2:
    return
  if realizedStorePaths[0].len > 0:
    result.add(("DEVELOPER_DIR", realizedStorePaths[0]))
  if realizedStorePaths[1].len > 0:
    result.add(("SDKROOT", realizedStorePaths[1]))
