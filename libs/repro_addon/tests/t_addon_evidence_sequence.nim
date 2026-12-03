## The host's evidence sequence (ReproOS Add-On Mode spec §10.4 "The host's
## evidence sequence"; threat model T64, G57, DET-AO-11; milestone A19).
##
## Every root writer of an evidence record numbers it under a root-only
## counter and signs the number with the record's digest under the
## attestation key before the record reaches the outbox; a deploy-agent tick
## carries the last number assigned; the sink's ``addon-check`` raises
## DET-AO-11 on a number skipped, reused, or covered by the latest tick and
## not received within the bound -- and refuses a number whose signature does
## not verify.
##
## What is driven, and how:
## * numbering: ``recordEvidence`` (the root writers' one path to the
##   outbox), ``recordTickEvidence`` (every tick, the add-on's agent's and
##   the full engine's), and the privileged harvest (``harvestDropEntries``,
##   ``harvestHookWrapperEvents``), each on a host laid out by
##   ``addon_evidence_fixture`` with its counter in a scratch directory;
## * concurrency: two forked processes numbering against one counter;
## * the counter failing closed: empty, not a number, a link, a directory
##   others can write;
## * the sink side: records shipped by the real shipping run
##   (``runEvidenceShip``) to the real sink in this process, then
##   ``runEvidenceCheck`` over its on-disk store. A shipping unit that drops
##   a chosen record is stood for by deleting that record's outbox entry
##   before the run: that is exactly the power the compromised unit has
##   (threat model §2: it owns the outbox), and the e2e gate
##   ``e2e_addon_evidence_gap_detected`` does the same with a substituted
##   unit on a VM. A forged record is appended with the host's own sink
##   credential, as the shipping unit (which holds it) could.
##
## Falsifying builds, each turning the named case red:
## ``evidence-seq-not-assigned``, ``evidence-seq-unsigned`` ("root writers
## number ..."); ``evidence-counter-unlocked`` ("two processes ...");
## ``evidence-counter-restarts`` ("a counter that is empty ...");
## ``tick-without-seq-last`` ("a tick carries ..."); ``harvest-leaves-
## unnumbered`` ("the harvest numbers ..."); ``evidence-gap-not-detected``
## ("a dropped record ...", "a number the latest tick covers ...");
## ``evidence-seq-reuse-not-detected`` ("a rewound counter ...");
## ``evidence-seq-forgery-accepted`` ("a forged number ...");
## ``evidence-seq-unnumbered-ignored`` ("an unnumbered record ...");
## ``evidence-seq-one-alert-per-kind`` ("each gap is its own alert ...",
## "a later run of unnumbered records ..."); ``evidence-seq-bound-from-
## shipper`` ("a shipping unit announcing a long heartbeat ...").
##
## Mocks: none. The counter, the outbox, the sink's TLS, store and codec,
## and the check are the production code over real files; only the paths
## are a scratch directory's.

import std/[algorithm, options, os, posix, sequtils, strutils, times, unittest]

import repro_peer_cache/evidence
import repro_peer_cache/evidence_record
import repro_peer_cache/types
import repro_deploy_agent/agent
import repro_deploy_agent/tick_status

import repro_addon/attestation
import repro_addon/egress_observer
import repro_addon/evidence as addonEvidence
import repro_addon/evidence_check
import repro_addon/evidence_seq
import repro_addon/evidence_ship
import repro_addon/evidence_sink_cli
import repro_addon/generation0
import repro_addon/tick_evidence

import ./addon_evidence_fixture

let root = getTempDir() / ("addon-evidence-seq-" & $getCurrentProcessId())
removeDir(root)
createDir(root)

proc withSequence(h: var HostFixture) =
  ## The host's counter, as bootstrap leaves it: absent until the first
  ## record. Both the record writers and the privileged harvest number.
  let nb = EvidenceNumbering(dir: h.root / "evidence-seq",
    attestationKey: h.evidence.attestationKey,
    credentialCert: h.site.credentialCert, credentialKey: h.site.credentialKey)
  h.evidence.numbering = nb
  h.site.numbering = nb

proc counter(h: HostFixture): string = h.evidence.numbering.dir / "last"

proc writeOne(h: HostFixture; trigger = "store-digest-mismatch";
           detector = edStore; category = ecDetection) =
  discard recordEvidence(EvidenceEvent(detector: detector,
    category: category, trigger: trigger,
    fields: @[("message", trigger & " " & $epochTime())]), h.evidence)

proc outboxRecords(outbox: string): seq[(string, EvidenceRecord)] =
  for p in outboxEntries(outbox):
    result.add((p, decodeEvidenceRecord(cast[seq[byte]](readFile(p)))))

proc dropNumber(h: HostFixture; n: uint64) =
  ## What a compromised shipping unit does: discard one queued record.
  for (p, r) in outboxRecords(h.site.outbox):
    if seqOf(r).n == n: removeFile(p)

proc ship(h: HostFixture) =
  let r = runEvidenceShip(h.site, h.conf, h.evidence.host, forceHeartbeat = true)
  doAssert r.error == "", r.error

proc nowMs(): int64 = int64(epochTime() * 1000)

const PastBound = 4 * 300_000'i64
  ## Beyond the bound: three shipping heartbeat intervals of 300 s (the
  ## fixture's ``heartbeat-interval``), DET-AO-8's silence bound.

proc runCheck(sink: SinkFixture; hosts: seq[HostFixture]; later = 0'i64):
    CheckReport =
  var enrolled: seq[EnrolledHost]
  for h in hosts:
    enrolled.add(EnrolledHost(hostId: h.credentialHost,
                              attestationKey: h.attestationKey))
  runEvidenceCheck(CheckInputs(storeDir: sink.storeDir, hosts: enrolled,
    nowMs: nowMs() + later, silenceFactor: 3,
    sinkHostId: sinkHostOf(sink.storeDir)))

proc acknowledge(sink: SinkFixture; a: Alert) =
  ## The sink operator's acknowledgement of ``a``, through the sink's own
  ## inbox, as ``repro-evidence-sink ack`` drops it.
  # The sink names itself in its store (as ``repro-evidence-sink`` does at
  # start), so the check knows whose acknowledgements count.
  writeFile(sink.storeDir / SinkHostName, sink.hostId & "\n")
  let inbox = sink.storeDir / OperatorInboxName
  createDir(inbox)
  writeFile(inbox / ($a.sinkSeq.get & ".ack"), $a.sinkSeq.get & "\n" &
    a.detector & "/" & a.trigger & "\nalice\ninvestigated\n")
  doAssert processOperatorInbox(sink.server.store, peerIdOfHex(sink.hostId),
                                inbox) == 1

proc seqAlerts(r: CheckReport; h: HostFixture): seq[Alert] =
  r.alerts.filterIt(it.host == h.credentialHost and it.detector == "DET-AO-11")

proc seqStatus(r: CheckReport; h: HostFixture): string =
  for s in r.statuses:
    if s.host == h.credentialHost and s.detector == "evidence-seq":
      return s.status
  "absent"

suite "the host's evidence counter":
  # Each case has a host of its own, with three records written, so a case
  # run alone (scripts/run_addon_unit_mutation.sh) sees what it sees in the
  # whole run. The sink only supplies the hosts' configuration: nothing here
  # ships, and the forked writers never touch its dispatcher.
  let sink0 = startSink(root / "counter")
  var h: HostFixture
  var hostNo = 0
  setup:
    inc hostNo
    h = newHost(root, "counter-host-" & $hostNo, sink0)
    h.withSequence()
    h.writeOne("bootstrap", edBootstrap, ecAudit)
    h.writeOne()
    h.writeOne("hook-run", edAptHook, ecAudit)

  test "root writers number every record and sign it over its digest":
    let recs = outboxRecords(h.site.outbox)
    check recs.len == 3
    check recs.mapIt(seqOf(it[1]).n) == @[1'u64, 2, 3]
    for (_, r) in recs:
      let v = verifyEvidenceSeq(r, [h.credentialHost], [h.attestationKey])
      check v.ok
      check v.why == ""
    check readFile(h.counter).strip() == "3"

  test "the signature covers every part of the record and nothing else":
    let r = outboxRecords(h.site.outbox)[1][1]
    proc verifies(x: EvidenceRecord): bool =
      verifyEvidenceSeq(x, [h.credentialHost], [h.attestationKey]).ok
    check verifies(r)
    var x = r
    x.fields.reverse()                 # canonical order: still the record
    check verifies(x)
    x = r; x.category = ecAudit;                      check not verifies(x)
    x = r; x.detector = "addon-reassert";              check not verifies(x)
    x = r; x.trigger = "store-object-missing";         check not verifies(x)
    x = r; x.senderTimeMs += 1;                        check not verifies(x)
    x = r; x.senderPid += 1;                           check not verifies(x)
    x = r; x.payload = @[1'u8];                        check not verifies(x)
    x = r; x.payloadSize += 1;                         check not verifies(x)
    x = r; x.fields.add(("reason", "added"));          check not verifies(x)
    x = r; x.fields = x.fields.filterIt(it[0] != "message"); check not verifies(x)
    for i in 0 ..< r.fields.len:
      if r.fields[i][0] == EvidenceSeqSignatureField: continue
      x = r
      x.fields[i][1] = x.fields[i][1] & "1"
      check not verifies(x)            # evidenceSeq among them: renumbered
    # Another host's id, another key: refused.
    check not verifyEvidenceSeq(r, ["0".repeat(64)], [h.attestationKey]).ok
    let other = ensureAttestationKey(root / "other.key").publicKeyHex
    check not verifyEvidenceSeq(r, [h.credentialHost], [other]).ok

  test "two processes numbering at once never share or skip a number":
    let before = readFile(h.counter).strip().parseInt()
    const PerWriter = 20
    var pids: seq[Pid]
    for w in 0 .. 1:
      let pid = fork()
      if pid == 0:
        var code = 0
        try:
          for i in 0 ..< PerWriter: h.writeOne("store-digest-mismatch")
        except CatchableError:
          code = 1
        exitnow(cint(code))
      pids.add(pid)
    for pid in pids:
      var status: cint
      check waitpid(pid, status, 0) == pid
      check WIFEXITED(status) and WEXITSTATUS(status) == 0
    let ns = outboxRecords(h.site.outbox).mapIt(seqOf(it[1]).n).sorted()
    var want: seq[uint64]
    for i in 1 .. before + 2 * PerWriter: want.add(uint64(i))
    check ns == want
    check readFile(h.counter).strip() == $(before + 2 * PerWriter)

  test "a counter that is empty or not a number fails closed":
    let last = readFile(h.counter).strip()
    for bad in ["", "12x", "\n"]:
      writeFile(h.counter, bad)
      let before = outboxRecords(h.site.outbox).len
      h.writeOne()                        # does not raise: the record ships
      let recs = outboxRecords(h.site.outbox)
      check recs.len == before + 1
      let r = recs[^1][1]
      check not seqOf(r).present       # never restarted at 1
      check "refusing to restart" in r.field(EvidenceSeqErrorField)
      check readFile(h.counter) == bad # left as found
    writeFile(h.counter, last & "\n")
    h.writeOne()
    check seqOf(outboxRecords(h.site.outbox)[^1][1]).n ==
      uint64(parseInt(last) + 1)

  test "a counter replaced by a link, or a directory others can write, is refused":
    let last = readFile(h.counter).strip()
    let target = root / "elsewhere"
    writeFile(target, "5\n")
    removeFile(h.counter)
    createSymlink(target, h.counter)
    h.writeOne()
    var r = outboxRecords(h.site.outbox)[^1][1]
    check not seqOf(r).present
    check r.field(EvidenceSeqErrorField).len > 0
    check readFile(target) == "5\n"    # never written through the link
    removeFile(h.counter)
    writeFile(h.counter, last & "\n")
    setFilePermissions(h.evidence.numbering.dir, {fpUserRead, fpUserWrite,
      fpUserExec, fpGroupRead, fpGroupWrite, fpGroupExec})
    h.writeOne()
    r = outboxRecords(h.site.outbox)[^1][1]
    check not seqOf(r).present
    check "writable by its group" in r.field(EvidenceSeqErrorField)
    setFilePermissions(h.evidence.numbering.dir,
                       {fpUserRead, fpUserWrite, fpUserExec})
    h.writeOne()
    check seqOf(outboxRecords(h.site.outbox)[^1][1]).n ==
      uint64(parseInt(last) + 1)

  test "a host without an attestation key numbers nothing":
    var k = h
    k.evidence.numbering.attestationKey = root / "no-such.key"
    let before = readFile(h.counter)
    k.writeOne()
    let r = outboxRecords(h.site.outbox)[^1][1]
    check not seqOf(r).present
    check r.field(EvidenceSeqErrorField) == ""
    check readFile(h.counter) == before

  sink0.server.stop()

suite "who numbers":
  let sink = startSink(root / "who")
  var h = newHost(root, "who-host", sink)
  h.withSequence()
  sink.enrol(h)

  test "a tick carries the last number assigned, its own":
    h.writeOne()
    recordTickEvidence(RecordedTick(outcome: AgentOutcome(kind: aoConverged,
      target: "t1")), TickRefusal(), h.evidence)
    let tick = outboxRecords(h.site.outbox).filterIt(
      it[1].detector == "addon-agent-tick")
    check tick.len == 1
    let r = tick[0][1]
    check seqOf(r).n == 2'u64
    check r.field(EvidenceSeqLastField) == "2"
    check verifyEvidenceSeq(r, [h.credentialHost], [h.attestationKey]).ok

  test "the harvest numbers the egress check's drop entries and the hook wrapper's events":
    # The egress check writes into its root drop directory and numbers
    # nothing (it cannot read the key): its site is egressCheckSite's.
    var egress = h.evidence
    egress.outbox = h.root / "egress-drop"
    egress.numbering.dir = ""
    recordEgressCheck(EgressCheck(present: true, control: "tripped",
      refused: @[("192.0.2.1", 1'i64)], fresh: @[("192.0.2.1", 1'i64)]),
      egress, 30_000)
    let dropped = outboxRecords(egress.outbox)
    check dropped.len > 0
    check dropped.allIt(not seqOf(it[1]).present)
    let before = outboxRecords(h.site.outbox).len
    let moved = harvestDropEntries(egress.outbox, h.site.outbox,
                                   numbering = h.site.numbering)
    check moved.moved == dropped.len
    writeFile(h.site.aptHookLog, "2026-12-03T10:00:00Z verify-failed exit=3\n")
    check harvestHookWrapperEvents(h.site, h.evidence.host) == 1
    let recs = outboxRecords(h.site.outbox)
    check recs.len == before + dropped.len + 1
    for (_, r) in recs[before .. ^1]:
      check seqOf(r).present
      check verifyEvidenceSeq(r, [h.credentialHost], [h.attestationKey]).ok

  test "the digest and signature survive the sink's codec":
    let queued = outboxRecords(h.site.outbox).mapIt(it[1])
    h.ship()
    var seen = 0
    for e in sink.entries:
      if e.kind != ekRecord or not seqOf(e.record).present: continue
      check verifyEvidenceSeq(e.record, [h.credentialHost],
                              [h.attestationKey]).ok
      for q in queued:
        if seqOf(q).n == seqOf(e.record).n:
          check recordDigest(q) == recordDigest(e.record)
          inc seen
    check seen == queued.filterIt(seqOf(it).present).len

  test "the shipping unit's own records carry no number, and it cannot reach the counter":
    h.ship()
    let ship = sink.entries.filterIt(it.kind == ekRecord and
      it.record.detector == ShipDetector)
    check ship.len > 0
    check ship.allIt(not seqOf(it.record).present)
    # Even written by a root caller with the counter at hand.
    let r = newEvidenceRecord(ecDetection, ShipDetector,
      "outbox-entry-unreadable", [("host", "who-host")], nowMs = nowMs())
    writeOutboxRecord(h.site.outbox, r, "outbox-stale", h.site.numbering)
    check not seqOf(outboxRecords(h.site.outbox)[^1][1]).present
    # The unit's own view has no counter; its sandbox hides /var/lib/repro,
    # under which the counter lives.
    check unitShipSite().numbering.dir == ""
    check defaultShipSite().numbering.dir == EvidenceSeqDirPath
    check addonEvidence.defaultSite().numbering.dir == EvidenceSeqDirPath
    check EvidenceSeqDirPath.startsWith("/var/lib/repro/")
    let conf = evidenceShipConfinement(EvidenceUnitsInputs(
      sinkAddress: "192.0.2.7", sinkPort: 7443))
    check "InaccessiblePaths=-/var/lib/repro -/run/repro" in conf
    # The egress check numbers nothing and cannot write the counter.
    check egressCheckSite().numbering.dir == ""
    for l in egressCheckUnit("/repro/bin/repro").splitLines():
      if l.startsWith("ReadWritePaths="):
        for p in l["ReadWritePaths=".len .. ^1].splitWhitespace():
          let q = p.strip(chars = {'-'})
          check not (EvidenceSeqDirPath == q or
                     EvidenceSeqDirPath.startsWith(q & "/"))

  sink.server.stop()

suite "DET-AO-11 at the sink":
  let sink = startSink(root / "sink")
  var good = newHost(root, "in-order", sink)
  var gap = newHost(root, "gap", sink)
  var tick = newHost(root, "tick", sink)
  var twice = newHost(root, "twice", sink)
  var rewound = newHost(root, "rewound", sink)
  var forged = newHost(root, "forged", sink)
  var unnum = newHost(root, "unnumbered", sink)
  var hosts = @[good, gap, tick, twice, rewound, forged, unnum]
  for x in hosts.mitems:
    x.withSequence()
    sink.enrol(x)
  good.withSequence(); gap.withSequence(); tick.withSequence()
  twice.withSequence(); rewound.withSequence(); forged.withSequence()
  unnum.withSequence()

  # In order: every number delivered.
  for i in 0 .. 2: good.writeOne()
  good.ship()
  # A shipping unit that drops the store detection (number 2) and forwards
  # the rest.
  for i in 0 .. 2: gap.writeOne()
  gap.dropNumber(2)
  gap.ship()
  # The dropped record is below the latest tick's last number.
  tick.writeOne()
  recordTickEvidence(RecordedTick(outcome: AgentOutcome(kind: aoConverged,
    target: "t1")), TickRefusal(), tick.evidence)
  tick.dropNumber(1)
  tick.ship()
  # The identical record delivered twice (shipping is at least once).
  twice.writeOne()
  let copy = outboxRecords(twice.site.outbox)[0]
  let copyBytes = readFile(copy[0])
  twice.ship()
  writeFile(copy[0], copyBytes)
  twice.ship()
  # A counter rewound (a disk restore): number 2 again, another record.
  for i in 0 .. 1: rewound.writeOne()
  rewound.ship()
  writeFile(rewound.counter, "1\n")
  rewound.writeOne()
  rewound.ship()
  # Number 2 dropped, and two records carrying it forged by the shipping
  # unit with the host's sink credential: one signed by another key, one
  # with no valid signature.
  for i in 0 .. 2: forged.writeOne()
  forged.dropNumber(2)
  forged.ship()
  block:
    let otherKey = root / "forger.key"
    discard ensureAttestationKey(otherKey)
    var a = newEvidenceRecord(ecDetection, "addon-store",
      "store-digest-mismatch", [("message", "forged"),
      (EvidenceSeqField, "2")], nowMs = nowMs())
    a.fields.add((EvidenceSeqSignatureField, signText(seqStatement(
      forged.credentialHost, 2, recordDigest(a)), otherKey).signature))
    var b = a
    b.fields[^1][1] = "00".repeat(64)
    let app = openAppender(forged.site, forged.conf)
    app.append(a)
    app.append(b)
    discard app.drain(10_000)
    app.close()
  # Unnumbered: one record from before the sequence, then numbered ones,
  # then one from a writer that does not number.
  var old = unnum
  old.evidence.numbering.dir = ""
  old.writeOne()
  unnum.ship()
  unnum.writeOne()
  old.writeOne()
  unnum.ship()

  let within = runCheck(sink, hosts)
  let past = runCheck(sink, hosts, PastBound)

  test "in-order delivery raises nothing":
    check seqAlerts(within, good).len == 0
    check seqAlerts(past, good).len == 0
    check seqStatus(past, good) == "complete"

  test "a dropped record is reported once the bound has passed, not before":
    check seqAlerts(within, gap).len == 0
    check seqStatus(within, gap) == "complete"
    let a = seqAlerts(past, gap)
    check a.mapIt(it.trigger) == @["evidence-seq-skipped"]
    check a.len == 1 and "incomplete from number 2 on" in a[0].detail
    check seqStatus(past, gap) == "incomplete"

  test "a number the latest tick covers and the sink never received is reported":
    check seqAlerts(within, tick).len == 0
    let a = seqAlerts(past, tick)
    check a.mapIt(it.trigger) == @["evidence-seq-unacknowledged"]
    check a.len == 1 and "incomplete from number 1 on" in a[0].detail

  test "the identical record delivered twice is not reuse":
    check sink.entries.filterIt(it.kind == ekRecord and
      $it.senderHostId == twice.credentialHost and
      seqOf(it.record).present).len == 2
    check seqAlerts(past, twice).len == 0

  test "a rewound counter's reused number is reported":
    let a = seqAlerts(within, rewound)
    check a.mapIt(it.trigger) == @["evidence-seq-reused"]
    check a.len == 1 and "number 2 is carried by two different" in a[0].detail

  test "a forged number is refused and fills no gap":
    let w = seqAlerts(within, forged)
    check w.mapIt(it.trigger) == @["evidence-seq-forged", "evidence-seq-forged"]
    let p = seqAlerts(past, forged)
    check p.filterIt(it.trigger == "evidence-seq-forged").len == 2
    check p.filterIt(it.trigger == "evidence-seq-skipped").len == 1

  test "an unnumbered record from a numbered host is reported, history is not":
    let a = seqAlerts(within, unnum)
    check a.mapIt(it.trigger) == @["evidence-seq-unnumbered"]
    check a.len == 1
    # The first unnumbered record came before any number: not reported.
    let firstNumbered = sink.entries.filterIt(it.kind == ekRecord and
      $it.senderHostId == unnum.credentialHost and
      seqOf(it.record).present)[0].seq
    check a[0].sinkSeq.get > firstNumbered

  test "each gap is its own alert, and acknowledging one hides no other":
    # Numbers 2 and 4 dropped, then a tick (6) that covers both: each gap
    # keeps the kind it had when the record above it arrived (no tick yet:
    # skipped), so the tick does not turn an acknowledged alert into a new
    # one, and an acknowledgement of the first gap leaves the second open.
    var two = newHost(root, "two-gaps", sink)
    two.withSequence()
    sink.enrol(two)
    for i in 0 .. 4: two.writeOne()
    two.dropNumber(2)
    two.dropNumber(4)
    two.ship()
    recordTickEvidence(RecordedTick(outcome: AgentOutcome(kind: aoConverged,
      target: "t1")), TickRefusal(), two.evidence)
    two.ship()
    let a = seqAlerts(runCheck(sink, @[two], PastBound), two)
    check a.mapIt(it.trigger) == @["evidence-seq-skipped",
                                   "evidence-seq-skipped"]
    check a.len == 2
    if a.len == 2:
      check a[0].sinkSeq != a[1].sinkSeq
      check a.anyIt("incomplete from number 2 on" in it.detail)
      check a.anyIt("incomplete from number 4 on" in it.detail)
      let first = a.filterIt("from number 2 on" in it.detail)[0]
      sink.acknowledge(first)
      let r = runCheck(sink, @[two], PastBound)
      let open = seqAlerts(r, two)
      check open.len == 1
      check open.allIt("incomplete from number 4 on" in it.detail)
      check r.handled.anyIt(it.alert.sinkSeq == first.sinkSeq)

  test "a later run of unnumbered records is reported after the first was acknowledged":
    # The first run (a writer that could not number) is acknowledged; a
    # shipping unit that later strips the numbers off every record, so no
    # gap it makes can show, is a new run and a new alert.
    var strip = newHost(root, "strip", sink)
    strip.withSequence()
    sink.enrol(strip)
    var plain = strip
    plain.evidence.numbering.dir = ""
    strip.writeOne()
    plain.writeOne()
    strip.ship()
    let a = seqAlerts(runCheck(sink, @[strip]), strip)
    check a.mapIt(it.trigger) == @["evidence-seq-unnumbered"]
    if a.len == 1: sink.acknowledge(a[0])
    check seqAlerts(runCheck(sink, @[strip]), strip).len == 0
    strip.writeOne()
    plain.writeOne()
    plain.writeOne()
    strip.ship()
    let b = seqAlerts(runCheck(sink, @[strip]), strip)
    check b.mapIt(it.trigger) == @["evidence-seq-unnumbered"]
    check b.len == 1 and (a.len == 0 or b[0].sinkSeq != a[0].sinkSeq)

  test "a shipping unit announcing a long heartbeat does not stretch the bound":
    # The bound is three heartbeat intervals; the interval is the shipping
    # unit's own word. One announcing a year still sees its gap reported
    # past three default intervals.
    var slow = newHost(root, "slow-beat", sink)
    slow.withSequence()
    sink.enrol(slow)
    for i in 0 .. 2: slow.writeOne()
    slow.dropNumber(2)
    var conf = slow.conf
    conf.heartbeatSec = 365 * 24 * 3600
    let r = runEvidenceShip(slow.site, conf, slow.evidence.host,
                            forceHeartbeat = true)
    check r.error == ""
    check seqAlerts(runCheck(sink, @[slow]), slow).len == 0
    let a = seqAlerts(runCheck(sink, @[slow], PastBound), slow)
    check a.mapIt(it.trigger) == @["evidence-seq-skipped"]

  test "a host none of whose records is numbered is not judged":
    var pre = newHost(root, "pre-sequence", sink)
    sink.enrol(pre)
    pre.writeOne()
    pre.ship()
    let r = runCheck(sink, @[pre], PastBound)
    check seqAlerts(r, pre).len == 0
    check seqStatus(r, pre) == "not-numbered"

  sink.server.stop()

removeDir(root)
