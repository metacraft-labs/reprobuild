## On Windows the system state directory -- and `%PROGRAMDATA%\repro` above
## the default one -- is used only while SYSTEM and administrators alone own
## and can change it, the directories of its layout and the files that
## decide what an apply does (`requireProtectedSystemState`, in
## `repro_infra/state_dir`).
##
## `%PROGRAMDATA%` lets every user create files and folders in what is
## created below it. The state directory is created with a protected DACL
## (`ProtectedStateDirSddl`); one found otherwise -- created by an earlier
## `repro`, or by another account first -- is refused, not repaired. The
## check reads owners and DACLs through a reader (`stateAclReader`, which is
## `readPathAcl` on Windows), so it runs here, on any platform, against
## stand-in facts for each path.

import std/[os, strutils, tables, tempfiles, unittest]

import repro_core/windows_acl
import repro_infra

const
  Me = "S-1-5-21-1000000001-2000000002-3000000003-1001"
  Other = "S-1-5-21-1000000001-2000000002-3000000003-1002"
  Users = "S-1-5-32-545"
  Admins = "S-1-5-32-544"
  LocalSystem = "S-1-5-18"
  FullControl = 0x001F_01FF'u32
  ReadExecute = 0x0012_00A9'u32
  CreateEntries = 0x0000_0116'u32   # FILE_ADD_FILE, FILE_ADD_SUBDIRECTORY, attributes
  WriteData = 0x0000_0002'u32

proc allow(sid: string; mask: uint32): AceView =
  AceView(allow: true, aceType: 0, sid: sid, mask: mask)

proc adminOnly(directory: bool; extra: openArray[AceView] = []): PathAcl =
  ## What `ProtectedStateDirSddl` produces: owned by Administrators, full
  ## control for SYSTEM and Administrators, nothing for anyone else.
  result = PathAcl(exists: true, directory: directory, ownerSid: Admins,
    hasDacl: true, aces: @[allow(LocalSystem, FullControl),
      allow(Admins, FullControl)])
  for a in extra:
    result.aces.add(a)

type Facts = Table[string, PathAcl]

proc protectedLayout(root, stateDir: string): Facts =
  ## Every entry `requireProtectedSystemState` examines, as a correct setup
  ## leaves it.
  result[root] = adminOnly(true, [allow(Users, ReadExecute)])
  for dir in [stateDir, generationsRoot(stateDir), plansRoot(stateDir),
              locksDir(stateDir), stateDir / GenerationKeyDirName]:
    result[dir] = adminOnly(true)
  for file in [currentPath(stateDir), generationKeyPath(stateDir),
               applyLockPath(stateDir)]:
    result[file] = adminOnly(false)

proc reader(facts: Facts): PathAclReader =
  result = proc (path: string): PathAcl {.gcsafe.} =
    {.cast(gcsafe).}:
      facts.getOrDefault(path, PathAcl(exists: false))

proc refusal(stateDir: string; facts: Facts; root = ""): string =
  try:
    requireProtectedSystemState(stateDir, reader(facts), root)
  except ESystemStateDirInvalid as e:
    result = e.msg

suite "the system state is used only while administrators alone can change it (Windows rule)":
  var tmp, root, stateDir: string
  setup:
    tmp = createTempDir("protected-system-state-", "")
    root = tmp / "ProgramData" / "repro"
    stateDir = root / "system"
  teardown:
    stateAclReader = nil
    removeDir(tmp)

  test "control: a layout only SYSTEM and administrators own and change is used":
    check refusal(stateDir, protectedLayout(root, stateDir), root) == ""

  test "control: an entry that does not exist yet is not judged":
    var facts: Facts
    facts[root] = adminOnly(true, [allow(Users, ReadExecute)])
    facts[stateDir] = adminOnly(true)
    check refusal(stateDir, facts, root) == ""

  test "a state directory that kept every user's right to create files in it is refused":
    var facts = protectedLayout(root, stateDir)
    facts[stateDir].aces.add allow(Users, CreateEntries)
    let why = refusal(stateDir, facts, root)
    check (stateDir & ": its DACL grants " & Users) in why
    check "icacls" in why

  test "a repro directory under ProgramData that another account created is refused":
    var facts = protectedLayout(root, stateDir)
    facts[root].ownerSid = Other
    let why = refusal(stateDir, facts, root)
    check (root & ": it is owned by " & Other) in why

  test "control: the parent of a state directory given by override is not judged":
    var facts = protectedLayout(root, stateDir)
    facts[root].ownerSid = Other
    check refusal(stateDir, facts) == ""

  test "a junction in place of the generations directory is refused":
    var facts = protectedLayout(root, stateDir)
    facts[generationsRoot(stateDir)].reparsePoint = true
    let why = refusal(stateDir, facts, root)
    check (generationsRoot(stateDir) & ": it is a junction or symbolic link") in why

  test "an apply lock another account created is refused":
    var facts = protectedLayout(root, stateDir)
    facts[applyLockPath(stateDir)].ownerSid = Other
    let why = refusal(stateDir, facts, root)
    check (applyLockPath(stateDir) & ": it is owned by " & Other) in why

  test "a generation key other accounts can change is refused":
    var facts = protectedLayout(root, stateDir)
    facts[generationKeyPath(stateDir)].aces.add allow(Users, WriteData)
    let why = refusal(stateDir, facts, root)
    check (generationKeyPath(stateDir) & ": its DACL grants " & Users) in why

  test "a current marker owned by an account that is not an administrator is refused":
    var facts = protectedLayout(root, stateDir)
    facts[currentPath(stateDir)].ownerSid = Me
    let why = refusal(stateDir, facts, root)
    check (currentPath(stateDir) & ": it is owned by " & Me) in why

  test "state whose owners cannot be read is refused":
    let failing: PathAclReader = proc (path: string): PathAcl {.gcsafe.} =
      raise newException(OSError, "Access is denied.")
    var why = ""
    try:
      requireProtectedSystemState(stateDir, failing, root)
    except ESystemStateDirInvalid as e:
      why = e.msg
    check "cannot read who owns" in why
    check "elevated shell" in why

  test "setting up the layout refuses state another account owns, before anything is written in it":
    createDir(root)
    var facts = protectedLayout(root, stateDir)
    facts[stateDir].ownerSid = Other
    stateAclReader = reader(facts)
    expect ESystemStateDirInvalid:
      ensureSystemStateDir(stateDir)
    expect ESystemStateDirInvalid:
      writeCurrentGenerationId(stateDir, "0000000000000000")
    check not fileExists(currentPath(stateDir))
    check not symlinkExists(currentPath(stateDir))
    # Control: the same setup with the facts a correct layout has.
    stateAclReader = reader(protectedLayout(root, stateDir))
    ensureSystemStateDir(stateDir)
    check dirExists(generationsRoot(stateDir))
