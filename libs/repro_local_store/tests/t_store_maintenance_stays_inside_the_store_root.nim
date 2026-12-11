## Store maintenance -- `gc`, `gcPrefix`, the budget GC and `recover` --
## acts only inside the store root.
##
## The paths it acts on come from `index.db` (a prefix's `realized_path`)
## and from listing `prefixes/`, and whoever can write the store root can
## write both. Each case plants one path that leads out of the root -- a
## `realized_path` with `..` in it, a package directory that is a symbolic
## link, a prefix path that is one -- next to a directory outside the store,
## runs the maintenance, and checks three things: the outside directory is
## untouched, nothing of it reached `gc/pending-deletion/`, and the run
## reported what it left alone.
##
## A prefix is quarantined by rename only. A prefix on another filesystem
## than `gc/pending-deletion/` must stay where it is, with its row, and must
## not be copied into the quarantine and deleted.
##
## MOCK POLICY: the only simulated failure is the cross-filesystem rename
## (`renameFailureHook`; a test cannot mount a filesystem inside its store).
## Everything else runs a real `Store` on a real temporary directory.

import std/[algorithm, os, sequtils, strutils, tempfiles, unittest]

from repro_core/paths import extendedPath

import repro_core
import repro_local_store
import repro_local_store/budget_gc

type Fixture = object
  root: string
  storeRoot: string
  outside: string
  store: Store

proc openFixture(tag: string): Fixture =
  let root = createTempDir("repro-store-contained-" & tag & "-", "")
  result = Fixture(root: root, storeRoot: root / "store",
    outside: root / "outside")
  createDir(result.outside / "kept" / "sub")
  writeFile(result.outside / "kept" / "keep.txt", "not the store's")
  writeFile(result.outside / "kept" / "sub" / "deep.txt", "nor this")
  result.store = openStore(result.storeRoot)

proc closeFixture(f: var Fixture) =
  close(f.store)
  try: removeDir(extendedPath(f.root))
  except OSError: discard

proc outsideIntact(f: Fixture): bool =
  ## The directory outside the store is where it was, with what it held.
  try:
    readFile(f.outside / "kept" / "keep.txt") == "not the store's" and
      readFile(f.outside / "kept" / "sub" / "deep.txt") == "nor this"
  except IOError:
    false

proc pendingNames(f: Fixture): seq[string] =
  for _, path in walkDir(f.store.gcPendingRoot):
    result.add(extractFilename(path))

proc nothingOfItIsPending(f: Fixture): bool =
  ## Neither moved nor copied into the store's quarantine.
  for path in walkDirRec(f.store.gcPendingRoot):
    if extractFilename(path) in ["keep.txt", "deep.txt"]:
      return false
  true

proc realize(f: var Fixture; name: string): PrefixIdBytes =
  let stage = f.root / "stage" / name
  createDir(extendedPath(stage / "bin"))
  writeFile(stage / "bin" / "tool", name & " payload " & repeat('x', 4096))
  let hint = StoreReceiptHint(adapter: "path", packageName: name,
    version: "1.0", declaredExecutablePath: "bin/tool",
    lockIdentity: "contained-test")
  realizeDirectoryAsPrefix(f.store, stage, hint).prefixId

proc repoint(f: var Fixture; id: PrefixIdBytes; path: string) =
  ## Write a `realized_path` straight into the index, as anything that can
  ## write the store root can.
  var u = f.store.db.prepare(
    "UPDATE prefixes SET realized_path = ? WHERE prefix_id = ?")
  u.bindText(1, path)
  u.bindBlob(2, id)
  discard u.step()
  u.finalize()

proc rowCount(f: Fixture): int64 =
  var q = f.store.db.prepare("SELECT COUNT(*) FROM prefixes")
  defer: q.finalize()
  discard q.step()
  q.columnInt(0)

proc captureCorruptRows(lines: ref seq[string]) =
  corruptRowLogHook = proc (message: string) = lines[].add(message)

proc tinyBudget(): BudgetGcPolicy =
  ## Over budget whatever the store holds, so every candidate is tried.
  BudgetGcPolicy(budgetBytes: 1, targetBytes: 1)

suite "a realized_path that leads out of the store root is never acted on":
  test "gc, gcPrefix, the budget GC and recover leave the directory it names alone":
    var f = openFixture("dotdot")
    defer: closeFixture(f)
    var logged = new seq[string]
    captureCorruptRows(logged)
    defer: corruptRowLogHook = nil
    # Each folds to `<tmp>/outside/kept` once joined to the store root,
    # except the absolute one, which no store-relative path may be.
    let bad = @["../outside/kept", "prefixes/../../outside/kept",
      "prefixes/pkg/../../../outside/kept", f.outside / "kept"]
    var ids: seq[PrefixIdBytes]
    for i, path in bad:
      let id = f.realize("pkg" & $i)
      f.repoint(id, path)
      ids.add(id)
    check f.rowCount() == bad.len

    # Every reader skips the rows and reports each one once.
    for id in ids:
      check not f.store.lookupPrefix(id).found
    check f.store.listPrefixes().len == 0
    check f.store.deadSet().len == 0
    check f.store.prefixUsage().len == 0
    check f.store.corruptPrefixRows().len == bad.len
    check logged[].len == bad.len
    check logged[].allIt("realized_path" in it and "recover" in it)

    let report = f.store.gc(graceSeconds = 0)
    check f.outsideIntact()
    check f.nothingOfItIsPending()
    check report.quarantined.len == 0
    check report.corruptRows.len == bad.len
    check f.rowCount() == bad.len

    for id in ids:
      let r = f.store.gcPrefix(id, graceSeconds = 0)
      check not r.found
      check r.quarantinedPath.len == 0
    check f.outsideIntact()

    let budget = budgetGc(f.storeRoot, tinyBudget())
    check f.outsideIntact()
    check f.nothingOfItIsPending()
    check budget.corruptRows.len == bad.len
    check budget.evicted.allIt(it.kind != bokPrefix)

    # Recovery drops the rows without acting on their paths, and indexes
    # the prefixes they were taken from again, where they lie.
    let recovered = f.store.recover()
    check f.outsideIntact()
    check f.nothingOfItIsPending()
    check recovered.droppedCorruptRows.len == bad.len
    check f.store.corruptPrefixRows().len == 0
    check recovered.reinsertedPrefixes.len == bad.len
    for id in ids:
      let again = f.store.lookupPrefix(id)
      check again.found
      check again.row.realizedPath.startsWith("prefixes/pkg")
    check f.store.listAudit().anyIt(it.action == "corrupt" and
      "dropped" in it.reason)

suite "a symbolic link under prefixes/ is never followed":
  test "a package directory that is a link: nothing reaches what it leads to":
    var f = openFixture("pkglink")
    defer: closeFixture(f)
    createSymlink(f.outside, f.store.prefixesRoot / "linked")
    let id = f.realize("real")
    f.repoint(id, "prefixes/linked/kept")
    # The row has the store's shape; only the filesystem says it leads out.
    check f.store.lookupPrefix(id).found

    let report = f.store.gc(graceSeconds = 0)
    check f.outsideIntact()
    check f.nothingOfItIsPending()
    check report.quarantined.len == 0
    check report.notContained.len == 1
    check report.notContained.anyIt("symbolic link" in it)
    check f.store.lookupPrefix(id).found

    let r = f.store.gcPrefix(id, graceSeconds = 0)
    check r.found
    check r.notContained
    check not r.refused
    check r.quarantinedPath.len == 0
    check f.outsideIntact()
    check f.store.listAudit().anyIt(it.action == "corrupt" and
      "not collected" in it.reason)

    let budget = budgetGc(f.storeRoot, tinyBudget())
    check f.outsideIntact()
    check f.nothingOfItIsPending()
    check budget.notContained.len == 1
    check budget.evicted.allIt(it.id != "prefixes/linked/kept")

    # The outside directory has no receipt: recovery, had it followed the
    # link, would have moved it into the store's quarantine.
    let recovered = f.store.recover()
    check f.outsideIntact()
    check f.nothingOfItIsPending()
    check "prefixes/linked" in recovered.skippedLinks
    check recovered.quarantinedPrefixes.len == 0
    check symlinkExists(f.store.prefixesRoot / "linked")

  test "a prefix path that is a link: the link and what it leads to are left alone":
    var f = openFixture("leaflink")
    defer: closeFixture(f)
    let id = f.realize("real")
    createDir(f.store.prefixesRoot / "pkg")
    createSymlink(f.outside / "kept", f.store.prefixesRoot / "pkg" / "leaf")
    f.repoint(id, "prefixes/pkg/leaf")

    let report = f.store.gc(graceSeconds = 0)
    check report.quarantined.len == 0
    check report.notContained.len == 1
    check f.store.lookupPrefix(id).found

    let r = f.store.gcPrefix(id, graceSeconds = 0)
    check r.notContained
    check r.quarantinedPath.len == 0

    let budget = budgetGc(f.storeRoot, tinyBudget())
    check budget.notContained.len == 1

    let recovered = f.store.recover()
    check "prefixes/pkg/leaf" in recovered.skippedLinks
    check recovered.quarantinedPrefixes.len == 0
    check f.outsideIntact()
    check f.nothingOfItIsPending()
    check symlinkExists(f.store.prefixesRoot / "pkg" / "leaf")

  test "prefixes/ itself a link: recover lists nothing through it":
    var f = openFixture("rootlink")
    defer: closeFixture(f)
    close(f.store)
    removeDir(f.storeRoot / "prefixes")
    createDir(f.outside / "elsewhere" / "pkg")
    moveDir(f.outside / "kept", f.outside / "elsewhere" / "pkg" / "kept")
    createSymlink(f.outside / "elsewhere", f.storeRoot / "prefixes")
    f.store = openStore(f.storeRoot)
    let recovered = f.store.recover()
    check "prefixes" in recovered.skippedLinks
    check recovered.quarantinedPrefixes.len == 0
    check fileExists(f.outside / "elsewhere" / "pkg" / "kept" / "keep.txt")
    check f.pendingNames().len == 0

suite "a prefix is quarantined by rename only":
  test "a prefix on another filesystem stays where it is, keeps its row, and is not copied":
    var f = openFixture("xdev")
    defer: closeFixture(f)
    let id = f.realize("far")
    let dir = f.store.absolutePrefixPath(f.store.lookupPrefix(id).row.realizedPath)
    let before = toSeq(walkDirRec(dir, relative = true)).sorted
    check before.len > 0
    renameFailureHook = proc (src, dst: string): OSErrorCode =
      CrossDeviceErrorCode
    defer: renameFailureHook = nil

    let report = f.store.gc(graceSeconds = 0)
    check report.quarantined.len == 0
    check report.deferred.len == 1
    check report.deferred.anyIt("different filesystems" in it)
    check dirExists(dir)
    check toSeq(walkDirRec(dir, relative = true)).sorted == before
    check f.pendingNames().len == 0
    check f.store.lookupPrefix(id).found

    let r = f.store.gcPrefix(id, graceSeconds = 0)
    check r.found
    check r.deferred
    check not r.notContained
    check r.quarantinedPath.len == 0
    check dirExists(dir)
    check f.pendingNames().len == 0
    check f.store.listAudit().anyIt(it.action == "quarantine" and
      "quarantine deferred" in it.reason and
      "different filesystems" in it.reason)

    let budget = budgetGc(f.storeRoot, tinyBudget())
    check budget.deferred.len == 1
    check budget.evicted.allIt(it.kind != bokPrefix)
    check dirExists(dir)
    check f.pendingNames().len == 0

    # Once the rename can happen, the same collection goes ahead.
    renameFailureHook = nil
    let again = f.store.gc(graceSeconds = 0)
    check again.quarantined.len == 1
    check not dirExists(dir)
    check not f.store.lookupPrefix(id).found
