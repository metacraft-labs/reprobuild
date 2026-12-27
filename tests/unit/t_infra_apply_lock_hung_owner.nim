## `repro infra apply` — cross-process recovery from a HUNG lock owner.
##
## The library-local suite in
## ``libs/repro_infra/tests/t_smoke_repro_infra.nim`` pins the reclaim
## POLICY against synthetic lock records. This gate pins the same
## behaviour against a REAL second process: it starts a child that takes
## the apply lock for a temporary state directory and then either hangs
## (never beats) or keeps working (beats on a slow cycle), and asserts
## what an operator running `repro infra apply` on the same host would
## see.
##
## Why this matters: dead-owner reclaim alone leaves the host wedged.
## The wedges seen in practice had owners that were alive but stuck — a
## long-running apply on a Windows host held the lock for four hours
## having consumed roughly seven seconds of CPU in total. `kill(pid, 0)`
## reports such a process ALIVE, so a liveness-only rule refuses every
## subsequent apply forever and the host silently stops converging.
##
## The safety property this gate exists to protect is the opposite one:
## a lock whose owner is STILL MAKING PROGRESS must never be reclaimed,
## because two concurrent applies would both mutate system state. The
## "beats on a slow cycle" case is the load-bearing test — the owner's
## heartbeat is deliberately allowed to go stale between beats, and the
## acquirer must still refuse because it observes a beat land while it
## is watching.
##
## The second suite pins the other half of `--force-unlock`: taking the
## lock does not stop its previous owner, so the lock FENCES it. An apply
## whose process took the state directory's lock, and finds that the
## record no longer names it, stops before its next write to the state
## directory, raises `EApplyLockTakenOver` (an `EInfra`, which the CLI
## reports and exits 1 on) and names the apply that holds the lock now. Its
## release leaves that apply's lock in place. Apply A runs in this process
## under a lock it took; apply B is this binary re-executed as a TAKER: it
## takes the lock as `--force-unlock` does, runs its own apply to completion
## on the same state directory, and then releases the lock or keeps holding
## it. B starts at the point under test: after A's plan is written, between
## A's generation envelope and its `current` pointer, after `current` has
## moved (A's last check then reports it), and before A began at all,
## after A's caller took the lock.
## Controls: A with nobody taking over commits as before, and an apply whose
## caller never took the lock (library code) is not fenced at all. Each
## expectation is labelled (`verify`), so a failing run shows WHICH one
## failed. The takeover cases skip as root: there the host-wide apply lock A
## holds would make B wait, which is the other lock's business.
##
## No mocks: a real child process, real pids, a real kill.

import std/[algorithm, os, osproc, strutils, tempfiles, times, unittest]

import repro_core/process_privilege
import repro_infra
import repro_test_support/reasoned_skip

const
  HolderDirEnv = "REPRO_TEST_APPLY_LOCK_HOLDER_DIR"
  HolderBeatEnv = "REPRO_TEST_APPLY_LOCK_HOLDER_BEAT_MS"
  TakerDirEnv = "REPRO_TEST_APPLY_LOCK_TAKER_DIR"
  TakerHoldEnv = "REPRO_TEST_APPLY_LOCK_TAKER_HOLD"

proc unprivilegedApplyOptions(stateDir: string): ApplyOptions =
  ## An apply of the empty profile that needs no privilege: nothing to
  ## dispatch, so it plans, writes its plan and commits a generation.
  result.stateDir = stateDir
  result.hostIdentity = "takeover-test-host"
  result.reproExe = "/usr/bin/false"  # never spawned: no operation to run
  result.elevationMode = emNoElevate
  result.noPreview = true

# ---------------------------------------------------------------------------
# Child mode. Re-executing THIS binary with `HolderDirEnv` set turns it
# into the lock holder, so the gate needs no external helper program and
# works identically on every platform. This block must stay ahead of the
# suites below — the child must never run them.
# ---------------------------------------------------------------------------

block childMode:
  let holderDir = getEnv(HolderDirEnv)
  if holderDir.len == 0:
    break childMode
  var policy = defaultApplyLockPolicy()
  policy.reclaimConfirmMs = 0
  if not acquireApplyLock(holderDir, policy):
    quit(97)
  var beatMs = 0
  try: beatMs = parseInt(getEnv(HolderBeatEnv, "0"))
  except ValueError: beatMs = 0
  while true:
    if beatMs > 0:
      sleep(beatMs)
      refreshApplyLock(holderDir)
    else:
      # A hung apply: alive, holding the lock, making no progress.
      sleep(25)

# Taker mode, apply B: take the lock as `--force-unlock` does, run an apply
# to completion, then release the lock, or keep it while beating when
# `TakerHoldEnv` is "1". Exit 97: the lock was not taken; 96: the apply
# failed.
block takerMode:
  let takerDir = getEnv(TakerDirEnv)
  if takerDir.len == 0:
    break takerMode
  var policy = defaultApplyLockPolicy()
  policy.reclaimConfirmMs = 0
  policy.forceUnlock = true
  if not tryAcquireApplyLock(takerDir, policy).acquired:
    quit(97)
  try:
    discard runInfraApply("", unprivilegedApplyOptions(takerDir))
  except CatchableError as e:
    stderr.writeLine("taker: its apply failed: " & e.msg)
    quit(96)
  if getEnv(TakerHoldEnv) == "1":
    while true:
      sleep(25)
      refreshApplyLock(takerDir)
  releaseApplyLock(takerDir)
  quit(0)

proc startHolder(stateDir: string; beatMs: int): Process =
  ## Start the lock holder as a child process. The environment is set on
  ## this process only for the duration of the spawn so the child
  ## inherits it and later children do not.
  putEnv(HolderDirEnv, stateDir)
  putEnv(HolderBeatEnv, $beatMs)
  try:
    result = startProcess(getAppFilename(), args = [], options = {})
  finally:
    delEnv(HolderDirEnv)
    delEnv(HolderBeatEnv)

proc waitForOwner(stateDir: string; pid: int; timeoutMs = 10_000): bool =
  var waited = 0
  while waited < timeoutMs:
    if applyLockOwner(stateDir) == pid:
      return true
    sleep(25)
    waited += 25
  false

proc waitUntilHeartbeatOlderThan(stateDir: string; seconds: int64;
                                 timeoutMs = 10_000): bool =
  ## Block until the holder's recorded heartbeat is more than `seconds`
  ## old, so the caller's acquire attempt starts from a provably stale
  ## reading rather than a lucky one.
  var waited = 0
  while waited < timeoutMs:
    let rec = readApplyLockRecord(stateDir)
    if rec.present and rec.heartbeatAt > 0 and
       getTime().toUnix() - rec.heartbeatAt > seconds:
      return true
    sleep(25)
    waited += 25
  false

proc stopHolder(p: Process) =
  ## SIGKILL-equivalent: the holder never gets to release the lock, which
  ## is exactly the dead-owner shape we want left behind. `waitForExit`
  ## reaps the child so its pid stops reading as alive.
  try: kill(p)
  except OSError: discard
  discard waitForExit(p)
  close(p)

suite "repro infra apply: a hung lock owner does not wedge the host":

  setup:
    let sd = createTempDir("repro-hungowner-", "")
    ensureSystemStateDir(sd)

  teardown:
    removeDir(sd)

  test "a live owner that has stopped making progress is reclaimed":
    let holder = startHolder(sd, beatMs = 0)
    defer: stopHolder(holder)
    let holderPid = processID(holder)
    check waitForOwner(sd, holderPid)
    check processAlive(holderPid)
    # The owner is ALIVE, so dead-owner reclaim cannot help here.
    check not acquireApplyLock(sd, ApplyLockPolicy(
      heartbeatStaleSeconds: 3600, maxAgeSeconds: 0, reclaimConfirmMs: 0))
    # Once its heartbeat is older than the configured window it is hung.
    check waitUntilHeartbeatOlderThan(sd, 1)
    let acq = tryAcquireApplyLock(sd, ApplyLockPolicy(
      heartbeatStaleSeconds: 1, maxAgeSeconds: 0, reclaimConfirmMs: 400))
    check acq.acquired
    check acq.reclaim == alrStaleHeartbeat
    check acq.previousOwner == holderPid
    check applyLockOwner(sd) == getCurrentProcessId()
    # We took the lock; we did NOT kill the owner. The operator is told
    # which pid to check on via the recorded `reclaimed-from`.
    check readApplyLockRecord(sd).reclaimedFrom == holderPid
    check processAlive(holderPid)

  test "an owner that beats while we watch keeps the lock":
    # The holder beats on a cycle LONGER than the stale window, so its
    # heartbeat goes stale between beats. A naive "stale ⇒ reclaim" rule
    # would steal the lock from a perfectly healthy apply. The second
    # observation is what prevents that.
    #
    # The cycle has to be long enough for "stale" to be reachable at all.
    # The heartbeat is a whole-second timestamp and the rule is strict
    # (`now - heartbeatAt > 1`), so a beat at wall time B reads stale only
    # from `floor(B) + 2` on: between 1 and 2 seconds after the beat,
    # depending on where in its second B fell. A 1.5 s cycle leaves a stale
    # window of `frac(B) mod 0.5` seconds, which is ZERO for a holder whose
    # beats land near a whole or half second; a run that started there
    # timed out in `waitUntilHeartbeatOlderThan` without ever seeing a
    # stale reading. A 3 s cycle leaves at least one stale second per beat.
    const beatMs = 3000
    let holder = startHolder(sd, beatMs = beatMs)
    defer: stopHolder(holder)
    let holderPid = processID(holder)
    check waitForOwner(sd, holderPid)
    let policy = ApplyLockPolicy(
      heartbeatStaleSeconds: 1, maxAgeSeconds: 0,
      # A stale reading means more than one second since the last beat,
      # so the next one is due within `beatMs - 1000`; the confirmation
      # window covers that with a further two seconds to spare.
      reclaimConfirmMs: beatMs + 2000)
    # The case is about what the acquirer does with a STALE reading, so
    # that is the precondition, and it is the acquirer's own reading that
    # counts: a beat landing between our observation and its read would
    # hand it a fresh heartbeat, which it refuses without watching. Such
    # an attempt proves nothing and is repeated rather than judged.
    var before: ApplyLockRecord
    var acq: ApplyLockAcquisition
    for attempt in 1 .. 3:
      check waitUntilHeartbeatOlderThan(sd, 1)
      before = readApplyLockRecord(sd)
      acq = tryAcquireApplyLock(sd, policy)
      if acq.acquired or acq.sinceHeartbeatSeconds > 1:
        break
      checkpoint("attempt " & $attempt & " read a fresh heartbeat (" &
        $acq.sinceHeartbeatSeconds & "s); retrying")
    check acq.sinceHeartbeatSeconds > 1
    check not acq.acquired
    check applyLockOwner(sd) == holderPid
    # It really did beat during the window — the refusal was earned.
    check readApplyLockRecord(sd).beats > before.beats

  test "a long phase is not reclaimed while its units of work keep landing":
    # THE safety property. The holder simulates a long phase made of
    # units of work: it beats once per unit, on a cycle comparable to
    # the staleness window, and keeps going for many times that window.
    # Every acquire attempt across the whole phase must be refused —
    # "long" must never be mistaken for "stuck".
    let holder = startHolder(sd, beatMs = 700)
    defer: stopHolder(holder)
    let holderPid = processID(holder)
    check waitForOwner(sd, holderPid)
    let policy = ApplyLockPolicy(
      heartbeatStaleSeconds: 1, maxAgeSeconds: 0, reclaimConfirmMs: 1500)
    let started = getTime()
    var attempts = 0
    while getTime() - started < initDuration(seconds = 6):
      check not acquireApplyLock(sd, policy)
      inc attempts
    # The phase ran for six times the staleness window and was probed
    # repeatedly throughout.
    check attempts >= 3
    check applyLockOwner(sd) == holderPid
    check readApplyLockRecord(sd).beats > 0

  test "the escape hatch takes the lock from a healthy, beating owner":
    let holder = startHolder(sd, beatMs = 100)
    defer: stopHolder(holder)
    let holderPid = processID(holder)
    check waitForOwner(sd, holderPid)
    # Nothing automatic gets past a beating owner.
    check not acquireApplyLock(sd, ApplyLockPolicy(
      heartbeatStaleSeconds: 1, maxAgeSeconds: 0, reclaimConfirmMs: 1500))
    var forced = defaultApplyLockPolicy()
    forced.forceUnlock = true
    let acq = tryAcquireApplyLock(sd, forced)
    check acq.acquired
    check acq.reclaim == alrForced
    check acq.previousOwner == holderPid

  test "a lock left behind by a killed owner is still reclaimed as dead":
    # The Phase-1 behaviour must keep working: no heartbeat reasoning is
    # needed once the owner is genuinely gone.
    let holder = startHolder(sd, beatMs = 0)
    let holderPid = processID(holder)
    check waitForOwner(sd, holderPid)
    stopHolder(holder)
    check not processAlive(holderPid)
    check fileExists(applyLockPath(sd))
    let acq = tryAcquireApplyLock(sd, ApplyLockPolicy(
      heartbeatStaleSeconds: 3600, maxAgeSeconds: 0, reclaimConfirmMs: 0))
    check acq.acquired
    check acq.reclaim == alrDeadOwner
    check acq.previousOwner == holderPid
    check applyLockOwner(sd) == getCurrentProcessId()

proc startTaker(stateDir: string; hold: bool): Process =
  ## Start apply B (taker mode) against `stateDir`.
  putEnv(TakerDirEnv, stateDir)
  putEnv(TakerHoldEnv, if hold: "1" else: "0")
  try:
    result = startProcess(getAppFilename(), args = [], options = {})
  finally:
    delEnv(TakerDirEnv)
    delEnv(TakerHoldEnv)

proc generationIds(stateDir: string): seq[string] =
  ## The generations the state directory records, sorted.
  if dirExists(generationsRoot(stateDir)):
    for kind, path in walkDir(generationsRoot(stateDir)):
      if kind == pcDir:
        result.add(lastPathPart(path))
  result.sort()

template verify(label: string; cond: bool) =
  ## ``check``, printing ``label`` first when it fails, so that a run can be
  ## told apart by WHICH expectation failed. ``cond`` is evaluated once.
  let holds = cond
  if not holds:
    echo "EXPECTATION FAILED: " & label
  check holds

suite "repro infra apply: an apply displaced by --force-unlock stops":

  setup:
    let sd = createTempDir("repro-takeover-", "")
    ensureSystemStateDir(sd)

  teardown:
    removeDir(sd)

  test "an apply whose lock was taken stops before writing again":
    if processIsPrivileged():
      skip("runs unprivileged: as root the host-wide apply lock apply A " &
        "holds would make apply B wait")
    else:
      check acquireApplyLock(sd)
      var takerCode = -1
      var bGeneration = ""
      var opts = unprivilegedApplyOptions(sd)
      opts.phases.beforePrivilegedSet = proc(planId: string) {.gcsafe.} =
        {.cast(gcsafe).}:
          let taker = startTaker(sd, hold = false)
          takerCode = waitForExit(taker)
          close(taker)
          bGeneration = readCurrentGenerationId(sd)
      var stopped = ""
      try:
        discard runInfraApply("", opts)
      except EApplyLockTakenOver as e:
        stopped = e.msg
      verify("c1: apply B ran to completion", takerCode == 0 and
        bGeneration.len > 0)
      verify("c1: apply A stops with the takeover",
        stopped.contains("this apply's lock was taken over"))
      verify("c1: apply A says no apply holds the lock now",
        stopped.contains("no apply holds it now"))
      verify("c1: current is apply B's generation",
        readCurrentGenerationId(sd) == bGeneration)
      verify("c1: the only generation is apply B's",
        generationIds(sd) == @[bGeneration])

  test "a displaced apply names the apply that holds the lock and leaves it":
    if processIsPrivileged():
      skip("runs unprivileged: as root the host-wide apply lock apply A " &
        "holds would make apply B wait")
    else:
      check acquireApplyLock(sd)
      var taker: Process
      var takerPid = 0
      var bGeneration = ""
      var opts = unprivilegedApplyOptions(sd)
      opts.phases.beforePrivilegedSet = proc(planId: string) {.gcsafe.} =
        {.cast(gcsafe).}:
          taker = startTaker(sd, hold = true)
          takerPid = processID(taker)
          # B holds the lock once it names B and B's apply has committed.
          var waited = 0
          while waited < 20_000 and (applyLockOwner(sd) != takerPid or
              readCurrentGenerationId(sd).len == 0):
            sleep(25)
            waited += 25
          bGeneration = readCurrentGenerationId(sd)
      defer:
        if takerPid > 0: stopHolder(taker)
      var stopped = ""
      var newOwner = -1
      try:
        discard runInfraApply("", opts)
      except EApplyLockTakenOver as e:
        stopped = e.msg
        newOwner = e.newOwner
      verify("c2: apply B holds the lock after its apply",
        takerPid > 0 and applyLockOwner(sd) == takerPid and
        bGeneration.len > 0)
      verify("c2: apply A stops with the takeover",
        stopped.contains("this apply's lock was taken over"))
      verify("c2: apply A names apply B as the holder",
        stopped.contains("pid " & $takerPid & " holds it now") and
        newOwner == takerPid)
      verify("c2: apply A wrote no generation",
        generationIds(sd) == @[bGeneration])
      # What the CLI does when apply A ends: it must not remove B's lock.
      verify("c2: apply A's release reports it owned nothing",
        not releaseApplyLockIfOwned(sd))
      verify("c2: apply A's release leaves apply B's lock",
        applyLockOwner(sd) == takerPid)

  test "a takeover just before the current pointer moves leaves it to B":
    if processIsPrivileged():
      skip("runs unprivileged: as root the host-wide apply lock apply A " &
        "holds would make apply B wait")
    else:
      check acquireApplyLock(sd)
      var takerCode = -1
      var bGeneration = ""
      var aGeneration = ""
      var opts = unprivilegedApplyOptions(sd)
      opts.phases.commitPoint = proc(point: string) {.gcsafe.} =
        {.cast(gcsafe).}:
          # A's envelope is durable here and `current` not moved yet.
          if point == "commit-envelope" and takerCode == -1:
            let taker = startTaker(sd, hold = false)
            takerCode = waitForExit(taker)
            close(taker)
            bGeneration = readCurrentGenerationId(sd)
      var stopped = ""
      try:
        aGeneration = runInfraApply("", opts).generationId
      except EApplyLockTakenOver as e:
        stopped = e.msg
      verify("c3: apply B ran to completion", takerCode == 0 and
        bGeneration.len > 0)
      verify("c3: apply A stops with the takeover",
        stopped.contains("this apply's lock was taken over"))
      verify("c3: current stays apply B's generation",
        readCurrentGenerationId(sd) == bGeneration)
      verify("c3: apply A returned no generation", aGeneration.len == 0)

  test "an apply whose lock was taken before it began stops at once":
    # The caller took the lock, then lost it before the apply started (the
    # CLI does work of its own in between, and the apply waits for the
    # host-wide lock). Whether the apply is fenced must not be read from
    # the lock record, which the takeover has rewritten.
    if processIsPrivileged():
      skip("runs unprivileged: as root the host-wide apply lock apply A " &
        "holds would make apply B wait")
    else:
      check acquireApplyLock(sd)
      let taker = startTaker(sd, hold = false)
      let takerCode = waitForExit(taker)
      close(taker)
      let bGeneration = readCurrentGenerationId(sd)
      var stopped = ""
      try:
        discard runInfraApply("", unprivilegedApplyOptions(sd))
      except EApplyLockTakenOver as e:
        stopped = e.msg
      verify("c6: apply B ran to completion", takerCode == 0 and
        bGeneration.len > 0)
      verify("c6: apply A stops with the takeover",
        stopped.contains("this apply's lock was taken over"))
      verify("c6: current is apply B's generation",
        readCurrentGenerationId(sd) == bGeneration and
        generationIds(sd) == @[bGeneration])

  test "a takeover after current moved is reported when the apply ends":
    if processIsPrivileged():
      skip("runs unprivileged: as root the host-wide apply lock apply A " &
        "holds would make apply B wait")
    else:
      check acquireApplyLock(sd)
      var takerCode = -1
      var aGeneration = ""
      var opts = unprivilegedApplyOptions(sd)
      opts.phases.commitPoint = proc(point: string) {.gcsafe.} =
        {.cast(gcsafe).}:
          # A's `current` has moved; only A's last check is still to come.
          if point == "commit-current" and takerCode == -1:
            let taker = startTaker(sd, hold = false)
            takerCode = waitForExit(taker)
            close(taker)
      var stopped = ""
      try:
        aGeneration = runInfraApply("", opts).generationId
      except EApplyLockTakenOver as e:
        stopped = e.msg
      verify("c7: apply B ran to completion", takerCode == 0)
      verify("c7: apply A reports the takeover after its commit",
        stopped.contains("this apply's lock was taken over"))
      verify("c7: apply A does not end as if it had committed",
        aGeneration.len == 0)

  test "an apply that keeps its lock commits as before":
    check acquireApplyLock(sd)
    var committed = false
    var generation = ""
    try:
      let r = runInfraApply("", unprivilegedApplyOptions(sd))
      committed = r.committed
      generation = r.generationId
    except CatchableError as e:
      checkpoint("the apply raised: " & e.msg)
    verify("c4: the apply commits", committed and generation.len > 0)
    verify("c4: current is its generation",
      readCurrentGenerationId(sd) == generation)
    verify("c4: its lock is its own until released",
      applyLockOwner(sd) == getCurrentProcessId())
    verify("c4: its release removes its own lock",
      releaseApplyLockIfOwned(sd) and not fileExists(applyLockPath(sd)))

  test "an apply started without the lock is not fenced":
    # Library code and in-process drivers call the apply without taking
    # the lock: there is nothing to be displaced from.
    var committed = false
    try:
      committed = runInfraApply("", unprivilegedApplyOptions(sd)).committed
    except CatchableError as e:
      checkpoint("the apply raised: " & e.msg)
    verify("c5: the apply commits without the lock", committed)
    # Nor does the apply take a lock of its own on the way.
    check not fileExists(applyLockPath(sd))
