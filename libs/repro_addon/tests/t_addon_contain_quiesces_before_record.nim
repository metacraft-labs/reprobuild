## ``contain`` lets a running tick finish before it records (ReproOS Add-On
## Mode spec §13 decision 51; A11 round 23b).
##
## The off-host check reads a tick heartbeat that reaches the sink after the
## containment record as DET-AO-8 ``ticked-while-contained``: the
## containment did not hold. So no heartbeat of the agent's own may follow
## the record. ``contain`` therefore first makes the agent's units
## unstartable (the marker and the runtime drop-ins; nothing stops), then
## waits until a tick already running has exited, and only then records.
## It then stops the agent's units at once and ships the record after (the
## operator's decision of 2026-12-08, "Stop first, then ship"; A11 round
## 30): a ship that blocks or fails never keeps the agent running, and is
## never reported as a failed containment. A ``contain`` that stopped before
## its record leaves a marker naming none, and running it again finishes
## the containment instead of reporting it done.
##
## On a host already contained, ``contain`` re-issues the containment,
## citing the original the marker's record names, whatever the outbox holds
## (A11 round 32, F1): an original still listed there may already be on the
## sink, and the outbox's owner can keep or plant entries. It keeps a queued
## original, so it ships before its re-issue, and drops only queued
## re-issues, holding the shipping lock from the listing to the drop.
##
## Falsifying builds: ``contain-reissue-uncited`` (a re-run writes an
## uncited record: the re-issue cases go red), ``contain-queued-means-unseen``
## (round 31's reading: an original the outbox lists is recorded afresh,
## uncited, and dropped: the queued-original and planted-entry cases go
## red), ``contain-drops-queued-original`` (the queued original is dropped
## with the re-issues), ``contain-queue-unlocked`` (the queue is listed and
## dropped without the shipping lock), ``contain-ships-before-stop`` (the ship before the
## stop: a blocking ship holds the agent running, and the order cases go
## red), ``contain-records-before-quiesce`` (the record is made
## while the tick still runs, so the heartbeat follows it),
## ``contain-resume-reports-already`` (a marker naming no record reads as a
## containment made, so the interrupted contain is never finished: the
## resume case goes red) and ``contain-busy-unknown-is-idle`` (a tick unit
## whose state systemctl cannot report reads as idle).
##
## Mocks: ``ContainOps`` stands in for systemctl and for the sink, because a
## unit test has no PID 1 whose units it could block, observe or stop, and no
## sink; it records each effect in order and plays a tick that writes its
## heartbeat when it exits. The drill gate (``e2e_addon_drill_fetch_compromise``)
## runs the real units and sink, and its step "the check alerts exactly the
## refusals the drill caused" goes red on a ``ticked-while-contained``
## alert. The state directory and the marker are real files.

import std/[os, sequtils, strutils, unittest]

import repro_addon/attestation
import repro_addon/containment

let root = getTempDir() / ("addon-contain-quiesce-" & $getCurrentProcessId())
removeDir(root)
createDir(root)

proc newState(name: string): string =
  result = root / name
  createDir(result)
  writeFile(result / "addon-ledger", "")

type Bed = ref object
  log: seq[string]          ## the effects, in order
  locked: bool              ## the shipping lock is held
  lockFails: bool           ## the shipping lock is not taken in time
  tickPolls: int            ## the tick runs for this many busy polls
  blocked: bool
  queue: seq[string]        ## containment entries in the outbox
  sinkDown: bool            ## the ship acknowledges nothing
  records: int
  supersedes: seq[string]   ## what the last record said it replaces
  cites: seq[ContainmentCitation]
    ## per record written, the original it cites (sequence 0: none)

proc ops(b: Bed): ContainOps =
  ContainOps(
    blockStarts: proc(markerPath: string): seq[string] =
      b.blocked = fileExists(markerPath)
      b.log.add("block"),
    busyUnits: proc(): seq[string] =
      if b.tickPolls > 0:
        dec b.tickPolls
        if b.tickPolls == 0:
          # The tick exits: its heartbeat is the last thing it writes.
          b.log.add("heartbeat")
        else:
          return @["repro-agent-apply.service"]
      @[],
    sleepMs: proc(ms: int) = discard,
    record: proc(supersedes: seq[string]; reissues: ContainmentCitation): string =
      b.log.add(if b.locked: "record(locked)" else: "record")
      inc b.records
      b.supersedes = supersedes
      b.cites.add(reissues)
      b.queue.add("0000000000000000000" & $b.records & "-1-" &
        (if reissues.sequence > 0'u64: ContainedReissueKind else: "contained") &
        ".evr")
      "/var/lib/repro/system/addon/evidence/x" & $b.records & "-contained.json",
    ship: proc(): tuple[shipped: bool; error: string] =
      b.log.add("ship")
      if b.sinkDown: return (false, "the sink did not answer")
      b.queue.setLen(0)
      (true, ""),
    stop: proc(): seq[string] =
      b.log.add("stop"),
    queuedContainments: proc(): seq[string] =
      b.log.add(if b.locked: "list(locked)" else: "list")
      b.queue,
    lockQueue: proc(): QueueLock =
      if b.lockFails: return (false, "a shipping run holds the lock", nil)
      b.locked = true
      b.log.add("lock")
      (true, "", proc() =
        b.locked = false
        b.log.add("unlock")),
    citation: proc(): Citation =
      # The bed's records: record n is original sequence n unless it cites
      # one, in which case it is a re-issue of that root.
      if b.records == 0: return (false, "no record", ContainmentCitation(), false)
      let last = b.cites[^1]
      if last.sequence > 0'u64: (true, "", last, true)
      else: (true, "", ContainmentCitation(sequence: uint64(b.records),
                                           atMs: 1000, digest: repeat('a', 64)), false),
    dropQueued: proc(names: seq[string]): seq[string] =
      b.log.add(if b.locked: "drop(locked)" else: "drop")
      for n in names:
        let i = b.queue.find(n)
        if i >= 0: b.queue.delete(i))

suite "contain lets a running tick finish before it records":
  test "a tick running at contain writes its heartbeat before the record":
    let st = newState("running")
    let b = Bed(tickPolls: 3)
    let r = runContainWith(ops(b), "drill", "compromised compiler", st)
    check b.log == @["block", "heartbeat", "record", "stop", "ship"]
    check b.blocked           # the marker existed when the starts were blocked
    check r.busyAtRecord.len == 0
    check r.shipped
    check containmentRecorded(st)

  test "an idle agent: blocked, recorded, stopped, then shipped":
    let st = newState("idle")
    let b = Bed(tickPolls: 0)
    discard runContainWith(ops(b), "drill", "reason", st)
    check b.log == @["block", "record", "stop", "ship"]

  test "a tick that outlives the wait is named, and stopped after the record":
    let st = newState("hung")
    let b = Bed(tickPolls: 1_000_000)
    let r = runContainWith(ops(b), "drill", "reason", st, quiesceMs = 1000)
    check r.busyAtRecord == @["repro-agent-apply.service"]
    check b.log == @["block", "record", "stop", "ship"]

  test "a contain that stopped before its record is finished by the next":
    let st = newState("resumed")
    createDir(st / "addon")
    # Step 1 of a run that went no further: a marker naming no record.
    writeFile(containedMarkerPath(st), "operator=drill\nreason=r\nat=x\n")
    check isContained(st)
    check not containmentRecorded(st)
    let b = Bed(tickPolls: 0)
    let r = runContainWith(ops(b), "drill", "reason", st)
    check not r.already
    check "record" in b.log
    check containmentRecorded(st)
    check "record=" & r.record in readFile(containedMarkerPath(st))

  test "a recorded containment is not made again":
    let st = newState("done")
    let b = Bed(tickPolls: 0)
    discard runContainWith(ops(b), "drill", "reason", st)
    let b2 = Bed(tickPolls: 0)
    let r = runContainWith(ops(b2), "drill", "again", st)
    check r.already
    check b2.log.len == 0

suite "an operator's containment stops the agent first, then ships (decision 51, 2026-12-08)":
  test "a ship that blocks does not keep the agent running":
    # The ship blocks until the units have been stopped: it only returns
    # once ``stop`` has run. With the ship first it would wait for ever; the
    # bound below stands in for the confined run's timeout and reports it.
    let st = newState("blocking-ship")
    let b = Bed(tickPolls: 0)
    var o = ops(b)
    var stopped = false
    o.stop = proc(): seq[string] =
      stopped = true
      b.log.add("stop")
    o.ship = proc(): tuple[shipped: bool; error: string] =
      b.log.add("ship")
      if not stopped:
        return (false, "the ship would block: the agent still runs")
      (false, "the sink did not answer within the bound")
    let r = runContainWith(o, "drill", "reason", st)
    check stopped
    check b.log == @["block", "record", "stop", "ship"]
    check r.stopped
    check not r.shipped
    check r.shipError == "the sink did not answer within the bound"
    check containmentRecorded(st)

  test "a failed ship is not a failed containment":
    let st = newState("failed-ship")
    let b = Bed(tickPolls: 0)
    var o = ops(b)
    o.ship = proc(): tuple[shipped: bool; error: string] =
      b.log.add("ship")
      raise newException(IOError, "the ship raised")
    var raised = ""
    var r: ContainResult
    try:
      r = runContainWith(o, "drill", "reason", st)
    except IOError as e:
      raised = e.msg
    check "stop" in b.log
    check b.log.find("stop") < b.log.find("ship")
    # The ship's own failure propagates as itself (the real ship catches
    # everything and returns an error), never as ContainmentError, and only
    # after the units stopped.
    check raised == "the ship raised"
    check containmentRecorded(st)

  test "a refused stop is reported, and the record still ships after it":
    let st = newState("refused-stop")
    let b = Bed(tickPolls: 0)
    var o = ops(b)
    o.stop = proc(): seq[string] =
      b.log.add("stop")
      @["systemctl refused"]
    var msg = ""
    try:
      discard runContainWith(o, "drill", "reason", st)
    except ContainmentError as e:
      msg = e.msg
    check b.log == @["block", "record", "stop", "ship"]
    check "systemctl refused" in msg
    check "the record reached the sink" in msg

suite "a contained host's containment is re-issued, never recorded afresh (decision 51; A11 round 32)":
  test "an original still queued stays queued and is cited by the re-issue":
    # The sink was down: the original never left. Re-running contain cites
    # it and keeps it queued, so it ships first and the re-issue after it.
    let st = newState("original-queued")
    let b = Bed(tickPolls: 0, sinkDown: true)
    let r1 = runContainWith(ops(b), "drill", "reason", st)
    check not r1.shipped
    check b.queue.len == 1
    let original = b.queue[0]
    b.log.setLen(0)
    let r2 = runContainWith(ops(b), "drill", "again", st)
    check not r2.already
    check r2.reissued
    check r2.cites.sequence == 1'u64
    check b.cites[^1].sequence == 1'u64
    check r2.superseded.len == 0
    check b.supersedes.len == 0
    check b.queue.len == 2
    check b.queue[0] == original          # the original ships first
    check b.queue[1].endsWith(ReissueEntrySuffix)
    check "record=" & r2.record in readFile(containedMarkerPath(st))
    check isContained(st)     # release's precondition still holds

  test "an entry the shipping user keeps or plants is never read as unseen":
    # The sink honoured the original (the ship acknowledged it), but the
    # outbox's owner kept a copy, or planted any ``*-contained.evr``. The
    # re-run still cites the original and leaves that entry alone.
    let st = newState("planted")
    let b = Bed(tickPolls: 0)
    discard runContainWith(ops(b), "drill", "reason", st)
    check b.queue.len == 0
    b.queue.add("00000000000000000009-666-contained.evr")
    b.log.setLen(0)
    let r = runContainWith(ops(b), "drill", "again", st)
    check r.reissued
    check r.cites.sequence == 1'u64
    check b.cites[^1].sequence == 1'u64
    check r.superseded.len == 0
    check not b.log.anyIt(it.startsWith("drop"))

  test "the queue is listed, recorded and dropped under the shipping lock":
    let st = newState("locked")
    let b = Bed(tickPolls: 0)
    discard runContainWith(ops(b), "drill", "reason", st)   # delivered
    b.sinkDown = true
    discard runContainWith(ops(b), "drill", "again", st)    # re-issue, queued
    check b.queue.len == 1
    b.log.setLen(0)
    let r = runContainWith(ops(b), "drill", "third", st)
    check b.log == @["block", "lock", "list(locked)", "record(locked)",
                     "drop(locked)", "unlock", "stop", "ship"]
    check r.queueLockError == ""

  test "a lock not taken in time still re-issues, and drops nothing":
    let st = newState("lock-busy")
    let b = Bed(tickPolls: 0)
    discard runContainWith(ops(b), "drill", "reason", st)   # delivered
    b.sinkDown = true
    discard runContainWith(ops(b), "drill", "again", st)    # re-issue, queued
    b.lockFails = true
    b.log.setLen(0)
    let r = runContainWith(ops(b), "drill", "third", st)
    check r.reissued and r.cites.sequence == 1'u64
    check r.queueLockError == "a shipping run holds the lock"
    check r.superseded.len == 0
    check b.queue.len == 2
    check b.log == @["block", "record", "stop", "ship"]

  test "a record that has left the host is re-issued, citing it (2026-12-09)":
    let st = newState("acked")
    let b = Bed(tickPolls: 0)
    discard runContainWith(ops(b), "drill", "reason", st)
    check b.queue.len == 0
    b.log.setLen(0)
    let r = runContainWith(ops(b), "drill", "again", st)
    check not r.already
    check r.reissued
    check r.cites.sequence == 1'u64
    check b.cites[^1].sequence == 1'u64
    check b.log == @["block", "lock", "list(locked)", "record(locked)",
                     "unlock", "stop", "ship"]
    check containmentRecorded(st)
    # A further re-run, its re-issue delivered, cites the same root.
    let r3 = runContainWith(ops(b), "drill", "third", st)
    check r3.reissued and r3.cites.sequence == 1'u64

  test "a re-issue still queued is replaced by one citing the same root":
    let st = newState("reissue-queued")
    let b = Bed(tickPolls: 0)
    discard runContainWith(ops(b), "drill", "reason", st)   # delivered
    b.sinkDown = true
    discard runContainWith(ops(b), "drill", "again", st)    # re-issue, queued
    check b.queue.len == 1
    let first = b.queue[0]
    let r = runContainWith(ops(b), "drill", "third", st)
    check r.superseded == @[first]
    check r.cites.sequence == 1'u64
    check b.queue.len == 1
    check b.queue[0] != first

  test "re-issues do not pile up behind a queued original":
    let st = newState("pileup")
    let b = Bed(tickPolls: 0, sinkDown: true)
    for i in 0 ..< 4:
      discard runContainWith(ops(b), "drill", "reason " & $i, st)
    # The original and the latest re-issue.
    check b.queue.len == 2
    check b.queue[0].endsWith(ContainedEntrySuffix)
    check b.queue[1].endsWith(ReissueEntrySuffix)
    check b.records == 4
    check b.cites[1 .. ^1].allIt(it.sequence == 1'u64)

  test "operator or reason text carrying a control character is refused":
    let st = newState("control")
    let b = Bed(tickPolls: 0)
    expect ContainmentError:
      discard runContainWith(ops(b), "drill", "reason\raction=release", st)
    expect ContainmentError:
      discard runContainWith(ops(b), "dr\nill", "reason", st)
    check b.log.len == 0
    check not isContained(st)

suite "contain's wait counts a unit it cannot read as running":
  test "an unreadable unit is waited for, an inactive or absent one is not":
    let states = {"fetch": (true, "inactive"), "apply": (false, ""),
                  "gone": (true, ""), "tick": (true, "activating")}
    proc ask(u: string): tuple[ok: bool; state: string] =
      for (n, v) in states:
        if n == u: return v
      (false, "")
    check busyAgentUnitsWith(["fetch", "apply", "gone", "tick"], ask) ==
      @["apply", "tick"]

  test "a contain whose systemctl never answers names the units it waited for":
    let st = newState("unanswered")
    let b = Bed(tickPolls: 0)
    var o = ops(b)
    o.busyUnits = proc(): seq[string] =
      busyAgentUnitsWith(["repro-agent-fetch.service"],
        proc(u: string): tuple[ok: bool; state: string] = (false, ""))
    let r = runContainWith(o, "drill", "reason", st, quiesceMs = 1000)
    check r.busyAtRecord == @["repro-agent-fetch.service"]

removeDir(root)
