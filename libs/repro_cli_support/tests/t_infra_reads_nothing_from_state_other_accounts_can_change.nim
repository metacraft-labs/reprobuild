## The infra commands read nothing from a system state directory that
## another account can change: the host-registry gate
## (`gateHostSystemManagement`) checks the state directory
## (`requireSystemStateProtected`) before it compiles the `home.nim` beside
## the system profile, which on Windows lives in the state directory.
##
## The owners and DACLs come from a stand-in reader (`stateAclReader`, which
## is `readPathAcl` on Windows), so the cases run on any platform. The
## `home.nim` writes a marker file when it is compiled; with no `repro`
## image built, the registry compile stops after it has set up its cache in
## the state directory, which the control observes instead.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[os, strutils, tables, tempfiles, unittest]

import repro_core/windows_acl
import repro_infra
import repro_cli_support/infra
import repro_cli_support/infra_host_registry
import repro_profile_compile/adapter_system

const
  Users = "S-1-5-32-545"
  Admins = "S-1-5-32-544"
  LocalSystem = "S-1-5-18"
  FullControl = 0x001F_01FF'u32
  CreateEntries = 0x0000_0116'u32   # FILE_ADD_FILE, FILE_ADD_SUBDIRECTORY, attributes

proc allow(sid: string; mask: uint32): AceView =
  AceView(allow: true, aceType: 0, sid: sid, mask: mask)

proc stateFacts(stateDir: string; usersMayCreate: bool): Table[string, PathAcl] =
  ## The state directory as `ProtectedStateDirSddl` leaves it, or as it is
  ## when it kept the right `%PROGRAMDATA%` gives every user to create files
  ## and folders in it.
  result[stateDir] = PathAcl(exists: true, directory: true, ownerSid: Admins,
    hasDacl: true, aces: @[allow(LocalSystem, FullControl),
      allow(Admins, FullControl)])
  if usersMayCreate:
    result[stateDir].aces.add allow(Users, CreateEntries)

proc readerOf(facts: Table[string, PathAcl]): PathAclReader =
  result = proc (path: string): PathAcl {.gcsafe.} =
    {.cast(gcsafe).}:
      facts.getOrDefault(path, PathAcl(exists: false))

suite "the infra commands read nothing from a state directory other accounts can change":
  var tmp, stateDir, profile, marker: string
  setup:
    tmp = createTempDir("infra-state-gate-", "")
    stateDir = tmp / "system"
    createDir(stateDir)
    profile = stateDir / "system.nim"
    writeFile(profile, "discard\n")
    marker = tmp / "home-compiled.marker"
    writeFile(stateDir / "home.nim",
      "static: writeFile(" & marker.escape & ", \"compiled\")\n")
    # No `repro` image is built here: a stand-in that runs nothing, so the
    # registry compile sets up its cache in the state directory and then
    # fails where it would run an action.
    createDir(tmp / "bin")
    let stub = tmp / "bin" / "repro"
    writeFile(stub, "#!/bin/sh\nexit 1\n")
    setFilePermissions(stub, {fpUserRead, fpUserWrite, fpUserExec})
    putEnv("REPRO_PUBLIC_CLI_PATH", stub)
  teardown:
    stateAclReader = nil
    delEnv("REPRO_PUBLIC_CLI_PATH")
    removeDir(tmp)

  test "the home.nim beside the system profile is not compiled":
    stateAclReader = readerOf(stateFacts(stateDir, usersMayCreate = true))
    var verdict: HostRegistryVerdict
    var target: SystemPlanTarget
    check not gateHostSystemManagement(InfraCliFlags(), "host-a", profile,
      stateDir, "repro infra apply", verdict, target)
    check not fileExists(marker)
    check not dirExists(stateDir / "profile-cache")

  test "control: in a state directory only administrators can change, it is":
    stateAclReader = readerOf(stateFacts(stateDir, usersMayCreate = false))
    var verdict: HostRegistryVerdict
    var target: SystemPlanTarget
    discard gateHostSystemManagement(InfraCliFlags(), "host-a", profile,
      stateDir, "repro infra apply", verdict, target)
    check dirExists(stateDir / "profile-cache")
