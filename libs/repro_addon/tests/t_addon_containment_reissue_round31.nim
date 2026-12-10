## A containment re-issue cites the original the sink received (ReproOS
## Add-On Mode spec §13 decision 51, the operator's decision of 2026-12-09,
## "Re-record cites original"; threat model C95; A11 round 31), held through
## the real code: the host's records, the real in-process sink, the shipping
## run and the off-host check.
##
## A re-issue carries, in its signed statement (scope
## ``reprobuild.addon.containment.v2``), the sequence, time and statement
## digest of the containment it re-issues. The check honours it only for an
## original it received from that host under the enrolled key -- honoured,
## or refused only as stale -- the host's newest, with no release after it;
## it judges liveness at the original's receipt and staleness at the
## re-issue's own time.
##
## * A: a containment refused as stale reads as contained once re-issued, and
##   the re-issue reaches the sink well after the original (liveness is the
##   original's, not the re-issue's).
## * B: a re-issue citing an original the sink never received, or with a
##   forged digest, is refused (``containment-reissue-unknown``).
## * C: the 10-minute staleness test still applies to the re-issue itself.
## * D: a re-issue citing a containment a release came after is refused.
## * E: re-issuing a containment the check honours keeps it contained.
## * F: on a sink from before round 31 (it knows only v1), a re-issue is
##   refused as invalid and never displaces the honoured containment: the
##   host stays contained, with exactly one ``containment-invalid`` alert.
##
## Falsifying builds: ``reissue-liveness-at-reissue`` (A),
## ``reissue-cites-unchecked`` (B), ``reissue-staleness-skipped`` (C),
## ``reissue-after-release-accepted`` (D), ``reissue-counts-when-refused`` (F).
##
## Timing: the tick interval is set to one second and the silence factor to
## 2, so a six-second wait separates the original's receipt from the
## re-issue's by more than the two-second silence window; A and F then tell
## liveness at the original from liveness at the re-issue.
##
## Mocks: case F's "sink from before round 31" is this build with
## ``containmentReissueKnown`` false, which refuses the v2 scope exactly as
## the earlier ``parseContainment`` did (it accepted the v1 scope alone);
## running the earlier check's code itself would need a second build of the
## module. Nothing else is mocked: real keys, sink, shipping and check.

import std/[options, os, sequtils, strutils, times, unittest]

import repro_peer_cache/evidence
import repro_deploy_agent/agent
import repro_deploy_agent/tick_status

import repro_addon/agent_split
import repro_addon/attestation
import repro_addon/containment
import repro_addon/evidence_check
import repro_addon/evidence_sink_cli
import repro_addon/evidence_ship
import repro_addon/tick_evidence

import ./addon_evidence_fixture

let root = getTempDir() / ("a11-round31-" & $getCurrentProcessId())
removeDir(root)
createDir(root)

type Bed = object
  sink: SinkFixture
  h: HostFixture

proc ship(b: Bed) =
  discard runEvidenceShip(b.h.site, b.h.conf, b.h.evidence.host)

proc bed(name: string; fastTicks = false): Bed =
  result.sink = startSink(root / name)
  writeFile(result.sink.storeDir / SinkHostName, result.sink.hostId & "\n")
  result.h = newHost(root / name, name, result.sink)
  if fastTicks:
    writeFile(result.h.site.confPath,
      readFile(result.h.site.confPath).replace("tick-interval = 330",
                                               "tick-interval = 1"))
    result.h.conf = loadEvidenceConf(result.h.site.confPath)
  result.sink.enrol(result.h)
  createDir(result.h.evidence.stateDir / "addon")
  layGeneration(result.h.evidence.stateDir, "g0", "ledger 0\n", "")
  # A live agent: one tick heartbeat.
  recordTickEvidence(RecordedTick(outcome: AgentOutcome(kind: aoConverged,
    target: "t")), AgentApplyContext(), result.h.evidence)
  result.ship()

proc contain(b: Bed; atMs = 0'i64; reissues = ContainmentCitation();
             action = "contain"): string =
  let t = if atMs != 0: atMs else: int64(epochTime() * 1000)
  recordContainmentAs(b.h.evidence, b.h.credentialHost, action, "alice",
    "drill", nextContainmentSequence(b.h.evidence.stateDir), atMs = t,
    reissues = reissues)

proc check(b: Bed; factor = 3): CheckReport =
  runEvidenceCheck(CheckInputs(storeDir: b.sink.storeDir,
    hosts: @[EnrolledHost(hostId: b.h.credentialHost, target: "t",
                          attestationKey: b.h.attestationKey)],
    nowMs: int64(epochTime() * 1000), silenceFactor: factor,
    sinkHostId: sinkHostOf(b.sink.storeDir)))

proc tick(r: CheckReport; b: Bed): string =
  for s in r.statuses:
    if s.host == b.h.credentialHost and s.detector == "addon-agent-tick":
      return s.status
  "absent"

proc citeOf(record: string): ContainmentCitation =
  let c = citationOfRecord(record)
  doAssert c.ok, c.why
  c.c

const Stale = 20 * 60_000'i64

suite "round 31: a containment re-issue cites the original the sink received":
  test "A: a stale-refused containment re-issued later reads as contained":
    let b = bed("a", fastTicks = true)
    defer: b.sink.server.stop()
    let orig = b.contain(atMs = int64(epochTime() * 1000) - Stale)
    b.ship()
    let r1 = b.check(factor = 2)
    checkpoint render(r1)
    check r1.alerts.anyIt(it.trigger == "containment-stale")
    check r1.tick(b) != "contained"
    # Long after the original's receipt (beyond the silence window), the
    # operator re-runs contain: the re-issue cites it.
    sleep(6000)
    discard b.contain(reissues = citeOf(orig))
    b.ship()
    let r2 = b.check(factor = 2)
    checkpoint render(r2)
    check r2.tick(b) == "contained"
    check not r2.alerts.anyIt(it.trigger.startsWith("containment-reissue"))

  test "B: a re-issue citing an unknown or forged original is refused":
    let b = bed("b")
    defer: b.sink.server.stop()
    let orig = b.contain(atMs = int64(epochTime() * 1000) - Stale)
    b.ship()
    var forged = citeOf(orig)
    forged.digest = repeat('0', 64)
    discard b.contain(reissues = forged)
    var unknown = citeOf(orig)
    unknown.sequence = unknown.sequence - 1
    discard b.contain(reissues = unknown)
    b.ship()
    let r = b.check()
    checkpoint render(r)
    check r.alerts.countIt(it.trigger == "containment-reissue-unknown") == 2
    check r.tick(b) != "contained"

  test "C: the staleness test still applies to the re-issue":
    let b = bed("c")
    defer: b.sink.server.stop()
    let now = int64(epochTime() * 1000)
    let orig = b.contain(atMs = now - Stale)
    b.ship()
    discard b.contain(atMs = now - Stale + 1000, reissues = citeOf(orig))
    b.ship()
    let r = b.check()
    checkpoint render(r)
    check r.alerts.countIt(it.trigger == "containment-stale") == 2
    check r.tick(b) != "contained"

  test "D: a re-issue citing a containment a release came after is refused":
    let b = bed("d")
    defer: b.sink.server.stop()
    let orig = b.contain()
    b.ship()
    discard b.contain(action = "release")
    b.ship()
    discard b.contain(reissues = citeOf(orig))
    b.ship()
    let r = b.check()
    checkpoint render(r)
    check r.alerts.anyIt(it.trigger == "containment-reissue-after-release")
    check r.tick(b) != "contained"

  test "E: re-issuing a containment the check honours keeps it contained":
    let b = bed("e")
    defer: b.sink.server.stop()
    let orig = b.contain()
    b.ship()
    check b.check().tick(b) == "contained"
    discard b.contain(reissues = citeOf(orig))
    b.ship()
    let r = b.check()
    checkpoint render(r)
    check r.tick(b) == "contained"
    # (The fixture's generation, laid without a manifest, raises its own
    # DET-AO-9 unpublished-generation; only containment alerts matter here.)
    check not r.alerts.anyIt(it.trigger.startsWith("containment"))

  test "F: a sink that knows only v1 refuses a re-issue and stays contained":
    let b = bed("f", fastTicks = true)
    defer: b.sink.server.stop()
    let orig = b.contain()
    b.ship()
    sleep(6000)
    discard b.contain(reissues = citeOf(orig))
    b.ship()
    containmentReissueKnown = false
    let r = b.check(factor = 2)
    containmentReissueKnown = true
    checkpoint render(r)
    check r.tick(b) == "contained"
    check r.alerts.countIt(it.trigger == "containment-invalid") == 1
    check r.alerts.filterIt(it.trigger.startsWith("containment")).len == 1

removeDir(root)
