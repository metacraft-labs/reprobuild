## `FileMetadataCache.invalidate`: what a build saw of a file is forgotten
## under every name that a change can reach it by, and the names kept for that
## do not grow with the number of changes.
##
## MOCK POLICY: NO MOCKS. Real files and the real cache.

import std/[os, unittest]

import repro_local_store

let TmpDir = absolutePath("build/test-tmp/t_a_change_is_forgotten_under_every_name-" &
  $getCurrentProcessId())

proc missing(path: string): ActionResultRecord =
  ActionResultRecord(policy: ffpTimestamp, inputs: @[
    FileFingerprint(path: path, policy: ffpTimestamp,
      metadata: FileMetadata(kind: ffkMissing))])

proc isMissing(cache: var FileMetadataCache; path: string): bool =
  ## Whether `path` is taken to be missing, looked at through the cache.
  hotMetadataRecordInputsUnchanged([missing(path)], addr cache)

suite "a change is forgotten under every name":

  setup:
    if dirExists(TmpDir):
      removeDir(TmpDir)
    createDir(TmpDir)

  test "a directory that a change was made in is no longer missing":
    var cache = initFileMetadataCache()
    let dir = TmpDir / "made"
    check cache.isMissing(dir)
    createDir(dir / "deeper")
    writeFile(dir / "deeper" / "x.h", "x")
    # What was seen is kept until a change is told of.
    check cache.isMissing(dir)
    cache.invalidate(dir / "deeper" / "x.h")
    check not cache.isMissing(dir)

  test "a directory that was removed and made again is seen":
    var cache = initFileMetadataCache()
    let dir = TmpDir / "gen"
    createDir(dir)
    writeFile(dir / "x.h", "x")
    check cache.isMissing(TmpDir / "other.h")
    cache.invalidate(dir / "x.h")
    removeDir(dir)
    cache.invalidate(dir / "x.h")
    cache.invalidate(dir)
    check cache.isMissing(dir)
    createDir(dir)
    writeFile(dir / "y.h", "y")
    cache.invalidate(dir / "y.h")
    check not cache.isMissing(dir)

  test "a path through a directory that was missing is looked at again":
    var cache = initFileMetadataCache()
    writeFile(TmpDir / "foo.h", "x")
    let through = TmpDir & "/gen/../foo.h"   # `/` would take the `..` away
    when not defined(windows):   # which takes the `..` away before it looks
      check cache.isMissing(through)
    createDir(TmpDir / "gen")
    writeFile(TmpDir / "gen" / "x.h", "x")
    cache.invalidate(TmpDir / "gen" / "x.h")
    check not cache.isMissing(through)

  test "a separator at the end names the same directory":
    var cache = initFileMetadataCache()
    let dir = TmpDir / "made"
    check cache.isMissing(TmpDir & "/sub/../made")
    createDir(dir)
    createDir(TmpDir / "sub")
    cache.invalidate(dir & "/")
    check not cache.isMissing(TmpDir & "/sub/../made")

  test "a file no change can reach stays":
    var cache = initFileMetadataCache()
    for d in ["a", "b"]:
      createDir(TmpDir / d)
    # The first change below a directory forgets what was missing below it.
    cache.invalidate(TmpDir / "a" / "first.h")
    check cache.isMissing(TmpDir / "a" / "other.h")
    check cache.isMissing(TmpDir / "a" / "x.h")
    cache.invalidate(TmpDir / "a" / "second.h")
    check cache.entryCount == 2
    cache.invalidate(TmpDir / "a" / "x.h")
    check cache.entryCount == 1

  when not defined(windows):
    test "a link that led nowhere is looked at again":
      var cache = initFileMetadataCache()
      createDir(TmpDir / "gen")
      createDir(TmpDir / "include")
      createSymlink("../gen/tool.sh", TmpDir / "include" / "tool")
      discard cache.isMissing(TmpDir / "include" / "tool")
      check cache.entryCount == 1
      cache.invalidate(TmpDir / "gen" / "tool.sh")
      check cache.entryCount == 0

    test "a link to a directory that was missing is looked at again":
      var cache = initFileMetadataCache()
      createSymlink("gen", TmpDir / "inc")
      discard cache.isMissing(TmpDir / "inc")
      check cache.entryCount == 1
      createDir(TmpDir / "gen")
      writeFile(TmpDir / "gen" / "x.h", "x")
      cache.invalidate(TmpDir / "gen" / "x.h")
      check cache.entryCount == 0

    test "the names kept do not grow with the changes":
      var cache = initFileMetadataCache()
      createDir(TmpDir / "gen")
      writeFile(TmpDir / "gen" / "real.h", "x")
      var links: seq[string] = @[]
      for i in 0 ..< 20:
        links.add(TmpDir / ("link" & $i))
        createSymlink("gen/real.h", links[^1])
      var afterFirst = 0
      for round in 1 .. 50:
        for link in links:
          check not cache.isMissing(link)
        if round == 2:
          afterFirst = cache.observedNameCount
          check afterFirst > 0
        cache.invalidate(TmpDir / "gen" / "real.h")
        check cache.entryCount == 0
        cache.invalidate(TmpDir / "gen")
      for link in links:
        check not cache.isMissing(link)
      check cache.observedNameCount <= afterFirst
