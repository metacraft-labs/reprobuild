## The per-host content table (`repro_local_store/content_table`) must never
## hand back a hash for bytes a file no longer holds.
##
## The table memoizes a content-checked input's local hash on the file's
## identity, size, modification time and file-system version (the NTFS USN,
## POSIX ctime), trusting an entry only for a file that was quiescent for two
## seconds before it was hashed. Every case compares what `observeFile`
## answers with the table on against a fresh hash with it off, after a
## mutation chosen to attack the key. The positive control tampers with an
## entry to show the table is consulted at all: a test that only checks
## "same answer" would pass with a table that is never read.
##
## No mocks: real files on a real file system. On a Windows volume without a
## change journal no version is available, nothing is memoized, and the
## "consulted" control is skipped with that reason.

import std/[os, strutils, tempfiles, times, unittest]
import repro_test_support/reasoned_skip
import repro_local_store

proc freshHash(path: string): FileFingerprint =
  let saved = contentTableRoot()
  setContentTableRoot("")
  result = observeFile(path, ffpHybrid)
  setContentTableRoot(saved)

proc entryFor(path: string): string =
  let v = contentVersion(path)
  if not v.known:
    return ""
  contentTableRoot() / toHex(v.volumeId, 8).toLowerAscii /
    (toHex(v.fileId, 16).toLowerAscii & ".cte")

proc quiesce(path: string) =
  ## Back-date the modification time past the racy window.
  setLastModificationTime(path, getTime() - initDuration(hours = 1))

proc quiesceVersion() =
  ## Let the file's VERSION (its change time on POSIX, which no userspace
  ## call can back-date) leave the racy window too: an entry is trusted only
  ## when both the mtime and the version are older than `RacyWindowNs`
  ## before the hash started.
  when defined(posix):
    sleep(int(RacyWindowNs div 1_000_000) + 200)

let root = createTempDir("repro-content-table-", "")
setContentTableRoot(root / "table")

suite "content table":

  test "a quiescent file's hash is memoized and the table is consulted":
    let file = root / "tool.bin"
    writeFile(file, "the toolchain's bytes")
    quiesce(file)
    quiesceVersion()
    let first = observeFile(file, ffpHybrid)
    check first.hasLocalHash
    check first.localHash == freshHash(file).localHash
    let entry = entryFor(file)
    if entry.len == 0:
      skip("this volume offers no file-system version (no change journal)")
    else:
      check fileExists(entry)
      # Tamper with the recorded hash: if the table is consulted, the next
      # observation returns the tampered value. (Restored afterwards.)
      let original = readFile(entry)
      var lines = original.splitLines()
      let parts = lines[4].split(':')
      lines[4] = parts[0] & ":" & parts[1] & ":12345"
      writeFile(entry, lines.join("\n"))
      check observeFile(file, ffpHybrid).localHash.value == 12345'u64
      writeFile(entry, original)
      check observeFile(file, ffpHybrid).localHash == first.localHash

  test "a same-size rewrite with the old modification time is seen":
    let file = root / "rewritten.bin"
    writeFile(file, "AAAAAAAAAAAAAAAA")
    quiesce(file)
    let before = observeFile(file, ffpHybrid)
    let mtime = getLastModificationTime(file)
    writeFile(file, "BBBBBBBBBBBBBBBB")
    setLastModificationTime(file, mtime)
    let after = observeFile(file, ffpHybrid)
    check after.localHash == freshHash(file).localHash
    check after.localHash != before.localHash

  test "a rename-over at the same size and time is seen":
    let file = root / "renamed.bin"
    let other = root / "other.bin"
    writeFile(file, "1111111111111111")
    writeFile(other, "2222222222222222")
    quiesce(file)
    setLastModificationTime(other, getLastModificationTime(file))
    let before = observeFile(file, ffpHybrid)
    moveFile(other, file)
    let after = observeFile(file, ffpHybrid)
    check after.localHash == freshHash(file).localHash
    check after.localHash != before.localHash

  test "a file written within the racy window is not trusted":
    let file = root / "racy.bin"
    writeFile(file, "freshly written")
    let first = observeFile(file, ffpHybrid)
    let entry = entryFor(file)
    if entry.len > 0 and fileExists(entry):
      # An entry recorded for a file that had not been still for the window
      # is never served, even if it says something else.
      var lines = readFile(entry).splitLines()
      let parts = lines[4].split(':')
      lines[4] = parts[0] & ":" & parts[1] & ":12345"
      writeFile(entry, lines.join("\n"))
    check observeFile(file, ffpHybrid).localHash == first.localHash

  test "a modification time within the window before the hash started is not trusted":
    # The quiescence rule holds for the modification time on its own, not
    # only through the change time: a file stamped ahead of the clock (an
    # archive from a host whose clock ran fast) keeps an old change time
    # while its modification time sits inside the window of a later hash.
    let file = root / "stamped-ahead.bin"
    writeFile(file, "stamped by a fast clock")
    setLastModificationTime(file, getTime() + initDuration(hours = 1))
    let v = contentVersion(file)
    if not v.known:
      skip("this volume offers no file-system version (no change journal)")
    else:
      let key = "racy-mtime"
      # A hash that started one second after the modification time: the
      # file had not been still for the window when it was hashed.
      recordContentHash(v, key, "memo", v.mtimeUnixNs + 1_000_000_000'i64)
      check lookupContentHash(v, key) == ""
      # Control: the same entry, recorded by a hash that started after the
      # window had passed, is served, so the miss above is the window's.
      recordContentHash(v, key, "memo",
        v.mtimeUnixNs + RacyWindowNs + 1_000_000_000'i64)
      check lookupContentHash(v, key) == "memo"

  test "a change time within the window before the hash started is not trusted":
    # On POSIX the version is the change time, which only the kernel moves:
    # a file whose modification time was put back an hour, but which changed
    # within the window before the hash started, was not quiescent.
    when not defined(posix):
      skip()
    else:
      let file = root / "recently-changed.bin"
      writeFile(file, "changed just now")
      quiesce(file)
      let v = contentVersion(file)
      check v.known
      let key = "racy-version"
      let changedNs = int64(v.version)
      recordContentHash(v, key, "memo", changedNs + 1_000_000_000'i64)
      check lookupContentHash(v, key) == ""
      # Control: the same entry, from a hash that started after the window.
      recordContentHash(v, key, "memo",
        changedNs + RacyWindowNs + 1_000_000_000'i64)
      check lookupContentHash(v, key) == "memo"

  test "with no root nothing is recorded":
    let file = root / "unrecorded.bin"
    writeFile(file, "x")
    quiesce(file)
    setContentTableRoot(root / "table-off")
    let wouldBe = entryFor(file)
    setContentTableRoot("")
    discard observeFile(file, ffpHybrid)
    check not dirExists(root / "table-off")
    if wouldBe.len > 0:
      check not fileExists(wouldBe)
    setContentTableRoot(root / "table")

try:
  removeDir(root)
except OSError:
  discard
