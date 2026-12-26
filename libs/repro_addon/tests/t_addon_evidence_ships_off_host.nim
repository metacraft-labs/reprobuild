## The add-on's evidence leaves the host (spec §10.4; DET-5, DET-6,
## EVID-2; threat model G22): a record is written locally and to the
## outbox, the shipping run appends the outbox to the Evidence sink in
## order and deletes an entry only once the sink acknowledged it; while the
## sink is unreachable every entry stays queued and the run does not fail;
## the run heartbeats with the boot id and dpkg's last run; the apt hook
## wrapper's own events become records; a host bootstrapped without a sink
## writes local records only and never an outbox entry.
##
## The ALPM hook's log is an evidence input exactly as the apt hook's is
## (spec §7.8; milestone AR7): a pacman transaction whose verification
## fails leaves the wrapper's line in the ALPM hook's log; the shipping run
## harvests it into a numbered, signed DET-AO-6 record and ships it; the
## host's whole state directory is then destroyed before any next apply,
## and the finding is in the sink, verified by the off-host check. The
## deploy agent's cursor and the harvest each read the ALPM hook's log from
## a cursor of its own, across a rotation, beside the apt hook's.
##
## Falsifying builds: ``check-ignores-ship-delay`` -- a stalled shipping
## unit reads as live (the stall step goes red); ``ship-deletes-before-ack`` -- entries are deleted as
## soon as they are handed to the appender, so a run against an
## unreachable sink loses them; the "stays queued" step goes red;
## ``harvest-apt-hook-only`` -- the deploy agent's cursor and the harvest
## read only the apt hook's log, so the three ALPM cases go red (the
## finding is missing from the sink and from the agent's report).
##
## Mocks: none (see ``addon_evidence_fixture``). The verification the ALPM
## hook bounds is a stand-in script, as in ``t_addon_alpm_and_omarchy_hooks``:
## what is under test is what the wrapper records and where it goes; the
## wrapper is generation 0's own command, run with ``/bin/sh -c`` as libalpm
## runs it.

import std/[options, os, osproc, sequtils, strutils, times, unittest]

import repro_peer_cache/evidence
import repro_peer_cache/types

import repro_addon/evidence as addonEvidence
import repro_addon/evidence_check
import repro_addon/evidence_ship
from repro_addon/apt_hook import hookEventsSinceAll, appendEventLog,
  rotateEventLog, AptHookCursorName, AlpmHookCursorName
from repro_addon/evidence_seq import verifyEvidenceSeq,
  EvidenceSeqField, EvidenceSeqLastField, EvidenceSeqSourceField
from repro_addon/evidence_sink_cli import sinkHostOf
from repro_addon/floor_record import floorCarrierRefusal
from repro_addon/generation0 import boundedHookCommand, AlpmBoundedHook,
  AlpmHookLogPath, AptHookLogPath

import ./addon_evidence_fixture

let root = getTempDir() / ("addon-evidence-ship-" & $getCurrentProcessId())
removeDir(root)
createDir(root)

proc records(sink: SinkFixture; detector: string): seq[EvidenceEntry] =
  for e in sink.entries():
    if e.kind == ekRecord and e.record.detector == detector: result.add(e)

template withHost(caseName: string; reachable: bool; body: untyped) =
  ## A sink and a host of the case's own. Each case runs in a process of its
  ## own, so none may rely on a sink, an outbox or a cursor another case
  ## left: a case that needs an earlier step takes it itself.
  block:
    let sink {.inject.} = startSink(root / caseName)
    var h {.inject.} = newHost(root / caseName, "host-a", sink,
      endpoint = (if reachable: sink.endpoint
                  else: "127.0.0.1:" & $closedPort()))
    sink.enrol(h)
    try:
      body
    finally:
      sink.server.stop()

proc tool(name: string): string =
  result = findExe(name, followSymlinks = false)
  doAssert result.len > 0, name & " is not on PATH"

proc numbered(h: var HostFixture) =
  ## The host's evidence counter, as bootstrap leaves it (absent until the
  ## first record): the privileged harvest numbers what it takes.
  let nb = EvidenceNumbering(dir: h.root / "evidence-seq",
    attestationKey: h.evidence.attestationKey,
    credentialCert: h.site.credentialCert, credentialKey: h.site.credentialKey)
  h.evidence.numbering = nb
  h.site.numbering = nb

proc pacmanTransaction(h: HostFixture; verifierBody: string): int =
  ## What pacman runs after a transaction: the ALPM hook's bounded command
  ## (generation 0's ``boundedHookCommand`` with the ALPM hook's names; only
  ## its tools, log and pid directory are the fixture's), with ``/bin/sh
  ## -c``, against a stand-in verification. Its exit code.
  let verifier = h.root / "verify-after-pacman"
  writeFile(verifier, "#!/bin/sh\n" & verifierBody & "\n")
  setFilePermissions(verifier, {fpUserRead, fpUserWrite, fpUserExec})
  let cmd = boundedHookCommand(verifier, AlpmBoundedHook, 10,
    h.site.alpmHookLog, tool("setsid"), "/nonexistent/logger", h.root)
  let p = startProcess(tool("sh"), args = ["-c", cmd],
                       options = {poParentStreams})
  defer: p.close()
  result = p.waitForExit()

proc queueTwo(h: HostFixture): string =
  ## The two detections the shipping cases send; the local record's path.
  result = recordEvidence(EvidenceEvent(detector: edApplyRefusal,
    category: ecDetection, trigger: "apply-refused",
    fields: @[("message", "first")]), h.evidence)
  discard recordEvidence(EvidenceEvent(detector: edRollback,
    category: ecDetection, trigger: "rolled-back",
    fields: @[("message", "second")]), h.evidence)

suite "evidence ships off-host":
  test "a record lands locally and in the outbox":
    withHost("local", reachable = false):
      let p = queueTwo(h)
      check fileExists(p)
      check "\"detector\": \"addon-apply-refusal\"" in readFile(p)
      check outboxEntries(h.site.outbox).len == 2

  test "an unreachable sink leaves every entry queued, and the run does not fail":
    withHost("unreachable", reachable = false):
      discard queueTwo(h)
      let r = runEvidenceShip(h.site, h.conf, "host-a")
      check r.shipped == 0
      check r.pending == 2
      check r.error.len > 0
      check outboxEntries(h.site.outbox).len == 2

  test "a reachable sink takes them in order, then the heartbeat; the outbox empties":
    withHost("reachable", reachable = true):
      discard queueTwo(h)
      writeFile(h.site.dpkgLog,
        "2026-11-04 10:00:00 startup archives unpack\n" &
        "2026-11-04 10:00:01 install foo:amd64 <none> 1.0\n" &
        "2026-11-04 10:05:00 startup packages configure\n")
      let r = runEvidenceShip(h.site, h.conf, "host-a")
      check r.error == ""
      check r.shipped == 2
      check r.heartbeat
      check outboxEntries(h.site.outbox).len == 0
      var order: seq[string]
      for e in sink.entries():
        if e.kind == ekRecord:
          check $e.senderHostId == h.credentialHost
          order.add(e.record.trigger & e.record.field("message"))
      check order.len >= 2
      if order.len >= 2:
        check order[0 .. 1] == @["apply-refusedfirst", "rolled-backsecond"]
      let beats = sink.records("addon-evidence-ship")
      check beats.len == 1
      if beats.len == 1:
        check beats[0].record.category == ecHeartbeat
        check beats[0].record.field("intervalMs") == "300000"
        check beats[0].record.field("bootId") == "boot-host-a"
        check beats[0].record.field("dpkgLastRun") == "2026-11-04 10:05:00"

  test "nothing queued and a recent heartbeat: the run sends nothing":
    withHost("idle", reachable = true):
      discard queueTwo(h)
      let first = runEvidenceShip(h.site, h.conf, "host-a")
      check first.shipped == 2 and first.heartbeat
      let before = sink.entries().len
      let r = runEvidenceShip(h.site, h.conf, "host-a")
      check r.shipped == 0 and not r.heartbeat
      check sink.entries().len == before

  test "the apt hook wrapper's events become DET-AO-6 records":
    withHost("apt-hook", reachable = true):
      writeFile(h.site.aptHookLog,
        "2026-11-04T10:06:00Z verify-timeout exit=137 timeout=60s\n" &
        "2026-11-04T10:07:00Z drift 1 finding(s)\n")
      let r = runEvidenceShip(h.site, h.conf, "host-a", forceHeartbeat = true)
      check r.hookEvents == 1
      var timeouts = 0
      for e in sink.records("addon-apt-hook"):
        if e.record.trigger == "verify-timeout" and
            e.record.category == ecDetection: inc timeouts
      check timeouts == 1
      # The cursor moved on: the same line is not reported twice.
      check runEvidenceShip(h.site, h.conf, "host-a").hookEvents == 0

  test "an ALPM hook finding reaches the sink though the host's state is then destroyed":
    withHost("alpm-hook-lost", reachable = true):
      numbered(h)
      # A pacman transaction that changes a managed object: the
      # verification finds it and fails before it can write its own record,
      # so the wrapper's line in the ALPM hook's log is the run's only
      # record.
      check pacmanTransaction(h, "echo 'changed: etcFile /etc/managed.conf'" &
        "\nexit 3") == 0
      check "verify-failed exit=3" in readFile(h.site.alpmHookLog)
      let r = runEvidenceShip(h.site, h.conf, "host-a", forceHeartbeat = true)
      check r.error == ""
      check r.hookEvents == 1
      check outboxEntries(h.site.outbox).len == 0
      # The host is lost before its next apply: its whole state goes.
      removeDir(h.root)
      check not dirExists(h.root)
      var found: seq[EvidenceRecord]
      for e in sink.records("addon-apt-hook"):
        if e.record.category == ecDetection and
            e.record.trigger == "verify-failed":
          found.add(e.record)
      check found.len == 1
      if found.len == 1:
        let f = found[0]
        check f.field("kind") == "alpm-hook-verify-failed"
        check "verify-failed exit=3" in f.field("message")
        check f.field(EvidenceSeqSourceField) == "alpm-hook-wrapper"
        check verifyEvidenceSeq(f, [h.credentialHost], [h.attestationKey]).ok
        # Never taken as a floor (a hook detection, and harvested).
        check floorCarrierRefusal(f, "t").len > 0
      let c = runEvidenceCheck(CheckInputs(storeDir: sink.storeDir,
        hosts: @[EnrolledHost(hostId: h.credentialHost,
          attestationKey: h.attestationKey, numberedFrom: some(1'u64))],
        nowMs: int64(epochTime() * 1000), silenceFactor: 3,
        sinkHostId: sinkHostOf(sink.storeDir)))
      checkpoint render(c)
      check c.alerts.anyIt(it.host == h.credentialHost and
        it.detector == "DET-AO-6" and it.trigger == "verify-failed" and
        "verify-failed exit=3" in it.detail)
      check not c.alerts.anyIt(it.host == h.credentialHost and
        it.detector == "DET-AO-11")

  test "the deploy agent's cursor reads the ALPM hook's log from a cursor of its own":
    let dir = root / "agent-cursor"
    createDir(dir)
    let apt = dir / "apt-hook.log"
    let alpm = dir / "alpm-hook.log"
    let cursors = dir / "agent-state"
    appendEventLog(apt, ["drift 1 finding(s)", "finding a"])
    appendEventLog(alpm, ["drift 1 finding(s)", "finding p"])
    var e = hookEventsSinceAll(cursors, apt, alpm)
    checkpoint e.join("\n")
    check e.len == 4
    if e.len == 4:
      check e[1].endsWith(" finding a") and not e[1].startsWith("alpm-hook: ")
      check e[2].startsWith("alpm-hook: ") and
        e[2].endsWith(" drift 1 finding(s)")
      check e[3].startsWith("alpm-hook: ") and e[3].endsWith(" finding p")
    check fileExists(cursors / AptHookCursorName)
    check fileExists(cursors / AlpmHookCursorName)
    check hookEventsSinceAll(cursors, apt, alpm).len == 0
    let aptCursor = readFile(cursors / AptHookCursorName)
    # A rotation of the ALPM hook's log: the rest of the rotated file, then
    # the new one; the apt hook's cursor does not move.
    appendEventLog(alpm, ["finding q"])
    rotateEventLog(alpm, maxBytes = 1)
    appendEventLog(alpm, ["finding r"])
    e = hookEventsSinceAll(cursors, apt, alpm)
    checkpoint e.join("\n")
    check e.len == 2
    if e.len == 2:
      check e[0].startsWith("alpm-hook: ") and e[0].endsWith(" finding q")
      check e[1].startsWith("alpm-hook: ") and e[1].endsWith(" finding r")
    check readFile(cursors / AptHookCursorName) == aptCursor

  test "the harvest reads each hook's log from its own cursor, across a rotation":
    withHost("alpm-cursor", reachable = false):
      numbered(h)
      writeFile(h.site.aptHookLog,
        "2026-12-25T10:00:00Z verify-timeout exit=137 timeout=60s\n")
      writeFile(h.site.alpmHookLog,
        "2026-12-25T10:01:00Z verify-failed exit=3 timeout=60s\n" &
        "2026-12-25T10:01:01Z drift 1 finding(s)\n")
      check harvestHookWrapperEvents(h.site, "host-a") == 2
      check fileExists(h.site.stateDir / AptHookCursorName)
      check fileExists(h.site.stateDir / AlpmHookCursorName)
      var got: seq[(string, string, string)]
      for p in outboxEntries(h.site.outbox):
        let r = decodeEvidenceRecord(cast[seq[byte]](readFile(p)))
        check r.detector == "addon-apt-hook" and r.category == ecDetection
        got.add((r.field(EvidenceSeqSourceField), r.trigger, r.field("kind")))
      checkpoint $got
      check got.len == 2
      check ("alpm-hook-wrapper", "verify-failed",
             "alpm-hook-verify-failed") in got
      check ("apt-hook-wrapper", "verify-timeout", "verify-timeout") in got
      check harvestHookWrapperEvents(h.site, "host-a") == 0
      let aptCursor = readFile(h.site.stateDir / AptHookCursorName)
      appendEventLog(h.site.alpmHookLog, ["verify-missing exit=127 timeout=60s"])
      rotateEventLog(h.site.alpmHookLog, maxBytes = 1)
      appendEventLog(h.site.alpmHookLog, ["verify-timeout exit=143 timeout=60s"])
      check harvestHookWrapperEvents(h.site, "host-a") == 2
      check readFile(h.site.stateDir / AptHookCursorName) == aptCursor

  test "the ALPM hook wrapper's source numbers only what its harvest builds":
    proc rec(detector = "addon-apt-hook"; cat = ecDetection;
             trigger = "verify-failed"; kind = "alpm-hook-verify-failed";
             extra: seq[(string, string)] = @[]): EvidenceRecord =
      newEvidenceRecord(cat, detector, trigger,
        @[("kind", kind), ("message", "x")] & extra, nowMs = 1)
    check alpmWrapperKind("verify-timeout") == "alpm-hook-verify-timeout"
    check harvestRefusal(hsAlpmHookWrapper, rec()) == ""
    check harvestRefusal(hsAlpmHookWrapper, rec(detector = "addon-agent-tick",
      cat = ecHeartbeat, trigger = "", kind = "tick")).len > 0
    check harvestRefusal(hsAlpmHookWrapper, rec(detector = "addon-egress")).len > 0
    check harvestRefusal(hsAlpmHookWrapper, rec(cat = ecAudit)).len > 0
    check harvestRefusal(hsAlpmHookWrapper, rec(trigger = "hook-finding",
      kind = "alpm-hook-hook-finding")).len > 0
    # The apt hook's form, and a kind naming another event.
    check harvestRefusal(hsAlpmHookWrapper, rec(kind = "verify-failed")).len > 0
    check harvestRefusal(hsAlpmHookWrapper,
      rec(kind = "alpm-hook-verify-timeout")).len > 0
    for f in [EvidenceSeqField, EvidenceSeqLastField, EvidenceSeqSourceField]:
      check harvestRefusal(hsAlpmHookWrapper, rec(extra = @[(f, "7")])).len > 0
    # The apt hook wrapper's source is A10's, unchanged.
    check harvestRefusal(hsAptHookWrapper, rec(kind = "verify-failed")) == ""
    check $hsAlpmHookWrapper == "alpm-hook-wrapper"
    # Only root reads the hooks' logs: the shipping unit's own view has
    # neither, the host's root view has both.
    check unitShipSite().alpmHookLog == ""
    check unitShipSite().aptHookLog == ""
    check defaultShipSite().alpmHookLog == AlpmHookLogPath
    check defaultShipSite().aptHookLog == AptHookLogPath

  test "a record that waited for the timer is a stall the check reports (F2)":
    withHost("stall", reachable = true):
      # The host shipped before (``last-ship`` is set); a record written two
      # minutes ago and only now shipped is what a dead path unit leaves.
      let t0 = int64(epochTime() * 1000)
      writeFile(h.site.stateDir / "last-ship", $(t0 - 200_000) & "\n")
      var r = newEvidenceRecord(ecDetection, "addon-apply-refusal", "late",
        [("host", "host-a")], nowMs = int64(epochTime() * 1000) - 120_000)
      writeOutboxRecord(h.site.outbox, r, "late")
      let res = runEvidenceShip(h.site, h.conf, "host-a")
      check res.heartbeat
      let c = runEvidenceCheck(CheckInputs(storeDir: sink.storeDir,
        hosts: @[EnrolledHost(hostId: h.credentialHost)],
        nowMs: int64(epochTime() * 1000)))
      checkpoint render(c)
      check c.alerts.anyIt(it.detector == "DET-AO-8" and
        it.trigger == "shipping-stalled")
      # Shipping at once again: the next heartbeat clears it.
      let res2 = runEvidenceShip(h.site, h.conf, "host-a", forceHeartbeat = true)
      check res2.heartbeat
      let c2 = runEvidenceCheck(CheckInputs(storeDir: sink.storeDir,
        hosts: @[EnrolledHost(hostId: h.credentialHost)],
        nowMs: int64(epochTime() * 1000)))
      check not c2.alerts.anyIt(it.trigger == "shipping-stalled")

  test "a host without a sink writes local records only":
    withHost("no-sink", reachable = false):
      var local = h.evidence
      local.confPath = root / "no-such-evidence.conf"
      local.outbox = root / "no-outbox"
      discard recordEvidence(EvidenceEvent(detector: edApplyRefusal,
        category: ecDetection, trigger: "apply-refused"), local)
      check not dirExists(local.outbox)
      # A heartbeat goes off-host only: on such a host it is written nowhere.
      check recordEvidence(EvidenceEvent(detector: edAgentTick,
        category: ecHeartbeat, offHostOnly: true), local) == ""

removeDir(root)
