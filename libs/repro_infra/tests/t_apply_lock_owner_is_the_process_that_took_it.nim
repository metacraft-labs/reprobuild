## The system apply lock (`<state-dir>/locks/apply.lock`) belongs to the
## process that took it, not to whichever process has its pid now, and a
## record whose times lie in the future does not hold it forever.
##
## The lock records its owner's start time (`started`, from
## `processStartTime`) and boot id. A live process with the recorded pid
## that started at another time, or a lock from an earlier boot, means the
## pid was given to a later process: the owner is gone and the lock is
## reclaimed (`ownerIsRecordedProcess`). A record whose heartbeat lies in
## the future would never grow old enough to be judged stale, so it is
## reclaimed like an unreadable one (`recordFromTheFuture`).
##
## The "live process" in these cases is this test's parent, which outlives
## it; the lock records are written as another process would write them.
## No mocks: a real state directory and the production acquire.

import std/[os, strutils, tempfiles, times, unittest]
when defined(posix):
  import std/posix

import repro_core/process_liveness
import repro_infra

proc plant(stateDir: string; rec: ApplyLockRecord) =
  ensureSystemStateDir(stateDir)
  writeFile(applyLockPath(stateDir), renderApplyLockRecord(rec))

proc quickPolicy(): ApplyLockPolicy =
  result = defaultApplyLockPolicy()
  result.reclaimConfirmMs = 0

suite "the apply lock belongs to the process that took it":
  var stateDir: string
  setup:
    stateDir = createTempDir("apply-lock-owner-", "")
  teardown:
    removeDir(stateDir)

  test "the lock records its owner's start time":
    check processStartTime(getCurrentProcessId()) ==
      processStartTime(getCurrentProcessId())
    let taken = tryAcquireApplyLock(stateDir, quickPolicy())
    check taken.acquired
    let rec = readApplyLockRecord(stateDir)
    check rec.pid == getCurrentProcessId()
    when defined(linux):
      check rec.started != 0
    check rec.started == processStartTime(getCurrentProcessId())
    releaseApplyLock(stateDir)

  when defined(linux):
    test "control: a live owner with its own start time and a current heartbeat keeps the lock":
      let owner = int(getppid())
      let now = getTime().toUnix()
      plant(stateDir, ApplyLockRecord(pid: owner, acquiredAt: now,
        heartbeatAt: now, beats: 1, bootId: currentBootId(),
        started: processStartTime(owner)))
      let taken = tryAcquireApplyLock(stateDir, quickPolicy())
      check not taken.acquired
      check readApplyLockRecord(stateDir).pid == owner

    test "a lock whose pid now names a process that started at another time is reclaimed":
      let owner = int(getppid())
      let now = getTime().toUnix()
      plant(stateDir, ApplyLockRecord(pid: owner, acquiredAt: now,
        heartbeatAt: now, beats: 1, bootId: currentBootId(),
        started: processStartTime(owner) + 1))
      let taken = tryAcquireApplyLock(stateDir, quickPolicy())
      check taken.acquired
      check taken.reclaim == alrDeadOwner
      check taken.previousOwner == owner
      releaseApplyLock(stateDir)

    test "a lock taken in an earlier boot is reclaimed":
      let owner = int(getppid())
      let now = getTime().toUnix()
      plant(stateDir, ApplyLockRecord(pid: owner, acquiredAt: now,
        heartbeatAt: now, beats: 1, bootId: "an-earlier-boot",
        started: processStartTime(owner)))
      let taken = tryAcquireApplyLock(stateDir, quickPolicy())
      check taken.acquired
      check taken.reclaim == alrDeadOwner
      releaseApplyLock(stateDir)

    test "a live pid with a heartbeat in the future does not hold the lock":
      let owner = int(getppid())
      let future = getTime().toUnix() + 10 * 365 * 24 * 3600
      plant(stateDir, ApplyLockRecord(pid: owner, acquiredAt: future,
        heartbeatAt: future, beats: 1))
      let taken = tryAcquireApplyLock(stateDir, quickPolicy())
      check taken.acquired
      check taken.reclaim == alrMalformed
      releaseApplyLock(stateDir)

  test "the owner and clock rules read what the lock records":
    # Field 22 of /proc/<pid>/stat, with a command name holding ") (".
    let stat = "4242 (odd) (name) S 1 4242 4242 0 -1 4194560 100 0 0 0 " &
      "1 2 0 0 20 0 1 0 987654 1000000 100 18446744073709551615"
    check parseProcStatStartTime(stat) == 987654
    check parseProcStatStartTime("garbage") == 0
    check ownerIsRecordedProcess(ApplyLockRecord(pid: 7), 5, "b")
    check not ownerIsRecordedProcess(ApplyLockRecord(pid: 7, started: 4), 5,
      "b")
    check not ownerIsRecordedProcess(ApplyLockRecord(pid: 7, bootId: "a"), 5,
      "b")
    let now = getTime().toUnix()
    check not recordFromTheFuture(ApplyLockRecord(acquiredAt: now,
      heartbeatAt: now + 60), now)
    check recordFromTheFuture(ApplyLockRecord(acquiredAt: now,
      heartbeatAt: now + 3600), now)
