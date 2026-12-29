## Writing into the host's filesystem as root without ever following a
## symbolic link.
##
## The system-scope drivers write into ``/etc`` as root: unit files,
## drop-ins, sysctl, sysusers and tmpfiles fragments, managed
## configuration files and the add-on's own links. A path-based
## ``open(fmWrite)`` follows every link on the way -- Debian ships
## ``/etc/os-release -> ../usr/lib/os-release``, and anyone who can plant
## a link on a managed path redirects the write (ReproOS Add-On Mode
## threat model T34, G29). Checking the path's *text* first does not
## help: the check and the open resolve the path twice.
##
## So nothing here resolves a path as a whole. Every routine walks the
## directory components one ``openat(2)`` at a time with ``O_NOFOLLOW``
## (a link component fails with ``ELOOP``), refuses a leaf that is a link
## where a file is expected, creates the new inode next to the leaf under
## a temporary name relative to the directory descriptor, and
## ``renameat(2)``s it over the leaf. ``rename`` replaces a link at the
## destination rather than writing through it, so even a link planted
## between the leaf check and the rename cannot redirect the bytes.
##
## ``symlinkComponent`` is the read-only half: the add-on's collision
## observer uses it at plan time and again before each write to name a
## link on a target path, so a plan that would write through one is
## refused before anything is written.
##
## This module was ``repro_addon/etc_write`` (A3); it moved here so the
## drivers in this library can use it (A4), and ``repro_addon/etc_write``
## re-exports it.

import std/[os, posix, strutils]

const NoFollowMutation {.strdefine: "reproAddonMutation".} = ""
  ## The add-on's compile-time falsifying mutations (``repro_addon/
  ## mutations``): ``nofollow-write-skips-fsync`` builds this writer
  ## without its fsyncs, so the crash gate can show it detects their loss.
const SkipsFsync = NoFollowMutation == "nofollow-write-skips-fsync"


type
  NoFollowError* = object of CatchableError
  ChownError* = object of OSError
    ## ``writeTempBeside`` could not give its temporary file the owner or
    ## group asked for; ``errorCode`` is the ``fchown(2)`` errno.
  SymlinkOnPath* = object of NoFollowError
    ## A component of the target path (the leaf included) is a symbolic
    ## link. ``link`` is that component's path.
    link*: string

var
  oDirectory {.importc: "O_DIRECTORY", header: "<fcntl.h>".}: cint
  oNoFollow {.importc: "O_NOFOLLOW", header: "<fcntl.h>".}: cint
  oCloExec {.importc: "O_CLOEXEC", header: "<fcntl.h>".}: cint
  atSymlinkNoFollow {.importc: "AT_SYMLINK_NOFOLLOW", header: "<fcntl.h>".}: cint
  atRemoveDir {.importc: "AT_REMOVEDIR", header: "<fcntl.h>".}: cint

proc c_openat(dirfd: cint; path: cstring; flags: cint; mode: Mode): cint
  {.importc: "openat", header: "<fcntl.h>", varargs.}
proc c_renameat(olddirfd: cint; oldpath: cstring; newdirfd: cint;
                newpath: cstring): cint
  {.importc: "renameat", header: "<stdio.h>".}
proc c_fstatat(dirfd: cint; path: cstring; st: var Stat; flags: cint): cint
  {.importc: "fstatat", header: "<sys/stat.h>".}
proc c_unlinkat(dirfd: cint; path: cstring; flags: cint): cint
  {.importc: "unlinkat", header: "<unistd.h>".}
proc c_symlinkat(target: cstring; newdirfd: cint; linkpath: cstring): cint
  {.importc: "symlinkat", header: "<unistd.h>".}
proc c_mkdirat(dirfd: cint; path: cstring; mode: Mode): cint
  {.importc: "mkdirat", header: "<sys/stat.h>".}
proc c_readlinkat(dirfd: cint; path: cstring; buf: cstring; size: csize_t): int
  {.importc: "readlinkat", header: "<unistd.h>".}

proc components*(path: string): seq[string] =
  ## The non-empty path segments of an absolute, normalised path.
  if not path.isAbsolute:
    raise newException(NoFollowError, "not an absolute path: " & path)
  for seg in path.split('/'):
    if seg.len == 0 or seg == ".":
      continue
    if seg == "..":
      raise newException(NoFollowError, "path contains '..': " & path)
    result.add(seg)
  if result.len == 0:
    raise newException(NoFollowError, "the root directory is not a file: " & path)

proc symlinkComponent*(path: string): string =
  ## The first component of ``path`` (the leaf included) that is a
  ## symbolic link, or "" when no existing component is one. Components
  ## that do not exist yet are not links. Read-only.
  var cur = ""
  for seg in components(path):
    cur.add("/" & seg)
    var st: Stat
    if lstat(cur.cstring, st) != 0:
      return ""                      # nothing beyond this exists yet
    if S_ISLNK(st.st_mode):
      return cur

proc raiseSymlinkOnPath(link: string) =
  var e = newException(SymlinkOnPath,
    "refusing to write through a symbolic link: " & link)
  e.link = link
  raise e

proc openDirNoFollow*(path: string): cint =
  ## A descriptor for the directory ``path``, opened one component at a
  ## time with ``O_NOFOLLOW``. Raises ``SymlinkOnPath`` naming the first
  ## link met, or ``NoFollowError`` for a component that is not a
  ## directory. The caller closes it.
  var fd = posix.open("/", O_RDONLY or oDirectory or oCloExec)
  if fd < 0:
    raiseOSError(osLastError(), "open /")
  var cur = ""
  for seg in components(path):
    cur.add("/" & seg)
    let next = c_openat(fd, seg.cstring,
                        O_RDONLY or oDirectory or oNoFollow or oCloExec, Mode(0))
    if next < 0:
      let err = osLastError()
      discard posix.close(fd)
      if err == OSErrorCode(ELOOP) or symlinkExists(cur):
        raiseSymlinkOnPath(cur)
      raiseOSError(err, "open directory " & cur)
    discard posix.close(fd)
    fd = next
  fd

# ---------------------------------------------------------------------------
# Who can write the directories on the path
#
# Refusing links on the path stops a write from being REDIRECTED; it does
# not stop a principal who can write a directory on the path from
# replacing what the write leaves there. Intel Homebrew hands
# ``/usr/local/etc`` to the installing user, so a root-written
# ``fs.systemFile`` there is a root-owned file in a directory its user can
# rename, replace or delete at will -- a "system" file under a user's
# control. ``untrustedDirOnPath`` names the first directory on the way to
# a write that a principal other than root (or the writer itself) can
# modify, and the system-file driver refuses the write there.
# ---------------------------------------------------------------------------

when defined(linux):
  proc c_fgetxattr(fd: cint; name: cstring; value: pointer; size: csize_t): int
    {.importc: "fgetxattr", header: "<sys/xattr.h>".}

  proc hasAccessAcl*(fd: cint): bool =
    ## True when the directory carries a POSIX.1e access ACL
    ## (``system.posix_acl_access``, acl(5)). Its group permission bits
    ## are then the ACL *mask*, the upper bound of every named user and
    ## group entry, so a group-write bit no longer means only the owning
    ## group can write. An ACL that cannot be read counts as one: only
    ## "no such attribute" (`ENODATA`) or "no ACLs here" (`ENOTSUP`,
    ## `EOPNOTSUPP`) mean none.
    if c_fgetxattr(fd, "system.posix_acl_access", nil, 0) >= 0:
      return true
    let err = osLastError()
    err != OSErrorCode(ENODATA) and err != OSErrorCode(ENOTSUP) and
      err != OSErrorCode(EOPNOTSUPP)

  proc aclGrantsModify*(fd: cint): bool = false
    ## Linux ACL entries are bounded by the mask (``hasAccessAcl``).
elif defined(macosx):
  # The types of <sys/acl.h> by name: C gets their addresses, and Clang 23
  # rejects a `void **` or an `int *` in their place.
  type
    AclT = pointer
    AclEntry {.importc: "acl_entry_t", header: "<sys/acl.h>".} = distinct pointer
    AclPermset {.importc: "acl_permset_t",
                 header: "<sys/acl.h>".} = distinct pointer
    AclTag {.importc: "acl_tag_t", header: "<sys/acl.h>".} = distinct cint
  var
    aclTypeExtended {.importc: "ACL_TYPE_EXTENDED", header: "<sys/acl.h>".}: cint
    aclFirstEntry {.importc: "ACL_FIRST_ENTRY", header: "<sys/acl.h>".}: cint
    aclNextEntry {.importc: "ACL_NEXT_ENTRY", header: "<sys/acl.h>".}: cint
    aclExtendedAllow {.importc: "ACL_EXTENDED_ALLOW", header: "<sys/acl.h>".}: cint
    aclAddFile {.importc: "ACL_ADD_FILE", header: "<sys/acl.h>".}: cint
    aclAddSubdirectory {.importc: "ACL_ADD_SUBDIRECTORY",
                         header: "<sys/acl.h>".}: cint
    aclDeleteChild {.importc: "ACL_DELETE_CHILD", header: "<sys/acl.h>".}: cint
    aclDelete {.importc: "ACL_DELETE", header: "<sys/acl.h>".}: cint
    aclWriteSecurity {.importc: "ACL_WRITE_SECURITY", header: "<sys/acl.h>".}: cint
    aclChangeOwner {.importc: "ACL_CHANGE_OWNER", header: "<sys/acl.h>".}: cint
  proc c_acl_get_fd_np(fd: cint; kind: cint): AclT
    {.importc: "acl_get_fd_np", header: "<sys/acl.h>".}
  proc c_acl_get_entry(acl: AclT; entryId: cint; entry: ptr AclEntry): cint
    {.importc: "acl_get_entry", header: "<sys/acl.h>".}
  proc c_acl_get_tag_type(entry: AclEntry; tag: ptr AclTag): cint
    {.importc: "acl_get_tag_type", header: "<sys/acl.h>".}
  proc c_acl_get_permset(entry: AclEntry; permset: ptr AclPermset): cint
    {.importc: "acl_get_permset", header: "<sys/acl.h>".}
  proc c_acl_get_perm_np(permset: AclPermset; perm: cint): cint
    {.importc: "acl_get_perm_np", header: "<sys/acl.h>".}
  proc c_acl_free(obj: pointer): cint
    {.importc: "acl_free", header: "<sys/acl.h>".}

  proc hasAccessAcl*(fd: cint): bool = false
    ## macOS mode bits carry no ACL mask; see ``aclGrantsModify``.

  proc aclGrantsModify*(fd: cint): bool =
    ## True when the directory's extended ACL (acl(3), ``ACL_TYPE_EXTENDED``)
    ## holds an allow entry granting any right that changes what is in the
    ## directory or who controls it: ``add_file``, ``add_subdirectory``,
    ## ``delete_child``, ``delete``, ``writesecurity`` or ``chown``. Such
    ## entries are not bounded by the mode bits. The entry's principal is
    ## not resolved, so an allow entry naming root itself counts as well:
    ## no directory the allowlist reaches carries one on a stock install,
    ## and a refusal names the directory. Deny entries grant nothing. An
    ## ACL that cannot be read counts as granting: only `ENOENT` from
    ## `acl_get_fd_np` means none, and an entry whose tag or rights cannot
    ## be read grants.
    let acl = c_acl_get_fd_np(fd, aclTypeExtended)
    if acl == nil:
      return osLastError() != OSErrorCode(ENOENT)
    defer: discard c_acl_free(acl)
    var entry: AclEntry
    var which = aclFirstEntry
    while c_acl_get_entry(acl, which, addr entry) == 0:
      which = aclNextEntry
      var tag: AclTag
      if c_acl_get_tag_type(entry, addr tag) != 0:
        return true                  # unreadable: assume the worst
      if cint(tag) != aclExtendedAllow:
        continue
      var perms: AclPermset
      if c_acl_get_permset(entry, addr perms) != 0:
        return true                  # unreadable: assume the worst
      for perm in [aclAddFile, aclAddSubdirectory, aclDeleteChild, aclDelete,
                   aclWriteSecurity, aclChangeOwner]:
        if c_acl_get_perm_np(perms, perm) != 0:
          return true                # set, or unreadable (-1)
    # No more entries is `EINVAL`; anything else left some unread.
    osLastError() != OSErrorCode(EINVAL)
else:
  proc hasAccessAcl*(fd: cint): bool = false
  proc aclGrantsModify*(fd: cint): bool = false

proc modeIsTrusted*(gid, mode: int; hasAcl: bool;
                    aclGrantsModify = false): bool =
  ## The part of ``dirIsTrusted`` that does not depend on the owner: not
  ## writable by others, writable by its group only when that group is
  ## root's (gid 0) and no Linux ACL widens it (with one the group bits are
  ## the mask of the named entries, so any group-write bit admits an
  ## unknown writer), and no macOS ACL entry granting a modifying right
  ## (``aclGrantsModify``). Pure.
  if (mode and 0o002) != 0 or aclGrantsModify:
    return false
  if (mode and 0o020) != 0 and (gid != 0 or hasAcl):
    return false
  true

proc dirIsTrusted*(uid, gid, mode, writerUid: int; hasAcl: bool;
                   aclGrantsModify = false): bool =
  ## Whether a directory with this owner, group, permission bits and ACL
  ## can be modified only by root or by ``writerUid`` (the process doing
  ## the write): owned by one of them, and ``modeIsTrusted``. Pure, so the
  ## rule is tested on every platform.
  (uid == 0 or uid == writerUid) and
    modeIsTrusted(gid, mode, hasAcl, aclGrantsModify)

proc untrustedDirOnPath*(dir: string; judgeFrom = "/"): string =
  ## The first directory from ``judgeFrom`` down to ``dir`` (both
  ## inclusive) that a principal other than root or this process's
  ## effective user can modify (``dirIsTrusted``), or "" when there is
  ## none. ``judgeFrom`` must be ``dir`` or one of its ancestors; the
  ## system-file driver passes the allowlist root the write is under
  ## (``/etc``, ``/usr/local/etc``). The ancestors of ``judgeFrom``
  ## belong to the operating system, so their owner is not judged (in a
  ## user namespace the host's ``/`` is owned by the overflow uid), but
  ## their mode and ACL are (``modeIsTrusted``): a world- or foreign-group-
  ## writable ``/usr/local`` would let its writers move ``/usr/local/etc``
  ## aside between this check and the write.
  ##
  ## The walk itself always starts at ``/``: each directory is opened
  ## relative to the one before it with ``O_NOFOLLOW`` and inspected
  ## through that descriptor, so a link anywhere on the way, above
  ## ``judgeFrom`` included, is ``SymlinkOnPath``, and what is judged is
  ## exactly what a later no-follow walk opens. It stops, trusted, at the
  ## first component that does not exist yet: the writer creates the rest
  ## itself.
  let writer = int(geteuid())
  let rootParts = if judgeFrom == "/": @[] else: components(judgeFrom)
  let parts = if dir == "/": @[] else: components(dir)
  let skip = rootParts.len
  if skip > parts.len or parts[0 ..< skip] != rootParts:
    raise newException(NoFollowError, judgeFrom & " is not " & dir &
      " or one of its ancestors")
  var fd = posix.open("/", O_RDONLY or oDirectory or oCloExec)
  if fd < 0:
    raiseOSError(osLastError(), "open /")
  defer: discard posix.close(fd)
  proc judge(fd: cint; shown: string; owner: bool): string =
    var st: Stat
    if fstat(fd, st) != 0:
      raiseOSError(osLastError(), "stat " & shown)
    let uid = if owner: int(st.st_uid) else: 0
    if dirIsTrusted(uid, int(st.st_gid), int(st.st_mode) and 0o7777,
                    writer, hasAccessAcl(fd), aclGrantsModify(fd)): ""
    else: shown
  result = judge(fd, "/", owner = skip == 0)
  if result.len > 0:
    return
  var cur = ""
  for i, seg in parts:
    cur.add("/" & seg)
    let next = c_openat(fd, seg.cstring,
                        O_RDONLY or oDirectory or oNoFollow or oCloExec, Mode(0))
    if next < 0:
      let err = osLastError()
      if err == OSErrorCode(ELOOP) or symlinkExists(cur):
        raiseSymlinkOnPath(cur)
      if err == OSErrorCode(ENOENT):
        return ""
      raiseOSError(err, "open directory " & cur)
    discard posix.close(fd)
    fd = next
    result = judge(fd, cur, owner = i + 1 >= skip)
    if result.len > 0:
      return

proc createDirsNoFollow*(path: string; mode = 0o755) =
  ## ``mkdir -p`` that never follows a link: each missing component is
  ## created with ``mkdirat`` relative to the descriptor of the component
  ## before it, and an existing component that is a link is refused with
  ## ``SymlinkOnPath``. Idempotent.
  var fd = posix.open("/", O_RDONLY or oDirectory or oCloExec)
  if fd < 0:
    raiseOSError(osLastError(), "open /")
  defer: discard posix.close(fd)
  var cur = ""
  for seg in components(path):
    cur.add("/" & seg)
    var next = c_openat(fd, seg.cstring,
                        O_RDONLY or oDirectory or oNoFollow or oCloExec, Mode(0))
    if next < 0:
      let err = osLastError()
      if err == OSErrorCode(ELOOP) or symlinkExists(cur):
        raiseSymlinkOnPath(cur)
      if err != OSErrorCode(ENOENT):
        raiseOSError(err, "open directory " & cur)
      if c_mkdirat(fd, seg.cstring, Mode(mode)) != 0:
        if osLastError() != OSErrorCode(EEXIST):
          raiseOSError(osLastError(), "mkdir " & cur)
      else:
        # The new directory's entry is durable only once its parent is
        # synced; a file later written inside it would otherwise survive a
        # power cut in a directory that did not.
        when not SkipsFsync:
          if fsync(fd) != 0:
            raiseOSError(osLastError(), "fsync the parent of " & cur)
      next = c_openat(fd, seg.cstring,
                      O_RDONLY or oDirectory or oNoFollow or oCloExec, Mode(0))
      if next < 0:
        let again = osLastError()
        if again == OSErrorCode(ELOOP) or symlinkExists(cur):
          raiseSymlinkOnPath(cur)
        raiseOSError(again, "open directory " & cur)
    discard posix.close(fd)
    fd = next

type
  LeafKind* = enum
    lkAbsent, lkFile, lkLink, lkDir, lkOther

proc statLeaf(dirfd: cint; leaf: string): tuple[kind: LeafKind; mode: int] =
  var st: Stat
  if c_fstatat(dirfd, leaf.cstring, st, atSymlinkNoFollow) != 0:
    return (lkAbsent, 0)
  let mode = int(st.st_mode) and 0o7777
  if S_ISLNK(st.st_mode): (lkLink, mode)
  elif S_ISDIR(st.st_mode): (lkDir, mode)
  elif S_ISREG(st.st_mode): (lkFile, mode)
  else: (lkOther, mode)

proc leafNoFollow*(path: string): tuple[kind: LeafKind; mode: int] =
  ## What the leaf of ``path`` is, observed through a no-follow walk of
  ## its directory (so a link component on the way is ``SymlinkOnPath``,
  ## never silently resolved).
  let parts = components(path)
  let dirfd = openDirNoFollow(parentDir(path))
  defer: discard posix.close(dirfd)
  statLeaf(dirfd, parts[^1])

proc tmpName(leaf: string): string =
  "." & leaf & ".repro-tmp-" & $getCurrentProcessId()

proc syncDir(dirfd: cint; what: string) =
  ## Make a rename (or unlink) in the directory behind ``dirfd`` durable.
  ## ``rename(2)`` is atomic but not durable: until the directory itself
  ## is synced, a power loss can bring back the old name even though a
  ## later write in ANOTHER directory survived. The add-on's crash record
  ## (the pending marker under ``/var/lib``) and the switch it describes
  ## (the flip under ``/etc``) live in different directories, so without
  ## this they can disagree after a power cut. See fsync(2), "Calling
  ## fsync() does not necessarily ensure that the entry in the directory
  ## containing the file has also reached disk".
  when SkipsFsync: return
  if fsync(dirfd) != 0:
    raiseOSError(osLastError(), "fsync directory of " & what)

var sysRenameat2 {.importc: "SYS_renameat2", header: "<sys/syscall.h>".}: clong
proc c_syscall(number: clong): clong {.importc: "syscall", header: "<unistd.h>", varargs.}
const RenameNoReplace = 1.clong
  ## ``RENAME_NOREPLACE`` (rename(2), "renameat2()"): fail with ``EEXIST``
  ## rather than replace an existing destination. Called through
  ## ``syscall(2)`` because the libc wrapper is missing from older glibc
  ## and from the musl the static add-on links against; ``SYS_renameat2``
  ## is defined for every Linux architecture the add-on builds for.

proc renameNoReplace*(dir, fromName, toName: string): cint =
  ## Rename ``dir/fromName`` to ``dir/toName`` unless ``toName`` exists,
  ## atomically: nothing can appear at ``toName`` between the check and the
  ## rename (``renameat2(2)`` with ``RENAME_NOREPLACE``). ``dir`` is opened
  ## without following a link on the way (``openDirNoFollow``); the names
  ## are single components. Returns 0, or the ``errno`` of the failure
  ## (``EEXIST`` when ``toName`` exists). Raises only when ``dir`` cannot be
  ## opened, or a name is not a single component.
  if '/' in fromName or '/' in toName or fromName in ["", ".", ".."] or
      toName in ["", ".", ".."]:
    raise newException(NoFollowError, "not a single path component: " &
                       fromName & " -> " & toName)
  let dirfd = openDirNoFollow(dir)
  defer: discard posix.close(dirfd)
  if c_syscall(sysRenameat2, clong(dirfd), fromName.cstring, clong(dirfd),
               toName.cstring, RenameNoReplace) != 0:
    return cint(osLastError())
  0

proc syncDirNoFollow*(dir: string) =
  ## ``fsync(2)`` the directory ``dir`` (opened without following a link):
  ## an entry created, renamed or removed in it is durable once this
  ## returns. Raises.
  let dirfd = openDirNoFollow(dir)
  defer: discard posix.close(dirfd)
  if fsync(dirfd) != 0:
    raiseOSError(osLastError(), "fsync " & dir)
proc writeTempBeside*(dirfd: cint; leaf, path, content: string; mode: int;
                     uid, gid: int; name = "";
                     afterWrite: proc () {.gcsafe.} = nil): string =
  ## ``content`` in a fresh temporary file beside ``leaf`` (in the
  ## directory open at ``dirfd``); its name (``name``, else the leaf's
  ## ``tmpName``). In this order: created ``0600`` (``O_EXCL``), written in
  ## full and synced, then given its owner and, last, its mode, and synced
  ## again. Until it is complete the file is open to its creator alone: a
  ## set-id bit root gives a file survives root's own ``write(2)``, so a
  ## file given its final mode first would sit half-written, with that
  ## mode, under its temporary name. A ``chown`` clears the set-id bits,
  ## so the mode comes after it. The owner is changed only where it
  ## differs from the new file's, so a file system that refuses every
  ## ``chown`` still takes a write that keeps it; one that cannot be given
  ## raises ``ChownError``. ``afterWrite``, when given, runs once the
  ## content is written and synced, before the owner and the mode (a test
  ## looks at the file then, or fails the write there). Removed again if
  ## anything fails.
  let tmp = if name.len > 0: name else: tmpName(leaf)
  # A leftover of a run that crashed between creating and renaming its
  # temporary file would make the exclusive create below fail forever once
  # the PID is reused. It is ours by name (the leaf's own temporary), so
  # it goes; a link at that name is unlinked, never followed. A ``name``
  # the caller chose (the exchange's) is not removed: what is left there
  # may be an object taken out of a leaf, which only a recovery that knows
  # its record may resolve, so the exclusive create below refuses instead.
  if name.len == 0:
    discard c_unlinkat(dirfd, tmp.cstring, 0)
  let fd = c_openat(dirfd, tmp.cstring,
                    O_WRONLY or O_CREAT or O_EXCL or oNoFollow or oCloExec,
                    Mode(0o600))
  if fd < 0:
    raiseOSError(osLastError(), "create " & parentDir(path) / tmp)
  var done = false
  defer:
    if not done:
      discard c_unlinkat(dirfd, tmp.cstring, 0)
  try:
    var off = 0
    while off < content.len:
      let n = posix.write(fd, unsafeAddr content[off], content.len - off)
      if n < 0:
        raiseOSError(osLastError(), "write " & path)
      off += n
    when not SkipsFsync:
      if fsync(fd) != 0:
        raiseOSError(osLastError(), "fsync " & path)
    if afterWrite != nil:
      afterWrite()
    if uid >= 0 or gid >= 0:
      var st: Stat
      if fstat(fd, st) != 0:
        raiseOSError(osLastError(), "fstat " & path)
      if (uid >= 0 and int(st.st_uid) != uid) or
          (gid >= 0 and int(st.st_gid) != gid):
        if fchown(fd, Uid(uid), Gid(gid)) != 0:
          let err = osLastError()
          var e = newException(ChownError, osErrorMsg(err) &
            "\nAdditional info: fchown " & path)
          e.errorCode = int32(err)
          raise e
    # The mode last of all (see above).
    if fchmod(fd, Mode(mode)) != 0:
      raiseOSError(osLastError(), "fchmod " & path)
    # The owner and the mode are metadata the first fsync did not cover:
    # synced too, so that after a crash the name the rename gives the file
    # does not hold it with 0600 and its creator's group.
    when not SkipsFsync:
      if fsync(fd) != 0:
        raiseOSError(osLastError(), "fsync " & path)
  except CatchableError:
    discard posix.close(fd)
    raise
  # close(2) can be the only report of a write error, so its result is
  # checked before the rename makes the file visible.
  if posix.close(fd) != 0:
    raiseOSError(osLastError(), "close " & path)
  done = true
  tmp

proc writeFileNoFollow*(path, content: string; mode: int;
                        uid = -1; gid = -1; replacingLinkTo = "") =
  ## Write ``content`` to ``path`` atomically, never through a link (see
  ## the module header). ``mode`` is the final mode; ``uid``/``gid`` set
  ## the owner when non-negative. The parent directory must exist. Raises
  ## ``SymlinkOnPath`` for a link anywhere on the path, ``OSError`` for
  ## any other failure; a failure leaves no temporary file behind.
  ## ``replacingLinkTo``: the leaf may be a symbolic link, but only one
  ## pointing at exactly this target; the file is renamed over it, so the
  ## path goes from the link to the file with no moment in which it is
  ## missing.
  let parts = components(path)
  let leaf = parts[^1]
  let dirfd = openDirNoFollow(parentDir(path))
  defer: discard posix.close(dirfd)
  # The leaf itself: a link is refused by name, before any write.
  let (kind, _) = statLeaf(dirfd, leaf)
  if kind == lkLink:
    if replacingLinkTo.len == 0:
      raiseSymlinkOnPath(path)
    var buf = newString(4096)
    let n = c_readlinkat(dirfd, leaf.cstring, buf.cstring, csize_t(buf.len))
    if n < 0:
      raiseOSError(osLastError(), "readlink " & path)
    buf.setLen(n)
    if buf != replacingLinkTo:
      raiseSymlinkOnPath(path)
  if kind == lkDir:
    raise newException(NoFollowError, path & " is a directory")
  let tmp = writeTempBeside(dirfd, leaf, path, content, mode, uid, gid)
  var committed = false
  defer:
    if not committed:
      discard c_unlinkat(dirfd, tmp.cstring, 0)
  if c_renameat(dirfd, tmp.cstring, dirfd, leaf.cstring) != 0:
    raiseOSError(osLastError(), "rename " & tmp & " -> " & path)
  committed = true
  syncDir(dirfd, path)

when defined(linux) or defined(macosx):
  type LinkNoLongerThere* = object of NoFollowError
    ## ``replaceLinkWithFileNoFollow``: the leaf was not exactly the link.

  when defined(linux):
    # renameat2(2) is called through syscall(2), not a libc wrapper: musl,
    # which the add-on's static build links, has no ``renameat2`` wrapper
    # and its ``<linux/fs.h>``-free sysroot has no ``RENAME_EXCHANGE``.
    # ``SYS_renameat2`` comes from ``<sys/syscall.h>`` on glibc and musl
    # alike. The flag value is the kernel ABI's
    # (include/uapi/linux/fs.h: ``#define RENAME_EXCHANGE (1 << 1)``,
    # https://man7.org/linux/man-pages/man2/rename.2.html).
    # (``sysRenameat2`` and ``c_syscall`` are declared above, for
    # ``renameNoReplace``.)
    const renameExchange = cuint(2)
    proc exchangeAt(olddirfd: cint; oldpath: cstring; newdirfd: cint;
                    newpath: cstring): cint =
      ## Atomically swap the two names (renameat2 ``RENAME_EXCHANGE``).
      cint(c_syscall(sysRenameat2, clong(olddirfd), oldpath, clong(newdirfd),
                     newpath, clong(renameExchange)))
  else:
    # Darwin's equivalent: renameatx_np(2) with ``RENAME_SWAP``. Compiled
    # (``nim check --os:macosx``) but not measured: the add-on that uses
    # it runs on Linux hosts only.
    # (<sys/stdio.h>: ``#define RENAME_SWAP 0x00000002``; see
    # https://github.com/apple-oss-distributions/xnu/blob/main/bsd/sys/stdio.h).
    const renameSwap = cuint(2)
    proc c_renameatx_np(fromfd: cint; src: cstring; tofd: cint;
                        dst: cstring; flags: cuint): cint
      {.importc: "renameatx_np", header: "<stdio.h>".}
    proc exchangeAt(olddirfd: cint; oldpath: cstring; newdirfd: cint;
                    newpath: cstring): cint =
      ## Atomically swap the two names (renameatx_np ``RENAME_SWAP``).
      c_renameatx_np(olddirfd, oldpath, newdirfd, newpath, renameSwap)

  proc exchangeTempName*(leaf: string): string =
    ## The name ``replaceLinkWithFileNoFollow`` stages its file under beside
    ## ``leaf``, and under which, after the exchange, what it took out of
    ## the leaf sits until it is checked. Deliberately not the no-follow
    ## writer's ``.repro-tmp-`` name: a recovery removes those by pattern,
    ## and this one can hold an object that is not ours.
    "." & leaf & ".repro-xchg-" & $getCurrentProcessId()

  proc exchangeTempPath*(path: string): string =
    ## ``exchangeTempName`` of ``path``'s leaf, as a full path.
    parentDir(path) / exchangeTempName(extractFilename(path))

  proc exchangeLeavesNoFollow*(a, b: string) =
    ## Atomically swap the objects at ``a`` and ``b``, two names in the
    ## same directory (neither followed: only the directory entries move),
    ## and make it durable. Raises ``OSError`` when the swap fails.
    if parentDir(a) != parentDir(b):
      raise newException(NoFollowError, a & " and " & b &
        " are not in one directory")
    let dirfd = openDirNoFollow(parentDir(a))
    defer: discard posix.close(dirfd)
    let la = extractFilename(a)
    let lb = extractFilename(b)
    if exchangeAt(dirfd, la.cstring, dirfd, lb.cstring) != 0:
      raiseOSError(osLastError(), "exchange " & a & " <-> " & b)
    syncDir(dirfd, a)

  proc replaceLinkWithFileNoFollow*(path, content: string; mode: int;
                                    uid = -1; gid = -1; linkTarget: string;
                                    beforePutBack: proc(taken: string) {.closure.} = nil) =
    ## Replace ``path`` -- which must be a symbolic link to exactly
    ## ``linkTarget`` -- with a regular file holding ``content``, atomically
    ## and without overwriting anything else. The file is written under a
    ## temporary name, then exchanged with the leaf in one atomic swap
    ## (``exchangeAt``: Linux ``renameat2(RENAME_EXCHANGE)``, rename(2);
    ## Darwin ``renameatx_np(RENAME_SWAP)``); what the exchange took out
    ## of the leaf is then checked: the expected link is removed, anything
    ## else (a file a migration's ``sed -i`` renamed into place a moment
    ## before) is exchanged back, untouched, and ``LinkNoLongerThere`` is
    ## raised. There is no window in which a check and the write disagree,
    ## and the path is never missing. The file is staged under
    ## ``exchangeTempPath(path)``, so an object taken out of the leaf never
    ## sits under a name a recovery removes by pattern; ``beforePutBack``,
    ## when given, is called with that path while it still holds what the
    ## exchange took out, before it is put back (the add-on records it
    ## there, so a reset at any point leaves a record a recovery can act
    ## on).
    let parts = components(path)
    let leaf = parts[^1]
    let dirfd = openDirNoFollow(parentDir(path))
    defer: discard posix.close(dirfd)
    let (kind, _) = statLeaf(dirfd, leaf)
    if kind != lkLink:
      raise newException(LinkNoLongerThere, path & " is not a symbolic link")
    let tmp = writeTempBeside(dirfd, leaf, path, content, mode, uid, gid,
                              exchangeTempName(leaf))
    var exchanged = false
    defer:
      if not exchanged:
        discard c_unlinkat(dirfd, tmp.cstring, 0)
    if exchangeAt(dirfd, tmp.cstring, dirfd, leaf.cstring) != 0:
      raiseOSError(osLastError(), "exchange " & tmp & " <-> " & path)
    exchanged = true
    # ``tmp`` now names what was at the leaf.
    var buf = newString(4096)
    let n = c_readlinkat(dirfd, tmp.cstring, buf.cstring, csize_t(buf.len))
    if n >= 0: buf.setLen(n)
    if n < 0 or buf != linkTarget:
      # Not the add-on's link: put it back where it was, and drop our file.
      syncDir(dirfd, path)
      if beforePutBack != nil:
        beforePutBack(parentDir(path) / tmp)
      if exchangeAt(dirfd, tmp.cstring, dirfd, leaf.cstring) != 0:
        raiseOSError(osLastError(), "exchange back " & tmp & " <-> " & path &
          " (the leaf's previous object is at " & tmp & ")")
      discard c_unlinkat(dirfd, tmp.cstring, 0)
      syncDir(dirfd, path)
      raise newException(LinkNoLongerThere, path &
        " was no longer the link to " & linkTarget & "; left as it was")
    discard c_unlinkat(dirfd, tmp.cstring, 0)
    syncDir(dirfd, path)

proc replaceWithLinkNoFollow*(path, target: string) =
  ## Make ``path`` a symbolic link to ``target`` atomically: the link is
  ## created under a temporary name relative to the parent directory's
  ## descriptor and renamed over the leaf, so the leaf changes from its
  ## old inode (a file, an older link, nothing) to the new link in one
  ## ``rename``. A link component on the way is ``SymlinkOnPath``. This
  ## is the add-on's link materialisation and its ``/etc/repro/static``
  ## flip (ReproOS Add-On Mode §7.2 steps 3 and 4).
  let parts = components(path)
  let leaf = parts[^1]
  let dirfd = openDirNoFollow(parentDir(path))
  defer: discard posix.close(dirfd)
  let (kind, _) = statLeaf(dirfd, leaf)
  if kind == lkDir:
    raise newException(NoFollowError, path & " is a directory")
  let tmp = tmpName(leaf)
  discard c_unlinkat(dirfd, tmp.cstring, 0)   # a leftover of a crashed run
  if c_symlinkat(target.cstring, dirfd, tmp.cstring) != 0:
    raiseOSError(osLastError(), "symlink " & parentDir(path) / tmp)
  if c_renameat(dirfd, tmp.cstring, dirfd, leaf.cstring) != 0:
    let err = osLastError()
    discard c_unlinkat(dirfd, tmp.cstring, 0)
    raiseOSError(err, "rename " & tmp & " -> " & path)
  syncDir(dirfd, path)

proc removeLeafNoFollow*(path: string): bool =
  ## Remove the file or link at ``path`` (a dangling link included)
  ## without following anything; false when there was nothing. A
  ## directory leaf is refused (``NoFollowError``): the caller removes
  ## directories deliberately, with ``removeEmptyDirNoFollow``.
  let parts = components(path)
  let leaf = parts[^1]
  let dirfd = openDirNoFollow(parentDir(path))
  defer: discard posix.close(dirfd)
  let (kind, _) = statLeaf(dirfd, leaf)
  case kind
  of lkAbsent: return false
  of lkDir: raise newException(NoFollowError, path & " is a directory")
  else: discard
  if c_unlinkat(dirfd, leaf.cstring, 0) != 0:
    if osLastError() == OSErrorCode(ENOENT): return false
    raiseOSError(osLastError(), "unlink " & path)
  # The removal of the add-on's pending marker is the switch's last act;
  # it must not come back after a power cut.
  syncDir(dirfd, path)
  true

type
  LinkRemoval* = enum
    lrRemoved      ## the link was there, pointing at ``target``: removed
    lrAbsent       ## nothing was there
    lrDifferent    ## something else is there (a file, a directory, a link
                   ## elsewhere): left untouched

proc removeLinkIfTarget*(path, target: string): LinkRemoval =
  ## Unlink the symbolic link at ``path`` only while it still points at
  ## ``target``, relative to its parent's descriptor and without following
  ## anything on the way. Anything else at the path is someone else's and
  ## is left exactly as it is. Raises on any other failure.
  let parts = components(path)
  let leaf = parts[^1]
  let dirfd = openDirNoFollow(parentDir(path))
  defer: discard posix.close(dirfd)
  let (kind, _) = statLeaf(dirfd, leaf)
  case kind
  of lkAbsent: return lrAbsent
  of lkLink: discard
  else: return lrDifferent
  var buf = newString(4096)
  let n = c_readlinkat(dirfd, leaf.cstring, buf.cstring, csize_t(buf.len))
  if n < 0:
    if osLastError() == OSErrorCode(ENOENT): return lrAbsent
    raiseOSError(osLastError(), "readlink " & path)
  buf.setLen(n)
  if buf != target:
    return lrDifferent
  if c_unlinkat(dirfd, leaf.cstring, 0) != 0:
    if osLastError() == OSErrorCode(ENOENT): return lrAbsent
    raiseOSError(osLastError(), "unlink " & path)
  lrRemoved

proc removeEmptyDirNoFollow*(path: string): bool =
  ## ``rmdir`` the leaf of ``path`` without following a link on the way;
  ## false when it is absent or not empty.
  let parts = components(path)
  let leaf = parts[^1]
  let dirfd = openDirNoFollow(parentDir(path))
  defer: discard posix.close(dirfd)
  let (kind, _) = statLeaf(dirfd, leaf)
  if kind != lkDir: return false
  if c_unlinkat(dirfd, leaf.cstring, atRemoveDir) != 0:
    let err = osLastError()
    if err == OSErrorCode(ENOTEMPTY) or err == OSErrorCode(EEXIST) or
        err == OSErrorCode(ENOENT):
      return false
    raiseOSError(err, "rmdir " & path)
  true

proc readLinkNoFollow*(path: string): string =
  ## The target of the link at ``path``, read relative to its parent's
  ## descriptor; "" when the leaf is not a link.
  let parts = components(path)
  let leaf = parts[^1]
  let dirfd = openDirNoFollow(parentDir(path))
  defer: discard posix.close(dirfd)
  var buf = newString(4096)
  let n = c_readlinkat(dirfd, leaf.cstring, buf.cstring, csize_t(buf.len))
  if n < 0:
    return ""
  buf.setLen(n)
  buf
