## The Omarchy post-update hook as a ledger object (spec ReproOS-Add-On-Mode
## §4.3.2; threat model T48-T50, G45; milestone AR6).
##
## Generation 0 of an Omarchy base carries
## ``~<omarchyAccount>/.config/omarchy/hooks/post-update.d/90-repro-addon``
## (``generation0.omarchyHookScript``). It is the one ledger object outside
## ``/etc`` and the add-on's own roots, and the directory it lives in is
## the account's: any process running as the account can rename, replace or
## link anything there. So root never reaches it by path. Every routine
## here walks from ``/`` one component at a time with ``openat(2)`` and
## ``O_NOFOLLOW`` (a link anywhere on the way fails with ``ELOOP``) and,
## for every component *below the home directory*, checks the inode it
## opened: owned by the account or by root, and writable by nobody else
## (no group or other write bit). A component that fails either check
## refuses the write, the removal or the observation -- nothing outside the
## home is ever written or removed through a link the account planted.
##
## - ``writeOmarchyHook`` (bootstrap): creates ``post-update.d`` when it is
##   missing -- owned by the account, mode 0755, because Omarchy's own
##   ``omarchy-hook-install`` (run by migrations as the account) must still
##   be able to add hooks there -- and writes the hook as root, mode 0644,
##   to an unnamed inode (``O_TMPFILE``) published with ``linkat(2)``, which
##   never replaces an existing name. It returns the ledger entries: the hook and,
##   when it created it, the directory.
## - ``removeOmarchyHook`` (uninstall): removes the hook only when the leaf
##   is still the add-on's regular file (root-owned, the ledger's digest),
##   and the directory only when the add-on created it and it is empty.
##   Anything else is left in place and reported: a link the account put at
##   the hook's path is the account's, never "the add-on's object, gone".
## - ``observeOmarchyHook`` (verify, the re-assert unit, every plan): ""
##   when the object is as the ledger records it, else what differs.
##
## The account owns the directory, so it can still delete or replace the
## hook. That is drift the next plan and the re-assert unit report, not a
## control (spec §4.3.2; threat model T49, accepted in deviation D7).
##
## Three falsifying mutations, one per routine, so each control of
## ``e2e_omarchy_addon_hook_uninstall`` has its own: ``omarchy-hook-writer-
## follows-links`` (the writer by path, following links),
## ``omarchy-hook-remover-follows-links`` (the remover by path) and
## ``omarchy-hook-preflight-skips-walk`` (the preflight's read-only walk
## answers "" without walking).

import std/[os, posix, sequtils, strutils]

import repro_elevation/nofollow_write

import ./fingerprint
import ./generation0
import ./mutations

const
  OmarchyHookDirRel* = ".config/omarchy/hooks/post-update.d"
  OmarchyHookFileMode* = 0o644
  OmarchyHookDirMode* = 0o755
  KindFile* = "file"
  KindDir* = "dir"

type
  OmarchyHookError* = object of CatchableError
    ## The writer, the remover or the observer refused: ``component`` is the
    ## path that failed a check ("" when the failure is not a component's).
    component*: string

  OmarchyHookObject* = object
    ## One ledger object of the hook (``ledger.lcOmarchyHook``; the ledger
    ## converts): the hook file, or the ``post-update.d`` the add-on
    ## created. Kept apart from ``LedgerEntry`` so the ledger can call the
    ## observer without an import cycle.
    path*: string
    account*: string      ## the ledger entry's ``unit``
    kindHint*: string     ## ``file`` | ``dir``
    sha256*: string       ## ``file`` only
    mode*: string         ## four octal digits
    owner*: string        ## ``uid:gid``

  OmarchyHookTarget* = object
    account*: string
    uid*, gid*: int
    home*: string
    dir*: string          ## ``<home>/.config/omarchy/hooks/post-update.d``
    path*: string         ## the hook itself
    fileUid*, fileGid*: int
      ## The hook file's owner: root (``omarchyHookTarget``). Only the
      ## hermetic test, which cannot chown to root, sets its own.

var
  oDirectory {.importc: "O_DIRECTORY", header: "<fcntl.h>".}: cint
  oNoFollow {.importc: "O_NOFOLLOW", header: "<fcntl.h>".}: cint
  oCloExec {.importc: "O_CLOEXEC", header: "<fcntl.h>".}: cint
  atSymlinkNoFollow {.importc: "AT_SYMLINK_NOFOLLOW", header: "<fcntl.h>".}: cint
  atRemoveDir {.importc: "AT_REMOVEDIR", header: "<fcntl.h>".}: cint
  atSymlinkFollow {.importc: "AT_SYMLINK_FOLLOW", header: "<fcntl.h>".}: cint
  oTmpFile {.importc: "O_TMPFILE", header: "<fcntl.h>".}: cint
  atFdCwd {.importc: "AT_FDCWD", header: "<fcntl.h>".}: cint

proc c_openat(dirfd: cint; path: cstring; flags: cint; mode: Mode): cint
  {.importc: "openat", header: "<fcntl.h>", varargs.}
proc c_fstatat(dirfd: cint; path: cstring; st: var Stat; flags: cint): cint
  {.importc: "fstatat", header: "<sys/stat.h>".}
proc c_unlinkat(dirfd: cint; path: cstring; flags: cint): cint
  {.importc: "unlinkat", header: "<unistd.h>".}
proc c_mkdirat(dirfd: cint; path: cstring; mode: Mode): cint
  {.importc: "mkdirat", header: "<sys/stat.h>".}
proc c_linkat(olddirfd: cint; oldpath: cstring; newdirfd: cint;
              newpath: cstring; flags: cint): cint
  {.importc: "linkat", header: "<unistd.h>".}

proc c_dup(fd: cint): cint {.importc: "dup", header: "<unistd.h>".}
proc c_fdopendir(fd: cint): ptr DIR {.importc: "fdopendir", header: "<dirent.h>".}

proc dirIsEmpty(fd: cint): bool =
  ## Whether the directory open at ``fd`` holds nothing but ``.`` and
  ## ``..``, read through a duplicate of the descriptor (``fdopendir``
  ## takes ownership of the one it is given). Not from the link count:
  ## btrfs reports 1 for every directory, empty or not.
  let d2 = c_dup(fd)
  if d2 < 0: return false
  let d = c_fdopendir(d2)
  if d == nil:
    discard posix.close(d2)
    return false
  defer: discard closedir(d)
  while true:
    let ent = readdir(d)
    if ent == nil: break
    let name = $cast[cstring](addr ent.d_name)
    if name != "." and name != "..": return false
  true

proc refuse(component, why: string) {.noreturn.} =
  var e = newException(OmarchyHookError, why)
  e.component = component
  raise e

proc omarchyHookTarget*(account: string): OmarchyHookTarget =
  ## The hook's place for ``account``, from the password database (never
  ## from ``$HOME``: spec §4.3.2). Raises ``OmarchyHookError`` for an
  ## unknown account or one with no absolute home.
  let pw = getpwnam(account.cstring)
  if pw == nil:
    refuse("", "omarchyAccount " & account & " is not in the password database")
  let home = ($pw.pw_dir).strip(leading = false, chars = {'/'})
  if home.len == 0 or not ($pw.pw_dir).isAbsolute:
    refuse("", "omarchyAccount " & account & " has no absolute home " &
      "directory ('" & $pw.pw_dir & "')")
  OmarchyHookTarget(account: account, uid: int(pw.pw_uid),
    gid: int(pw.pw_gid), home: home, dir: home & "/" & OmarchyHookDirRel,
    path: omarchyHookPath(home))

proc targetFor*(e: OmarchyHookObject): OmarchyHookTarget =
  ## The target a ledger entry was written for: its path and its account
  ## (``unit``), the account's uid read again from the password database
  ## (an account renumbered since is then still checked against its owner).
  ## A missing account leaves uid -1: only root-owned components pass.
  let pw = getpwnam(e.account.cstring)
  result.account = e.account
  result.uid = if pw == nil: -1 else: int(pw.pw_uid)
  result.gid = if pw == nil: -1 else: int(pw.pw_gid)
  if e.kindHint == KindDir:
    result.dir = e.path
    result.home = e.path[0 ..< max(0, e.path.len - OmarchyHookDirRel.len - 1)]
  else:
    result.path = e.path
    result.dir = parentDir(e.path)
    result.home = result.dir[0 ..< max(0, result.dir.len -
                                       OmarchyHookDirRel.len - 1)]

proc modeOf(st: Stat): int = int(st.st_mode) and 0o7777

proc ownerOk(st: Stat; t: OmarchyHookTarget): bool =
  ## Owned by the account or root, and writable by no one else.
  (int(st.st_uid) == 0 or (t.uid >= 0 and int(st.st_uid) == t.uid)) and
    (modeOf(st) and 0o022) == 0

proc walkDir(t: OmarchyHookTarget; createLast: bool;
             created: var bool): cint =
  ## A descriptor for ``t.dir``, opened from ``/`` one component at a time
  ## with ``O_NOFOLLOW``; each component below ``t.home`` is checked
  ## (``ownerOk``). With ``createLast``, a missing ``post-update.d`` -- and
  ## only it -- is created, owned by the account, mode 0755. Raises
  ## ``OmarchyHookError`` naming the component; ``ENOENT`` on another
  ## component is an ``OSError`` the caller reports.
  created = false
  let homeDepth = components(t.home).len
  let parts = components(t.dir)
  var fd = posix.open("/", O_RDONLY or oDirectory or oCloExec)
  if fd < 0: raiseOSError(osLastError(), "open /")
  var cur = ""
  for i, seg in parts:
    cur.add("/" & seg)
    var next = c_openat(fd, seg.cstring,
                        O_RDONLY or oDirectory or oNoFollow or oCloExec, Mode(0))
    if next < 0 and errno == ENOENT and createLast and i == parts.high:
      if c_mkdirat(fd, seg.cstring, Mode(OmarchyHookDirMode)) != 0:
        let err = osLastError()
        discard posix.close(fd)
        raiseOSError(err, "mkdir " & cur)
      created = true
      # Owned by the account: the directory is Omarchy's to add hooks to.
      # Chowned through a descriptor, never by name: the parent is the
      # account's, so between ``mkdirat`` and a chown by name the account
      # could put another inode there -- a hard link to a root-owned file,
      # which ``AT_SYMLINK_NOFOLLOW`` does not stop -- and root would hand
      # it over. The descriptor is opened with ``O_NOFOLLOW`` and checked
      # to be a directory this process owns (the one ``mkdirat`` made)
      # before ``fchown``.
      next = c_openat(fd, seg.cstring,
                      O_RDONLY or oDirectory or oNoFollow or oCloExec, Mode(0))
      if next >= 0:
        # The directory ``mkdirat`` made: a directory, this process's, and
        # empty -- anything else at the name is the account's doing since,
        # and is refused untouched. (The account cannot put a directory of
        # root's there: moving a directory needs write permission on it.)
        var cst: Stat
        var why = ""
        if fstat(next, cst) != 0:
          why = "fstat: " & osErrorMsg(osLastError())
        elif not S_ISDIR(cst.st_mode) or cst.st_uid != geteuid() or
            not dirIsEmpty(next):
          why = "not the empty directory it made"
        if why.len > 0:
          discard posix.close(next)
          discard posix.close(fd)
          refuse(cur, cur & " changed under the writer after it was " &
            "created (" & why & "); nothing was written")
        # Owner and mode set through the descriptor: the mode ``mkdirat``
        # applied is the umask's (an operator's 077 made it 0700), and the
        # ledger records 0755, which Omarchy's own hook installer needs.
        if fchown(next, Uid(t.uid), Gid(t.gid)) != 0 or
            fchmod(next, Mode(OmarchyHookDirMode)) != 0:
          let err = osLastError()
          discard posix.close(next)
          discard c_unlinkat(fd, seg.cstring, atRemoveDir)
          discard posix.close(fd)
          raiseOSError(err, "chown or chmod " & cur)
    if next < 0:
      let err = osLastError()
      var st: Stat
      let isLink = c_fstatat(fd, seg.cstring, st, atSymlinkNoFollow) == 0 and
                   S_ISLNK(st.st_mode)
      discard posix.close(fd)
      if err == OSErrorCode(ELOOP) or isLink:
        refuse(cur, cur & " is a symbolic link; the Omarchy hook is never " &
          "written, removed or read through one (spec §4.3.2)")
      if err == OSErrorCode(ENOTDIR):
        refuse(cur, cur & " is not a directory")
      raiseOSError(err, "open directory " & cur)
    discard posix.close(fd)
    fd = next
    if i >= homeDepth:
      var st: Stat
      if fstat(fd, st) != 0:
        let err = osLastError()
        discard posix.close(fd)
        raiseOSError(err, "fstat " & cur)
      if not ownerOk(st, t):
        discard posix.close(fd)
        refuse(cur, cur & " is owned by uid " & $st.st_uid & " with mode " &
          toOct(modeOf(st), 4) & "; every directory below the home of " &
          t.account & " must be owned by that account or root and writable " &
          "by no one else (spec §4.3.2)")
  fd

proc readLeaf(dirfd: cint; leaf: string): tuple[st: Stat; bytes: string] =
  ## The leaf's ``lstat`` and, for a regular file, its bytes (opened with
  ## ``O_NOFOLLOW``). Raises ``OSError`` (ENOENT when absent).
  if c_fstatat(dirfd, leaf.cstring, result.st, atSymlinkNoFollow) != 0:
    raiseOSError(osLastError(), "stat " & leaf)
  if not S_ISREG(result.st.st_mode): return
  let fd = c_openat(dirfd, leaf.cstring, O_RDONLY or oNoFollow or oCloExec,
                    Mode(0))
  if fd < 0: raiseOSError(osLastError(), "open " & leaf)
  defer: discard posix.close(fd)
  var buf = newString(65536)
  while true:
    let n = posix.read(fd, addr buf[0], buf.len)
    if n < 0: raiseOSError(osLastError(), "read " & leaf)
    if n == 0: break
    result.bytes.add(buf[0 ..< n])

proc writeByPath(t: OmarchyHookTarget; content: string): seq[OmarchyHookObject] =
  ## FALSIFYING MUTATION (``omarchy-hook-writer-follows-links``): the
  ## naive writer, by path, following every link, with no owner check.
  var created = false
  if not dirExists(t.dir):
    createDir(t.dir)
    # The same mode and owner as the real writer gives it (0755 whatever
    # the umask): the mutation differs from it only in following links,
    # so every check that does not plant a link stays green.
    discard posix.chmod(t.dir.cstring, Mode(OmarchyHookDirMode))
    discard posix.chown(t.dir.cstring, Uid(t.uid), Gid(t.gid))
    created = true
  writeFile(t.path, content)
  setFilePermissions(t.path, {fpUserRead, fpUserWrite, fpGroupRead,
                              fpOthersRead})
  if created:
    result.add(OmarchyHookObject(path: t.dir, account: t.account,
      kindHint: KindDir, mode: toOct(OmarchyHookDirMode, 4),
      owner: $t.uid & ":" & $t.gid))
  result.add(OmarchyHookObject(path: t.path, account: t.account,
    kindHint: KindFile, sha256: sha256Hex(content),
    mode: toOct(OmarchyHookFileMode, 4),
    owner: $t.fileUid & ":" & $t.fileGid))

proc removeCreatedDir(t: OmarchyHookTarget): tuple[removed: bool; left: string]

proc writeOmarchyHook*(t: OmarchyHookTarget; content: string): seq[OmarchyHookObject] =
  ## Write the hook (bootstrap; spec §4.3.2): ``post-update.d`` created
  ## when missing, the hook root-owned 0644, never over an existing name.
  ## Returns the ledger objects, the directory's first. Raises
  ## ``OmarchyHookError`` (a link, an owner) or ``OSError``; a failure
  ## leaves no temporary file, and a directory it created is removed again.
  when mutated("omarchy-hook-writer-follows-links"):
    return writeByPath(t, content)
  var created = false
  let dirfd = walkDir(t, createLast = true, created)
  defer: discard posix.close(dirfd)
  let leaf = extractFilename(t.path)
  var done = false
  defer:
    if not done and created:
      # Put the account's tree back as it was: the directory this call
      # created goes again (removed by name from its checked parent, only
      # while empty).
      discard removeCreatedDir(t)
  # The bytes go to an unnamed inode (``O_TMPFILE``, open(2)) that is given
  # its name only once it is complete, root-owned and 0644: there is never a
  # temporary name in the account's directory that the account could rename
  # its own file over before the publish. ``linkat`` never replaces a name,
  # so one the account put at the hook's path meanwhile (a link, a file)
  # makes it fail with EEXIST instead of being overwritten. A filesystem
  # without ``O_TMPFILE`` refuses the write (every root filesystem the
  # supported matrix names has it).
  let fd = c_openat(dirfd, ".", O_WRONLY or oTmpFile or oCloExec,
                    Mode(OmarchyHookFileMode))
  if fd < 0: raiseOSError(osLastError(), "create an unnamed file in " & t.dir)
  try:
    var off = 0
    while off < content.len:
      let n = posix.write(fd, unsafeAddr content[off], content.len - off)
      if n < 0: raiseOSError(osLastError(), "write " & t.path)
      off += n
    if fchmod(fd, Mode(OmarchyHookFileMode)) != 0:
      raiseOSError(osLastError(), "fchmod " & t.path)
    if fchown(fd, Uid(t.fileUid), Gid(t.fileGid)) != 0:
      raiseOSError(osLastError(), "fchown " & t.path)
    if fsync(fd) != 0: raiseOSError(osLastError(), "fsync " & t.path)
    # Named through the descriptor's /proc link with AT_SYMLINK_FOLLOW,
    # which links the open inode itself (linkat(2)); AT_EMPTY_PATH would
    # need CAP_DAC_READ_SEARCH.
    let procPath = "/proc/self/fd/" & $fd
    if c_linkat(atFdCwd, procPath.cstring, dirfd, leaf.cstring,
                atSymlinkFollow) != 0:
      let err = osLastError()
      if err == OSErrorCode(EEXIST):
        refuse(t.path, t.path & " already exists; generation 0 writes the " &
          "Omarchy hook only where nothing is")
      raiseOSError(err, "link " & t.path)
  finally:
    discard posix.close(fd)
  # The hook is published: from here it is in the ledger whatever happens,
  # so a failed directory sync is not raised, which would leave it behind
  # unrecorded. Its cost: a crash before the entry reaches the disk can
  # lose the hook's name, which verify and the re-assert unit then report
  # as hook drift ("missing").
  discard fsync(dirfd)
  done = true
  if created:
    result.add(OmarchyHookObject(path: t.dir, account: t.account,
      kindHint: KindDir, mode: toOct(OmarchyHookDirMode, 4),
      owner: $t.uid & ":" & $t.gid))
  result.add(OmarchyHookObject(path: t.path, account: t.account,
    kindHint: KindFile, sha256: sha256Hex(content),
    mode: toOct(OmarchyHookFileMode, 4),
    owner: $t.fileUid & ":" & $t.fileGid))

proc observeOmarchyHook*(e: OmarchyHookObject): string =
  ## "" when the ledger's object is as recorded, else the difference
  ## (verify, the re-assert unit, uninstall's check). Never follows a link
  ## and never raises.
  let t = targetFor(e)
  var created = false
  var dirfd: cint = -1
  try:
    dirfd = walkDir(t, createLast = false, created)
  except OmarchyHookError as ex:
    return ex.msg
  except OSError as ex:
    if ex.errorCode == int32(ENOENT): return "missing"
    return ex.msg
  defer: discard posix.close(dirfd)
  if e.kindHint == KindDir:
    # The walk opened it as a directory, without following a link, and
    # checked its owner class; the ledger records its exact mode and owner.
    var dst: Stat
    if fstat(dirfd, dst) != 0: return "fstat " & t.dir & ": " & osErrorMsg(osLastError())
    let downer = $dst.st_uid & ":" & $dst.st_gid
    if downer != e.owner or toOct(modeOf(dst), 4) != e.mode:
      return "owner or mode changed (" & downer & " " & toOct(modeOf(dst), 4) &
             ", ledger " & e.owner & " " & e.mode & ")"
    return ""
  var leaf: tuple[st: Stat; bytes: string]
  try:
    leaf = readLeaf(dirfd, extractFilename(t.path))
  except OSError as ex:
    if ex.errorCode == int32(ENOENT): return "missing"
    return ex.msg
  if S_ISLNK(leaf.st.st_mode):
    return "replaced by a symbolic link (ledger: a regular file)"
  if not S_ISREG(leaf.st.st_mode):
    return "replaced by something that is not a regular file"
  let digest = sha256Hex(leaf.bytes)
  if digest != e.sha256:
    return "content changed (sha256 " & digest[0 ..< 12] & ", ledger " &
           e.sha256[0 ..< min(12, e.sha256.len)] & ")"
  let owner = $leaf.st.st_uid & ":" & $leaf.st.st_gid
  if owner != e.owner or toOct(modeOf(leaf.st), 4) != e.mode:
    return "owner or mode changed (" & owner & " " & toOct(modeOf(leaf.st), 4) &
           ", ledger " & e.owner & " " & e.mode & ")"
  ""

proc removeByPath(e: OmarchyHookObject): tuple[removed: bool; left: string] =
  ## FALSIFYING MUTATION (``omarchy-hook-remover-follows-links``): the naive
  ## remover, by path, following every link.
  if e.kindHint == KindDir:
    try:
      removeDir(e.path)
      return (true, "")
    except OSError as ex: return (false, ex.msg)
  try:
    removeFile(e.path)
    (true, "")
  except OSError as ex: (false, ex.msg)

proc removeOmarchyHook*(e: OmarchyHookObject): tuple[removed: bool; left: string] =
  ## Remove one ledger entry of the hook (uninstall). ``removed``: the
  ## add-on's object is gone (or was already). ``left``: why it was left in
  ## place -- a link, an owner, a file that is no longer the add-on's, a
  ## directory that is not empty. Never follows a link, never raises.
  when mutated("omarchy-hook-remover-follows-links"):
    return removeByPath(e)
  let t = targetFor(e)
  var created = false
  if e.kindHint == KindDir:
    return removeCreatedDir(t)
  let d = observeOmarchyHook(e)
  if d == "missing": return (true, "")
  if d.len > 0:
    return (false, d & "; left in place (it is not the add-on's object " &
      "now)")
  var dirfd: cint = -1
  try:
    dirfd = walkDir(t, createLast = false, created)
  except CatchableError as ex:
    return (false, ex.msg)
  defer: discard posix.close(dirfd)
  if c_unlinkat(dirfd, extractFilename(t.path).cstring, 0) != 0:
    if errno == ENOENT: return (true, "")
    return (false, "unlink " & t.path & ": " & $strerror(errno))
  discard fsync(dirfd)
  (true, "")

proc removeCreatedDir(t: OmarchyHookTarget): tuple[removed: bool; left: string] =
  ## Remove ``t.dir`` -- a ``post-update.d`` the add-on created -- by name
  ## from its parent, opened through the checked walk, and only while it is
  ## empty (``rmdir`` fails with ENOTEMPTY otherwise). Never raises.
  var created = false
  var parent = t
  parent.dir = parentDir(t.dir)
  var pfd: cint = -1
  try:
    pfd = walkDir(parent, createLast = false, created)
  except OmarchyHookError as ex:
    return (false, ex.msg)
  except OSError as ex:
    if ex.errorCode == int32(ENOENT): return (true, "")
    return (false, ex.msg)
  defer: discard posix.close(pfd)
  var st: Stat
  let leaf = extractFilename(t.dir)
  if c_fstatat(pfd, leaf.cstring, st, atSymlinkNoFollow) != 0:
    if errno == ENOENT: return (true, "")
    return (false, "stat " & t.dir & ": " & $strerror(errno))
  if not S_ISDIR(st.st_mode):
    return (false, t.dir & " is no longer a directory; left in place")
  if c_unlinkat(pfd, leaf.cstring, atRemoveDir) != 0:
    let err = errno
    if err == ENOTEMPTY or err == EEXIST:
      return (false, t.dir & " is not empty (the account's own hooks); " &
        "left in place")
    return (false, "rmdir " & t.dir & ": " & $strerror(err))
  discard fsync(pfd)
  (true, "")

type
  StatFs {.importc: "struct statfs", header: "<sys/vfs.h>".} = object
    f_type: clong
proc c_fstatfs(fd: cint; buf: var StatFs): cint
  {.importc: "fstatfs", header: "<sys/vfs.h>".}

const TmpFileCapableFs* = [
  (0xEF53'u32, "ext2/3/4"), (0x9123683E'u32, "btrfs"),
  (0x58465342'u32, "xfs"), (0x01021994'u32, "tmpfs"),
  (0xF2F52010'u32, "f2fs"), (0x2FC12FC1'u32, "zfs"),
  (0xCA451A4E'u32, "bcachefs")]
  ## Filesystems (``statfs(2)`` ``f_type``, from linux/magic.h) whose
  ## ``O_TMPFILE`` support the writer relies on (open(2), O_TMPFILE: "first
  ## supported on ext2, ext3, ext4, UDF, Minix, and tmpfs", later btrfs,
  ## xfs, f2fs; OpenZFS from 0.8; bcachefs). A home elsewhere (NFS,
  ## ecryptfs, a FUSE filesystem) is refused at preflight rather than
  ## failing bootstrap at the hook's write, after its earlier steps.

proc tmpFileCapable*(magic: uint32): bool =
  for (m, _) in TmpFileCapableFs:
    if m == magic: return true
  false

proc tmpFileProblem(dirfd: cint; dir: string): string =
  ## "" when the filesystem of ``dir`` is one the writer's ``O_TMPFILE``
  ## works on (``TmpFileCapableFs``), else why not. Decided from
  ## ``fstatfs`` alone: the preflight writes nothing, and creating even an
  ## unnamed inode is a write (it fails on a write-protected disk, where
  ## the zero-write gate runs the preflight).
  var sf: StatFs
  if c_fstatfs(dirfd, sf) != 0:
    return "statfs " & dir & ": " & osErrorMsg(osLastError())
  let magic = uint32(cast[culong](sf.f_type) and 0xffffffff'u)
  if tmpFileCapable(magic):
    return ""
  dir & " is on a filesystem (statfs type 0x" & toHex(magic, 8) & ") on " &
    "which the Omarchy hook's writer cannot rely on O_TMPFILE (spec §4.3.2); " &
    "the home must be on one of " & TmpFileCapableFs.mapIt(it[1]).join(", ")

proc omarchyHookPathProblem*(t: OmarchyHookTarget): string =
  ## Read-only, for the preflight: "" when bootstrap's writer could put the
  ## hook in place now -- every existing component from ``/`` to
  ## ``post-update.d`` a real directory, those below the home owned by the
  ## account or root and writable by no one else, and nothing at the hook's
  ## own path (not even a link), and the directory's filesystem taking an
  ## ``O_TMPFILE`` inode (a home on NFS may not) -- else why not. A missing
  ## ``post-update.d`` is fine: bootstrap creates it (and the probe runs in
  ## its parent, the same filesystem).
  when mutated("omarchy-hook-preflight-skips-walk"):
    return ""
  var created = false
  var parent = t
  parent.dir = parentDir(t.dir)
  var pfd: cint = -1
  try:
    pfd = walkDir(parent, createLast = false, created)
  except OmarchyHookError as ex:
    return ex.msg
  except OSError as ex:
    return ex.msg
  defer: discard posix.close(pfd)
  var st: Stat
  let dleaf = extractFilename(t.dir)
  if c_fstatat(pfd, dleaf.cstring, st, atSymlinkNoFollow) != 0:
    if errno == ENOENT: return tmpFileProblem(pfd, parent.dir)
    return "stat " & t.dir & ": " & $strerror(errno)
  var dfd: cint = -1
  try:
    dfd = walkDir(t, createLast = false, created)
  except OmarchyHookError as ex:
    return ex.msg
  except OSError as ex:
    return ex.msg
  defer: discard posix.close(dfd)
  if c_fstatat(dfd, extractFilename(t.path).cstring, st, atSymlinkNoFollow) == 0:
    return t.path & " already exists" &
      (if S_ISLNK(st.st_mode): " (a symbolic link)" else: "") &
      "; generation 0 writes the Omarchy hook only where nothing is"
  tmpFileProblem(dfd, t.dir)
