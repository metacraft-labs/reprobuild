## An existing store index that fails SQLite's `PRAGMA quick_check` is
## refused when the store is opened, with `EStoreIndexCorrupt`: a store must
## not serve lookups, or take writes, from an index whose structure SQLite
## itself reports as damaged. The refusal is what sends a caller to
## `recoverStoreRoot`, which rebuilds the index from the prefixes' receipts.
##
## MOCK POLICY: none. A real store is created and used through `openStore`
## and `realizeDirectoryAsPrefix`, then damaged the way a torn or foreign
## write damages it: one field of the database header (the free-list page
## count) is overwritten on disk. SQLite still opens the file and reads its
## `user_version`, and `quick_check` names the inconsistency. The control
## reopens the same store undamaged first, so the refusal is the damage's.

import std/[os, tempfiles, unittest]

from repro_core/paths import extendedPath

import repro_local_store
import repro_local_store/sqlite3_binding

proc realizeOne(s: var Store; root: string): PrefixIdBytes =
  let stage = root / "stage"
  createDir(stage / "bin")
  writeFile(stage / "bin" / "tool", "a tool's bytes\n")
  let hint = StoreReceiptHint(adapter: "path", packageName: "pkg",
    version: "1.0", declaredExecutablePath: "bin/tool",
    lockIdentity: "corrupt-index-test")
  realizeDirectoryAsPrefix(s, stage, hint).prefixId

proc settleWal(indexPath: string) =
  ## Fold the write-ahead log into the main file, so the header written
  ## below is the one SQLite reads, not a newer copy of page 1 in the log.
  var db = sqlite3_binding.open(indexPath)
  db.exec("PRAGMA wal_checkpoint(TRUNCATE)")
  db.close()

proc damageFreelistCount(indexPath: string) =
  ## Bytes 36..39 of an SQLite file are the big-endian count of free-list
  ## pages. Claiming free pages the file does not have is a structural
  ## inconsistency that `quick_check` reports.
  var f = system.open(indexPath, fmReadWriteExisting)
  defer: f.close()
  f.setFilePos(36)
  let claimed = [0'u8, 0'u8, 0'u8, 7'u8]
  doAssert f.writeBytes(claimed, 0, claimed.len) == claimed.len

suite "a corrupt store index is refused on open":

  test "an index whose structure quick_check rejects raises EStoreIndexCorrupt":
    let root = createTempDir("repro-corrupt-index-", "")
    defer:
      try: removeDir(extendedPath(root))
      except OSError: discard
    let storeRoot = root / "store"
    var indexPath = ""
    block:
      var s = openStore(storeRoot)
      indexPath = s.indexPath
      discard s.realizeOne(root)
      s.close()
    settleWal(indexPath)
    # Control: the undamaged index opens, and is the store that was written.
    block:
      var s = openStore(storeRoot)
      check s.listPrefixes().len == 1
      s.close()
    settleWal(indexPath)
    damageFreelistCount(indexPath)
    expect EStoreIndexCorrupt:
      var s = openStore(storeRoot)
      s.close()
