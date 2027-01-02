## The store's collectors remove a recipe-compile computation directory only
## under its identity's lock -- Hermetic-Builds-And-Path-Independence.md
## §"Per-computation output directories", Ownership and cleanup:
##
##   "Every removal of a computation directory, and of the record that names
##   it, happens while the remover holds the identity's lock
##   (`<identity>/identity.lock`), the lock an edge holds from before its
##   lookup until the CLI has copied the outputs out. [...] A GC that finds
##   the lock held leaves that identity's records and directories for a
##   later pass, and never waits for it."
##
## The defect this guards against: the budget GC (`repro store gc --budget`)
## and the cache's retention GC removed an entry through `removeEntry`, and the
## orphan sweep (`repro store gc`) moved orphans away, all without taking the
## lock. A build that had just validated a record in place could then copy its
## outputs out of a directory that was being deleted. The safety argument "a
## record whose directory is gone fails its next in-place check" covers only
## the NEXT lookup, not the one already past its check.
##
## MOCK POLICY -- NO MOCKS ARE USED IN THIS FILE, AND NONE MAY BE ADDED.
## Every record is written through the production `recordActionResult` into a
## real `ActionCache` on a real temporary directory, and every collector is
## the production one (`budgetGc`, `runRetentionGc`,
## `sweepOrphanComputationDirs`). The build that uses the identity is played
## by a SEPARATE PROCESS (this binary, re-executed with `HolderEnv` set) that
## takes the identity lock with the same `acquireExclusiveFileLock` the
## engine's `acquireRecipeCompileIdentityLock` uses, so the lock really is
## held by another holder for as long as the case says. Each case with a
## holder first checks from this process that the lock is held (a
## non-blocking take fails), so a case cannot pass because the holder never
## held it; the link case has no holder, and a link stands in for it. The
## collectors' clocks are injected (`nowUnix`); that replaces waiting for an
## entry to age, not a collaborator.
##
## The reports' `deferred` lists are read through `deferredOf`, so that this
## file also compiles against a collector without them and fails there by
## what the collector does (it removes the directory), not by a compile error.
## Every case that reads one also checks a non-empty value, so an empty
## answer cannot pass it.

import std/[os, osproc, strtabs, strutils, tempfiles, times, unittest]

import repro_core
import repro_core/file_lock
import repro_core/process_env
import repro_hash
import repro_local_store
import repro_local_store/budget_gc

const HolderEnv = "REPRO_T_STORE_GC_IDENTITY_HOLDER"
  ## `<lock path>|<ready file>|<release file>`: when set, this binary is the
  ## holder, not the test.

const HolderMaxSeconds = 20
  ## A holder that is never released gives up after this long. A collector
  ## that WAITS for the lock is therefore unblocked by the holder's exit, and
  ## the "never waits" check below sees the holder already gone.

proc holderMain(spec: string) =
  let parts = spec.split('|')
  doAssert parts.len == 3, "holder spec: " & spec
  var lock = acquireExclusiveFileLock(parts[0])
  writeFile(parts[1], "held\n")
  let deadline = epochTime() + float(HolderMaxSeconds)
  while not fileExists(parts[2]) and epochTime() < deadline:
    sleep(20)
  releaseExclusiveFileLock(lock)

if existsEnv(HolderEnv):
  holderMain(getEnv(HolderEnv))
  quit(0)

template deferredOf(report: untyped): seq[string] =
  when compiles(report.deferred): report.deferred else: newSeq[string]()

const IdentityLockFileName = "identity.lock"
  ## The lock's file name, as the specification's layout gives it
  ## (`<identity>/identity.lock`): the engine and the collectors must agree on
  ## it, and this file pins it.

proc weakOf(name: string): ContentDigest =
  ## The construction `repro_build_engine.weakFingerprintFromText` uses.
  var bytes = newSeq[byte](name.len)
  for i, ch in name:
    bytes[i] = byte(ord(ch))
  blake3DomainDigest(bytes, hdActionFingerprint)

type
  Fixture = object
    root: string          ## the store root; the action cache is `<root>/action-cache`
    work: string          ## where the action's inputs live
    identityDir: string   ## `<root>/recipe-compiles/provider/<identity>`
    staging: string
    cache: ActionCache
    cas: LocalCas
    inputWrites: int

  Holder = object
    process: Process
    releaseFile: string
    done: bool

proc newFixture(prefix: string): Fixture =
  result.root = createTempDir(prefix, "")
  result.work = result.root / "work"
  createDir(result.work)
  result.identityDir = result.root / RecipeCompilesDirName / "provider" /
    "0123456789abcdef"
  result.staging = result.identityDir / ComputationStagingDirName
  result.cache = openActionCache(result.root / "action-cache",
    attachShm = false)
  # Its own directory, not `<root>/cas`: `<root>` is also the store root the
  # budget GC opens, whose CAS is `<root>/cas`. The outputs here are
  # metadata-only (`storeOutputBlobs = false`), so neither holds a payload.
  result.cas = openLocalCas(result.root / "local-cas")

proc close(fx: var Fixture) =
  fx.cache.closeShmTier()
  try: removeDir(fx.root)
  except OSError: discard

proc lockPath(fx: Fixture): string =
  fx.identityDir / IdentityLockFileName

const OtherIdentity = "fedcba9876543210"
  ## A second identity of the same kind, whose lock nobody holds.

proc identityDirOf(fx: Fixture; identity: string): string =
  fx.root / RecipeCompilesDirName / "provider" / identity

proc runComputation(fx: var Fixture; weak: ContentDigest;
                    inputContent, outputContent: string;
                    identity = "";
                    determinism = EntryDeterminism()): ActionResultRecord =
  ## One execution of a per-computation edge: its outputs are written into
  ## `<identity>/staging/` and the publish moves them to the record's
  ## computation directory (as in t_per_computation_output_dirs.nim). The
  ## fixture's own identity unless `identity` names another.
  let staging =
    if identity.len == 0: fx.staging
    else: fx.identityDirOf(identity) / ComputationStagingDirName
  let input = fx.work / "sibling.nim"
  writeFile(input, inputContent)
  inc fx.inputWrites
  setLastModificationTime(input,
    fromUnix(1_700_000_000'i64 + int64(fx.inputWrites)))
  createDir(staging / "provider")
  writeFile(staging / "provider" / "project-provider", outputContent)
  writeFile(staging / "provider-compile.rbsz", "artifact:" & outputContent)
  fx.cache.recordActionResult(fx.cas, weak, ffpHybrid, [input],
    @[staging / "provider" / "project-provider",
      staging / "provider-compile.rbsz"],
    outputRoot = fx.work, storeOutputBlobs = false,
    determinism = determinism, computationStagingDir = staging)

proc recFile(fx: Fixture; weak: ContentDigest;
             record: ActionResultRecord): string =
  fx.root / "action-cache" / "hot-records" / perEdgeRecordFileName(weak) /
    (toHex(record.strongFingerprint.bytes) & ".rec")

proc entryId(weak: ContentDigest; record: ActionResultRecord): string =
  ## How the collectors' reports name an entry: `<edge dir>/<strong hex>`.
  perEdgeRecordFileName(weak) & "/" & toHex(record.strongFingerprint.bytes)

proc lockIsFree(path: string): bool =
  ## Whether a non-blocking take of `path` succeeds now (released at once).
  var lock: ReproFileLock
  result = tryAcquireExclusiveFileLock(path, lock)
  releaseExclusiveFileLock(lock)

proc startHolder(fx: Fixture; tag: string): Holder =
  ## Start the other process and return once it holds the identity lock.
  let ready = fx.root / ("holder-" & tag & ".ready")
  result.releaseFile = fx.root / ("holder-" & tag & ".release")
  # The holder is not a test case: it gets none of the runner's per-case
  # protocol variables, so it can never write the parent's case result.
  var env = inheritedEnvTable()
  var protocolNames: seq[string] = @[]
  for k in env.keys:
    if k.startsWith("NIMTEST_"):
      protocolNames.add(k)
  for k in protocolNames:
    env.del(k)
  env[HolderEnv] = fx.lockPath & "|" & ready & "|" & result.releaseFile
  createDir(fx.identityDir)
  result.process = startProcess(getAppFilename(), env = env,
    options = {poParentStreams})
  let deadline = epochTime() + 60.0
  while not fileExists(ready) and result.process.running and
      epochTime() < deadline:
    sleep(10)
  doAssert fileExists(ready), "the holder process never took the lock"

proc release(h: var Holder) =
  ## Let the holder go and reap it. Idempotent, so a case can also call it
  ## from a `defer` that runs when a check fails half-way.
  if h.done:
    return
  h.done = true
  writeFile(h.releaseFile, "go\n")
  let deadline = epochTime() + 60.0
  while h.process.running and epochTime() < deadline:
    sleep(10)
  if h.process.running:
    h.process.kill()   # our own child, by its recorded handle
  discard h.process.waitForExit()
  h.process.close()

proc farFuture(): int64 =
  ## A clock at which every entry is older than any keep window.
  toUnix(getTime()) + 30 * 86_400

proc budgetPolicy(dryRun = false): BudgetGcPolicy =
  ## Over budget at any size: the one entry is chosen for eviction.
  BudgetGcPolicy(budgetBytes: 1, targetBytes: 1, keepRecentSeconds: 0,
    nowUnix: farFuture(), dryRun: dryRun)

suite "store GC removes a computation directory only under its identity's lock":

  test "the budget GC leaves an entry whose identity a build holds, and reports it":
    var fx = newFixture("gc-lock-budget-")
    defer: fx.close()
    let weak = weakOf("edge-budget")
    let record = fx.runComputation(weak, "X", "binary-x")
    let dir = recordComputationDir(record)
    check dir.len > 0
    check dirExists(dir)
    var holder = fx.startHolder("budget")
    defer: holder.release()
    check not lockIsFree(fx.lockPath)
    let report = budgetGc(fx.root, budgetPolicy())
    # Never waits: the holder is still running when the collector returns.
    check holder.process.running
    check dirExists(dir)
    check fileExists(dir / "provider" / "project-provider")
    check fileExists(fx.recFile(weak, record))
    check deferredOf(report) == @[entryId(weak, record)]
    for e in report.evicted:
      check e.kind != bokActionEntry
    holder.release()
    # Control: with no holder the same collector removes it, and leaves the
    # lock free again.
    let after = budgetGc(fx.root, budgetPolicy())
    check deferredOf(after).len == 0
    var evictedIds: seq[string] = @[]
    for e in after.evicted:
      if e.kind == bokActionEntry:
        evictedIds.add(e.id)
    check evictedIds == @[entryId(weak, record)]
    check not dirExists(dir)
    check not fileExists(fx.recFile(weak, record))
    check lockIsFree(fx.lockPath)

  test "the retention GC's size pass leaves an entry whose identity a build holds":
    var fx = newFixture("gc-lock-retention-")
    defer: fx.close()
    let weak = weakOf("edge-retention")
    let record = fx.runComputation(weak, "X", "binary-x")
    let dir = recordComputationDir(record)
    check dir.len > 0
    var holder = fx.startHolder("retention")
    defer: holder.release()
    check not lockIsFree(fx.lockPath)
    let policy = RetentionGcPolicy(nowUnix: farFuture(), softCapBytes: 1)
    let report = runRetentionGc(fx.cache, policy)
    check holder.process.running
    check report.sizeEvicted == 0
    check deferredOf(report) == @[entryId(weak, record)]
    check dirExists(dir)
    check fileExists(fx.recFile(weak, record))
    holder.release()
    let after = runRetentionGc(fx.cache, policy)
    check after.sizeEvicted == 1
    check deferredOf(after).len == 0
    check not dirExists(dir)
    check not fileExists(fx.recFile(weak, record))
    check lockIsFree(fx.lockPath)

  test "the retention GC does not size past an expired entry a build holds":
    ## The retention GC retires expired entries before it sizes, and never
    ## evicts an unexpired entry while an expired one is still on disk. An
    ## expired entry whose identity a build holds stays on disk, so this run
    ## must not size at all; the next one, with the build done, retires the
    ## expired entry first and then sizes.
    var fx = newFixture("gc-lock-retention-order-")
    defer: fx.close()
    let now = farFuture()
    let weakExpired = weakOf("edge-expired")
    let expired = fx.runComputation(weakExpired, "X", "binary-x",
      determinism = declaredDeterminism(edVolatile, maxAge(60),
        nowUnix = now - 3600))
    let weakKept = weakOf("edge-unexpired")
    let unexpired = fx.runComputation(weakKept, "Y", "binary-y",
      identity = OtherIdentity)
    let expiredDir = recordComputationDir(expired)
    let unexpiredDir = recordComputationDir(unexpired)
    check expiredDir.len > 0
    check unexpiredDir.len > 0
    check expiredDir.parentDir != unexpiredDir.parentDir
    var holder = fx.startHolder("retention-order")
    defer: holder.release()
    check not lockIsFree(fx.lockPath)
    let policy = RetentionGcPolicy(nowUnix: now, softCapBytes: 1)
    let report = runRetentionGc(fx.cache, policy)
    check holder.process.running
    check deferredOf(report) == @[entryId(weakExpired, expired)]
    check report.expiredEvicted == 0
    check report.sizeEvicted == 0
    check not report.orderViolation
    check dirExists(expiredDir)
    check dirExists(unexpiredDir)
    holder.release()
    let after = runRetentionGc(fx.cache, policy)
    check after.expiredEvicted == 1
    check after.sizeEvicted == 1
    check after.evicted == @[entryId(weakExpired, expired),
      entryId(weakKept, unexpired)]
    check not dirExists(expiredDir)
    check not dirExists(unexpiredDir)
    # A real run takes the lock of an identity that had none yet, creating its
    # lock file (as the engine's edges do), and leaves both locks free.
    check fileExists(fx.identityDirOf(OtherIdentity) / IdentityLockFileName)
    check lockIsFree(fx.lockPath)
    check lockIsFree(fx.identityDirOf(OtherIdentity) / IdentityLockFileName)

  test "the orphan sweep leaves an orphan whose identity a build holds":
    var fx = newFixture("gc-lock-orphan-")
    defer: fx.close()
    let weak = weakOf("edge-orphan")
    discard fx.runComputation(weak, "kept", "binary-kept")
    let dropped = fx.runComputation(weak, "dropped", "binary-dropped")
    let droppedDir = recordComputationDir(dropped)
    check droppedDir.len > 0
    removeFile(fx.recFile(weak, dropped))
    let pending = fx.root / "gc" / "pending-deletion"
    let now = toUnix(getTime()) + 3600
    var holder = fx.startHolder("orphan")
    defer: holder.release()
    check not lockIsFree(fx.lockPath)
    let sweep = sweepOrphanComputationDirs(fx.root, pending, 60, nowUnix = now)
    check holder.process.running
    check sweep.refused == ""
    check sweep.orphaned.len == 0
    check deferredOf(sweep) == @[droppedDir]
    check dirExists(droppedDir)
    holder.release()
    let after = sweepOrphanComputationDirs(fx.root, pending, 60, nowUnix = now)
    check after.orphaned == @[droppedDir]
    check deferredOf(after).len == 0
    check not dirExists(droppedDir)
    check lockIsFree(fx.lockPath)

  test "a dry run reports a held identity and creates no lock file":
    var fx = newFixture("gc-lock-dry-")
    defer: fx.close()
    let weak = weakOf("edge-dry")
    let record = fx.runComputation(weak, "X", "binary-x")
    let dir = recordComputationDir(record)
    check dir.len > 0
    var holder = fx.startHolder("dry")
    defer: holder.release()
    check not lockIsFree(fx.lockPath)
    let held = budgetGc(fx.root, budgetPolicy(dryRun = true))
    check holder.process.running
    check deferredOf(held) == @[entryId(weak, record)]
    check dirExists(dir)
    holder.release()
    check lockIsFree(fx.lockPath)
    # The holder's lock file is gone now; nothing holds the lock. A dry run
    # plans the eviction and leaves no lock file behind, and removes nothing.
    removeFile(fx.lockPath)
    let planned = budgetGc(fx.root, budgetPolicy(dryRun = true))
    check deferredOf(planned).len == 0
    var planIds: seq[string] = @[]
    for e in planned.evicted:
      if e.kind == bokActionEntry:
        planIds.add(e.id)
    check planIds == @[entryId(weak, record)]
    check not fileExists(fx.lockPath)
    check dirExists(dir)
    let retention = runRetentionGc(fx.cache,
      RetentionGcPolicy(nowUnix: farFuture(), softCapBytes: 1, dryRun: true))
    check retention.sizeEvicted == 1
    check not fileExists(fx.lockPath)
    check dirExists(dir)

  when defined(posix):
    test "a link where the lock file should be is not followed: the entry is left":
      var fx = newFixture("gc-lock-link-")
      defer: fx.close()
      let weak = weakOf("edge-link")
      let record = fx.runComputation(weak, "X", "binary-x")
      let dir = recordComputationDir(record)
      check dir.len > 0
      let elsewhere = fx.root / "elsewhere.lock"
      createSymlink(elsewhere, fx.lockPath)
      let report = budgetGc(fx.root, budgetPolicy())
      check deferredOf(report) == @[entryId(weak, record)]
      check dirExists(dir)
      check fileExists(fx.recFile(weak, record))
      # Taking the lock through the link would have created its target.
      check not fileExists(elsewhere)
      let sweepTarget = fx.root / "gc" / "pending-deletion"
      let dropped = fx.runComputation(weak, "Y", "binary-y")
      removeFile(fx.recFile(weak, dropped))
      let sweep = sweepOrphanComputationDirs(fx.root, sweepTarget, 60,
        nowUnix = toUnix(getTime()) + 3600)
      check deferredOf(sweep) == @[recordComputationDir(dropped)]
      check dirExists(recordComputationDir(dropped))
      check not fileExists(elsewhere)
      # The control: with the link gone, the same collectors remove both.
      removeFile(fx.lockPath)
      let sweepAfter = sweepOrphanComputationDirs(fx.root, sweepTarget, 60,
        nowUnix = toUnix(getTime()) + 3600)
      check sweepAfter.orphaned == @[recordComputationDir(dropped)]
      check not dirExists(recordComputationDir(dropped))
      let after = budgetGc(fx.root, budgetPolicy())
      check deferredOf(after).len == 0
      check not dirExists(dir)
      check not fileExists(fx.recFile(weak, record))
      check not symlinkExists(fx.lockPath)
      check lockIsFree(fx.lockPath)
