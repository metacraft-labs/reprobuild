## The host apply lock on Windows lives in a directory only SYSTEM and
## administrators can use, below `%ProgramData%` rather than in it, and a
## lock that another account owns or can change -- or a directory above it
## -- is refused (`requireHostLockAdminOnly`). A refusal at the deadline
## names the holder from the record it keeps beside the lock
## (`HostLockHolder`).
##
## The owner and DACL checks read through a stand-in reader
## (`hostLockAclReader`; on Windows the host lock's own are read with
## `readPathAcl`), so they run here on any platform. The lock itself is a
## real file under a temporary directory, named by `REPRO_HOST_APPLY_LOCK`.

import std/[os, strutils, tables, tempfiles, unittest]

import repro_core/[host_apply_lock, windows_acl]

const
  Other = "S-1-5-21-1000000001-2000000002-3000000003-1002"
  Users = "S-1-5-32-545"
  Admins = "S-1-5-32-544"
  LocalSystem = "S-1-5-18"
  FullControl = 0x001F_01FF'u32
  ReadExecute = 0x0012_00A9'u32
  CreateEntries = 0x0000_0116'u32   # FILE_ADD_FILE, FILE_ADD_SUBDIRECTORY, attributes

proc allow(sid: string; mask: uint32): AceView =
  AceView(allow: true, aceType: 0, sid: sid, mask: mask)

proc adminOnly(directory: bool; extra: openArray[AceView] = []): PathAcl =
  result = PathAcl(exists: true, directory: directory, ownerSid: Admins,
    hasDacl: true, aces: @[allow(LocalSystem, FullControl),
      allow(Admins, FullControl)])
  for a in extra:
    result.aces.add(a)

type Facts = Table[string, PathAcl]

proc protectedLock(root, lockPath: string): Facts =
  result[root] = adminOnly(true, [allow(Users, ReadExecute)])
  result[parentDir(lockPath)] = adminOnly(true)
  result[lockPath] = adminOnly(false)

proc reader(facts: Facts): PathAclReader =
  result = proc (path: string): PathAcl {.gcsafe.} =
    {.cast(gcsafe).}:
      facts.getOrDefault(path, PathAcl(exists: false))

proc refusal(lockPath, root: string; facts: Facts): string =
  try:
    requireHostLockAdminOnly(lockPath, "repro infra apply", reader(facts),
      root)
  except EHostApplyLockRefused as e:
    result = e.msg

suite "the host apply lock belongs to administrators alone (Windows rule)":
  var tmp, root, lockPath: string
  setup:
    tmp = createTempDir("host-apply-lock-acl-", "")
    root = tmp / "repro"
    lockPath = root / "locks" / "host-apply.lock"
  teardown:
    hostLockAclReader = nil
    delEnv(HostApplyLockEnvVar)
    removeDir(tmp)

  test "the Windows lock is in a directory of its own below ProgramData":
    let programData = "C:\\ProgramData"
    let path = windowsHostApplyLockPath(programData)
    check path.parentDir == programData / "repro" / "locks"
    check path.extractFilename == WindowsHostApplyLockName

  test "control: a lock and directories only administrators own and change are used":
    check refusal(lockPath, root, protectedLock(root, lockPath)) == ""

  test "a lock file another account created is refused, naming it":
    var facts = protectedLock(root, lockPath)
    facts[lockPath].ownerSid = Other
    let why = refusal(lockPath, root, facts)
    check (lockPath & ": it is owned by " & Other) in why

  test "a lock directory every user may create files in is refused":
    var facts = protectedLock(root, lockPath)
    facts[parentDir(lockPath)].aces.add allow(Users, CreateEntries)
    let why = refusal(lockPath, root, facts)
    check (parentDir(lockPath) & ": its DACL grants " & Users) in why

  test "a repro directory another account owns is refused":
    var facts = protectedLock(root, lockPath)
    facts[root].ownerSid = Other
    let why = refusal(lockPath, root, facts)
    check (root & ": it is owned by " & Other) in why

  test "a junction in place of the lock is refused":
    var facts = protectedLock(root, lockPath)
    facts[lockPath].reparsePoint = true
    check "junction or symbolic link" in refusal(lockPath, root, facts)

  test "taking the lock refuses a lock file another account owns, before opening it":
    putEnv(HostApplyLockEnvVar, lockPath)
    var facts = protectedLock(root, lockPath)
    facts[lockPath].ownerSid = Other
    hostLockAclReader = reader(facts)
    expect EHostApplyLockRefused:
      discard acquireHostApplyLock("repro infra apply", 0, privileged = false)
    check not hostApplyLockHeldHere()
    check not fileExists(lockPath)
    # Control: the same acquisition with the facts a correct lock has.
    hostLockAclReader = reader(protectedLock(root, lockPath))
    var lock = acquireHostApplyLock("repro infra apply", 0,
      privileged = false)
    check hostApplyLockHeldHere()
    lock.release()
    check not hostApplyLockHeldHere()

  test "a holder that still runs is named":
    let record = parseHostLockHolder(formatHostLockHolder(HostLockHolder(
      pid: 4242, started: 133_700_000_000, what: "repro infra apply")))
    check record.pid == 4242
    check record.started == 133_700_000_000
    check record.what == "repro infra apply"
    check describeHostLockHolder(record, 133_700_000_000) ==
      "held by process 4242 (repro infra apply)"

  test "a recorded holder whose pid now names another process, or none, is not named as the holder":
    let record = HostLockHolder(pid: 4242, started: 133_700_000_000,
      what: "repro infra apply")
    check "has exited" in describeHostLockHolder(record, 133_700_000_001)
    check "has exited" in describeHostLockHolder(record, 0)
    check describeHostLockHolder(parseHostLockHolder("not a record"), 0) ==
      "its holder recorded nothing"
