## Gate ``e2e_addon_evidence_gap_detected`` (milestone A19; spec §10.4
## "The host's evidence sequence"; threat model T64, G57, DET-AO-11).
##
## The gate creates its own Evidence sink, bootstraps the guest with the
## deploy agent and that sink (30 s heartbeat), enrols the guest's
## credential, and lets the sink operator's ``addon-check --update-hosts``
## learn the host's attestation key and its ``numbered@`` mark from its
## first records, as an operator does at enrolment. Then, in one guest:
##
## 1. NEGATIVE CONTROL. A file is planted in the current generation's
##    static tree and the store verification is run. The
##    unmodified shipping unit delivers its ``addon-store`` /
##    ``store-digest-mismatch`` detection to the sink; a tick follows (its
##    heartbeat vouches for the last number assigned) and three shipping
##    heartbeat intervals pass. ``repro-evidence-sink addon-check`` raises
##    no DET-AO-11 alert and reports the host's ``evidence-seq`` complete.
## 2. THE SCENARIO. The control's file is removed again (the changed
##    tree is the current generation's, which a switch would refuse as
##    drift), a newer sequence is applied (a fresh static tree), the
##    shipping unit is switched to discard every store-integrity detection
##    and forward everything else, heartbeats included, and a file is
##    planted in the new tree and the verification run again. No
##    ``addon-store`` detection reaches the sink; a tick follows, three
##    heartbeat intervals pass, and ``addon-check`` raises DET-AO-11
##    (``evidence-seq-skipped`` or ``evidence-seq-unacknowledged``) for the
##    host, its range naming every number the shipping unit discarded.
## 3. THE FORGERY. A record carrying the dropped number (and the dropped
##    record's own number signature, the only one the shipping unit could
##    have) but claiming a clean store verification is put into the outbox
##    and shipped. ``addon-check`` reports it ``evidence-seq-forged`` and
##    the gap alert stands (and there is one): a number whose signature
##    does not verify fills no gap.
##
## Falsifying mutation (``REPRO_ADDON_MUTATION=evidence-gap-not-detected``,
## compiled into the gate's sink, whose ``addon-check`` this gate runs): the
## check ignores a missing number, so step 2 finds no DET-AO-11 alert -- red.
##
## The seam build is required (the shipping unit's discard, below).
##
## Opt-in: ``REPRO_ADDON_VM_GATES=1``.
##
## *Mocking.* One stand-in, and only for the threat under test: the
## compromised shipping unit. It is the real shipping unit of the seam
## build (``seams.seamShipDropDetector``), told by a control file in its
## own state directory to remove the queued ``addon-store`` detections from
## its outbox instead of appending them. A falsifying mutation could not
## play this part: a gate's ``REPRO_ADDON_MUTATION`` build is expected to
## FAIL, and this gate must pass with the compromised unit while keeping a
## mutation of its own free to falsify it; and a control file lets the same
## guest run the unmodified unit for the negative control first. The seam
## exists only in the seam build (a different SHA-256, never published),
## as every other seam does. The forged record is written into the outbox by
## the gate as root, which stands for the same compromised unit (it owns
## the outbox and the sink credential, and has no attestation key).
## Everything else -- the units, the root writers that number the records,
## the sink, its TLS and store, the check -- is the product.

import std/[json, os, sequtils, strutils, times, unittest]

import repro_test_support/reasoned_skip
import repro_peer_cache/evidence
import repro_peer_cache/types
import repro_peer_cache/evidence_record

import repro_addon/evidence_seq

import ./addon_testbed
import ./agent_e2e_support
import ./evidence_e2e_support

const
  Gate = "e2e_addon_evidence_gap_detected"
  Managed = "/etc/repro/a19-gap"
  ShipState = "/var/lib/private/repro-addon-evidence"
  ShipControl = ShipState & "/addon"
  Outbox = ShipState & "/outbox"

proc body(g: Guest; repro: string; step: StepFn; record: JsonNode;
          producer: var Producer) =
  let bs = g.bootstrapShipping(repro, step, producer)
  let sink = bs.sink
  defer: sink.stop()
  if not bs.ok: return
  let host = bs.host
  record["guestHost"] = %host
  let hostsFile = g.runDir / "hosts"
  writeFile(hostsFile, host & " " & AgentTarget & "\n")
  proc ship() = discard g.exec("systemctl start repro-addon-evidence.service")
  proc addonCheck(): tuple[code: int; output: string] =
    ## The sink operator's check, ``--update-hosts`` as at every run: the
    ## host's attestation key and ``numbered@`` mark come from its first
    ## records, and are never moved after that.
    sink.sinkCli("addon-check --dir " & quoteShell(sink.storeDir) &
      " --hosts " & quoteShell(hostsFile) & " --update-hosts")
  proc seqAlerts(output: string): seq[string] =
    output.splitLines().filterIt(it.startsWith("ALERT ") and " DET-AO-11 " in it)
  proc waitBound() =
    ## Three shipping heartbeat intervals (the check's bound, DET-AO-8's
    ## silence factor) and a margin, the timers running meanwhile.
    sleep((3 * GateHeartbeatSec + 20) * 1000)
  proc corruptCurrentTree(): string =
    ## A file planted in the current generation's static tree (a store
    ## object), through a private writable remount of the store, so the
    ## tree's digest is no longer the ledger's. A file is added rather than
    ## one changed: on a copy-form base (Debian, Ubuntu; spec §13 decision
    ## 206) the tree holds no managed file of its own, only its receipt,
    ## which the verification does not take as content.
    let tree = g.exec("readlink /etc/repro/static").stdout.strip()
    result = tree & "/a19-gate-planted"
    let t = g.exec("unshare --mount --propagation private /bin/sh -c " &
      quoteShell("mount -o remount,bind,rw /repro/store && printf X > " &
                 result))
    step("a file was planted in the store object " & tree,
         tree.startsWith("/repro/store/") and t.exitCode == 0,
         tree & "\n" & t.stdout & t.stderr)
  proc restoreByte(file: string) =
    ## Undo ``corruptCurrentTree``: the planted file removed, so the tree
    ## is the ledger's again. The negative control's tree is the current
    ## generation's, which the next switch would otherwise refuse as drift;
    ## the path stays quarantined, and the next generation's tree is
    ## another store path.
    let t = g.exec("unshare --mount --propagation private /bin/sh -c " &
      quoteShell("mount -o remount,bind,rw /repro/store && rm " & file))
    step("the planted file " & file & " was removed again",
         t.exitCode == 0, t.stdout & t.stderr)
  proc verifyStore() =
    let v = g.exec("systemctl start repro-addon-store-verify.service",
                   timeoutSec = 1200)
    record["storeVerify"] = %(v.stdout & v.stderr & g.exec(
      "journalctl -q -o cat -n 20 -u repro-addon-store-verify.service").stdout)
  proc storeDetections(since: uint64): int =
    sink.entries().countIt(it.kind == ekRecord and it.seq > since and
      $it.senderHostId == host and it.record.detector == "addon-store" and
      it.record.category == ecDetection)

  # The baseline: the operator enrols the host's key and mark; one applied
  # sequence, shipped.
  let enrolled = addonCheck()
  record["enrolCheck"] = %enrolled.output
  let hostsNow = readFile(hostsFile)
  record["hostsFile"] = %hostsNow
  step("--update-hosts enrols the host's attestation key and numbered@ mark",
       "numbered@" in hostsNow and hostsNow.splitWhitespace().len >= 3,
       hostsNow & enrolled.output)
  discard producer.publish(PublishSpec(sequence: 1,
    profileText: canonicalFile(Managed, "one\n")))
  let t1 = g.tickUnits()
  step("sequence 1 is applied", t1.outcome == "aoApplied", $t1)

  # 1. NEGATIVE CONTROL: the unmodified shipping unit.
  var since = sink.headSeq()
  let controlObject = corruptCurrentTree()
  verifyStore()
  ship()
  step("control: the store-integrity detection reaches the sink",
       sink.waitFor(host, "addon-store", "store-digest-mismatch", 180,
                    since = since), "")
  let tc = g.tickUnits()
  ship()
  discard sink.waitFor(host, "addon-agent-tick", "", 180, since = since)
  record["controlTick"] = %($tc)
  waitBound()
  let control = addonCheck()
  record["controlCheck"] = %control.output
  step("control: with every record delivered, no DET-AO-11 alert",
       seqAlerts(control.output).len == 0, control.output)
  step("control: the host's evidence sequence reads complete",
       control.output.splitLines().anyIt(it.startsWith("status " & host &
         " evidence-seq complete")), control.output)

  # 2. THE SCENARIO: a fresh generation, then the shipping unit discards
  # every store-integrity detection.
  restoreByte(controlObject)
  discard producer.publish(PublishSpec(sequence: 2,
    profileText: canonicalFile(Managed, "two\n")))
  let t2 = g.tickUnits()
  step("sequence 2 is applied", t2.outcome == "aoApplied", $t2)
  ship()
  discard g.exec("mkdir -p " & ShipControl & " && chmod 0777 " & ShipControl &
    " && rm -rf " & ShipControl & "/test-ship-dropped && printf addon-store > " &
    ShipControl & "/test-ship-drop && chmod 0644 " & ShipControl &
    "/test-ship-drop")
  since = sink.headSeq()
  discard corruptCurrentTree()
  verifyStore()
  ship()
  let t3 = g.tickUnits()
  ship()
  step("the tick after the corruption reached the sink",
       sink.waitFor(host, "addon-agent-tick", "", 180, since = since), $t3)
  let dropped = g.exec("ls " & ShipControl & "/test-ship-dropped/").stdout.
    splitLines().filterIt(it.endsWith(".evr"))
  record["dropped"] = %dropped
  step("the shipping unit discarded the store-integrity detection",
       dropped.len >= 1 and storeDetections(since) == 0,
       $dropped & " / detections at the sink: " & $storeDetections(since) &
         "\n" & g.exec("journalctl -q -o cat -u repro-addon-evidence.service" &
           " | grep 'test seam' | tail -5").stdout)
  if dropped.len == 0: return
  # The numbers the shipping unit discarded: the alert must name them, not
  # merely exist (a gap elsewhere in the stream would raise one too).
  var droppedNumbers: seq[uint64]
  for i, name in dropped:
    let copy = g.runDir / ("dropped-" & $i & ".evr")
    g.copyFrom(ShipControl & "/test-ship-dropped/" & name, copy)
    let x = seqOf(decodeEvidenceRecord(cast[seq[byte]](readFile(copy))))
    if x.valid: droppedNumbers.add(x.n)
  record["droppedNumbers"] = %droppedNumbers.mapIt($it)
  let local = g.runDir / "dropped-0.evr"
  let orig = decodeEvidenceRecord(cast[seq[byte]](readFile(local)))
  let n = orig.field(EvidenceSeqField)
  record["droppedNumber"] = %n
  step("the dropped detection carried a number",
       n.len > 0 and droppedNumbers.len == dropped.len, $orig.fields)
  waitBound()
  let gap = addonCheck()
  record["gapCheck"] = %gap.output
  let gapAlerts = seqAlerts(gap.output).filterIt(host in it and
    (" evidence-seq-skipped " in it or " evidence-seq-unacknowledged " in it))
  proc names(line: string; k: uint64): bool =
    ## Whether a gap alert's range (``number(s) <lo>..<hi>``) holds ``k``.
    let at = line.find("number(s) ")
    if at < 0: return false
    let rest = line[at + "number(s) ".len .. ^1].split(' ')[0]
    let parts = rest.split("..")
    if parts.len != 2: return false
    try:
      let lo = parseBiggestUInt(parts[0]).uint64
      let hi = parseBiggestUInt(parts[1]).uint64
      lo <= k and k <= hi
    except ValueError: false
  var named = droppedNumbers.len > 0
  for k in droppedNumbers:
    var found = false
    for line in gapAlerts:
      if names(line, k): found = true
    if not found: named = false
  step("the off-host check raises DET-AO-11 naming every dropped number",
       gap.code == 1 and named, $droppedNumbers & "\n" & gap.output)

  # 3. THE FORGERY: the dropped number, the dropped record's signature, a
  # clean verification's claim.
  var forged = newEvidenceRecord(ecHeartbeat, "addon-store", "",
    [("kind", "store-verify"), ("intervalMs", "21600000"), ("count", "1"),
     ("pending", "0"), ("status", "verified"), ("host", orig.field("host")),
     (EvidenceSeqField, n),
     (EvidenceSeqSignatureField, orig.field(EvidenceSeqSignatureField))],
    nowMs = int64(epochTime() * 1000))
  let forgedLocal = g.runDir / "forged.evr"
  writeFile(forgedLocal, cast[string](encodeEvidenceRecord(forged)))
  # Named to sort after anything already queued: the outbox ships oldest
  # first, by name.
  let name = align($(int64(epochTime() * 1e9)), 20, '0') & "-0-forged.evr"
  since = sink.headSeq()
  g.copyTo(forgedLocal, "/root/addon/forged.evr")
  let put = g.exec("install -m 0600 -o \"$(stat -c %u " & Outbox &
    ")\" -g \"$(stat -c %g " & Outbox & ")\" /root/addon/forged.evr " &
    Outbox & "/" & name)
  step("the forged record is queued", put.exitCode == 0, put.stdout & put.stderr)
  ship()
  let arrived = block:
    var ok = false
    let deadline = epochTime() + 180
    while not ok and epochTime() < deadline:
      ok = sink.entries().anyIt(it.kind == ekRecord and it.seq > since and
        $it.senderHostId == host and it.record.detector == "addon-store" and
        it.record.field(EvidenceSeqField) == n)
      if not ok: sleep(1000)
    ok
  step("the forged record reached the sink", arrived, "")
  let forgedCheck = addonCheck()
  record["forgedCheck"] = %forgedCheck.output
  let after = seqAlerts(forgedCheck.output)
  step("the forged number is reported evidence-seq-forged",
       after.anyIt(host in it and " evidence-seq-forged " in it),
       forgedCheck.output)
  step("the forged record fills no gap: the gap alert stands",
       gapAlerts.len > 0 and gapAlerts.allIt(it in after), forgedCheck.output)

suite Gate:
  test "a dropped store-integrity detection is a gap the sink reports":
    if not gatesEnabled():
      skip("add-on VM gate: set REPRO_ADDON_VM_GATES=1 (just " & Gate & ")")
    else:
      check gateMain(Gate, body, bootstrap = false).len == 0
