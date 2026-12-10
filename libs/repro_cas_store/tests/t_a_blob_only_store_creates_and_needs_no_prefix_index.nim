## A blob-only (Layer-1) CAS store neither creates nor needs the prefix
## store's index.
##
## The property. `repro_cas_store` is the content-addressed blob layer: put,
## get, verify, path, gc over `cas/`. It knows nothing about prefixes, roots,
## receipts or generations, and it does not depend on the prefix (Layer-2)
## store. So:
##   * opening a blob store in a fresh directory and putting a blob leaves no
##     Layer-2 state behind: no SQLite `index.db` (nor its `-wal` / `-shm`
##     sidecars), no `prefixes/`, no `gc/`. (A staging directory for blob
##     writes is the blob layer's own business and is not judged here.)
##   * a blob that is on disk and intact is readable through a writable
##     blob-store handle whatever lies at `<root>/index.db`: a damaged or
##     foreign prefix index is not the blob layer's input, so it must not
##     fail the blob read.
## The control suite runs the same sequences without the planted file and
## reads the same blob through the index-free read-only view, so a red result
## here cannot come from the fixture.
##
## MOCK POLICY: none. Every case runs the production `openCasStore`,
## `casPut`, `casGet` and `close` on a real temporary directory; the only
## hostile input is a non-SQLite file written at `<root>/index.db`.

import std/[algorithm, os, strutils, tempfiles, unittest]

from repro_core/paths import extendedPath

import repro_cas_store

const Payload = "a blob the blob layer owns\n"
const PrefixLayerEntries = ["index.db", "index.db-wal", "index.db-shm",
                            "index.db-journal", "prefixes", "gc"]

proc payloadBytes(): seq[byte] =
  for ch in Payload: result.add(byte(ord(ch)))

proc entriesOf(dir: string): seq[string] =
  for _, entry in walkDir(dir, relative = true):
    result.add(entry)
  result.sort()

proc prefixLayerEntriesIn(dir: string): seq[string] =
  for entry in entriesOf(dir):
    if entry in PrefixLayerEntries:
      result.add(entry)

proc putOneBlob(root: string): ContentHash =
  var cas = openCasStore(root)
  defer: cas.close()
  result = cas.casPut(payloadBytes())

proc plantForeignIndex(root: string) =
  ## The hostile input: whatever sits at `<root>/index.db` is not a SQLite
  ## database (a truncated copy, another tool's file, a disk error).
  for sidecar in ["index.db-wal", "index.db-shm", "index.db-journal"]:
    if fileExists(root / sidecar): removeFile(root / sidecar)
  writeFile(root / "index.db", "this is not a SQLite database\n".repeat(64))

proc readThroughWritableHandle(root: string; h: ContentHash):
    tuple[bytes: seq[byte]; error: string] =
  try:
    var cas = openCasStore(root)
    defer: cas.close()
    result.bytes = cas.casGet(h)
  except CatchableError as err:
    result.error = $err.name & ": " & err.msg

proc readThroughIndexFreeView(root: string; h: ContentHash): seq[byte] =
  var view = openCasStoreReadOnly(root)
  defer: view.close()
  view.casGet(h)

suite "a blob-only store creates and needs no prefix index":
  test "opening a blob store and putting a blob leaves no prefix-layer state":
    let dir = createTempDir("repro-cas-layer1-", "")
    defer:
      try: removeDir(extendedPath(dir)) except OSError: discard
    let root = dir / "store"
    let h = putOneBlob(root)
    doAssert readThroughIndexFreeView(root, h) == payloadBytes(),
      "SETUP: the blob was not stored"
    let leaked = prefixLayerEntriesIn(root)
    checkpoint("the blob store root holds " & $entriesOf(root) &
      "; prefix-layer entries a blob-only open/put created: " & $leaked)
    check leaked.len == 0

  test "an intact blob is read even when index.db is not a SQLite database":
    let dir = createTempDir("repro-cas-layer1-", "")
    defer:
      try: removeDir(extendedPath(dir)) except OSError: discard
    let root = dir / "store"
    let h = putOneBlob(root)
    plantForeignIndex(root)
    doAssert readThroughIndexFreeView(root, h) == payloadBytes(),
      "SETUP: the blob is not intact on disk after planting index.db"
    let got = readThroughWritableHandle(root, h)
    if got.error.len > 0:
      checkpoint("openCasStore/casGet raised " & got.error &
        " although the blob " & $h & " is intact on disk")
    check got.error.len == 0
    check got.bytes == payloadBytes()

suite "control: the same sequences without the planted index":
  test "a blob put through a writable handle reads back through both handles":
    let dir = createTempDir("repro-cas-layer1-", "")
    defer:
      try: removeDir(extendedPath(dir)) except OSError: discard
    let root = dir / "store"
    let h = putOneBlob(root)
    check dirExists(root / "cas")
    let got = readThroughWritableHandle(root, h)
    checkpoint("writable handle: " & (if got.error.len > 0: got.error
                                      else: "read " & $got.bytes.len & " bytes"))
    check got.error.len == 0
    check got.bytes == payloadBytes()
    check readThroughIndexFreeView(root, h) == payloadBytes()
