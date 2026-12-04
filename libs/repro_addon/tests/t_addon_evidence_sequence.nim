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
## shipper`` ("a shipping unit announcing a long heartbeat ...");
## ``evidence-seq-mark-ignored`` ("a marked host whose shipping unit strips
## every number ...", "a marked host's first records dropped ...", "a re-keyed
## host's successor inherits ..."); ``evidence-seq-retention-store-wide``
## ("a marked host's first records dropped ..."); ``update-hosts-renumbers``
## ("--update-hosts writes the numbered@ mark once ...").
##
## The ``numbered@`` mark (G57 review findings F4 and F5): the hosts file
## names the first evidence number the check expects from a host. Without
## it a shipping unit compromised before its host's first numbered record
## could strip every number and then drop records unseen, and a store-wide
## retention fallback let a host enrolled after retention lose its first
## records unseen.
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
import repro_addon/floor_record
import repro_addon/generation0
import repro_addon/record_dir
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

const Unmarked = ["unnumbered", "pre-sequence", "unmarked-numbered"]
  ## The hosts ``runCheck`` enrols without a ``numbered@`` mark: hosts from
  ## before the sequence. Every other host is enrolled ``numbered@1``, as a
  ## host bootstrapped by an engine that numbers is.

proc runCheck(sink: SinkFixture; hosts: seq[HostFixture]; later = 0'i64):
    CheckReport =
  var enrolled: seq[EnrolledHost]
  for h in hosts:
    enrolled.add(EnrolledHost(hostId: h.credentialHost,
      attestationKey: h.attestationKey,
      numberedFrom: (if h.evidence.host in Unmarked: none(uint64)
                     else: some(1'u64))))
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

proc enrolled(h: HostFixture; mark = none(uint64);
              since = none(uint64)): EnrolledHost =
  EnrolledHost(hostId: h.credentialHost, attestationKey: h.attestationKey,
               numberedFrom: mark, numberedSince: since)

proc checkHosts(sink: SinkFixture; hosts: seq[EnrolledHost];
                later = 0'i64): CheckReport =
  ## The check over an explicit hosts file (``numbered@`` marks, retired
  ## lines), as ``addon-check --hosts`` reads it.
  runEvidenceCheck(CheckInputs(storeDir: sink.storeDir, hosts: hosts,
    nowMs: nowMs() + later, silenceFactor: 3,
    sinkHostId: sinkHostOf(sink.storeDir)))

proc stripNumbers(h: HostFixture) =
  ## What a compromised shipping unit can do to every record it holds:
  ## remove the number and its signature (it cannot forge them).
  for (p, r) in outboxRecords(h.site.outbox):
    var x = r
    x.fields = x.fields.filterIt(it[0] notin [EvidenceSeqField,
      EvidenceSeqSignatureField, EvidenceSeqLastField])
    writeFile(p, encodeEvidenceRecord(x))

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

  test "a counter file writable by its group or others assigns no number":
    let last = readFile(h.counter).strip()
    for perms in [{fpUserRead, fpUserWrite, fpGroupRead, fpGroupWrite},
                  {fpUserRead, fpUserWrite, fpOthersWrite}]:
      setFilePermissions(h.counter, perms)
      h.writeOne()                        # does not raise: the record ships
      let r = outboxRecords(h.site.outbox)[^1][1]
      check not seqOf(r).present
      check "writable by its group or others" in r.field(EvidenceSeqErrorField)
      check readFile(h.counter).strip() == last   # left as found
    setFilePermissions(h.counter, {fpUserRead, fpUserWrite})
    h.writeOne()
    check seqOf(outboxRecords(h.site.outbox)[^1][1]).n ==
      uint64(parseInt(last) + 1)

  test "the host's id is read from its credential's certificate, and nothing is created":
    check credentialHostIdOf(h.site.credentialCert) == h.credentialHost
    # The private key is never needed to number a record.
    let key = h.site.credentialKey
    let keyBytes = readFile(key)
    removeFile(key)
    check credentialHostIdOf(h.site.credentialCert) == h.credentialHost
    h.writeOne()
    var r = outboxRecords(h.site.outbox)[^1][1]
    check seqOf(r).valid
    check verifyEvidenceSeq(r, [h.credentialHost], [h.attestationKey]).ok
    check not fileExists(key)             # nothing minted in its place
    writeFile(key, keyBytes)
    setFilePermissions(key, {fpUserRead, fpUserWrite})
    # Without the certificate there is no id: the record ships unnumbered,
    # saying why, and no credential is created.
    let cert = h.site.credentialCert
    let certBytes = readFile(cert)
    removeFile(cert)
    check credentialHostIdOf(cert) == ""
    h.writeOne()
    r = outboxRecords(h.site.outbox)[^1][1]
    check not seqOf(r).present
    check "no sink credential" in r.field(EvidenceSeqErrorField)
    check not fileExists(cert)
    writeFile(cert, certBytes)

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

  proc plant(dir, name: string; r: EvidenceRecord) =
    createDir(dir)
    writeFile(dir / name, cast[string](encodeEvidenceRecord(r)))

  proc legacySiteOf(h: HostFixture; name: string): ShipSite =
    ## ``h``'s shipping site with an outbox from before decision 181, as
    ## the privileged harvest sees it.
    result = h.site
    result.legacyOutbox = h.root / name / "outbox"
    result.legacyStateDir = h.root / name / "state"
    createDir(result.legacyOutbox)

  test "the harvest numbers only what each source may write, and sets the rest aside":
    # The egress check's own records, and what a compromised egress check
    # (uid 0, its drop directory and the records directory writable) can
    # also leave there: a deploy-agent tick heartbeat claiming the highest
    # floor, and one of its own detections with an evidenceSeqLast of its
    # choosing.
    let drop = h.root / "egress-drop-allow"
    var egress = h.evidence
    egress.outbox = drop
    egress.numbering.dir = ""
    recordEgressCheck(EgressCheck(present: true, control: "tripped",
      refused: @[("192.0.2.9", 1'i64)], fresh: @[("192.0.2.9", 1'i64)]),
      egress, 30_000)
    let own = outboxRecords(drop).len
    plant(drop, "00000000000000000001-1-tick.evr", newEvidenceRecord(
      ecHeartbeat, "addon-agent-tick", "", [("kind", "tick"),
      ("target", "t-forged"), ("floor", $high(uint64)),
      ("appliedSequence", $high(uint64))], nowMs = nowMs()))
    plant(drop, "00000000000000000002-1-egress-refused.evr", newEvidenceRecord(
      ecDetection, "addon-egress", "egress-refused", [("message", "x"),
      (EvidenceSeqLastField, "999")], nowMs = nowMs()))
    let before = outboxRecords(h.site.outbox).len
    let got = harvestDropEntries(drop, h.site.outbox,
                                 numbering = h.site.numbering)
    check got.moved == own
    check got.asideNames.len == 2
    var recs = outboxRecords(h.site.outbox)[before .. ^1]
    check recs.len == own
    for (_, r) in recs:
      check r.detector == "addon-egress"
      check r.field(EvidenceSeqSourceField) == "egress-check"
      check r.field(EvidenceSeqLastField) == ""
      check verifyEvidenceSeq(r, [h.credentialHost], [h.attestationKey]).ok
    var aside = 0
    for kind, _ in walkDir(dropAsideDir(drop)): inc aside
    check aside == 2                      # kept for the operator, unshipped
    check outboxRecords(drop).len == 0
    # The earlier outbox: any of the add-on's detectors (an earlier engine's
    # units write them all there), marked as harvested; not a detector the
    # add-on does not have, and not a record carrying a number of its own.
    let s = legacySiteOf(h, "legacy-allow")
    plant(s.legacyOutbox, "00000000000000000003-1-tick.evr", newEvidenceRecord(
      ecHeartbeat, "addon-agent-tick", "", [("kind", "tick"),
      ("target", "t-forged"), ("floor", "7")], nowMs = nowMs()))
    plant(s.legacyOutbox, "00000000000000000004-1-x.evr", newEvidenceRecord(
      ecDetection, "no-such-detector", "x", [("message", "x")],
      nowMs = nowMs()))
    plant(s.legacyOutbox, "00000000000000000005-1-store.evr", newEvidenceRecord(
      ecDetection, "addon-store", "store-digest-mismatch",
      [("message", "x"), (EvidenceSeqField, "7")], nowMs = nowMs()))
    let n0 = outboxRecords(h.site.outbox).len
    let m = moveLegacyShipState(s)
    check m.entries.asideNames.len == 2
    recs = outboxRecords(h.site.outbox)[n0 .. ^1]
    check recs.len == 1
    check recs[0][1].detector == "addon-agent-tick"
    check recs[0][1].field(EvidenceSeqSourceField) == "legacy-outbox"
    check verifyEvidenceSeq(recs[0][1], [h.credentialHost],
                            [h.attestationKey]).ok

  test "harvested entries are named in the order of their numbers":
    # Queued records first; then drop entries whose names (the egress
    # check's write times) are older than theirs.
    h.writeOne()
    h.writeOne()
    let drop = h.root / "egress-drop-order"
    var egress = h.evidence
    egress.outbox = drop
    egress.numbering.dir = ""
    recordEgressCheck(EgressCheck(present: true, control: "tripped",
      refused: @[("192.0.2.10", 1'i64)], fresh: @[("192.0.2.10", 1'i64)]),
      egress, 30_000)
    var i = 0
    for (p, _) in outboxRecords(drop):
      inc i
      moveFile(p, drop / (align($i, 20, '0') & "-1-old.evr"))
    discard harvestDropEntries(drop, h.site.outbox,
                               numbering = h.site.numbering)
    let ns = outboxRecords(h.site.outbox).filterIt(seqOf(it[1]).present).
      mapIt(seqOf(it[1]).n)
    check ns.len >= 2 + i
    check ns == ns.sorted()               # the outbox ships in name order

  test "a record the harvest numbered never carries the floor":
    # A tick heartbeat planted in the earlier outbox (which the egress
    # check can write) is numbered by the harvest, marked, and shipped --
    # and neither the sink's export nor the host's check takes a floor
    # from it.
    let s = legacySiteOf(h, "legacy-floor")
    plant(s.legacyOutbox, "00000000000000000001-1-tick.evr", newEvidenceRecord(
      ecHeartbeat, "addon-agent-tick", "", [("kind", "tick"),
      ("target", "t-harvested"), ("floor", $high(uint64))], nowMs = nowMs()))
    discard moveLegacyShipState(s)
    h.ship()
    let shipped = sink.entries.filterIt(it.kind == ekRecord and
      it.record.field("target") == "t-harvested")
    check shipped.len == 1
    check shipped[0].record.field(EvidenceSeqSourceField) == "legacy-outbox"
    check verifyEvidenceSeq(shipped[0].record, [h.credentialHost],
                            [h.attestationKey]).ok
    let x = floorExportFor(sink.storeDir, @[enrolled(h)], h.credentialHost,
                           "t-harvested")
    check not x.found
    let fr = FloorRecord(hostId: $shipped[0].senderHostId,
      sinkSeq: shipped[0].seq, body: shipped[0].body,
      record: shipped[0].record)
    expect FloorRecordError:
      discard verifyFloorRecord(fr, "t-harvested", [h.attestationKey])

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

  test "an unmarked host is judged as before, and never called complete":
    # Without a mark the check still raises what it sees, but cannot claim
    # completeness: what the shipping unit did before the first number it
    # let through does not show.
    var um = newHost(root, "unmarked-numbered", sink)
    um.withSequence()
    sink.enrol(um)
    for i in 0 .. 2: um.writeOne()
    um.ship()
    let r = runCheck(sink, @[um], PastBound)
    check seqAlerts(r, um).len == 0
    check seqStatus(r, um) == "not-numbered"
    check r.statuses.anyIt(it.host == um.credentialHost and
      it.detector == "evidence-seq" and "not complete" in it.detail)
    um.writeOne()
    um.writeOne()
    um.dropNumber(4)
    um.ship()
    let g = runCheck(sink, @[um], PastBound)
    check seqAlerts(g, um).mapIt(it.trigger) == @["evidence-seq-skipped"]
    check seqStatus(g, um) == "incomplete"

  test "a host none of whose records is numbered is not judged":
    var pre = newHost(root, "pre-sequence", sink)
    sink.enrol(pre)
    pre.writeOne()
    pre.ship()
    let r = runCheck(sink, @[pre], PastBound)
    check seqAlerts(r, pre).len == 0
    check seqStatus(r, pre) == "not-numbered"

  test "a marked host whose shipping unit strips every number is reported":
    # Compromised before the host's first numbered record reached the
    # sink: it strips the number off every record, so none is ever
    # numbered at the sink, and it could then drop any of them unseen.
    var bare = newHost(root, "stripped-from-the-start", sink)
    bare.withSequence()
    sink.enrol(bare)
    for i in 0 .. 2: bare.writeOne()
    check outboxRecords(bare.site.outbox).allIt(seqOf(it[1]).present)
    bare.stripNumbers()
    bare.ship()
    check not sink.entries.anyIt(it.kind == ekRecord and
      $it.senderHostId == bare.credentialHost and seqOf(it.record).present)
    # Marked: the first record is already a finding, one alert per run.
    let r = checkHosts(sink, @[bare.enrolled(some(1'u64))], PastBound)
    let a = seqAlerts(r, bare)
    check a.mapIt(it.trigger) == @["evidence-seq-unnumbered"]
    check seqStatus(r, bare) == "incomplete"
    # Unmarked: not judged, and the status says so rather than complete.
    let u = checkHosts(sink, @[bare.enrolled()], PastBound)
    check seqAlerts(u, bare).len == 0
    check seqStatus(u, bare) == "not-numbered"
    check u.statuses.anyIt(it.host == bare.credentialHost and
      it.detector == "evidence-seq" and "not judged" in it.detail)

  test "--update-hosts writes the numbered@ mark once, and never moves it":
    var tofu = newHost(root, "tofu", sink)
    tofu.withSequence()
    sink.enrol(tofu)
    for i in 0 .. 2: tofu.writeOne()
    # Number 1 is held back (a retry still pending): the first run sees 2.
    var held: tuple[path, bytes: string]
    for (p, r) in outboxRecords(tofu.site.outbox):
      if seqOf(r).n == 1: held = (p, readFile(p))
    removeFile(held.path)
    tofu.ship()
    let firstSeq = sink.entries.filterIt(it.kind == ekRecord and
      $it.senderHostId == tofu.credentialHost).mapIt(it.seq).min
    let first = enrolFromStore(@[tofu.enrolled()], sink.storeDir)
    check first.changed
    check first.hosts[0].numberedFrom == some(2'u64)
    check first.hosts[0].numberedSince == some(firstSeq)
    check (" numbered@2:" & $firstSeq) in renderHosts(first.hosts)
    # Number 1 arrives: lower than the mark, which stays.
    writeFile(held.path, held.bytes)
    tofu.ship()
    let again = enrolFromStore(first.hosts, sink.storeDir)
    check not again.changed
    check again.hosts[0].numberedFrom == some(2'u64)
    check again.hosts[0].numberedSince == some(firstSeq)
    # An operator's mark is kept, higher or lower than what the store
    # shows; only the sink sequence of the first record is added, once.
    for hand in [1'u64, 7'u64]:
      let handSet = enrolFromStore(@[tofu.enrolled(some(hand))],
                                   sink.storeDir)
      check handSet.changed
      check handSet.hosts[0].numberedFrom == some(hand)
      check handSet.hosts[0].numberedSince == some(firstSeq)
      let kept = enrolFromStore(@[tofu.enrolled(some(hand), some(3'u64))],
                                sink.storeDir)
      check not kept.changed
      check kept.hosts[0].numberedFrom == some(hand)
      check kept.hosts[0].numberedSince == some(3'u64)
    # A host with nothing numbered gets no mark.
    var plain = newHost(root, "tofu-plain", sink)
    sink.enrol(plain)
    plain.writeOne()
    plain.ship()
    let unmarked = enrolFromStore(@[plain.enrolled()], sink.storeDir)
    check unmarked.hosts[0].numberedFrom.isNone

  test "a re-keyed host's successor inherits the numbered@ mark":
    # One machine, one counter: the successor continues the numbers its
    # predecessor's key signed, and its stream is both ids' records. A
    # shipping unit compromised from the start strips every number under
    # both credentials: only the mark, carried over, makes that a finding.
    var pred = newHost(root, "rekey-old", sink)
    pred.withSequence()
    sink.enrol(pred)
    var succ = newHost(root, "rekey-new", sink)
    succ.withSequence()
    succ.evidence.numbering.dir = pred.evidence.numbering.dir
    succ.site.numbering.dir = pred.evidence.numbering.dir
    sink.enrol(succ)
    pred.writeOne()
    pred.writeOne()
    pred.stripNumbers()
    let hv = KeyHandover(host: "rekey-old", oldKey: pred.attestationKey,
      newKey: succ.attestationKey, newCredentialHost: succ.credentialHost,
      atMs: nowMs())
    let signed = signHandover(hv, pred.evidence.attestationKey)
    writeOutboxRecord(pred.site.outbox, newEvidenceRecord(ecAudit, $edKeys,
      "rekey-handover", [("handover", signed.statement),
      ("handoverSignature", signed.signature)], nowMs = nowMs()), "handover")
    pred.ship()
    let followed = enrolFromStore(@[pred.enrolled(some(1'u64))], sink.storeDir)
    check followed.hosts.len == 2
    if followed.hosts.len == 2:
      check followed.hosts[0].successor == succ.credentialHost
      check followed.hosts[1].hostId == succ.credentialHost
      check followed.hosts[1].numberedFrom == some(1'u64)
      succ.writeOne()
      succ.stripNumbers()
      succ.ship()
      # The mark as --update-hosts copied it, and only on the retired
      # predecessor's line (a hosts file from before the copy, or a re-key
      # by hand): either way the successor's stream is judged.
      var onlyPred = followed.hosts
      onlyPred[1].numberedFrom = none(uint64)
      onlyPred[1].numberedSince = none(uint64)
      for hosts in [followed.hosts, onlyPred]:
        let r = checkHosts(sink, hosts, PastBound)
        check seqAlerts(r, succ).mapIt(it.trigger) ==
          @["evidence-seq-unnumbered"]
        check seqStatus(r, succ) == "incomplete"
      # Neither line marked: not judged.
      var neither = onlyPred
      neither[0].numberedFrom = none(uint64)
      neither[0].numberedSince = none(uint64)
      let u = checkHosts(sink, neither, PastBound)
      check seqAlerts(u, succ).len == 0
      check seqStatus(u, succ) == "not-numbered"

  sink.server.stop()

suite "the numbered@ mark and the sink's retention":
  # Tiny segments and a one-second retention, so retention deletes the
  # records of a host enrolled early, and a host enrolled after it shows
  # whether the check still expects its first records.
  let sink = startSink(root / "retention", segmentMaxEntries = 4,
                       retentionSeconds = 1)
  var early = newHost(root, "early", sink)
  early.withSequence()
  sink.enrol(early)
  for i in 0 .. 5:
    early.writeOne()
    early.ship()
  let earlyMark = enrolFromStore(@[early.enrolled()], sink.storeDir).hosts[0]
  sleep(2500)
  let deleted = sink.server.store.enforceRetention()
  early.writeOne()
  early.ship()
  # Enrolled after retention ran: numbered@1 by hand, and its shipping
  # unit drops its first two records.
  var late = newHost(root, "late", sink)
  late.withSequence()
  sink.enrol(late)
  for i in 0 .. 4: late.writeOne()
  late.dropNumber(1)
  late.dropNumber(2)
  late.ship()
  proc lowestOf(h: HostFixture): uint64 =
    sink.entries.filterIt(it.kind == ekRecord and
      $it.senderHostId == h.credentialHost and
      seqOf(it.record).present).mapIt(seqOf(it.record).n).min

  test "retention deleted the early host's first numbers (the premise)":
    check deleted > 0
    check earlyMark.numberedFrom == some(1'u64)
    check earlyMark.numberedSince.isSome
    check lowestOf(early) > 1'u64
    check lowestOf(late) == 3'u64

  test "a marked host's first records dropped after retention ran for others are reported":
    let r = checkHosts(sink, @[late.enrolled(some(1'u64))], PastBound)
    let a = seqAlerts(r, late)
    check a.mapIt(it.trigger) == @["evidence-seq-skipped"]
    check a.len == 1 and "incomplete from number 1 on" in a[0].detail
    check seqStatus(r, late) == "incomplete"

  test "a marked host whose own records retention deleted is judged from the lowest retained":
    # The mark --update-hosts wrote before retention names the sink
    # sequence of its first record, inside the deleted range: numbers
    # below the lowest retained went with those records, not a drop.
    let r = checkHosts(sink, @[earlyMark], PastBound)
    check seqAlerts(r, early).len == 0
    check seqStatus(r, early) == "complete"
    # A mark without that sequence cannot tell: it keeps expecting from 1
    # (a false alarm after retention, never a silent hole).
    let h = checkHosts(sink, @[early.enrolled(some(1'u64))], PastBound)
    check seqAlerts(h, early).mapIt(it.trigger) == @["evidence-seq-skipped"]
    # Unmarked, as before the mark: the lowest received is the start.
    check seqAlerts(checkHosts(sink, @[early.enrolled()], PastBound),
                    early).len == 0

  sink.server.stop()

suite "the evidence-seq status":
  test "a marked host from which no number was received is not complete":
    let r = checkEvidenceSequence("h", newSeq[EvidenceEntry](),
      ["a".repeat(64)], ["b".repeat(64)], nowMs(), PastBound,
      mark = some(1'u64))
    check r.alerts.len == 0
    check r.status.status == "none-received"
    let unmarked = checkEvidenceSequence("h", newSeq[EvidenceEntry](),
      ["a".repeat(64)], ["b".repeat(64)], nowMs(), PastBound)
    check unmarked.status.status == "not-numbered"

suite "the hosts file's numbered@ mark":
  let id = "ab".repeat(32)
  let succ = "cd".repeat(32)

  test "round trip with and without the mark; older lines parse unchanged":
    let old = parseHosts(id & " t1 04aa g0 retired@5:" & succ & "\n")
    check old[0].numberedFrom.isNone and old[0].numberedSince.isNone
    check old[0].attestationKey == "04aa" and old[0].generation0 == "g0"
    check parseHosts(renderHosts(old)) == old
    check renderHosts(old).splitLines().filterIt(not it.startsWith("#")).allIt(
      "numbered@" notin it)
    for line in [id & " t1 04aa g0 numbered@1",
                 id & " numbered@1 t1 04aa g0",
                 id & " t1 numbered@1 04aa g0"]:
      let h = parseHosts(line)
      check h[0].numberedFrom == some(1'u64)
      check h[0].numberedSince.isNone
      check h[0].target == "t1" and h[0].attestationKey == "04aa" and
        h[0].generation0 == "g0"
      check parseHosts(renderHosts(h)) == h
    let full = parseHosts(id & " - - - retired@0:" & succ &
                          " numbered@12:345\n")
    check full[0].numberedFrom == some(12'u64)
    check full[0].numberedSince == some(345'u64)
    check full[0].retiredAt == some(0'u64)
    check parseHosts(renderHosts(full)) == full

  test "a malformed numbered@ value is refused":
    for bad in ["numbered@", "numbered@x", "numbered@0", "numbered@-1",
                "numbered@1:", "numbered@1:x", "numbered@1 numbered@2"]:
      checkpoint bad
      expect EvidenceCheckError:
        discard parseHosts(id & " t1 " & bad & "\n")

removeDir(root)
