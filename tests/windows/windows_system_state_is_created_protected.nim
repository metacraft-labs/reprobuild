## The Windows system state, on real NTFS, with real security descriptors
## (System-Profile-And-Infra-Apply.md SPIA-AREQ1, SPIA-AREQ4).
##
## libs/repro_infra/tests/t_system_state_is_created_protected_before_anything_reads_it.nim
## tests the rules through stand-ins on every platform. What only Windows
## can show is that `prepareSystemState` really creates
## `%PROGRAMDATA%\repro` and the state layout owned by Administrators with
## protected DACLs (`CreateDirectoryW` with the SDDL, read back with
## `GetSecurityInfo`), that a folder made the old way, with a plain
## `createDir` that keeps the DACL its parent hands down, is refused, and
## that what a profile compile creates later below the protected state
## leaves it acceptable.
##
## `PROGRAMDATA` is pointed at a fresh directory under the job's temp
## folder, whose DACL grants the job's own account, so the "old way" case
## inherits a grant to an account other than SYSTEM and Administrators, as
## `C:\ProgramData` hands one to Users. Creating a directory owned by
## Administrators needs an elevated token: run it as an administrator.

import std/[os, strutils, unittest]

import repro_core/windows_acl
import repro_core/process_privilege
import repro_core/private_state
import repro_infra

when not defined(windows):
  {.error: "a Windows-only test: run it on Windows".}

const
  Admins = "S-1-5-32-544"
  LocalSystem = "S-1-5-18"
  Users = "S-1-5-32-545"
  FullControl = 0x001F_01FF'u32
  ReadExecute = 0x0012_00A9'u32

doAssert processIsPrivileged(),
  "run this test elevated: the protected state is created owned by " &
  "Administrators, which needs an elevated token"

let root = getTempDir() / ("repro-sysstate-" & $getCurrentProcessId())
let pd = root / "ProgramData"
createDir(pd)
putEnv("PROGRAMDATA", pd)

proc effective(facts: PathAcl): seq[(string, uint32)] =
  ## The ACEs that apply to the object itself, as (trustee, mask).
  for a in facts.aces:
    if not a.inheritOnly:
      result.add((a.sid, a.mask))

proc refusal(stateDir: string): string =
  try:
    prepareSystemState(stateDir)
  except ESystemStateDirInvalid as e:
    result = e.msg
    checkpoint "prepareSystemState refused: " & result

suite "the Windows system state on NTFS":
  let reproRoot = pd / "repro"
  let stateDir = osDefaultSystemStateDir()

  setup:
    removeDir(reproRoot)
  teardown:
    removeDir(reproRoot)

  test "the default location is below the PROGRAMDATA the test chose":
    check stateDir == reproRoot / "system"
    check reproRootOf(stateDir) == reproRoot

  test "a fresh host's layout is owned by Administrators with protected DACLs":
    check refusal(stateDir) == ""
    let rootFacts = readPathAcl(reproRoot)
    check rootFacts.exists and rootFacts.directory
    check rootFacts.ownerSid == Admins
    check adminOnlyReason(rootFacts) == ""
    check effective(rootFacts) == @[(LocalSystem, FullControl),
      (Admins, FullControl), (Users, ReadExecute)]
    for dir in [stateDir, stateDir / GenerationsDirName,
                stateDir / PlansDirName, stateDir / LocksDirName]:
      let facts = readPathAcl(dir)
      checkpoint dir
      check facts.exists and facts.directory and not facts.reparsePoint
      check facts.ownerSid == Admins
      check adminOnlyReason(facts) == ""
      # Protected: nothing the temp folder hands down (the job account's
      # grant) applies, only the two administrators' entries.
      check effective(facts) == @[(LocalSystem, FullControl),
        (Admins, FullControl)]

  test "a state directory made the old way, with the parent's DACL, is refused":
    createDir(reproRoot)
    createDir(stateDir)
    let why = refusal(stateDir)
    checkpoint why
    check why.len > 0
    check "only SYSTEM and Administrators may own or change" in why
    check " /T" notin why

  test "what a profile compile creates below the prepared state keeps it acceptable":
    check refusal(stateDir) == ""
    # `compileProfileToRbpi` creates its cache with a plain directory create
    # once the state exists; below a protected parent it inherits only the
    # administrators' entries.
    ensurePrivateStateDir(stateDir / "profile-cache")
    let facts = readPathAcl(stateDir / "profile-cache")
    # Its owner is the creating token's default owner (Administrators, or
    # the user under "Default owner: Object creator"); recorded, not judged:
    # `profile-cache` is not an entry the state check examines.
    checkpoint "profile-cache owner: " & facts.ownerSid
    check effective(facts).len > 0
    for (sid, _) in effective(facts):
      check sid in [LocalSystem, Admins]
    check refusal(stateDir) == ""

removeDir(root)
