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
## Round 32 (independent review of round 31, F1-F4):
##
## * G: the host side, through ``contain``'s real record, marker, citation,
##   shipping-lock and outbox effects (``containOpsFor``): the first, second
##   and third re-issue all cite the first original (``citationOfRecord``,
##   ``markerRecord``); after a release, a new contain is a new original and
##   its re-issue cites it, not the original before the release; the sink
##   reads the host contained with no containment alert.
## * H: an original still queued (the sink was down) stays queued when
##   contain is run again; it reaches the sink before the re-issue citing
##   it, and the host reads contained.
## * I: the shipping user keeps the delivered original's entry (a run that
##   crashed after the acknowledgement, or a compromised shipping unit), and
##   the operator re-runs contain long after the agent's last tick: it is
##   re-issued, citing the original, never recorded afresh, and the host
##   stays contained.
## * J: a re-issue citing an original that is not the host's newest is
##   refused (``containment-reissue-unknown``).
## * K: an older stale original delivered again after a newer one does not
##   make it the newest: a re-issue of the newer one is honoured.
## * L: a release the sink refused as stale still stops a re-issue citing an
##   original before it (``containment-reissue-after-release``).
## * M: a re-issue that reaches the sink before its original is refused, and
##   the original that follows is honoured.
## * The canonical statement suite: a control character in a field is
##   refused when the statement is made; a carriage return never splits a
##   line; a key given twice, an unknown key in a re-issue statement, and a
##   re-issue statement not in its canonical form are refused; a re-issue
##   statement round-trips byte for byte.
##
## Falsifying builds: ``reissue-liveness-at-reissue`` (A),
## ``reissue-cites-unchecked`` (B), ``reissue-staleness-skipped`` (C),
## ``reissue-after-release-accepted`` (D), ``reissue-counts-when-refused`` (F),
## ``contain-reissue-uncited`` (G, H), ``contain-queued-means-unseen`` (H, I),
## ``contain-drops-queued-original`` (H), ``reissue-newest-by-arrival`` (K),
## ``reissue-stale-release-ignored`` (L), ``containment-format-lenient`` (the
## canonical statement suite).
##
## Timing: in A, F and I the tick interval is set to four seconds and the
## silence factor to 2, an eight-second silence window. Everything before
## the containment ships within it (a few hundred milliseconds unloaded), and
## a twenty-second wait separates the original's receipt from the
## re-issue's: twelve seconds beyond the window, so scheduling jitter on a
## loaded host turns neither the clean run nor the falsifier the wrong way.
##
## Mocks: G, H and I replace only ``contain``'s systemctl effects (the units
## to block, wait for and stop) and its ship, which runs the shipping run
## in-process rather than in its confined unit. Case F's "sink from before round 31" is this build with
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

const
  FastTickSec = 4         ## the tick interval of a ``fastTicks`` bed
  FastFactor = 2          ## its silence factor: an 8-second window
  PastWindowMs = 20_000   ## a wait well beyond that window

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
                                               "tick-interval = " & $FastTickSec))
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
    let r1 = b.check(factor = FastFactor)
    checkpoint render(r1)
    check r1.alerts.anyIt(it.trigger == "containment-stale")
    check r1.tick(b) != "contained"
    # Long after the original's receipt (beyond the silence window), the
    # operator re-runs contain: the re-issue cites it.
    sleep(PastWindowMs)
    discard b.contain(reissues = citeOf(orig))
    b.ship()
    let r2 = b.check(factor = FastFactor)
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
    sleep(PastWindowMs)
    discard b.contain(reissues = citeOf(orig))
    b.ship()
    containmentReissueKnown = false
    let r = b.check(factor = FastFactor)
    containmentReissueKnown = true
    checkpoint render(r)
    check r.tick(b) == "contained"
    check r.alerts.countIt(it.trigger == "containment-invalid") == 1
    check r.alerts.filterIt(it.trigger.startsWith("containment")).len == 1

proc realOps(b: Bed; shipping = true): ContainOps =
  ## ``contain``'s own effects on this bed's host, but for systemctl and the
  ## confined ship: the units are idle and stop at once, and the ship runs
  ## the shipping run in-process (none at all while ``shipping`` is false:
  ## the sink is down).
  createDir(b.h.evidence.stateDir)
  writeFile(b.h.evidence.stateDir / "addon-ledger", "")
  result = containOpsFor(b.h.evidence.stateDir, b.h.evidence, b.h.site,
                         b.h.credentialHost, "alice", "drill")
  result.blockStarts = proc(markerPath: string): seq[string] = @[]
  result.busyUnits = proc(): seq[string] = @[]
  result.sleepMs = proc(ms: int) = discard
  result.stop = proc(): seq[string] = @[]
  result.ship = proc(): tuple[shipped: bool; error: string] =
    if not shipping: return (false, "the sink is down")
    b.ship()
    (true, "")

proc contain(b: Bed; o: ContainOps; reason = "drill"): ContainResult =
  runContainWith(o, "alice", reason, b.h.evidence.stateDir)

proc queued(b: Bed): seq[string] = queuedContainmentEntries(b.h.site.outbox)

proc peekQueued(b: Bed): string =
  ## The bytes of the one containment entry queued.
  let q = b.queued()
  doAssert q.len == 1, $q
  readFile(b.h.site.outbox / q[0])

proc takeQueued(b: Bed): string =
  ## The same, removed from the outbox.
  result = b.peekQueued()
  removeFile(b.h.site.outbox / b.queued()[0])

proc requeue(b: Bed; bytes: string; name = "") =
  ## Put a containment entry (back) into the outbox, as the newest entry,
  ## or under ``name``.
  let t = getTime()
  let n = if name.len > 0: name
          else: align($(t.toUnix() * 1_000_000_000 + int64(t.nanosecond)), 20,
                      '0') & "-1-contained.evr"
  writeFile(b.h.site.outbox / n, bytes)

proc containmentAlerts(r: CheckReport): seq[string] =
  for a in r.alerts:
    if a.trigger.startsWith("containment"): result.add(a.trigger)

suite "round 32: the host re-issues, never records afresh, and the check picks the newest original":
  test "G: re-issues chain to the first original, and a release starts a new one":
    let b = bed("g")
    defer: b.sink.server.stop()
    let st = b.h.evidence.stateDir
    let o = b.realOps()
    let c1 = b.contain(o)
    check not c1.reissued
    check markerRecord(st) == c1.record
    let first = citationOfRecord(c1.record)
    check first.ok and not first.ofReissue
    for i in 1 .. 3:
      let r = b.contain(o, "again " & $i)
      check r.reissued
      check r.cites == first.c
      check markerRecord(st) == r.record
      # Each re-issue's own record cites the first original, so the next
      # re-issue does too.
      let c = citationOfRecord(r.record)
      check c.ok and c.ofReissue and c.c == first.c
    # The release (runRelease's record and marker removal, without its
    # systemctl), then a new containment: a new original, cited from then on.
    discard b.contain(action = "release")
    b.ship()
    removeFile(containedMarkerPath(st))
    let c2 = b.contain(o, "re-contained")
    check not c2.reissued
    check c2.cites.sequence == 0'u64
    let second = citationOfRecord(c2.record)
    check second.ok and not second.ofReissue
    check second.c.sequence > first.c.sequence
    let r2 = b.contain(o, "again after release")
    check r2.reissued
    check r2.cites == second.c
    check r2.cites != first.c
    let r = b.check()
    checkpoint render(r)
    check r.tick(b) == "contained"
    check r.containmentAlerts.len == 0

  test "H: an original still queued ships before the re-issue citing it":
    let b = bed("h")
    defer: b.sink.server.stop()
    let down = b.realOps(shipping = false)
    let c1 = b.contain(down)
    check not c1.shipped
    check b.queued().len == 1
    let original = b.queued()[0]
    let r = b.contain(down, "again")
    check r.reissued
    check r.cites == citationOfRecord(c1.record).c
    let q = b.queued()
    check q.len == 2 and q[0] == original and q[1].endsWith(ReissueEntrySuffix)
    b.ship()       # the sink is back
    check b.queued().len == 0
    let rep = b.check()
    checkpoint render(rep)
    check rep.tick(b) == "contained"
    check rep.containmentAlerts.len == 0

  test "I: an original entry the shipping user kept is not read as unseen":
    let b = bed("i", fastTicks = true)
    defer: b.sink.server.stop()
    let c1 = b.contain(b.realOps(shipping = false))
    let name = b.queued()[0]
    let bytes = b.peekQueued()
    b.ship()
    check b.check(factor = FastFactor).tick(b) == "contained"
    # The sink acknowledged it, but the entry is back: the shipping run
    # crashed before deleting it, or the shipping user kept it.
    b.requeue(bytes, name)
    # Long after the agent's last tick, the operator re-runs contain.
    sleep(PastWindowMs)
    let r = b.contain(b.realOps(), "again")
    check r.reissued
    check r.cites == citationOfRecord(c1.record).c
    let rep = b.check(factor = FastFactor)
    checkpoint render(rep)
    check rep.tick(b) == "contained"
    check rep.containmentAlerts.len == 0

  test "J: a re-issue citing an original that is not the newest is refused":
    let b = bed("j")
    defer: b.sink.server.stop()
    let now = int64(epochTime() * 1000)
    let c1 = b.contain(atMs = now - Stale)
    discard b.contain(atMs = now - Stale + 1000)
    b.ship()
    discard b.contain(reissues = citeOf(c1))
    b.ship()
    let r = b.check()
    checkpoint render(r)
    check r.alerts.countIt(it.trigger == "containment-reissue-unknown") == 1
    check r.tick(b) != "contained"

  test "K: an older stale original delivered again does not displace the newest":
    let b = bed("k")
    defer: b.sink.server.stop()
    let now = int64(epochTime() * 1000)
    discard b.contain(atMs = now - Stale)
    let older = b.peekQueued()
    b.ship()
    let c2 = b.contain(atMs = now - Stale + 1000)
    b.ship()
    b.requeue(older)         # at-least-once: the older one again, last
    b.ship()
    discard b.contain(reissues = citeOf(c2))
    b.ship()
    let r = b.check()
    checkpoint render(r)
    check r.tick(b) == "contained"
    check r.alerts.countIt(it.trigger == "containment-stale") == 3
    check not r.alerts.anyIt(it.trigger.startsWith("containment-reissue"))

  test "L: a release refused as stale still stops a re-issue of an earlier original":
    let b = bed("l")
    defer: b.sink.server.stop()
    let c1 = b.contain()
    b.ship()
    discard b.contain(atMs = int64(epochTime() * 1000) - Stale,
                      action = "release")
    b.ship()
    discard b.contain(reissues = citeOf(c1))
    b.ship()
    let r = b.check()
    checkpoint render(r)
    check r.alerts.countIt(it.trigger == "containment-stale") == 1
    check r.alerts.countIt(it.trigger == "containment-reissue-after-release") == 1

  test "M: a re-issue that arrives before its original is refused, the original honoured":
    let b = bed("m")
    defer: b.sink.server.stop()
    let c1 = b.contain()
    let original = b.takeQueued()
    discard b.contain(reissues = citeOf(c1))
    b.ship()
    b.requeue(original)
    b.ship()
    let r = b.check()
    checkpoint render(r)
    check r.containmentAlerts == @["containment-reissue-unknown"]
    check r.tick(b) == "contained"

suite "round 32: the containment statement is canonical":
  let base = ContainmentStatement(host: "h1", credentialHost: "ab12",
    action: "contain", operator: "alice", reason: "drill", sequence: 7,
    atMs: 1000)
  var reissue = base
  reissue.reissues = ContainmentCitation(sequence: 3, atMs: 900,
                                         digest: repeat('b', 64))

  test "a control character in a field is refused when the statement is made":
    for bad in ["x\raction=release", "x\nscope=" & ContainmentReissueScope,
                "x\0", "x\x7f", "x\t"]:
      var c = base
      c.reason = bad
      expect AttestationError:
        discard containmentStatement(c)
      c = base
      c.operator = bad
      expect AttestationError:
        discard containmentStatement(c)

  test "a carriage return never splits a line, so no value overrides a key":
    let v1 = containmentStatement(base).replace("reason=drill",
                                               "reason=drill\raction=release")
    let p = parseContainment(v1)
    check p.action == "contain"
    check p.reason == "drill\raction=release"
    let v2 = containmentStatement(reissue).replace("reason=drill",
      "reason=drill\rreissuesSequence=1")
    expect AttestationError:
      discard parseContainment(v2)

  test "a key given twice is refused":
    expect AttestationError:
      discard parseContainment(containmentStatement(base) & "action=release\n")
    expect AttestationError:
      discard parseContainment(containmentStatement(reissue) & "reason=x\n")

  test "an unknown key in a re-issue statement is refused":
    expect AttestationError:
      discard parseContainment(containmentStatement(reissue) & "extra=1\n")

  test "a re-issue statement is canonical and round-trips byte for byte":
    let t = containmentStatement(reissue)
    check containmentStatement(parseContainment(t)) == t
    expect AttestationError:
      discard parseContainment(t.replace("\nsequence=7\n", "\nsequence=07\n"))
    expect AttestationError:
      discard parseContainment(t.replace("reissuesDigest=" & repeat('b', 64),
                                         "reissuesDigest=" & repeat('B', 64)))
    let lines = t.strip(leading = false).split('\n')
    expect AttestationError:
      discard parseContainment(@[lines[1], lines[0]].concat(lines[2 .. ^1]).join("\n") & "\n")

removeDir(root)
