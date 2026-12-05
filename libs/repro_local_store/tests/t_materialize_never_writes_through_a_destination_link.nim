## Materialising into a populated destination never writes outside it.
##
## The rule (``repro store materialize``, and Local-Content-Addressed-Store
## §"Write Protocol" step 3a for a prefix's stage): a link or a regular file
## already at the destination is replaced -- the existing name is unlinked
## first, and is never written through or followed. This holds at every
## depth: where the source has a directory and the destination has a link,
## the link is unlinked and a real directory created in its place, so
## nothing is written outside the destination. Its exemptions: a destination
## file that already is the source file's inode stays when the pass would
## share the inode, and a real directory where the source has a file or a
## link, or a regular file where the source has a directory, fails the
## write.
##
## The defect this guards: with ``src/lib/tool`` and
## ``dst/lib -> ../other/lib``, ``materializeDirectory`` called ``createDir``
## on ``dst/lib`` (which accepts a link to a directory) and then copied
## ``tool`` to ``dst/lib/tool``, which is ``other/lib/tool``: a file outside
## the destination was overwritten.
##
## The leaf cases are the same defect one level down: ``link()`` refuses an
## existing name, and the copy fallback then opened that name for writing,
## which follows a link and writes in place into a regular file -- and a
## regular file a previous materialisation hardlinked IS that earlier
## source's file.
##
## MOCK POLICY -- NO MOCK OBJECTS ARE USED IN THIS FILE. Every case runs the
## production ``materializeDirectory`` against real directories, real
## symbolic links and real hardlinks on the real filesystem.

import std/[os, tempfiles, unittest]

import repro_local_store

proc scratchDir(tag: string): string =
  createTempDir("repro-materialize-no-write-through-" & tag & "-", "")

proc isRealDir(path: string): bool =
  dirExists(path) and not symlinkExists(path)

proc isRealFile(path: string): bool =
  fileExists(path) and not symlinkExists(path)

suite "materialize never writes through a destination link":

  test "a destination link where the source has a directory is replaced":
    for allowSharedInode in [true, false]:
      checkpoint("allowSharedInode = " & $allowSharedInode)
      let root = scratchDir("dir-link")
      defer: removeDir(root)
      createDir(root / "src" / "lib")
      createDir(root / "other" / "lib")
      createDir(root / "dst")
      writeFile(root / "src" / "lib" / "tool", "NEW")
      writeFile(root / "other" / "lib" / "tool", "OTHER")
      createSymlink(".." / "other" / "lib", root / "dst" / "lib")

      var report: MaterializeReport
      materializeDirectory(root / "src", root / "dst", report,
        allowSharedInode = allowSharedInode)

      check readFile(root / "other" / "lib" / "tool") == "OTHER"
      check isRealDir(root / "dst" / "lib")
      check readFile(root / "dst" / "lib" / "tool") == "NEW"
      check report.files == 1
      check report.directories == 1
      if allowSharedInode and report.hardlinkAvailable:
        # The name is cleared before the link is made, so ``link()`` does
        # not meet ``EEXIST`` and the file is linked, not copied.
        check report.hardlinked == 1
        check report.copied == 0

  test "a destination link where the source has a file is replaced":
    for allowSharedInode in [true, false]:
      checkpoint("allowSharedInode = " & $allowSharedInode)
      let root = scratchDir("file-link")
      defer: removeDir(root)
      createDir(root / "src")
      createDir(root / "other")
      createDir(root / "dst")
      writeFile(root / "src" / "tool", "NEW")
      writeFile(root / "other" / "tool", "OTHER")
      createSymlink(".." / "other" / "tool", root / "dst" / "tool")

      var report: MaterializeReport
      materializeDirectory(root / "src", root / "dst", report,
        allowSharedInode = allowSharedInode)

      check readFile(root / "other" / "tool") == "OTHER"
      check isRealFile(root / "dst" / "tool")
      check readFile(root / "dst" / "tool") == "NEW"

  test "a second source leaves the first source's files as they were":
    for allowSharedInode in [true, false]:
      checkpoint("allowSharedInode = " & $allowSharedInode)
      # The first materialisation hardlinks ``a/tool`` into ``dst``; the
      # second, from ``b``, must replace that name, not write into the
      # inode it shares with ``a/tool``.
      let root = scratchDir("second-source")
      defer: removeDir(root)
      createDir(root / "a")
      createDir(root / "b")
      writeFile(root / "a" / "tool", "FIRST")
      writeFile(root / "b" / "tool", "SECOND")

      var first, second: MaterializeReport
      materializeDirectory(root / "a", root / "dst", first)
      materializeDirectory(root / "b", root / "dst", second,
        allowSharedInode = allowSharedInode)

      check readFile(root / "a" / "tool") == "FIRST"
      check readFile(root / "b" / "tool") == "SECOND"
      check readFile(root / "dst" / "tool") == "SECOND"

  test "a destination file where the source has a directory fails":
    let root = scratchDir("file-for-dir")
    defer: removeDir(root)
    createDir(root / "src" / "lib")
    createDir(root / "dst")
    writeFile(root / "src" / "lib" / "tool", "NEW")
    writeFile(root / "dst" / "lib", "A FILE")

    var report: MaterializeReport
    expect StoreError:
      materializeDirectory(root / "src", root / "dst", report)
    check readFile(root / "dst" / "lib") == "A FILE"

  test "a second pass from the same source keeps the shared inode":
    let root = scratchDir("same-source")
    defer: removeDir(root)
    createDir(root / "src")
    writeFile(root / "src" / "tool", "KEEP")

    var first, second: MaterializeReport
    materializeDirectory(root / "src", root / "dst", first)
    materializeDirectory(root / "src", root / "dst", second)

    check readFile(root / "src" / "tool") == "KEEP"
    check readFile(root / "dst" / "tool") == "KEEP"
    if first.hardlinked == 1:
      check sameFile(root / "src" / "tool", root / "dst" / "tool")
      check second.hardlinked == 1
      check second.copied == 0
      check second.diagnostic.len == 0

  test "a destination link where the source has a link is replaced, not followed":
    let root = scratchDir("link-to-link")
    defer: removeDir(root)
    createDir(root / "src")
    createDir(root / "other" / "lib")
    createDir(root / "dst")
    writeFile(root / "other" / "lib" / "keep", "KEEP")
    createSymlink("elsewhere", root / "src" / "lib")
    createSymlink(".." / "other" / "lib", root / "dst" / "lib")

    var report: MaterializeReport
    materializeDirectory(root / "src", root / "dst", report)

    check symlinkExists(root / "dst" / "lib")
    check expandSymlink(root / "dst" / "lib") == "elsewhere"
    check readFile(root / "other" / "lib" / "keep") == "KEEP"

  test "a real destination directory where the source has a file fails":
    let root = scratchDir("dir-for-file")
    defer: removeDir(root)
    createDir(root / "src")
    createDir(root / "dst" / "tool")
    writeFile(root / "src" / "tool", "NEW")
    writeFile(root / "dst" / "tool" / "inside", "INSIDE")

    var report: MaterializeReport
    expect StoreError:
      materializeDirectory(root / "src", root / "dst", report)
    check readFile(root / "dst" / "tool" / "inside") == "INSIDE"

  test "control: the same tree into an empty destination":
    let root = scratchDir("control")
    defer: removeDir(root)
    createDir(root / "src" / "lib")
    writeFile(root / "src" / "lib" / "tool", "NEW")

    var report: MaterializeReport
    materializeDirectory(root / "src", root / "dst", report)

    check isRealDir(root / "dst" / "lib")
    check readFile(root / "dst" / "lib" / "tool") == "NEW"
    check report.files == 1
