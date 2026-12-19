## Path safety for session workspaces (spec §"Path safety").
##
## A provider names files by canonical workspace-relative paths. The host
## resolves them beneath the workspace root one component at a time,
## examining every component with `lstat` so that a symlink — planted by
## the provider, or left by a checkout — that leads outside the workspace
## is refused rather than followed.
##
## A write never goes through a symlink, not even one that stays inside the
## workspace, and lands only in a regular file: every component is checked
## with `lstat`, and the file is then opened with `O_NOFOLLOW` (on Linux
## with `openat2(RESOLVE_BENEATH | RESOLVE_NO_SYMLINKS)` from the
## workspace root, which also closes the window between the walk and the
## open, https://man7.org/linux/man-pages/man2/openat2.2.html) and refused
## unless `fstat` says it is a regular file. A read may follow a symlink
## that stays inside the workspace.
##
## On Windows a component that contains `:` (an alternate data stream),
## that is a reserved device name (`CON`, `PRN`, `AUX`, `NUL`, `COM1`-`COM9`,
## `LPT1`-`LPT9`, with or without an extension) or that ends in a dot or a
## space is refused `path-escape` (`windowsNameProblem`).
##
## Windows has no `lstat` and Nim's `expandSymlink` does not read a reparse
## point's target there, so the walk applies the spec's "component-wise
## no-follow" literally: a reparse point (symbolic link or junction) as any
## component refuses `path-escape`, whether or not it would stay inside.
## Host paths use the platform separator; protocol paths are always
## `/`-separated, and `listBeneath` returns them that way.

import std/[algorithm, os, strutils]

when defined(posix):
  import std/posix
  var ONoFollow {.importc: "O_NOFOLLOW", header: "<fcntl.h>".}: cint
  var ODirectory {.importc: "O_DIRECTORY", header: "<fcntl.h>".}: cint

import ./[types, capabilities]

const MaxSymlinkHops = 40
  ## The Linux `MAXSYMLINKS` bound, so a symlink cycle refuses.

proc isBeneath*(root, path: string): bool =
  ## Whether normalized absolute `path` is `root` or inside it.
  let r = root.normalizedPath
  let p = path.normalizedPath
  p == r or p.startsWith(r & DirSep)

proc isSymlinkAt(p: string): bool =
  ## POSIX: `lstat` reports a symbolic link. Windows: the entry is a reparse
  ## point (`FILE_ATTRIBUTE_REPARSE_POINT`), which covers junctions too.
  symlinkExists(p)

proc windowsNameProblem*(component: string): string =
  ## Why a Windows host refuses `component` (spec §"Path safety"), or ""
  ## when it does not. Pure, so every platform can test it.
  if ':' in component:
    return "names an alternate data stream"
  if component.len > 0 and component[^1] in {'.', ' '}:
    return "ends in a dot or a space"
  let stem = component.split('.')[0].strip(leading = false).toUpperAscii
  if stem in ["CON", "PRN", "AUX", "NUL"] or
      (stem.len == 4 and stem[0 .. 2] in ["COM", "LPT"] and
       stem[3] in {'1' .. '9'}):
    return "is a reserved device name"
  ""

proc resolveBeneath*(root, rel: string; forWrite = false): string =
  ## The absolute path `rel` names beneath `root`, refusing `path-escape`
  ## when `rel` is not canonical or any component resolves outside
  ## `root`. `root` must be an absolute path with no symlink components.
  ## With `forWrite`, no component may be a symlink at all, so a write
  ## never lands somewhere other than the name the user saw.
  if not isCanonicalRelPath(rel):
    refuse(arPathEscape, "not a canonical workspace-relative path: " &
      rel.escape)
  when defined(windows):
    for comp in rel.split('/'):
      let why = windowsNameProblem(comp)
      if why.len > 0:
        refuse(arPathEscape, "component " & comp.escape & " " & why)
  let realRoot = root.normalizedPath
  var hops = 0
  var pending = rel.split('/')
  var cur = realRoot
  var i = 0
  while i < pending.len:
    let comp = pending[i]
    let next = cur / comp
    if isSymlinkAt(next):
      when defined(windows):
        refuse(arPathEscape, "reparse point in a workspace path: " & rel.escape)
      if forWrite:
        refuse(arPathEscape, "a write does not go through a symlink: " &
          rel.escape)
      inc hops
      if hops > MaxSymlinkHops:
        refuse(arPathEscape, "too many symlinks resolving " & rel.escape)
      let target = expandSymlink(next)
      let resolved =
        if target.isAbsolute: target.normalizedPath
        else: (cur / target).normalizedPath
      if not isBeneath(realRoot, resolved):
        refuse(arPathEscape, "symlink leaves the workspace: " & rel.escape)
      # Continue the walk from the symlink's target: its own components
      # may be symlinks too, so restart from the root on the remainder.
      let restRel = resolved.relativePath(realRoot)
      var rest = if restRel == ".": @[] else: restRel.split({DirSep, AltSep})
      for j in i + 1 ..< pending.len:
        rest.add pending[j]
      pending = rest
      cur = realRoot
      i = 0
      continue
    cur = next
    inc i
  if not isBeneath(realRoot, cur):
    refuse(arPathEscape, "resolves outside the workspace: " & rel.escape)
  cur

proc readBeneath*(root, rel: string): string =
  let p = resolveBeneath(root, rel)
  if not fileExists(p):
    refuse(arOperationFailed, "no such file: " & rel.escape)
  readFile(p)

when defined(linux):
  type OpenHow {.pure.} = object
    flags, mode, resolve: uint64

  const
    SysOpenat2 = 437     # the same number on every Linux architecture
    ResolveNoSymlinks = 0x04'u64
    ResolveBeneath = 0x08'u64

  proc syscall(number: clong): clong {.importc, header: "<unistd.h>",
                                       varargs.}

  proc openBeneathNoSymlinks(root, rel: string; flags: cint;
                             mode: int): cint =
    ## `openat2` from `root` with RESOLVE_BENEATH | RESOLVE_NO_SYMLINKS, or
    ## -1 with `errno` ENOSYS on a kernel older than 5.6.
    let dirfd = posix.open(root.cstring, O_RDONLY or ODirectory or
                           O_CLOEXEC)
    if dirfd < 0:
      return -1
    defer: discard posix.close(dirfd)
    var how = OpenHow(flags: uint64(flags), mode: uint64(mode),
                      resolve: ResolveBeneath or ResolveNoSymlinks)
    cint(syscall(SysOpenat2, dirfd, rel.cstring, addr how,
                 csize_t(sizeof(OpenHow))))

proc writeBeneath*(root, rel, content: string) =
  ## Write `content` to `rel`, creating parent directories beneath `root`.
  ## The write follows no symlink and lands only in a regular file.
  if content.len > MaxSourceWriteBytes:
    refuse(arBoundsExceeded, "source write larger than 1 MiB")
  let p = resolveBeneath(root, rel, forWrite = true)
  let parent = p.parentDir
  if not isBeneath(root, parent):
    refuse(arPathEscape, "parent leaves the workspace: " & rel.escape)
  createDir(parent)
  when defined(posix):
    # O_NONBLOCK: opening a FIFO for writing must not wait for a reader;
    # the fstat below refuses it.
    let flags = O_WRONLY or O_CREAT or O_CLOEXEC or ONoFollow or O_NONBLOCK
    var fd: cint = -1
    when defined(linux):
      fd = openBeneathNoSymlinks(root.normalizedPath, rel, flags, 0o644)
      if fd < 0 and errno == ELOOP:
        refuse(arPathEscape, "a write does not go through a symlink: " &
          rel.escape)
      if fd < 0 and errno == EXDEV:
        refuse(arPathEscape, "resolves outside the workspace: " & rel.escape)
      if fd < 0 and errno != ENOSYS:
        refuse(arOperationFailed, "cannot write " & rel.escape & ": " &
          $strerror(errno))
    if fd < 0:
      fd = posix.open(p.cstring, flags, Mode(0o644))
      if fd < 0:
        if errno == ELOOP:
          refuse(arPathEscape, "write target is a symlink: " & rel.escape)
        refuse(arOperationFailed, "cannot write " & rel.escape & ": " &
          $strerror(errno))
    defer: discard posix.close(fd)
    var st: Stat
    if fstat(fd, st) != 0 or not S_ISREG(st.st_mode):
      refuse(arOperationFailed, "not a regular file: " & rel.escape)
    if ftruncate(fd, 0) != 0:
      refuse(arOperationFailed, "cannot truncate " & rel.escape)
    var off = 0
    while off < content.len:
      let n = posix.write(fd, unsafeAddr content[off], content.len - off)
      if n < 0:
        if errno == EINTR: continue
        refuse(arOperationFailed, "cannot write " & rel.escape & ": " &
          $strerror(errno))
      off += n
  else:
    if fileExists(p) or dirExists(p):
      if getFileInfo(p, followSymlink = false).kind != pcFile:
        refuse(arOperationFailed, "not a regular file: " & rel.escape)
    writeFile(p, content)

proc listBeneath*(root, rel: string): seq[string] =
  ## Workspace-relative names of the regular files under directory `rel`
  ## (`rel` may be `.` for the whole workspace), sorted. Symlinks are
  ## listed but not descended into.
  let base =
    if rel == ".": root.normalizedPath
    else: resolveBeneath(root, rel)
  if not dirExists(base):
    refuse(arOperationFailed, "no such directory: " & rel.escape)
  for p in walkDirRec(base, yieldFilter = {pcFile, pcLinkToFile, pcLinkToDir},
                      followFilter = {pcDir}):
    result.add p.relativePath(root.normalizedPath).replace(DirSep, '/')
  result.sort()
