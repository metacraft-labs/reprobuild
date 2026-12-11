## An index row whose `prefix_id` or `receipt_digest` is not 32 bytes is a
## corrupt row, not a crash.
##
## The store copied a fixed 32 bytes out of each of those blobs. A shorter
## one raised `IndexDefect`, which no `except CatchableError` catches, and
## `lookupPrefix` -- the first thing `realizePrefix` does -- reads the row:
## one short `receipt_digest` on a prefix every build uses stopped every
## build, and `repro store list`, `gc`, the budget GC and `recover` with it.
## Now each reader skips and reports such a row, a collection leaves it
## alone, and `recover` drops it and indexes the prefix again from its
## receipt. The id columns of `root_holds_prefix`, `prefix_references` and
## `gc_audit` are read the same way.
##
## MOCK POLICY: none. Real `Store`s on real temporary directories; the
## damage is written into `index.db` with SQL.

import std/[os, sequtils, strutils, tempfiles, unittest]

from repro_core/paths import extendedPath

import repro_core
import repro_local_store
import repro_local_store/budget_gc

type Fixture = object
  root: string
  storeRoot: string
  store: Store

proc openFixture(tag: string): Fixture =
  let root = createTempDir("repro-store-digest-length-" & tag & "-", "")
  result = Fixture(root: root, storeRoot: root / "store")
  result.store = openStore(result.storeRoot)

proc closeFixture(f: var Fixture) =
  close(f.store)
  try: removeDir(extendedPath(f.root))
  except OSError: discard

proc realize(f: var Fixture; name: string): RealizeResult =
  ## Realize the prefix `name` from a stage that is the same every time.
  let stage = f.root / "stage" / name
  if not dirExists(stage / "bin"):
    createDir(stage / "bin")
    writeFile(stage / "bin" / "tool", name & " payload")
  realizeDirectoryAsPrefix(f.store, stage, StoreReceiptHint(adapter: "path",
    packageName: name, version: "1.0", declaredExecutablePath: "bin/tool",
    lockIdentity: "digest-length-test"))

proc blobOf(length: int): seq[byte] =
  for i in 0 ..< length:
    result.add(byte(i + 1))

proc setRowBlob(f: var Fixture; column: string; id: PrefixIdBytes;
                value: seq[byte]) =
  ## Overwrite one blob column of `id`'s row of `prefixes`. Written as a
  ## literal: an empty `openArray` binds as NULL, not as an empty blob.
  f.store.db.exec("UPDATE prefixes SET " & column & " = x'" & hexOf(value) &
    "' WHERE prefix_id = x'" & prefixIdHex(id) & "'")

proc rowCount(f: Fixture): int64 =
  var q = f.store.db.prepare("SELECT COUNT(*) FROM prefixes")
  defer: q.finalize()
  discard q.step()
  q.columnInt(0)

proc toolOf(r: RealizeResult): string =
  readFile(r.absolutePath / "bin" / "tool")

proc captureCorruptRows(lines: ref seq[string]) =
  corruptRowLogHook = proc (message: string) = lines[].add(message)

proc tinyBudget(): BudgetGcPolicy =
  ## Over budget whatever the store holds, so every candidate is tried.
  BudgetGcPolicy(budgetBytes: 1, targetBytes: 1)

suite "a receipt_digest that is not 32 bytes":
  test "on a prefix every build uses: nothing crashes, and recover repairs the index":
    var f = openFixture("common")
    defer: closeFixture(f)
    var logged = new seq[string]
    captureCorruptRows(logged)
    defer: corruptRowLogHook = nil
    let common = f.realize("common")
    let other = f.realize("other")
    f.store.registerRoot("profile", rkProfile)
    f.store.attachPrefixToRoot("profile", common.prefixId)
    f.store.registerRoot("workspace", rkWorkspace)
    f.store.attachPrefixToRoot("workspace", other.prefixId)
    check f.store.recordPrefixReference(other.prefixId, common.prefixId)
    let digest = f.store.lookupPrefix(common.prefixId).row.receiptDigest
    f.setRowBlob("receipt_digest", common.prefixId, blobOf(31))

    # The readers skip the row and report it once.
    check not f.store.lookupPrefix(common.prefixId).found
    check f.store.listPrefixes().mapIt(it.packageName) == @["other"]
    check not f.store.lookupPrefixByRealizedPath(common.relativePath).found
    check f.store.prefixUsage().mapIt(it.row.packageName) == @["other"]
    let corrupt = f.store.corruptPrefixRows()
    check corrupt.len == 1
    check corrupt.allIt("receipt_digest" in it.why and "31 bytes" in it.why)
    check logged[].len == 1
    check logged[].allIt("receipt_digest" in it and "recover" in it)

    # What a build does first: realizing the prefix again completes, and the
    # tree it hands back is the prefix's.
    let again = f.realize("common")
    check again.prefixId == common.prefixId
    check again.toolOf() == "common payload"

    # The collections leave the row and its tree alone and report it.
    let report = f.store.gc(graceSeconds = 0)
    check report.corruptRows.len == 1
    check report.quarantined.len == 0
    check dirExists(common.absolutePath)
    # Named, it is refused: a root holds it, whatever its row says.
    let one = f.store.gcPrefix(common.prefixId, graceSeconds = 0)
    check one.refused
    check one.quarantinedPath.len == 0
    let budget = budgetGc(f.storeRoot, tinyBudget())
    check budget.corruptRows.len == 1
    check dirExists(common.absolutePath)
    check f.rowCount() == 2

    # Recovery drops the row and indexes the prefix again from its receipt.
    let recovered = f.store.recover()
    check recovered.droppedCorruptRows.len == 1
    check recovered.droppedCorruptRows.allIt("receipt_digest" in it)
    check common.absolutePath in recovered.reinsertedPrefixes
    check f.store.corruptPrefixRows().len == 0
    let repaired = f.store.lookupPrefix(common.prefixId)
    check repaired.found
    check repaired.row.receiptDigest == digest
    check repaired.row.realizedPath == common.relativePath
    check f.store.listPrefixes().len == 2
    check f.realize("common").toolOf() == "common payload"

  test "of any other length: empty, one byte, 33 bytes":
    for length in [0, 1, 33]:
      checkpoint("receipt_digest of " & $length & " bytes")
      var f = openFixture("len" & $length)
      defer: closeFixture(f)
      var logged = new seq[string]
      captureCorruptRows(logged)
      defer: corruptRowLogHook = nil
      let p = f.realize("tool")
      f.setRowBlob("receipt_digest", p.prefixId, blobOf(length))
      check not f.store.lookupPrefix(p.prefixId).found
      check f.store.listPrefixes().len == 0
      let corrupt = f.store.corruptPrefixRows()
      check corrupt.len == 1
      check corrupt.allIt($length & " bytes" in it.why)
      check f.store.gc(graceSeconds = 0).corruptRows.len == 1
      check dirExists(p.absolutePath)
      check f.store.recover().droppedCorruptRows.len == 1
      check f.store.lookupPrefix(p.prefixId).found

suite "a prefix_id that is not 32 bytes":
  test "the row is skipped, left alone by the GCs, and dropped by recover":
    var f = openFixture("prefix-id")
    defer: closeFixture(f)
    var logged = new seq[string]
    captureCorruptRows(logged)
    defer: corruptRowLogHook = nil
    let p = f.realize("tool")
    f.setRowBlob("prefix_id", p.prefixId, blobOf(31))
    check not f.store.lookupPrefix(p.prefixId).found
    check f.store.listPrefixes().len == 0
    check f.store.deadSet().len == 0
    check f.store.corruptPrefixRows().allIt("prefix_id" in it.why)
    check logged[].allIt("prefix_id" in it)

    check f.realize("tool").toolOf() == "tool payload"
    check f.store.gc(graceSeconds = 0).corruptRows.len == 1
    check budgetGc(f.storeRoot, tinyBudget()).corruptRows.len == 1
    check dirExists(p.absolutePath)

    let recovered = f.store.recover()
    check recovered.droppedCorruptRows.len == 1
    check f.store.corruptPrefixRows().len == 0
    check f.store.lookupPrefix(p.prefixId).found
    check f.rowCount() == 1

suite "an id column of the wrong length elsewhere in the index":
  test "holds, references and audit rows are read without it":
    var f = openFixture("id-columns")
    defer: closeFixture(f)
    let a = f.realize("a")
    let b = f.realize("b")
    f.store.registerRoot("profile", rkProfile)
    f.store.attachPrefixToRoot("profile", a.prefixId)
    check f.store.recordPrefixReference(a.prefixId, b.prefixId)
    # A short id cannot name a row of `prefixes`; write it past the foreign
    # keys, as a damaged index would hold it.
    let short = "x'" & repeat("ab", 31) & "'"
    f.store.db.exec("PRAGMA foreign_keys = OFF")
    f.store.db.exec("INSERT INTO root_holds_prefix (root_id, prefix_id) " &
      "VALUES ('profile', " & short & ")")
    f.store.db.exec("INSERT INTO prefix_references (prefix_id, referenced_id) " &
      "VALUES (" & short & ", x'" & prefixIdHex(b.prefixId) & "')")
    f.store.db.exec("INSERT INTO prefix_references (prefix_id, referenced_id) " &
      "VALUES (x'" & prefixIdHex(a.prefixId) & "', " & short & ")")
    f.store.db.exec("INSERT INTO gc_audit (timestamp, action, prefix_id, " &
      "reason) VALUES (0, 'corrupt', " & short & ", 'a short id')")
    f.store.db.exec("PRAGMA foreign_keys = ON")

    check f.store.prefixesHeldByRoot("profile") == @[a.prefixId]
    check f.store.prefixReferences(a.prefixId) == @[b.prefixId]
    check f.store.prefixReferrers(b.prefixId) == @[a.prefixId]
    check f.store.listPrefixReferences() == @[(prefixId: a.prefixId,
      referencedId: b.prefixId)]
    let audit = f.store.listAudit().filterIt(it.reason == "a short id")
    check audit.len == 1
    check audit.allIt(not it.hasPrefixId)
    # Neither collection is stopped by them, and the held and referenced
    # prefixes stay.
    discard f.store.gc(graceSeconds = 0)
    discard budgetGc(f.storeRoot, tinyBudget())
    check f.store.lookupPrefix(a.prefixId).found
    check f.store.lookupPrefix(b.prefixId).found
