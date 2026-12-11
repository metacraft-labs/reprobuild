## On Windows, a profile compile refuses the profile module, or a
## configuration file Nim evaluates beside it, when an account other than
## this user or an administrator owns it or can change it, or can change the
## directory that holds it.
##
## The system profile's directory lies below `%PROGRAMDATA%`, where by
## default every user may create files and folders, so a file found there
## has to be judged by its owner and DACL, not by being present. The rule
## reads both (`repro_core/windows_acl`); the check takes the reader as a
## parameter, so it runs here, on any platform, against stand-in facts for
## each path.
##
## An elevated compile, which every machine-scope compile is, also refuses a
## profile directory other accounts can create entries in: Nim imports from
## the profile's own directory first, so a module placed there would run
## with the caller's rights (System-Profile-And-Infra-Apply.md SPIA-AREQ5).

import std/[os, strutils, tables, tempfiles, unittest]

import repro_core/nim_configuration_trust
import repro_core/windows_acl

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
  DeleteChild = 0x0000_0040'u32

proc allow(sid: string; mask: uint32): AceView =
  AceView(allow: true, aceType: 0, sid: sid, mask: mask)

proc ownedBy(owner: string; extra: openArray[AceView] = [];
             directory = false): PathAcl =
  result = PathAcl(exists: true, directory: directory, ownerSid: owner,
    hasDacl: true, aces: @[allow(LocalSystem, FullControl),
      allow(Admins, FullControl), allow(Users, ReadExecute)])
  for a in extra: result.aces.add(a)

proc programDataLikeDir(owner = LocalSystem): PathAcl =
  ## As `%PROGRAMDATA%` hands down to a folder created in it with no DACL of
  ## its own: every user may create files and folders there.
  ownedBy(owner, [allow(Users, CreateEntries)], directory = true)

type Facts = Table[string, PathAcl]

proc reader(facts: Facts): PathAclReader =
  result = proc (path: string): PathAcl {.gcsafe.} =
    {.cast(gcsafe).}:
      facts.getOrDefault(path, PathAcl(exists: false))

proc refusal(profile: string; facts: Facts; elevated = false): string =
  ## `elevated` is the caller's token: an elevated compile also judges the
  ## profile's directory (`profileDirectoryRefusal`); a user's own compile
  ## judges the files alone.
  try:
    requireTrustedProfileFilesAcls(profile, reader(facts), Me,
      judgeDirectory = elevated)
  except RecipeConfigurationRefusedError as e:
    result = e.msg

suite "a profile file another account wrote or can change is not compiled (Windows rule)":
  var root, profileDir, profile: string
  setup:
    root = createTempDir("profile-files-acl-", "")
    profileDir = root / "repro" / "system"
    createDir(profileDir)
    profile = profileDir / "home.nim"
    writeFile(profile, "discard\n")
  teardown:
    removeDir(root)

  test "a home.nim another account created beside the system profile is refused":
    var facts: Facts
    facts[profileDir] = programDataLikeDir()
    facts[profile] = ownedBy(Other)
    let why = refusal(profile, facts)
    check profile in why
    check "belongs to another account" in why
    check Other in why

  test "a config.nims another account created beside the profile is refused":
    var facts: Facts
    facts[profileDir] = programDataLikeDir()
    facts[profile] = ownedBy(Admins)
    facts[profileDir / "config.nims"] = ownedBy(Other)
    let why = refusal(profile, facts)
    check (profileDir / "config.nims") in why
    check "belongs to another account" in why

  test "a configuration file other accounts can change is refused":
    var facts: Facts
    facts[profileDir] = ownedBy(Admins, directory = true)
    facts[profile] = ownedBy(Admins)
    facts[profileDir / "home.nims"] = ownedBy(Admins, [allow(Users, WriteData)])
    let why = refusal(profile, facts)
    check (profileDir / "home.nims") in why
    check "writable by other accounts" in why

  test "a directory another account can empty refuses what is in it":
    var facts: Facts
    facts[profileDir] = ownedBy(Admins, [allow(Other, DeleteChild)],
      directory = true)
    facts[profile] = ownedBy(Admins)
    let why = refusal(profile, facts)
    check profile in why
    check "its directory" in why

  test "control: this user's and administrators' files are compiled":
    var facts: Facts
    facts[profileDir] = programDataLikeDir(owner = Me)
    facts[profile] = ownedBy(Me)
    facts[profileDir / "config.nims"] = ownedBy(Admins)
    facts[profileDir / "nim.cfg"] = ownedBy(LocalSystem)
    check refusal(profile, facts) == ""

suite "an elevated compile refuses a profile directory other accounts can add modules to":
  var root, profileDir, profile: string
  setup:
    root = createTempDir("profile-dir-acl-", "")
    profileDir = root / "repro-profiles"
    createDir(profileDir)
    profile = profileDir / "system.nim"
    writeFile(profile, "import helper\n")
    writeFile(profileDir / "helper.nim", "discard\n")
  teardown:
    removeDir(root)

  test "a helper.nim another account can place beside the profile is never compiled":
    var facts: Facts
    facts[profileDir] = programDataLikeDir()
    facts[profile] = ownedBy(Admins)
    facts[profileDir / "helper.nim"] = ownedBy(Other)
    let why = refusal(profile, facts, elevated = true)
    check profileDir in why
    check "other accounts can create or change files in it" in why
    check Users in why

  test "the directory is refused even before such a module exists":
    var facts: Facts
    facts[profileDir] = programDataLikeDir()
    facts[profile] = ownedBy(Admins)
    check "other accounts can create or change files in it" in
      refusal(profile, facts, elevated = true)

  test "a profile directory owned by another account is refused":
    var facts: Facts
    facts[profileDir] = ownedBy(Other, directory = true)
    facts[profile] = ownedBy(Admins)
    check "belongs to another account" in refusal(profile, facts,
      elevated = true)

  test "a junction in the profile directory's place is refused":
    var facts: Facts
    facts[profileDir] = ownedBy(Admins, directory = true)
    facts[profileDir].reparsePoint = true
    facts[profile] = ownedBy(Admins)
    check "junction or symbolic link" in refusal(profile, facts,
      elevated = true)

  test "control: a directory only this user and administrators can change is compiled from":
    var facts: Facts
    facts[profileDir] = ownedBy(Me, directory = true)
    facts[profile] = ownedBy(Me)
    facts[profileDir / "helper.nim"] = ownedBy(Me)
    check refusal(profile, facts, elevated = true) == ""

  test "control: a user's own compile keeps a profile where other accounts may add files":
    # C:\src and the like inherit Authenticated Users Modify; a non-elevated
    # compile of the user's own profile there is the user's choice
    # (SPIA-AREQ3), and the file rule still judges every file Nim reads.
    var facts: Facts
    facts[profileDir] = programDataLikeDir(owner = Me)
    facts[profile] = ownedBy(Me)
    check refusal(profile, facts, elevated = false) == ""
