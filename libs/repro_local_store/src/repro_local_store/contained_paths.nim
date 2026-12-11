## Keep store maintenance inside the store root.
##
## The store's maintenance -- GC, the budget GC, recovery and the two sweeps
## -- acts on paths it did not build itself: a prefix's ``realized_path``,
## read from ``index.db``, and the entries it lists under ``prefixes/``,
## ``tmp/`` and ``gc/pending-deletion/``. Whoever can write the store root can
## write both, so neither is taken on trust:
##
## * A ``realized_path`` must have the one shape the store writes,
##   ``prefixes/<package>/<directory>`` (``realizedPathShapeError``). Nim's
##   ``/`` folds ``..`` away, so ``root / "../../elsewhere"`` names a
##   directory outside the root; a row like that is corrupt and nothing
##   acts on it.
## * Every component below the store root must be a real directory, reached
##   without following a symbolic link. On POSIX each component is opened
##   relative to its parent's descriptor with ``O_NOFOLLOW`` (``openat``), and
##   the action itself (``renameat``, ``unlinkat``) runs against those
##   descriptors, so a component replaced by a link after the check is
##   refused, not followed. A directory the walk found must also resolve to a
##   path under the resolved store root.
## * A tree is taken out by ``rename`` alone (``renameContainedDir``). A
##   rename cannot cross a filesystem, and the store does not copy and delete
##   instead, which is what ``std/os.moveDir`` falls back to: the copy reads
##   the tree wherever it really is and the delete then removes the
##   original. A rename that would cross one is refused
##   (``ECrossDeviceRename``) and nothing moves.
## * Removing an entry never follows a symbolic link (``removeContained``,
##   ``removeEntryNoFollow``): a link is unlinked as a link, the entry itself
##   and at every depth below it.
##
## The store root itself is the operator's configuration: a link in the
## root's own path is followed.
##
## Windows has no descriptor-relative calls. Each component's own attributes
## are read instead (a reparse point counts as a link), and the rename is a
## ``MoveFileExW`` without ``MOVEFILE_COPY_ALLOWED``, which refuses another
## volume. The check and the action are separate steps there, so a component
## replaced between the two is not caught.

import std/[os, strutils]

from repro_core/paths import extendedPath

when defined(posix):
  from std/posix import nil
else:
  import std/times
  from repro_core/tree_removal import removePathNoFollow
when defined(windows):
  from std/winlean import moveFileExW

type
  EPathNotContained* = object of OSError
    ## A path store maintenance was about to act on is not an entry under
    ## the store root reached without a symbolic link: its shape is wrong, a
    ## component is a link, or it resolves outside the root. Nothing was
    ## done to it.

  ECrossDeviceRename* = object of OSError
    ## A rename store maintenance needs would cross a filesystem. The store
    ## moves a tree out by rename only and never copies it instead, so
    ## nothing was moved.

  ContainedKind* = enum
    ckAbsent     ## nothing there (or a component above it is missing)
    ckDirectory  ## a real directory
    ckLink       ## a symbolic link (on Windows: any reparse point)
    ckOther      ## a regular file or another entry that is not a directory

  Containment* = object
    ## What is at a store-relative path, when every component above it is a
    ## real directory under the root (``contained``).
    contained*: bool
    kind*: ContainedKind
    why*: string
      ## When not ``contained``: what is wrong, for a report.

  ContainedEntry* = object
    ## One entry of a directory listed by ``listContained``, classified
    ## without following it.
    name*: string
    kind*: ContainedKind
    mtimeUnix*: int64
      ## The entry's own modification time (a link's, not its target's).

let CrossDeviceErrorCode* =
  when defined(windows): OSErrorCode(17)
  elif defined(posix): OSErrorCode(posix.EXDEV)
  else: OSErrorCode(18)
  ## The code a rename across filesystems fails with: ``EXDEV`` on POSIX,
  ## ``ERROR_NOT_SAME_DEVICE`` on Windows. A ``let``: on macOS the POSIX
  ## error numbers are not compile-time constants.

var renameFailureHook* {.threadvar.}: proc (src, dst: string): OSErrorCode {.
    closure, gcsafe.}
  ## Tests only. When set, ``renameContainedDir`` asks it before renaming
  ## ``src`` to ``dst``; a non-zero code is taken as the rename's failure, as
  ## if the kernel had returned it. A test cannot mount a second filesystem
  ## inside a store, so ``CrossDeviceErrorCode`` here stands for a prefix
  ## that lies on one.

proc storeRelativeShapeError*(rel: string): string =
  ## "" when the forward-slash store-relative path ``rel`` is a plain path:
  ## not empty, not absolute, and no segment empty, ``.`` or ``..``, or
  ## holding a backslash (a separator on Windows) or a NUL byte. Otherwise
  ## what is wrong with it.
  if rel.len == 0:
    return "it is empty"
  if rel[0] == '/':
    return "it is absolute"
  for part in rel.split('/'):
    if part.len == 0:
      return "it has an empty segment"
    if part == "." or part == "..":
      return "it has a '" & part & "' segment"
    for ch in part:
      if ch == '\\':
        return "it has a backslash"
      if ch == '\0':
        return "it has a NUL byte"
  ""

proc realizedPathShapeError*(rel: string): string =
  ## "" when ``rel`` has the shape the store gives a prefix's
  ## ``realized_path``: ``prefixes/<package>/<directory>``, three plain
  ## segments (``storeRelativeShapeError``). Otherwise what is wrong with it.
  result = storeRelativeShapeError(rel)
  if result.len > 0:
    return
  let parts = rel.split('/')
  if parts.len != 3 or parts[0] != "prefixes":
    return "it is not prefixes/<package>/<directory>"

proc nativeJoin(root, rel: string): string =
  result = root
  for part in rel.split('/'):
    result = result / part

proc resolvesUnder(root, path: string): bool =
  ## Whether ``path`` (which exists) resolves to a path under ``root``'s
  ## resolved path. Both are resolved the same way, so a link in the root's
  ## own path does not matter.
  try:
    let realRoot = expandFilename(extendedPath(root))
    let real = expandFilename(extendedPath(path))
    when defined(windows):
      real.toLowerAscii.startsWith(realRoot.toLowerAscii & DirSep)
    else:
      real.startsWith(realRoot & DirSep)
  except OSError:
    false

proc notContained(rel, why: string): ref EPathNotContained =
  newException(EPathNotContained, "refusing to act on " & rel &
    " in the store: " & why)

when defined(posix):
  var
    cNoFollow {.importc: "O_NOFOLLOW", header: "<fcntl.h>".}: cint
    cDirectory {.importc: "O_DIRECTORY", header: "<fcntl.h>".}: cint
    cAtSymlinkNoFollow {.importc: "AT_SYMLINK_NOFOLLOW",
      header: "<fcntl.h>".}: cint
    cAtRemoveDir {.importc: "AT_REMOVEDIR", header: "<fcntl.h>".}: cint

  proc c_openat(dirfd: cint; path: cstring; flags: cint): cint {.
    importc: "openat", header: "<fcntl.h>", varargs.}
  proc c_fstatat(dirfd: cint; path: cstring; st: var posix.Stat;
                 flags: cint): cint {.
    importc: "fstatat", header: "<sys/stat.h>".}
  proc c_renameat(olddirfd: cint; oldpath: cstring; newdirfd: cint;
                  newpath: cstring): cint {.
    importc: "renameat", header: "<stdio.h>".}
  proc c_unlinkat(dirfd: cint; path: cstring; flags: cint): cint {.
    importc: "unlinkat", header: "<unistd.h>".}
  proc c_fdopendir(fd: cint): ptr posix.DIR {.
    importc: "fdopendir", header: "<dirent.h>".}
  proc c_futimens(fd: cint; times: pointer): cint {.
    importc: "futimens", header: "<sys/stat.h>".}
  proc c_mkdirat(dirfd: cint; path: cstring; mode: posix.Mode): cint {.
    importc: "mkdirat", header: "<sys/stat.h>".}

  let DirOpenFlags = posix.O_RDONLY or posix.O_CLOEXEC

  proc closeFd(fd: cint) =
    if fd >= 0:
      discard posix.close(fd)

  proc kindOf(st: posix.Stat): ContainedKind =
    if posix.S_ISLNK(st.st_mode): ckLink
    elif posix.S_ISDIR(st.st_mode): ckDirectory
    else: ckOther

  proc entryKind(parent: cint; name: string; mtime: var int64):
      ContainedKind =
    ## What ``name`` in the directory ``parent`` is, the entry itself and
    ## not what a link at it points at.
    var st: posix.Stat
    if c_fstatat(parent, name.cstring, st, cAtSymlinkNoFollow) != 0:
      let err = osLastError()
      if err == OSErrorCode(posix.ENOENT):
        return ckAbsent
      raiseOSError(err, name)
    mtime = int64(st.st_mtim.tv_sec)
    kindOf(st)

  proc openRoot(root: string): cint =
    result = posix.open(root.cstring, DirOpenFlags or cDirectory)
    if result < 0:
      raiseOSError(osLastError(), "cannot open the store root " & root)

  proc openChildDir(parent: cint; name: string; kind: var ContainedKind):
      cint =
    ## Open the directory ``name`` in ``parent`` without following a link.
    ## Returns -1 with ``kind`` saying what is there instead when it is not
    ## a real directory (``ckAbsent``, ``ckLink``, ``ckOther``).
    result = c_openat(parent, name.cstring,
      DirOpenFlags or cDirectory or cNoFollow)
    if result >= 0:
      kind = ckDirectory
      return
    let err = osLastError()
    var mtime: int64
    kind = entryKind(parent, name, mtime)
    if kind == ckDirectory:
      # A real directory that could not be opened (permission, descriptor
      # limit): not a question of where it lies.
      raiseOSError(err, name)

  proc openContainedDir(root: string; components: openArray[string];
                        kind: var ContainedKind; at: var string): cint =
    ## The descriptor of ``root/components...``, every component opened
    ## without following a link. -1 when a component is not a real
    ## directory; ``kind`` says what it is and ``at`` which one it is.
    result = openRoot(root)
    kind = ckDirectory
    at = ""
    for i, part in components:
      var next: cint
      try:
        next = openChildDir(result, part, kind)
      except OSError:
        closeFd(result)
        raise
      closeFd(result)
      result = next
      if result < 0:
        at = components[0 .. i].join("/")
        return

  proc describeStep(kind: ContainedKind; at: string): string =
    case kind
    of ckLink: at & " is a symbolic link"
    of ckOther: at & " is not a directory"
    of ckAbsent: at & " does not exist"
    of ckDirectory: at & " is a directory"

  proc listFd(fd: cint): seq[string] =
    ## The names in the open directory ``fd`` (not ``.`` or ``..``). ``fd``
    ## stays open: the stream gets a duplicate.
    let dupFd = posix.dup(fd)
    if dupFd < 0:
      raiseOSError(osLastError(), "dup")
    let d = c_fdopendir(dupFd)
    if d == nil:
      let err = osLastError()
      closeFd(dupFd)
      raiseOSError(err, "fdopendir")
    try:
      posix.rewinddir(d)
      while true:
        let ent = posix.readdir(d)
        if ent == nil:
          break
        let name = $cast[cstring](addr ent.d_name)
        if name != "." and name != "..":
          result.add(name)
    finally:
      discard posix.closedir(d)

  proc restoreOwnerWriteBit(fd: cint) =
    var st: posix.Stat
    if posix.fstat(fd, st) == 0 and
        (st.st_mode.cint and posix.S_IWUSR.cint) == 0:
      discard posix.fchmod(fd, posix.Mode(st.st_mode.cint or
        posix.S_IWUSR.cint))

  proc removeTreeAt(parent: cint; name: string) =
    ## Remove the entry ``name`` of ``parent``: a link or a file is
    ## unlinked; a directory is opened without following a link, emptied
    ## the same way and removed. A directory's write bit is restored first,
    ## so a read-only tree its owner can take back is removable; a file's
    ## never is (its mode belongs to an inode a hardlink may share).
    var kind: ContainedKind
    let fd = openChildDir(parent, name, kind)
    if fd < 0:
      if kind == ckAbsent:
        return
      if c_unlinkat(parent, name.cstring, 0) != 0:
        let err = osLastError()
        if err != OSErrorCode(posix.ENOENT):
          raiseOSError(err, name)
      return
    try:
      restoreOwnerWriteBit(fd)
      for child in listFd(fd):
        removeTreeAt(fd, child)
    finally:
      closeFd(fd)
    if c_unlinkat(parent, name.cstring, cAtRemoveDir) != 0:
      let err = osLastError()
      if err != OSErrorCode(posix.ENOENT):
        raiseOSError(err, name)

  proc splitRel(rel: string): tuple[parents: seq[string]; leaf: string] =
    let parts = rel.split('/')
    (parts[0 ..< parts.len - 1], parts[^1])

  proc containedKind*(root, rel: string): Containment =
    ## What is at ``rel`` (forward slashes, relative to ``root``), when every
    ## component above it is a real directory reached without following a
    ## link. The entry itself is classified, not followed: a link there is
    ## ``ckLink``, contained, and it is the caller's to refuse. A directory
    ## must also resolve to a path under the resolved root.
    let shape = storeRelativeShapeError(rel)
    if shape.len > 0:
      return Containment(contained: false, why: rel & ": " & shape)
    let (parents, leaf) = splitRel(rel)
    var kind: ContainedKind
    var at: string
    let fd = openContainedDir(root, parents, kind, at)
    if fd < 0:
      if kind == ckLink:
        return Containment(contained: false,
          why: describeStep(kind, at))
      return Containment(contained: true, kind: ckAbsent)
    try:
      var mtime: int64
      result = Containment(contained: true,
        kind: entryKind(fd, leaf, mtime))
    finally:
      closeFd(fd)
    if result.kind == ckDirectory and
        not resolvesUnder(root, nativeJoin(root, rel)):
      return Containment(contained: false,
        why: rel & " resolves outside the store root")

  proc listContained*(root, rel: string): seq[ContainedEntry] =
    ## The entries of the directory ``rel`` under ``root``, each classified
    ## without following it. Empty when ``rel`` does not exist. Raises
    ## ``EPathNotContained`` when a component of ``rel`` is a link or not a
    ## directory: nothing below such a component is the store's to list.
    let shape = storeRelativeShapeError(rel)
    if shape.len > 0:
      raise notContained(rel, shape)
    var kind: ContainedKind
    var at: string
    let fd = openContainedDir(root, rel.split('/'), kind, at)
    if fd < 0:
      if kind == ckAbsent:
        return
      raise notContained(rel, describeStep(kind, at))
    try:
      for name in listFd(fd):
        var e = ContainedEntry(name: name)
        e.kind = entryKind(fd, name, e.mtimeUnix)
        if e.kind != ckAbsent:
          result.add(e)
    finally:
      closeFd(fd)

  proc ensureContainedDir*(root, rel: string) =
    ## Create the directory ``rel`` under ``root`` and any missing directory
    ## above it, each relative to its parent's descriptor. Raises
    ## ``EPathNotContained`` when a component is a link or not a directory.
    let shape = storeRelativeShapeError(rel)
    if shape.len > 0:
      raise notContained(rel, shape)
    var fd = openRoot(root)
    try:
      var soFar: seq[string]
      for part in rel.split('/'):
        soFar.add(part)
        var kind: ContainedKind
        var next = openChildDir(fd, part, kind)
        if next < 0 and kind == ckAbsent:
          if c_mkdirat(fd, part.cstring, posix.Mode(0o755)) != 0:
            let err = osLastError()
            if err != OSErrorCode(posix.EEXIST):
              raiseOSError(err, soFar.join("/"))
          next = openChildDir(fd, part, kind)
        if next < 0:
          raise notContained(rel, describeStep(kind, soFar.join("/")))
        closeFd(fd)
        fd = next
    finally:
      closeFd(fd)

  proc removeContained*(root, rel: string) =
    ## Remove the entry at ``rel`` under ``root`` without following a link:
    ## a link or a file is unlinked, a directory is removed with everything
    ## in it, every link in it unlinked as a link (``removeTreeAt``). Nothing
    ## happens when the entry does not exist. Raises ``EPathNotContained``
    ## when a component above the entry is a link or not a directory.
    let shape = storeRelativeShapeError(rel)
    if shape.len > 0:
      raise notContained(rel, shape)
    let (parents, leaf) = splitRel(rel)
    var kind: ContainedKind
    var at: string
    let fd = openContainedDir(root, parents, kind, at)
    if fd < 0:
      if kind == ckAbsent:
        return
      raise notContained(rel, describeStep(kind, at))
    try:
      removeTreeAt(fd, leaf)
    finally:
      closeFd(fd)

  proc renameContainedDir*(root, srcRel, dstRel: string) =
    ## Move the directory ``srcRel`` to ``dstRel`` (both under ``root``) by
    ## one ``renameat`` between the descriptors of their parents, each
    ## opened without following a link. ``srcRel`` must be a real directory
    ## and ``dstRel`` must not exist. Before the rename the directory's own
    ## write bit is restored (a directory moved to a new parent must be
    ## writable, and a read-only prefix's is not) and its modification time
    ## is set to now (the sweep's grace counts from it); if the rename fails
    ## its mode is put back.
    ##
    ## Raises ``EPathNotContained`` when a component is a link or not a
    ## directory, or ``srcRel`` is not a real directory;
    ## ``ECrossDeviceRename`` when the two lie on different filesystems
    ## (nothing is copied); ``OSError`` for any other failure.
    for rel in [srcRel, dstRel]:
      let shape = storeRelativeShapeError(rel)
      if shape.len > 0:
        raise notContained(rel, shape)
    let (srcParents, srcLeaf) = splitRel(srcRel)
    let (dstParents, dstLeaf) = splitRel(dstRel)
    var kind: ContainedKind
    var at: string
    let srcParent = openContainedDir(root, srcParents, kind, at)
    if srcParent < 0:
      raise notContained(srcRel, describeStep(kind, at))
    var dstParent: cint = -1
    var leafFd: cint = -1
    try:
      dstParent = openContainedDir(root, dstParents, kind, at)
      if dstParent < 0:
        raise notContained(dstRel, describeStep(kind, at))
      leafFd = openChildDir(srcParent, srcLeaf, kind)
      if leafFd < 0:
        raise notContained(srcRel, describeStep(kind, srcRel))
      var dstMtime: int64
      if entryKind(dstParent, dstLeaf, dstMtime) != ckAbsent:
        raise newException(OSError, "cannot move " & srcRel & " to " &
          dstRel & ": the destination exists")
      var st: posix.Stat
      if posix.fstat(leafFd, st) != 0:
        raiseOSError(osLastError(), srcRel)
      let mode = st.st_mode
      restoreOwnerWriteBit(leafFd)
      # A rename keeps the modification time; the grace a quarantined tree
      # waits out must count from the move, not from when it was built.
      if c_futimens(leafFd, nil) != 0:
        let err = osLastError()
        discard posix.fchmod(leafFd, mode)
        raiseOSError(err, "cannot stamp " & srcRel & " before moving it")
      var err = OSErrorCode(0)
      if renameFailureHook != nil:
        err = renameFailureHook(nativeJoin(root, srcRel),
          nativeJoin(root, dstRel))
      if err == OSErrorCode(0) and
          c_renameat(srcParent, srcLeaf.cstring, dstParent,
                     dstLeaf.cstring) != 0:
        err = osLastError()
      if err != OSErrorCode(0):
        # It stays where it was, so it keeps the mode it had.
        discard posix.fchmod(leafFd, mode)
        if err == CrossDeviceErrorCode:
          raise newException(ECrossDeviceRename, "refusing to move " &
            srcRel & " to " & dstRel & ": they are on different " &
            "filesystems, and store maintenance moves a tree by rename " &
            "only, never by copying it and deleting the original")
        raiseOSError(err, "cannot move " & srcRel & " to " & dstRel)
    finally:
      closeFd(leafFd)
      closeFd(dstParent)
      closeFd(srcParent)

  proc removeEntryNoFollow*(path: string) =
    ## Remove ``path`` without following a link: a link at ``path`` itself
    ## is unlinked and its target left alone; a directory is removed with
    ## everything in it, every link in it unlinked as a link. The
    ## directories above ``path`` are taken as given. Nothing happens when
    ## ``path`` does not exist.
    let parent = posix.open(parentDir(path).cstring,
      DirOpenFlags or cDirectory)
    if parent < 0:
      let err = osLastError()
      if err == OSErrorCode(posix.ENOENT):
        return
      raiseOSError(err, path)
    try:
      removeTreeAt(parent, extractFilename(path))
    finally:
      closeFd(parent)

else:
  proc componentKind(path: string): ContainedKind =
    let p = extendedPath(path)
    try:
      case getFileInfo(p, followSymlink = false).kind
      of pcDir: ckDirectory
      of pcFile: ckOther
      of pcLinkToDir, pcLinkToFile: ckLink
    except OSError:
      if symlinkExists(p): ckLink
      elif dirExists(p): ckDirectory
      elif fileExists(p): ckOther
      else: ckAbsent

  proc removeEntryNoFollow*(path: string) =
    ## See the POSIX version. ``repro_core/tree_removal`` removes a link as
    ## the kind of entry it is (``RemoveDirectoryW`` for a directory link).
    removePathNoFollow(path)

  proc firstNonDirectory(root, rel: string): tuple[kind: ContainedKind;
      at: string] =
    ## The first component of ``rel`` (forward slashes) under ``root`` that
    ## is not a real directory, ``ckDirectory`` when there is none.
    var path = root
    var soFar: seq[string]
    for part in rel.split('/'):
      path = path / part
      soFar.add(part)
      let kind = componentKind(path)
      if kind != ckDirectory:
        return (kind, soFar.join("/"))
    (ckDirectory, "")

  proc containedKind*(root, rel: string): Containment =
    ## See the POSIX version. Each component's own attributes are read here.
    let shape = storeRelativeShapeError(rel)
    if shape.len > 0:
      return Containment(contained: false, why: rel & ": " & shape)
    let parts = rel.split('/')
    if parts.len > 1:
      let parent = firstNonDirectory(root, parts[0 ..< parts.len - 1].join("/"))
      case parent.kind
      of ckDirectory: discard
      of ckLink:
        return Containment(contained: false,
          why: parent.at & " is a symbolic link")
      else:
        return Containment(contained: true, kind: ckAbsent)
    result = Containment(contained: true,
      kind: componentKind(nativeJoin(root, rel)))
    if result.kind == ckDirectory and
        not resolvesUnder(root, nativeJoin(root, rel)):
      return Containment(contained: false,
        why: rel & " resolves outside the store root")

  proc listContained*(root, rel: string): seq[ContainedEntry] =
    ## See the POSIX version.
    let shape = storeRelativeShapeError(rel)
    if shape.len > 0:
      raise notContained(rel, shape)
    let dir = firstNonDirectory(root, rel)
    case dir.kind
    of ckDirectory: discard
    of ckAbsent: return
    of ckLink: raise notContained(rel, dir.at & " is a symbolic link")
    of ckOther: raise notContained(rel, dir.at & " is not a directory")
    for _, path in walkDir(nativeJoin(root, rel), relative = false):
      var e = ContainedEntry(name: extractFilename(path),
        kind: componentKind(path))
      try:
        e.mtimeUnix = getFileInfo(extendedPath(path),
          followSymlink = false).lastWriteTime.toUnix
      except OSError:
        discard
      if e.kind != ckAbsent:
        result.add(e)

  proc ensureContainedDir*(root, rel: string) =
    ## See the POSIX version.
    let shape = storeRelativeShapeError(rel)
    if shape.len > 0:
      raise notContained(rel, shape)
    let blocked = firstNonDirectory(root, rel)
    case blocked.kind
    of ckDirectory: return
    of ckLink: raise notContained(rel, blocked.at & " is a symbolic link")
    of ckOther: raise notContained(rel, blocked.at & " is not a directory")
    of ckAbsent: createDir(extendedPath(nativeJoin(root, rel)))

  proc removeContained*(root, rel: string) =
    ## See the POSIX version.
    let c = containedKind(root, rel)
    if not c.contained:
      raise notContained(rel, c.why)
    if c.kind == ckAbsent:
      return
    removePathNoFollow(nativeJoin(root, rel))

  proc renameContainedDir*(root, srcRel, dstRel: string) =
    ## See the POSIX version. ``MoveFileExW`` without
    ## ``MOVEFILE_COPY_ALLOWED`` refuses another volume
    ## (``ERROR_NOT_SAME_DEVICE``) instead of copying.
    let src = containedKind(root, srcRel)
    if not src.contained:
      raise notContained(srcRel, src.why)
    if src.kind != ckDirectory:
      raise notContained(srcRel, srcRel & " is not a real directory")
    let dst = containedKind(root, dstRel)
    if not dst.contained:
      raise notContained(dstRel, dst.why)
    if dst.kind != ckAbsent:
      raise newException(OSError, "cannot move " & srcRel & " to " &
        dstRel & ": the destination exists")
    let srcPath = nativeJoin(root, srcRel)
    let dstPath = nativeJoin(root, dstRel)
    setLastModificationTime(extendedPath(srcPath), getTime())
    var err = OSErrorCode(0)
    if renameFailureHook != nil:
      err = renameFailureHook(srcPath, dstPath)
    if err == OSErrorCode(0):
      when defined(windows):
        if moveFileExW(newWideCString(extendedPath(srcPath)),
                       newWideCString(extendedPath(dstPath)), 0'i32) == 0:
          err = osLastError()
      else:
        raise newException(OSError, "cannot move " & srcRel & " to " &
          dstRel & ": no rename-only move on this platform")
    if err != OSErrorCode(0):
      if err == CrossDeviceErrorCode:
        raise newException(ECrossDeviceRename, "refusing to move " &
          srcRel & " to " & dstRel & ": they are on different volumes, " &
          "and store maintenance moves a tree by rename only, never by " &
          "copying it and deleting the original")
      raiseOSError(err, "cannot move " & srcRel & " to " & dstRel)
