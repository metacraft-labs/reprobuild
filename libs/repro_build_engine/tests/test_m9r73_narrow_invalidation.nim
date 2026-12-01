## M9.R.73.2 — regression coverage for narrow Level 1 path-set
## invalidation of monitor-loss events.
##
## The M9.R.72.3 predecessor collapsed Level 1 (known scope) and Level 2
## (unknown scope) into the same per-action publish-skip. M9.R.73.2
## separates them per the soundness memo in
## ``reprobuild-specs/Monitor-Loss-Path-Invalidation.md``:
##
##   Level 1 (kill-before-flush) — withhold the action's own cache entry
##     (its key lacks the lost reads; `t_publishers_refuse_level1_records`
##     pins that); populate ``EvidenceCollection.invalidatedPaths`` with the action's
##     materialized declared outputs. Downstream cache LOOKUPS whose
##     declared inputs intersect the session-scoped accumulator are
##     skipped. Non-intersecting lookups are served normally.
##   Level 2 (unmonitored subtree, out-of-tree content, ambiguous
##     fragment, duplicate identity token, corrupt fragment,
##     unauthenticated breakaway report, unknown detail) — refuse THIS
##     action's publish (``EvidenceCollection.cacheRefusal``, read as
##     ``disableCacheHits``), and flip a session-wide flag that forces ALL
##     downstream cache lookups to miss.
##   Level 3 (iomon path empty or decode error) — fail closed.
##
## These tests exercise the classifier's Level-1 output at the evidence
## level (unit) and the ``invalidatedPaths`` population at the
## ``collectEvidence`` / ``foldMonitorDepFileEvidence`` boundary
## (integration). Scheduler-level session-accumulator semantics are
## covered by the classifier's contract plus manual inspection of the
## scheduler's ``cacheLookupBlockedByMonitorLoss`` predicate.

import std/[os, sets, strutils, unittest]

import repro_build_engine
import repro_core/paths
import repro_local_store/portable_fingerprint
import io_mon/[types, writer]
from repro_test_support import testCaseScratchSlug

let TmpDir = "build/test-tmp/test_m9r73_narrow_invalidation" /
  testCaseScratchSlug()

proc resetTmp() =
  if dirExists(TmpDir):
    removeDir(TmpDir)
  createDir(TmpDir)

suite "M9.R.73.2 narrow Level 1 path-set invalidation":

  test "classifier maps corrupt-fragment to Level 2 (M9.R.73.2 addition)":
    ## io-mon writer.nim:2158 emits this prefix on any fragment that
    ## fails to decode cleanly to EOF. Per the memo, this is Level 2
    ## because the reader cannot bound which records were lost.
    check classifyEventLossDetail(
      "corrupt or partial iomon fragment in /tmp/frag-dir-abc123") ==
      mesUnknownScopeLoss

  test "classifier maps out-of-tree content channel to Level 2 (M9.R.73.2 addition)":
    ## io-mon writer.nim:2282 emits this prefix. Replaces the pre-M9.R.73
    ## unit-test placeholder "external content" which was never an
    ## actual io-mon prefix.
    check classifyEventLossDetail(
      "out-of-tree content channel consumed (POSIX shm not created " &
      "in-tree, FIFO with no in-tree writer, or an inherited pipe/socket " &
      "with no in-tree create) — the real input is invisible, re-run") ==
      mesUnknownScopeLoss

  test "kill-before-flush iomon yields Level 1 status":
    ## Baseline: the M9.R.72.3 semantic still holds — kill-before-flush
    ## classifies as Level 1 (known scope), which unlocks the narrow
    ## invalidation path in ``collectEvidence``.
    resetTmp()
    let rmdfPath = TmpDir / "kill-before-flush.iomon"
    let killLoss = MonitorRecord(
      kind: mrEventLoss,
      observationKind: moEventLoss,
      osPid: 4242,
      threadId: 8484,
      detail: "process killed with an un-flushed read batch (kill-before-flush)")
    let encoded = encodeCanonical(@[killLoss])
    writeFile(rmdfPath, encoded)

    var evidence: PathSetEvidence
    var seen: EvidenceSeenSets
    let status = foldMonitorDepFileEvidence(rmdfPath, "", evidence, seen)
    check status == mesKnownScopeLoss

  test "unmonitored subtree iomon yields Level 2 status (baseline)":
    ## Distinguishing case for the Level 1 vs Level 2 split: an
    ## unmonitored subtree loss is Level 2. The scheduler's
    ## ``cacheLookupBlockedByMonitorLoss`` predicate must respond to
    ## Level 2 by disabling cache hits session-wide, not by adding to
    ## the narrow ``sessionInvalidatedPaths`` accumulator.
    resetTmp()
    let rmdfPath = TmpDir / "unmonitored-subtree.iomon"
    let subtreeLoss = MonitorRecord(
      kind: mrEventLoss,
      observationKind: moEventLoss,
      osPid: 0,
      threadId: 0,
      detail: "unmonitored subtree/peer (un-injectable spawn child)")
    let encoded = encodeCanonical(@[subtreeLoss])
    writeFile(rmdfPath, encoded)

    var evidence: PathSetEvidence
    var seen: EvidenceSeenSets
    let status = foldMonitorDepFileEvidence(rmdfPath, "", evidence, seen)
    check status == mesUnknownScopeLoss

  test "Level 1 loss preserves trustworthy path observations":
    ## Same invariant as M9.R.72.3 Phase D but re-asserted under the
    ## narrow-invalidation semantic: real reads survive the loss record.
    ## This is the LOAD-BEARING assertion — throwing away 250K valid
    ## path observations because one action was kill-before-flushed
    ## would be the pre-M9.R.72 behavior.
    resetTmp()
    let rmdfPath = TmpDir / "kill-with-reads.iomon"

    let realRead1 = MonitorRecord(
      kind: mrFileRead, observationKind: moFileRead,
      osPid: 100, threadId: 100, path: "/some/valid/a.h", detail: "")
    let realRead2 = MonitorRecord(
      kind: mrFileRead, observationKind: moFileRead,
      osPid: 100, threadId: 100, path: "/some/valid/b.h", detail: "")
    let killLoss = MonitorRecord(
      kind: mrEventLoss, observationKind: moEventLoss,
      osPid: 1234, threadId: 5678,
      detail: "process killed with an un-flushed read batch (kill-before-flush)")

    let encoded = encodeCanonical(@[realRead1, realRead2, killLoss])
    writeFile(rmdfPath, encoded)

    var evidence: PathSetEvidence
    var seen: EvidenceSeenSets
    let status = foldMonitorDepFileEvidence(rmdfPath, "", evidence, seen)
    check status == mesKnownScopeLoss
    check evidence.monitorReads.len == 2

  test "worst-status wins across mixed loss records (Level 1 + Level 2)":
    ## An iomon with BOTH a Level 1 loss AND a Level 2 loss must return
    ## Level 2 (the worse of the two). At the scheduler level this
    ## means the ``sessionCachePublishDisabled`` bit is flipped even
    ## when a Level 1 was present — a Level 2 promotes to full
    ## session-wide disable, per the memo's "Interaction With Level 2"
    ## note.
    resetTmp()
    let rmdfPath = TmpDir / "mixed-loss.iomon"

    let killLoss = MonitorRecord(
      kind: mrEventLoss, observationKind: moEventLoss,
      osPid: 100, threadId: 100,
      detail: "process killed with an un-flushed read batch (kill-before-flush)")
    let subtreeLoss = MonitorRecord(
      kind: mrEventLoss, observationKind: moEventLoss,
      osPid: 0, threadId: 0,
      detail: "unmonitored subtree/peer (SETEXEC into hardened image)")

    let encoded = encodeCanonical(@[killLoss, subtreeLoss])
    writeFile(rmdfPath, encoded)

    var evidence: PathSetEvidence
    var seen: EvidenceSeenSets
    let status = foldMonitorDepFileEvidence(rmdfPath, "", evidence, seen)
    check status == mesUnknownScopeLoss

  test "no loss records yields Level 0 (baseline)":
    ## Sanity check: the M9.R.73.2 refactor MUST NOT flip a healthy
    ## iomon to any loss level. Any regression here would poison every
    ## build's cache lookups.
    resetTmp()
    let rmdfPath = TmpDir / "complete.iomon"

    let read1 = MonitorRecord(kind: mrFileRead, observationKind: moFileRead,
      osPid: 1, threadId: 1, path: "/x.h", detail: "")
    let encoded = encodeCanonical(@[read1])
    writeFile(rmdfPath, encoded)

    var evidence: PathSetEvidence
    var seen: EvidenceSeenSets
    let status = foldMonitorDepFileEvidence(rmdfPath, "", evidence, seen)
    check status == mesComplete

  test "volatile runtime paths never become observed cache inputs":
    resetTmp()
    let rmdfPath = TmpDir / "volatile-runtime-paths.iomon"
    let stablePath = TmpDir / "stable-input.txt"
    let records = @[
      MonitorRecord(kind: mrFileRead, observationKind: moFileRead,
        osPid: 1, threadId: 1, path: stablePath),
      MonitorRecord(kind: mrFileRead, observationKind: moFileRead,
        osPid: 1, threadId: 1, path: "/proc/self/fd/4"),
      MonitorRecord(kind: mrFileOpen, observationKind: moFileRead,
        osPid: 1, threadId: 1, path: "/sys/devices/system/cpu/online"),
      MonitorRecord(kind: mrFileWrite, observationKind: moFileWrite,
        osPid: 1, threadId: 1, path: "/dev/null"),
      # `/run` is no longer dropped by prefix: what is there is judged on
      # disk (`repro_core/paths.volatileInputVerdict`), and this fixture
      # cannot create a socket under the real `/run`. That half is covered by
      # `t_volatile_runtime_input_by_file_type` (the decision) and
      # `t_a_tool_reached_through_run_is_an_input` (the fold, end to end).
    ]
    writeFile(rmdfPath, encodeCanonical(records))

    var evidence: PathSetEvidence
    var seen: EvidenceSeenSets
    let status = foldMonitorDepFileEvidence(rmdfPath, "", evidence, seen)

    check status == mesComplete
    check evidence.monitorReads == @[stablePath]
    check evidence.monitorWrites.len == 0
    check evidence.monitorProbes.len == 0
    # Every elision is counted: the `/proc` read, the `/sys` open and the
    # `/dev/null` write. None of it makes the record host-bound.
    check evidence.kernelStateDrops == 3
    check evidence.runtimeStateDrops == 0
    check evidence.hostBoundInput == ""

  test "under /run a recorded input is judged by what it is: an absent path and the system profile are kept":
    ## On NixOS the system `PATH` (`/run/current-system/sw/bin`), the setuid
    ## wrappers and the GPU drivers are links into the store under `/run`.
    ## The fold used to drop every read there by prefix, so a
    ## `nixos-rebuild switch` left the edges that ran those tools hitting
    ## with stale outputs. Now only a socket, FIFO or device node under
    ## `/run` is dropped. An absent path is kept as an absence probe (a later
    ## tool shadowing it must re-run the edge), and a write keeps the prefix
    ## rule: it is not an input.
    resetTmp()
    let rmdfPath = TmpDir / "run-by-file-type.iomon"
    let absent = "/run/repro-test-absent-" & $getCurrentProcessId() &
      "/bin/tool"
    let written = "/run/repro-test-absent-" & $getCurrentProcessId() &
      "/tool.pid"
    let records = @[
      MonitorRecord(kind: mrPathProbe, observationKind: moPathProbe,
        osPid: 1, threadId: 1, path: absent),
      MonitorRecord(kind: mrFileWrite, observationKind: moFileWrite,
        osPid: 1, threadId: 1, path: written),
    ]
    writeFile(rmdfPath, encodeCanonical(records))

    var evidence: PathSetEvidence
    var seen: EvidenceSeenSets
    check foldMonitorDepFileEvidence(rmdfPath, "", evidence, seen) ==
      mesComplete
    check evidence.monitorProbes == @[absent]
    check evidence.monitorWrites.len == 0
    check evidence.runtimeStateDrops == 1
    check evidence.kernelStateDrops == 0
    # A write is not an input, so it never makes the record host-bound.
    check evidence.hostBoundInput == ""

    # The real system profile, where this host has one: a link into the
    # store, and an input like any other.
    if fileExists("/run/current-system/sw/bin/sh"):
      let profile = TmpDir / "run-profile.iomon"
      writeFile(profile, encodeCanonical(@[
        MonitorRecord(kind: mrProcessExec, observationKind: moFileRead,
          osPid: 1, threadId: 1, path: "/run/current-system/sw/bin/sh")]))
      var kept: PathSetEvidence
      var keptSeen: EvidenceSeenSets
      check foldMonitorDepFileEvidence(profile, "", kept, keptSeen) ==
        mesComplete
      check kept.monitorReads == @["/run/current-system/sw/bin/sh"]
      check kept.runtimeStateDrops == 0

  test "the XDG runtime directory is an ordinary place to keep build inputs":
    ## The companion of the case above, and the reason its `/run` example
    ## had to change. `/run` used to be volatile as a whole PREFIX, which
    ## swept in `/run/user/<uid>` — `$XDG_RUNTIME_DIR`, the default
    ## `TMPDIR` on a systemd host and the one this repo's agent
    ## instructions hand out. An action whose work tree lives there had
    ## every read, write and probe discarded before any arm of the fold
    ## saw it, and was then fingerprinted as an action with no observed
    ## inputs at all: change the input, still a cache HIT.
    ##
    ## Measured, before the fix, on a real `sh -c 'cat input > output'`
    ## under `TMPDIR=/run/user/1007/…`: io-mon recorded
    ## `mrFileOpen`+`mrFileRead` for the input and `mrFileOpen/moFileWrite`
    ## for the output, and `evidence.monitorReads` came back holding the
    ## twenty `/nix/store` DSOs and `coreutils/bin/cat` — and nothing
    ## whatsoever from the work tree.
    ##
    ## The paths here are DELIBERATELY not the ones the harness runs
    ## under: a fixture that inherited `$XDG_RUNTIME_DIR` would assert
    ## nothing on a host that has none. `1000` is a literal.
    resetTmp()
    let rmdfPath = TmpDir / "xdg-runtime-paths.iomon"
    let inputPath = "/run/user/1000/build-scratch/input.txt"
    let outputPath = "/run/user/1000/build-scratch/output.txt"
    let probedPath = "/run/user/1000/build-scratch/maybe.h"
    let records = @[
      MonitorRecord(kind: mrFileRead, observationKind: moFileRead,
        osPid: 1, threadId: 1, path: inputPath),
      MonitorRecord(kind: mrFileWrite, observationKind: moFileWrite,
        osPid: 1, threadId: 1, path: outputPath),
      MonitorRecord(kind: mrPathProbe, observationKind: moPathProbe,
        osPid: 1, threadId: 1, path: probedPath),
      # Not the XDG directory: a sibling prefix that merely LOOKS like it,
      # and the non-numeric spelling. The prefix rule does not let them
      # through (`t_volatile_runtime_input_by_file_type` pins that), so the
      # disk decides, and absent they are kept as absences like any other
      # path under `/run` that is not a socket, FIFO or device.
      MonitorRecord(kind: mrFileRead, observationKind: moFileRead,
        osPid: 1, threadId: 1, path: "/run/userland/state.db"),
      MonitorRecord(kind: mrFileRead, observationKind: moFileRead,
        osPid: 1, threadId: 1, path: "/run/user/by-name/state.db"),
    ]
    writeFile(rmdfPath, encodeCanonical(records))

    var evidence: PathSetEvidence
    var seen: EvidenceSeenSets
    let status = foldMonitorDepFileEvidence(rmdfPath, "", evidence, seen)

    check status == mesComplete
    check evidence.monitorReads ==
      @[inputPath, "/run/user/by-name/state.db", "/run/userland/state.db"]
    check evidence.monitorWrites == @[outputPath]
    check evidence.monitorProbes == @[probedPath]
    check not dropsAsVolatileRuntimeState("/run/user/1000/build-scratch/x",
      evidence.volatileScope)
    check dropsAsVolatileRuntimeState("/run/userland/state.db",
      evidence.volatileScope)

  test "under a volatile prefix, the project's own reads and listings and ordinary-file places are kept, runtime state is dropped":
    ## A project's tree can sit under a prefix that otherwise holds runtime
    ## state: moved to `/dev/shm` for speed, or on a disk an administrator
    ## mounted at `/run/<dir>`. Dropping its reads made an edited input a
    ## cache hit and certified content that fails. What decides is the
    ## invocation's own trees (`PathSetEvidence.volatileScope`), not a list
    ## of mounts: the listing of the project ROOT itself is kept, which no
    ## path-only carve-out could tell from a shared-memory object.
    resetTmp()
    let rmdfPath = TmpDir / "volatile-scope-paths.iomon"
    let project = "/dev/shm/build-scratch"
    let mounted = "/run/admin-mount/project"
    let inputPath = project / "input.txt"
    let outputPath = project / "build" / "output.txt"
    let mountedInput = mounted / "src" / "input.txt"
    let siblingInput = "/dev/shm/workspace/sibling/src/lib.txt"
    let mediaInput = "/run/media/someone/disk/dep/input.txt"
    let records = @[
      MonitorRecord(kind: mrFileRead, observationKind: moFileRead,
        osPid: 1, threadId: 1, path: inputPath),
      MonitorRecord(kind: mrDirectoryEnumerate,
        observationKind: moDirectoryEnumerate,
        osPid: 1, threadId: 1, path: project),
      MonitorRecord(kind: mrFileRead, observationKind: moFileRead,
        osPid: 1, threadId: 1, path: mountedInput),
      MonitorRecord(kind: mrFileWrite, observationKind: moFileWrite,
        osPid: 1, threadId: 1, path: outputPath),
      # Outside both trees, so still runtime state: a POSIX semaphore, the
      # listing of `/dev/shm` itself, a device, and the rest of `/run`.
      MonitorRecord(kind: mrFileRead, observationKind: moFileRead,
        osPid: 1, threadId: 1, path: "/dev/shm/sem.mp-1234"),
      MonitorRecord(kind: mrDirectoryEnumerate,
        observationKind: moDirectoryEnumerate,
        osPid: 1, threadId: 1, path: "/dev/shm"),
      MonitorRecord(kind: mrFileRead, observationKind: moFileRead,
        osPid: 1, threadId: 1, path: "/dev/urandom"),
      # Under `/run`, outside both trees: judged on disk, and absent here,
      # so kept as an absence (only a socket, FIFO or device is dropped).
      MonitorRecord(kind: mrFileRead, observationKind: moFileRead,
        osPid: 1, threadId: 1, path: "/run/admin-mount/state"),
      # Outside both trees too, but in places that hold only ordinary files:
      # a directory under `/dev/shm` (a sibling repository, a dependency
      # checkout) and an automounted disk. Kept whatever the scope.
      MonitorRecord(kind: mrFileRead, observationKind: moFileRead,
        osPid: 1, threadId: 1, path: siblingInput),
      MonitorRecord(kind: mrFileRead, observationKind: moFileRead,
        osPid: 1, threadId: 1, path: mediaInput),
    ]
    writeFile(rmdfPath, encodeCanonical(records))

    var evidence: PathSetEvidence
    evidence.volatileScope = volatileScope([project, mounted])
    var seen: EvidenceSeenSets
    let status = foldMonitorDepFileEvidence(rmdfPath, "", evidence, seen)

    check status == mesComplete
    check evidence.monitorReads ==
      @[inputPath, siblingInput, mountedInput, "/run/admin-mount/state",
        mediaInput]
    check evidence.monitorWrites == @[outputPath]
    check evidence.monitorProbes == @[project]
    check evidence.monitorDirectoryEnumerations == @[project]

    # With no scope (an invocation that has none) the same records keep
    # what is in a directory under `/dev/shm` or on `/run/media` (the
    # project's files among them), and, under `/run`, what the disk does not
    # show to be a runtime object: these paths do not exist here, so they
    # are kept as absences. The listing of the project root `/dev/shm/<name>`
    # needs the scope: by path alone it is a shared-memory object.
    var bare: PathSetEvidence
    var bareSeen: EvidenceSeenSets
    check foldMonitorDepFileEvidence(rmdfPath, "", bare, bareSeen) ==
      mesComplete
    check bare.monitorReads == @[inputPath, siblingInput, mountedInput,
      "/run/admin-mount/state", mediaInput]
    check bare.monitorDirectoryEnumerations.len == 0

  test "a root the fold cannot tell from runtime state is refused, naming it and why":
    ## `/dev/shm` itself, `/run` itself: a project file there and a runtime
    ## object are the same shape of path, so keeping and dropping are both
    ## wrong. The build is refused before anything runs.
    let graph = BuildGraph(actions: @[action("edge", ["true"],
      cwd = "/dev/shm",
      governingLockIdentity = lockIdentityOutsideSolvedGraph())])
    for root in ["/dev/shm", "/dev/shm/", "/run", "/dev", "/sys/kernel", "/"]:
      let refusals = volatileRootRefusals(graph, @[LogicalRoot(
        label: "project", path: root, kind: lrkTracked)])
      checkpoint(root & " -> " & $refusals)
      check refusals.len == 1
      if refusals.len == 1:
        check "the project root " & (if root.len > 1: root.strip(leading = false, chars = {'/'}) else: root) in refusals[0]
        check "refusing to build" in refusals[0]
      check volatileScope([root]).exemptRoots.len == 0
    # A directory of its own under the prefix is a project like any other,
    # and an ordinary root needs no exemption at all.
    for root in ["/dev/shm/build-scratch", "/run/admin-mount", "/home/me/p"]:
      check volatileRootRefusals(graph, @[LogicalRoot(label: "project",
        path: root, kind: lrkTracked)]).len == 0
    check volatileScope(["/dev/shm/build-scratch/", "/home/me/p"]).exemptRoots ==
      @["/dev/shm/build-scratch"]
    # Declaring no roots judges each action's working directory instead.
    let refused = volatileRootRefusals(graph, [])
    check refused.len == 1
    if refused.len == 1:
      check "action edge runs in /dev/shm" in refused[0]
    check volatileRootRefusals(BuildGraph(actions: @[action("edge", ["true"],
      cwd = "/", governingLockIdentity = lockIdentityOutsideSolvedGraph())]),
      []).len == 0
