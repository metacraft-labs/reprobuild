## A cached record against the action consulting it: which outputs it may
## describe, whether what is on disk is still what it recorded, and where
## its relative outputs are restored.
##
## * A record is served only to an action whose declared outputs are
##   EXACTLY the paths it names (`recordOutputsNotOwnedBy`): one naming a
##   path the action does not declare would write a file the action does not
##   own, and one MISSING a declared output cannot produce it. The
##   comparison is of sets.
## * A declared output rewritten behind the build's back -- same size, the
##   modification time put back -- no longer matches its record
##   (`outputStateMismatch`): the inode's change time, which the kernel moves
##   on every write and no userspace call can set, is the record's witness.
## * A CONTAINER directory output is checked for existence only; an ordinary
##   directory output by its tree digest.
## * A relative output is restored below the consulting action's output
##   root (`restoreOutputs`), never the process's current directory.
##
## MOCK POLICY: none. A real action cache and CAS in a temp dir and real
## files. The only wait is for the kernel's coarse clock to tick, so a
## rewrite's change time differs from the recorded one; it is bounded and
## checked, not assumed.

import std/[os, strutils, tempfiles, times, unittest]
when defined(posix):
  import std/posix

import repro_hash
import repro_local_store

proc weakOf(name: string): ContentDigest =
  var bytes = newSeq[byte](name.len)
  for i, ch in name:
    bytes[i] = byte(ord(ch))
  blake3DomainDigest(bytes, hdActionFingerprint)

when defined(posix):
  proc ctimeNs(path: string): int64 =
    var st: Stat
    doAssert stat(cstring(path), st) == 0
    int64(st.st_ctim.tv_sec) * 1_000_000_000'i64 + int64(st.st_ctim.tv_nsec)

proc recordNaming(paths: openArray[string]): ActionResultRecord =
  for p in paths:
    result.outputs.add(OutputBlob(path: p))

let ownedRoot = getTempDir() / "repro-owned-outputs"

suite "a record serves only the action that owns its outputs":

  test "the same set of outputs, in any order, is owned":
    check recordOutputsNotOwnedBy(recordNaming(["a.o", "b.o"]), ownedRoot,
      ["b.o", "a.o"]) == ""

  test "a record naming an output the action does not declare is refused":
    check recordOutputsNotOwnedBy(recordNaming(["a.o", "c.o"]), ownedRoot,
      ["a.o"]).len > 0

  test "a record missing one of the action's declared outputs is refused":
    let why = recordOutputsNotOwnedBy(recordNaming(["a.o"]), ownedRoot,
      ["a.o", "b.o"])
    check why.len > 0
    check "b.o" in why

suite "an output rewritten in place is seen":

  test "the same size and the old modification time still mismatch":
    when not defined(posix):
      skip()
    else:
      let root = createTempDir("repro-output-rewritten-", "")
      defer: removeDir(root)
      let work = root / "work"
      createDir(work)
      let output = work / "out.bin"
      writeFile(work / "in.txt", "input\n")
      writeFile(output, "AAAAAAAAAAAAAAAA")
      # A whole-second modification time, so putting it back is exact.
      setLastModificationTime(output, fromUnix(1_700_000_000))
      var cache = openActionCache(root / "action-cache", attachShm = false)
      defer: cache.closeShmTier()
      var cas = openLocalCas(root / "cas")
      let record = cache.recordActionResult(cas,
        weakOf("output-rewritten.in-place"), ffpChecksum,
        [work / "in.txt"], [output])
      check record.outputs[0].changeTimeNs != 0'u64
      check outputStateMismatch(record, "") == ""
      let mtime = getLastModificationTime(output)
      let recordedCtime = ctimeNs(output)
      # Rewrite in place until the kernel's clock has ticked past the
      # recorded change time (bounded: a coarse tick is milliseconds).
      var tries = 0
      while true:
        writeFile(output, "BBBBBBBBBBBBBBBB")
        setLastModificationTime(output, mtime)
        if ctimeNs(output) != recordedCtime or tries >= 400: break
        inc tries
        sleep(5)
      check ctimeNs(output) > recordedCtime
      check getFileSize(output) == 16
      check getLastModificationTime(output) == mtime
      check outputStateMismatch(record, "").len > 0

suite "container directory outputs":

  test "a container is checked for existence only; an ordinary directory by its tree":
    # A CONTAINER directory output (one a built-in declares only to say it
    # exists) holds other writers' files, so new entries in it are not a
    # change to this action's result. An ordinary directory output is
    # checked by its tree digest whether or not the action also declares
    # containers.
    let root = createTempDir("repro-container-outputs-", "")
    defer: removeDir(root)
    let work = root / "work"
    createDir(work / "build" / "c")
    createDir(work / "dist")
    writeFile(work / "dist" / "app.js", "console.log(1)\n")
    writeFile(work / "in.txt", "input\n")
    var cache = openActionCache(root / "action-cache", attachShm = false)
    defer: cache.closeShmTier()
    var cas = openLocalCas(root / "cas")
    let record = cache.recordActionResult(cas,
      weakOf("container-outputs.mixed"), ffpChecksum,
      [work / "in.txt"], [work / "build" / "c", work / "dist"])
    let containers = [work / "build" / "c"]
    check outputStateMismatch(record, "", containers) == ""
    # Another action writes into the container: still this action's result.
    writeFile(work / "build" / "c" / "other.o", "another writer's object")
    check outputStateMismatch(record, "", containers) == ""
    # The ordinary directory's contents change: the record no longer holds.
    writeFile(work / "dist" / "app.js", "console.log(2); // rewritten\n")
    check outputStateMismatch(record, "", containers).len > 0

suite "relative outputs restore under the consulting action's root":

  test "a relative output is written below the output root, not the process cwd":
    let root = createTempDir("repro-relative-restore-", "")
    let savedCwd = getCurrentDir()
    defer:
      setCurrentDir(savedCwd)
      removeDir(root)
    let producer = root / "producer"
    let consumer = root / "consumer"
    let elsewhere = root / "process-cwd"
    createDir(producer / "gen")
    createDir(consumer)
    createDir(elsewhere)
    writeFile(producer / "in.txt", "input\n")
    writeFile(producer / "gen" / "out.txt", "generated bytes\n")
    var cache = openActionCache(root / "action-cache", attachShm = false)
    defer: cache.closeShmTier()
    var cas = openLocalCas(root / "cas")
    let record = cache.recordActionResult(cas,
      weakOf("relative-restore.relocated"), ffpChecksum,
      [producer / "in.txt"], ["gen/out.txt"], outputRoot = producer)
    check record.outputs[0].path == "gen/out.txt"
    setCurrentDir(elsewhere)
    restoreOutputs(cas, record, consumer)
    check readFile(consumer / "gen" / "out.txt") == "generated bytes\n"
    check not fileExists(elsewhere / "gen" / "out.txt")
