## Reprobuild content-addressed local store (M56 — Local-Content-Addressed-Store.md).
##
## Layout under `<store-root>/`:
##
##   cas/blake3/<aa>/<full-hash>   sharded BLAKE3-256 blobs
##   prefixes/<package>/<version>-<realization-hash>/
##                                  human-friendly realized prefixes
##   index.db                       SQLite store index (WAL mode)
##   tmp/<random>/                  staging dirs for atomic materialization
##   gc/pending-deletion/<name>/    reaped prefixes awaiting unlink
##
## Schema is exactly the four tables in the spec: `prefixes`, `roots`,
## `root_holds_prefix`, `gc_audit`. Schema version is tracked via
## `PRAGMA user_version`.
##
## The store deliberately does NOT use per-prefix lockfiles: the atomic
## `moveFile` of the staging directory plus the `INSERT OR IGNORE INTO
## prefixes(...)` row insert are the on-disk serialization points.
##
## All `cas/` reads verify the BLAKE3-256 digest of the bytes against the
## requested key before returning to the caller — the hash-on-read
## contract from the spec is enforced by `readCasBlob` / `materializeBlob`.

import std/[algorithm, os, sets, strutils, tables, times]

when defined(posix):
  from std/posix import nil
when defined(windows):
  from std/winlean import createSymbolicLinkW, removeDirectoryW

import blake3
import repro_core

from repro_core/link_target import readSymlinkTarget
from repro_core/store_root import userStoreRootOrEmpty
import ./portable_fingerprint
import ./prefix_paths
import ./realization_hash
import ./receipt_codec
import ./prefix_location
import ./contained_paths
export prefix_paths
export realization_hash
export receipt_codec
export prefix_location
export contained_paths
# The pure path-arithmetic half of the store (``PrefixIdBytes``,
# ``prefixRelativePath``, ``casBlobRelative``, ...) lives in its own
# dependency-free module so non-store callers — notably
# ``repro_project_dsl/install_mirror_resolver``, which sits in the import
# closure of every profile compile — can use the naming contract without
# pulling in SQLite and the shm index. Re-exported here so every existing
# ``repro_local_store`` consumer is unaffected.

import ./sqlite3_binding
# We use the binding's public symbols unqualified throughout. They are
# all `sqlite3_*` named or prefixed (`SqliteOk`, `Database`, ...) so
# there is no name conflict with the rest of `repro_local_store`.

import ./link_capability
export link_capability
# Local-CAS-Hardlink-Materialization M0's filesystem model and probe.
# ``storeCasFileBlobDetailed`` below (M2) is the ingest-side production
# caller: it adopts a source file by clone/link instead of streaming a
# second full copy of it into the store. Re-exported so a Layer-2 caller
# that reads a ``CasIngestOutcome.mechanism`` has the enum in scope; the
# Layer-1 facade re-exports the same module directly.

# ---------------------------------------------------------------------------
# Public types and errors
# ---------------------------------------------------------------------------

type
  EStoreSchemaTooNew* = object of StoreError
    ## The on-disk `index.db` has a `PRAGMA user_version` higher than the
    ## one this build of Reprobuild understands. Refuses to write.

  EStoreIndexCorrupt* = object of StoreError
    ## `PRAGMA quick_check` returned anything other than `ok` at open.

  EPrefixNotIndexed* = object of StoreError
    ## A prefix an operation names has no row in `index.db`: it was never
    ## indexed, or the collector has removed it.

  ECasMissing* = object of StoreError
    ## A blob the caller asked for is not present in `cas/`.

  ECasDigestMismatch* = object of StoreError
    ## A blob's bytes did not hash to the requested BLAKE3-256 key.

  AdapterName* = enum
    ## The on-disk `adapter` column is a free-form text so future
    ## adapters add themselves by name without a schema change, but the
    ## three v1 adapters are enumerated here for type-safe dispatch.
    anUnknown = "unknown"
    anPath = "path"
    anNix = "nix"
    anTarball = "tarball"
    anScoop = "scoop"

  PrefixRow* = object
    ## One row in the `prefixes` table.
    prefixId*: PrefixIdBytes
    packageName*: string
    version*: string
    realizedPath*: string              ## relative to store-root, forward
                                       ## slashes
    adapter*: string
    receiptDigest*: PrefixIdBytes
    createdAtUnix*: int64

  RootKind* = enum
    rkUnknown = "unknown"
    rkProfile = "profile"
    rkWorkspace = "workspace"
    rkSession = "session"
    rkPin = "pin"

  RootRow* = object
    rootId*: string
    kind*: string
    holderUid*: int64
    hasHolderUid*: bool
    ttlSeconds*: int64
    hasTtl*: bool
    createdAtUnix*: int64

  GcAction* = enum
    gaQuarantine = "quarantine"
    gaReclaim = "reclaim"
    gaRestore = "restore"
    gaRefuse = "refuse"
      ## A TARGETED collection was asked for a prefix a root still holds.
      ## Audited rather than merely returned, because "the GC declined to
      ## delete something" is exactly the event an operator later wants
      ## to find when a store did not shrink.
    gaExpire = "expire"
      ## A root whose `ttl_seconds` had elapsed was deleted, releasing what
      ## it held. See `expireRoots`.
    gaBudget = "budget"
      ## One summary row per `repro store gc --budget` run that evicted
      ## something: what it measured, what it took and what it could not.
    gaCorrupt = "corrupt"
      ## Store maintenance met something it does not act on: recovery
      ## dropped an index row no reader can use (`dropCorruptPrefixRows`) or
      ## left a symbolic link under `prefixes/` alone, a collection left a
      ## prefix whose path is not a real directory under the store root, or
      ## a sweep found `tmp/` or `gc/pending-deletion/` not a real
      ## directory and listed nothing through it.

  GcPrefixResult* = object
    ## The outcome of collecting ONE named prefix.
    ##
    ## `gc` sweeps whatever is unreachable and says nothing about what it
    ## left alone, which is the right shape for a sweep and the wrong
    ## shape for "delete this entry". A caller naming an entry needs to be
    ## told NO, and told by whom — and the distinction between "refused"
    ## and "there was nothing there" must not collapse into a single
    ## silent success.
    refused*: bool
    holdingRoots*: seq[string]
      ## The roots keeping it alive. `refused` is set when this or
      ## `referencedBy` is non-empty.
    referencedBy*: seq[string]
      ## The store-relative paths of the indexed prefixes that reference it
      ## (`recordPrefixReference`), which keep it alive as long as they are
      ## indexed themselves.
    found*: bool
      ## False when the prefix is not indexed at all.
    quarantinedPath*: string
      ## Where the tree was moved. Empty when refused or not found.
    reclaimed*: bool
      ## True when the quarantined tree was also unlinked, i.e. the grace
      ## had already elapsed for an earlier quarantine of the same path.
    notContained*: bool
      ## The row's path is not a real directory under the store root: a
      ## component of it is a symbolic link, or the prefix path is one.
      ## Nothing was moved and the row is kept; `reason` says why.
    deferred*: bool
      ## The directory could not be moved this time (it lies on another
      ## filesystem than `gc/pending-deletion/`, or the rename failed
      ## otherwise). Nothing was moved and the row is kept; `reason` says
      ## why.
    reason*: string

  GcAuditRow* = object
    auditId*: int64
    timestampUnix*: int64
    action*: string
    prefixId*: PrefixIdBytes
    hasPrefixId*: bool
    reason*: string

  GcReport* = object
    ## Returned by `gc` so callers (the CLI command, tests) can inspect
    ## which prefixes moved and which were unlinked.
    quarantined*: seq[PrefixRow]
    quarantinedPaths*: seq[string]
    reclaimed*: seq[string]
    notContained*: seq[string]
      ## Unreachable prefixes left where they are because their path is not
      ## a real directory under the store root, as "<realized_path>: <why>".
      ## Their rows are kept.
    deferred*: seq[string]
      ## Unreachable prefixes whose directory could not be moved this run,
      ## as "<realized_path>: <error>" (one on another filesystem, a busy
      ## one). Their rows are kept and the next run tries again.
    corruptRows*: seq[string]
      ## Index rows no reader uses (`corruptPrefixRows`), described.
      ## `recover` drops them.
    graceSeconds*: int
    ranAt*: int64
      ## Unix seconds when `gc` was invoked. Zero means "not invoked,"
      ## non-zero means the eager GC ran (and the per-record sequences
      ## are authoritative). The apply pipeline forwards this into
      ## `ApplyOutcome.gcResult` so callers (and gate 1) can verify
      ## the eager-GC step actually executed.

  StoreReceiptHint* = object
    ## Hint passed to `realizePrefix` so the adapter does not have to
    ## know about receipt envelope details. The store fills in
    ## realization-hash, paths, and timestamps.
    adapter*: string
    packageName*: string
    version*: string
    declaredExecutablePath*: string
    exportedExecutables*: seq[string]
    lockIdentity*: string
    provenanceUrl*: string
    provenanceChecksum*: string
    materializationMechanism*: string
    outputName*: string
      ## Recipe-Val M8: the Nix-style output the realize call is
      ## materialising. Empty = legacy single-output realize (the
      ## v1 path); non-empty = per-output content-addressed prefix
      ## (the v2 path; the receipt is sealed with this name and
      ## ``outputPrefixes`` for sibling-output discovery).

  MultiOutputSpec* = object
    ## Recipe-Val M8: descriptor passed to :proc:`realizeMultiOutput`
    ## for each per-output staging tree the caller has already laid
    ## out on disk. The store computes a per-output realization hash
    ## (including ``outputName`` AND the BLAKE3 of the staging tree
    ## manifest), publishes each output at its own prefix, and seals
    ## a receipt linking back to all sibling-output prefixes in the
    ## ``outputPrefixes`` table on the first output's receipt.
    outputName*: string                ## "bin" | "man" | "doc" | "dev" | ...
    stagingDir*: string                ## absolute path to the per-output tree

  Store* = object
    root*: string
    casRoot*: string
    prefixesRoot*: string
    tmpRoot*: string
    gcPendingRoot*: string
    indexPath*: string
    db*: Database
    nonce*: uint64

  RecoverReport* = object
    sweptStagingDirs*: seq[string]
    reinsertedPrefixes*: seq[string]
    quarantinedPrefixes*: seq[string]
    droppedCorruptRows*: seq[string]
      ## Index rows recovery deleted because no reader could use them
      ## (`dropCorruptPrefixRows`), described.
    skippedLinks*: seq[string]
      ## Entries under `prefixes/` that are symbolic links, store-relative.
      ## Recovery neither follows nor indexes them.
    quickCheck*: string
    indexRebuilt*: bool
    indexRecoveryReason*: string
    indexQuarantineDir*: string
    quarantinedIndexFiles*: seq[string]

const
  StoreSchemaVersion* = 1
  AdoptedAdapterPrefix* = "adopted:"
    ## The adapter of a receipt written for a prefix the store did not
    ## publish: a directory an earlier layout placed under ``prefixes/``
    ## that a migration verified and adopted where it lies (the apt closure
    ## realiser's v2 prefixes, ``adoptLegacyAptClosurePrefixes``). Its
    ## directory name predates the realization-hash naming, so recovery
    ## checks such a receipt against the path it records instead of the
    ## name its hash would give. Nothing else may write this adapter.
  DefaultGcGraceSeconds* = 5 * 60       ## five minutes per the spec
  PrefixesRelativePath = "prefixes"
  TmpRelativePath = "tmp"
  GcPendingRelativePath* = "gc/pending-deletion"
    ## ``prefixesRoot``, ``tmpRoot`` and ``gcPendingRoot`` relative to the
    ## store root, with forward slashes, for the descriptor-relative
    ## operations of ``contained_paths``.
  LastUseResolutionSeconds* = 24 * 3600
    ## A use of a prefix or a CAS blob is RECORDED at most once per object
    ## per this interval (the `relatime` rule). Last use is an eviction
    ## ORDER, so day resolution is all it needs, and it bounds the index
    ## writes a hot read path can cause to one per object per day.
  StoreBusyTimeoutMs = 30_000
    ## `sqlite3_binding.open`'s default, restored after a use record that
    ## ran without waiting (see `recordUseWithoutWaiting`), and the longest
    ## a fresh store's WAL switch waits for another opener (`switchToWal`).
  StoreFirstOpenPollMs = 20
    ## How often `switchToWal` retries while another opener holds the lock.
  StoreRootEnvVar* = "REPRO_STORE_ROOT"

# ---------------------------------------------------------------------------
# Path helpers
# ---------------------------------------------------------------------------

proc defaultUserStoreRoot*(): string =
  ## OS-XDG style per-user store root: `$REPRO_STORE_ROOT`, else the per-OS
  ## default. The resolution itself is ``repro_core/store_root``'s, shared
  ## with every other reader of the store root (the engine's producer store,
  ## the recipe DSL's catalog lookup) so they cannot disagree.
  result = userStoreRootOrEmpty()
  if result.len == 0:
    when defined(windows):
      raise newException(StoreError,
        "neither LOCALAPPDATA nor USERPROFILE is set; cannot resolve a " &
        "per-user store root on Windows")
    elif defined(macosx):
      raise newException(StoreError,
        "HOME is not set; cannot resolve a per-user store root on macOS")
    else:
      raise newException(StoreError,
        "neither XDG_CACHE_HOME nor HOME is set; cannot resolve a " &
        "per-user store root")

proc resolveStoreRoot*(explicit = ""): string =
  ## Returns the store root with the documented precedence:
  ## explicit CLI override > `$REPRO_STORE_ROOT` > OS default.
  if explicit.len > 0:
    return explicit
  defaultUserStoreRoot()

proc toForwardSlash(value: string): string =
  result = value
  for i in 0 ..< result.len:
    if result[i] == '\\':
      result[i] = '/'

# ``safePathSegment`` / ``hexOf`` / ``prefixIdHex`` / ``realizationDirName``
# / ``prefixRelativePath`` / ``casBlobRelative`` moved to
# ``./prefix_paths`` (re-exported above) so the naming contract is usable
# without the store runtime.

# ---------------------------------------------------------------------------
# Receipt content digest. The receipt type and its binary codec live in
# ``./receipt_codec`` (re-exported above).
# ---------------------------------------------------------------------------

const StoreTreeDigestPrefix* = "tree-v2:"

proc storeTreeDigest*(dir: string): string =
  ## The canonical content digest of a realised prefix (receipt v4,
  ## ``contentDigest``): ``tree-v2:`` and the hex of
  ## ``portable_fingerprint.treeDigestOf`` over ``treeEntries(dir)`` --
  ## every file by its published BLAKE3 content digest and executable bit,
  ## every symbolic link by its target text, every directory by its
  ## presence, sorted by relative path, framed under the domain
  ## ``reprobuild.portable.tree.v2`` -- with the prefix's own receipt left
  ## out, since the receipt is written after the digest and carries it.
  var entries: seq[TreeEntry]
  for e in treeEntries(dir):
    if e.rel != ReceiptFileName: entries.add(e)
  StoreTreeDigestPrefix & treeDigestOf(entries)

# ---------------------------------------------------------------------------
# Realization-hash computation
# ---------------------------------------------------------------------------

proc computeOutputRealizationHash*(packageName, version, adapter,
                                  lockIdentity, declaredExecutablePath: string;
                                  outputName: string;
                                  payload: openArray[byte];
                                  provenanceUrl = "";
                                  provenanceChecksum = "";
                                  extra: openArray[string] = []): PrefixIdBytes =
  ## Recipe-Val M8: per-output content-addressed identity. Same
  ## inputs as :proc:`computeRealizationHash` plus the logical
  ## output name AND the BLAKE3 digest of the per-output payload
  ## bytes. Two outputs of the same package therefore land at
  ## DISTINCT prefix hashes because (a) the output-name discriminator
  ## differs and (b) the payload bytes differ — so changing the
  ## ``man`` output does not invalidate the cached ``bin`` prefix
  ## and vice-versa.
  ##
  ## ``payload`` is hashed in-line into the realization-hash; the
  ## caller is responsible for supplying the canonical byte
  ## representation of the per-output staging tree. Multi-output
  ## realize uses the staging tree's canonical ``storeTreeDigest``
  ## (``tree-v2:``: file content and executable bit, symbolic link
  ## target text, directory presence) as the payload.
  var buf: seq[byte] = @[]
  buf.writeString("reprobuild.realization.v1.multi")
  buf.writeString(adapter)
  buf.writeString(packageName)
  buf.writeString(version)
  buf.writeString(lockIdentity)
  buf.writeString(declaredExecutablePath)
  buf.writeString(provenanceUrl)
  buf.writeString(provenanceChecksum)
  buf.writeString(outputName)
  buf.writeU32Le(uint32(payload.len))
  for b in payload:
    buf.add(b)
  buf.writeU32Le(uint32(extra.len))
  for value in extra:
    buf.writeString(value)
  blake3.digest(buf)

# ---------------------------------------------------------------------------
# Schema
# ---------------------------------------------------------------------------

const SchemaSql = """
CREATE TABLE IF NOT EXISTS prefixes (
    prefix_id BLOB PRIMARY KEY,
    package_name TEXT NOT NULL,
    version TEXT NOT NULL,
    realized_path TEXT NOT NULL UNIQUE,
    adapter TEXT NOT NULL,
    receipt_digest BLOB NOT NULL,
    created_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_prefixes__package_version
    ON prefixes(package_name, version);

CREATE TABLE IF NOT EXISTS roots (
    root_id TEXT PRIMARY KEY,
    kind TEXT NOT NULL,
    holder_uid INTEGER,
    ttl_seconds INTEGER,
    created_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS root_holds_prefix (
    root_id TEXT NOT NULL REFERENCES roots(root_id) ON DELETE CASCADE,
    prefix_id BLOB NOT NULL REFERENCES prefixes(prefix_id) ON DELETE CASCADE,
    PRIMARY KEY (root_id, prefix_id)
);
CREATE INDEX IF NOT EXISTS idx_root_holds_prefix__prefix
    ON root_holds_prefix(prefix_id);

CREATE TABLE IF NOT EXISTS gc_audit (
    audit_id INTEGER PRIMARY KEY AUTOINCREMENT,
    timestamp INTEGER NOT NULL,
    action TEXT NOT NULL,
    prefix_id BLOB,
    reason TEXT
);
"""

proc switchToWal(db: Database) =
  ## `PRAGMA journal_mode = WAL`, waiting for the index lock as long as any
  ## other statement does.
  ##
  ## On an index not yet in WAL mode the switch reads the header and then
  ## upgrades that read lock to a write lock. SQLite never calls the busy
  ## handler for that upgrade while another connection holds the write lock,
  ## because two readers each waiting to upgrade would deadlock; it returns
  ## SQLITE_BUSY at once instead (https://www.sqlite.org/c3ref/busy_handler.html).
  ## So every opener of a fresh store but the first would fail with
  ## "database is locked" without waiting at all. The wait SQLite skips is
  ## done here: the failed attempt has already let its read lock go, and
  ## once the holder's switch commits the header says WAL and the pragma has
  ## nothing left to do. On an index already in WAL mode it takes no lock.
  let deadline = epochTime() + StoreBusyTimeoutMs / 1000
  while true:
    try:
      db.exec("PRAGMA journal_mode = WAL")
      return
    except SqliteError as err:
      if err.code != SqliteBusy or epochTime() >= deadline:
        raise
    sleep(StoreFirstOpenPollMs)

proc initSchema(db: Database) =
  ## Create the schema of a fresh index. Several processes may find the same
  ## fresh index at once; each waits for the index lock, and the first to get
  ## it creates the schema. The rest find `user_version` already set under
  ## the same lock and leave it as it is.
  db.exec("PRAGMA foreign_keys = ON")
  db.switchToWal()
  db.exec("PRAGMA synchronous = NORMAL")
  db.exec("BEGIN IMMEDIATE")
  try:
    let onDiskVersion = db.userVersion()
    if onDiskVersion == 0:
      db.exec(SchemaSql)
      setUserVersion(db, StoreSchemaVersion)
    elif onDiskVersion > StoreSchemaVersion:
      raise newException(EStoreSchemaTooNew,
        "store index.db schema version " & $onDiskVersion &
        " is newer than this Reprobuild build understands (" &
        $StoreSchemaVersion & ")")
    db.exec("COMMIT")
  except CatchableError:
    try: db.exec("ROLLBACK") except CatchableError: discard
    raise

proc ensureUsageColumns(db: Database) =
  ## Shared-Store-Budgeted-Eviction §5: the per-object LAST-USE record and
  ## the cached prefix size the budget GC needs.
  ##
  ## ADDITIVE and therefore NOT a schema-version bump. `user_version` stays
  ## at `StoreSchemaVersion`, because a version bump makes every older
  ## build refuse the store (`EStoreSchemaTooNew`), and a shared store is
  ## opened by whatever `repro` each CI guest happens to carry. Every
  ## statement an older build runs names its columns, so two extra nullable
  ## columns and an extra table are invisible to it; a row an older build
  ## inserts carries NULL here, read as "last used when created" and "size
  ## not yet measured".
  var have: seq[string] = @[]
  var info = db.prepare("PRAGMA table_info(prefixes)")
  while info.step() == SqliteRow:
    have.add(info.columnText(1))
  info.finalize()
  #
  # `content_digest` (G7) is the same kind of addition: the BLAKE3 tree
  # digest of a prefix as its writer published it (`prefixTreeDigest`). A
  # row an older build inserts carries NULL, read as "not yet recorded",
  # and the first verifying use records it (`verifyRealizedPrefix`).
  for (column, decl) in [("last_used_at", "INTEGER"), ("size_bytes", "INTEGER"),
                         ("content_digest", "BLOB")]:
    if column notin have:
      try:
        db.exec("ALTER TABLE prefixes ADD COLUMN " & column & " " & decl)
      except SqliteError as err:
        # Two openers raced to add it; the loser's error is the only one
        # that can occur here, and it means the column now exists.
        if "duplicate column" notin err.msg:
          raise
  db.exec("CREATE TABLE IF NOT EXISTS cas_use (" &
    "digest BLOB PRIMARY KEY, last_used_at INTEGER NOT NULL)")
  # The prefix-to-prefix references (`recordPrefixReference`) are the same
  # kind of addition. A store without the table answers "no prefix
  # references another", which is what every prefix realized before it
  # existed does. An older build's collector does not read the table, so it
  # can still reap a referenced prefix; that is the limit of an additive
  # change, and the reason a relocated prefix is checked again for its
  # runtime prefix whenever it is resolved. Both foreign keys cascade, so a
  # row never outlives either prefix, whichever build deletes it.
  db.exec("CREATE TABLE IF NOT EXISTS prefix_references (" &
    "prefix_id BLOB NOT NULL REFERENCES prefixes(prefix_id) " &
    "ON DELETE CASCADE, " &
    "referenced_id BLOB NOT NULL REFERENCES prefixes(prefix_id) " &
    "ON DELETE CASCADE, " &
    "PRIMARY KEY (prefix_id, referenced_id))")
  db.exec("CREATE INDEX IF NOT EXISTS idx_prefix_references__referenced " &
    "ON prefix_references(referenced_id)")
  # The install-provenance ledger (`adapter_installs`, see
  # `recordAdapterInstall`) is the same kind of addition: an older build
  # never reads it, and a store without it answers "nothing recorded",
  # which every reader treats as "not installed by Reprobuild".
  db.exec("CREATE TABLE IF NOT EXISTS adapter_installs (" &
    "adapter TEXT NOT NULL, install_root TEXT NOT NULL, " &
    "name TEXT NOT NULL, version TEXT NOT NULL, " &
    "identity TEXT NOT NULL, detail TEXT NOT NULL, " &
    "recorded_at INTEGER NOT NULL, " &
    "PRIMARY KEY (adapter, install_root, name, version))")

# ---------------------------------------------------------------------------
# Store lifecycle
# ---------------------------------------------------------------------------

proc openStore*(root: string): Store =
  ## Open or create the store rooted at `root`. Sub-directories are
  ## created on demand. The SQLite index is opened in WAL mode and
  ## passes `PRAGMA quick_check` (or raises `EStoreIndexCorrupt`).
  result.root = root
  createDir(extendedPath(root))
  result.casRoot = root / "cas" / "blake3"
  result.prefixesRoot = root / "prefixes"
  result.tmpRoot = root / "tmp"
  result.gcPendingRoot = root / "gc" / "pending-deletion"
  result.indexPath = root / "index.db"
  let indexPreExists = fileExists(extendedPath(result.indexPath))
  let existingIndexBytes =
    if indexPreExists: getFileSize(extendedPath(result.indexPath))
    else: 0
  createDir(extendedPath(result.casRoot))
  createDir(extendedPath(result.prefixesRoot))
  createDir(extendedPath(result.tmpRoot))
  createDir(extendedPath(result.gcPendingRoot))
  result.db = sqlite3_binding.open(result.indexPath)
  # Keep index.db-wal / index.db-shm on disk even after the daemon
  # opens-closes-the-store per request. Without this the default
  # close-time checkpoint unlinks the sidecars, and the M66/M67 daemon
  # realize gates that assert "store is in WAL mode" (fileExists on
  # both sidecars after realization) trip on Linux. macOS happens to
  # leak the same behaviour through dirent caching for long enough
  # that the test sometimes passes there, but the persistent-WAL
  # contract is the right primitive on both platforms.
  result.db.enablePersistentWal()
  var opened = false
  try:
    let onDiskVersion = result.db.userVersion()
    if onDiskVersion == 0:
      if indexPreExists and existingIndexBytes > 0:
        let check = result.db.quickCheck()
        if check.len > 0 and check != "ok":
          var e = newException(EStoreIndexCorrupt,
            "PRAGMA quick_check returned: " & check)
          raise e
      result.db.initSchema()
    elif onDiskVersion > StoreSchemaVersion:
      var e = newException(EStoreSchemaTooNew,
        "store index.db schema version " & $onDiskVersion &
        " is newer than this Reprobuild build understands (" &
        $StoreSchemaVersion & ")")
      raise e
    else:
      let check = result.db.quickCheck()
      if check.len > 0 and check != "ok":
        var e = newException(EStoreIndexCorrupt,
          "PRAGMA quick_check returned: " & check)
        raise e
      result.db.exec("PRAGMA foreign_keys = ON")
      result.db.switchToWal()
      result.db.exec("PRAGMA synchronous = NORMAL")
    try:
      result.db.ensureUsageColumns()
    except SqliteError:
      # A store this process may read but not write (a read-only mount, an
      # index owned by another user) opens as it always did. Use records
      # then fail and are dropped, and only the budget GC, which has to
      # write anyway, needs the columns.
      discard
    opened = true
  finally:
    if not opened:
      result.db.close()
  result.nonce = uint64(getCurrentProcessId())

proc close*(s: var Store) =
  s.db.close()

# ---------------------------------------------------------------------------
# CAS layer
# ---------------------------------------------------------------------------

proc casPath*(s: Store; digest: PrefixIdBytes): string =
  s.root / casBlobRelative(digest)

# ---------------------------------------------------------------------------
# Last-use record (Shared-Store-Budgeted-Eviction §5)
# ---------------------------------------------------------------------------
#
# What the budget GC evicts first is what was used least recently, so a use
# has to be recorded where it happens: a prefix that realize found already
# present, a CAS blob that was read, materialized, or stored again. Neither
# file times nor atime can carry this. A CAS blob ingested by hardlink IS a
# build output's inode, so touching its times would move the output's ctime
# and fail the action cache's output witnesses; and the fleet's stores sit on
# `atime=off` datasets.
#
# A use is recorded at most once per object per `LastUseResolutionSeconds`,
# after a READ shows the record is stale, so the common case on a hot path is
# one indexed SELECT. The write never waits for the index lock: a use that
# loses a race with a writer is simply not recorded this time, and a read
# never fails or stalls because its use could not be noted.
#
# Losing that race is the expected outcome under load, so the error is
# dropped. Every statement in the body is finalized on every path for the
# same reason: one left behind by the error keeps the connection from
# closing, and `sqlite3_binding.step` resets it so it cannot hold the
# connection's next write open (see there).

template recordUseWithoutWaiting(db: Database; body: untyped) =
  try:
    db.exec("PRAGMA busy_timeout = 0")
    try:
      body
    finally:
      db.exec("PRAGMA busy_timeout = " & $StoreBusyTimeoutMs)
  except CatchableError:
    discard

proc nowOr(now: int64): int64 =
  if now != 0: now else: getTime().toUnix

proc touchPrefix*(s: Store; prefixId: PrefixIdBytes; now: int64 = 0): bool =
  ## Record a use of `prefixId`. Returns true when the record moved (it was
  ## older than `LastUseResolutionSeconds`), false when it was recent enough,
  ## the prefix is not indexed, or the index was busy.
  if s.db.handle == nil:
    return false
  let t = nowOr(now)
  var stale = false
  recordUseWithoutWaiting(s.db):
    var q = s.db.prepare(
      "SELECT COALESCE(last_used_at, created_at) FROM prefixes " &
      "WHERE prefix_id = ?")
    defer: q.finalize()
    q.bindBlob(1, prefixId)
    if q.step() == SqliteRow:
      stale = q.columnInt(0) <= t - LastUseResolutionSeconds
    q.reset()
    if stale:
      var u = s.db.prepare(
        "UPDATE prefixes SET last_used_at = ? WHERE prefix_id = ?")
      defer: u.finalize()
      u.bindInt(1, t)
      u.bindBlob(2, prefixId)
      discard u.step()
      result = s.db.changes() > 0

proc prefixLastUsed*(s: Store; prefixId: PrefixIdBytes): int64 =
  ## The recorded last use of `prefixId` (its creation time until a use is
  ## recorded), or 0 when it is not indexed.
  var q = s.db.prepare(
    "SELECT COALESCE(last_used_at, created_at) FROM prefixes " &
    "WHERE prefix_id = ?")
  defer: q.finalize()
  q.bindBlob(1, prefixId)
  if q.step() == SqliteRow:
    return q.columnInt(0)
  0

proc fileMtimeOrZero(path: string): int64 =
  try: getLastModificationTime(extendedPath(path)).toUnix
  except OSError, IOError: 0'i64

proc touchCasBlob*(s: Store; digest: PrefixIdBytes; now: int64 = 0): bool =
  ## Record a use of the CAS blob `digest`. A blob with no use record is
  ## taken to have been used when it was written (its mtime), so a blob
  ## stored within the last day costs no write at all.
  if s.db.handle == nil:
    return false
  let t = nowOr(now)
  recordUseWithoutWaiting(s.db):
    var last = 0'i64
    var q = s.db.prepare("SELECT last_used_at FROM cas_use WHERE digest = ?")
    defer: q.finalize()
    q.bindBlob(1, digest)
    if q.step() == SqliteRow:
      last = q.columnInt(0)
    q.reset()
    if last == 0:
      last = fileMtimeOrZero(s.casPath(digest))
    if last <= t - LastUseResolutionSeconds:
      var u = s.db.prepare(
        "INSERT INTO cas_use(digest, last_used_at) VALUES (?, ?) " &
        "ON CONFLICT(digest) DO UPDATE SET last_used_at = excluded.last_used_at")
      defer: u.finalize()
      u.bindBlob(1, digest)
      u.bindInt(2, t)
      discard u.step()
      result = true

proc casLastUseTable*(s: Store): Table[string, int64] =
  ## Every recorded CAS use, keyed by lower-case hex digest. A blob absent
  ## from the table was last used when it was written.
  var q = s.db.prepare("SELECT digest, last_used_at FROM cas_use")
  defer: q.finalize()
  while q.step() == SqliteRow:
    result[hexOf(q.columnBlob(0))] = q.columnInt(1)

proc forgetCasUse*(s: Store; digest: PrefixIdBytes) =
  var d = s.db.prepare("DELETE FROM cas_use WHERE digest = ?")
  defer: d.finalize()
  d.bindBlob(1, digest)
  discard d.step()

# ---------------------------------------------------------------------------
# Install-provenance ledger
# ---------------------------------------------------------------------------
#
# Some adapters bind to a package manager's install tree outside the store
# (Scoop's `<scoopRoot>/apps/<app>/<version>`). Whether Reprobuild may later
# delete such an install depends on whether Reprobuild created it or only
# found it there, and nothing in that tree records the difference. The
# adapter records each install it performs here, keyed by
# `(adapter, install_root, name, version)`, together with an `identity` of
# the directory it created (device + file index) so that a later
# uninstall-and-reinstall by someone else does not inherit the record.
# A missing row means "not installed by Reprobuild": an index rebuilt after
# corruption therefore forgets these records, which only ever makes removal
# more conservative.

proc recordAdapterInstall*(s: Store; adapter, installRoot, name, version,
                           identity, detail: string; now: int64 = 0) =
  ## Record (or replace) the install of `name@version` under `installRoot`
  ## that `adapter` just performed. `detail` is free-form context for an
  ## operator reading the index (e.g. the Scoop bucket).
  var u = s.db.prepare(
    "INSERT OR REPLACE INTO adapter_installs(adapter, install_root, name, " &
    "version, identity, detail, recorded_at) VALUES (?, ?, ?, ?, ?, ?, ?)")
  defer: u.finalize()
  u.bindText(1, adapter)
  u.bindText(2, installRoot)
  u.bindText(3, name)
  u.bindText(4, version)
  u.bindText(5, identity)
  u.bindText(6, detail)
  u.bindInt(7, nowOr(now))
  if u.step() != SqliteDone:
    raise newException(IOError, "cannot record the " & adapter &
      " install of " & name & "@" & version & " in " & s.indexPath)

proc adapterInstallIdentity*(s: Store; adapter, installRoot, name,
                             version: string): string =
  ## The recorded directory identity of `name@version`, or "" when no
  ## install of it is recorded.
  var q = s.db.prepare(
    "SELECT identity FROM adapter_installs WHERE adapter = ? AND " &
    "install_root = ? AND name = ? AND version = ?")
  defer: q.finalize()
  q.bindText(1, adapter)
  q.bindText(2, installRoot)
  q.bindText(3, name)
  q.bindText(4, version)
  if q.step() == SqliteRow:
    return q.columnText(0)
  ""

proc adapterInstallVersions*(s: Store; adapter, installRoot,
                             name: string): seq[string] =
  ## Every recorded version of `name` under `installRoot`, sorted.
  var q = s.db.prepare(
    "SELECT version FROM adapter_installs WHERE adapter = ? AND " &
    "install_root = ? AND name = ? ORDER BY version")
  defer: q.finalize()
  q.bindText(1, adapter)
  q.bindText(2, installRoot)
  q.bindText(3, name)
  while q.step() == SqliteRow:
    result.add(q.columnText(0))

proc forgetAdapterInstall*(s: Store; adapter, installRoot, name,
                           version: string) =
  ## Drop the record of `name@version` once the install is gone.
  var d = s.db.prepare(
    "DELETE FROM adapter_installs WHERE adapter = ? AND install_root = ? " &
    "AND name = ? AND version = ?")
  defer: d.finalize()
  d.bindText(1, adapter)
  d.bindText(2, installRoot)
  d.bindText(3, name)
  d.bindText(4, version)
  discard d.step()

proc uniqueStoreToken(s: var Store): string =
  inc s.nonce
  let now = getTime()
  $getCurrentProcessId() & "-" & $now.toUnix & "-" & $now.nanosecond & "-" &
    $s.nonce

proc casStageDir(s: var Store): string =
  s.tmpRoot / ("cas." & s.uniqueStoreToken())

proc bytesOf(text: string): seq[byte] =
  result = newSeq[byte](text.len)
  for i, ch in text:
    result[i] = byte(ord(ch))

proc textOf(bytes: openArray[byte]): string =
  result = newString(bytes.len)
  for i, b in bytes:
    result[i] = char(b)

# ---------------------------------------------------------------------------
# Existing-entry integrity (G7: a store root other writers can reach)
# ---------------------------------------------------------------------------
#
# A CAS name is the digest of its bytes, so a reader can always tell a wrong
# blob from the right one (``readCasBlob`` refuses it). A WRITER used to take
# "the digest path exists" as "the blob is there", which is true only when
# nothing but this store's own writers can create files under ``cas/``. Where
# the root is shared with writers the store does not trust (a runner guest on
# a read-write mount of the root, Production-Runners-And-Shared-Store PM3,
# SEC-1 G7/T6), a file planted at a FUTURE digest's path turned the
# legitimate insert into a silent no-op, and the entry stayed unreadable
# until someone deleted it by hand.
#
# So a writer that finds the digest path occupied now checks it: size first
# (free), then BLAKE3 over the existing bytes. A match is the honest dedupe
# and nothing is written. A mismatch -- other bytes, a symlink, a directory,
# a FIFO -- is REPLACED: the correct bytes go to a stage file in ``tmp/``
# (same filesystem), are flushed and fsync'd, and are renamed over the
# squatted name, so a concurrent reader sees either the old name (and
# refuses it, as before) or the right blob, never a torn one. The caller is
# told (``repaired``), and is never told "present" for an entry that did not
# verify. The price on an honest store is one read of the existing blob per
# dedupe hit; no extra write.

type
  ExistingCasEntry = enum
    ceAbsent       ## nothing at the digest path
    ceMatches      ## a regular file whose bytes hash to the digest
    ceMismatch     ## anything else: other bytes, a link, a dir, a special file

when defined(posix):
  var oNoFollow {.importc: "O_NOFOLLOW", header: "<fcntl.h>".}: cint

type
  NoFollowHash = object
    ## What ``hashRegularNoFollow`` found at a path, without following a
    ## final symlink and without opening anything but a regular file.
    kind: char           ## 'f' regular, 'l' symlink, 'd' directory,
                         ## 's' special (FIFO, socket, device), 'm' missing
    size: uint64
    digest: PrefixIdBytes

proc hashRegularNoFollow(path: string): NoFollowHash =
  ## BLAKE3-256 over the regular file at ``path``, read in bounded chunks.
  ## Never follows a final-component symlink and never blocks on a FIFO
  ## (``O_NOFOLLOW | O_NONBLOCK`` on POSIX, then ``fstat`` decides), so a
  ## name another writer swapped for a link to ``/dev/zero`` or for a pipe
  ## cannot hang the verifier or make it hash somebody else's file.
  when defined(posix):
    let fd = posix.open(path.cstring, posix.O_RDONLY or oNoFollow or
      posix.O_NONBLOCK or posix.O_CLOEXEC)
    if fd < 0:
      let err = posix.errno
      if err == posix.ENOENT or err == posix.ENOTDIR:
        result.kind = 'm'
        return
      if err == posix.ELOOP:
        result.kind = 'l'
        return
      # Anything else (EACCES on a planted unreadable file, ENXIO on a
      # socket) is still "not a blob this store can vouch for".
      result.kind = 's'
      return
    defer: discard posix.close(fd)
    var st: posix.Stat
    if posix.fstat(fd, st) != 0:
      result.kind = 's'
      return
    if posix.S_ISDIR(st.st_mode):
      result.kind = 'd'
      return
    if not posix.S_ISREG(st.st_mode):
      result.kind = 's'
      return
    result.kind = 'f'
    var hasher = blake3.initHasher()
    try:
      var buffer = newSeq[byte](1024 * 1024)
      while true:
        let n = posix.read(fd, addr buffer[0], buffer.len)
        if n < 0:
          if posix.errno == posix.EINTR: continue
          raise newException(OSError, "read failed while verifying " & path &
            ": " & osErrorMsg(osLastError()))
        if n == 0: break
        result.size += uint64(n)
        hasher.update(addr buffer[0], n)
      result.digest = hasher.finalize()
    finally:
      hasher.close()
  else:
    var info: FileInfo
    try:
      info = getFileInfo(extendedPath(path), followSymlink = false)
    except OSError:
      result.kind = 'm'
      return
    case info.kind
    of pcLinkToFile, pcLinkToDir:
      result.kind = 'l'
      return
    of pcDir:
      result.kind = 'd'
      return
    of pcFile:
      discard
    result.kind = 'f'
    var f: File
    if not open(f, extendedPath(path), fmRead):
      result.kind = 's'
      return
    var hasher = blake3.initHasher()
    try:
      var buffer = newSeq[byte](1024 * 1024)
      while true:
        let n = f.readBuffer(addr buffer[0], buffer.len)
        if n <= 0: break
        result.size += uint64(n)
        hasher.update(addr buffer[0], n)
      result.digest = hasher.finalize()
    finally:
      hasher.close()
      f.close()

proc existingCasEntry(path: string; digest: PrefixIdBytes;
                      expectedSize: int64): ExistingCasEntry =
  ## Classify what is at the digest path ``path``. ``expectedSize`` (or -1)
  ## lets a wrong-size squatter be rejected without reading it.
  var info: FileInfo
  try:
    info = getFileInfo(extendedPath(path), followSymlink = false)
  except OSError:
    return ceAbsent
  if info.kind != pcFile:
    return ceMismatch
  if expectedSize >= 0 and info.size != expectedSize:
    return ceMismatch
  let h = hashRegularNoFollow(path)
  case h.kind
  of 'm': ceAbsent
  of 'f':
    if h.digest == digest and
        (expectedSize < 0 or h.size == uint64(expectedSize)): ceMatches
    else: ceMismatch
  else: ceMismatch

proc fsyncFile(path: string) =
  ## Flush ``path``'s bytes to stable storage before it is renamed over a
  ## name readers already resolve. Best effort on non-POSIX hosts, where
  ## ``moveFile`` is the replace primitive.
  when defined(posix):
    let fd = posix.open(path.cstring, posix.O_RDONLY or posix.O_CLOEXEC)
    if fd < 0:
      raiseOSError(osLastError(), "open for fsync: " & path)
    defer: discard posix.close(fd)
    if posix.fsync(fd) != 0:
      raiseOSError(osLastError(), "fsync: " & path)
  else:
    discard path

proc fsyncDir(path: string) =
  when defined(posix):
    let fd = posix.open(path.cstring, posix.O_RDONLY or posix.O_CLOEXEC)
    if fd < 0: return
    discard posix.fsync(fd)
    discard posix.close(fd)
  else:
    discard path

# ---------------------------------------------------------------------------
# Durability of a published tree (Local-Content-Addressed-Store §"Write
# Protocol", steps 4a and 5a)
# ---------------------------------------------------------------------------
#
# A rename is atomic against a crashed PROCESS, not against a power cut. The
# kernel may write the rename's directory entry to disk before the data of the
# files it exposes: ext4's ``auto_da_alloc`` heuristic only covers a rename
# that REPLACES an existing file, and XFS and APFS give no rename-versus-data
# ordering at all. The index commit after the rename is durable on its own
# (SQLite), so without an explicit flush a power cut can leave an index row
# naming a prefix whose files are empty. The store therefore flushes the
# whole staged tree before the rename and the directory that received it
# after, and commits the index only then.

when defined(macosx):
  const FFullFsync = cint(51)
    ## ``F_FULLFSYNC`` from <sys/fcntl.h>. On macOS ``fsync(2)`` hands the
    ## data to the drive but does not make the drive flush its write cache;
    ## ``fcntl(F_FULLFSYNC)`` does. See the fsync(2) man page on macOS.

when defined(posix):
  proc flushFdDurably(fd: cint): cint =
    when defined(macosx):
      if posix.fcntl(fd, FFullFsync) == 0:
        return 0
      # A filesystem without F_FULLFSYNC (some network and FUSE ones):
      # plain fsync is the best that exists there.
    posix.fsync(fd)

proc syncDirectoryDurably*(path: string) =
  ## Flush ``path``'s directory entries (the names created, removed or
  ## renamed in it) to stable storage. Raises ``OSError`` when the flush
  ## fails. A filesystem that cannot flush a directory at all (``EINVAL``:
  ## some FUSE and network filesystems) is accepted, because nothing the
  ## store does can make that directory more durable.
  ##
  ## Windows: a no-op. NTFS journals directory metadata itself and offers no
  ## per-directory flush to an unprivileged caller; the content check that
  ## recovery makes (``recover``) is what catches a tree that did not
  ## survive there.
  when defined(posix):
    let fd = posix.open(path.cstring, posix.O_RDONLY or posix.O_CLOEXEC)
    if fd < 0:
      raiseOSError(osLastError(), "open directory for fsync: " & path)
    defer: discard posix.close(fd)
    if flushFdDurably(fd) != 0:
      let err = osLastError()
      if int32(err) != posix.EINVAL:
        raiseOSError(err, "fsync directory: " & path)
  else:
    discard path

proc syncTreeDurably*(dir: string) =
  ## Flush every regular file and every directory under ``dir`` (``dir``
  ## included) to stable storage, children before their directory. Symbolic
  ## links are not opened: a link has no data of its own, and its name is
  ## made durable by the flush of the directory holding it. Raises
  ## ``OSError`` on the first flush that fails, so a publish that cannot be
  ## made durable is refused rather than indexed.
  ##
  ## Windows: a no-op, for the reason ``syncDirectoryDurably`` gives.
  when defined(posix):
    for kind, entry in walkDir(dir, relative = false, checkDir = true):
      case kind
      of pcDir:
        syncTreeDurably(entry)
      of pcFile:
        # ``walkDir`` reports FIFOs, sockets and devices as ``pcFile`` too.
        # ``O_NONBLOCK`` keeps the open of a FIFO from waiting forever for
        # a writer (the same guard ``hashRegularNoFollow`` uses), and
        # ``fstat`` then skips everything that is not a regular file: a
        # special file has no data of its own, and its name is made durable
        # by its directory's flush.
        let fd = posix.open(entry.cstring, posix.O_RDONLY or oNoFollow or
          posix.O_NONBLOCK or posix.O_CLOEXEC)
        if fd < 0:
          let openErr = posix.errno
          if openErr == posix.ENXIO or openErr == posix.ELOOP or
              openErr == posix.EACCES:
            # ENXIO: a socket. ELOOP: a symbolic link (``O_NOFOLLOW``).
            # EACCES: a file its owner cannot read; the store cannot hash it
            # either (``hashRegularNoFollow`` records it as special), so no
            # digest vouches for its bytes, and refusing the publish would
            # make the package unrealisable without making anything the
            # store checks more durable.
            continue
          raiseOSError(OSErrorCode(openErr), "open for fsync: " & entry)
        var st: posix.Stat
        if posix.fstat(fd, st) != 0:
          let err = osLastError()
          discard posix.close(fd)
          raiseOSError(err, "fstat for fsync: " & entry)
        if not posix.S_ISREG(st.st_mode):
          discard posix.close(fd)
          continue
        let rc = flushFdDurably(fd)
        let err = osLastError()
        discard posix.close(fd)
        if rc != 0:
          raiseOSError(err, "fsync: " & entry)
      of pcLinkToFile, pcLinkToDir:
        discard
    syncDirectoryDurably(dir)
  else:
    discard dir

# ---------------------------------------------------------------------------
# Read-only prefixes (Local-Content-Addressed-Store.md §"Read-Only Prefixes")
# ---------------------------------------------------------------------------
#
# A published prefix may carry no write bit at all (the install mirror's,
# Store-And-Installation-Layout.md §"Read-Only Enforcement"). Two rules
# follow. Their directory halves are POSIX-only: Windows does not read a
# directory's read-only attribute as forbidding a rename or an unlink in it,
# and ``removeFile`` clears a file's read-only attribute itself.
#
#   * The bits are stripped in STAGING, never after the prefix is indexed:
#     ``stripTreeWriteBits`` before the publish rename, and the staging
#     root's own bit right after the rename and before the index row commits.
#     The root keeps its bit through the rename because a directory moved to
#     a new parent must itself be writable (its ``..`` entry is rewritten).
#   * Taking a tree back OUT (GC, recovery, eviction, a displaced or losing
#     stage) first gives its DIRECTORIES their owner's write bit back
#     (``restoreDirectoryWriteBits``): the move needs it on the root, and an
#     unlink needs it on the parent. Never a file's: a prefix file may be a
#     hardlink of its source, and a mode belongs to the inode both names
#     share. Never through a symbolic link: the link's target is not the
#     store's.

const StoreWriteBits = {fpUserWrite, fpGroupWrite, fpOthersWrite}

proc stripRootWriteBits*(root: string) =
  ## Clear the write bits of the directory ``root`` alone (step 5b: the
  ## staging root, once it has been renamed into place). Raises ``OSError``
  ## if the chmod fails. Windows: a no-op, as for every directory here.
  when defined(posix):
    let perms = getFilePermissions(root)
    if (perms * StoreWriteBits).len > 0:
      setFilePermissions(root, perms - StoreWriteBits)
  else:
    discard root

proc stripTreeWriteBits*(root: string; includeRoot = true) =
  ## Clear every write bit on each file and directory of ``root``, children
  ## before their directory, without following a symbolic link (a link is
  ## skipped, not chmod-ed through). ``includeRoot = false`` leaves ``root``
  ## itself alone, for a stage that still has to be renamed. Raises
  ## ``OSError`` on the first chmod that fails. Windows: files get the
  ## read-only attribute, which is what ``setFilePermissions`` maps a mode to
  ## there; directories are left alone, since Windows does not read that
  ## attribute on a directory as "read-only".
  for kind, entry in walkDir(root, relative = false, checkDir = true):
    case kind
    of pcDir:
      stripTreeWriteBits(entry, includeRoot = true)
    of pcFile:
      # ``walkDir`` classified it without following it, so not a link.
      let perms = getFilePermissions(entry)
      if (perms * StoreWriteBits).len > 0:
        setFilePermissions(entry, perms - StoreWriteBits)
    of pcLinkToFile, pcLinkToDir:
      discard
  if includeRoot:
    stripRootWriteBits(root)

when defined(posix):
  var oDirectoryFlag {.importc: "O_DIRECTORY", header: "<fcntl.h>".}: cint

proc restoreDirectoryWriteBits*(root: string; recursive = true) =
  ## Give ``root`` (and, when ``recursive``, every directory below it) its
  ## owner's write bit back, so the store can move the tree to a new parent
  ## and unlink what is in it. Files are never touched, and no symbolic link
  ## is followed: each directory is opened ``O_DIRECTORY | O_NOFOLLOW`` and
  ## changed through that descriptor, so a directory swapped for a link
  ## between the listing and the change is refused, not followed.
  ## Best-effort: a directory that cannot be changed is left as it is, and
  ## the move or unlink that needed it reports the failure. Windows: a no-op.
  when defined(posix):
    let fd = posix.open(root.cstring, posix.O_RDONLY or oDirectoryFlag or
      oNoFollow or posix.O_CLOEXEC)
    if fd < 0:
      return
    var st: posix.Stat
    if posix.fstat(fd, st) == 0 and posix.S_ISDIR(st.st_mode) and
        (st.st_mode.cint and posix.S_IWUSR.cint) == 0:
      discard posix.fchmod(fd,
        posix.Mode(st.st_mode.cint or posix.S_IWUSR.cint))
    discard posix.close(fd)
    if recursive:
      try:
        for kind, entry in walkDir(root, relative = false):
          if kind == pcDir:
            restoreDirectoryWriteBits(entry, recursive = true)
      except OSError:
        discard
  else:
    discard root
    discard recursive

proc removeStoreTree*(path: string) =
  ## Remove a tree the store is discarding (a quarantined prefix, a staging
  ## directory) without following a symbolic link (``removeEntryNoFollow``):
  ## a link at ``path`` itself is unlinked and what it points at is left
  ## alone, and below it every link is unlinked as a link, never listed
  ## through. ``std/os.removeDir`` lists a directory through a link, so a
  ## link to a directory had its target emptied. Each directory gets its
  ## owner's write bit back before it is emptied, so a read-only tree is
  ## removable by the store user that owns it. On Windows a directory link
  ## is removed as a directory (``RemoveDirectoryW``), which ``removeDir``
  ## could not do.
  removeEntryNoFollow(path)

proc syncPlacedPrefixDurably*(absolutePath: string) =
  ## For a writer that puts a prefix directory at
  ## ``prefixes/<pkg>/<dir>/`` itself instead of through ``realizePrefix``
  ## (an adapter that unpacks and renames on its own, a bundle import, an
  ## adoption, recovery's re-insert): flush the tree, the directory holding
  ## it, and ``prefixes/``, so the index row the caller commits next never
  ## names a tree whose data or name a power cut can still take. Call it
  ## after the last write to the tree and before the row's transaction
  ## commits (§"Write Protocol" steps 4a and 5a: the flushes may follow the
  ## rename, as long as both precede the commit). Raises ``OSError`` as
  ## ``syncTreeDurably`` does. Windows: a no-op.
  syncTreeDurably(absolutePath)
  let packageDir = parentDir(absolutePath)
  syncDirectoryDurably(packageDir)
  syncDirectoryDurably(parentDir(packageDir))

proc casDiagnostic(digest: PrefixIdBytes; finalPath: string): string =
  "repro store: CAS entry " & hexOf(digest) & " at " & finalPath &
    " did not verify (its bytes are not the ones its name is the digest " &
    "of); replaced it with the verified blob"

proc replaceSquattedCasEntry(s: var Store; stagePath, finalPath: string) =
  ## Rename the verified ``stagePath`` over whatever occupies
  ## ``finalPath``. A file or symlink is replaced in one rename; a
  ## directory cannot be renamed over, so it is first moved aside into
  ## ``tmp/`` (where ``sweepStaging`` reaps it) and the rename follows.
  fsyncFile(stagePath)
  var info: FileInfo
  var occupied = true
  try:
    info = getFileInfo(extendedPath(finalPath), followSymlink = false)
  except OSError:
    occupied = false
  if occupied and info.kind == pcDir:
    let aside = s.tmpRoot / ("cas-squat." & s.uniqueStoreToken())
    moveDir(extendedPath(finalPath), extendedPath(aside))
  moveFile(extendedPath(stagePath), extendedPath(finalPath))
  fsyncDir(parentDir(finalPath))

var casRepairLogHook* {.threadvar.}: proc (message: string) {.closure, gcsafe.}
  ## Where a CAS repair is reported, besides the caller's status. ``nil``
  ## (the default) writes one line to stderr. Tests set it to capture the
  ## line instead. Per thread, so the write path stays GC-safe.

proc reportCasRepair(message: string) =
  if casRepairLogHook != nil:
    casRepairLogHook(message)
  else:
    try: stderr.writeLine(message) except IOError: discard

proc storeCasBlobWithStatus*(s: var Store; payload: openArray[byte]):
    tuple[digest: PrefixIdBytes, inserted: bool, repaired: bool] =
  ## Inserts `payload` and reports whether this call created the CAS blob.
  ## The digest is computed once, and concurrent deduplication is reflected in
  ## `inserted`, so callers can maintain byte accounting without a racy
  ## pre-insert filesystem probe.
  ##
  ## An occupied digest path counts as present only when its bytes verify
  ## (see "Existing-entry integrity" above). Otherwise this call replaces it
  ## atomically and reports `inserted` AND `repaired`.
  result.digest = blake3.digest(payload)
  let finalPath = s.casPath(result.digest)
  let existing = existingCasEntry(finalPath, result.digest, int64(payload.len))
  if existing == ceMatches:
    discard s.touchCasBlob(result.digest)
    return
  createDir(extendedPath(parentDir(finalPath)))
  let stagePath = s.casStageDir() & ".blob"
  createDir(extendedPath(parentDir(stagePath)))
  writeFile(extendedPath(stagePath), textOf(payload))
  if existing == ceMismatch:
    try:
      s.replaceSquattedCasEntry(stagePath, finalPath)
    except CatchableError:
      if fileExists(extendedPath(stagePath)): removeFile(extendedPath(stagePath))
      raise
    result.inserted = true
    result.repaired = true
    reportCasRepair(casDiagnostic(result.digest, finalPath))
    return
  try:
    moveFile(extendedPath(stagePath), extendedPath(finalPath))
    result.inserted = true
  except OSError:
    if fileExists(extendedPath(stagePath)): removeFile(extendedPath(stagePath))
    if existingCasEntry(finalPath, result.digest, int64(payload.len)) !=
        ceMatches:
      raise

proc storeCasBlob*(s: var Store; payload: openArray[byte]): PrefixIdBytes =
  ## Inserts `payload` into the content-addressed blob store. Returns
  ## the BLAKE3-256 key the caller uses to read it back. Idempotent.
  result = s.storeCasBlobWithStatus(payload).digest

# ---------------------------------------------------------------------------
# Path-based ingest — Local-CAS-Hardlink-Materialization M2
# ---------------------------------------------------------------------------
#
# Spec: ``reprobuild-specs/Local-Content-Addressed-Store.md``
#       §"Hardlink, Reflink, and Copy Policy" (normative).
#
# The headline cost this milestone removes: a stored blob used to cost a
# second full copy of itself on disk, plus a full read AND a full write of
# its bytes, because ``storeCasFileBlob`` streamed the payload into a stage
# file while hashing it. Adopting the source by clone/link instead replaces
# that with one read and one metadata operation, and the store stops
# doubling the size of every output it holds.
#
# THE ORDERING PROBLEM, AND HOW EACH ARM ANSWERS IT
#
# The destination name is the digest, and the digest is not known until the
# bytes have been read — so ingest cannot link into its final name in one
# pass. Hashing first and linking second opens a window: if the source
# changes in between, the store ends up holding a blob whose digest does
# not match its content, which is corruption of the worst kind, because
# every later reader trusts the name.
#
#   * ``lmReflink`` — CLONE FIRST, then hash the CLONE. A reflink is a
#     copy-on-write snapshot, so from the instant it exists its bytes are
#     independent of the source. Hashing the clone therefore digests
#     exactly the bytes that get committed and the window does not exist
#     at all. This is a structural answer, not a check.
#   * ``lmHardlink`` — cannot do that: the "clone" IS the source's inode,
#     so there is nothing to snapshot. It hashes the source, compares a
#     ``FileIdentity`` witness (size, mtime, volume, file id) before and
#     after, and falls back to copy if anything moved. That narrows the
#     window but cannot close it, which is one more reason the arm is off
#     by default — see ``CasIngestAllowSharedInodeDefault``.
#   * ``lmCopy`` — the pre-M2 streaming path, unchanged, including its
#     ``"file changed while hashing"`` size check. Always present, always
#     correct; it reads the source exactly once and writes what it read.
#
# WHAT IS NOT CHANGED. The digest, the sharded on-disk layout, and the
# read path are untouched. A blob ingested through a link is byte-identical
# to one ingested through the copy arm and indistinguishable from one
# written before M2 existed; an existing store stays readable.

const
  CasIngestAllowSharedInodeDefault* = false
    ## The ingest hardlink arm is IMPLEMENTED but OFF BY DEFAULT, decided
    ## here rather than as a literal in a signature so that flipping it is
    ## a reviewable one-line change with a test watching it — the same
    ## convention M1 established with
    ## ``CasMaterializeAllowSharedInodeDefault``.
    ##
    ## **Local-CAS-Hardlink-Materialization M3 settled this and the answer
    ## is that it stays ``false``.** See
    ## ``Local-Content-Addressed-Store.md`` §"The shared-inode arm: a
    ## weaker guarantee, and the conditions for using it" (normative) and
    ## ``libs/repro_cas_store/tests/t_cas_link_mutation_safety.nim``.
    ##
    ## An ingested hardlink is WORSE than a materialized one, and it is
    ## the reason M3's answer could not be "yes, with guard rails". On the
    ## way out, the shared inode is between the CAS blob and a file the
    ## build is about to consume; a caller could in principle promise not
    ## to write it. On the way IN, it is between the CAS blob and a file
    ## the build tree already owns and will overwrite on the next
    ## rebuild — so the hazard fires with nobody doing anything unusual,
    ## and it fires AFTER this proc has returned, which puts it beyond the
    ## reach of any check this proc could make. The identity witnesses
    ## below close the window up to the commit; nothing closes the window
    ## that opens at the commit and stays open for the blob's lifetime.
    ##
    ## It also retires the one free signal the store has in the other
    ## direction. ``st_nlink`` above one is supposed to tell a GC that a
    ## blob has outstanding materializations; with this arm on, EVERY
    ## ingested blob permanently carries a second name owned by a tree the
    ## store does not control, so the signal would carry no information at
    ## all.
    ##
    ## Reflink is on, because it is copy-on-write: a later write to either
    ## name copies the touched extents instead of editing shared ones, so
    ## the blob is as isolated as a copy would have made it while costing
    ## a link. That is why the default path on a reflink-capable store
    ## volume still gets the whole win.

  CasIngestChunkSize = 1024 * 1024
    ## Bounded working buffer, so ingest is O(chunk) in memory regardless
    ## of payload size — the property the pre-M2 code already had and this
    ## one must not lose.

type
  CasIngestOutcome* = object
    ## Per-call record of HOW a blob entered the store. Returned by
    ## ``storeCasFileBlobDetailed`` so callers (and tests) can assert on
    ## the mechanism actually used instead of inferring it from timing.
    digest*: PrefixIdBytes
    mechanism*: LinkMechanism
    perFileFallback*: bool
      ## ``true`` when a link mechanism was available for this filesystem
      ## pair but refused THIS file — NTFS's 1024-name cap, ReFS's
      ## per-extent reference cap. Per the spec's §"Per-file limits are
      ## not pair capabilities" this falls back to copy for the one file,
      ## never downgrades the cached pair verdict, and never surfaces as
      ## an error.
    alreadyPresent*: bool
      ## The digest was already in the store, so nothing was committed.
      ## Only ever set for an existing entry whose bytes verified.
    repaired*: bool
      ## The digest path was occupied by something that did NOT verify
      ## (other bytes, a link, a directory); this call replaced it with
      ## the verified blob. ``diagnostic`` says so.
    sourceChanged*: bool
      ## A link arm declined because the source moved under it between
      ## the hash and the link. The blob is still stored — by the copy
      ## arm, which re-reads — but never under a stale digest.
    diagnostic*: string
      ## Human-readable reason the chosen mechanism was not the first in
      ## the preference order. Safe to log; never parsed.

var casIngestRaceWindowHook*: proc (sourcePath: string) {.closure.}
  ## TEST SEAM. ``nil`` in production, and nothing in the store ever sets
  ## it.
  ##
  ## It fires exactly once per ingest, at THE INSTANT A CONCURRENT WRITER
  ## TO THE SOURCE WOULD DO MAXIMUM DAMAGE to the arm in play — which is a
  ## different instant per arm, because the arms are exposed differently:
  ##
  ##   * reflink — the moment the clone exists, BEFORE anything has been
  ##     hashed. That is the window a naive implementation would leave
  ##     open by cloning and then hashing the SOURCE: the clone would hold
  ##     the old bytes while the digest described the new ones. Hashing
  ##     the clone is what shuts it, and firing here is what proves that
  ##     rather than asserting it.
  ##   * hardlink — the moment the source's digest has been computed,
  ##     BEFORE the link is attempted. That is the classic hash-then-link
  ##     window, and the ``FileIdentity`` witness is what has to catch it.
  ##   * copy — after the streaming read has finished, where by
  ##     construction nothing can go wrong, so the arm is exercised
  ##     through the same seam without a special case.
  ##
  ## It exists because the race is otherwise only reachable by timing, and
  ## a test that races a real writer is a test that passes for the wrong
  ## reason on a slow machine. A hook makes "the source changed at the
  ## worst possible moment" a deterministic input.

proc casIngestQuietRemove(path: string) =
  try:
    if fileExists(extendedPath(path)):
      removeFile(extendedPath(path))
  except CatchableError, Defect:
    discard

proc streamHashPath(path: string): tuple[digest: PrefixIdBytes;
                                         total: uint64] =
  ## BLAKE3-256 over ``path``, read in bounded chunks. The whole file is
  ## never resident. Also returns the byte count actually read, which is
  ## what the ``sizeBytes`` contract is checked against.
  var f = open(extendedPath(path), fmRead)
  var hasher = blake3.initHasher()
  try:
    var buffer = newSeq[byte](CasIngestChunkSize)
    while true:
      let n = f.readBuffer(addr buffer[0], buffer.len)
      if n <= 0:
        break
      result.total += uint64(n)
      hasher.update(addr buffer[0], n)
    result.digest = hasher.finalize()
  finally:
    try: hasher.close() except CatchableError: discard
    try: f.close() except CatchableError: discard

proc casFileHash*(path: string): PrefixIdBytes =
  ## The name this store gives the bytes of the file at ``path``: raw
  ## BLAKE3-256 of its content, streamed (``streamHashPath``). For a caller
  ## that must say what a file on disk IS in the same terms a stored blob
  ## is named -- the engine's report of a restore that overwrites a
  ## modified output names both. Raises ``IOError`` when it cannot be read.
  streamHashPath(path).digest

proc allocateCasStagePath(s: var Store): string =
  ## A stage name under the store's own ``tmp/``.
  ##
  ## Deliberately ``tmp/`` and not the blob tree: ``tmp/`` is the area
  ## ``sweepStaging`` / ``repro store recover`` already reap, so a crashed
  ## ingest leaves debris exactly where the store already knows to look
  ## for it. ``tmp/`` and ``cas/`` are the same filesystem by construction
  ## — both are subdirectories of the store root, and the pre-M2 commit
  ## step already depended on that rename — which is why the capability
  ## probe asks about the (source directory → ``tmp/``) pair: that is the
  ## pair the link is actually made across.
  result = s.casStageDir() & ".blob"
  createDir(extendedPath(parentDir(result)))
  casIngestQuietRemove(result)

proc commitCasStage(s: var Store; stagePath: string; digest: PrefixIdBytes;
                    outcome: var CasIngestOutcome) =
  ## Publish a staged blob under its digest, or discard the stage if some
  ## other writer got there first. An occupied digest path counts as "got
  ## there first" only when its bytes verify; anything else is replaced by
  ## the stage (see "Existing-entry integrity") and reported as
  ## ``repaired``, never as ``alreadyPresent``.
  let finalPath = s.casPath(digest)
  let stageSize =
    try: getFileSize(extendedPath(stagePath))
    except OSError: -1'i64
  let existing = existingCasEntry(finalPath, digest, stageSize)
  if existing == ceMatches:
    casIngestQuietRemove(stagePath)
    outcome.alreadyPresent = true
    discard s.touchCasBlob(digest)
    return
  createDir(extendedPath(parentDir(finalPath)))
  if existing == ceMismatch:
    try:
      s.replaceSquattedCasEntry(stagePath, finalPath)
    except CatchableError:
      casIngestQuietRemove(stagePath)
      raise
    outcome.repaired = true
    let message = casDiagnostic(digest, finalPath)
    outcome.diagnostic =
      if outcome.diagnostic.len > 0: outcome.diagnostic & "; " & message
      else: message
    reportCasRepair(message)
    return
  try:
    moveFile(extendedPath(stagePath), extendedPath(finalPath))
  except OSError:
    if existingCasEntry(finalPath, digest, stageSize) == ceMatches:
      casIngestQuietRemove(stagePath)
      outcome.alreadyPresent = true
    else:
      casIngestQuietRemove(stagePath)
      raise

proc describeIngestCopyOnly(cap: LinkCapability;
                            allowSharedInode: bool): string =
  ## Why a pair got no link arm at all. Same reasoning as M1's
  ## ``describeCopyOnlyPair``: a cross-volume reflink on Windows fails
  ## ``ERROR_INVALID_PARAMETER`` and is classified ``loUnsupported``, which
  ## reads as "this filesystem has no clone primitive" when the truth is
  ## "not across this device boundary" — so lean on the hardlink attempt's
  ## ``loCrossDevice`` on the same pair, which says it plainly.
  if not cap.probed:
    return "copy: the filesystem pair could not be probed (" &
      cap.describe() & ")"
  var reason =
    if cap.hardlinkAttempt.outcome == loCrossDevice:
      "copy: the ingest source is on a different filesystem from the " &
      "store (hardlink reported cross-device; the reflink refusal on the " &
      "same pair is the same boundary, whatever error code it used)"
    else:
      "copy: neither reflink nor hardlink is available for this pair"
  if cap.hardlink and not allowSharedInode:
    reason = "copy: the pair supports hardlinks but the shared-inode arm " &
      "is disabled by policy (an ingested hardlink would make the build " &
      "tree's output and the CAS blob one inode, so the next rebuild " &
      "would rewrite the store; see M3)"
  reason & " [" & cap.describe() & "]"

proc ingestByStreamingCopy(s: var Store; path: string; sizeBytes: uint64;
                           outcome: var CasIngestOutcome;
                           hookFired: var bool) =
  ## The pre-M2 path, unchanged in what it does and what it raises: read
  ## the source once, write it into a stage file while hashing, then
  ## commit. It is the arm that cannot be unavailable, which is what lets
  ## the spec promise correctness never depends on which mechanism ran.
  let stagePath = s.allocateCasStagePath()
  var input = open(extendedPath(path), fmRead)
  var output = open(extendedPath(stagePath), fmWrite)
  var inputOpen = true
  var outputOpen = true
  var staged = false
  var total = 0'u64
  var hasher = blake3.initHasher()
  try:
    var buffer = newSeq[byte](CasIngestChunkSize)
    while true:
      let n = input.readBuffer(addr buffer[0], buffer.len)
      if n <= 0:
        break
      total += uint64(n)
      hasher.update(addr buffer[0], n)
      if output.writeBuffer(addr buffer[0], n) != n:
        raise newException(IOError, "short write while staging CAS blob: " &
          path)
    let digest = hasher.finalize()
    output.close()
    outputOpen = false
    input.close()
    inputOpen = false
    if not hookFired:
      hookFired = true
      if casIngestRaceWindowHook != nil:
        casIngestRaceWindowHook(path)
    if total != sizeBytes:
      raise newException(IOError, "file changed while hashing: " & path)
    outcome.digest = digest
    outcome.mechanism = lmCopy
    s.commitCasStage(stagePath, digest, outcome)
    staged = true
  finally:
    try: hasher.close() except CatchableError: discard
    if inputOpen:
      try: input.close() except CatchableError: discard
    if outputOpen:
      try: output.close() except CatchableError: discard
    if not staged:
      casIngestQuietRemove(stagePath)

proc storeCasFileBlobDetailed*(s: var Store; path: string; sizeBytes: uint64;
                               allowSharedInode =
                                 CasIngestAllowSharedInodeDefault):
    CasIngestOutcome =
  ## Insert the file at ``path`` into the content-addressed blob store by
  ## the best mechanism the (source filesystem → store filesystem) pair
  ## supports, in the order the spec mandates: reflink → hardlink → copy.
  ## Returns the same raw BLAKE3-256 key ``storeCasBlob`` would, plus a
  ## record of how it got there.
  ##
  ## **Availability is probed, never predicted.** The mechanism list comes
  ## from ``preferredMechanisms`` over a real ``linkCapabilities`` probe of
  ## the pair, cached process-wide, so a source on a different volume from
  ## the store degrades to copy because the operation itself said
  ## ``EXDEV`` / ``ERROR_NOT_SAME_DEVICE``, not because anyone read a
  ## mount table.
  ##
  ## **Every arm falls back rather than fails.** A per-file limit
  ## (``isPerFileFallback``) drops THIS file to copy, records
  ## ``perFileFallback``, and leaves the cached pair verdict alone.
  ##
  ## **The bytes stored always hash to the name they are stored under.**
  ## See the ordering discussion above the
  ## ``CasIngestAllowSharedInodeDefault`` constant: the reflink arm makes
  ## the race structurally impossible by hashing the clone, and the
  ## hardlink arm compares a ``FileIdentity`` witness and hands off to copy
  ## if the source moved.
  result.mechanism = lmCopy
  let srcDir = parentDir(path)
  # Taken BEFORE the hash read, so the witness spans the whole window a
  # link arm would be exposed to.
  let sourceBefore = fileIdentity(path)
  let cap =
    if srcDir.len > 0: linkCapabilities(srcDir, s.tmpRoot)
    else: LinkCapability()
  let mechanisms = cap.preferredMechanisms(allowSharedInode = allowSharedInode)
  if mechanisms == @[lmCopy]:
    # No link arm was offered at all, so no attempt-level message will
    # exist. Record WHY, because "it copied" without a reason is the log
    # line that makes a misconfigured store look like a working one.
    result.diagnostic = describeIngestCopyOnly(cap, allowSharedInode)

  var hookFired = false
  template fireIngestHook() =
    if not hookFired:
      hookFired = true
      if casIngestRaceWindowHook != nil:
        casIngestRaceWindowHook(path)

  for mech in mechanisms:
    case mech
    of lmReflink:
      let stagePath = s.allocateCasStagePath()
      let attempt = attemptReflink(path, stagePath)
      if attempt.outcome != loOk:
        if attempt.isPerFileFallback():
          result.perFileFallback = true
        result.diagnostic = "reflink: " & attempt.message &
          " [" & cap.describe() & "]"
        casIngestQuietRemove(stagePath)
        continue
      # The clone now exists and is a copy-on-write SNAPSHOT of the
      # source: its bytes are frozen and no later writer to the source can
      # reach them. This is the instant the seam fires, because it is the
      # window a clone-then-hash-the-SOURCE implementation would leave
      # open — and hashing the STAGE below is what shuts it.
      fireIngestHook()
      var settled = false
      try:
        let hashed = streamHashPath(stagePath)
        if hashed.total != sizeBytes:
          raise newException(IOError, "file changed while hashing: " & path)
        result.digest = hashed.digest
        result.mechanism = lmReflink
        s.commitCasStage(stagePath, hashed.digest, result)
        settled = true
      finally:
        if not settled:
          casIngestQuietRemove(stagePath)
      return
    of lmHardlink:
      # Hash-then-link, because there is no snapshot to hash: the stage
      # IS the source's inode. The witness below narrows the window; it
      # cannot close it, and after the link the two names are the same
      # file forever, so a later in-place rewrite of the build tree's
      # output rewrites the stored blob. Both are why this arm is off by
      # default.
      let hashed = streamHashPath(path)
      fireIngestHook()
      let afterHash = fileIdentity(path)
      if not sameFileIdentity(sourceBefore, afterHash):
        result.sourceChanged = true
        result.diagnostic = "hardlink: the source changed between hash and " &
          "link (" & sourceBefore.describe() & " -> " & afterHash.describe() &
          "); falling back to copy rather than storing a stale digest"
        continue
      if hashed.total != sizeBytes:
        raise newException(IOError, "file changed while hashing: " & path)
      let stagePath = s.allocateCasStagePath()
      let attempt = attemptHardlink(path, stagePath)
      if attempt.outcome != loOk:
        if attempt.isPerFileFallback():
          result.perFileFallback = true
        result.diagnostic = result.diagnostic & " hardlink: " &
          attempt.message & " [" & cap.describe() & "]"
        casIngestQuietRemove(stagePath)
        continue
      let afterLink = fileIdentity(path)
      if not sameFileIdentity(sourceBefore, afterLink):
        casIngestQuietRemove(stagePath)
        result.sourceChanged = true
        result.diagnostic = "hardlink: the source changed while it was " &
          "being linked (" & sourceBefore.describe() & " -> " &
          afterLink.describe() & "); falling back to copy"
        continue
      var settled = false
      try:
        result.digest = hashed.digest
        result.mechanism = lmHardlink
        s.commitCasStage(stagePath, hashed.digest, result)
        settled = true
      finally:
        if not settled:
          casIngestQuietRemove(stagePath)
      return
    of lmCopy:
      s.ingestByStreamingCopy(path, sizeBytes, result, hookFired)
      return

proc storeCasFileBlob*(s: var Store; path: string;
                       sizeBytes: uint64): PrefixIdBytes =
  ## Inserts the file at `path` into the content-addressed blob store without
  ## loading the whole payload into memory. Returns the same raw BLAKE3-256 key
  ## as `storeCasBlob`.
  ##
  ## ``storeCasFileBlobDetailed`` with the mechanism record discarded —
  ## the shape every pre-M2 caller already uses, unchanged.
  s.storeCasFileBlobDetailed(path, sizeBytes).digest

proc readCasBlob*(s: Store; digest: PrefixIdBytes): seq[byte] =
  ## Reads a CAS blob and verifies its BLAKE3-256 digest BEFORE the
  ## bytes are returned to the caller (mandatory per spec).
  let path = s.casPath(digest)
  if not fileExists(extendedPath(path)):
    var e = newException(ECasMissing, "missing CAS blob " & hexOf(digest))
    raise e
  let raw = readFile(extendedPath(path))
  result = bytesOf(raw)
  let actual = blake3.digest(result)
  if actual != digest:
    var e = newException(ECasDigestMismatch,
      "CAS digest mismatch for " & hexOf(digest) &
      " (bytes hash to " & hexOf(actual) & ")")
    raise e
  discard s.touchCasBlob(digest)

proc verifyCasBlob*(s: Store; digest: PrefixIdBytes) =
  discard s.readCasBlob(digest)

# ---------------------------------------------------------------------------
# Index helpers
# ---------------------------------------------------------------------------
#
# A row of `prefixes` is data, not an instruction. Whoever can write the
# store root can write `index.db`, and a `realized_path` that is not
# `prefixes/<package>/<directory>` names a path the store must never act on:
# `/` folds `..` away, so `root / "../../elsewhere"` is a directory outside
# the root. Such a row is corrupt. So is one whose `prefix_id` or
# `receipt_digest` is not exactly 32 bytes: a reader that copied a fixed 32
# bytes out of a shorter blob read past its end, and the `IndexDefect` that
# raised stopped every command that read the row. Every reader below skips a
# corrupt row, so no caller is ever handed its path or a partial id, and
# reports it once per process (`corruptRowLogHook`); `recover` drops it
# (`dropCorruptPrefixRows`). An id column of `root_holds_prefix` or
# `prefix_references` that is not 32 bytes is skipped the same way
# (`idColumn`).

const PrefixRowColumns =
  "prefix_id, package_name, version, realized_path, adapter, " &
  "receipt_digest, created_at, rowid"
  ## What `readPrefixRow` reads, in its order; a query may select more
  ## columns after these.

type
  CorruptPrefixRow* = object
    ## A row of `prefixes` that no reader uses.
    rowid*: int64
    realizedPath*: string
      ## As stored, for the report; never acted on.
    why*: string

var corruptRowLogHook* {.threadvar.}: proc (message: string) {.closure, gcsafe.}
  ## Where a skipped corrupt row is reported. ``nil`` (the default) writes
  ## one line to stderr. Per thread, like ``casRepairLogHook``.

var reportedCorruptRows {.threadvar.}: HashSet[string]
  ## Rows already reported by this thread, so a row read on every
  ## resolution is reported once.

proc describe*(row: CorruptPrefixRow): string =
  result = "index row " & $row.rowid & " (realized_path "
  result.addQuoted(row.realizedPath)
  result.add("): " & row.why)

proc reportCorruptRow(s: Store; row: CorruptPrefixRow) =
  if reportedCorruptRows.containsOrIncl(s.indexPath & "\0" & $row.rowid &
      "\0" & row.why):
    return
  let message = "repro store: skipped " & row.describe() & " of " &
    s.indexPath & "; `repro store recover` drops it"
  if corruptRowLogHook != nil:
    corruptRowLogHook(message)
  else:
    try: stderr.writeLine(message) except IOError: discard

proc copyDigestBlob(blob: seq[byte]; digest: var PrefixIdBytes): bool =
  ## Copy a 32-byte id or digest column into ``digest``. False, with
  ## ``digest`` untouched, for a blob of any other length (an empty one is
  ## what a NULL reads as): such a row is corrupt, and copying a fixed 32
  ## bytes out of it would read past its end.
  if blob.len != digest.len:
    return false
  for i in 0 ..< digest.len: digest[i] = blob[i]
  true

proc digestBlobLengthError(blob: seq[byte]): string =
  "it is " & $blob.len & " bytes, not 32"

proc readPrefixRow(stmt: Statement; row: var PrefixRow): string =
  ## Fill `row` from a statement whose columns start with
  ## `PrefixRowColumns`. Returns "" for a usable row, otherwise why it is
  ## corrupt, and then `row` must not be used.
  row.realizedPath = stmt.columnText(3)
  let shape = realizedPathShapeError(row.realizedPath)
  if shape.len > 0:
    return "realized_path: " & shape
  let pid = stmt.columnBlob(0)
  if not copyDigestBlob(pid, row.prefixId):
    return "prefix_id: " & digestBlobLengthError(pid)
  row.packageName = stmt.columnText(1)
  row.version = stmt.columnText(2)
  row.adapter = stmt.columnText(4)
  let rd = stmt.columnBlob(5)
  if not copyDigestBlob(rd, row.receiptDigest):
    return "receipt_digest: " & digestBlobLengthError(rd)
  row.createdAtUnix = stmt.columnInt(6)
  ""

proc readUsablePrefixRow(s: Store; stmt: Statement; row: var PrefixRow):
    bool =
  ## `readPrefixRow`, reporting a corrupt row and answering false for it.
  let why = readPrefixRow(stmt, row)
  if why.len == 0:
    return true
  s.reportCorruptRow(CorruptPrefixRow(rowid: stmt.columnInt(7),
    realizedPath: stmt.columnText(3), why: why))
  false

proc lookupPrefix*(s: Store; prefixId: PrefixIdBytes):
    tuple[found: bool; row: PrefixRow] =
  ## The index row of `prefixId`. A corrupt row reads as absent (see
  ## above).
  var stmt = s.db.prepare(
    "SELECT " & PrefixRowColumns & " FROM prefixes WHERE prefix_id = ?")
  defer: stmt.finalize()
  stmt.bindBlob(1, prefixId)
  if stmt.step() == SqliteRow:
    var row: PrefixRow
    if s.readUsablePrefixRow(stmt, row):
      return (true, row)
  return (false, PrefixRow())

proc listPrefixes*(s: Store): seq[PrefixRow] =
  ## Every usable index row, by `realized_path`. Corrupt rows are skipped.
  var stmt = s.db.prepare(
    "SELECT " & PrefixRowColumns & " FROM prefixes ORDER BY realized_path")
  defer: stmt.finalize()
  while stmt.step() == SqliteRow:
    var row: PrefixRow
    if s.readUsablePrefixRow(stmt, row):
      result.add(row)

proc corruptPrefixRows*(s: Store): seq[CorruptPrefixRow] =
  ## Every row of `prefixes` that no reader uses, in rowid order.
  var stmt = s.db.prepare(
    "SELECT " & PrefixRowColumns & " FROM prefixes ORDER BY rowid")
  defer: stmt.finalize()
  while stmt.step() == SqliteRow:
    var row: PrefixRow
    let why = readPrefixRow(stmt, row)
    if why.len > 0:
      result.add(CorruptPrefixRow(rowid: stmt.columnInt(7),
        realizedPath: stmt.columnText(3), why: why))

proc lookupPrefixByRealizedPath*(s: Store; realizedPath: string):
    tuple[found: bool; row: PrefixRow] =
  ## The index row whose store-relative, forward-slash `realized_path` is
  ## exactly `realizedPath`. A corrupt row reads as absent.
  var stmt = s.db.prepare(
    "SELECT " & PrefixRowColumns & " FROM prefixes WHERE realized_path = ?")
  defer: stmt.finalize()
  stmt.bindText(1, realizedPath)
  if stmt.step() == SqliteRow:
    var row: PrefixRow
    if s.readUsablePrefixRow(stmt, row):
      return (true, row)
  (false, PrefixRow())

proc prefixOwningPath*(s: Store; path: string):
    tuple[found: bool; row: PrefixRow] =
  ## The realized prefix that contains `path` -- an installed executable, a
  ## launcher, a library -- or `found = false` when `path` is not inside a
  ## prefix of this store.
  ##
  ## Symlinks are resolved first, so a profile launcher or a `bin/` link
  ## that points into the store resolves to the prefix it points at. The
  ## owner is the deepest indexed prefix among `path`'s ancestors; a
  ## directory under the store root that the index does not know is not a
  ## prefix, however it is named.
  let real =
    try: expandFilename(path)
    except OSError: return (false, PrefixRow())
  let root =
    try: expandFilename(s.root)
    except OSError: return (false, PrefixRow())
  if not real.startsWith(root & DirSep):
    return (false, PrefixRow())
  let parts = toForwardSlash(real[root.len + 1 .. ^1]).split('/')
  for n in countdown(parts.len, 1):
    let candidate = parts[0 ..< n].join("/")
    let hit = s.lookupPrefixByRealizedPath(candidate)
    if hit.found:
      return hit
  (false, PrefixRow())

proc insertPrefixOrIgnore*(s: Store; row: PrefixRow): bool =
  ## Returns true if this caller actually inserted a row, false if the
  ## row was already present (the loser of the rename race).
  var stmt = s.db.prepare(
    "INSERT OR IGNORE INTO prefixes(prefix_id, package_name, version, " &
    "realized_path, adapter, receipt_digest, created_at) " &
    "VALUES (?, ?, ?, ?, ?, ?, ?)")
  defer: stmt.finalize()
  stmt.bindBlob(1, row.prefixId)
  stmt.bindText(2, row.packageName)
  stmt.bindText(3, row.version)
  stmt.bindText(4, row.realizedPath)
  stmt.bindText(5, row.adapter)
  stmt.bindBlob(6, row.receiptDigest)
  stmt.bindInt(7, row.createdAtUnix)
  discard stmt.step()
  s.db.changes() > 0

# ---------------------------------------------------------------------------
# Realization
# ---------------------------------------------------------------------------

proc allocateStagingDir*(s: var Store): string =
  result = s.tmpRoot / ("stage." & s.uniqueStoreToken())
  createDir(extendedPath(result))

proc absolutePrefixPath*(s: Store; relative: string): string =
  s.root / relative.replace('/', DirSep)

type
  RealizeOutcome* = enum
    roPublished
    roLoserOfRace
    roAlreadyPresent

  PrefixVerifyOutcome* = enum
    ## What ``verifyRealizedPrefix`` concluded about an indexed prefix.
    pvNotChecked     ## not asked (a prefix this call published itself)
    pvVerified       ## its tree hashed to the index's recorded digest
    pvCached         ## verified earlier in this thread; not re-hashed
    pvRecordedFirst  ## the row had no digest (an older build or the
                     ## index rebuild wrote it); this use recorded one
    pvUnrecorded     ## no digest recorded and the index is not writable
                     ## here (a read-only view): accepted as before
    pvMismatch       ## its tree does NOT match the recorded digest
    pvUnindexed      ## the index has no row for the prefix id
    pvMissing        ## the directory is not there

  PrefixVerification* = object
    outcome*: PrefixVerifyOutcome
    recorded*: PrefixIdBytes   ## the index's digest (when there was one)
    actual*: PrefixIdBytes     ## the tree's digest (when it was computed)
    diagnostic*: string

  RealizeResult* = object
    outcome*: RealizeOutcome
    prefixId*: PrefixIdBytes
    relativePath*: string
    absolutePath*: string
    row*: PrefixRow
    verification*: PrefixVerifyOutcome
      ## For ``roAlreadyPresent`` / ``roLoserOfRace``: how the existing
      ## prefix was accepted (``verifyRealizedPrefix``). ``pvNotChecked``
      ## for a prefix this call published itself.
    replacedUntrusted*: bool
      ## A directory was found at the prefix path that did not verify (its
      ## tree does not match the index's record, or the index has no row
      ## for it); it was moved to ``gc/pending-deletion/`` and this call
      ## published a fresh realisation in its place. ``integrityDiagnostic``
      ## says what was found.
    integrityDiagnostic*: string

  PerOutputRealize* = object
    ## Recipe-Val M8: one entry per Nix-style package output that a
    ## multi-output realize call materialised. ``name`` matches the
    ## ``MultiOutputSpec.outputName`` the caller supplied; the other
    ## fields mirror the single-output :type:`RealizeResult` shape so
    ## downstream consumers (closure builders, peer-cache fetchers,
    ## ``repro why``) can iterate per-output prefixes without special
    ## casing.
    name*: string
    outcome*: RealizeOutcome
    prefixId*: PrefixIdBytes
    relativePath*: string
    absolutePath*: string

  MultiOutputResult* = object
    ## Result envelope from :proc:`realizeMultiOutput`. ``perOutput``
    ## carries one entry per declared output, in declaration order;
    ## the sealed ``outputPrefixes`` table on every receipt also
    ## stores the same name→relativePath mapping so a downstream
    ## consumer that opens the ``bin`` prefix can discover its
    ## ``man`` / ``doc`` / ``dev`` siblings without re-querying the
    ## store index.
    perOutput*: seq[PerOutputRealize]

const PrefixMaterializeAllowSharedInodeDefault* = true
  ## The materialisation side's shared-inode policy, and it is the
  ## OPPOSITE of the ingest side's — which is why it needs its own named
  ## constant rather than borrowing
  ## ``CasIngestAllowSharedInodeDefault``.
  ##
  ## The two directions are not symmetric and the asymmetry is the whole
  ## argument:
  ##
  ##   * **Ingest** (build tree → store) shares an inode between a file
  ##     the build system is still going to write to and the stored blob.
  ##     Every compiler's ``-o`` is ``O_WRONLY|O_CREAT|O_TRUNC``, so the
  ##     next rebuild rewrites the store through the shared name. That is
  ##     why ``CasIngestAllowSharedInodeDefault`` is ``false``.
  ##   * **Materialisation** (→ prefix) writes into a staging directory
  ##     the store allocated and then publishes it by an atomic rename,
  ##     after which the prefix is treated as immutable. Nothing in the
  ##     store ever reopens a published prefix for writing, so a shared
  ##     inode on this side has no writer on either end of it.
  ##
  ## So the hazard that justifies ``false`` on the way IN does not exist
  ## on the way OUT, and defaulting to ``false`` here would buy nothing
  ## while turning every prefix realisation into a full byte copy.
  ##
  ## **Be precise about the SOURCE, because the argument depends on it.**
  ## The two production callers of ``materializeDirectory``
  ## (``realizeDirectoryAsPrefix`` and ``realizeMultiOutput``) are handed
  ## a directory by an adapter — an unpacked tarball, a Nix store path, a
  ## per-output staging tree — not a blob out of ``cas/``. The default is
  ## sound because none of those is a build tree a compiler is still
  ## going to ``-o`` into, and because it is what the pre-existing
  ## implementation already did: it called ``createHardlink``
  ## unconditionally, with no flag to read. What changed is that the
  ## choice is now NAMED and can be declined, not that the arm was
  ## switched on.
  ##
  ## **This is stated as a decision, not inherited as a default.** A
  ## caller whose source is a tree someone else may still write to, or
  ## which materialises into a directory it intends to WRITE TO in place,
  ## must pass ``false`` and take the copy.
  ##
  ## **DO NOT read this as "materialisation is safe, so turn the arm on
  ## everywhere."** ``repro_cas_store``'s
  ## ``CasMaterializeAllowSharedInodeDefault`` is ``false`` and must stay
  ## that way: ``casMaterialize`` restores a blob into a destination the
  ## CALLER chose, which is typically a build tree an action is about to
  ## open and truncate. The distinction is not ingest-versus-
  ## materialisation, it is **who owns the destination and whether
  ## anything will write to it** — and only this path can answer "the
  ## store does, and nothing will".

type
  MaterializeFallbackReason* = enum
    ## Why one file did not get the mechanism the pair supports. Derived
    ## from the operation's own ``LinkOutcome``, never guessed.
    mfrNone = "none"
    mfrLinkLimit = "per-file-link-cap"
      ## NTFS caps a file at 1023 links. A property of THIS blob, not of
      ## the filesystem pair — see ``isPerFileFallback``.
    mfrCrossDevice = "cross-device"
    mfrUnsupported = "unsupported"
    mfrArmDisabled = "shared-inode-arm-disabled"
    mfrOther = "other"

  MaterializeReport* = object
    ## What a materialisation actually did, per file.
    ##
    ## It exists because the previous return value was a single string in
    ## {"hardlink", "mixed", "copy"}, and "mixed" is precisely the answer
    ## that matters and precisely the answer that says nothing: it cannot
    ## distinguish one capped blob from a filesystem that refused every
    ## link. A fallback that is only visible as a size is a fallback
    ## discovered by an overlay being fat, which is late and gives no
    ## cause.
    files*: int
      ## Regular files. ``hardlinked + copied == files``.
    hardlinked*: int
    copied*: int
    symlinks*: int
      ## Symbolic links, to files or to directories, recreated with their
      ## target text. Never linked or copied, so never in ``files``.
    directories*: int
      ## Directories created, empty ones included.
    perFileFallbacks*: int
      ## Files that fell back for a reason that is a property of the FILE.
      ## These must not be read as a defect in the pair.
    reasons*: array[MaterializeFallbackReason, int]
    capabilityProbed*: bool
    hardlinkAvailable*: bool
    diagnostic*: string
      ## Human-readable; safe to log, never parsed.

var materializeLinkAttemptHook*: proc (src, dst: string): LinkAttempt {.closure.}
  ## TEST SEAM. ``nil`` in production, and nothing in the store ever sets
  ## it.
  ##
  ## Consulted immediately before each real ``attemptHardlink``. A return
  ## whose ``outcome`` is ``loOk`` means "no injection, do the real
  ## thing"; any other outcome is used INSTEAD of attempting the link, and
  ## the destination is left uncreated — which is what a genuinely failed
  ## ``CreateHardLinkW`` / ``link()`` also leaves behind.
  ##
  ## It exists for one reason, and the reason is the same shape as the one
  ## ``casIngestRaceWindowHook`` carries: **NTFS's 1023-link cap is not
  ## reachable on any other filesystem.** ext4 allows 65 000 links, so a
  ## test that drove a real inode to the cap on Linux would never reach
  ## it, and a test that only ran on Windows would leave the fallback
  ## unexercised everywhere else. The seam makes "this one file is at its
  ## link cap" a deterministic input rather than a filesystem the test
  ## cannot obtain.
  ##
  ## It does NOT stand in for the per-file loop: the accompanying test
  ## also materialises one real entry into more than 1023 real
  ## destinations on the real filesystem, so the loop's per-file
  ## behaviour and the cache's survival are measured against the OS and
  ## not against this hook.

proc reasonFor(attempt: LinkAttempt): MaterializeFallbackReason =
  if attempt.isPerFileFallback(): mfrLinkLimit
  else:
    case attempt.outcome
    of loOk: mfrNone
    of loCrossDevice: mfrCrossDevice
    of loUnsupported: mfrUnsupported
    else: mfrOther

proc removeLinkName(path: string; toDirectory: bool) =
  ## Unlink the symbolic link ``path`` itself, never what it points at.
  ## On Windows a link to a directory is a directory entry and only
  ## ``RemoveDirectoryW`` removes it (``DeleteFileW`` refuses it, and
  ## ``removeDir`` would descend into the target and empty it).
  ## ``toDirectory`` is the link's OWN kind, the directory attribute of the
  ## reparse point, not its target's: a link made without the directory
  ## flag is a file entry even when it resolves to a directory, and
  ## ``RemoveDirectoryW`` refuses it.
  when defined(windows):
    if toDirectory:
      if winlean.removeDirectoryW(newWideCString(extendedPath(path))) == 0:
        raiseOSError(osLastError(), "cannot remove directory link " & path)
      return
  removeFile(extendedPath(path))

type DestinationName = enum
  dnAbsent       ## nothing there, or what was there has been unlinked
  dnKeptDirectory  ## a real directory, kept for the source's directory
  dnSameInode    ## already the source file's inode; left as it is

proc clearDestinationName(src, dst: string; sourceKind: PathComponent;
                          keepSharedInode: bool): DestinationName =
  ## Make the name ``dst`` safe to receive the source entry ``src``, so
  ## nothing is ever written through it (Local-Content-Addressed-Store
  ## §"Write Protocol" step 3a, and ``repro store materialize``, which
  ## runs this same loop): a symbolic link or a regular file already there
  ## is unlinked first, at every depth, whatever kind of entry replaces it.
  ##
  ## Without this a destination link to a directory was accepted by
  ## ``createDir`` and the files below it were copied into the link's
  ## target, outside the destination; a link to a file was opened for
  ## writing by the copy fallback; and a regular file a previous
  ## materialisation hardlinked was truncated in place, rewriting that
  ## earlier source's file. A second pass from the same source opened the
  ## shared inode for truncation and emptied the source's own file.
  ##
  ## The exemptions step 3a names:
  ## - a real directory where the source has a directory is kept, and the
  ##   source is overlaid into it (``dnKeptDirectory``);
  ## - a regular file that already is the source file's inode stays when a
  ##   shared inode is what this pass would make (``dnSameInode``);
  ## - a real directory where the source has a file or a link, and a
  ##   regular file where the source has a directory, fail the write:
  ##   replacing either would delete something the source does not
  ##   account for.
  let p = extendedPath(dst)
  if not (symlinkExists(p) or fileExists(p) or dirExists(p)):
    return dnAbsent
  let kind = getFileInfo(p, followSymlink = false).kind
  case kind
  of pcDir:
    if sourceKind == pcDir:
      return dnKeptDirectory
    raise newException(StoreError, "materialize destination " & dst &
      " is a directory where the source has a file or a link; refusing " &
      "to replace it")
  of pcLinkToFile, pcLinkToDir:
    # ``getFileInfo(followSymlink = false)`` classifies a Windows link by
    # its own directory attribute, which is what decides how it is removed.
    removeLinkName(dst, kind == pcLinkToDir)
  of pcFile:
    if sourceKind == pcDir:
      raise newException(StoreError, "materialize destination " & dst &
        " is a file where the source has a directory; refusing to " &
        "replace it")
    if sourceKind == pcFile and keepSharedInode and
        sameFile(extendedPath(src), p):
      return dnSameInode
    removeFile(p)
  dnAbsent

proc recreateSymlink(target, dst: string; toDirectory: bool) =
  ## A symbolic link at ``dst`` whose target text is ``target``, exactly as
  ## read from the source, relative or absolute. On Windows a link's kind
  ## (file or directory) is fixed at creation; the caller passes the kind
  ## ``treeEntries`` would record for the source entry, because
  ## ``std/os.createSymlink`` guesses it by testing ``target`` against the
  ## current directory, which is wrong for every relative target.
  ##
  ## The caller has already cleared ``dst`` (``clearDestinationName``).
  when defined(windows):
    const symbolicLinkFlagDirectory = 1'i32
    const symbolicLinkFlagAllowUnprivilegedCreate = 2'i32
    let flag = symbolicLinkFlagAllowUnprivilegedCreate or
      (if toDirectory: symbolicLinkFlagDirectory else: 0'i32)
    var wTarget = newWideCString(target.replace('/', '\\'))
    var wDst = newWideCString(extendedPath(dst))
    if winlean.createSymbolicLinkW(wDst, wTarget, flag) == 0:
      raiseOSError(osLastError(), "cannot create symbolic link " & dst &
        " -> " & target)
  else:
    createSymlink(target, dst)

proc materializeDirectory*(srcDir, dstDir: string;
                           report: var MaterializeReport;
                           allowSharedInode =
                             PrefixMaterializeAllowSharedInodeDefault) =
  ## Reproduce ``srcDir``'s file tree under ``dstDir``, preferring a
  ## hardlink and falling back to a copy PER FILE, and record what
  ## happened.
  ##
  ## **Availability is probed, never predicted.** The mechanism comes
  ## from ``preferredMechanisms`` over a real ``linkCapabilities`` probe
  ## of the (source → destination) pair, so a cross-volume destination
  ## degrades to copy because ``link()`` said ``EXDEV`` /
  ## ``ERROR_NOT_SAME_DEVICE``, not because anyone read a mount table.
  ## This replaces a bare ``try: createHardlink except OSError: copy``,
  ## which could not tell a capped blob from an unsupported filesystem
  ## from a permission error, and therefore could not report any of them.
  ##
  ## **A per-file limit drops THIS file to copy and nothing else.** The
  ## cached pair capability is deliberately left alone
  ## (``isPerFileFallback``): NTFS's 1023-link cap is a property of one
  ## blob, so treating it as a verdict on the filesystem would turn every
  ## subsequent file into a copy because one file was popular.
  ##
  ## **The destination is the source's tree, entry for entry**
  ## (Local-Content-Addressed-Store §"Write Protocol" step 3): the same
  ## entries ``storeTreeDigest`` covers. A directory is created even when
  ## it is empty. A symbolic link, to a file or to a directory, is recreated
  ## as a link with the same target text: it is never followed, never
  ## copied (``copyFile`` would publish the bytes it resolves to, a frozen
  ## copy of a runtime dependency's file) and never hardlinked (``link(2)``
  ## follows it on macOS, so the hardlink arm would not even agree with
  ## itself across platforms). A link to a directory is not descended into.
  ## Without this, one source tree published as two different trees
  ## depending on whether the store shared the source's filesystem, and the
  ## prefix lacked directory links and empty directories its realization id
  ## had been computed over (reprobuild-pm issue 2026-11-15, "store
  ## materialization drops directory links and empty directories").
  report = MaterializeReport()
  if not dirExists(extendedPath(srcDir)):
    raise newException(StoreError, "materialize source missing: " & srcDir)
  # Onto itself, every destination name is the source entry: clearing it
  # for its replacement would unlink the source's own link or file.
  if dirExists(extendedPath(dstDir)) and
      sameFile(extendedPath(srcDir), extendedPath(dstDir)):
    raise newException(StoreError, "materialize destination " & dstDir &
      " is the source directory " & srcDir & "; refusing to materialize " &
      "a tree onto itself")
  createDir(extendedPath(dstDir))

  let cap = linkCapabilities(srcDir, dstDir)
  report.capabilityProbed = cap.probed
  report.hardlinkAvailable = cap.hardlink
  let mechanisms = cap.preferredMechanisms(allowSharedInode = allowSharedInode)
  # ``lmReflink`` is not attempted here. A prefix directory is published
  # by rename and then read-only, so the copy-on-write safety a reflink
  # buys over a hardlink has nothing to protect against, and the hardlink
  # is the cheaper of the two.
  let mayHardlink = lmHardlink in mechanisms

  if not mayHardlink:
    report.diagnostic =
      if cap.hardlink and not allowSharedInode:
        "copy: the pair supports hardlinks but the shared-inode arm is " &
        "disabled by this caller"
      elif not cap.probed:
        "copy: the filesystem pair could not be probed (" & cap.describe() & ")"
      else:
        "copy: the pair offers no hardlink arm [" & cap.describe() & "]"

  for entry in walkDirRec(extendedPath(srcDir), yieldFilter = {pcFile,
      pcLinkToFile, pcDir, pcLinkToDir}, followFilter = {pcDir},
      relative = true):
    let src = srcDir / entry
    let dst = dstDir / entry
    # ``walkDirRec`` yields a directory before anything below it, so the
    # parent of ``dst`` is already a real directory this loop made or
    # kept; no ``createDir`` of the parent here, because ``createDir``
    # accepts a link to a directory and would let the entry escape.
    let kind = getFileInfo(extendedPath(src), followSymlink = false).kind
    let existing = clearDestinationName(src, dst, kind,
      keepSharedInode = mayHardlink)
    case kind
    of pcDir:
      if existing != dnKeptDirectory:
        createDir(extendedPath(dst))
      report.directories.inc
      continue
    of pcLinkToFile, pcLinkToDir:
      # The same classification ``treeEntries`` makes, so the published
      # link is the kind the digest recorded.
      let toDirectory = kind == pcLinkToDir or dirExists(extendedPath(src))
      recreateSymlink(readSymlinkTarget(extendedPath(src)), dst, toDirectory)
      report.symlinks.inc
      continue
    of pcFile:
      discard
    report.files.inc

    var linked = false
    if existing == dnSameInode:
      # Already the shared inode this arm would make; re-linking it would
      # only churn the name.
      linked = true
      report.hardlinked.inc
    elif mayHardlink:
      var attempt = LinkAttempt(outcome: loOk)
      if materializeLinkAttemptHook != nil:
        attempt = materializeLinkAttemptHook(src, dst)
      if attempt.outcome == loOk:
        attempt = attemptHardlink(src, dst)
      if attempt.outcome == loOk:
        linked = true
        report.hardlinked.inc
      else:
        let reason = reasonFor(attempt)
        report.reasons[reason].inc
        if attempt.isPerFileFallback():
          report.perFileFallbacks.inc
        elif report.diagnostic.len == 0:
          # Only the FIRST pair-level reason is kept: a cross-volume
          # destination produces one per file and a log line per file is
          # how a real diagnostic gets scrolled away.
          report.diagnostic = "hardlink: " & attempt.message &
            " [" & cap.describe() & "]"
    else:
      report.reasons[
        if cap.hardlink and not allowSharedInode: mfrArmDisabled
        else: mfrUnsupported].inc

    if not linked:
      # With the source's permissions: ``copyFile`` creates the file with
      # the default mode, which drops the executable bit, and the tree
      # digest (so the realization id) covers that bit. The hardlink arm
      # shares the inode and so the mode; the copy arm must agree with it.
      copyFileWithPermissions(extendedPath(src), extendedPath(dst),
        ignorePermissionErrors = false)
      report.copied.inc

proc describeMechanism*(report: MaterializeReport): string =
  ## The three-valued summary the receipt records, preserved verbatim so
  ## the on-disk ``materializationMechanism`` field keeps its existing
  ## vocabulary. Callers that need to know WHY should read the report.
  if report.hardlinked > 0 and report.copied == 0: "hardlink"
  elif report.hardlinked > 0: "mixed"
  else: "copy"

proc jsonEscape(s: string): string =
  for ch in s:
    case ch
    of '"': result.add "\\\""
    of '\\': result.add "\\\\"
    of '\n': result.add "\\n"
    of '\r': result.add "\\r"
    of '\t': result.add "\\t"
    else:
      if ch < ' ': result.add "\\u" & toHex(ord(ch), 4)
      else: result.add ch

proc renderMaterializeReportText*(report: MaterializeReport;
                                  srcDir, dstDir: string): string =
  ## Human-readable rendering of what a materialisation actually did.
  ##
  ## The per-cause fallback breakdown is NOT optional decoration. A
  ## consumer that composes a tree out of store entries degrades to full
  ## byte copies for four unrelated reasons — a per-file link cap, a
  ## cross-device destination, a filesystem with no link arm, and a
  ## caller that passed ``allowSharedInode = false`` — and all four
  ## produce a CORRECT tree at N times the disk and the I/O. Nothing
  ## fails and nothing logs, so the only way the cause is ever known is
  ## if the mechanism that took the decision reports it at the time.
  ## Reporting only the size defers the discovery to whoever notices the
  ## tree is fat, which is late and names no cause.
  var lines: seq[string]
  lines.add "repro store materialize: " & srcDir & " -> " & dstDir
  lines.add "mechanism: " & report.describeMechanism()
  lines.add "files: " & $report.files
  lines.add "hardlinked: " & $report.hardlinked
  lines.add "copied: " & $report.copied
  lines.add "per-file fallbacks: " & $report.perFileFallbacks
  lines.add "symlinks: " & $report.symlinks
  lines.add "directories: " & $report.directories
  for reason in MaterializeFallbackReason:
    if reason == mfrNone: continue
    if report.reasons[reason] > 0:
      lines.add "fallback " & $reason & ": " & $report.reasons[reason]
  lines.add "capability probed: " & (if report.capabilityProbed: "yes" else: "no")
  lines.add "hardlink available: " & (if report.hardlinkAvailable: "yes" else: "no")
  if report.diagnostic.len > 0:
    lines.add "diagnostic: " & report.diagnostic
  lines.join("\n")

proc renderMaterializeReportJson*(report: MaterializeReport;
                                  srcDir, dstDir: string): string =
  ## The same report, machine-readable, so a composer can decide rather
  ## than a human can read. Same reasoning as ``renderMaterializeReportText``.
  var reasons: seq[string]
  for reason in MaterializeFallbackReason:
    if reason == mfrNone: continue
    reasons.add "\"" & $reason & "\": " & $report.reasons[reason]
  result = "{\"schema\": \"reprobuild.store-materialize.v1\"" &
    ", \"source\": \"" & jsonEscape(srcDir) & "\"" &
    ", \"destination\": \"" & jsonEscape(dstDir) & "\"" &
    ", \"mechanism\": \"" & report.describeMechanism() & "\"" &
    ", \"files\": " & $report.files &
    ", \"hardlinked\": " & $report.hardlinked &
    ", \"copied\": " & $report.copied &
    ", \"per_file_fallbacks\": " & $report.perFileFallbacks &
    ", \"symlinks\": " & $report.symlinks &
    ", \"directories\": " & $report.directories &
    ", \"fallback_reasons\": {" & reasons.join(", ") & "}" &
    ", \"capability_probed\": " & (if report.capabilityProbed: "true" else: "false") &
    ", \"hardlink_available\": " & (if report.hardlinkAvailable: "true" else: "false") &
    ", \"diagnostic\": \"" & jsonEscape(report.diagnostic) & "\"}"

proc materializeViaHardlinkOrCopy*(srcDir, dstDir: string;
                                  mechanism: var string) =
  ## Backwards-compatible wrapper: ``materializeDirectory`` with the
  ## report reduced to the three-valued mechanism string its existing
  ## callers already store in the receipt.
  var report: MaterializeReport
  materializeDirectory(srcDir, dstDir, report)
  mechanism = report.describeMechanism()

# ---------------------------------------------------------------------------
# Prefix content integrity (G7)
# ---------------------------------------------------------------------------
#
# A prefix id is a realisation hash of the INPUTS, not of the bytes, so the
# name alone cannot tell a reader whether the directory holds what the
# realisation produced, and anyone who can write `prefixes/` can compute a
# future id and pre-place a directory (with a `.repro-receipt` naming it:
# the receipt is unsigned). Two rules close what the store itself can close:
#
#   1. A directory is a realised prefix only if the INDEX has a row for it.
#      The receipt is never authority for adoption: an unindexed directory
#      at a prefix path is displaced, not adopted, and the writer publishes
#      its own realisation there (`realizePrefix`'s rename-loser path, and
#      `apt_closure.ensureIndexed`).
#   2. The row records the tree digest its writer published
#      (`content_digest`, `prefixTreeDigest`), and a use of an existing
#      prefix checks the directory against it. A mismatch is "absent": the
#      directory goes to `gc/pending-deletion/`, the prefix is realised
#      again in place, and the row is updated (not deleted, which would
#      cascade away every root's hold on it).
#
# Cost and policy. Hashing a tree on EVERY hit would put a full read of
# every prefix on every `realize` call. The check is therefore made on the
# FIRST use of a (store, prefix, recorded digest) in a thread and
# remembered for that thread's life (`forgetVerifiedPrefixes` drops it).
# What that leaves: an edit made after a process verified a prefix is
# caught by the NEXT process, not by this one.
#
# What this cannot close. `index.db` lives in the same root. A writer that
# can edit it can record any digest it likes, or insert a row (a NULL
# digest is recorded on first use -- trust on first use -- so rows written
# by an older `repro`, or rebuilt from receipts by `recover`, keep
# working). Against such a writer only the deployment can help: the store
# root must not be writable by it (Store-Daemon-And-Multi-User-Coordination
# §"Security Properties"; Production-Runners-And-Shared-Store PM3).
#
# The digest covers every entry's relative path and kind, a regular file's
# size and BLAKE3, a symlink's target, and the `.repro-receipt` bytes. It
# deliberately does NOT cover permission bits: `repro store optimise`
# collapses byte-identical files onto one inode whatever their modes, so a
# mode is not stable for the life of an honest prefix.

const PrefixTreeDigestDomain = "reprobuild.prefix-tree.v1"

proc hashPrefixTree(hasher: Blake3Hasher; root, rel: string) =
  let dir = if rel.len == 0: root else: root / rel
  var names: seq[string] = @[]
  for kind, name in walkDir(extendedPath(dir), relative = true,
                            checkDir = true):
    names.add(name)
  names.sort(system.cmp[string])
  for name in names:
    let childRel = if rel.len == 0: name else: rel & "/" & name
    let abs = root / childRel
    let h = hashRegularNoFollow(abs)
    var rec: seq[byte] = @[]
    rec.writeString(toForwardSlash(childRel))
    rec.add(byte(ord(h.kind)))
    case h.kind
    of 'f':
      rec.writeU64Le(h.size)
      for b in h.digest: rec.add(b)
    of 'l':
      var target = ""
      try: target = expandSymlink(extendedPath(abs))
      except OSError: target = "\0unreadable"
      rec.writeString(target)
    else:
      discard
    hasher.update(rec)
    if h.kind == 'd':
      hashPrefixTree(hasher, root, childRel)

proc prefixTreeDigest*(dir: string): PrefixIdBytes =
  ## BLAKE3-256 over a deterministic walk of the prefix tree at ``dir``
  ## (byte-wise sorted names, depth first), never following a symlink and
  ## never opening anything but a regular file. See "Prefix content
  ## integrity" for what it covers. Raises ``OSError`` when ``dir`` is not
  ## a readable directory.
  var hasher = blake3.initHasher()
  try:
    hasher.update(PrefixTreeDigestDomain)
    hashPrefixTree(hasher, dir, "")
    result = hasher.finalize()
  finally:
    hasher.close()

proc prefixContentRecord(s: Store; prefixId: PrefixIdBytes):
    tuple[found, recorded: bool; digest: PrefixIdBytes] =
  var q: Statement
  try:
    q = s.db.prepare("SELECT content_digest FROM prefixes WHERE prefix_id = ?")
  except SqliteError:
    # An index without the column (a read-only view an older build
    # created): the row's existence is all there is to go on.
    let lookup = s.lookupPrefix(prefixId)
    return (lookup.found, false, default(PrefixIdBytes))
  defer: q.finalize()
  q.bindBlob(1, prefixId)
  if q.step() != SqliteRow:
    return (false, false, default(PrefixIdBytes))
  result.found = true
  if not q.columnIsNull(0):
    let raw = q.columnBlob(0)
    if raw.len == 32:
      result.recorded = true
      for i in 0 ..< 32: result.digest[i] = raw[i]

proc recordPrefixContentDigest(s: Store; prefixId, digest: PrefixIdBytes;
                               onlyIfUnrecorded: bool): bool =
  ## Store ``digest`` on the row. ``false`` when nothing changed (no row,
  ## already recorded and ``onlyIfUnrecorded``, or the index refused the
  ## write).
  try:
    var u = s.db.prepare(
      if onlyIfUnrecorded:
        "UPDATE prefixes SET content_digest = ? WHERE prefix_id = ? " &
        "AND content_digest IS NULL"
      else:
        "UPDATE prefixes SET content_digest = ? WHERE prefix_id = ?")
    defer: u.finalize()
    u.bindBlob(1, digest)
    u.bindBlob(2, prefixId)
    discard u.step()
    s.db.changes() > 0
  except SqliteError:
    false

var verifiedPrefixes {.threadvar.}: HashSet[string]
  ## (store root, prefix id, recorded digest) triples this thread has
  ## already checked. See "Prefix content integrity" for why first use.

proc verifiedKey(s: Store; prefixId, digest: PrefixIdBytes;
                 absolutePath: string): string =
  s.root & "\0" & hexOf(prefixId) & "\0" & hexOf(digest) & "\0" & absolutePath

proc forgetVerifiedPrefixes*() =
  ## Drop this thread's memo of verified prefixes, so the next use of each
  ## re-hashes it. For tests and for a long-lived process that wants to
  ## re-check what it already uses.
  verifiedPrefixes.clear()

proc verifyRealizedPrefix*(s: var Store; prefixId: PrefixIdBytes;
                           absolutePath: string;
                           useMemo = true): PrefixVerification =
  ## Check the directory at ``absolutePath`` against the index's record
  ## for ``prefixId``. Never modifies the directory. Records a digest on a
  ## row that has none (``pvRecordedFirst``). Callers treat ``pvMismatch``,
  ## ``pvUnindexed`` and ``pvMissing`` as "not realised".
  let rec = s.prefixContentRecord(prefixId)
  if not rec.found:
    result.outcome = pvUnindexed
    result.diagnostic = "the store index has no row for prefix " &
      hexOf(prefixId)
    return
  var rootKind: PathComponent
  try:
    rootKind = getFileInfo(extendedPath(absolutePath),
                           followSymlink = false).kind
  except OSError:
    result.outcome = pvMissing
    return
  if rootKind != pcDir:
    # The store only ever renames a directory into place. A symlink (or a
    # file) at the prefix path is someone else's redirect, whatever the
    # tree it points at hashes to today.
    result.outcome = pvMismatch
    result.recorded = rec.digest
    result.diagnostic = "prefix path " & absolutePath & " is not a " &
      "directory the store published (found " & $rootKind & ")"
    return
  result.recorded = rec.digest
  if rec.recorded and useMemo and
      s.verifiedKey(prefixId, rec.digest, absolutePath) in verifiedPrefixes:
    result.outcome = pvCached
    result.actual = rec.digest
    return
  try:
    result.actual = prefixTreeDigest(absolutePath)
  except OSError as err:
    result.outcome = pvMismatch
    result.diagnostic = "prefix " & absolutePath & " could not be read " &
      "for verification: " & err.msg
    return
  if rec.recorded:
    if result.actual == rec.digest:
      result.outcome = pvVerified
      verifiedPrefixes.incl(s.verifiedKey(prefixId, rec.digest, absolutePath))
    else:
      result.outcome = pvMismatch
      result.diagnostic = "prefix " & absolutePath & " does not match " &
        "the store index's record of it (recorded tree " &
        hexOf(rec.digest) & ", found " & hexOf(result.actual) & ")"
    return
  if s.recordPrefixContentDigest(prefixId, result.actual,
                                 onlyIfUnrecorded = true):
    result.outcome = pvRecordedFirst
    result.recorded = result.actual
    verifiedPrefixes.incl(s.verifiedKey(prefixId, result.actual, absolutePath))
    return
  # Nothing was written: either another writer recorded one first (check
  # against it) or this index is not writable here.
  let again = s.prefixContentRecord(prefixId)
  if again.found and again.recorded:
    result.recorded = again.digest
    if again.digest == result.actual:
      result.outcome = pvVerified
      verifiedPrefixes.incl(s.verifiedKey(prefixId, again.digest,
                                          absolutePath))
    else:
      result.outcome = pvMismatch
      result.diagnostic = "prefix " & absolutePath & " does not match " &
        "the store index's record of it (recorded tree " &
        hexOf(again.digest) & ", found " & hexOf(result.actual) & ")"
    return
  result.outcome = pvUnrecorded

proc quarantineUnique(s: var Store; relativePath: string): string
proc appendAudit(s: var Store; action: GcAction; prefixId: PrefixIdBytes;
                 reason: string)

var prefixIntegrityLogHook* {.threadvar.}: proc (message: string) {.closure, gcsafe.}
  ## Where a displaced prefix is reported, besides ``RealizeResult``.
  ## ``nil`` (the default) writes one line to stderr. Per thread, like
  ## ``casRepairLogHook``.

proc reportPrefixIntegrity(message: string) =
  if prefixIntegrityLogHook != nil:
    prefixIntegrityLogHook(message)
  else:
    try: stderr.writeLine(message) except IOError: discard

proc displaceUntrustedPrefix(s: var Store; prefixId: PrefixIdBytes;
                             relativePath, why: string): string =
  ## Move whatever is at ``relativePath`` (store-relative,
  ## ``prefixes/<package>/<directory>``) out of the way of a fresh
  ## realisation: a directory to ``gc/pending-deletion/`` (kept for the GC
  ## grace, so the evidence survives), anything else (a symlink, a file)
  ## unlinked, never followed. Records it in ``gc_audit`` and reports it.
  ## Returns the diagnostic.
  ##
  ## It acts only inside the store root. When a symbolic link on the way
  ## (``prefixes/<package>`` itself, say) leads somewhere else, it raises
  ## ``EPathNotContained`` and moves nothing: the realisation fails rather
  ## than act on a directory outside the store.
  let found = containedKind(s.root, toForwardSlash(relativePath))
  if not found.contained:
    raise newException(EPathNotContained, "refusing to replace " &
      relativePath & " in the store " & s.root & ": " & found.why)
  var movedTo = ""
  let present = found.kind != ckAbsent
  case found.kind
  of ckDirectory:
    movedTo = s.quarantineUnique(relativePath)
  of ckLink, ckOther:
    removeContained(s.root, toForwardSlash(relativePath))
  of ckAbsent:
    discard
  result = "repro store: " & why & "; " &
    (if movedTo.len > 0: "moved it to " & movedTo
     elif present: "removed it"
     else: "it was already gone") &
    " and realised the prefix again"
  try:
    s.appendAudit(gaQuarantine, prefixId, result)
  except CatchableError:
    discard
  reportPrefixIntegrity(result)

proc publishRowLocked(s: var Store; row: PrefixRow;
                      contentDigest: PrefixIdBytes; replacing: bool): bool =
  ## The index step of the write protocol plus the content record, inside
  ## the caller's write transaction, after this writer's rename put a
  ## fresh directory at the prefix path. With ``replacing`` (the row
  ## exists but described a directory that was missing or did not verify)
  ## the row is UPDATED to describe the new directory -- not deleted,
  ## which would cascade away every root's hold. The update includes the
  ## path: a row that recorded an older build's 16-hex name whose directory
  ## now belongs to another id is moved to the 40-hex name the directory
  ## was published at (``placePrefix``). Returns whether this call
  ## created or replaced the row; ``false`` is the pre-existing
  ## ``INSERT OR IGNORE`` loser, which leaves the row alone.
  result = s.insertPrefixOrIgnore(row)
  if result:
    discard s.recordPrefixContentDigest(row.prefixId, contentDigest,
                                        onlyIfUnrecorded = false)
  elif replacing:
    var u = s.db.prepare(
      "UPDATE prefixes SET receipt_digest = ?, created_at = ?, " &
      "realized_path = ? WHERE prefix_id = ?")
    defer: u.finalize()
    u.bindBlob(1, row.receiptDigest)
    u.bindInt(2, row.createdAtUnix)
    u.bindText(3, row.realizedPath)
    u.bindBlob(4, row.prefixId)
    discard u.step()
    discard s.recordPrefixContentDigest(row.prefixId, contentDigest,
                                        onlyIfUnrecorded = false)
    result = true

proc publishStagedPrefix(s: var Store; stage: string; row: PrefixRow;
                         contentDigest: PrefixIdBytes; replacing: var bool;
                         res: var RealizeResult; readOnly = false) =
  ## Steps 5-6 of the write protocol for a sealed ``stage``: rename it to
  ## ``res.absolutePath`` and index it, or settle as the loser of the
  ## rename against a VERIFIED existing prefix. Fills ``res``'s
  ## ``outcome``, ``row``, ``verification`` and integrity fields. The
  ## caller removes ``stage`` if this raises.
  ##
  ## Durability (§"Write Protocol" steps 4a and 5a): the staged tree is
  ## flushed before the rename, and the directory that receives the rename
  ## is flushed after it, both before the index transaction commits. So a
  ## power cut leaves either no row, or a row naming a tree whose data and
  ## name are on disk.
  ##
  ## ``readOnly`` (§"Read-Only Prefixes"): the caller stripped every write
  ## bit below ``stage`` but not ``stage``'s own, which the rename to a new
  ## parent needs. It is stripped here, after the rename and before the row
  ## commits, so no index row ever names a writable tree.
  syncTreeDurably(stage)
  let packageDir = parentDir(res.absolutePath)
  let packageDirExisted = dirExists(extendedPath(packageDir))
  createDir(extendedPath(packageDir))
  if not packageDirExisted:
    # A first version of a package creates ``prefixes/<pkg>/``; its name in
    # ``prefixes/`` must survive as well as the prefix inside it.
    syncDirectoryDurably(parentDir(packageDir))
  # Publish (atomic rename) and index in ONE write transaction, so a
  # writer whose rename loses reads the winner's row, not the gap
  # between the winner's rename and its insert (which would otherwise
  # look exactly like an unindexed, planted directory).
  var attempt = 0
  while true:
    inc attempt
    var renameError = ""
    s.db.exec("BEGIN IMMEDIATE")
    var committed = false
    try:
      # Never rename onto an occupied path. On Windows `moveDir` cannot
      # replace a directory and falls back to COPYING the stage into it,
      # which would merge this realisation into whatever is there (a
      # planted tree's extra files survive) and index the merge under the
      # stage's digest. On POSIX an empty directory would be replaced
      # silently. Either way the occupant is settled below instead. Under
      # this transaction no other store writer can publish here between
      # the check and the rename.
      var occupied = true
      try:
        discard getFileInfo(extendedPath(res.absolutePath),
                            followSymlink = false)
      except OSError:
        occupied = false
      if occupied:
        renameError = "the prefix path is already occupied"
      else:
        try:
          moveDir(extendedPath(stage), extendedPath(res.absolutePath))
        except OSError as err:
          renameError = err.msg
      if renameError.len == 0:
        # Make the rename durable before the index names its result. A
        # failure here rolls the transaction back and leaves an unindexed
        # directory, which recovery verifies against its receipt.
        if readOnly:
          stripRootWriteBits(extendedPath(res.absolutePath))
          # The root's new mode must survive a power cut as its name does.
          syncDirectoryDurably(extendedPath(res.absolutePath))
        syncDirectoryDurably(packageDir)
        let wrote = s.publishRowLocked(row, contentDigest, replacing)
        s.db.exec("COMMIT")
        committed = true
        if wrote:
          verifiedPrefixes.incl(s.verifiedKey(row.prefixId, contentDigest,
                                              res.absolutePath))
        res.outcome = if wrote: roPublished else: roLoserOfRace
        res.verification = pvNotChecked
        res.row = row
        return
      s.db.exec("COMMIT")
      committed = true
    finally:
      if not committed:
        try: s.db.exec("ROLLBACK") except CatchableError: discard
    # The rename was refused.
    var occupant = true
    try:
      discard getFileInfo(extendedPath(res.absolutePath),
                          followSymlink = false)
    except OSError:
      occupant = false
    if not occupant:
      raise newException(OSError, "could not publish prefix " &
        res.absolutePath & ": " & renameError)
    if attempt > 1:
      raise newException(StoreError, "prefix path " &
        res.absolutePath & " was occupied again after an untrusted " &
        "directory was displaced from it: " & renameError)
    # Something already occupies the prefix path. It is the loser-of-
    # rename case only if the index vouches for it and it verifies; a
    # directory the index has no row for (a crashed writer's, or one
    # planted with a receipt naming this id) is never adopted.
    let check = s.verifyRealizedPrefix(row.prefixId, res.absolutePath)
    if check.outcome in {pvVerified, pvCached, pvRecordedFirst,
                         pvUnrecorded}:
      if dirExists(extendedPath(stage)):
        try: removeStoreTree(extendedPath(stage)) except OSError: discard
      res.outcome = roLoserOfRace
      res.verification = check.outcome
      let existing = s.lookupPrefix(row.prefixId)
      # No usable row (a corrupt one, skipped until recovery drops it): the
      # row this realisation would have written describes the directory.
      res.row = if existing.found: existing.row else: row
      return
    let why =
      if check.outcome == pvUnindexed:
        "a directory at " & res.absolutePath & " has no row in the " &
          "store index (its receipt is not authority for adopting it)"
      else: check.diagnostic
    res.replacedUntrusted = true
    res.integrityDiagnostic = s.displaceUntrustedPrefix(row.prefixId,
      res.relativePath, why)
    if check.outcome != pvUnindexed:
      replacing = true

proc repointPrefixRow(s: var Store; prefixId: PrefixIdBytes;
                      relativePath: string) =
  ## Record that ``prefixId``'s verified directory is at ``relativePath``.
  ## Only ``placePrefix``'s two names of one id ever reach here.
  var u = s.db.prepare(
    "UPDATE prefixes SET realized_path = ? WHERE prefix_id = ?")
  defer: u.finalize()
  u.bindText(1, toForwardSlash(relativePath))
  u.bindBlob(2, prefixId)
  discard u.step()

proc repointPrefixRow*(s: var Store; prefixId: PrefixIdBytes;
                       relativePath: string; receiptDigest: PrefixIdBytes;
                       createdAtUnix: int64) =
  ## For an adapter that renamed a prefix into place itself and sealed a
  ## fresh receipt in it (``repro_tool_profiles.registerInUnifiedStore``):
  ## move ``prefixId``'s row to ``relativePath`` and the new receipt. The
  ## content record is cleared, since it described the tree at the old
  ## path; the next use records the tree that is there now, as for a row an
  ## older build inserted. The caller has established that no prefix of
  ## this id remains at the old path.
  var u = s.db.prepare(
    "UPDATE prefixes SET realized_path = ?, receipt_digest = ?, " &
    "created_at = ?, content_digest = NULL WHERE prefix_id = ?")
  defer: u.finalize()
  u.bindText(1, toForwardSlash(relativePath))
  u.bindBlob(2, receiptDigest)
  u.bindInt(3, createdAtUnix)
  u.bindBlob(4, prefixId)
  discard u.step()

proc placePrefix(s: var Store; prefixId: PrefixIdBytes;
                 lookup: tuple[found: bool; row: PrefixRow];
                 packageName, version, outputName: string;
                 diagnostic: var string): string =
  ## The store-relative path ``prefixId``'s prefix is found or published at
  ## on this store, with the same answer the index-free resolver
  ## (``prefix_location.resolvePrefixRelativePath``) gives once this call's
  ## realisation is done -- so the writer and every path-only reader agree
  ## on one path per id.
  ##
  ## * The index records the id at its legacy 16-hex name (an older build
  ##   published it there): that path, which is where units bound to it
  ##   look -- unless that name now holds ANOTHER id's prefix (two ids
  ##   sharing their first 64 bits, the collision the widening exists to
  ##   end), which is never touched; the id is then published at its 40-hex
  ##   name and the row moved there. A directory at the legacy name with no
  ##   receipt recording this id at that path is not this id's prefix and is
  ##   displaced, so the prefix is restored where the row and the units
  ##   expect it.
  ## * Otherwise: the 40-hex name. A directory at the legacy name whose
  ##   receipt claims this id is not one the index vouches for (a receipt is
  ##   not authority for adopting a directory; ``recover`` re-indexes an
  ##   intact one), yet a path-only reader would take it, so it is displaced.
  ##
  ## ``diagnostic`` receives what was displaced, "" when nothing was.
  let current = prefixRelativePath(packageName, version, prefixId, outputName)
  let legacy = legacyPrefixRelativePath(packageName, version, prefixId,
                                        outputName)
  let occupant = legacyPrefixOccupant(s.root, legacy, prefixId)
  if lookup.found and toForwardSlash(lookup.row.realizedPath) == legacy:
    case occupant
    of lpoOtherId:
      return current
    of lpoUnrecognised:
      diagnostic = s.displaceUntrustedPrefix(prefixId,
        legacy, "the directory at " & legacy &
        ", where the store index records this prefix, carries no receipt " &
        "recording it there")
      return legacy
    of lpoAbsent, lpoThisId:
      return legacy
  if occupant == lpoThisId:
    diagnostic = s.displaceUntrustedPrefix(prefixId,
      legacy, "a directory at the 16-hex name " &
      legacy & " claims this prefix, but the store index " &
      (if lookup.found: "records it at " & lookup.row.realizedPath
       else: "has no row for it") &
      " (its receipt is not authority for adopting it)")
  current

proc realizePrefix*(s: var Store; prefixId: PrefixIdBytes;
                    hint: StoreReceiptHint;
                    populate: proc (stagingDir: string;
                                    mechanism: var string);
                    writerMode = "direct";
                    readOnly = false): RealizeResult =
  ## Materializes a prefix using the spec's stage → rename → INSERT OR
  ## IGNORE protocol.
  ##
  ## `populate` is invoked exactly once inside the staging directory.
  ## It MUST write the realized contents (typically by linking blobs out
  ## of `cas/` via `materializeViaHardlinkOrCopy`) and MUST NOT write
  ## `.repro-receipt` — the store seals that itself so the on-disk
  ## directory name and the receipt-recorded realization-hash are
  ## guaranteed to match.
  ##
  ## The prefix is published at its 40-hex name, or found at an older
  ## build's 16-hex name when the index records it there (``placePrefix``).
  ##
  ## ``readOnly`` publishes the tree with no write bit on any file or
  ## directory, stripped in staging (§"Read-Only Prefixes"), so it is
  ## read-only from the moment the index names it. It does not touch a
  ## prefix that is already present.
  result.prefixId = prefixId
  let lookup = s.lookupPrefix(prefixId)
  result.relativePath = s.placePrefix(prefixId, lookup, hint.packageName,
    hint.version, hint.outputName, result.integrityDiagnostic)
  if result.integrityDiagnostic.len > 0:
    result.replacedUntrusted = true
  result.absolutePath = s.absolutePrefixPath(result.relativePath)

  # ``replacing``: the index has a row, but the directory it describes is
  # gone or did not verify; the fresh realisation below updates the row
  # instead of inserting one.
  var replacing = false
  if lookup.found:
    result.outcome = roAlreadyPresent
    result.row = lookup.row
    if dirExists(extendedPath(result.absolutePath)):
      let check = s.verifyRealizedPrefix(prefixId, result.absolutePath)
      result.verification = check.outcome
      if check.outcome in {pvVerified, pvCached, pvRecordedFirst,
                           pvUnrecorded}:
        if result.row.realizedPath != result.relativePath:
          s.repointPrefixRow(prefixId, result.relativePath)
          result.row.realizedPath = result.relativePath
        discard s.touchPrefix(prefixId)
        return result
      if check.outcome == pvMismatch:
        # The directory is not what was published: treat it as absent.
        result.replacedUntrusted = true
        result.integrityDiagnostic = s.displaceUntrustedPrefix(prefixId,
          result.relativePath, check.diagnostic)
    # Index says we have it but the directory was wiped externally (or was
    # just displaced); fall through and re-materialize.
    replacing = true
  # Stage:
  let stage = s.allocateStagingDir()
  var mechanism = "copy"
  try:
    populate(stage, mechanism)
    # Build receipt
    var receipt = RealizationReceipt(
      schemaVersion: 1'u16,
      adapter: hint.adapter,
      packageName: hint.packageName,
      version: hint.version,
      realizationHash: prefixId,
      realizedPath: result.relativePath,
      declaredExecutablePath: hint.declaredExecutablePath,
      exportedExecutables: hint.exportedExecutables,
      lockIdentity: hint.lockIdentity,
      provenanceUrl: hint.provenanceUrl,
      provenanceChecksum: hint.provenanceChecksum,
      materializationMechanism:
        if hint.materializationMechanism.len > 0:
          hint.materializationMechanism
        else: mechanism,
      createdAtUnix: getTime().toUnix,
      writerProcessId: int64(getCurrentProcessId()),
      writerMode: writerMode,
      outputName: hint.outputName,
      outputPrefixes: initTable[string, string](),
      contentDigest: storeTreeDigest(stage))
    writeReceiptFile(stage / ReceiptFileName, receipt)
    let digest = receiptDigest(receipt)
    # The record a later use is checked against: the tree exactly as it is
    # about to be published, receipt included.
    let contentDigest = prefixTreeDigest(stage)
    if readOnly:
      stripTreeWriteBits(extendedPath(stage), includeRoot = false)
    var row = PrefixRow(
      prefixId: prefixId,
      packageName: hint.packageName,
      version: hint.version,
      realizedPath: toForwardSlash(result.relativePath),
      adapter: hint.adapter,
      receiptDigest: digest,
      createdAtUnix: receipt.createdAtUnix)
    s.publishStagedPrefix(stage, row, contentDigest, replacing, result,
      readOnly = readOnly)
    return result
  except CatchableError:
    if dirExists(extendedPath(stage)):
      try: removeStoreTree(extendedPath(stage)) except OSError: discard
    raise

# ---------------------------------------------------------------------------
# Roots
# ---------------------------------------------------------------------------

proc registerRoot*(s: var Store; rootId: string; kind: RootKind;
                  holderUid: int64 = -1; ttlSeconds: int64 = -1) =
  var stmt = s.db.prepare(
    "INSERT OR REPLACE INTO roots(root_id, kind, holder_uid, " &
    "ttl_seconds, created_at) VALUES (?, ?, ?, ?, ?)")
  defer: stmt.finalize()
  stmt.bindText(1, rootId)
  stmt.bindText(2, $kind)
  if holderUid < 0: stmt.bindNull(3) else: stmt.bindInt(3, holderUid)
  if ttlSeconds < 0: stmt.bindNull(4) else: stmt.bindInt(4, ttlSeconds)
  stmt.bindInt(5, getTime().toUnix)
  discard stmt.step()

proc attachPrefixToRoot*(s: var Store; rootId: string;
                         prefixId: PrefixIdBytes) =
  var stmt = s.db.prepare(
    "INSERT OR IGNORE INTO root_holds_prefix(root_id, prefix_id) " &
    "VALUES (?, ?)")
  defer: stmt.finalize()
  stmt.bindText(1, rootId)
  stmt.bindBlob(2, prefixId)
  discard stmt.step()

proc deleteRoot*(s: var Store; rootId: string) =
  var stmt = s.db.prepare("DELETE FROM roots WHERE root_id = ?")
  defer: stmt.finalize()
  stmt.bindText(1, rootId)
  discard stmt.step()

proc listRoots*(s: Store): seq[RootRow] =
  var stmt = s.db.prepare(
    "SELECT root_id, kind, holder_uid, ttl_seconds, created_at FROM roots")
  defer: stmt.finalize()
  while stmt.step() == SqliteRow:
    var row = RootRow(
      rootId: stmt.columnText(0),
      kind: stmt.columnText(1),
      createdAtUnix: stmt.columnInt(4))
    if not stmt.columnIsNull(2):
      row.holderUid = stmt.columnInt(2)
      row.hasHolderUid = true
    if not stmt.columnIsNull(3):
      row.ttlSeconds = stmt.columnInt(3)
      row.hasTtl = true
    result.add(row)

proc renewRoot*(s: var Store; rootId: string; now: int64 = 0): bool =
  ## Restart `rootId`'s TTL from `now`. A holder with a TTL'd root renews it
  ## for as long as it is using what the root holds; a holder that dies
  ## stops renewing, and `expireRoots` releases the root once the TTL
  ## passes. Unlike re-registering (an `INSERT OR REPLACE`, which deletes the
  ## row and with it every hold the root had), a renewal keeps the holds.
  var u = s.db.prepare("UPDATE roots SET created_at = ? WHERE root_id = ?")
  defer: u.finalize()
  u.bindInt(1, nowOr(now))
  u.bindText(2, rootId)
  discard u.step()
  s.db.changes() > 0

type
  PrefixUsage* = object
    ## One prefix as the budget GC sees it.
    row*: PrefixRow
    lastUsedUnix*: int64   ## recorded last use, else creation
    sizeBytes*: int64      ## cached size, -1 when not yet measured
    held*: bool            ## some root holds it
    referrers*: int        ## indexed prefixes that reference it

proc prefixUsage*(s: Store): seq[PrefixUsage] =
  ## Every usable index row with its use, size and holders. Corrupt rows
  ## are skipped (see "Index helpers").
  var q = s.db.prepare(
    "SELECT " & PrefixRowColumns & ", COALESCE(last_used_at, created_at), " &
    "size_bytes, EXISTS (SELECT 1 FROM root_holds_prefix h " &
    "WHERE h.prefix_id = prefixes.prefix_id), " &
    "(SELECT COUNT(*) FROM prefix_references r " &
    "WHERE r.referenced_id = prefixes.prefix_id) FROM prefixes")
  defer: q.finalize()
  while q.step() == SqliteRow:
    var u: PrefixUsage
    if not s.readUsablePrefixRow(q, u.row):
      continue
    u.lastUsedUnix = q.columnInt(8)
    u.sizeBytes = if q.columnIsNull(9): -1'i64 else: q.columnInt(9)
    u.held = q.columnInt(10) != 0
    u.referrers = int(q.columnInt(11))
    result.add(u)

proc setPrefixSize*(s: var Store; prefixId: PrefixIdBytes; sizeBytes: int64) =
  ## Cache a prefix's measured size. A realized prefix is immutable, so it is
  ## measured once.
  var u = s.db.prepare("UPDATE prefixes SET size_bytes = ? WHERE prefix_id = ?")
  defer: u.finalize()
  u.bindInt(1, sizeBytes)
  u.bindBlob(2, prefixId)
  discard u.step()

proc appendAuditNoPrefix(s: var Store; action: GcAction; reason: string)

proc expireRoots*(s: var Store; now: int64 = 0): seq[string] =
  ## Delete every root whose TTL has elapsed (`created_at + ttl_seconds <=
  ## now`), releasing what it held, and return their ids. A root without a
  ## TTL never expires. Each expiry is audited.
  ##
  ## Before this, `ttl_seconds` was stored and ignored, so a TTL'd root whose
  ## holder died held its prefixes forever.
  let t = nowOr(now)
  s.db.exec("BEGIN IMMEDIATE")
  var committed = false
  try:
    var q = s.db.prepare(
      "SELECT root_id, ttl_seconds, created_at FROM roots " &
      "WHERE ttl_seconds IS NOT NULL AND created_at + ttl_seconds <= ? " &
      "ORDER BY root_id")
    q.bindInt(1, t)
    var expired: seq[(string, int64, int64)] = @[]
    while q.step() == SqliteRow:
      expired.add((q.columnText(0), q.columnInt(1), q.columnInt(2)))
    q.finalize()
    for (rootId, ttl, created) in expired:
      var d = s.db.prepare("DELETE FROM roots WHERE root_id = ?")
      d.bindText(1, rootId)
      discard d.step()
      d.finalize()
      s.appendAuditNoPrefix(gaExpire, "root " & rootId & " expired: ttl " &
        $ttl & "s from " & $created & " passed at " & $t)
      result.add(rootId)
    s.db.exec("COMMIT")
    committed = true
  finally:
    if not committed:
      try: s.db.exec("ROLLBACK") except CatchableError: discard

# ---------------------------------------------------------------------------
# Garbage collection
# ---------------------------------------------------------------------------

proc deadSet*(s: Store): seq[PrefixRow] =
  ## Prefixes no root holds and no indexed prefix references. Corrupt rows
  ## are skipped: a collection never acts on one (see "Index helpers").
  var stmt = s.db.prepare(
    "SELECT " & PrefixRowColumns & " FROM prefixes WHERE prefix_id NOT IN " &
    "(SELECT prefix_id FROM root_holds_prefix) AND prefix_id NOT IN " &
    "(SELECT referenced_id FROM prefix_references)")
  defer: stmt.finalize()
  while stmt.step() == SqliteRow:
    var row: PrefixRow
    if s.readUsablePrefixRow(stmt, row):
      result.add(row)

proc rootsHolding*(s: Store; prefixId: PrefixIdBytes): seq[string] =
  ## The root ids that currently hold `prefixId`, in id order.
  ##
  ## The complement of `deadSet`, asked about ONE prefix. `deadSet`
  ## answers "what is unreachable"; this answers "who is keeping this
  ## reachable", which is the question a refusal has to be able to
  ## answer. A refusal that cannot name the holder is a refusal an
  ## operator cannot act on.
  var stmt = s.db.prepare(
    "SELECT root_id FROM root_holds_prefix WHERE prefix_id = ? " &
    "ORDER BY root_id")
  defer: stmt.finalize()
  stmt.bindBlob(1, prefixId)
  while stmt.step() == SqliteRow:
    result.add(stmt.columnText(0))

proc prefixesHeldByRoot*(s: Store; rootId: string): seq[PrefixIdBytes] =
  ## The prefixes ``rootId`` currently holds, in insertion order.
  ##
  ## The mirror of `rootsHolding`, which answers "who keeps this alive" for
  ## one prefix. This answers "what does this root keep alive" for one root,
  ## which is the question a caller re-deriving a root has to ask before it
  ## can say whether the re-derivation CHANGED anything. Without it, "the pin
  ## still points where it did" and "the pin moved" are indistinguishable,
  ## and a report that cannot tell them apart is a report that cannot show a
  ## pin change happening.
  var stmt = s.db.prepare(
    "SELECT prefix_id FROM root_holds_prefix WHERE root_id = ? " &
    "ORDER BY rowid")
  defer: stmt.finalize()
  stmt.bindText(1, rootId)
  while stmt.step() == SqliteRow:
    var id: PrefixIdBytes
    if copyDigestBlob(stmt.columnBlob(0), id):
      result.add(id)

proc idColumn(stmt: Statement; idx: int; id: var PrefixIdBytes): bool =
  ## A prefix id column; false for one that is not 32 bytes, which the
  ## caller skips (``copyDigestBlob``). The prefix row it would name is
  ## corrupt too, and its readers report it.
  copyDigestBlob(stmt.columnBlob(idx), id)

# ---------------------------------------------------------------------------
# References between prefixes
#
# A prefix whose files name another prefix by absolute path -- a program
# relocated onto the loader and C library of a runtime package's prefix,
# whose PT_INTERP and run path point into that prefix -- cannot run once
# the other prefix is gone, and nothing in it would show that until it is
# started. Reachability through roots alone does not see the dependency: a
# root holds the prefix a profile or a workspace names, not the prefixes its
# files point at. So the realization records the dependency here, and the
# collector does not collect a prefix while an indexed prefix references it.
#
# The rule is "kept while the referrer is indexed", not "kept while the
# referrer is held": an unrooted referrer protects its target until the
# referrer itself is collected, and `gc` then collects the target in a
# later pass of the same run. That way a size-budgeted eviction, which
# removes unrooted prefixes one at a time, never leaves a referrer whose
# target it has already evicted.
# ---------------------------------------------------------------------------

proc hasPrefixReference*(s: Store; prefixId, referencedId: PrefixIdBytes):
    bool =
  ## Whether `prefixId` is recorded as referencing `referencedId`.
  var q = s.db.prepare("SELECT 1 FROM prefix_references " &
    "WHERE prefix_id = ? AND referenced_id = ?")
  defer: q.finalize()
  q.bindBlob(1, prefixId)
  q.bindBlob(2, referencedId)
  q.step() == SqliteRow

proc recordPrefixReference*(s: var Store; prefixId,
                            referencedId: PrefixIdBytes): bool =
  ## Record that the files of `prefixId` reference `referencedId`, so the
  ## collector keeps `referencedId` for as long as `prefixId` is indexed.
  ## Returns true when this call added the record, false when it was
  ## already there.
  ##
  ## Both prefixes must be indexed. One that is not raises
  ## `EPrefixNotIndexed`: a reference to a prefix the collector has removed
  ## cannot keep it, and the caller must treat that as "the prefix is gone"
  ## (realize it again), never as success. The check and the insert run in
  ## one write transaction, which `gc` also takes for each collection, so a
  ## record that commits keeps a prefix the collector has not yet removed.
  ##
  ## Reads first and writes only when the record is missing, so a caller
  ## that records on every resolution takes the write lock once per pair.
  if prefixId == referencedId:
    raise newException(ValueError,
      "recordPrefixReference: a prefix cannot reference itself: " &
      prefixIdHex(prefixId))
  if s.hasPrefixReference(prefixId, referencedId):
    return false
  s.db.exec("BEGIN IMMEDIATE")
  var committed = false
  try:
    for (id, what) in [(prefixId, "referencing"),
                       (referencedId, "referenced")]:
      if not s.lookupPrefix(id).found:
        raise newException(EPrefixNotIndexed, "recordPrefixReference: the " &
          what & " prefix " & prefixIdHex(id) & " is not indexed in " &
          s.root)
    var ins = s.db.prepare("INSERT OR IGNORE INTO prefix_references" &
      "(prefix_id, referenced_id) VALUES (?, ?)")
    ins.bindBlob(1, prefixId)
    ins.bindBlob(2, referencedId)
    discard ins.step()
    ins.finalize()
    result = s.db.changes() > 0
    s.db.exec("COMMIT")
    committed = true
  finally:
    if not committed:
      try: s.db.exec("ROLLBACK") except CatchableError: discard

proc prefixReferrers*(s: Store; referencedId: PrefixIdBytes):
    seq[PrefixIdBytes] =
  ## The indexed prefixes that reference `referencedId`, in id order. The
  ## cascade on `prefixes` deletes a referrer's records with its row, so
  ## every id returned is indexed.
  var q = s.db.prepare("SELECT prefix_id FROM prefix_references " &
    "WHERE referenced_id = ? ORDER BY prefix_id")
  defer: q.finalize()
  q.bindBlob(1, referencedId)
  while q.step() == SqliteRow:
    var id: PrefixIdBytes
    if q.idColumn(0, id):
      result.add(id)

proc prefixReferences*(s: Store; prefixId: PrefixIdBytes):
    seq[PrefixIdBytes] =
  ## The prefixes `prefixId` references, in id order.
  var q = s.db.prepare("SELECT referenced_id FROM prefix_references " &
    "WHERE prefix_id = ? ORDER BY referenced_id")
  defer: q.finalize()
  q.bindBlob(1, prefixId)
  while q.step() == SqliteRow:
    var id: PrefixIdBytes
    if q.idColumn(0, id):
      result.add(id)

proc listPrefixReferences*(s: Store):
    seq[tuple[prefixId, referencedId: PrefixIdBytes]] =
  ## Every recorded reference, for a collector that walks them in memory.
  var q = s.db.prepare("SELECT prefix_id, referenced_id " &
    "FROM prefix_references ORDER BY prefix_id, referenced_id")
  defer: q.finalize()
  while q.step() == SqliteRow:
    var referrer, referenced: PrefixIdBytes
    if q.idColumn(0, referrer) and q.idColumn(1, referenced):
      result.add((referrer, referenced))

proc referrerPaths(s: Store; referencedId: PrefixIdBytes): seq[string] =
  ## `prefixReferrers` as store-relative paths, for a refusal to name.
  for id in s.prefixReferrers(referencedId):
    let hit = s.lookupPrefix(id)
    result.add(if hit.found: hit.row.realizedPath else: prefixIdHex(id))

proc appendAudit(s: var Store; action: GcAction; prefixId: PrefixIdBytes;
                 reason: string) =
  var stmt = s.db.prepare(
    "INSERT INTO gc_audit(timestamp, action, prefix_id, reason) " &
    "VALUES (?, ?, ?, ?)")
  defer: stmt.finalize()
  stmt.bindInt(1, getTime().toUnix)
  stmt.bindText(2, $action)
  stmt.bindBlob(3, prefixId)
  stmt.bindText(4, reason)
  discard stmt.step()

proc appendAuditNoPrefix(s: var Store; action: GcAction; reason: string) =
  var stmt = s.db.prepare(
    "INSERT INTO gc_audit(timestamp, action, prefix_id, reason) " &
    "VALUES (?, ?, NULL, ?)")
  defer: stmt.finalize()
  stmt.bindInt(1, getTime().toUnix)
  stmt.bindText(2, $action)
  stmt.bindText(3, reason)
  discard stmt.step()

proc auditBudgetRun*(s: var Store; reason: string) =
  ## The budget GC's one summary row per run (`gaBudget`).
  s.appendAuditNoPrefix(gaBudget, reason)

proc listAudit*(s: Store): seq[GcAuditRow] =
  var stmt = s.db.prepare(
    "SELECT audit_id, timestamp, action, prefix_id, reason FROM gc_audit " &
    "ORDER BY audit_id")
  defer: stmt.finalize()
  while stmt.step() == SqliteRow:
    var row: GcAuditRow
    row.auditId = stmt.columnInt(0)
    row.timestampUnix = stmt.columnInt(1)
    row.action = stmt.columnText(2)
    if not stmt.columnIsNull(3):
      # An id of any other length is not one: the row reads as naming none.
      row.hasPrefixId = copyDigestBlob(stmt.columnBlob(3), row.prefixId)
    row.reason = stmt.columnText(4)
    result.add(row)

proc quarantineUnique(s: var Store; relativePath: string): string =
  ## Rename the directory at ``relativePath`` (store-relative,
  ## ``prefixes/<package>/<directory>``) into ``gc/pending-deletion/`` under
  ## a unique name, so two GC passes never collide and the final unlink can
  ## wait out the grace period. Returns its new path.
  ##
  ## Only by rename, and only inside the store root
  ## (``renameContainedDir``): a source that is not a real directory under
  ## the root raises ``EPathNotContained``, and one on another filesystem
  ## than ``gc/pending-deletion/`` raises ``ECrossDeviceRename``. Either way
  ## nothing moves; a tree is never copied and its original deleted.
  ##
  ## The rename stamps the tree's modification time first: a rename keeps
  ## it, and the age of the original build must not consume its quarantine
  ## grace. A read-only prefix gets back its own write bit, which a move to
  ## a new parent needs, and gets its mode back if the move fails. The rest
  ## of the tree gets its directories' bits back when it is unlinked
  ## (`removeStoreTree`), not here: a walk of the whole tree does not belong
  ## inside the GC's write transaction. No file is made writable.
  let rel = toForwardSlash(relativePath)
  let shape = realizedPathShapeError(rel)
  if shape.len > 0:
    raise newException(EPathNotContained, "refusing to quarantine " & rel &
      ": " & shape)
  let name = rel.rsplit('/', maxsplit = 1)[^1] & "." & s.uniqueStoreToken()
  ensureContainedDir(s.root, GcPendingRelativePath)
  renameContainedDir(s.root, rel, GcPendingRelativePath & "/" & name)
  s.gcPendingRoot / name

type
  CollectOutcome = object
    ## What `collectRowLocked` did with one prefix.
    collected: bool
      ## The row is deleted (and its directory, if it had one, moved).
    movedTo: string
      ## Where the directory went in ``gc/pending-deletion/``; "" when
      ## there was none.
    notContained: bool
      ## The path is not a real directory under the store root: nothing
      ## was done, the row is kept.
    deferred: bool
      ## The directory could not be renamed: the row is kept and the next
      ## run tries again.
    reason: string

proc collectRowLocked(s: var Store; row: PrefixRow): CollectOutcome =
  ## Inside the caller's write transaction, once the caller has decided the
  ## prefix is collectable: move its directory to ``gc/pending-deletion/``
  ## and delete its row, both audited.
  ##
  ## The directory is acted on only when it is a real directory under the
  ## store root, reached without following a symbolic link
  ## (``containedKind``), and it moves by rename alone (``quarantineUnique``).
  ## A link on the way or at the path itself is never followed: the prefix
  ## is left alone with its row (``notContained``) and reported. A path with
  ## nothing at it, or a file, has no tree to move, so only the row goes.
  let rel = toForwardSlash(row.realizedPath)
  var found: Containment
  try:
    found = containedKind(s.root, rel)
  except OSError as err:
    result.deferred = true
    result.reason = "quarantine deferred: " & err.msg
    s.appendAudit(gaQuarantine, row.prefixId, result.reason)
    return
  if found.contained and found.kind == ckLink:
    found = Containment(contained: false, why: rel & " is a symbolic link")
  if not found.contained:
    result.notContained = true
    result.reason = "not collected: " & found.why
    s.appendAudit(gaCorrupt, row.prefixId, result.reason)
    return
  if found.kind == ckDirectory:
    try:
      result.movedTo = s.quarantineUnique(rel)
    except EPathNotContained as err:
      # Replaced by a link since the check: still not followed.
      result.notContained = true
      result.reason = "not collected: " & err.msg
      s.appendAudit(gaCorrupt, row.prefixId, result.reason)
      return
    except OSError as err:
      # The directory exists but cannot be renamed (a busy reader, or it
      # lies on another filesystem). Defer; the next GC run retries.
      result.deferred = true
      result.reason = "quarantine deferred: " & err.msg
      s.appendAudit(gaQuarantine, row.prefixId, result.reason)
      return
  # Delete the prefix row (cascades through root_holds_prefix and
  # prefix_references).
  var del = s.db.prepare("DELETE FROM prefixes WHERE prefix_id = ?")
  del.bindBlob(1, row.prefixId)
  discard del.step()
  del.finalize()
  s.appendAudit(gaQuarantine, row.prefixId, "moved to " & result.movedTo)
  result.collected = true

proc gcPrefix*(s: var Store; prefixId: PrefixIdBytes;
               graceSeconds = DefaultGcGraceSeconds): GcPrefixResult =
  ## Collect ONE named prefix, and REFUSE if a root still holds it.
  ##
  ## This is the within-job half of the store's GC discipline: a job
  ## registers a root, the root holds the entries the job materialised,
  ## and the root is released at job end. Everything the job is still
  ## using is reachable from a live root, so an entry that a root holds
  ## must not be collectable — and, because the caller NAMED it, must not
  ## be silently skipped either. `gc`'s sweep is free to say nothing
  ## about what it left alone; a targeted request is not.
  ##
  ## The refusal names the holding roots. It also leaves the tree exactly
  ## where it was: refusing after moving it would be a deletion with a
  ## complaint attached.
  ##
  ## Reachability, not refcounting. The holder set is a table join, so a
  ## root that dies without releasing cleanly is recovered by deleting
  ## the root row — there is no counter to get out of step with reality.
  ##
  ## `graceSeconds` is the UNLINK grace (`DefaultGcGraceSeconds`), i.e.
  ## how long a quarantined tree waits before its bytes go away. It is
  ## NOT a retention policy: how long an entry is worth KEEPING is a
  ## separate question, decided by the retention vocabulary, and this
  ## store consumes that rather than growing a second one.
  result.reason = ""
  # Serialize the reachability decision and rename with root registration.
  s.db.exec("BEGIN IMMEDIATE")
  var committed = false
  try:
    let holders = s.rootsHolding(prefixId)
    let referrers = s.referrerPaths(prefixId)
    if holders.len > 0 or referrers.len > 0:
      result.refused = true
      result.holdingRoots = holders
      result.referencedBy = referrers
      result.found = true
      var why: seq[string]
      if holders.len > 0:
        why.add("held by root(s) " & holders.join(", "))
      if referrers.len > 0:
        why.add("referenced by prefix(es) " & referrers.join(", "))
      result.reason = "refused: prefix is " & why.join(" and ")
      s.appendAudit(gaRefuse, prefixId, result.reason)
      s.db.exec("COMMIT")
      committed = true
      return result

    let lookup = s.lookupPrefix(prefixId)
    if not lookup.found:
      result.found = false
      result.reason = "no such prefix in the index"
      s.db.exec("COMMIT")
      committed = true
      return result
    result.found = true

    let outcome = s.collectRowLocked(lookup.row)
    s.db.exec("COMMIT")
    committed = true
    if not outcome.collected:
      result.notContained = outcome.notContained
      result.deferred = outcome.deferred
      result.reason = outcome.reason
      return result
    result.quarantinedPath = outcome.movedTo
  finally:
    if not committed:
      try: s.db.exec("ROLLBACK") except CatchableError: discard

  # Unlink now if the grace has already elapsed for this tree. The mtime
  # is the quarantine instant, so a zero grace reclaims immediately and a
  # live grace defers to the sweep in `gc`.
  if result.quarantinedPath.len > 0:
    var age: int64 = 0
    try:
      let info = getFileInfo(result.quarantinedPath, followSymlink = false)
      age = getTime().toUnix - info.lastWriteTime.toUnix
    except OSError:
      age = 0
    if age >= graceSeconds.int64:
      try:
        removeContained(s.root, GcPendingRelativePath & "/" &
          extractFilename(result.quarantinedPath))
        s.appendAuditNoPrefix(gaReclaim, "unlinked " & result.quarantinedPath &
          " (age " & $age & "s >= grace " & $graceSeconds & "s)")
        result.reclaimed = true
      except OSError:
        discard

  result.reason = "collected"

proc sweepPendingDeletion*(s: var Store; graceSeconds = DefaultGcGraceSeconds):
    seq[string]

proc collectUnreachable(s: var Store; row: PrefixRow;
                        report: var GcReport): bool =
  ## Collect one candidate of the dead set, if it is still unreachable once
  ## the write lock is held, and return whether it was collected. A root, a
  ## new reference or another collector may have changed the dead set since
  ## it was read.
  var outcome: CollectOutcome
  s.db.exec("BEGIN IMMEDIATE")
  var committed = false
  try:
    let current = s.lookupPrefix(row.prefixId)
    if not current.found or s.rootsHolding(row.prefixId).len > 0 or
        s.prefixReferrers(row.prefixId).len > 0:
      s.db.exec("COMMIT")
      committed = true
      return false
    outcome = s.collectRowLocked(current.row)
    s.db.exec("COMMIT")
    committed = true
  finally:
    if not committed:
      try: s.db.exec("ROLLBACK") except CatchableError: discard
  if not outcome.collected:
    if outcome.notContained:
      report.notContained.add(row.realizedPath & ": " & outcome.reason)
    elif outcome.deferred:
      report.deferred.add(row.realizedPath & ": " & outcome.reason)
    return false
  report.quarantined.add(row)
  if outcome.movedTo.len > 0:
    report.quarantinedPaths.add(outcome.movedTo)
  true

proc gc*(s: var Store; graceSeconds = DefaultGcGraceSeconds): GcReport =
  ## Runs the spec's eager GC: dead-set query, move to
  ## `gc/pending-deletion/`, audit row, plus a sweep of the
  ## pending-deletion area for entries older than `graceSeconds`.
  ##
  ## Collecting a prefix deletes the references it recorded, which can leave
  ## a prefix it referenced unreachable, so the dead set is read again after
  ## every pass that collected something. Each candidate is tried once per
  ## run: one that was skipped or deferred is not retried by a later pass,
  ## and every pass that continues has collected a prefix, so the run ends.
  ##
  ## Corrupt index rows (see "Index helpers") are not candidates; the
  ## report lists them (`corruptRows`), and `recover` drops them.
  result.graceSeconds = graceSeconds
  result.ranAt = getTime().toUnix
  for row in s.corruptPrefixRows():
    result.corruptRows.add(row.describe())
  discard s.expireRoots(result.ranAt)
  var tried = initHashSet[PrefixIdBytes]()
  var progressed = true
  while progressed:
    progressed = false
    for row in s.deadSet():
      if tried.containsOrIncl(row.prefixId):
        continue
      if s.collectUnreachable(row, result):
        progressed = true

  result.reclaimed.add(s.sweepPendingDeletion(graceSeconds))

proc sweepPendingDeletion*(s: var Store; graceSeconds = DefaultGcGraceSeconds):
    seq[string] =
  ## Unlink every entry of `gc/pending-deletion/` whose grace has elapsed,
  ## and return what was unlinked. `gc` ends with this sweep; the budget GC
  ## calls it alone, because it quarantines a CHOSEN subset of the dead set
  ## and must not collect the rest.
  ##
  ## Nothing is followed. The directory is listed through descriptors
  ## opened without following a link (``listContained``). An entry that is
  ## a symbolic link is unlinked itself and what it points at is left
  ## alone; a directory is removed without listing through any link in it
  ## (``removeContained``). The grace counts from the entry's own
  ## modification time. When `gc/` or `gc/pending-deletion/` is itself a
  ## link, or not a directory, nothing is swept and the audit says why.
  var entries: seq[ContainedEntry]
  try:
    entries = listContained(s.root, GcPendingRelativePath)
  except EPathNotContained as err:
    s.appendAuditNoPrefix(gaCorrupt, "sweep skipped: " & err.msg)
    return
  let now = getTime().toUnix
  for entry in entries:
    let age = now - entry.mtimeUnix
    if age < graceSeconds.int64:
      continue
    let path = s.gcPendingRoot / entry.name
    try:
      removeContained(s.root, GcPendingRelativePath & "/" & entry.name)
      s.appendAuditNoPrefix(gaReclaim, "unlinked " & path &
        " (age " & $age & "s >= grace " & $graceSeconds & "s)")
      result.add(path)
    except OSError:
      discard

# ---------------------------------------------------------------------------
# Recovery
# ---------------------------------------------------------------------------

proc sweepStaging*(s: var Store): seq[string] =
  ## Unconditionally remove every entry of `tmp/`. Concurrent writers should
  ## be quiesced before calling this (the recover code path is for startup /
  ## explicit `repro store recover`).
  ##
  ## Nothing is followed, as in ``sweepPendingDeletion``: an entry that is a
  ## symbolic link is unlinked itself, a directory is removed without
  ## listing through a link in it, and a `tmp/` that is itself a link is not
  ## listed at all (the audit says so).
  var entries: seq[ContainedEntry]
  try:
    entries = listContained(s.root, TmpRelativePath)
  except EPathNotContained as err:
    s.appendAuditNoPrefix(gaCorrupt, "sweep skipped: " & err.msg)
    return
  for entry in entries:
    try:
      removeContained(s.root, TmpRelativePath & "/" & entry.name)
      result.add(s.tmpRoot / entry.name)
    except OSError:
      discard

type
  RecoveredContent = enum
    rcIntact        ## the tree matches a recorded digest
    rcUnrecorded    ## nothing records what the tree should hash to
    rcDamaged       ## the tree does not match its record, or cannot be read

proc checkRecoveredContent(s: Store; dir: string; receipt: RealizationReceipt;
                           indexed: bool; why: var string;
                           treeDigest: var PrefixIdBytes): RecoveredContent =
  ## Recovery's content check of one prefix directory (§"Corruption
  ## Detection", "prefix contents"). The index's ``content_digest`` is the
  ## record when it has one; otherwise the receipt's ``contentDigest`` (the
  ## tree as its writer sealed it). ``treeDigest`` is set to the directory's
  ## ``prefixTreeDigest`` whenever the result is ``rcIntact`` from the
  ## receipt, so the caller can record it on the row.
  var rec: tuple[found, recorded: bool; digest: PrefixIdBytes]
  if indexed:
    rec = s.prefixContentRecord(receipt.realizationHash)
  try:
    if rec.recorded:
      let actual = prefixTreeDigest(dir)
      if actual == rec.digest:
        return rcIntact
      why = "prefix " & dir & " does not match the store index's record " &
        "of it (recorded tree " & hexOf(rec.digest) & ", found " &
        hexOf(actual) & ")"
      return rcDamaged
    if receipt.contentDigest.len == 0:
      return rcUnrecorded
    let actual = storeTreeDigest(dir)
    if actual != receipt.contentDigest:
      why = "prefix " & dir & " does not match the content digest its " &
        "receipt sealed (" & receipt.contentDigest & ", found " & actual & ")"
      return rcDamaged
    treeDigest = prefixTreeDigest(dir)
    return rcIntact
  except OSError, IOError:
    # ``IOError``: a read that failed part-way (``EIO`` from a damaged
    # medium) in ``storeTreeDigest``'s file reads. Either way the tree
    # cannot be shown intact, and one unreadable prefix must not abort the
    # recovery of all the others.
    why = "prefix " & dir & " could not be read to check its contents: " &
      getCurrentExceptionMsg()
    return rcDamaged

type
  DroppedRowLinks = object
    ## What ``root_holds_prefix`` and ``prefix_references`` recorded for a
    ## row ``dropCorruptPrefixRows`` dropped, when the row's ``prefix_id``
    ## is a whole id. Both foreign keys cascade, so the drop deletes these
    ## with the row; ``recover`` records them again in the transaction that
    ## indexes the prefix again from its receipt
    ## (``restoreDroppedLinks``).
    prefixId: PrefixIdBytes
    roots: seq[string]
    references: seq[PrefixIdBytes]
      ## The prefixes it references.
    referrers: seq[PrefixIdBytes]
      ## The prefixes that reference it.

proc dropCorruptPrefixRows(s: var Store;
                           links: var seq[DroppedRowLinks]): seq[string] =
  ## Delete every row of ``prefixes`` that no reader uses
  ## (``corruptPrefixRows``) and return each one described. The path a row
  ## names is never acted on; whatever is there is left alone. A real
  ## prefix directory under ``prefixes/`` is indexed again from its receipt
  ## by the reconciliation that follows in ``recover``.
  ##
  ## The holds and references the cascade deletes with a row are added to
  ## ``links`` first, when its ``prefix_id`` is a whole id, so that
  ## ``recover`` can record them again for the prefix the reconciliation
  ## indexes again. Without that, a prefix a root holds would come back
  ## unheld, and the next collection would remove it while the root still
  ## names it.
  s.db.exec("BEGIN IMMEDIATE")
  var committed = false
  try:
    let rows = s.corruptPrefixRows()
    # Every row's links are read before any row is deleted: two dropped
    # rows that reference each other would otherwise lose the reference
    # to the first deletion's cascade.
    for row in rows:
      var idq = s.db.prepare("SELECT prefix_id FROM prefixes WHERE rowid = ?")
      idq.bindInt(1, row.rowid)
      var id: PrefixIdBytes
      let wholeId = idq.step() == SqliteRow and
        copyDigestBlob(idq.columnBlob(0), id)
      idq.finalize()
      if wholeId:
        links.add(DroppedRowLinks(prefixId: id, roots: s.rootsHolding(id),
          references: s.prefixReferences(id),
          referrers: s.prefixReferrers(id)))
    for row in rows:
      var del = s.db.prepare("DELETE FROM prefixes WHERE rowid = ?")
      del.bindInt(1, row.rowid)
      discard del.step()
      del.finalize()
      let described = row.describe()
      s.appendAuditNoPrefix(gaCorrupt, "recover: dropped " & described)
      result.add(described)
    s.db.exec("COMMIT")
    committed = true
  finally:
    if not committed:
      try: s.db.exec("ROLLBACK") except CatchableError: discard

proc restoreDroppedLinks(s: var Store; prefixId: PrefixIdBytes;
                         links: var seq[DroppedRowLinks]) =
  ## In the transaction that has just indexed ``prefixId`` again, record
  ## again what a dropped row of it had (``dropCorruptPrefixRows``): each
  ## hold of a root that still exists, and each reference between it and a
  ## prefix that is still indexed. The entry is taken out of ``links``.
  var at = -1
  for i, l in links:
    if l.prefixId == prefixId:
      at = i
      break
  if at < 0:
    return
  let l = links[at]
  links.delete(at)
  for rootId in l.roots:
    var q = s.db.prepare("INSERT OR IGNORE INTO root_holds_prefix " &
      "(root_id, prefix_id) SELECT ?1, ?2 " &
      "WHERE EXISTS (SELECT 1 FROM roots WHERE root_id = ?1)")
    q.bindText(1, rootId)
    q.bindBlob(2, prefixId)
    discard q.step()
    q.finalize()
  var pairs: seq[(PrefixIdBytes, PrefixIdBytes)]
  for referenced in l.references: pairs.add((prefixId, referenced))
  for referrer in l.referrers: pairs.add((referrer, prefixId))
  var references = 0
  for (referrer, referenced) in pairs:
    var q = s.db.prepare("INSERT OR IGNORE INTO prefix_references " &
      "(prefix_id, referenced_id) SELECT ?1, ?2 " &
      "WHERE EXISTS (SELECT 1 FROM prefixes WHERE prefix_id = ?1) " &
      "AND EXISTS (SELECT 1 FROM prefixes WHERE prefix_id = ?2)")
    q.bindBlob(1, referrer)
    q.bindBlob(2, referenced)
    discard q.step()
    references += s.db.changes()
    q.finalize()
  let held = s.rootsHolding(prefixId)
  s.appendAudit(gaRestore, prefixId, "recover: its dropped row's holds " &
    "(" & (if held.len == 0: "none" else: held.join(", ")) & ") and " &
    $references & " of its " & $pairs.len & " references recorded again")

proc skipLinkedEntry(s: var Store; report: var RecoverReport; rel: string) =
  ## Recovery found a symbolic link where a directory of ``prefixes/``
  ## belongs. It does not follow it, index it or move it: it reports it.
  report.skippedLinks.add(rel)
  s.appendAuditNoPrefix(gaCorrupt, "recover: left the symbolic link " & rel &
    " alone")

proc reconcileUnindexedPrefixes(s: var Store; report: var RecoverReport;
                                links: var seq[DroppedRowLinks]) =
  ## For each `prefixes/<pkg>/<dir>/`, re-read its receipt and check the
  ## tree against what was recorded of it (``checkRecoveredContent``). A
  ## damaged tree -- what a power cut leaves of files whose names reached
  ## the disk before their data -- is quarantined whether or not the index
  ## names it; an indexed one keeps its row, so the next realisation
  ## publishes a fresh tree in its place. An intact unindexed prefix is
  ## re-inserted with its tree digest recorded.
  ##
  ## Only real directories are walked. ``prefixes/``, a package directory or
  ## a prefix that is a symbolic link is not followed, indexed or moved; it
  ## is reported (``skippedLinks``), since what it leads to is not the
  ## store's. The listings and every move are relative to descriptors
  ## opened without following a link (``listContained``,
  ## ``quarantineUnique``).
  var packages: seq[ContainedEntry]
  try:
    packages = listContained(s.root, PrefixesRelativePath)
  except EPathNotContained:
    s.skipLinkedEntry(report, PrefixesRelativePath)
    return
  for pkg in packages:
    let pkgRel = PrefixesRelativePath & "/" & pkg.name
    case pkg.kind
    of ckLink:
      s.skipLinkedEntry(report, pkgRel)
      continue
    of ckDirectory: discard
    of ckAbsent, ckOther: continue
    var leaves: seq[ContainedEntry]
    try:
      leaves = listContained(s.root, pkgRel)
    except EPathNotContained:
      # Replaced by a link since it was listed.
      s.skipLinkedEntry(report, pkgRel)
      continue
    let pkgDir = s.prefixesRoot / pkg.name
    for leaf in leaves:
      let rel = pkgRel & "/" & leaf.name
      case leaf.kind
      of ckLink:
        s.skipLinkedEntry(report, rel)
        continue
      of ckDirectory: discard
      of ckAbsent, ckOther: continue
      let dir = pkgDir / leaf.name
      let receiptPath = dir / ReceiptFileName
      if not fileExists(receiptPath):
        # No receipt — quarantine. A directory under prefixes/ without
        # a sealed receipt was either a crashed writer (rename-before-
        # seal is not possible, but an external tool may have created
        # the directory) or a leftover from a previous schema. Move it
        # to pending-deletion either way.
        try:
          discard s.quarantineUnique(rel)
          s.appendAuditNoPrefix(gaQuarantine,
            "no receipt under prefix " & dir)
          report.quarantinedPrefixes.add(dir)
        except OSError: discard
        continue
      var receipt: RealizationReceipt
      try:
        receipt = readReceiptFile(receiptPath)
      except EReceiptCorrupt, EReceiptMissing:
        try:
          discard s.quarantineUnique(rel)
          s.appendAuditNoPrefix(gaQuarantine,
            "corrupt receipt under prefix " & dir)
          report.quarantinedPrefixes.add(dir)
        except OSError: discard
        continue
      # Verify the directory leaf name matches the realization-hash: its
      # 40-hex name, or an older build's 16-hex name that the receipt
      # records as this very path (``prefixDirMatchesReceipt``) -- or, for
      # an adopted prefix, that the receipt records this very path.
      let expectedLeaf = realizationDirName(receipt.version,
        receipt.realizationHash)
      let adoptedHere = receipt.adapter.startsWith(AdoptedAdapterPrefix) and
        receipt.realizedPath == rel
      if not prefixDirMatchesReceipt(rel, receipt) and not adoptedHere:
        try:
          discard s.quarantineUnique(rel)
          s.appendAudit(gaQuarantine, receipt.realizationHash,
            "EReceiptMismatch: dir leaf " & leaf.name &
            " vs receipt-derived " & expectedLeaf)
          report.quarantinedPrefixes.add(dir)
        except OSError: discard
        continue
      let row = s.lookupPrefix(receipt.realizationHash)
      var why = ""
      var treeDigest: PrefixIdBytes
      let content = s.checkRecoveredContent(dir, receipt, row.found, why,
        treeDigest)
      if content == rcDamaged:
        try:
          let movedTo = s.quarantineUnique(rel)
          s.appendAudit(gaQuarantine, receipt.realizationHash,
            "recover: " & why & "; moved it to " & movedTo)
          report.quarantinedPrefixes.add(dir)
        except OSError: discard
        continue
      if row.found:
        # Already indexed; the common case after a successful publish.
        # Record the digest recovery just verified against the receipt, so
        # a later use checks the tree instead of trusting it on first use.
        if content == rcIntact and treeDigest != default(PrefixIdBytes):
          discard s.recordPrefixContentDigest(receipt.realizationHash,
            treeDigest, onlyIfUnrecorded = true)
        continue
      # Re-insert.
      let digest = receiptDigest(receipt)
      var prow = PrefixRow(
        prefixId: receipt.realizationHash,
        packageName: receipt.packageName,
        version: receipt.version,
        realizedPath: rel,
        adapter: receipt.adapter,
        receiptDigest: digest,
        createdAtUnix: receipt.createdAtUnix)
      # The directory may never have been flushed (a writer that died
      # before step 6, a bundle import's unpack): make it durable before
      # the row naming it commits. One that cannot be flushed is left
      # unindexed for the next pass rather than indexed undurably.
      try:
        syncPlacedPrefixDurably(dir)
      except OSError:
        continue
      s.db.exec("BEGIN IMMEDIATE")
      var committed = false
      try:
        let inserted = s.insertPrefixOrIgnore(prow)
        if inserted and content == rcIntact:
          discard s.recordPrefixContentDigest(prow.prefixId, treeDigest,
                                              onlyIfUnrecorded = false)
        if inserted:
          s.restoreDroppedLinks(prow.prefixId, links)
        s.appendAudit(gaRestore, receipt.realizationHash,
          "recovered from disk: " & dir)
        s.db.exec("COMMIT")
        committed = true
      finally:
        if not committed:
          try: s.db.exec("ROLLBACK") except CatchableError: discard
      report.reinsertedPrefixes.add(dir)

proc recover*(s: var Store): RecoverReport =
  ## Implements the spec's "repro store recover" command:
  ## 1. `PRAGMA quick_check`
  ## 2. Sweep `tmp/` unconditionally.
  ## 3. Drop the index rows no reader can use (`dropCorruptPrefixRows`).
  ## 4. Reconcile on-disk prefix directories against `prefixes` table. A
  ##    prefix whose row step 3 dropped gets back, when it is indexed again
  ##    from its receipt, the holds and references the row had.
  result.quickCheck = s.db.quickCheck()
  result.sweptStagingDirs = s.sweepStaging()
  var links: seq[DroppedRowLinks]
  result.droppedCorruptRows = s.dropCorruptPrefixRows(links)
  s.reconcileUnindexedPrefixes(result, links)
  for l in links:
    # Nothing under `prefixes/` carries its receipt any more.
    s.appendAudit(gaCorrupt, l.prefixId, "recover: not indexed again, so " &
      "the holds of its dropped row (" &
      (if l.roots.len == 0: "none" else: l.roots.join(", ")) & ") and its " &
      $(l.references.len + l.referrers.len) & " references are gone")

proc indexSidecarPaths(root: string): seq[string] =
  @[
    root / "index.db",
    root / "index.db-wal",
    root / "index.db-shm"
  ]

proc quarantineDigestForIndex(root: string): PrefixIdBytes =
  var buf: seq[byte] = @[]
  for path in indexSidecarPaths(root):
    if not fileExists(extendedPath(path)):
      continue
    buf.writeString(path.extractFilename)
    let raw = readFile(extendedPath(path))
    buf.writeU64Le(uint64(raw.len))
    for ch in raw:
      buf.add(byte(ord(ch)))
  blake3.digest(buf)

proc quarantineCorruptIndex(root, reason: string): tuple[dir: string;
    moved: seq[string]] =
  ## Move index.db and WAL sidecars away before rebuilding. The quarantine
  ## path is store-local and derived from the corrupt bytes; a numeric suffix
  ## is used only if the same corrupt payload has already been preserved.
  createDir(extendedPath(root))
  let recoveryRoot = root / "recovery" / "index-db-corrupt"
  createDir(extendedPath(recoveryRoot))
  let digestHex = hexOf(quarantineDigestForIndex(root))[0 ..< 16]
  let base = recoveryRoot / digestHex
  result.dir = base
  var suffix = 0
  while dirExists(extendedPath(result.dir)):
    inc suffix
    result.dir = base & "." & $suffix
  createDir(extendedPath(result.dir))
  writeFile(extendedPath(result.dir / "reason.txt"), reason & "\n")
  for path in indexSidecarPaths(root):
    if fileExists(extendedPath(path)):
      let dest = result.dir / path.extractFilename
      moveFile(extendedPath(path), extendedPath(dest))
      result.moved.add(dest)

proc recoverableIndexOpenError(err: ref SqliteError): bool =
  let msg = err.msg.toLowerAscii()
  err.code == 11.cint or err.code == 26.cint or
    msg.contains("database disk image is malformed") or
    msg.contains("file is not a database") or
    msg.contains("not a database")

proc rebuildIndexAndRecover(root, reason: string): RecoverReport =
  let quarantine = quarantineCorruptIndex(root, reason)
  result.indexRebuilt = true
  result.indexRecoveryReason = reason
  result.indexQuarantineDir = quarantine.dir
  result.quarantinedIndexFiles = quarantine.moved
  var store = openStore(root)
  defer: store.close()
  let report = store.recover()
  result.quickCheck = report.quickCheck
  result.sweptStagingDirs = report.sweptStagingDirs
  result.reinsertedPrefixes = report.reinsertedPrefixes
  result.quarantinedPrefixes = report.quarantinedPrefixes

proc recoverStoreRoot*(root: string): RecoverReport =
  ## Open the store and run recovery. If the existing index is corrupt or is
  ## not a SQLite database, quarantine index.db plus WAL sidecars, create a
  ## fresh index, and rebuild prefix rows from authoritative receipts.
  try:
    var store = openStore(root)
    defer: store.close()
    return store.recover()
  except EStoreIndexCorrupt as err:
    return rebuildIndexAndRecover(root, err.msg)
  except SqliteError as err:
    if fileExists(extendedPath(root / "index.db")) and
        recoverableIndexOpenError(err):
      return rebuildIndexAndRecover(root, err.msg)
    raise

# ---------------------------------------------------------------------------
# Convenience: realize a prefix directly from on-disk source content
# ---------------------------------------------------------------------------

proc realizeDirectoryAsPrefix*(s: var Store; sourceDir: string;
                              hint: StoreReceiptHint;
                              extra: openArray[string] = [];
                              readOnly = false): RealizeResult =
  ## Helper for adapters that already have the realized contents laid
  ## out in `sourceDir` (M53 Nix and M54 tarball both produce this
  ## shape).  Computes the realization hash, hardlinks or copies the
  ## tree into a staging dir, and runs the standard publish path.
  let prefixId = computeRealizationHash(hint.packageName, hint.version,
    hint.adapter, hint.lockIdentity, hint.declaredExecutablePath,
    hint.provenanceUrl, hint.provenanceChecksum, extra)
  result = s.realizePrefix(prefixId, hint,
    proc (stagingDir: string; mechanism: var string) =
      materializeViaHardlinkOrCopy(sourceDir, stagingDir, mechanism),
    readOnly = readOnly)

# ---------------------------------------------------------------------------
# Recipe-Val M8 — multi-output realize
# ---------------------------------------------------------------------------

proc stagingTreeManifestDigest(dir: string): seq[byte] =
  ## The per-output payload :proc:`computeOutputRealizationHash` folds into
  ## an output's realization id: the bytes of ``storeTreeDigest(dir)``, the
  ## canonical ``tree-v2:`` digest (file content AND executable bit, symbolic
  ## link target text, directory presence). The id must determine the
  ## prefix's bytes (Local-Content-Addressed-Store.md §"Realization Hash
  ## (normative)"); a digest of regular-file content alone gave two outputs
  ## differing only in a mode or a link target one id, and the index row for
  ## it served the first output's prefix for the second.
  if not dirExists(extendedPath(dir)):
    return @[]
  let digest = storeTreeDigest(dir)
  result = newSeq[byte](digest.len)
  for i, ch in digest:
    result[i] = byte(ord(ch))

proc realizeMultiOutput*(s: var Store; hint: StoreReceiptHint;
                         outputs: openArray[MultiOutputSpec];
                         writerMode = "direct";
                         extra: openArray[string] = []): MultiOutputResult =
  ## Recipe-Val M8: materialise N Nix-style outputs of a single
  ## package recipe, each at its own content-addressed prefix. The
  ## caller passes one :type:`MultiOutputSpec` per declared output
  ## (the per-output staging tree must already be populated on disk
  ## under ``MultiOutputSpec.stagingDir``).
  ##
  ## On return ``result.perOutput`` carries one entry per output, in
  ## declaration order. Every receipt sealed during the call records
  ## the full sibling-output map in ``outputPrefixes`` so a downstream
  ## consumer that opens any one output's receipt can discover the
  ## sibling prefixes without consulting the store index.
  if outputs.len == 0:
    raise newException(StoreError,
      "realizeMultiOutput requires at least one output spec")
  # Phase 1: compute every output's realization hash up front so the
  # sibling-output map is fully known before any receipt is sealed.
  type
    Pending = object
      spec: MultiOutputSpec
      prefixId: PrefixIdBytes
      relativePath: string
      absolutePath: string
      lookup: tuple[found: bool; row: PrefixRow]
  var pending: seq[Pending] = newSeq[Pending](outputs.len)
  var siblingMap = initTable[string, string]()
  for i, spec in outputs:
    if spec.outputName.len == 0:
      raise newException(StoreError,
        "realizeMultiOutput: every output must have a non-empty name")
    let manifest = stagingTreeManifestDigest(spec.stagingDir)
    let prefixId = computeOutputRealizationHash(hint.packageName,
      hint.version, hint.adapter, hint.lockIdentity,
      hint.declaredExecutablePath, spec.outputName, manifest,
      hint.provenanceUrl, hint.provenanceChecksum, extra)
    # Where each output lives on this store: its 40-hex name, or an older
    # build's 16-hex name the index records it at (``placePrefix``, as in
    # ``realizePrefix``). Decided before any receipt is sealed, since every
    # receipt lists every sibling's path.
    let lookup = s.lookupPrefix(prefixId)
    var displaced = ""
    let rel = s.placePrefix(prefixId, lookup, hint.packageName,
      hint.version, spec.outputName, displaced)
    let abs = s.absolutePrefixPath(rel)
    pending[i] = Pending(spec: spec, prefixId: prefixId,
      relativePath: rel, absolutePath: abs, lookup: lookup)
    siblingMap[spec.outputName] = toForwardSlash(rel)
  # Phase 2: stage each output, seal a receipt that lists every
  # sibling output's relative path, atomic rename + index insert.
  for i, p in pending:
    var entry = PerOutputRealize(name: p.spec.outputName,
      prefixId: p.prefixId, relativePath: p.relativePath,
      absolutePath: p.absolutePath)
    # Cache hit (already-present prefix): skip staging entirely -- if the
    # directory verifies against the index's record (G7, see
    # ``realizePrefix``); otherwise it is displaced and realised again.
    let lookup = p.lookup
    var replacing = lookup.found
    if lookup.found and dirExists(extendedPath(p.absolutePath)):
      let check = s.verifyRealizedPrefix(p.prefixId, p.absolutePath)
      if check.outcome in {pvVerified, pvCached, pvRecordedFirst,
                           pvUnrecorded}:
        if lookup.row.realizedPath != p.relativePath:
          s.repointPrefixRow(p.prefixId, p.relativePath)
        entry.outcome = roAlreadyPresent
        discard s.touchPrefix(p.prefixId)
        result.perOutput.add(entry)
        continue
      if check.outcome == pvMismatch:
        discard s.displaceUntrustedPrefix(p.prefixId, p.relativePath,
          check.diagnostic)
    var perHint = hint
    perHint.outputName = p.spec.outputName
    let stage = s.allocateStagingDir()
    var mechanism = "copy"
    try:
      materializeViaHardlinkOrCopy(p.spec.stagingDir, stage, mechanism)
      var receipt = RealizationReceipt(
        schemaVersion: 1'u16,
        adapter: perHint.adapter,
        packageName: perHint.packageName,
        version: perHint.version,
        realizationHash: p.prefixId,
        realizedPath: p.relativePath,
        declaredExecutablePath: perHint.declaredExecutablePath,
        exportedExecutables: perHint.exportedExecutables,
        lockIdentity: perHint.lockIdentity,
        provenanceUrl: perHint.provenanceUrl,
        provenanceChecksum: perHint.provenanceChecksum,
        materializationMechanism:
          if perHint.materializationMechanism.len > 0:
            perHint.materializationMechanism
          else: mechanism,
        createdAtUnix: getTime().toUnix,
        writerProcessId: int64(getCurrentProcessId()),
        writerMode: writerMode,
        outputName: p.spec.outputName,
        outputPrefixes: siblingMap,
        contentDigest: storeTreeDigest(stage))
      writeReceiptFile(stage / ReceiptFileName, receipt)
      let digest = receiptDigest(receipt)
      let contentDigest = prefixTreeDigest(stage)
      var row = PrefixRow(
        prefixId: p.prefixId,
        packageName: perHint.packageName,
        version: perHint.version,
        realizedPath: toForwardSlash(p.relativePath),
        adapter: perHint.adapter,
        receiptDigest: digest,
        createdAtUnix: receipt.createdAtUnix)
      var published = RealizeResult(prefixId: p.prefixId,
        relativePath: p.relativePath, absolutePath: p.absolutePath)
      s.publishStagedPrefix(stage, row, contentDigest, replacing, published)
      entry.outcome = published.outcome
      result.perOutput.add(entry)
    except CatchableError:
      if dirExists(extendedPath(stage)):
        try: removeStoreTree(extendedPath(stage)) except OSError: discard
      raise

# ---------------------------------------------------------------------------
# Tests-facing helpers: hex-conversion of receipt digests, etc.
# ---------------------------------------------------------------------------

proc receiptDigestHex*(rec: RealizationReceipt): string =
  hexOf(receiptDigest(rec))
