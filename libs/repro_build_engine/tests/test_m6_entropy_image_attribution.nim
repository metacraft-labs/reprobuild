## Windows-Build-Correctness M6, continued — an entropy record is graded
## against THE TOOL THAT EMITTED IT, not against the tool the action invoked.
##
## # The defect this closes
##
## `BuildAction.nonDeterminism` is action-scoped; io-mon's evidence is
## process-tree-scoped. For `nim` the two coincide (the tree is nim, gcc and
## ld, all of it "what nim does"), which is why `packages/nim.nim` can bless
## once and be sound. For a shell they come apart: `bash` emits ZERO entropy
## records of its own and every record in a gate capture belongs to a child
## the SCRIPT chose to run. `84b3a087` refused to bless the shell for that
## reason. This is the mechanism that makes the refusal cost nothing:
## `mrNonDeterministic.osPid` is resolved against the capture's own
## `mrProcessExec` and successful `mrProcessSpawn` records, and the resolved image is looked up in
## `repro_core/entropy_blessings.EntropyBlessedTools`.
##
## # The case that proves it is sound, and not just convenient
##
## `mktemp` and `uuidgen` produce records that differ IN NO FIELD BUT THE
## EMITTING PID: one `getrandom` each, one process each, no `caller=` token on
## Linux. One names scratch space the caller throws away; the other's bytes
## ARE the caller's product. A mechanism that cannot separate those two has
## the same defect as the shell waiver and must not ship, so the middle test
## below puts BOTH in one capture and requires the action to stay unpublished
## — in the same run in which the `mktemp` record is excused.
##
## # What the assertions are on
##
## The published action-cache record, as in `test_m6_entropy_blessing.nim`,
## and for the same reason: asserting on a diagnostic would pass against an
## implementation that complained and cached anyway. The diagnostic is checked
## once, on its own, because a permanent cache miss that says nothing gets
## "fixed" by disabling the check.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[os, strutils, tempfiles, unittest]

import repro_build_engine
import repro_core
import repro_local_store
import io_mon/[capabilities, types, writer, reader]

const
  BlessedImage = "mktemp"
    ## In `EntropyBlessedTools`. Named once so a test that stopped exercising
    ## a blessed image could not do so by quietly renaming a string.
  UnblessedImage = "uuidgen"
    ## Deliberately NOT in `EntropyBlessedTools`, and the reason is in this
    ## file's header.

proc fileRead(path: string): MonitorRecord =
  MonitorRecord(kind: mrFileRead, observationKind: moFileRead,
    osPid: 909, threadId: 909, path: path, detail: "")

proc execRecord(pid: uint64; imagePath: string; failed = false):
    MonitorRecord =
  ## The shape io-mon's `repro_hook_execve` writes. It emits from the process
  ## that is ABOUT TO BE REPLACED, so `osPid` is already the pid that will run
  ## `path` — which is what makes the pid a usable key.
  result = MonitorRecord(kind: mrProcessExec, observationKind: moExecute,
    osPid: pid, threadId: pid, path: imagePath, detail: "")
  if failed:
    # M9.R.68.3's follow-up marker: control returns to the hook only when the
    # syscall FAILED, so these bytes never ran.
    result.detail = "execstatus=failed errno=2"
    result.result = -2

proc failedExecAttempt(pid: uint64; imagePath: string): seq[MonitorRecord] =
  ## What a FAILING `execve` really leaves in a Linux capture: TWO records.
  ## The hook writes the attempt before the call, with no failure token,
  ## because a successful exec never returns to say so. Only when the call
  ## comes back does it write the `execstatus=failed` marker. A fixture with
  ## the marker alone tests a capture io-mon does not produce.
  result = @[execRecord(pid, imagePath), execRecord(pid, imagePath, failed = true)]

proc spawnRecord(parent, child: uint64; imagePath: string;
                 status: int64 = 0): MonitorRecord =
  ## Canonical posix_spawn shape: the emitting PID is the PARENT, not the
  ## child that executes the image. Explicit fixtures isolate attribution
  ## from monitor collection; publication runs through the real engine/store.
  MonitorRecord(kind: mrProcessSpawn, observationKind: moExecute,
    osPid: parent, childOsPid: child, path: imagePath, result: status,
    detail: "posix_spawn")

proc entropyReadFrom(pid: uint64; source = "getrandom"): MonitorRecord =
  ## The Linux shape: that shim filters at the hook and emits a record only
  ## for the program's own use, so the detail carries no `caller=` token.
  MonitorRecord(kind: mrNonDeterministic, observationKind: moNonDeterministic,
    osPid: pid, threadId: pid, path: source,
    detail: "non-deterministic entropy source")

proc observingProfileRecords(): seq[MonitorRecord] =
  profileRecords(defaultHooksMonitorProfile())

proc writeRmdf(path: string; records: seq[MonitorRecord]) =
  var ordered = records
  for index in 0..<ordered.len:
    ordered[index].seq = uint64(index + 1)
  let raw = encodeCanonical(ordered)
  var text = newString(raw.len)
  if raw.len > 0:
    copyMem(addr text[0], unsafeAddr raw[0], raw.len)
  writeFile(path, text)

type Scenario = object
  root: string
  cacheRoot: string
  workRoot: string
  binRoot: string
  sourcePath: string
  outputPath: string
  rmdfPath: string

proc setupScenario(name: string): Scenario =
  result.root = createTempDir("repro-m6img-" & name, "")
  result.cacheRoot = result.root / "cache"
  result.workRoot = result.root / "work"
  result.binRoot = result.root / "bin"
  result.sourcePath = result.workRoot / "src" / "input.txt"
  result.outputPath = result.workRoot / "out" / "product.txt"
  result.rmdfPath = result.root / "action.rdep"
  createDir(result.workRoot / "src")
  createDir(result.workRoot / "out")
  createDir(result.binRoot)
  writeFile(result.sourcePath, "payload\n")
  # Real files, because an `mrProcessExec` record, and a successful
  # `mrProcessSpawn` with an absolute path, is ALSO folded into the action's
  # read set and the cache key fingerprints what it reads. A
  # made-up path would make these cases fail for a reason that has nothing
  # to do with the blessing.
  for image in [BlessedImage, UnblessedImage, "git", "otherrand"]:
    writeFile(result.binRoot / image, "#!/bin/sh\n")

proc image(scenario: Scenario; name: string): string =
  scenario.binRoot / name

proc scenarioAction(scenario: Scenario;
                    blessing = ndpUnblessed;
                    justification = ""): BuildAction =
  result = builtinAction(bakCopyFile, "produce",
    cwd = scenario.workRoot,
    inputs = ["src/input.txt"],
    outputs = ["out/product.txt"],
    cacheable = true,
    actionCachePolicy = ffpChecksum,
    governingLockIdentity = lockIdentityOutsideSolvedGraph())
  result.monitorDepfile = scenario.rmdfPath
  result.nonDeterminism = blessing
  result.nonDeterminismJustification = justification

proc published(scenario: Scenario; act: BuildAction): bool =
  fileExists(dependencyEvidencePath(scenario.cacheRoot, act.id))

suite "M6 an entropy record is graded against the image that emitted it":

  test "a record from a blessed image publishes, though the action's tool is not":
    ## The gate shape, reduced: the action invokes an unblessed tool (a shell
    ## edge is `ndpUnblessed` and stays so), a CHILD draws the randomness, and
    ## the child's own CLI spec vouches for it. Before per-image attribution
    ## this capture cost the action its cache entry and there was nowhere to
    ## put the statement that would have saved it except on the shell, where
    ## it would have covered every other program the script ran.
    let scenario = setupScenario("blessed-child")
    defer: removeDir(scenario.root)
    writeRmdf(scenario.rmdfPath, observingProfileRecords() & @[
      fileRead(scenario.sourcePath),
      execRecord(1001, scenario.image(BlessedImage)),
      entropyReadFrom(1001)])

    let act = scenarioAction(scenario)
    let run = runBuild(graph([act]),
      defaultBuildEngineConfig(scenario.cacheRoot))
    check run.results[0].status == asSucceeded
    check scenario.published(act)

  test "spawn-only blessed child publishes without blessing its parent":
    let scenario = setupScenario("spawn-blessed")
    defer: removeDir(scenario.root)
    writeRmdf(scenario.rmdfPath, observingProfileRecords() & @[
      fileRead(scenario.sourcePath),
      execRecord(909, scenario.image(UnblessedImage)),
      spawnRecord(909, 1001, scenario.image(BlessedImage)),
      entropyReadFrom(1001)])
    let act = scenarioAction(scenario)
    let run = runBuild(graph([act]), defaultBuildEngineConfig(scenario.cacheRoot))
    check run.results[0].status == asSucceeded
    check scenario.published(act)

  test "spawn attribution never blesses the parent or an unblessed child":
    for drawFromParent in [false, true]:
      let scenario = setupScenario("spawn-unblessed")
      defer: removeDir(scenario.root)
      writeRmdf(scenario.rmdfPath, observingProfileRecords() & @[
        fileRead(scenario.sourcePath),
        execRecord(909, scenario.image(
          if drawFromParent: UnblessedImage else: BlessedImage)),
        spawnRecord(909, 1001, scenario.image(
          if drawFromParent: BlessedImage else: UnblessedImage)),
        entropyReadFrom(if drawFromParent: 909'u64 else: 1001'u64)])
      let act = scenarioAction(scenario)
      let run = runBuild(graph([act]), defaultBuildEngineConfig(scenario.cacheRoot))
      check run.results[0].status == asSucceeded
      check not scenario.published(act)

  test "failed, unresolved, fork-only and zero-child spawns cannot excuse entropy":
    for mode in 0..3:
      let scenario = setupScenario("spawn-invalid-" & $mode)
      defer: removeDir(scenario.root)
      let record = case mode
        of 0: spawnRecord(909, 1001, scenario.image(BlessedImage), 2)
        of 1: spawnRecord(909, 1001, BlessedImage)
        of 2: spawnRecord(909, 1001, "")
        else: spawnRecord(909, 0, scenario.image(BlessedImage))
      writeRmdf(scenario.rmdfPath, observingProfileRecords() & @[
        fileRead(scenario.sourcePath), record, entropyReadFrom(record.childOsPid)])
      let act = scenarioAction(scenario)
      let run = runBuild(graph([act]), defaultBuildEngineConfig(scenario.cacheRoot))
      check run.results[0].status == asSucceeded
      check not scenario.published(act)

  test "exec after spawn changes only subsequent attribution and failed exec preserves it":
    for failed in [false, true]:
      let scenario = setupScenario("spawn-exec-" & $failed)
      defer: removeDir(scenario.root)
      writeRmdf(scenario.rmdfPath, observingProfileRecords() & @[
        fileRead(scenario.sourcePath),
        spawnRecord(909, 1001, scenario.image(BlessedImage)),
        execRecord(1001, scenario.image(UnblessedImage), failed),
        entropyReadFrom(1001)])
      let act = scenarioAction(scenario)
      let run = runBuild(graph([act]), defaultBuildEngineConfig(scenario.cacheRoot))
      check run.results[0].status == asSucceeded
      check scenario.published(act) == failed

  test "spawn metadata attributes a child even when parent PID sorts later":
    let scenario = setupScenario("spawn-parent-later")
    defer: removeDir(scenario.root)
    writeRmdf(scenario.rmdfPath, observingProfileRecords() & @[
      fileRead(scenario.sourcePath),
      spawnRecord(9009, 1001, scenario.image(BlessedImage)),
      entropyReadFrom(1001)])
    let act = scenarioAction(scenario)
    let run = runBuild(graph([act]), defaultBuildEngineConfig(scenario.cacheRoot))
    check run.results[0].status == asSucceeded
    check scenario.published(act)

  test "conflicting spawn images fail closed unless an exec identifies the emitter":
    for explicitExec in [false, true]:
      let scenario = setupScenario("spawn-conflicting-" & $explicitExec)
      defer: removeDir(scenario.root)
      var records = observingProfileRecords() & @[
        fileRead(scenario.sourcePath),
        spawnRecord(909, 1001, scenario.image(BlessedImage)),
        spawnRecord(909, 1001, scenario.image(UnblessedImage))]
      if explicitExec: records.add execRecord(1001, scenario.image(BlessedImage))
      records.add entropyReadFrom(1001)
      writeRmdf(scenario.rmdfPath, records)
      let act = scenarioAction(scenario)
      let run = runBuild(graph([act]), defaultBuildEngineConfig(scenario.cacheRoot))
      check run.results[0].status == asSucceeded
      check scenario.published(act) == explicitExec

  test "a future blessed exec cannot excuse an earlier unblessed draw":
    let scenario = setupScenario("spawn-future-exec")
    defer: removeDir(scenario.root)
    writeRmdf(scenario.rmdfPath, observingProfileRecords() & @[
      fileRead(scenario.sourcePath),
      spawnRecord(909, 1001, scenario.image(UnblessedImage)),
      entropyReadFrom(1001),
      execRecord(1001, scenario.image(BlessedImage)),
      entropyReadFrom(1001)])
    let act = scenarioAction(scenario)
    let run = runBuild(graph([act]), defaultBuildEngineConfig(scenario.cacheRoot))
    check run.results[0].status == asSucceeded
    check not scenario.published(act)

  test "hosted and depfile folds agree on initial spawn images and later execs":
    let scenario = setupScenario("spawn-hosted-parity")
    defer: removeDir(scenario.root)
    writeRmdf(scenario.rmdfPath, observingProfileRecords() & @[
      fileRead(scenario.sourcePath),
      spawnRecord(9009, 1001, scenario.image(UnblessedImage)),
      entropyReadFrom(1001),
      execRecord(1001, scenario.image(BlessedImage)),
      entropyReadFrom(1001)])
    var hosted, disk: PathSetEvidence
    var hostedSeen, diskSeen: EvidenceSeenSets
    let capture = readMonitorDepFile(scenario.rmdfPath)
    check foldMonitorRecordsEvidence(capture.records, scenario.workRoot,
      hosted, hostedSeen) == mesComplete
    check foldMonitorDepFileEvidence(scenario.rmdfPath, scenario.workRoot,
      disk, diskSeen) == mesComplete
    check hosted.entropyObservations.len == 2
    check disk.entropyObservations.len == 2
    if hosted.entropyObservations.len == 2 and disk.entropyObservations.len == 2:
      check hosted.entropyObservations[0].image == scenario.image(UnblessedImage)
      check hosted.entropyObservations[1].image == scenario.image(BlessedImage)
      check disk.entropyObservations[0].image == hosted.entropyObservations[0].image
      check disk.entropyObservations[1].image == hosted.entropyObservations[1].image

  test "ONE unblessed emitter in the same capture withholds the entry":
    ## THE ACCEPTANCE CASE. Both records are `getrandom`, both unattributed by
    ## caller origin, both in a process of their own; the ONLY difference is
    ## which image the pid resolves to. The blessed one is excused in this
    ## very run — the test above proves that is not vacuous — and the action
    ## still does not publish, because a cache entry is a promise about the
    ## whole action's output and `uuidgen`'s bytes are somebody's product.
    let scenario = setupScenario("mixed")
    defer: removeDir(scenario.root)
    writeRmdf(scenario.rmdfPath, observingProfileRecords() & @[
      fileRead(scenario.sourcePath),
      execRecord(1001, scenario.image(BlessedImage)),
      entropyReadFrom(1001),
      execRecord(1002, scenario.image(UnblessedImage)),
      entropyReadFrom(1002)])

    let act = scenarioAction(scenario)
    let run = runBuild(graph([act]),
      defaultBuildEngineConfig(scenario.cacheRoot))
    check run.results[0].status == asSucceeded
    check not scenario.published(act)

  test "an unblessed emitter alone withholds it too":
    ## The same capture without the blessed record, so the case above cannot
    ## be passing because the blessed one was simply ignored.
    let scenario = setupScenario("unblessed-child")
    defer: removeDir(scenario.root)
    writeRmdf(scenario.rmdfPath, observingProfileRecords() & @[
      fileRead(scenario.sourcePath),
      execRecord(1002, scenario.image(UnblessedImage)),
      entropyReadFrom(1002)])

    let act = scenarioAction(scenario)
    let run = runBuild(graph([act]),
      defaultBuildEngineConfig(scenario.cacheRoot))
    check not scenario.published(act)

  test "a record no exec record accounts for withholds it":
    ## FAIL CLOSED ON AN UNKNOWN EMITTER. This is not a corner case: the
    ## action's own root process has no `mrProcessExec` record at all, because
    ## io-mon's `execve` hook runs in the process being replaced and the
    ## launcher's exec of the root image precedes the shim constructor. An
    ## unattributable read must keep its full consequence, or the mechanism
    ## would hand out blessings by default to exactly the process most likely
    ## to be the tool itself.
    let scenario = setupScenario("unattributed")
    defer: removeDir(scenario.root)
    writeRmdf(scenario.rmdfPath, observingProfileRecords() & @[
      fileRead(scenario.sourcePath),
      entropyReadFrom(1001)])

    let act = scenarioAction(scenario)
    let run = runBuild(graph([act]),
      defaultBuildEngineConfig(scenario.cacheRoot))
    check not scenario.published(act)

  test "a FAILED exec does not lend its image to the pid":
    ## io-mon emits a follow-up `mrProcessExec` with `execstatus=failed` when
    ## the syscall returned — bash's platform probes alone fire a dozen per
    ## `configure`. Those bytes never ran, so the pid is still running
    ## whatever it was running, and treating the attempt as an attribution
    ## would let any process borrow a blessed name by trying to exec it.
    let scenario = setupScenario("failed-exec")
    defer: removeDir(scenario.root)
    writeRmdf(scenario.rmdfPath, observingProfileRecords() & @[
      fileRead(scenario.sourcePath),
      execRecord(1001, scenario.image(BlessedImage), failed = true),
      entropyReadFrom(1001)])

    let act = scenarioAction(scenario)
    let run = runBuild(graph([act]),
      defaultBuildEngineConfig(scenario.cacheRoot))
    check not scenario.published(act)

  test "a failed exec ATTEMPT is retracted by its failure marker":
    ## The real two-record shape (see `failedExecAttempt`). The pid runs an
    ## unblessed image, tries to exec a blessed one, the call fails, and the
    ## old image draws. The attempt record alone looks like a successful exec,
    ## so a fold that binds it and merely skips the marker grades the draw as
    ## the blessed tool's and publishes. Recorded as reprobuild-pm
    ## `issues/2026-11-18-a-failed-exec-attempt-lends-its-image-to-the-pid.md`.
    for priorImage in [false, true]:
      let scenario = setupScenario("failed-attempt-" & $priorImage)
      defer: removeDir(scenario.root)
      var records = observingProfileRecords() & @[fileRead(scenario.sourcePath)]
      if priorImage:
        records.add execRecord(1001, scenario.image(UnblessedImage))
      records.add failedExecAttempt(1001, scenario.image(BlessedImage))
      records.add entropyReadFrom(1001)
      writeRmdf(scenario.rmdfPath, records)

      let act = scenarioAction(scenario)
      let run = runBuild(graph([act]),
        defaultBuildEngineConfig(scenario.cacheRoot))
      check run.results[0].status == asSucceeded
      check not scenario.published(act)

  test "a failed exec attempt leaves the pid's earlier image in place":
    ## The other direction: the retraction must restore, not erase. A blessed
    ## image that tries an unblessed exec and fails is still the blessed
    ## image, whether it got that image from a spawn or from an earlier exec.
    for fromSpawn in [false, true]:
      let scenario = setupScenario("failed-attempt-keeps-" & $fromSpawn)
      defer: removeDir(scenario.root)
      var records = observingProfileRecords() & @[fileRead(scenario.sourcePath)]
      if fromSpawn:
        records.add spawnRecord(909, 1001, scenario.image(BlessedImage))
      else:
        records.add execRecord(1001, scenario.image(BlessedImage))
      records.add failedExecAttempt(1001, scenario.image(UnblessedImage))
      records.add entropyReadFrom(1001)
      writeRmdf(scenario.rmdfPath, records)

      let act = scenarioAction(scenario)
      let run = runBuild(graph([act]),
        defaultBuildEngineConfig(scenario.cacheRoot))
      check run.results[0].status == asSucceeded
      check scenario.published(act)

  test "a failure marker retracts only the attempt it answers":
    ## A marker names one call. It must not undo a SUCCESSFUL exec of the
    ## same path, and one thread's marker must not undo another thread's
    ## attempt.
    block laterSuccess:
      # fails once, then execs the same path for real: the pid IS that image.
      let scenario = setupScenario("failed-then-succeeded")
      defer: removeDir(scenario.root)
      writeRmdf(scenario.rmdfPath, observingProfileRecords() & @[
        fileRead(scenario.sourcePath),
        spawnRecord(909, 1001, scenario.image(BlessedImage))] &
        failedExecAttempt(1001, scenario.image(UnblessedImage)) & @[
        execRecord(1001, scenario.image(UnblessedImage)),
        entropyReadFrom(1001)])
      let act = scenarioAction(scenario)
      let run = runBuild(graph([act]),
        defaultBuildEngineConfig(scenario.cacheRoot))
      check not scenario.published(act)
    block otherThread:
      # thread 1002 fails to exec the blessed image; thread 1001's exec of
      # the unblessed one has no marker, so it stands.
      let scenario = setupScenario("failed-other-thread")
      defer: removeDir(scenario.root)
      var marker = execRecord(1001, scenario.image(UnblessedImage),
        failed = true)
      marker.threadId = 1002
      writeRmdf(scenario.rmdfPath, observingProfileRecords() & @[
        fileRead(scenario.sourcePath),
        spawnRecord(909, 1001, scenario.image(BlessedImage)),
        execRecord(1001, scenario.image(UnblessedImage)),
        marker,
        entropyReadFrom(1001)])
      let act = scenarioAction(scenario)
      let run = runBuild(graph([act]),
        defaultBuildEngineConfig(scenario.cacheRoot))
      check not scenario.published(act)

  test "a failed attempt is retracted when another attempt sorts before its marker":
    ## The canonical order is (process, thread, sequence) and the sequence
    ## restarts in each image of a pid, so a marker is not always the next
    ## exec record after its attempt. Both attempts here failed; neither may
    ## bind, whichever marker comes first. Then the marker for a DIFFERENT
    ## path: it answers nothing and the attempt stands as an exec.
    for markersSwapped in [false, true]:
      let scenario = setupScenario("failed-interleaved-" & $markersSwapped)
      defer: removeDir(scenario.root)
      let blessed = failedExecAttempt(1001, scenario.image(BlessedImage))
      let other = failedExecAttempt(1001, scenario.image("git"))
      var records = observingProfileRecords() & @[
        fileRead(scenario.sourcePath), blessed[0], other[0]]
      if markersSwapped: records.add @[other[1], blessed[1]]
      else: records.add @[blessed[1], other[1]]
      records.add entropyReadFrom(1001)
      writeRmdf(scenario.rmdfPath, records)
      var evidence: PathSetEvidence
      var seen: EvidenceSeenSets
      discard foldMonitorDepFileEvidence(scenario.rmdfPath, scenario.workRoot,
        evidence, seen)
      check evidence.entropyObservations.len == 1
      if evidence.entropyObservations.len == 1:
        check evidence.entropyObservations[0].image == ""
    block markerForAnotherPath:
      let scenario = setupScenario("failed-marker-other-path")
      defer: removeDir(scenario.root)
      writeRmdf(scenario.rmdfPath, observingProfileRecords() & @[
        fileRead(scenario.sourcePath),
        spawnRecord(909, 1001, scenario.image(BlessedImage)),
        execRecord(1001, scenario.image(UnblessedImage)),
        execRecord(1001, scenario.image("git"), failed = true),
        entropyReadFrom(1001)])
      let act = scenarioAction(scenario)
      let run = runBuild(graph([act]),
        defaultBuildEngineConfig(scenario.cacheRoot))
      check not scenario.published(act)

  test "one capture's failed attempts do not retract the next capture's execs":
    ## `collectEvidence` folds several captures through ONE `EvidenceSeenSets`.
    ## The retractions are named by position in a capture, so stale ones
    ## would silently un-bind whatever exec sits at that position next time.
    let scenario = setupScenario("failed-attempt-two-captures")
    defer: removeDir(scenario.root)
    var seen: EvidenceSeenSets
    var first, second: PathSetEvidence
    discard foldMonitorRecordsEvidence(observingProfileRecords() &
      failedExecAttempt(1001, scenario.image(BlessedImage)) &
      @[entropyReadFrom(1001)], scenario.workRoot, first, seen)
    discard foldMonitorRecordsEvidence(observingProfileRecords() & @[
      execRecord(1001, scenario.image(UnblessedImage)),
      entropyReadFrom(1001)], scenario.workRoot, second, seen)
    check first.entropyObservations.len == 1
    check second.entropyObservations.len == 1
    if first.entropyObservations.len == 1 and second.entropyObservations.len == 1:
      check first.entropyObservations[0].image == ""
      check second.entropyObservations[0].image == scenario.image(UnblessedImage)

  test "hosted and depfile folds agree on a failed exec attempt":
    let scenario = setupScenario("failed-attempt-hosted-parity")
    defer: removeDir(scenario.root)
    let records = observingProfileRecords() & @[
      fileRead(scenario.sourcePath),
      execRecord(1001, scenario.image(UnblessedImage))] &
      failedExecAttempt(1001, scenario.image(BlessedImage)) & @[
      entropyReadFrom(1001)]
    writeRmdf(scenario.rmdfPath, records)
    var hosted, disk: PathSetEvidence
    var hostedSeen, diskSeen: EvidenceSeenSets
    discard foldMonitorRecordsEvidence(records, scenario.workRoot,
      hosted, hostedSeen)
    discard foldMonitorDepFileEvidence(scenario.rmdfPath, scenario.workRoot,
      disk, diskSeen)
    check hosted.entropyObservations.len == 1
    check disk.entropyObservations.len == 1
    if hosted.entropyObservations.len == 1 and disk.entropyObservations.len == 1:
      check hosted.entropyObservations[0].image == scenario.image(UnblessedImage)
      check disk.entropyObservations[0].image == scenario.image(UnblessedImage)

  test "a RELATIVE exec path does not lend its image to the pid":
    ## `execvp`/`execlp` record the unresolved name the caller passed, because
    ## glibc does the PATH walk internally where no interposer can see it. The
    ## fold refuses to manufacture a path from it for the read set; it must
    ## refuse to attribute from it too, or `PATH=. exec mktemp` would be a way
    ## to claim a blessing.
    let scenario = setupScenario("relative-exec")
    defer: removeDir(scenario.root)
    writeRmdf(scenario.rmdfPath, observingProfileRecords() & @[
      fileRead(scenario.sourcePath),
      execRecord(1001, BlessedImage),
      entropyReadFrom(1001)])

    let act = scenarioAction(scenario)
    let run = runBuild(graph([act]),
      defaultBuildEngineConfig(scenario.cacheRoot))
    check not scenario.published(act)

  test "the LAST exec before the read is the one that counts":
    ## A pid can exec more than once (the Nix gcc/rustc bash-wrapper shape
    ## re-execs the same pid). The image that matters is the one the process
    ## was running WHEN IT DREW, so a pid that was `mktemp` and is now
    ## `uuidgen` must be graded as `uuidgen`. An implementation that kept the
    ## first exec, or that resolved in a pass over the whole capture without
    ## regard to order, would grade this backwards and publish.
    let scenario = setupScenario("re-exec")
    defer: removeDir(scenario.root)
    writeRmdf(scenario.rmdfPath, observingProfileRecords() & @[
      fileRead(scenario.sourcePath),
      execRecord(1001, scenario.image(BlessedImage)),
      execRecord(1001, scenario.image(UnblessedImage)),
      entropyReadFrom(1001)])

    let act = scenarioAction(scenario)
    let run = runBuild(graph([act]),
      defaultBuildEngineConfig(scenario.cacheRoot))
    check not scenario.published(act)

  test "two records alike but for the emitter are BOTH kept":
    ## `addEntropyObservation` dedupes, and the dedup key has to include the
    ## image. `mktemp`'s record and `uuidgen`'s are identical in `source` and
    ## in `origin`, so a two-component key collapses them into one and the
    ## action is graded by whichever process happened to run first — which is
    ## a coin toss, and half the time a false publish.
    let scenario = setupScenario("dedup")
    defer: removeDir(scenario.root)
    writeRmdf(scenario.rmdfPath, observingProfileRecords() & @[
      fileRead(scenario.sourcePath),
      execRecord(1001, scenario.image(BlessedImage)),
      entropyReadFrom(1001),
      execRecord(1002, scenario.image(UnblessedImage)),
      entropyReadFrom(1002)])

    let act = scenarioAction(scenario)
    let run = runBuild(graph([act]),
      defaultBuildEngineConfig(scenario.cacheRoot))
    var images: seq[string] = @[]
    for observation in run.results[0].evidence.entropyObservations:
      check observation.source == "getrandom"
      images.add observation.image
    check images.len == 2
    check scenario.image(BlessedImage) in images
    check scenario.image(UnblessedImage) in images

  test "the action-level blessing still covers the whole tree":
    ## `nim`'s shape, unchanged. A blessed tool's blessing is a claim about
    ## everything under it — gcc and ld included — so a record from a child
    ## image nobody listed must NOT start blocking a `nim c` edge. Reading the
    ## per-image table first would have done exactly that.
    let scenario = setupScenario("action-blessed")
    defer: removeDir(scenario.root)
    writeRmdf(scenario.rmdfPath, observingProfileRecords() & @[
      fileRead(scenario.sourcePath),
      execRecord(1002, scenario.image(UnblessedImage)),
      entropyReadFrom(1002)])

    let act = scenarioAction(scenario, ndpEntropyBlessed,
      "the tool's randomness names scratch files it throws away")
    let run = runBuild(graph([act]),
      defaultBuildEngineConfig(scenario.cacheRoot))
    check scenario.published(act)

  test "the reason names the blocking emitter and the excused one":
    ## A permanent cache miss that says nothing reads as a caching bug. This
    ## one has to say more than the pre-attribution diagnostic did: WHICH tool
    ## is unaccounted for, so the reader knows whose spec to go and read, and
    ## that another record in the same capture WAS excused, so "entropy blocks
    ## caching" is not the lesson taken away.
    let scenario = setupScenario("diag")
    defer: removeDir(scenario.root)
    writeRmdf(scenario.rmdfPath, observingProfileRecords() & @[
      fileRead(scenario.sourcePath),
      execRecord(1001, scenario.image(BlessedImage)),
      entropyReadFrom(1001),
      execRecord(1002, scenario.image(UnblessedImage)),
      entropyReadFrom(1002)])

    let act = scenarioAction(scenario)
    let run = runBuild(graph([act]),
      defaultBuildEngineConfig(scenario.cacheRoot))
    var reported = false
    for diagnostic in run.results[0].evidence.diagnostics:
      if "publish skipped" in diagnostic and UnblessedImage in diagnostic and
          BlessedImage in diagnostic and "excused" in diagnostic:
        reported = true
    check reported

  test "an all-blessed capture says so, and says the waiver is per-image":
    ## The other half of the diagnostic. An action that publishes DESPITE
    ## entropy having been observed is the surprising outcome, and the record
    ## of why has to survive in the evidence — otherwise the next person to
    ## read a gate's diagnostics sees a blessed-looking result with no
    ## statement of who blessed it.
    let scenario = setupScenario("diag-ok")
    defer: removeDir(scenario.root)
    writeRmdf(scenario.rmdfPath, observingProfileRecords() & @[
      fileRead(scenario.sourcePath),
      execRecord(1001, scenario.image(BlessedImage)),
      entropyReadFrom(1001)])

    let act = scenarioAction(scenario)
    let run = runBuild(graph([act]),
      defaultBuildEngineConfig(scenario.cacheRoot))
    var reported = false
    for diagnostic in run.results[0].evidence.diagnostics:
      if "attributed by its own pid" in diagnostic and
          BlessedImage in diagnostic and "per-image" in diagnostic:
        reported = true
    check reported

  test "an action-scoped image blessing excuses that image in that action only":
    ## Dev-Env-Warm-Entry.md §4. `nix` is blessed on the dev-env introspection
    ## edge, and only there. Three things are checked on one image name, so
    ## the scoped blessing cannot pass by accident:
    ##   * the action that names the image publishes;
    ##   * an otherwise identical action that does not name it stays
    ##     unpublished, so the image is not blessed globally;
    ##   * the scoped action with a SECOND, unnamed emitter stays unpublished,
    ##     so the scope is per image, not a waiver for the whole tree.
    let scoped = @[EntropyBlessedTool(image: UnblessedImage,
      spec: "test", justification: "names a scratch directory it deletes")]

    block:
      let scenario = setupScenario("scoped-publishes")
      defer: removeDir(scenario.root)
      writeRmdf(scenario.rmdfPath, observingProfileRecords() & @[
        fileRead(scenario.sourcePath),
        execRecord(1002, scenario.image(UnblessedImage)),
        entropyReadFrom(1002)])
      var act = scenarioAction(scenario)
      act.entropyBlessedImages = scoped
      discard runBuild(graph([act]),
        defaultBuildEngineConfig(scenario.cacheRoot))
      check scenario.published(act)

    block:
      let scenario = setupScenario("scoped-not-global")
      defer: removeDir(scenario.root)
      writeRmdf(scenario.rmdfPath, observingProfileRecords() & @[
        fileRead(scenario.sourcePath),
        execRecord(1002, scenario.image(UnblessedImage)),
        entropyReadFrom(1002)])
      let act = scenarioAction(scenario)
      discard runBuild(graph([act]),
        defaultBuildEngineConfig(scenario.cacheRoot))
      check not scenario.published(act)

    block:
      let scenario = setupScenario("scoped-other-emitter")
      defer: removeDir(scenario.root)
      writeRmdf(scenario.rmdfPath, observingProfileRecords() & @[
        fileRead(scenario.sourcePath),
        execRecord(1002, scenario.image(UnblessedImage)),
        entropyReadFrom(1002),
        execRecord(1003, scenario.image("otherrand")),
        entropyReadFrom(1003)])
      var act = scenarioAction(scenario)
      act.entropyBlessedImages = scoped
      discard runBuild(graph([act]),
        defaultBuildEngineConfig(scenario.cacheRoot))
      check not scenario.published(act)
