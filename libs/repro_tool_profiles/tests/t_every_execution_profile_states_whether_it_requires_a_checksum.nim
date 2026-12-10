## Every external execution profile states whether it requires an
## execution-profile checksum.
##
## An external execution profile -- what an adapter (Nix, tarball, Scoop)
## produces for a resolved tool -- exposes a fixed set of fields a reader
## uses without knowing which adapter produced it: `installMethod`,
## `adapterStrength`, `lockIdentity`, `realizationBoundary`, and
## `requiresExecutionProfileChecksum`, whether the profile must be
## checksum-verified before use. Without the last one a reader of a Nix- or
## tarball-backed profile cannot tell whether a checksum check is due.
##
## What is asserted, through the real tarball resolver (`toolBuildIdentity`
## under tarball provisioning, which realizes the tool through its
## provisioning edge) and the real inspection writer (`inspectionJson`):
##
##   * the profile's inspection carries `requiresExecutionProfileChecksum`,
##     as a boolean.
##
## Control: in the same profile object the sibling fields
## (`installMethod`, `adapterStrength`, `lockIdentity`,
## `realizationBoundary`) are present, so a red result cannot come from a
## profile that was never produced.
##
## The inspection is written by one procedure for every adapter's profile,
## so a tarball-backed profile exercises the same schema a Nix-backed one
## does; the tarball adapter needs no daemon and no Nix store.
##
## No mocks: the tool archive is a real local file (`file://`, a `raw`
## archive, so no extractor is involved), realized into a real temporary
## tool store.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[json, os, strutils, tempfiles, unittest]

import repro_interface_artifacts
import repro_tool_profiles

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

suite "every execution profile states whether it requires a checksum":
  setup:
    let savedCache = getEnv("REPRO_CACHE_DISABLE")
    putEnv("REPRO_CACHE_DISABLE", "1")
    let root = createTempDir("repro-profile-checksum-", "")
  teardown:
    removeDir(root)
    if savedCache.len > 0: putEnv("REPRO_CACHE_DISABLE", savedCache)
    else: delEnv("REPRO_CACHE_DISABLE")

  test "a tarball-backed profile's inspection carries the requirement":
    let artifact = ProjectInterfaceArtifact(projectInterface: ProjectInterface(
      projectName: "checksum-profile", packageName: "checksum-profile",
      toolUses: @[rawUse(root)]))
    let identity = toolBuildIdentity(artifact, tpmTarball,
      storeRoot = root / "store")
    let profiles = parseJson(inspectionJson(identity))["profiles"]
    check profiles.len == 1
    let profile = profiles[0]
    var keys: seq[string] = @[]
    for key, _ in profile.pairs:
      keys.add(key)
    checkpoint "profile keys: " & keys.join(", ")
    # Control: the profile was produced, and carries its sibling fields.
    check profile["installMethod"].getStr() == "tarball"
    for sibling in ["adapterStrength", "lockIdentity", "realizationBoundary"]:
      check profile.hasKey(sibling)
    check profile["lockIdentity"].getStr().len > 0
    # The property.
    check profile.hasKey("requiresExecutionProfileChecksum")
    let requirement = profile{"requiresExecutionProfileChecksum"}
    check requirement != nil and requirement.kind == JBool
