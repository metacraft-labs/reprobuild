## A directory listing that is complete or an error, never a short answer.
##
## `std/os.walkDir` yields nothing for a directory it cannot open unless it
## is told `checkDir = true`, and on POSIX it ends the same way at the last
## entry and at a read error, and leaves out an entry it cannot ask about.
## Its answer cannot be told from "there is nothing here". Where the answer
## decides what is deleted, overwritten or kept, use `listDirectory`.

import std/os
when defined(posix):
  import std/posix

type
  ListedKind* = enum
    leDirectory     ## a directory, not a link to one
    leOther         ## a file, or a link of either kind
    leUnknown       ## the system would not say what it is

  ListedEntry* = object
    name*: string     ## without the directory
    kind*: ListedKind
    reason*: string   ## why, for `leUnknown`
    code*: OSErrorCode  ## the system's error, for `leUnknown`

  DirectoryLister* = proc (dir: string): seq[ListedEntry]
      {.closure, gcsafe.}
    ## The shape of `listDirectory`, for code whose test replaces it to make
    ## one directory fail.

proc listDirectory*(dir: string): seq[ListedEntry] {.gcsafe.} =
  ## Every entry of `dir` except `.` and `..`, in no order. Raises `OSError`
  ## naming `dir` when it cannot be opened, or when its reading stops before
  ## the end.
  ## https://pubs.opengroup.org/onlinepubs/9799919799/functions/readdir.html
  ## (an error is told from the end by `errno`, set to 0 before the call).
  when defined(posix):
    let handle = opendir(dir.cstring)
    if handle == nil:
      raiseOSError(osLastError(), dir)
    defer: discard closedir(handle)
    while true:
      errno = 0
      let entry = readdir(handle)
      if entry == nil:
        if errno != 0:
          raiseOSError(osLastError(), dir)
        break
      let name = $cast[cstring](addr entry.d_name)
      if name == "." or name == "..":
        continue
      when defined(linux) or defined(macosx) or defined(bsd):
        if entry.d_type != DT_UNKNOWN:
          result.add(ListedEntry(name: name,
            kind: (if entry.d_type == DT_DIR: leDirectory else: leOther)))
          continue
      var st: Stat
      if lstat(cstring(dir / name), st) != 0:
        let code = osLastError()
        result.add(ListedEntry(name: name, kind: leUnknown,
          reason: osErrorMsg(code), code: code))
      else:
        result.add(ListedEntry(name: name,
          kind: (if S_ISDIR(st.st_mode): leDirectory else: leOther)))
  else:
    # On Windows `walkDir` with `checkDir` raises for a directory it cannot
    # open and for a read that fails before the last entry; the second error
    # does not name the directory.
    try:
      # silent-walk-ok: Windows only, where it raises both errors.
      for kind, name in walkDir(dir, relative = true, checkDir = true):
        result.add(ListedEntry(name: name,
          kind: (if kind == pcDir: leDirectory else: leOther)))
    except OSError as err:
      raiseOSError(OSErrorCode(err.errorCode), dir)

proc entryExists*(path: string): bool =
  ## Whether anything is at `path`, a link that leads nowhere included.
  ## `false` means that the system said so. Raises `OSError` naming `path`
  ## when it would not say, for example because a directory on the way cannot
  ## be searched; `std/os.fileExists` and `dirExists` answer `false` then.
  when defined(posix):
    var st: Stat
    if lstat(path.cstring, st) == 0:
      return true
    let code = osLastError()
    if cint(code) notin [ENOENT, ENOTDIR]:
      raiseOSError(code, path)
    false
  else:
    # Windows' answer is taken as it comes.
    fileExists(path) or dirExists(path) or symlinkExists(path)

when defined(windows):
  proc removeDirectoryW(path: WideCString): int32
    {.stdcall, dynlib: "kernel32", importc: "RemoveDirectoryW".}

proc removeEmptyDirectory*(dir: string) =
  ## Remove `dir` with the one system call that refuses a directory with
  ## anything in it, whether or not it can be listed. Raises `OSError` naming
  ## `dir` when it was not removed. `std/os.removeDir` first removes what it
  ## can list. On Windows a junction is removed too, whatever it leads to; the
  ## caller excludes links.
  when defined(posix):
    if rmdir(dir.cstring) != 0:
      raiseOSError(osLastError(), dir)
  else:
    if removeDirectoryW(newWideCString(dir)) == 0:
      raiseOSError(osLastError(), dir)
