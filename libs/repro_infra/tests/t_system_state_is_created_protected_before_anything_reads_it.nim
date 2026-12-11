## A machine-scope command prepares the Windows system state before it
## reads, creates or compiles anything below it
## (System-Profile-And-Infra-Apply.md SPIA-AREQ1, SPIA-AREQ2, SPIA-AREQ4):
##
## * without an elevated token it refuses, and has read and created nothing;
## * otherwise it judges what exists first, so nothing is created below an
##   entry another account controls;
## * then it creates what is missing of the default layout, parents first,
##   each with its protected security descriptor, and judges again;
## * a refusal's remedy re-owns nothing recursively.
##
## The owners and DACLs, the protected creation and the token come from
## stand-ins (`stateAclReader`, `stateDirCreator`, `statePrivilegeProbe`,
## which are `readPathAcl`, `createDirWithSddl` and `processIsPrivileged` on
## Windows), and `stateReproRootOverride` makes a temporary directory play
## `%PROGRAMDATA%\repro`, so the cases run on every platform. The real ACLs
## are checked on Windows by
## tests/windows/windows_system_state_is_created_protected.nim.

import std/[os, strutils, tables, tempfiles, unittest]

import repro_core/windows_acl
import repro_infra

const
  Users = "S-1-5-32-545"
  Admins = "S-1-5-32-544"
  LocalSystem = "S-1-5-18"
  Other = "S-1-5-21-1000000001-2000000002-3000000003-1002"
  FullControl = 0x001F_01FF'u32
  CreateEntries = 0x0000_0116'u32   # FILE_ADD_FILE, FILE_ADD_SUBDIRECTORY, attributes

proc allow(sid: string; mask: uint32): AceView =
  AceView(allow: true, aceType: 0, sid: sid, mask: mask)

proc protectedDir(): PathAcl =
  PathAcl(exists: true, directory: true, ownerSid: Admins, hasDacl: true,
    aces: @[allow(LocalSystem, FullControl), allow(Admins, FullControl)])

proc inheritedFromProgramData(): PathAcl =
  ## A folder created in `%PROGRAMDATA%` with no DACL of its own.
  result = protectedDir()
  result.aces.add allow(Users, CreateEntries)

type World = ref object
  facts: Table[string, PathAcl]
  created: seq[(string, string)]   # (path, sddl), in creation order
  reads: int

proc install(w: World; elevated: bool) =
  stateAclReader = proc (path: string): PathAcl {.gcsafe.} =
    {.cast(gcsafe).}:
      inc w.reads
      w.facts.getOrDefault(path, PathAcl(exists: false))
  stateDirCreator = proc (path, sddl: string): bool {.gcsafe.} =
    {.cast(gcsafe).}:
      if path in w.facts: return false
      w.created.add((path, sddl))
      # What `createDirWithSddl` leaves: the descriptor it was handed.
      w.facts[path] = protectedDir()
      true
  statePrivilegeProbe = proc (): bool {.gcsafe.} = elevated

proc refusal(stateDir: string; create = true): string =
  try:
    prepareSystemState(stateDir, create)
  except ESystemStateDirInvalid as e:
    result = e.msg

suite "the Windows system state is prepared before anything reads it":
  var tmp, root, stateDir: string
  setup:
    tmp = createTempDir("system-state-prepare-", "")
    root = tmp / "repro"
    stateDir = root / "system"
    stateReproRootOverride = root
  teardown:
    stateAclReader = nil
    stateDirCreator = nil
    statePrivilegeProbe = nil
    stateReproRootOverride = ""
    removeDir(tmp)

  test "a fresh host gets the whole layout, parents first, each protected":
    let w = World()
    w.install(elevated = true)
    check refusal(stateDir) == ""
    check w.created == @[
      (root, ProtectedReproRootSddl),
      (stateDir, ProtectedStateDirSddl),
      (stateDir / GenerationsDirName, ProtectedStateDirSddl),
      (stateDir / PlansDirName, ProtectedStateDirSddl),
      (stateDir / LocksDirName, ProtectedStateDirSddl)]
    check ProtectedStateDirSddl.startsWith("O:BAD:P")
    check ProtectedReproRootSddl.startsWith("O:BAD:P")

  test "without an elevated token nothing is read or created":
    let w = World()
    w.install(elevated = false)
    let why = refusal(stateDir)
    check "without an elevated token" in why
    check "elevated shell" in why
    check w.created.len == 0
    check w.reads == 0

  test "a state directory that kept every user's right to create files is refused":
    let w = World()
    w.facts[root] = protectedDir()
    w.facts[stateDir] = inheritedFromProgramData()
    w.install(elevated = true)
    let why = refusal(stateDir)
    check stateDir in why
    check Users in why
    # Nothing was created below the entry another account controls.
    check w.created.len == 0

  test "an entry another account created is refused, not adopted":
    let w = World()
    w.facts[root] = protectedDir()
    w.facts[stateDir] = protectedDir()
    w.facts[stateDir / PlansDirName] = PathAcl(exists: true, directory: true,
      ownerSid: Other, hasDacl: true, aces: @[allow(Other, FullControl)])
    w.install(elevated = true)
    let why = refusal(stateDir)
    check (stateDir / PlansDirName) in why
    check w.created.len == 0

  test "the remedy re-owns nothing recursively and says to remove what was planted":
    let w = World()
    w.facts[root] = protectedDir()
    w.facts[stateDir] = inheritedFromProgramData()
    w.install(elevated = true)
    let why = refusal(stateDir)
    check "repro does not repair this" in why
    check "first remove from it everything no administrator placed" in why
    check "/setowner *S-1-5-32-544 /C" in why
    check " /T" notin why

  test "a command that only reads the state creates nothing":
    let w = World()
    w.install(elevated = true)
    check refusal(stateDir, create = false) == ""
    check w.created.len == 0

  test "control: a protected layout that exists is used as it is":
    let w = World()
    for dir in [root, stateDir, stateDir / GenerationsDirName,
                stateDir / PlansDirName, stateDir / LocksDirName]:
      w.facts[dir] = protectedDir()
    w.install(elevated = true)
    check refusal(stateDir) == ""
    check w.created.len == 0
