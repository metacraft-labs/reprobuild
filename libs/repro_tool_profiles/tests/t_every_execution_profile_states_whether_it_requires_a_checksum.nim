## Every execution profile states whether it requires an execution-profile
## checksum.
##
## A resolved tool's execution profile is read by code that does not know
## which adapter (Nix, tarball, Scoop) produced it. Whether a checksum of the
## profile has to be verified before the tool is used is part of what such a
## reader needs, so the profile carries it under one adapter-neutral key,
## `requiresExecutionProfileChecksum`, rather than under a name only one
## adapter uses. A Nix-realized tool, whose store path already pins its
## content, is expected to report `false` by default.
##
## What is asserted, through the real resolvers (`toolBuildIdentity` under
## Nix and under tarball provisioning, each realizing the tool through its
## provisioning edge) and the real inspection writer (`inspectionJson`):
##
##   * a Nix-backed profile's inspection carries the key, and it is `false`;
##   * a tarball-backed profile's inspection carries the key (its value is
##     not prescribed here).
##
## Control: in the same profile object the sibling fields (`installMethod`,
## `adapterStrength`, `lockIdentity`, `realizationBoundary`) are present, so
## a red result cannot come from a profile that was never produced.
##
## MOCK POLICY. The tarball case has no mocks: the tool archive is a real
## local file (`file://`, a `raw` archive), realized into a real temporary
## tool store. In the Nix case the store path is real -- the test adds it to
## this host's Nix store (`nix-store --add`), so the executable check reads a
## real directory and the NAR hash comes from the real store -- and the
## provisioning edges run for real (`nix eval` of a local flake, and the
## graph-built engine's helper for the realisation). Only
## `nix build` is answered by a script, which reports that store path as
## the output of the derivation it was asked for, in the shape `nix build`
## prints for `--json` and `--print-out-paths`; every other `nix`
## subcommand is handed to the real `nix`. Building a real derivation would
## need a nixpkgs checkout from the network, and what is under test is the
## profile the resolver builds from the realization, not the build. The
## evaluation runs inside the provisioning sandbox's user namespace, so the
## host's Nix must be a multi-user (daemon) installation, as on the CI hosts.
## A host without Nix skips only the Nix case, naming why.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[json, os, osproc, strutils, tempfiles, unittest]

import repro_build_engine
import repro_interface_artifacts
import repro_test_support
import repro_test_support/owned_processes
import repro_test_support/reasoned_skip
import repro_tool_profiles

const
  NoNixReason = "[host N/A] no nix on PATH; the Nix case adds a real store path"
  NixTool = "checksum-nix-tool"

proc cleanup(root: string) =
  if not dirExists(root):
    return
  for p in walkDirRec(root, yieldFilter = {pcFile, pcDir}):
    try: setFilePermissions(p, {fpUserRead, fpUserWrite, fpUserExec})
    except OSError: discard
  removeDir(root)

proc exe(path, body: string) =
  createDir(path.parentDir)
  writeFile(path, body)
  setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec,
    fpGroupRead, fpGroupExec, fpOthersRead, fpOthersExec})

proc findRepoRoot(): string =
  var dir = currentSourcePath().parentDir
  while dir.len > 0:
    if fileExists(dir / "repro.nim") and fileExists(dir / "repro_tests.nim"):
      return dir
    let parent = dir.parentDir
    if parent == dir:
      break
    dir = parent
  raise newException(IOError, "cannot locate the reprobuild checkout")

proc rawUse(root: string): InterfaceToolUse =
  let path = root / "archive" / "checksumtool"
  createDir(path.parentDir)
  writeFile(path, "#!/bin/sh\necho checksumtool\n")
  let sha256 = fileSha256Hex(path)
  result = InterfaceToolUse(rawConstraint: "checksumtool",
    packageSelector: "checksumtool@1.0", executableName: "checksumtool")
  result.tarballProvisioning = @[InterfaceTarballProvisioning(
    packageName: "checksumtool", url: "file://" & path.replace('\\', '/'),
    sha256: sha256, archiveType: "raw", executablePath: "bin/checksumtool",
    packageId: "checksumtool@1.0",
    lockIdentity: "tarball:checksumtool@1.0:" & sha256)]

proc nixUse(): InterfaceToolUse =
  result = InterfaceToolUse(rawConstraint: NixTool,
    packageSelector: NixTool & "@1.0", executableName: NixTool)
  result.nixProvisioning = @[InterfaceNixProvisioning(
    packageName: NixTool, selector: ".#tool",
    executablePath: "bin/" & NixTool, packageId: NixTool & ".1.0",
    lockIdentity: "fixture#" & NixTool & "-" & $getCurrentProcessId())]

proc profileOf(identity: PathOnlyBuildIdentity): JsonNode =
  let profiles = parseJson(inspectionJson(identity))["profiles"]
  doAssert profiles.len == 1, "expected one profile, got " & $profiles.len
  result = profiles[0]
  var keys: seq[string] = @[]
  for key, _ in result.pairs:
    keys.add(key)
  checkpoint "profile keys: " & keys.join(", ")

proc checkSiblings(profile: JsonNode; installMethod: string) =
  ## The control: the profile was produced and carries its sibling fields.
  check profile["installMethod"].getStr() == installMethod
  for sibling in ["adapterStrength", "lockIdentity", "realizationBoundary"]:
    check profile.hasKey(sibling)
  check profile["lockIdentity"].getStr().len > 0

suite "every execution profile states whether it requires a checksum":
  setup:
    let savedCache = getEnv("REPRO_CACHE_DISABLE")
    putEnv("REPRO_CACHE_DISABLE", "1")
    let root = createTempDir("repro-profile-checksum-", "")
  teardown:
    cleanup(root)
    if savedCache.len > 0: putEnv("REPRO_CACHE_DISABLE", savedCache)
    else: delEnv("REPRO_CACHE_DISABLE")

  test "a Nix-backed profile states that it requires no checksum":
    if findExe("nix").len == 0:
      skip(NoNixReason)
    else:
      # A real store path holding the tool.
      let content = root / "add" / NixTool
      exe(content / "bin" / NixTool, "#!/bin/sh\necho " & NixTool & "\n")
      let nixStore = findExe("nix-store", followSymlinks = false)
      let added = execCmdEx(quoteShellCommand([nixStore, "--add", content]))
      doAssert added.exitCode == 0, added.output
      let storePath = added.output.strip().splitLines()[^1].strip()
      doAssert storePath.startsWith("/nix/store/"), storePath
      # A local flake whose `tool` is a derivation that is evaluated (its
      # derivation path is real) but never built: `nix build` is answered by
      # the script below with the store path added above.
      let flake = root / "flake"
      createDir(flake)
      writeFile(flake / "flake.nix", "{ outputs = { self }: { " &
        "packages.x86_64-linux.tool = derivation { name = \"" & NixTool &
        "\"; system = \"x86_64-linux\"; builder = \"/bin/sh\"; " &
        "args = [ \"-c\" \"exit 1\" ]; }; }; }\n")
      let fakeBin = root / "bin"
      exe(fakeBin / "nix", "#!/bin/sh\n" &
        "out=" & quoteShell(storePath) & "\n" &
        "for a in \"$@\"; do\n" &
        "  if [ \"$a\" = build ]; then\n" &
        "    for b in \"$@\"; do last=\"$b\"; done\n" &
        "    drv=\"${last%%^*}\"\n" &
        "    for b in \"$@\"; do\n" &
        "      case \"$b\" in\n" &
        "        --json) printf '[{\"drvPath\":\"%s\",\"outputs\":{\"out\":\"%s\"}}]\\n' \"$drv\" \"$out\"; exit 0 ;;\n" &
        "      esac\n" &
        "    done\n" &
        "    echo \"$out\"; exit 0\n" &
        "  fi\n" &
        "done\n" &
        "exec " & quoteShell(findExe("nix")) & " \"$@\"\n")
      let savedPath = getEnv("PATH")
      let savedUser = getEnv("USER")
      let savedCli = getEnv("REPRO_PUBLIC_CLI_PATH")
      let savedDir = getCurrentDir()
      # The `nix-realise` edge runs the graph helper beside the engine, under
      # the engine's monitor: name the graph-built engine as the running one.
      discard useGraphBuiltEngine()
      putEnv("PATH", fakeBin & $PathSep & savedPath)
      putEnv("REPROBUILD_NIX_DAEMON_BIN",
        findRepoRoot() / "tools" / "reprobuild-nix-daemon" /
        "reprobuild-nix-daemon")
      # A private helper, so no other run's helper (or its cache) answers.
      putEnv("USER", "repro-profile-checksum-" & $getCurrentProcessId())
      setCurrentDir(flake)
      try:
        let artifact = ProjectInterfaceArtifact(
          projectInterface: ProjectInterface(projectName: "checksum-nix",
            packageName: "checksum-nix", toolUses: @[nixUse()]))
        let identity = toolBuildIdentity(artifact, tpmNix,
          storeRoot = root / "store")
        let profile = profileOf(identity)
        checkSiblings(profile, "nix")
        check profile["adapterStrength"].getStr() == "strong"
        # The property.
        check profile.hasKey("requiresExecutionProfileChecksum")
        let requirement = profile{"requiresExecutionProfileChecksum"}
        check requirement != nil and requirement.kind == JBool and
          not requirement.getBool()
      finally:
        setCurrentDir(savedDir)
        when not defined(windows):
          discard stopUnixSocketServer(nixDaemonSocketPath(nixDaemonHelperKey(
            getEnv("REPROBUILD_NIX_DAEMON_BIN"))))
        putEnv("PATH", savedPath)
        putEnv("USER", savedUser)
        if savedCli.len > 0: putEnv("REPRO_PUBLIC_CLI_PATH", savedCli)
        else: delEnv("REPRO_PUBLIC_CLI_PATH")
        discard execCmdEx(quoteShellCommand([nixStore, "--delete",
          storePath]))

  test "a tarball-backed profile's inspection carries the requirement":
    let artifact = ProjectInterfaceArtifact(projectInterface: ProjectInterface(
      projectName: "checksum-profile", packageName: "checksum-profile",
      toolUses: @[rawUse(root)]))
    let identity = toolBuildIdentity(artifact, tpmTarball,
      storeRoot = root / "store")
    let profile = profileOf(identity)
    checkSiblings(profile, "tarball")
    # The property: present; its value is not prescribed for a tarball.
    check profile.hasKey("requiresExecutionProfileChecksum")
