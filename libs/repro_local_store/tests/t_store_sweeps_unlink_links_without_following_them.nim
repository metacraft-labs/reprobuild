## The store's sweeps and its tree removal never follow a symbolic link.
##
## `sweepStaging` (run by `recover`) empties `tmp/`, and
## `sweepPendingDeletion` (run by `gc` and the budget GC) unlinks what
## `gc/pending-deletion/` holds once its grace has passed. Both handed every
## entry to `std/os.removeDir`, which lists a directory through a link, so a
## link to a directory standing there had its target emptied. Each case here
## plants a link -- or makes `tmp/`, `gc/` or `gc/pending-deletion/` one --
## next to a directory outside the store, and checks that the sweep removes
## at most the link and leaves the directory it points at as it was.
##
## A collected prefix and a dead writer's stage that hold directory links
## are removed whole, each link unlinked as a link (on Windows `removeDir`
## could not remove a directory link at all). And a tree materialized onto
## itself is refused instead of losing its own entries.
##
## MOCK POLICY: none. Real `Store`s on real temporary directories.

import std/[os, sequtils, strutils, tempfiles, unittest]

from repro_core/paths import extendedPath

import repro_core
import repro_local_store

type Fixture = object
  root: string
  storeRoot: string
  outside: string
  store: Store

proc openFixture(tag: string): Fixture =
  let root = createTempDir("repro-store-sweep-" & tag & "-", "")
  result = Fixture(root: root, storeRoot: root / "store",
    outside: root / "outside")
  createDir(result.outside / "sub")
  writeFile(result.outside / "keep.txt", "not the store's")
  writeFile(result.outside / "sub" / "deep.txt", "nor this")
  result.store = openStore(result.storeRoot)

proc closeFixture(f: var Fixture) =
  close(f.store)
  try: removeDir(extendedPath(f.root))
  except OSError: discard

proc outsideIntact(f: Fixture): bool =
  ## The directory outside the store still holds what it held.
  try:
    readFile(f.outside / "keep.txt") == "not the store's" and
      readFile(f.outside / "sub" / "deep.txt") == "nor this"
  except IOError:
    false

proc entriesOf(dir: string): seq[string] =
  for _, path in walkDir(dir):
    result.add(extractFilename(path))

proc replaceWithLink(f: var Fixture; rel, target: string) =
  ## Make the store directory `rel` a symbolic link to `target`, with the
  ## store closed while it changes.
  close(f.store)
  removeDir(f.storeRoot / rel)
  createSymlink(target, f.storeRoot / rel)
  f.store = openStore(f.storeRoot)

proc auditMentions(f: Fixture; text: string): bool =
  f.store.listAudit().anyIt(text in it.reason)

suite "a sweep unlinks a link and leaves what it points at":
  test "a directory link standing in tmp/ is unlinked, not emptied":
    var f = openFixture("tmp-link")
    defer: closeFixture(f)
    createSymlink(f.outside, f.store.tmpRoot / "planted")
    let swept = f.store.sweepStaging()
    check f.outsideIntact()
    check not symlinkExists(f.store.tmpRoot / "planted")
    check swept.anyIt(it.endsWith("planted"))

    # The same through recover, which sweeps tmp/ first.
    createSymlink(f.outside, f.store.tmpRoot / "planted-again")
    let recovered = f.store.recover()
    check f.outsideIntact()
    check entriesOf(f.store.tmpRoot).len == 0
    check recovered.sweptStagingDirs.anyIt(it.endsWith("planted-again"))

  test "a directory link standing in gc/pending-deletion/ is unlinked, not emptied":
    var f = openFixture("pending-link")
    defer: closeFixture(f)
    createSymlink(f.outside, f.store.gcPendingRoot / "planted")
    let reclaimed = f.store.sweepPendingDeletion(graceSeconds = 0)
    check f.outsideIntact()
    check not symlinkExists(f.store.gcPendingRoot / "planted")
    check reclaimed.anyIt(it.endsWith("planted"))

    # The same through gc, which ends with the sweep.
    createSymlink(f.outside, f.store.gcPendingRoot / "planted-again")
    let report = f.store.gc(graceSeconds = 0)
    check f.outsideIntact()
    check entriesOf(f.store.gcPendingRoot).len == 0
    check report.reclaimed.anyIt(it.endsWith("planted-again"))

  test "a link to a file in either is unlinked and the file kept":
    var f = openFixture("file-link")
    defer: closeFixture(f)
    createSymlink(f.outside / "keep.txt", f.store.tmpRoot / "file-link")
    createSymlink(f.outside / "keep.txt", f.store.gcPendingRoot / "file-link")
    discard f.store.sweepStaging()
    discard f.store.sweepPendingDeletion(graceSeconds = 0)
    check entriesOf(f.store.tmpRoot).len == 0
    check entriesOf(f.store.gcPendingRoot).len == 0
    check f.outsideIntact()

suite "a sweep lists nothing through a tmp/, gc/ or gc/pending-deletion/ that is a link":
  test "gc/pending-deletion/ itself a link":
    var f = openFixture("pending-is-link")
    defer: closeFixture(f)
    f.replaceWithLink("gc" / "pending-deletion", f.outside)
    check f.store.sweepPendingDeletion(graceSeconds = 0).len == 0
    check f.store.gc(graceSeconds = 0).reclaimed.len == 0
    check f.outsideIntact()
    check symlinkExists(f.store.gcPendingRoot)
    check f.auditMentions("sweep skipped")

  test "gc/ itself a link":
    var f = openFixture("gc-is-link")
    defer: closeFixture(f)
    createDir(f.root / "elsewhere" / "pending-deletion")
    createSymlink(f.outside, f.root / "elsewhere" / "pending-deletion" / "old")
    writeFile(f.root / "elsewhere" / "pending-deletion" / "old-file", "kept")
    f.replaceWithLink("gc", f.root / "elsewhere")
    check f.store.sweepPendingDeletion(graceSeconds = 0).len == 0
    check f.outsideIntact()
    check readFile(f.root / "elsewhere" / "pending-deletion" / "old-file") ==
      "kept"
    check symlinkExists(f.root / "elsewhere" / "pending-deletion" / "old")

  test "tmp/ itself a link":
    var f = openFixture("tmp-is-link")
    defer: closeFixture(f)
    f.replaceWithLink("tmp", f.outside)
    check f.store.sweepStaging().len == 0
    check f.store.recover().sweptStagingDirs.len == 0
    check f.outsideIntact()
    check symlinkExists(f.store.tmpRoot)
    check f.auditMentions("sweep skipped")

suite "a tree the store discards is removed whole, its links unlinked as links":
  test "a collected prefix holding directory links leaves gc/pending-deletion/ empty":
    var f = openFixture("collected")
    defer: closeFixture(f)
    let stage = f.root / "stage"
    createDir(stage / "lib")
    writeFile(stage / "lib" / "libz.so.1", "the library")
    createSymlink("lib", stage / "lib64")
    createSymlink(f.outside, stage / "elsewhere")
    let id = realizeDirectoryAsPrefix(f.store, stage, StoreReceiptHint(
      adapter: "path", packageName: "linked", version: "1.0",
      lockIdentity: "sweep-test")).prefixId
    let dir = f.store.absolutePrefixPath(
      f.store.lookupPrefix(id).row.realizedPath)
    check symlinkExists(dir / "lib64")
    check symlinkExists(dir / "elsewhere")
    let r = f.store.gcPrefix(id, graceSeconds = 0)
    check r.reclaimed
    check entriesOf(f.store.gcPendingRoot).len == 0
    check not dirExists(dir)
    check f.outsideIntact()

  test "a dead writer's stage holding directory links is swept":
    var f = openFixture("dead-stage")
    defer: closeFixture(f)
    let stage = f.store.tmpRoot / "stage-of-a-dead-writer"
    createDir(stage / "lib")
    writeFile(stage / "lib" / "data", "partial")
    createSymlink("lib", stage / "lib64")
    createSymlink(f.outside, stage / "elsewhere")
    discard f.store.sweepStaging()
    check not dirExists(stage)
    check entriesOf(f.store.tmpRoot).len == 0
    check f.outsideIntact()

  test "removeStoreTree of a link unlinks the link alone":
    var f = openFixture("remove-link")
    defer: closeFixture(f)
    let link = f.root / "link-to-outside"
    createSymlink(f.outside, link)
    removeStoreTree(link)
    check not symlinkExists(link)
    check f.outsideIntact()

  when defined(posix):
    test "a read-only tree is still removed":
      var f = openFixture("read-only")
      defer: closeFixture(f)
      let tree = f.store.tmpRoot / "read-only"
      createDir(tree / "a" / "b")
      writeFile(tree / "a" / "b" / "file", "x")
      for dir in [tree / "a" / "b", tree / "a", tree]:
        setFilePermissions(dir, {fpUserRead, fpUserExec, fpGroupRead,
          fpGroupExec, fpOthersRead, fpOthersExec})
      removeStoreTree(tree)
      check not dirExists(tree)

suite "materializing a tree onto itself is refused":
  test "and the tree keeps every entry":
    var f = openFixture("onto-itself")
    defer: closeFixture(f)
    let src = f.root / "tree"
    createDir(src / "sub")
    writeFile(src / "a.txt", "alpha")
    writeFile(src / "sub" / "b.txt", "beta")
    createSymlink("a.txt", src / "to-a")
    createSymlink("sub", src / "to-sub")
    for allowShared in [true, false]:
      var report: MaterializeReport
      expect StoreError:
        materializeDirectory(src, src, report, allowSharedInode = allowShared)
    # Through a link to the same directory, too.
    createSymlink(src, f.root / "same-tree")
    var report: MaterializeReport
    expect StoreError:
      materializeDirectory(src, f.root / "same-tree", report)
    check readFile(src / "a.txt") == "alpha"
    check readFile(src / "sub" / "b.txt") == "beta"
    check symlinkExists(src / "to-a")
    check expandSymlink(src / "to-a") == "a.txt"
    check symlinkExists(src / "to-sub")
    check expandSymlink(src / "to-sub") == "sub"
