## `recover` drops a corrupt index row and indexes the prefix again from its
## receipt; what the row's roots held and the references between it and
## other prefixes are recorded again with it.
##
## Both `root_holds_prefix` and `prefix_references` cascade from
## `prefixes`, so dropping a row deleted its holds and references. The
## prefix came back from its receipt unheld, and so did anything only its
## references kept: the next collection removed a prefix a root still
## named, and its dependencies with it.
##
## MOCK POLICY: none. Real `Store`s on real temporary directories; the
## damage is written into `index.db` with SQL.

import std/[os, sequtils, strutils, tempfiles, unittest]

from repro_core/paths import extendedPath

import repro_core
import repro_local_store

type Fixture = object
  root: string
  storeRoot: string
  store: Store

proc openFixture(tag: string): Fixture =
  let root = createTempDir("repro-store-recover-keeps-" & tag & "-", "")
  result = Fixture(root: root, storeRoot: root / "store")
  result.store = openStore(result.storeRoot)

proc closeFixture(f: var Fixture) =
  close(f.store)
  try: removeDir(extendedPath(f.root))
  except OSError: discard

proc realize(f: var Fixture; name: string): RealizeResult =
  let stage = f.root / "stage" / name
  createDir(stage / "bin")
  writeFile(stage / "bin" / "tool", name & " payload")
  realizeDirectoryAsPrefix(f.store, stage, StoreReceiptHint(adapter: "path",
    packageName: name, version: "1.0", declaredExecutablePath: "bin/tool",
    lockIdentity: "recover-keeps-test"))

proc shortenReceiptDigest(f: var Fixture; id: PrefixIdBytes) =
  f.store.db.exec("UPDATE prefixes SET receipt_digest = x'" &
    repeat("ab", 31) & "' WHERE prefix_id = x'" & prefixIdHex(id) & "'")

suite "recover keeps the holds and references of a row it drops":
  test "a held prefix and what it references survive the next collection":
    var f = openFixture("held")
    defer: closeFixture(f)
    let common = f.realize("common")
    let dep = f.realize("dep")
    let other = f.realize("other")
    f.store.registerRoot("profile", rkProfile)
    f.store.attachPrefixToRoot("profile", common.prefixId)
    f.store.registerRoot("workspace", rkWorkspace)
    f.store.attachPrefixToRoot("workspace", other.prefixId)
    # `dep` is kept only by `common`'s reference to it.
    check f.store.recordPrefixReference(common.prefixId, dep.prefixId)
    check f.store.recordPrefixReference(other.prefixId, common.prefixId)
    f.shortenReceiptDigest(common.prefixId)
    check f.store.corruptPrefixRows().len == 1

    let report = f.store.recover()
    check report.droppedCorruptRows.len == 1
    check common.absolutePath in report.reinsertedPrefixes
    check f.store.lookupPrefix(common.prefixId).found
    check f.store.rootsHolding(common.prefixId) == @["profile"]
    check f.store.prefixReferences(common.prefixId) == @[dep.prefixId]
    check f.store.prefixReferrers(common.prefixId) == @[other.prefixId]
    check f.store.listAudit().anyIt(it.action == "restore" and
      "recorded again" in it.reason and "profile" in it.reason)

    # Nothing is collectable: `common` is held, `dep` referenced by it.
    check f.store.deadSet().len == 0
    let gcReport = f.store.gc(graceSeconds = 0)
    check gcReport.quarantined.len == 0
    for r in [common, dep, other]:
      check f.store.lookupPrefix(r.prefixId).found
      check dirExists(r.absolutePath)

  test "two dropped rows that reference each other keep the reference":
    var f = openFixture("both")
    defer: closeFixture(f)
    let app = f.realize("app")
    let lib = f.realize("lib")
    f.store.registerRoot("profile", rkProfile)
    f.store.attachPrefixToRoot("profile", app.prefixId)
    check f.store.recordPrefixReference(app.prefixId, lib.prefixId)
    f.shortenReceiptDigest(app.prefixId)
    f.shortenReceiptDigest(lib.prefixId)
    let report = f.store.recover()
    check report.droppedCorruptRows.len == 2
    check f.store.rootsHolding(app.prefixId) == @["profile"]
    check f.store.prefixReferences(app.prefixId) == @[lib.prefixId]
    check f.store.deadSet().len == 0
    discard f.store.gc(graceSeconds = 0)
    check dirExists(lib.absolutePath)
    check f.store.lookupPrefix(lib.prefixId).found

  test "a dropped row whose prefix is not on disk: the loss is audited":
    var f = openFixture("tree-gone")
    defer: closeFixture(f)
    let p = f.realize("tool")
    f.store.registerRoot("profile", rkProfile)
    f.store.attachPrefixToRoot("profile", p.prefixId)
    f.shortenReceiptDigest(p.prefixId)
    removeDir(p.absolutePath)
    let report = f.store.recover()
    check report.droppedCorruptRows.len == 1
    check report.reinsertedPrefixes.len == 0
    check not f.store.lookupPrefix(p.prefixId).found
    check f.store.listAudit().anyIt(it.action == "corrupt" and
      "not indexed again" in it.reason and "profile" in it.reason)
