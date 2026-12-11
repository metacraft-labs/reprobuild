## Directories and files that hold per-host state, created private to the
## account that runs the command.
##
## A system profile can carry the bytes of files the host keeps with
## restricted modes (`fs.systemFile` with mode `0640`, say), and those bytes
## travel with the profile: into each generation's envelope, the profile
## compile's cache, its intent document, the compiled profile binary, its
## nimcache and the build engine's cache, all under the state directory.
## `createDir` and `writeFile` leave the mode to the umask -- 0755 and 0644
## under the usual 022 -- wider than the files the profile copies.
##
## So on POSIX:
##
## * `ensurePrivateStateDir` is for a state directory and the directories of
##   its layout. It creates a missing directory (and any missing parent) and
##   sets it to 0700 with `chmod`, never through the umask. An existing
##   directory this account owns that is wider than 0700 -- one an earlier
##   `repro` created 0755 -- is narrowed to 0700, which also closes off
##   everything already inside it. A directory another account owns is left
##   as it is: it is not this account's to change. A shared directory with
##   the sticky bit (`/tmp`) is refused: it cannot be made private, and
##   narrowing it would lock every other account out of it.
## * `ensurePrivateDir` creates a missing directory 0700 the same way and
##   leaves an existing one as it is. Writers use it for the directory a file
##   of the state goes in.
## * `writePrivateFile` and `openPrivateFile` create a file 0600, again set
##   explicitly (`fchmod`), and never through a symbolic link
##   (`O_NOFOLLOW`).
##
## On Windows a file has no mode bits: who may read it is its DACL, which
## the state directory's DACL decides. These procedures then only create the
## directory or write the file.

import std/os

when defined(posix):
  import std/[posix, strutils]

const
  PrivateDirMode* = 0o700
  PrivateFileMode* = 0o600

when defined(posix):
  var PrivateOpenNoFollow {.importc: "O_NOFOLLOW", header: "<fcntl.h>".}: cint

  proc makePrivateDir(path: string): bool =
    ## `mkdir` `path` and set it to 0700 whatever the umask took away.
    ## False, and nothing changed, when something already has that name.
    let parent = parentDir(path)
    if parent.len > 0 and not dirExists(parent):
      createDir(parent)
    if mkdir(path.cstring, Mode(PrivateDirMode)) != 0:
      if errno == EEXIST:
        return false
      raiseOSError(osLastError(), "mkdir " & path)
    if chmod(path.cstring, Mode(PrivateDirMode)) != 0:
      raiseOSError(osLastError(), "chmod 0700 " & path)
    true

proc ensurePrivateDir*(path: string) =
  ## Create `path` 0700 if it is missing (with any missing parent); an
  ## existing directory is left as it is. See the module header.
  when defined(posix):
    if not makePrivateDir(path) and not dirExists(path):
      raise newException(OSError, path & " exists and is not a directory")
  else:
    createDir(path)

proc ensurePrivateStateDir*(path: string) =
  ## Create `path` 0700 if it is missing (with any missing parent), or narrow
  ## it to 0700 when this account owns it; refuse a shared directory with
  ## the sticky bit. See the module header.
  when defined(posix):
    if makePrivateDir(path):
      return
    var st: Stat
    if stat(path.cstring, st) != 0:
      raiseOSError(osLastError(), "stat " & path)
    if not S_ISDIR(st.st_mode):
      raise newException(OSError, path & " exists and is not a directory")
    if st.st_uid != geteuid():
      return
    let mode = int(st.st_mode) and 0o7777
    if (mode and 0o1000) != 0:
      raise newException(OSError, path & " is a shared directory (mode " &
        toOct(mode, 4) & "); a state directory must be one only its " &
        "owner can use")
    if mode != PrivateDirMode:
      if chmod(path.cstring, Mode(PrivateDirMode)) != 0:
        raiseOSError(osLastError(), "chmod 0700 " & path)
  else:
    createDir(path)

when defined(posix):
  proc openPrivateFile*(path: string; flags: cint): cint =
    ## `open(2)` `path` with `flags` plus `O_CREAT | O_NOFOLLOW |
    ## O_CLOEXEC`, mode 0600, and `fchmod` it to 0600 whatever mode an
    ## existing file had. Returns the descriptor; raises `OSError`.
    result = posix.open(path.cstring, flags or O_CREAT or O_CLOEXEC or
      PrivateOpenNoFollow, Mode(PrivateFileMode))
    if result < 0:
      raiseOSError(osLastError(), "open " & path)
    if fchmod(result, Mode(PrivateFileMode)) != 0:
      let err = osLastError()
      discard posix.close(result)
      raiseOSError(err, "fchmod 0600 " & path)

  proc writeAllFd*(fd: cint; content: string; path: string) =
    ## Write all of `content` to `fd`; raises `OSError` naming `path`.
    var off = 0
    while off < content.len:
      let n = posix.write(fd, unsafeAddr content[off], content.len - off)
      if n < 0:
        if errno == EINTR: continue
        raiseOSError(osLastError(), "write " & path)
      off += n

proc writePrivateFile*(path, content: string; durable = false) =
  ## Replace `path` with `content` in a file of mode 0600 (POSIX). With
  ## `durable` the bytes are synced before this returns.
  when defined(posix):
    let fd = openPrivateFile(path, O_WRONLY or O_TRUNC)
    try:
      writeAllFd(fd, content, path)
      if durable and fsync(fd) != 0:
        raiseOSError(osLastError(), "fsync " & path)
    finally:
      discard posix.close(fd)
  else:
    discard durable
    writeFile(path, content)
