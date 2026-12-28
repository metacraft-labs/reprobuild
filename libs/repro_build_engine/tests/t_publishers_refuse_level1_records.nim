## Campaign M17 (ReproOS-Campaign-Completion.milestones.org),
## `t_publishers_refuse_level1_records`: Edge-Derived-Identities.md §3.4
## item 1 and its 2026-10-27 rider (§10 decision 13, conflict C3).
##
## An execution whose monitor evidence is Level 1 (`mesKnownScopeLoss`: a
## kill-before-flush loss) is NOT stored: its record would be keyed on a read
## set that lacks the lost reads, and the downstream narrowing lives only in
## the session's memory. It is therefore offered to neither cross-host
## publisher. A
## record that an older engine stored with a Level-1 sidecar is refused at
## the lookup seam (`storedLevel1RecordReason`), so it is neither served nor
## offered. Both publishers keep their Level-1 check as defence in depth; no
## case here can reach it any more, and the unstated-level cases below
## exercise the portable side of the sidecar path. Each case records with
## both publishers in place:
##
##   * the portable memo publisher (`finishPortableRecord`), both from the
##     live execution and from a later local hit, which is served with no
##     monitor evidence of its own and has only the level the producing run
##     stored beside its record (`InputAccesses.evidenceLevel`);
##   * the two-phase peer-cache publisher hook (`publishPeerCacheBundle`).
##
## Each refusal is a trace event that names the loss level. A Level-0
## control with the same action and inputs is offered to both, and the peer
## publisher is told it is Level 0. A hit on a record whose access sidecar
## predates the level field (version 1) publishes nothing either: what it
## does not say cannot be assumed to be Level 0. Since version 4 a sidecar
## older than the host-bound reason (versions 1 to 3) derives no portable
## record at all, which subsumes the level and source refusals for a hit: its
## producer dropped every input under `/run` unrecorded.
##
## The same two publishers refuse a HOST-BOUND record: one whose execution
## read a runtime object under `/run` (a socket, a FIFO, a device node) that
## the volatile-runtime fold dropped (Filesystem-Policy-And-Observed-Inputs.md
## §"Volatile Runtime Prefixes"). That case needs a real socket under `/run`,
## which a test cannot create, so it uses one of the host's daemon endpoints
## and skips on a host that has none. The binary-cache publisher
## (`binaryCachePublisher`, intermediate scope so the builtin qualifies)
## refuses it too, live and from a later local hit, and a control with no
## such input is published to it both ways.
##
## MOCK POLICY. Two seams, both justified by what is under test -- what the
## ENGINE offers each publisher:
##   * the publishers are recording closures in the engine's own hook slots
##     (`portableMemoPublisher`, `peerCacheActionPublisher`,
##     `binaryCachePublisher`). The real
##     publishers behind those slots apply the same rule again and are
##     exercised against real stores by
##     `libs/repro_peer_cache/tests/t_peer_cache_refuses_timestamp_records_across_hosts.nim`
##     and `libs/repro_binary_cache_client/tests/t_portable_memo_refuses_timestamp_records.nim`;
##   * the monitor capture is written in io-mon's own encoding
##     (`io_mon/writer`) and handed to the action as a prewired
##     `monitorDepfile`, the seam a direct engine caller uses, because a
##     kill-before-flush loss cannot be produced on demand by a real process.
##     It carries the backend profile records io-mon writes first, as
##     `t_portable_record_from_local_hit` does.

import std/[options, os, strutils, unittest]

from repro_test_support import testCaseScratchSlug
import repro_test_support/reasoned_skip

import repro_build_engine
import repro_core/paths
import repro_local_store
from repro_cas_store import CasStore
import io_mon/[capabilities, types, writer]

let TmpDir = absolutePath("build/test-tmp/t_publishers_refuse_level1_records-" &
  testCaseScratchSlug())

proc fileRead(path: string): MonitorRecord =
  MonitorRecord(kind: mrFileRead, observationKind: moFileRead,
    osPid: 4242, threadId: 4242, path: path, detail: "")

proc killBeforeFlush(): MonitorRecord =
  ## The one loss class io-mon reports at Level 1
  ## (test_m9r72_phaseD_end_to_end.nim, "kill-before-flush + real reads
  ## yields Level 1").
  MonitorRecord(kind: mrEventLoss, observationKind: moEventLoss,
    osPid: 1234, threadId: 5678,
    detail: "process killed with an un-flushed read batch " &
      "(kill-before-flush) diag-ctx=[pid=1234]")

proc writeCapture(path: string; records: varargs[MonitorRecord]) =
  let raw = encodeCanonical(profileRecords(defaultHooksMonitorProfile()) &
    @records)
  var text = newString(raw.len)
  if raw.len > 0:
    copyMem(addr text[0], unsafeAddr raw[0], raw.len)
  writeFile(path, text)

type
  PeerOffer = object
    level: EvidenceLevel
    policy: FileFingerprintPolicy
    source: EvidenceSource

  Built = object
    result: ActionResult
    trace: string
    portable: seq[PortableMemoRecord]
    peer: seq[PeerOffer]
    binary: seq[string]
      ## The action ids offered to the binary-cache publisher.

proc build(project, cacheRoot, capture: string;
           publishers = true; binaryCache = false;
           extraInputs: seq[string] = @[];
           policy = ffpChecksum; metadataOnlyHits = false;
           skipHitEvidence = false; portable = true): Built =
  ## One build of a builtin whose monitor evidence is `capture`, with a
  ## recording publisher in each cross-host hook slot. `metadataOnlyHits`
  ## and `skipHitEvidence` are the CLI's warm-build settings: with a
  ## metadata-validated `policy` they send a warm build through the
  ## metadata-only lookup and the whole-graph fast paths.
  var action = builtinAction(bakWriteText, "t-level1-publication",
    cwd = project,
    inputs = @[project / "src" / "main.c"] & extraInputs,
    outputs = [project / "out" / "result.txt"],
    cacheable = true,
    actionCachePolicy = policy,
    text = "built\n",
    governingLockIdentity = lockIdentityOutsideSolvedGraph())
  action.monitorDepfile = capture
  var config = defaultBuildEngineConfig(cacheRoot)
  config.maxParallelism = 1
  config.rebuildMissingOutputsOnCacheHit = metadataOnlyHits
  config.skipCacheHitEvidence = skipHitEvidence
  if portable:
    # Without portable roots the graph is not portable-eligible, which is
    # what lets a warm build take the whole-graph fast paths.
    config.portableRoots = @[
      LogicalRoot(label: "project", path: project, kind: lrkTracked)]
  var portable: ref seq[PortableMemoRecord]
  new(portable)
  var peer: ref seq[PeerOffer]
  new(peer)
  var binary: ref seq[string]
  new(binary)
  if binaryCache:
    # Intermediate scope, so the builtin qualifies without a recipe-declared
    # identity; `publishCachedResults`, so a local hit is offered too.
    config.binaryCacheIntermediateScope = true
    config.publishCachedResults = true
    config.binaryCachePublisher = proc (req: BinaryCachePublishRequest):
        BinaryCachePublishResult {.gcsafe, closure.} =
      {.cast(gcsafe).}:
        binary[].add(req.actionId)
      BinaryCachePublishResult(ok: true)
  if publishers:
    config.portableMemoPublisher = proc (roots: seq[LogicalRoot];
        record: PortableMemoRecord; withOutputs: bool): string {.gcsafe.} =
      {.cast(gcsafe).}:
        portable[].add(record)
      ""
    config.peerCacheActionPublisher = proc (query: PeerCacheActionQuery;
        record: ActionResultRecord; cas: var CasStore) {.gcsafe, closure.} =
      {.cast(gcsafe).}:
        peer[].add(PeerOffer(level: query.evidenceLevel,
          policy: record.policy, source: query.evidenceSource))
  let run = runBuild(graph(@[action], newSeq[BuildPool]()), config)
  require run.results.len == 1
  checkpoint(run.results[0].reason)
  require run.results[0].status in {asSucceeded, asCacheHit, asUpToDate}
  result.result = run.results[0]
  for event in run.trace:
    result.trace.add(event.event & ": " & event.detail & "\n")
  result.portable = portable[]
  result.peer = peer[]
  result.binary = binary[]

proc newProject(name: string): string =
  result = TmpDir / name / "proj"
  createDir(result / "src")
  createDir(result / "out")
  writeFile(result / "src" / "main.c", "int main;\n")

proc refusals(trace, event: string): seq[string] =
  for line in trace.splitLines():
    if line.startsWith(event & ": "):
      result.add(line)

proc accessSidecars(cacheRoot: string): seq[string] =
  for path in walkDirRec(cacheRoot):
    if path.endsWith(InputAccessFileExt):
      result.add(path)

suite "M17: neither publisher offers a Level-1 record":

  setup:
    if dirExists(TmpDir):
      removeDir(extendedPath(TmpDir))
    createDir(TmpDir)

  test "a Level-1 execution is not stored, so a later session re-runs it, and is offered to neither publisher":
    # The record a Level-1 execution would store is keyed on a read set that
    # lacks the lost reads, and the narrowing that compensates lives in THIS
    # session's memory. So the record is not stored: a later session, which
    # has no narrowing, must re-run the action rather than serve it. The
    # attack: `src/lost.h` is read by the action, but its read is in the
    # batch the kill lost, so the capture does not name it. Edit it, and a
    # stored record would be served -- a stale hit on a changed input. (With
    # the fix the warm run would re-run whether or not the file was edited:
    # what this case shows is that no record is stored. The edit is what makes
    # the failure without the fix a stale hit rather than merely a hit.)
    let project = newProject("level1")
    writeFile(project / "src" / "lost.h", "#define V 1\n")
    let capture = TmpDir / "level1" / "capture.iomon"
    writeCapture(capture, fileRead(project / "src" / "main.c"),
      killBeforeFlush())
    let cacheRoot = TmpDir / "level1" / "cache"
    let live = build(project, cacheRoot, capture)
    checkpoint(live.trace)
    require live.result.launched
    # The evidence really is Level 1.
    check "known-scope loss" in live.result.evidence.diagnostics.join("\n")
    # Its own record is withheld, with the reason a trace can name.
    check refusals(live.trace, "cache-skip-monitor-loss").len == 1
    check "monitor-loss" in live.result.cachePublishSkipReason
    # Nothing is offered to either cross-host publisher.
    check live.portable.len == 0
    check live.peer.len == 0

    # A later session: the lost input changes. No record serves it.
    writeFile(project / "src" / "lost.h", "#define V 2\n")
    let warm = build(project, cacheRoot, capture)
    checkpoint(warm.trace)
    check warm.result.launched
    check warm.result.cacheDecision notin {cdHit}
    check warm.portable.len == 0
    check warm.peer.len == 0

  test "a record an earlier engine stored at Level 1 is not served":
    # Engines before the fix above stored the Level-1 record, with its level
    # in the access sidecar. Such a record is still in local caches, and it
    # would be served after a lost input changed. Planted here as that engine
    # left it: a Level-0 run's sidecar, rewritten to state Level 1. Falsifier:
    # removing `storedLevel1RecordReason` from the lookup seam serves it.
    let project = newProject("stored-level1")
    let capture = TmpDir / "stored-level1" / "capture.iomon"
    writeCapture(capture, fileRead(project / "src" / "main.c"))
    let cacheRoot = TmpDir / "stored-level1" / "cache"
    let live = build(project, cacheRoot, capture, publishers = false)
    require live.result.launched
    let sidecars = accessSidecars(cacheRoot)
    require sidecars.len == 1
    let strongHex = extractFilename(sidecars[0]).changeFileExt("")
    let raw = readFile(extendedPath(sidecars[0]))
    var stated = decodeInputAccesses(raw.toOpenArrayByte(0, raw.high),
      strongHex).get()
    require stated.evidenceLevel == elComplete
    stated.evidenceLevel = elKnownScopeLoss
    let planted = encodeInputAccesses(strongHex, stated)
    var text = newString(planted.len)
    copyMem(addr text[0], unsafeAddr planted[0], planted.len)
    writeFile(extendedPath(sidecars[0]), text)

    let warm = build(project, cacheRoot, capture)
    checkpoint(warm.trace)
    check warm.result.launched
    check warm.result.cacheDecision notin {cdHit}
    check refusals(warm.trace, "cache-record-refused").len == 1
    check refusals(warm.trace, "cache-record-refused").len == 1 and
      "known-scope (Level 1)" in refusals(warm.trace, "cache-record-refused")[0]

    # Control: the same record with its sidecar left at Level 0 is served.
    let control = newProject("stored-level0")
    let controlCapture = TmpDir / "stored-level0" / "capture.iomon"
    writeCapture(controlCapture, fileRead(control / "src" / "main.c"))
    let controlCache = TmpDir / "stored-level0" / "cache"
    discard build(control, controlCache, controlCapture, publishers = false)
    let served = build(control, controlCache, controlCapture,
      publishers = false)
    check not served.result.launched
    check refusals(served.trace, "cache-record-refused").len == 0

  test "a record an earlier engine stored at Level 1 is not served on the metadata-only paths":
    # The warm path a default `repro build` takes for a timestamp-policy
    # record: a metadata-only projection, whose strong fingerprint is zeroed,
    # through the per-record arm or (hit evidence skipped) the whole-graph
    # scan. Each must find the full record's sidecar and refuse it.
    # Falsifiers: not keeping the projection's source fingerprint, or no
    # check in the whole-graph scan, serves it.
    for skip in [false, true]:
      let tag = if skip: "-scan" else: "-record"
      let project = newProject("stored-level1-meta" & tag)
      let capture = TmpDir / ("stored-level1-meta" & tag) / "capture.iomon"
      writeCapture(capture, fileRead(project / "src" / "main.c"))
      let cacheRoot = TmpDir / ("stored-level1-meta" & tag) / "cache"
      let live = build(project, cacheRoot, capture, publishers = false,
        policy = ffpTimestamp, metadataOnlyHits = true, skipHitEvidence = skip, portable = false)
      require live.result.launched
      let sidecars = accessSidecars(cacheRoot)
      require sidecars.len == 1
      let strongHex = extractFilename(sidecars[0]).changeFileExt("")
      let raw = readFile(extendedPath(sidecars[0]))
      var stated = decodeInputAccesses(raw.toOpenArrayByte(0, raw.high),
        strongHex).get()
      stated.evidenceLevel = elKnownScopeLoss
      let planted = encodeInputAccesses(strongHex, stated)
      var text = newString(planted.len)
      copyMem(addr text[0], unsafeAddr planted[0], planted.len)
      writeFile(extendedPath(sidecars[0]), text)
      let warm = build(project, cacheRoot, capture, publishers = false,
        policy = ffpTimestamp, metadataOnlyHits = true, skipHitEvidence = skip, portable = false)
      checkpoint(tag & "\n" & warm.trace)
      check warm.result.launched
      check warm.result.cacheDecision notin {cdHit}

      # Control on the same path: left at Level 0, it is served.
      let control = newProject("stored-level0-meta" & tag)
      let controlCapture = TmpDir / ("stored-level0-meta" & tag) /
        "capture.iomon"
      writeCapture(controlCapture, fileRead(control / "src" / "main.c"))
      let controlCache = TmpDir / ("stored-level0-meta" & tag) / "cache"
      discard build(control, controlCache, controlCapture, publishers = false,
        policy = ffpTimestamp, metadataOnlyHits = true, skipHitEvidence = skip, portable = false)
      let served = build(control, controlCache, controlCapture,
        publishers = false, policy = ffpTimestamp, metadataOnlyHits = true,
        skipHitEvidence = skip, portable = false)
      checkpoint(tag & " control\n" & served.trace)
      check not served.result.launched

  test "a Level-0 control is offered to both, stated as Level 0":
    let project = newProject("level0")
    let capture = TmpDir / "level0" / "capture.iomon"
    writeCapture(capture, fileRead(project / "src" / "main.c"))
    let cacheRoot = TmpDir / "level0" / "cache"
    let live = build(project, cacheRoot, capture)
    checkpoint(live.trace)
    require live.result.launched
    check "known-scope loss" notin live.result.evidence.diagnostics.join("\n")
    check live.portable.len == 1
    check live.peer.len == 1
    check live.peer.len == 1 and live.peer[0].level == elComplete
    check live.peer.len == 1 and live.peer[0].policy == ffpChecksum
    # M17 chunk 2: both publishers are told where the evidence came from --
    # an io-mon capture, so `monitored` (Edge-Derived-Identities.md §3.1).
    check live.peer.len == 1 and live.peer[0].source == MonitoredEvidence
    check live.portable.len == 1 and
      live.portable[0].evidenceSource == MonitoredEvidence
    check refusals(live.trace, "portable-memo-publish-refused").len == 0
    check refusals(live.trace, "peer-cache-publish-refused").len == 0

  test "a hit on a record whose sidecar does not state a level publishes nothing":
    # A sidecar written before the level existed (version 1) cannot say the
    # execution was Level 0, and Level 1 is exactly what it could hide.
    let project = newProject("unstated")
    let capture = TmpDir / "unstated" / "capture.iomon"
    writeCapture(capture, fileRead(project / "src" / "main.c"))
    let cacheRoot = TmpDir / "unstated" / "cache"
    # Recorded with no publisher, so nothing is marked as already published.
    let live = build(project, cacheRoot, capture, publishers = false)
    require live.result.launched
    let sidecars = accessSidecars(cacheRoot)
    require sidecars.len == 1
    # Rewrite it as the version-1 sidecar the previous build wrote: the
    # same bytes without the trailing level byte (and, since version 3, the
    # evidence source after it; since version 4, the host-bound reason after
    # that).
    var raw = readFile(extendedPath(sidecars[0]))
    require raw.len > 6
    # The current sidecar (version 6, the undeclared writes last).
    require raw[4] == char(6) and raw[5] == char(0)
    let stated = decodeInputAccesses(raw.toOpenArrayByte(0, raw.high),
      extractFilename(sidecars[0]).changeFileExt("")).get()
    raw[4] = char(1)
    # Strip from the end: the undeclared writes (v6), the network level byte
    # (v5), the host-bound reason (v4), the evidence source (v3) and the
    # level byte (v2).
    raw.setLen(raw.len - 4 - stated.undeclaredWrites.len - 1 - 4 -
      stated.hostBoundReason.len -
      4 - ($stated.evidenceSource).len - 1)
    writeFile(extendedPath(sidecars[0]), raw)
    let warm = build(project, cacheRoot, capture)
    checkpoint(warm.trace)
    check not warm.result.launched
    # A pre-version-4 sidecar derives no portable record at all (its
    # producer dropped every `/run` input unrecorded), which is stricter
    # than the level refusal it used to reach: nothing is published.
    check not warm.result.portable
    check "predates version 4" in warm.result.portableReason
    check warm.portable.len == 0
    check refusals(warm.trace, "portable-fingerprint-unavailable").len == 1

  test "a hit on a record whose sidecar does not state an evidence source publishes nothing":
    # M17 chunk 2: a version-2 sidecar states the level but not where the
    # evidence came from (Edge-Derived-Identities.md §3.1), so a record
    # derived from a hit on it does not leave the host either. Falsifier:
    # dropping the source check from the rule publishes it.
    let project = newProject("unsourced")
    let capture = TmpDir / "unsourced" / "capture.iomon"
    writeCapture(capture, fileRead(project / "src" / "main.c"))
    let cacheRoot = TmpDir / "unsourced" / "cache"
    let live = build(project, cacheRoot, capture, publishers = false)
    require live.result.launched
    let sidecars = accessSidecars(cacheRoot)
    require sidecars.len == 1
    var raw = readFile(extendedPath(sidecars[0]))
    require raw.len > 6
    # The current sidecar (version 6, the undeclared writes last).
    require raw[4] == char(6) and raw[5] == char(0)
    let stated = decodeInputAccesses(raw.toOpenArrayByte(0, raw.high),
      extractFilename(sidecars[0]).changeFileExt("")).get()
    check stated.evidenceLevel == elComplete
    check stated.evidenceSource == MonitoredEvidence
    # The version-2 sidecar: level stated, no source (and no version-4
    # host-bound reason) after it.
    raw[4] = char(2)
    raw.setLen(raw.len - 4 - stated.undeclaredWrites.len - 1 - 4 -
      stated.hostBoundReason.len -
      4 - ($stated.evidenceSource).len)
    writeFile(extendedPath(sidecars[0]), raw)
    let warm = build(project, cacheRoot, capture)
    checkpoint(warm.trace)
    check not warm.result.launched
    # As for version 1: the pre-version-4 refusal comes first.
    check not warm.result.portable
    check "predates version 4" in warm.result.portableReason
    check warm.portable.len == 0
    check refusals(warm.trace, "portable-fingerprint-unavailable").len == 1

  test "a hit on a record whose sidecar predates the host-bound reason derives and publishes nothing":
    # A version-3 sidecar states the level and the source, so every check
    # before version 4 passed and a hit on it published a portable record.
    # Its producer's fold dropped every input under `/run` by prefix,
    # unrecorded -- NixOS's system tools and GPU drivers included -- so the
    # record may depend on host state no key carries. It stays here, and the
    # binary cache is not offered it from the hit either. Falsifier: reading
    # an empty `hostBoundReason` as "nothing was read there" publishes it.
    let project = newProject("pre-v4")
    let capture = TmpDir / "pre-v4" / "capture.iomon"
    writeCapture(capture, fileRead(project / "src" / "main.c"))
    let cacheRoot = TmpDir / "pre-v4" / "cache"
    let live = build(project, cacheRoot, capture, publishers = false)
    require live.result.launched
    let sidecars = accessSidecars(cacheRoot)
    require sidecars.len == 1
    var raw = readFile(extendedPath(sidecars[0]))
    require raw.len > 6
    # The current sidecar (version 6, the undeclared writes last).
    require raw[4] == char(6) and raw[5] == char(0)
    let stated = decodeInputAccesses(raw.toOpenArrayByte(0, raw.high),
      extractFilename(sidecars[0]).changeFileExt("")).get()
    check not stated.hostBoundUnknown
    check stated.hostBoundReason == ""
    # The version-3 sidecar: nothing from the host-bound reason on.
    raw[4] = char(3)
    raw.setLen(raw.len - 4 - stated.undeclaredWrites.len - 1 - 4 -
      stated.hostBoundReason.len)
    writeFile(extendedPath(sidecars[0]), raw)
    let decoded = decodeInputAccesses(raw.toOpenArrayByte(0, raw.high),
      extractFilename(sidecars[0]).changeFileExt(""))
    require decoded.isSome
    check decoded.get().hostBoundUnknown
    check decoded.get().evidenceSource == MonitoredEvidence
    let warm = build(project, cacheRoot, capture, binaryCache = true)
    checkpoint(warm.trace)
    check not warm.result.launched
    check not warm.result.portable
    check "predates version 4" in warm.result.portableReason
    check warm.portable.len == 0
    check warm.binary.len == 0
    let binaryRefused = refusals(warm.trace, "binary-cache-publish-refused")
    check binaryRefused.len == 1
    check binaryRefused.len == 1 and "predates version 4" in binaryRefused[0]

proc hostRuntimeSocket(): string =
  ## A socket of this host under `/run` (outside `/run/user/<uid>` and
  ## `/run/media`, which the fold keeps by place), or "" when there is none.
  ## A test cannot create one there, so it uses whatever daemon endpoint the
  ## host has (`/run/nscd/socket`, `/run/dbus/system_bus_socket`, ...).
  if not dirExists("/run"):
    return ""
  var dirs = @["/run"]
  for kind, path in walkDir("/run"):
    if kind == pcDir and path notin ["/run/user", "/run/media"]:
      dirs.add(path)
  for dir in dirs:
    for kind, path in walkDir(dir):
      if kind == pcFile and runtimeEntryKind(path) == rekSocket and
          dropsAsVolatileRuntimeState(path, volatileScope([])):
        return path
  ""

suite "a host-bound execution is offered to neither publisher":

  setup:
    if dirExists(TmpDir):
      removeDir(extendedPath(TmpDir))
    createDir(TmpDir)

  test "an execution that read a runtime object under /run serves locally and is offered to neither publisher":
    # The volatile-runtime fold drops a socket, FIFO or device node under
    # `/run` (it has no content to fingerprint), and the record that read
    # one read state of THIS host. It serves this host, and neither
    # cross-host publisher is offered it, live or from a later local hit
    # (the reason travels in the access sidecar). Falsifier: dropping the
    # host-bound check from `finishPortableRecord` or from
    # `publishPeerCacheBundle` offers it.
    let socket = hostRuntimeSocket()
    if socket.len == 0:
      skip("this host has no socket under /run to read")
    else:
      let project = newProject("host-bound")
      let capture = TmpDir / "host-bound" / "capture.iomon"
      writeCapture(capture, fileRead(project / "src" / "main.c"),
        MonitorRecord(kind: mrPathProbe, observationKind: moPathProbe,
          osPid: 4242, threadId: 4242, path: socket, detail: ""))
      let cacheRoot = TmpDir / "host-bound" / "cache"
      let live = build(project, cacheRoot, capture, binaryCache = true)
      checkpoint(live.trace)
      require live.result.launched
      check live.result.evidence.hostBoundInput == socket
      check live.result.evidence.runtimeStateDrops == 1
      check socket notin live.result.evidence.monitorProbes
      check not live.result.portable
      check socket in live.result.portableReason
      check live.portable.len == 0
      check live.peer.len == 0
      let peerRefused = refusals(live.trace, "peer-cache-publish-refused")
      check peerRefused.len == 1
      check peerRefused.len == 1 and socket in peerRefused[0]
      check live.binary.len == 0
      let binaryRefused = refusals(live.trace, "binary-cache-publish-refused")
      check binaryRefused.len == 1
      check binaryRefused.len == 1 and socket in binaryRefused[0]

      # Local reuse is unaffected, and the portable record a hit derives is
      # host-bound too: the hit ran no monitor, and the reason came from the
      # sidecar the producing run stored.
      let warm = build(project, cacheRoot, capture, binaryCache = true)
      checkpoint(warm.trace)
      check not warm.result.launched
      check warm.result.status in {asCacheHit, asUpToDate}
      check not warm.result.portable
      check socket in warm.result.portableReason
      check warm.portable.len == 0
      check warm.peer.len == 0
      # The binary cache is offered the hit only by its sidecar's say-so.
      check warm.binary.len == 0
      let warmBinaryRefused =
        refusals(warm.trace, "binary-cache-publish-refused")
      check warmBinaryRefused.len == 1
      check warmBinaryRefused.len == 1 and socket in warmBinaryRefused[0]

  test "a DECLARED runtime object under /run is counted and makes the record host-bound":
    # The declared and tool-reported channels never pass through the monitor
    # fold; the cache record drops a socket there all the same, so the drop
    # is counted and the record kept to this host exactly as for an observed
    # read (Dependency-Observation-Attribution.md "Every elision is
    # counted"). Falsifier: removing `countDeclaredVolatileDrops` from
    # `collectEvidence` publishes the record and counts nothing.
    let socket = hostRuntimeSocket()
    if socket.len == 0:
      skip("this host has no socket under /run to declare")
    else:
      let project = newProject("declared-host-bound")
      let capture = TmpDir / "declared-host-bound" / "capture.iomon"
      writeCapture(capture, fileRead(project / "src" / "main.c"))
      let cacheRoot = TmpDir / "declared-host-bound" / "cache"
      let live = build(project, cacheRoot, capture, binaryCache = true,
        extraInputs = @[socket])
      checkpoint(live.trace)
      require live.result.launched
      check live.result.evidence.hostBoundInput == socket
      check live.result.evidence.runtimeStateDrops == 1
      check not live.result.portable
      check live.portable.len == 0
      check live.peer.len == 0
      check live.binary.len == 0
      check refusals(live.trace, "volatile-runtime-dropped").len == 1

  test "a control with no runtime object under /run is published to the binary cache, live and from a hit":
    # Without this, the binary-cache refusals above could pass because the
    # hook never fires for this builtin at all.
    let project = newProject("binary-control")
    let capture = TmpDir / "binary-control" / "capture.iomon"
    writeCapture(capture, fileRead(project / "src" / "main.c"))
    let cacheRoot = TmpDir / "binary-control" / "cache"
    let live = build(project, cacheRoot, capture, binaryCache = true)
    checkpoint(live.trace)
    require live.result.launched
    check live.result.evidence.hostBoundInput == ""
    check live.binary.len == 1
    check refusals(live.trace, "binary-cache-publish-refused").len == 0
    let warm = build(project, cacheRoot, capture, binaryCache = true)
    checkpoint(warm.trace)
    check not warm.result.launched
    check warm.binary.len == 1
    check refusals(warm.trace, "binary-cache-publish-refused").len == 0
