## Who owns a file or directory on Windows and who may change it, reduced to
## what a trust rule reads: the owner SID, whether there is a DACL, and its
## ACEs (`AceView`).
##
## The rules are pure, so they are tested on every platform:
##
## * `untrustedReason` -- a directory an elevated writer may write under: its
##   owner is an administrator or the writer, and no one else may take it
##   over or remove what is in it. Creating entries is allowed (see
##   `repro_elevation/windows_nofollow_write`).
## * `foreignGrant` -- which principal other than an administrator or a
##   given account an ACE lets use some rights; the Windows rule for the
##   files a profile compile reads (`repro_core/nim_configuration_trust`)
##   is built on it.
## * `adminOnlyReason` -- an object only administrators own and can change:
##   owned by SYSTEM, Administrators or TrustedInstaller, and no other
##   principal may change its bytes, create entries in it (a directory) or
##   take it over. What the system state directory and the files read from
##   it are held to (`repro_infra/state_dir`).
##
## `readPathAcl` (Windows) reads the facts of one path, opening a junction or
## symbolic link at the path as itself rather than following it;
## `createDirWithSddl` creates a directory with the owner and DACL it is
## given rather than the ones its parent hands down.
##
## References: ACE_HEADER
## <https://learn.microsoft.com/windows/win32/api/winnt/ns-winnt-ace_header>,
## GetSecurityInfo
## <https://learn.microsoft.com/windows/win32/api/aclapi/nf-aclapi-getsecurityinfo>,
## well-known SIDs
## <https://learn.microsoft.com/windows/win32/secauthz/well-known-sids>.

import std/strutils
when defined(windows):
  import std/[os, winlean]

const
  # The SIDs of the principals that own the system: LocalSystem,
  # BUILTIN\Administrators and NT SERVICE\TrustedInstaller.
  AdminSids* = ["S-1-5-18", "S-1-5-32-544",
    "S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464"]
  # Rights that let a holder replace or redirect what is in a directory.
  RightDelete* = 0x0001_0000'u32
  RightWriteDac* = 0x0004_0000'u32
  RightWriteOwner* = 0x0008_0000'u32
  RightDeleteChild* = 0x0000_0040'u32
  RightGenericAll* = 0x1000_0000'u32
  TakeOverRights* = RightDelete or RightWriteDac or RightWriteOwner or
    RightDeleteChild or RightGenericAll
  # Rights that let a holder change a file's bytes -- on a directory, the
  # same bits create a file (FILE_ADD_FILE) or a folder
  # (FILE_ADD_SUBDIRECTORY) in it.
  ContentWriteRights* = TakeOverRights or 0x0000_0002'u32 or # FILE_WRITE_DATA
    0x0000_0004'u32 or                                     # FILE_APPEND_DATA
    0x4000_0000'u32                                        # GENERIC_WRITE
  AceInheritOnly* = 0x08'u8
  AdminOnlyDirSddl* = "O:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)"
    ## A directory owned by Administrators that SYSTEM and Administrators
    ## alone may use, handed down to what is created in it. Protected
    ## (`P`): nothing its parent hands down applies, so the right to create
    ## files and folders `%PROGRAMDATA%` gives every user does not.
  AdminOwnedUsersReadDirSddl* =
    "O:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;0x1200a9;;;BU)"
    ## As `AdminOnlyDirSddl`, and Users may read and traverse it.
  AdminOnlyFileSddl* = "O:BAD:P(A;;FA;;;SY)(A;;FA;;;BA)"
    ## A file owned by Administrators that SYSTEM and Administrators alone
    ## may open.

type AceView* = object
  ## One ACE of a DACL, reduced to what the trust rules read.
  allow*: bool        ## an allow ACE whose layout is read (see ``aceViewKind``)
  unknown*: bool      ## an ACE type this module cannot read: fails closed
  aceType*: uint8
  inheritOnly*: bool  ## applies to children only, not to this object
  sid*: string        ## the trustee, as a string SID
  mask*: uint32

proc aceViewKind*(aceType: uint8): tuple[allow, unknown: bool] =
  ## How the trust rules treat an ACE type
  ## (<https://learn.microsoft.com/windows/win32/secauthz/ace-header>).
  ## ACCESS_ALLOWED (0) and ACCESS_ALLOWED_CALLBACK (9) share the
  ## header-mask-SID layout and are read. The deny types (1, 6, 10, 12)
  ## grant nothing. Everything else (the object allow types 5 and 11, whose
  ## SID sits after optional GUIDs, and any type a later Windows adds) is
  ## unknown, and an unknown ACE makes the object untrusted rather than
  ## being skipped.
  case aceType
  of 0, 9: (true, false)
  of 1, 6, 10, 12: (false, false)
  else: (false, true)

proc foreignGrant*(aces: openArray[AceView]; rights: uint32;
                   writerSid: string): string =
  ## Why an ACE lets a principal other than an administrator or
  ## ``writerSid`` use one of ``rights`` on the object itself; "" when none
  ## does.
  for a in aces:
    if a.inheritOnly:
      continue
    if a.unknown:
      return "its DACL holds an ACE of type " & $a.aceType &
        " that this check cannot read"
    if not a.allow or a.sid in AdminSids or a.sid == writerSid:
      continue
    if (a.mask and rights) != 0:
      return "its DACL grants " & a.sid & " access mask 0x" &
        toHex(a.mask and rights, 8)
  ""

proc untrustedReason*(ownerSid: string; hasDacl: bool; aces: openArray[AceView];
                      writerSid: string): string =
  ## "" when a directory owned by ``ownerSid`` with this DACL can be taken
  ## over or emptied only by an administrator or ``writerSid``; otherwise
  ## why not. A missing (NULL) DACL grants everyone everything. Pure, so
  ## the rule is tested on every platform.
  if ownerSid notin AdminSids and ownerSid != writerSid:
    return "it is owned by " & ownerSid
  if not hasDacl:
    return "it has no DACL, which grants everyone full control"
  foreignGrant(aces, TakeOverRights, writerSid)

proc keepsDacl*(ownerSid: string; links: int; hasDacl: bool;
                aces: openArray[AceView]; writerSid: string): bool =
  ## Whether the replacement of an existing file takes over its DACL. Only
  ## a restriction an administrator made is worth keeping, so the file
  ## must be owned by an administrator or the writer, have no other hard
  ## link (a user who can create files in the folder can hard-link an
  ## administrator's file there, and with it that file's DACL), and grant
  ## no one else a right to change its bytes. Otherwise the new file gets
  ## the DACL its folder hands down. Pure, so the rule is tested on every
  ## platform.
  (ownerSid in AdminSids or ownerSid == writerSid) and links == 1 and
    hasDacl and foreignGrant(aces, ContentWriteRights, writerSid) == ""

type
  PathAcl* = object
    ## What `readPathAcl` found at one path.
    exists*: bool
    reparsePoint*: bool   ## a junction, mount point or symbolic link
    directory*: bool
    ownerSid*: string
    hasDacl*: bool
    aces*: seq[AceView]

  PathAclReader* = proc (path: string): PathAcl {.gcsafe.}
    ## `readPathAcl`, or a stand-in a test supplies.

proc adminOnlyReason*(facts: PathAcl): string =
  ## "" when `facts` describe an object only administrators own and can
  ## change; otherwise why not. The owner must be SYSTEM, Administrators or
  ## TrustedInstaller, and no other principal may hold an allow ACE that
  ## changes the object's bytes -- for a directory, creates an entry in it
  ## -- or takes it over (`ContentWriteRights`). A junction or symbolic link
  ## is refused: what it names lies somewhere else. Pure, so the rule is
  ## tested on every platform.
  if facts.reparsePoint:
    return "it is a junction or symbolic link"
  if facts.ownerSid notin AdminSids:
    return "it is owned by " & facts.ownerSid & ", not by an administrator"
  if not facts.hasDacl:
    return "it has no DACL, which grants everyone full control"
  foreignGrant(facts.aces, ContentWriteRights, "")

when defined(windows):
  type
    ByHandleInfo {.pure.} = object
      fileAttributes: uint32
      creationTime, lastAccessTime, lastWriteTime: array[2, uint32]
      volumeSerialNumber: uint32
      fileSizeHigh, fileSizeLow: uint32
      numberOfLinks: uint32
      fileIndexHigh, fileIndexLow: uint32
    AclHeader {.pure.} = object
      aclRevision, sbz1: uint8
      aclSize, aceCount, sbz2: uint16
    AceHeader {.pure.} = object
      aceType, aceFlags: uint8
      aceSize: uint16
    AccessAce {.pure.} = object
      header: AceHeader
      mask: uint32
      sidStart: uint32

  const
    ReadControl = 0x0002_0000'u32
    FileReadAttributes = 0x0080'u32
    FileShareAll = 0x7'u32
    FileFlagBackupSemantics = 0x0200_0000'u32
    FileFlagOpenReparsePoint = 0x0020_0000'u32
    FileAttributeDirectory = 0x10'u32
    FileAttributeReparsePoint = 0x400'u32
    SeFileObject = 1'u32
    OwnerSecurityInformation = 0x1'u32
    DaclSecurityInformation = 0x4'u32
    ErrorFileNotFound = 2'i32
    ErrorPathNotFound = 3'i32
    ErrorAlreadyExists = 183'i32
    ErrorInvalidOwner = 1307'i32
    SddlRevision1 = 1'u32

  proc aclGetFileInformationByHandle(h: Handle; info: var ByHandleInfo): WINBOOL
    {.stdcall, dynlib: "kernel32", importc: "GetFileInformationByHandle".}
  proc aclGetSecurityInfo(h: Handle; objectType, securityInfo: uint32;
                          owner, group: ptr pointer; dacl, sacl: ptr pointer;
                          sd: ptr pointer): uint32
    {.stdcall, dynlib: "advapi32", importc: "GetSecurityInfo".}
  proc aclConvertSidToStringSidW(sid: pointer; str: var WideCString): WINBOOL
    {.stdcall, dynlib: "advapi32", importc: "ConvertSidToStringSidW".}
  proc aclLocalFree(p: pointer): pointer
    {.stdcall, dynlib: "kernel32", importc: "LocalFree".}
  proc aclConvertStringSdToSd(sddl: WideCString; revision: uint32;
                              sd: ptr pointer; size: ptr uint32): WINBOOL
    {.stdcall, dynlib: "advapi32",
      importc: "ConvertStringSecurityDescriptorToSecurityDescriptorW".}

  proc aclSidString(sid: pointer): string =
    if sid == nil:
      return ""
    var ws: WideCString
    if aclConvertSidToStringSidW(sid, ws) == 0:
      raiseOSError(osLastError(), "ConvertSidToStringSidW")
    result = $ws
    discard aclLocalFree(cast[pointer](ws))

  proc readDaclAces*(dacl: pointer): seq[AceView] =
    ## The ACEs of ``dacl`` (nil: none), as ``AceView``s.
    if dacl == nil:
      return
    let header = cast[ptr AclHeader](dacl)
    var p = cast[uint](dacl) + uint(sizeof(AclHeader))
    for _ in 0 ..< int(header.aceCount):
      let ace = cast[ptr AceHeader](p)
      let (allow, unknown) = aceViewKind(ace.aceType)
      var view = AceView(allow: allow, unknown: unknown, aceType: ace.aceType,
                         inheritOnly: (ace.aceFlags and AceInheritOnly) != 0)
      if allow:
        let a = cast[ptr AccessAce](p)
        view.mask = a.mask
        view.sid = aclSidString(addr a.sidStart)
      result.add(view)
      p += uint(ace.aceSize)

  proc readPathAcl*(path: string): PathAcl =
    ## The owner, DACL and kind of what is at `path`, which is opened as
    ## itself (`FILE_FLAG_OPEN_REPARSE_POINT`): a junction or symbolic link
    ## there is reported, never followed. `exists` is false when nothing is
    ## at `path`. Raises `OSError` when it cannot be read.
    let h = createFileW(newWideCString(path),
      DWORD(ReadControl or FileReadAttributes), DWORD(FileShareAll), nil,
      DWORD(OPEN_EXISTING),
      DWORD(FileFlagBackupSemantics or FileFlagOpenReparsePoint), Handle(0))
    if h == INVALID_HANDLE_VALUE:
      let err = osLastError()
      if err.int32 in [ErrorFileNotFound, ErrorPathNotFound]:
        return PathAcl(exists: false)
      raiseOSError(err, "open " & path & " to read its owner and DACL")
    defer: discard closeHandle(h)
    result.exists = true
    var info: ByHandleInfo
    if aclGetFileInformationByHandle(h, info) == 0:
      raiseOSError(osLastError(), "GetFileInformationByHandle " & path)
    result.directory = (info.fileAttributes and FileAttributeDirectory) != 0
    result.reparsePoint =
      (info.fileAttributes and FileAttributeReparsePoint) != 0
    var owner, dacl, sd: pointer
    let rc = aclGetSecurityInfo(h, SeFileObject,
      OwnerSecurityInformation or DaclSecurityInformation,
      addr owner, nil, addr dacl, nil, addr sd)
    if rc != 0:
      raiseOSError(OSErrorCode(int32(rc)), "GetSecurityInfo " & path)
    defer: discard aclLocalFree(sd)
    result.ownerSid = aclSidString(owner)
    result.hasDacl = dacl != nil
    result.aces = readDaclAces(dacl)

  proc sddlDescriptor*(sddl: string): pointer =
    ## The binary form of the owner and DACL `sddl` describes, for a
    ## `SECURITY_ATTRIBUTES`; release it with `freeSddlDescriptor`.
    if aclConvertStringSdToSd(newWideCString(sddl), SddlRevision1, addr result,
        nil) == 0:
      raiseOSError(osLastError(), "SDDL " & sddl)

  proc freeSddlDescriptor*(sd: pointer) =
    if sd != nil:
      discard aclLocalFree(sd)

  proc createDirWithSddl*(path, sddl: string): bool =
    ## Create the directory `path` with the owner and DACL `sddl`
    ## describes, not those its parent would hand down. False when
    ## something is already at `path`: it is left exactly as it is, for the
    ## caller to judge (`readPathAcl`). Raises `OSError` otherwise --
    ## `ERROR_INVALID_OWNER` when `sddl` names an owner this process may not
    ## assign, such as Administrators from a process that is not elevated.
    let sd = sddlDescriptor(sddl)
    defer: freeSddlDescriptor(sd)
    var sa = SECURITY_ATTRIBUTES(nLength: int32(sizeof(SECURITY_ATTRIBUTES)),
      lpSecurityDescriptor: sd, bInheritHandle: 0)
    if createDirectoryW(newWideCString(path), addr sa) != 0:
      return true
    let err = osLastError()
    if err.int32 == ErrorAlreadyExists:
      return false
    if err.int32 == ErrorInvalidOwner:
      raiseOSError(err, "create " & path & " owned by Administrators: " &
        "only an elevated process can")
    raiseOSError(err, "create " & path)
