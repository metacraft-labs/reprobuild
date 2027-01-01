## `repro_core/directory_listing`: the answer is every entry of the directory,
## or an error that names it. No stand-ins: real directories and real modes.
##
## Not covered: a read that fails after the directory was opened, and an entry
## the system will not describe. Neither can be arranged on a sound disk.

import std/[algorithm, os, sequtils, strutils, tempfiles, unittest]
when defined(posix):
  import std/posix

import repro_core/directory_listing
import repro_test_support/reasoned_skip

proc modesBind(): bool =
  when defined(posix): geteuid() != 0
  else: false

suite "a directory listing is complete or an error":

  test "every entry is listed with its kind":
    let dir = createTempDir("repro-listing-", "")
    defer: removeDir(dir)
    createDir(dir / "sub")
    writeFile(dir / ".hidden", "")
    for i in 1 .. 300:
      writeFile(dir / ("f" & $i), "")
    let entries = listDirectory(dir)
    check entries.len == 302
    check entries.filterIt(it.kind == leDirectory).mapIt(it.name) == @["sub"]
    check entries.anyIt(it.name == ".hidden" and it.kind == leOther)
    check entries.mapIt(it.name).sorted().deduplicate(true).len == 302

  test "a link is no directory, whatever it leads to":
    when defined(posix):
      let dir = createTempDir("repro-listing-", "")
      defer: removeDir(dir)
      createDir(dir / "sub")
      createSymlink(dir / "sub", dir / "to-dir")
      createSymlink(dir / "nowhere", dir / "dangling")
      let entries = listDirectory(dir)
      check entries.len == 3
      check entries.filterIt(it.kind == leDirectory).mapIt(it.name) == @["sub"]
    else:
      skip("needs symbolic links")

  test "an empty directory is an empty answer":
    let dir = createTempDir("repro-listing-", "")
    defer: removeDir(dir)
    check listDirectory(dir).len == 0

  test "a directory that is not there is an error that names it":
    let missing = getTempDir() / "repro-listing-not-there"
    try:
      discard listDirectory(missing)
      check false
    except OSError as err:
      check missing in err.msg

  test "what is there and what is not":
    let dir = createTempDir("repro-listing-", "")
    writeFile(dir / "inside", "")
    check entryExists(dir)
    check entryExists(dir / "inside")
    check not entryExists(dir / "absent")
    check not entryExists(dir / "inside" / "below-a-file")
    removeDir(dir)

  test "a dangling link is there, and what the system will not say raises":
    if not modesBind():
      skip("the dangling link and the unreadable directory need POSIX " &
        "file modes and an account that is not root")
    else:
      let dir = createTempDir("repro-listing-", "")
      writeFile(dir / "inside", "")
      createSymlink(dir / "nowhere", dir / "dangling")
      check entryExists(dir / "dangling")
      setFilePermissions(dir, {})
      try:
        expect OSError:
          discard entryExists(dir / "inside")
      finally:
        setFilePermissions(dir, {fpUserRead, fpUserWrite, fpUserExec})
      removeDir(dir)

  test "only an empty directory is removed":
    let dir = createTempDir("repro-listing-", "")
    createDir(dir / "empty")
    createDir(dir / "full")
    writeFile(dir / "full" / "inside", "")
    removeEmptyDirectory(dir / "empty")
    check not dirExists(dir / "empty")
    expect OSError:
      removeEmptyDirectory(dir / "full")
    check fileExists(dir / "full" / "inside")
    removeDir(dir)

  test "a directory that cannot be listed is not removed":
    if not modesBind():
      skip("the directory that cannot be listed needs POSIX file modes and " &
        "an account that is not root")
    else:
      let dir = createTempDir("repro-listing-", "")
      createDir(dir / "full")
      writeFile(dir / "full" / "inside", "")
      setFilePermissions(dir / "full", {fpUserWrite, fpUserExec})
      try:
        expect OSError:
          removeEmptyDirectory(dir / "full")
      finally:
        setFilePermissions(dir / "full", {fpUserRead, fpUserWrite, fpUserExec})
      check fileExists(dir / "full" / "inside")
      removeDir(dir)

  test "a directory that cannot be opened is an error that names it":
    if not modesBind():
      skip("needs POSIX file modes and an account that is not root")
    else:
      let dir = createTempDir("repro-listing-", "")
      writeFile(dir / "inside", "")
      setFilePermissions(dir, {})
      defer:
        setFilePermissions(dir, {fpUserRead, fpUserWrite, fpUserExec})
        removeDir(dir)
      try:
        discard listDirectory(dir)
        check false
      except OSError as err:
        check "Permission denied" in err.msg
        check dir in err.msg
