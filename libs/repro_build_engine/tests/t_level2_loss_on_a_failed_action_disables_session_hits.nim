## An unknown-scope (Level 2) monitor loss disables the session's cache hits
## whether or not the action that recorded it succeeded.
##
## WHY. The monitoring-failure rule: when the scope of an event loss is
## unknown, the engine must invalidate the whole affected watch root or
## disable cache hits for the affected session. Every site that collects
## evidence folds it into the session's state, because the consequences of a
## loss are about the loss, not about the action that saw it. An action
## can fail FOR its evidence (here: the R6 source-write check, which fails an
## action whose capture shows a write under a nominally read-only root) and
## that same capture can carry a Level 2 loss. The failure blocks the failed
## action's dependents; it does nothing for an independent action scheduled
## later in the same session, which must not be served a hit either.
##
## THE GRAPH. Three built-in edges in one work tree, run twice on one cache:
## * `writer` (not cacheable, so it executes in every build) declares
##   `src/` read-only. Its capture in build 2 is the case's variable.
## * `gate` (not cacheable) is independent of `writer` and listed after it,
##   so at parallelism 1 it settles after `writer`'s capture is folded.
## * `bystander` (cacheable) depends only on `gate`, reads nothing `writer`
##   touches, and is warmed by build 1.
## Build 2 varies `writer`'s capture:
## * HOSTILE: a write under `src/` (R6 fails `writer`) AND an unknown-scope
##   loss. Expected: `bystander` misses with `monitor-loss-session-disabled`.
## * CONTROL, loss only: `writer` succeeds with the same loss, and
##   `bystander` misses with that reason. This proves the lookup really comes
##   after the fold, so a hit in the hostile case cannot come from ordering.
## * CONTROL, source write only: `writer` fails, no loss, and `bystander` IS
##   served. This proves the failure alone does not disable hits, so the
##   hostile case's expected miss is the loss's doing.
##
## MOCK POLICY — one stand-in, the one
## `t_m9r73_session_invalidation_reaches_every_consumer` justifies: each
## edge's `.iomon` capture is written with io-mon's OWN canonical encoder,
## prefixed with this host's real backend profile, and read back by the
## production reader. Its CONTENT is chosen rather than observed, because no
## portable process produces an unknown-scope loss together with a source
## write on demand; the loss detail is io-mon's own unmonitored-subtree
## prefix. The scheduler, the evidence collector, the R6 check, the action
## cache and the fingerprinting are the production ones.

import std/[os, strutils, unittest]

import repro_build_engine
import repro_core
import repro_hash
import repro_local_store
import io_mon/[types, writer, capabilities]
from repro_test_support import testCaseScratchSlug

let TmpDir =
  "build/test-tmp/t_level2_loss_on_a_failed_action_disables_session_hits" /
  testCaseScratchSlug()
const ReuseDecisions = {cdHit, cdHybridCutoff}

proc weak(name: string): ContentDigest =
  weakFingerprintFromText("level2-loss-on-a-failed-action." & name)

proc byId(res: BuildRunResult; id: string): ActionResult =
  for item in res.results:
    if item.id == id:
      return item
  raise newException(ValueError, "missing result " & id)

proc writeRmdf(path: string; records: seq[MonitorRecord]) =
  ## Written through `writeBuffer`, as the sibling suite explains: a
  ## `writeFile` of the encoded blob measured longer than the blob on
  ## Windows, which the reader then refuses.
  createDir(path.parentDir)
  var all = profileRecords(defaultHooksMonitorProfile())
  for record in records:
    all.add(record)
  let encoded = encodeCanonical(all)
  var handle: File
  doAssert open(handle, path, fmWrite)
  discard handle.writeBuffer(addr encoded[0], encoded.len)
  handle.close()

proc iomonPolicy(reportPath: string): DependencyGatheringPolicy =
  ## The edge produces its own capture and the engine consumes it as the
  ## edge's evidence (`IomonFormatName`).
  DependencyGatheringPolicy(
    kind: dgRecognizedFormat,
    completeness: decComplete,
    recognizedReports: @[
      RecognizedDependencyReportSpec(
        formatName: DependencyFormatName(IomonFormatName),
        outputs: @[ExpectedDependencyFile(
          logicalName: "iomon", path: reportPath, required: true)],
        completeness: decComplete)])

proc readRecord(path: string): MonitorRecord =
  MonitorRecord(kind: mrFileRead, observationKind: moFileRead,
    osPid: 4242, threadId: 4242, path: path)

proc writeRecord(path: string): MonitorRecord =
  MonitorRecord(kind: mrFileWrite, observationKind: moFileWrite,
    osPid: 4242, threadId: 4242, path: path)

proc unknownScopeLoss(): MonitorRecord =
  ## io-mon's unmonitored-subtree loss, which the engine grades Level 2.
  MonitorRecord(kind: mrEventLoss, observationKind: moEventLoss,
    osPid: 0, threadId: 0,
    detail: UnmonitoredSubtreeLossPrefix &
      "exec without post-exec process-start pid=4243 image=/opt/static-tool")

type Fixture = object
  root: string
  work: string

proc makeFixture(name: string): Fixture =
  let root = absolutePath(TmpDir / name)
  if dirExists(root):
    removeDir(root)
  let work = root / "work"
  createDir(work / "src")
  writeFile(work / "src" / "writer-seed.txt", "writer input\n")
  writeFile(work / "src" / "gate-seed.txt", "gate input\n")
  writeFile(work / "src" / "bystander-seed.txt", "bystander input\n")
  Fixture(root: root, work: work)

proc report(f: Fixture; id: string; run: int): string =
  f.work / (id & "-run" & $run & ".iomon")

proc config(f: Fixture): BuildEngineConfig =
  result = defaultBuildEngineConfig(f.root / "cache")
  result.bypassRunQuota = true
  result.maxParallelism = 1'u32

proc writerEdge(f: Fixture; run: int): BuildAction =
  result = builtinAction(bakCopyFile, "writer",
    cwd = f.work,
    inputs = ["src/writer-seed.txt"],
    outputs = ["generated/writer.txt"],
    cacheable = false,
    weakFingerprint = weak("writer"),
    actionCachePolicy = ffpChecksum,
    governingLockIdentity = lockIdentityOutsideSolvedGraph())
  result.readOnlyRoots = @[f.work / "src"]
  result.dependencyPolicy = iomonPolicy(f.report("writer", run))

proc gateEdge(f: Fixture; run: int): BuildAction =
  result = builtinAction(bakCopyFile, "gate",
    cwd = f.work,
    inputs = ["src/gate-seed.txt"],
    outputs = ["generated/gate.txt"],
    cacheable = false,
    weakFingerprint = weak("gate"),
    actionCachePolicy = ffpChecksum,
    governingLockIdentity = lockIdentityOutsideSolvedGraph())
  result.dependencyPolicy = iomonPolicy(f.report("gate", run))

proc bystanderEdge(f: Fixture; run: int): BuildAction =
  result = builtinAction(bakCopyFile, "bystander",
    cwd = f.work,
    deps = ["gate"],
    inputs = ["src/bystander-seed.txt"],
    outputs = ["generated/bystander.txt"],
    cacheable = true,
    weakFingerprint = weak("bystander"),
    actionCachePolicy = ffpChecksum,
    governingLockIdentity = lockIdentityOutsideSolvedGraph())
  result.dependencyPolicy = iomonPolicy(f.report("bystander", run))

proc runOnce(f: Fixture; run: int;
             writerRecords: seq[MonitorRecord]): BuildRunResult =
  writeRmdf(f.report("writer", run),
    @[readRecord(f.work / "src" / "writer-seed.txt")] & writerRecords)
  writeRmdf(f.report("gate", run),
    @[readRecord(f.work / "src" / "gate-seed.txt")])
  writeRmdf(f.report("bystander", run),
    @[readRecord(f.work / "src" / "bystander-seed.txt")])
  var cfg = f.config
  result = runBuild(graph([f.writerEdge(run), f.gateEdge(run),
    f.bystanderEdge(run)]), cfg)
  var text = ""
  for event in result.trace:
    text.add($event & "\n")
  checkpoint("build " & $run & " trace:\n" & text)

proc warm(f: Fixture) =
  let first = f.runOnce(1, @[])
  require first.byId("writer").status == asSucceeded
  require first.byId("gate").status == asSucceeded
  require first.byId("bystander").status == asSucceeded

proc diagnosticsOf(r: ActionResult): string =
  for d in r.evidence.diagnostics:
    result.add(d & "\n")
  result.add(r.stderr)

suite "a Level 2 loss on a failed action disables session hits":

  test "a source-write failure that also lost scope leaves no hit served":
    let f = makeFixture("hostile")
    f.warm()
    let rewritten = f.work / "src" / "rewritten.txt"
    writeFile(rewritten, "rewritten source\n")
    let second = f.runOnce(2, @[writeRecord(rewritten), unknownScopeLoss()])
    let writer = second.byId("writer")
    checkpoint("writer diagnostics:\n" & writer.diagnosticsOf)
    # Preconditions: the writer failed for its evidence, and its capture
    # carried the unknown-scope loss.
    require writer.status == asFailed
    require "source-write attempt (R6)" in writer.diagnosticsOf
    require second.byId("gate").status == asSucceeded
    # The property: the loss is in the session regardless of the failure.
    let bystander = second.byId("bystander")
    checkpoint("bystander decision=" & $bystander.cacheDecision &
      " reason=" & bystander.cacheMissReason)
    check bystander.cacheDecision notin ReuseDecisions
    check bystander.cacheMissReason == "monitor-loss-session-disabled"
    check bystander.launched

  test "control: the same loss on a successful action disables session hits":
    let f = makeFixture("loss-only")
    f.warm()
    let second = f.runOnce(2, @[unknownScopeLoss()])
    check second.byId("writer").status == asSucceeded
    let bystander = second.byId("bystander")
    checkpoint("bystander decision=" & $bystander.cacheDecision &
      " reason=" & bystander.cacheMissReason)
    check bystander.cacheDecision notin ReuseDecisions
    check bystander.cacheMissReason == "monitor-loss-session-disabled"
    check bystander.launched

  test "control: a source-write failure without a loss leaves hits on":
    let f = makeFixture("write-only")
    f.warm()
    let rewritten = f.work / "src" / "rewritten.txt"
    writeFile(rewritten, "rewritten source\n")
    let second = f.runOnce(2, @[writeRecord(rewritten)])
    let writer = second.byId("writer")
    checkpoint("writer diagnostics:\n" & writer.diagnosticsOf)
    check writer.status == asFailed
    check "source-write attempt (R6)" in writer.diagnosticsOf
    let bystander = second.byId("bystander")
    checkpoint("bystander decision=" & $bystander.cacheDecision &
      " reason=" & bystander.cacheMissReason)
    check bystander.cacheDecision in ReuseDecisions
    check not bystander.launched
