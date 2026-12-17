## The lost sequence floor (ReproOS Add-On Mode spec §9.1, "The sequence
## floor"; threat model T2, C2, G58; milestone A19, verification
## ``e2e_addon_lost_floor_refuses_older_manifest``, of which this is the
## unit-level half).
##
## An agent enrolled for its target whose ``<target>.seq`` is gone (a disk
## restore, a re-bootstrap) refuses to apply: the tick reads no manifest,
## records ``floor-missing`` (DET-AO-7), and applies nothing until the floor
## is re-established from an authenticated source -- the Evidence sink's
## record of the floor the host's own ticks reported, signed by the host's
## attestation key under its evidence number (G57). Bootstrap writes every
## enrolled target's floor, so a missing one means it was lost; a known
## host re-bootstrapped with ``--floor-from`` gets its floor back, not 0.
##
## What is driven, and how:
## * the tick: ``runAgentTick``/``runAgentTickRecorded`` (the agent library
##   every add-on agent runs) and ``engineAgentTick`` (the full engine's
##   agent on an add-on host), over real signed manifests on plain-path and
##   HTTP sources, with an apply hook that records what it was asked to
##   apply; the tick's status, history and evidence records are the real
##   files;
## * the recovery: a host laid out by ``addon_evidence_fixture`` with its
##   evidence counter in a scratch directory ships its tick heartbeats with
##   the real shipping run to the real sink in this process; the export is
##   made from the sink's on-disk store by ``repro-evidence-sink
##   addon-floor`` (``runSinkCli``) and taken by ``floor_record.
##   recoverFloor``, the host side of ``repro system addon floor-recover``
##   (whose own wrapper adds only the root check and the host's key paths);
## * the split agent's fetch unit: ``runAgentFetch`` with the verdict of
##   root's floor gate (``writeFloorGateVerdict``, ``readFloorGate``, the two
##   halves of ``agent-floor-gate`` and ``agent-fetch``) in a scratch
##   directory, owned by the test's user in place of root; and the fetch
##   unit as ``agentFetchUnit`` renders it;
## * bootstrap: ``verifyBootstrapFloor`` and ``writeBootstrapFloor``, the two
##   steps ``runAddonBootstrap`` runs, against a scratch agent state
##   directory (the rest of bootstrap writes the host's real roots, which a
##   VM gate exercises).
##
## Falsifying builds, each turning the named cases red:
## ``floor-missing-reads-as-zero`` ("an enrolled agent with no floor
## refuses ...", "an operator's plan or apply of the agent's manifest
## refuses a lost floor ...", "the full engine's agent on an add-on host
## refuses ...",
## "the lost floor is re-established ..."); ``agent-fetch-ignores-floor-gate``
## ("with root's verdict that the floor is lost, the fetch fetches, reads
## and decodes no manifest"); ``floor-recovery-unverified``
## ("an export whose floor was changed is refused", "an export for another
## target is refused"); ``floor-recovery-lowers-floor`` ("a recovery never
## lowers a floor that is there"); ``bootstrap-skips-floor`` ("bootstrap
## writes the enrolled target's floor ...").
##
## Mocks: none. The apply hook stands in for the add-on switch, which other
## gates drive; everything this test is about -- the floor, the tick, the
## evidence counter, the sink's TLS, store and codec, the export and its
## verification -- is the production code over real files in a scratch
## directory.

import std/[json, options, os, posix, sequtils, strutils, times, unittest]

import repro_peer_cache/auth as peerAuth
import repro_peer_cache/evidence
import repro_peer_cache/evidence_record
import repro_deploy_agent/agent
import repro_deploy_agent/manifest
import repro_deploy_agent/tick_event_log
import repro_deploy_agent/tick_history
import repro_deploy_agent/tick_record
import repro_deploy_agent/tick_status

import repro_addon/agent_split
import repro_addon/attestation
import repro_addon/bootstrap
import repro_addon/evidence as addonEvidence
import repro_addon/evidence_check
import repro_addon/evidence_seq
import repro_addon/evidence_ship
import repro_addon/evidence_sink_cli
import repro_addon/floor_record
import repro_addon/generation0
import repro_addon/operator_apply
import repro_addon/addon_apply
import repro_addon/tick_evidence

import ./addon_evidence_fixture

let root = getTempDir() / ("addon-floor-missing-" & $getCurrentProcessId())
removeDir(root)
createDir(root)

const Target = "rpi4"

let signer = peerAuth.generateKeypair()
let anchors = anchorsFromKeypairs([signer.publicKey])
var issued = getTime().toUnix() - 60
  ## Every manifest is signed later than the one before, so no case is
  ## decided by the ``issuedAt`` regression check instead of the floor.

proc manifestFile(dir: string; sequence: uint64): string =
  ## A validly signed, unexpired manifest for ``Target`` at ``sequence``.
  inc issued
  var m = DeployManifest(target: Target, sequence: sequence,
    deploymentId: "d" & $sequence, profileText: "# sequence " & $sequence & "\n",
    issuedAt: uint64(issued), maxAgeSeconds: 3600)
  signManifest(signer, m)
  createDir(dir)
  result = dir / ("m" & $sequence & ".rdm")
  writeFile(result, cast[string](encodeManifest(m)))

type Applied = ref object
  sequences: seq[uint64]

proc recordingDeps(a: Applied): AgentDeps =
  result.apply = proc(m: DeployManifest): tuple[ok: bool; message: string]
      {.gcsafe.} =
    {.cast(gcsafe).}:
      a.sequences.add(m.sequence)
    (true, "applied")

proc agentCfg(stateDir: string; sources: seq[string];
              enrolled = true): AgentConfig =
  AgentConfig(target: Target, sources: sources, anchors: anchors,
    stateDir: stateDir, floorRequired: enrolled)

proc withSequence(h: var HostFixture) =
  ## The host's evidence counter, as bootstrap leaves it (G57).
  let nb = EvidenceNumbering(dir: h.root / "evidence-seq",
    attestationKey: h.evidence.attestationKey,
    credentialCert: h.site.credentialCert, credentialKey: h.site.credentialKey)
  h.evidence.numbering = nb
  h.site.numbering = nb

proc outboxRecords(outbox: string): seq[EvidenceRecord] =
  for p in outboxEntries(outbox):
    result.add(decodeEvidenceRecord(cast[seq[byte]](readFile(p))))

proc ship(h: HostFixture) =
  let r = runEvidenceShip(h.site, h.conf, h.evidence.host, forceHeartbeat = true)
  doAssert r.error == "", r.error

proc render(fr: FloorRecord): string =
  renderFloorRecord(fr.hostId, fr.sinkSeq, fr.body)

var scratchNo = 0
proc scratch(name: string): string =
  inc scratchNo
  root / (name & "-" & $scratchNo)

proc enrolled(h: HostFixture): EnrolledHost =
  EnrolledHost(hostId: h.credentialHost, attestationKey: h.attestationKey,
               target: Target)

suite "an enrolled agent refuses a lost floor":
  test "an enrolled agent with no floor refuses before reading any manifest, and applies nothing":
    let st = root / "lost" / "agent"
    let src = manifestFile(root / "lost" / "src", 3)
    let a = Applied()
    var deps = recordingDeps(a)
    var fetched = 0
    deps.httpGet = proc(url: string; timeoutMs: int):
        tuple[ok: bool; missing: bool; body: seq[byte]; error: string] {.gcsafe.} =
      {.cast(gcsafe).}: inc fetched
      (false, false, @[], "must not be fetched")
    # A plain-path source holding a valid sequence 3, an HTTP source, and a
    # file that does not decode: a tick that read any of them would report
    # an apply, a source error or a rejection, not ``aoFloorMissing``.
    writeFile(root / "lost" / "garbage.rdm", "not a manifest")
    let cfg = agentCfg(st, @[src, "http://manifests.invalid/m.rdm",
                             root / "lost" / "garbage.rdm"])
    let t = runAgentTickRecorded(cfg, deps)
    check not t.raised
    check t.outcome.kind == aoFloorMissing
    check t.outcome.errorCode == "floor_missing"
    check t.outcome.sequence == 0'u64
    check t.exitCode == 2
    check fetched == 0
    check a.sequences.len == 0
    check not fileExists(sequenceStatePath(cfg))
    # The outcome reaches the tick's status and history.
    let status = parseJson(readFile(tickStatusPath(cfg)))
    check status["outcome"].getStr() == "aoFloorMissing"
    check status["exitCode"].getInt() == 2
    check status["errorCode"].getStr() == "floor_missing"
    let history = readTickHistory(tickHistoryPath(cfg))
    check history.len == 1
    check history[^1]["outcome"].getStr() == "aoFloorMissing"
    # And a lost floor is never read as 0 by anything that asks.
    expect CatchableError:
      discard readLastAppliedSequence(cfg)
    check floorText(cfg) == "missing"

  test "the outcome's exit code and event id are the operator-must-act class":
    check deployAgentExitCode(aoFloorMissing) == 2
    check tickEventId("aoFloorMissing") == EventIdTickFloorMissing
    check EventIdTickFloorMissing div 10 == 12

  test "an operator's plan or apply of the agent's manifest refuses a lost floor, and plans nothing":
    # `repro deploy-agent --operator-plan` / `--operator-apply` (spec
    # §10.1) select the pending manifest and pass it through the tick's
    # gates; a lost floor must stop them there, as it stops the tick.
    let st = root / "operator" / "agent"
    let src = manifestFile(root / "operator" / "src", 3)
    let cfg = agentCfg(st, @[src])
    var planned = 0
    let plan: AddonPlanHook = proc(m: DeployManifest;
        sink: proc(r: AddonApplyResult) {.closure, gcsafe.}):
        tuple[ok: bool; message: string] {.closure, gcsafe.} =
      {.cast(gcsafe).}: inc planned
      (true, "planned")
    let applyFor: OperatorApplyHookFor = proc(addonPlanId, digest: string):
        ApplyHook {.closure, gcsafe.} =
      proc(m: DeployManifest): tuple[ok: bool; message: string] {.gcsafe.} =
        (true, "applied")
    let p = planPendingManifest(cfg, AgentDeps(), plan)
    check not p.pending
    check p.outcome.kind == aoFloorMissing
    check p.outcome.errorCode == "floor_missing"
    check p.exitCode == 2
    let r = applyReviewedPlan(cfg, AgentDeps(), plan, applyFor,
                              repeat('0', OperatorPlanDigestHexLen))
    check not r.attempted
    check not r.applied
    check r.outcome.kind == aoFloorMissing
    check r.exitCode == 2
    check planned == 0
    check not fileExists(sequenceStatePath(cfg))

  test "an agent that is not enrolled reads an absent floor as 0, as before":
    let st = root / "plain" / "agent"
    let src = manifestFile(root / "plain" / "src", 3)
    let a = Applied()
    let cfg = agentCfg(st, @[src], enrolled = false)
    let o = runAgentTick(cfg, recordingDeps(a))
    check o.kind == aoApplied
    check a.sequences == @[3'u64]
    check readLastAppliedSequence(cfg) == 3'u64

  test "a floor that is present is untouched: an older sequence is refused by it, and nothing says floor-missing":
    let st = root / "present" / "agent"
    let src = manifestFile(root / "present" / "src", 3)
    let a = Applied()
    let cfg = agentCfg(st, @[src])
    writeLastAppliedSequence(cfg, 5)
    let t = runAgentTickRecorded(cfg, recordingDeps(a))
    check t.outcome.kind == aoConverged
    check a.sequences.len == 0
    check readLastAppliedSequence(cfg) == 5'u64
    check not tickDetection(t, TickRefusal()).found

  test "an empty or corrupt floor still fails the tick closed, and is not floor-missing":
    for content in ["", "not a number\n"]:
      let st = root / "corrupt" / $content.len / "agent"
      let src = manifestFile(root / "corrupt" / $content.len / "src", 3)
      let a = Applied()
      let cfg = agentCfg(st, @[src])
      createDir(parentDir(sequenceStatePath(cfg)))
      writeFile(sequenceStatePath(cfg), content)
      check not floorMissing(cfg)
      let t = runAgentTickRecorded(cfg, recordingDeps(a))
      check t.raised
      check a.sequences.len == 0
    # A dangling link and a directory where the floor belongs: neither is
    # missing (something is there), and neither may read as 0 -- a dangling
    # link is not ``fileExists``, which the plain agent reads as "nothing
    # applied yet".
    for kind in ["link", "dir"]:
      let st = root / "corrupt" / kind / "agent"
      let src = manifestFile(root / "corrupt" / kind / "src", 3)
      let a = Applied()
      let cfg = agentCfg(st, @[src])
      createDir(parentDir(sequenceStatePath(cfg)))
      if kind == "link":
        createSymlink(root / "corrupt" / kind / "nowhere",
                      sequenceStatePath(cfg))
      else:
        createDir(sequenceStatePath(cfg))
      check not floorMissing(cfg)
      expect CatchableError:
        discard readLastAppliedSequence(cfg)
      let t = runAgentTickRecorded(cfg, recordingDeps(a))
      check t.raised
      check a.sequences.len == 0

  test "the split agent is enrolled for the target its configuration names":
    let conf = root / "agent.conf"
    check not agentEnrolledFor(Target, conf)
    writeFile(conf, "target = " & Target & "\nsource = http://m.invalid/x\n")
    check agentEnrolledFor(Target, conf)
    check not agentEnrolledFor("another", conf)
    # A configuration that cannot be read errs on the side of demanding a
    # floor.
    writeFile(conf, "this is not key = value\nnonsense\n")
    check agentEnrolledFor(Target, conf)

suite "the split agent's fetch unit reads no manifest with a lost floor":
  # The fetch unit is a dynamic user that cannot read the floor; its first
  # step, as root, is the floor gate (``agent-floor-gate``), which leaves a
  # verdict for this run that the fetch reads before anything else
  # (spec §9.1, threat model T2).
  let me = getuid()

  proc fetchSources(dir: string): seq[string] =
    ## A valid sequence 3, an HTTP source and a file that does not decode:
    ## a fetch that read any of them would stage a manifest, report a
    ## source error or a rejection -- not the floor.
    writeFile(root / "garbage.rdm", "not a manifest")
    @[manifestFile(dir, 3), "http://manifests.invalid/m.rdm",
      root / "garbage.rdm"]

  proc countingDeps(fetched: ref int): AgentDeps =
    result.httpGet = proc(url: string; timeoutMs: int):
        tuple[ok: bool; missing: bool; body: seq[byte]; error: string] {.gcsafe.} =
      {.cast(gcsafe).}: inc fetched[]
      (false, false, @[], "must not be fetched")

  test "root's floor gate names the floor as the apply unit reads it":
    let st = scratch("gate-floor")
    let cfg = agentCfg(st, @[])
    check floorVerdict(cfg) == "missing"
    createDir(sequenceStatePath(cfg).parentDir)
    writeFile(sequenceStatePath(cfg), "")
    check floorVerdict(cfg) == "unreadable"
    writeFile(sequenceStatePath(cfg), "five\n")
    check floorVerdict(cfg) == "unreadable"
    writeFile(st / "elsewhere", "9\n")
    removeFile(sequenceStatePath(cfg))
    createSymlink(st / "elsewhere", sequenceStatePath(cfg))
    check floorVerdict(cfg) == "unreadable"
    removeFile(sequenceStatePath(cfg))
    writeLastAppliedSequence(cfg, 7)
    check floorVerdict(cfg) == "7"

  test "with root's verdict that the floor is lost, the fetch fetches, reads and decodes no manifest":
    for floor in ["missing", "unreadable"]:
      let dir = scratch("gate")
      writeFloorGateVerdict(dir, "run-1", floor, owner = me)
      let gate = readFloorGate(dir, "run-1", owner = me)
      check not gate.ok
      check floor in gate.why
      let fetched = new int
      let staging = scratch("gate-staging")
      let r = runAgentFetch(AgentConf(target: Target,
        sources: fetchSources(scratch("gate-src"))), anchors, staging,
        countingDeps(fetched), gate)
      check fetched[] == 0
      check r.kind == "aoFloorMissing"
      let latest = readFile(staging / StagingLatestName).strip()
      check not fileExists(staging / latest / StagedManifestName)
      check readFile(staging / latest / StagingResultName).startsWith(
        "aoFloorMissing\nfloor_missing\n")
      # The apply unit takes the refusal as the fetch unit's word: a
      # source error, never an outcome the fetch unit could raise for it.
      let copy = scratch("gate-copy")
      discard copyLatestStaging(staging, copy)
      check stagedResult(copy, Target).kind == aoSourceError

  test "with root's verdict naming a floor, the fetch selects and stages the manifest":
    # The positive control of the case above: the valid manifest, fetched
    # (alone: the other two sources fail the selection on their own).
    let dir = scratch("gate-ok")
    writeFloorGateVerdict(dir, "run-2", "5", owner = me)
    let gate = readFloorGate(dir, "run-2", owner = me)
    check gate.ok
    let fetched = new int
    let staging = scratch("gate-ok-staging")
    let r = runAgentFetch(AgentConf(target: Target,
      sources: @[manifestFile(scratch("gate-ok-src"), 3)]), anchors, staging,
      countingDeps(fetched), gate)
    check r.kind == "staged"
    let latest = readFile(staging / StagingLatestName).strip()
    check fileExists(staging / latest / StagedManifestName)

  test "the fetch fails closed on any verdict that is not root's for this run":
    let dir = scratch("gate-closed")
    # None at all, and a directory with none in it.
    check not readFloorGate(dir, "run-3", owner = me).ok
    createDir(dir)
    check not readFloorGate(dir, "run-3", owner = me).ok
    writeFloorGateVerdict(dir, "run-3", "5", owner = me)
    check readFloorGate(dir, "run-3", owner = me).ok
    # Another run's verdict, and a run without an invocation id.
    check not readFloorGate(dir, "run-4", owner = me).ok
    check not readFloorGate(dir, "", owner = me).ok
    # Not owned by the owner the fetch demands (root, in the unit).
    if me != Uid(0):
      check not readFloorGate(dir, "run-3").ok
    # A verdict others may write, and a directory others may write.
    let verdict = dir / FloorGateVerdictName
    setFilePermissions(verdict, {fpUserRead, fpUserWrite, fpGroupRead,
      fpGroupWrite, fpOthersRead, fpOthersWrite})
    check not readFloorGate(dir, "run-3", owner = me).ok
    setFilePermissions(verdict, {fpUserRead, fpUserWrite, fpGroupRead,
      fpOthersRead})
    check readFloorGate(dir, "run-3", owner = me).ok
    setFilePermissions(dir, {fpUserRead, fpUserWrite, fpUserExec,
      fpGroupRead, fpGroupWrite, fpGroupExec, fpOthersRead, fpOthersExec})
    check not readFloorGate(dir, "run-3", owner = me).ok
    # A verdict that is a link to one that would pass.
    let other = scratch("gate-other")
    writeFloorGateVerdict(other, "run-3", "5", owner = me)
    writeFloorGateVerdict(dir, "run-3", "5", owner = me)
    removeFile(verdict)
    createSymlink(other / FloorGateVerdictName, verdict)
    check not readFloorGate(dir, "run-3", owner = me).ok
    # A verdict without a floor, or with something else in its place.
    writeFloorGateVerdict(dir, "run-3", "", owner = me)
    check not readFloorGate(dir, "run-3", owner = me).ok
    writeFloorGateVerdict(dir, "run-3", "5; 0", owner = me)
    check not readFloorGate(dir, "run-3", owner = me).ok

  test "root's gate replaces whatever else is at its directory's path":
    let dir = scratch("gate-replaced")
    let elsewhere = scratch("gate-elsewhere")
    createDir(elsewhere)
    createSymlink(elsewhere, dir)
    writeFloorGateVerdict(dir, "run-5", "5", owner = me)
    check not symlinkExists(dir)
    check dirExists(dir)
    check not fileExists(elsewhere / FloorGateVerdictName)
    check readFloorGate(dir, "run-5", owner = me).ok

  test "the fetch unit's first step is root's floor gate, before its fetch":
    for observed in [false, true]:
      let u = agentFetchUnit("/repro/store/x/bin/repro", AgentUnitsInputs(),
                             observed)
      let gate = u.find("ExecStartPre=+/repro/store/x/bin/repro system " &
                        "addon agent-floor-gate\n")
      check gate >= 0
      check gate < u.find("ExecStart=/repro/store/x/bin/repro system " &
                          "addon agent-fetch\n")
      check fetchUnitExe(u) == "/repro/store/x/bin/repro"

suite "floor-missing is evidence":
  test "the tick's detection is DET-AO-7's floor-missing, off-host only":
    let d = tickDetection(RecordedTick(outcome: floorMissingOutcome(
      AgentConfig(target: Target, stateDir: root / "x"))), TickRefusal())
    check d.found
    check d.detector == edRollback
    check d.trigger == "floor-missing"
    check d.offHostOnly

  let sink = startSink(root / "evidence-sink")
  var h = newHost(root, "evidence-host", sink)
  h.withSequence()
  sink.enrol(h)

  test "the full engine's agent on an add-on host refuses the same way, and every tick records it":
    let src = manifestFile(h.root / "src", 3)
    let a = Applied()
    let cfg = AgentConfig(target: Target, sources: @[src], anchors: anchors,
                          stateDir: h.root / "agent")
    for i in 1 .. 2:
      let t = engineAgentTick(cfg, recordingDeps(a), h.evidence)
      check t.outcome.kind == aoFloorMissing
    check a.sequences.len == 0
    let recs = outboxRecords(h.site.outbox)
    let missing = recs.filterIt(it.detector == $edRollback and
                                it.trigger == "floor-missing")
    check missing.len == 2
    let beats = recs.filterIt(it.detector == $edAgentTick and
                              it.category == ecHeartbeat)
    check beats.len == 2
    check beats.allIt(it.field(FloorField) == "missing")
    # Off-host only: no local copy fills the records directory.
    check evidenceRecords("floor-missing", h.evidence.dir).len == 0
    h.ship()
    let report = runEvidenceCheck(CheckInputs(storeDir: sink.storeDir,
      hosts: @[enrolled(h)], nowMs: int64(epochTime() * 1000),
      silenceFactor: 3))
    check report.alerts.anyIt(it.host == h.credentialHost and
      it.detector == "DET-AO-7" and it.trigger == "floor-missing")

  sink.server.stop()

suite "the lost floor is re-established from the sink's record":
  let sink = startSink(root / "recovery-sink")
  var h = newHost(root, "recovery-host", sink)
  h.withSequence()
  sink.enrol(h)
  let hostsPath = root / "recovery.hosts"
  writeFile(hostsPath, renderHosts([enrolled(h)]))
  let cfg = AgentConfig(target: Target, anchors: anchors,
                        stateDir: h.root / "agent")
  let a = Applied()
  # The host applied sequence 5 (from the floor bootstrap wrote, 0) and its
  # ticks reported it; then the floor was lost (a restore) and a validly
  # signed, unexpired sequence 3 is served.
  writeLastAppliedSequence(cfg, 0)
  var c5 = cfg
  c5.sources = @[manifestFile(h.root / "src", 5)]
  discard engineAgentTick(c5, recordingDeps(a), h.evidence)
  discard engineAgentTick(c5, recordingDeps(a), h.evidence)   # converged
  h.ship()
  removeFile(sequenceStatePath(cfg))
  var c3 = cfg
  c3.sources = @[manifestFile(h.root / "src", 3)]
  let lost = engineAgentTick(c3, recordingDeps(a), h.evidence)
  h.ship()
  let exportPath = root / "recovery.floor"
  # The Evidence zone's step: `repro-evidence-sink addon-floor`.
  let exported = runSinkCli(["addon-floor", "--dir", sink.storeDir,
    "--hosts", hostsPath, "--host", h.credentialHost, "--target", Target,
    "--out", exportPath])

  test "the lost floor is re-established from the sink's export, then sequence 3 is refused and sequence 6 applies":
    check a.sequences == @[5'u64]
    check lost.outcome.kind == aoFloorMissing
    check exported == 0
    # The export is never overwritten.
    check runSinkCli(["addon-floor", "--dir", sink.storeDir, "--hosts",
      hostsPath, "--host", h.credentialHost, "--target", Target, "--out",
      exportPath]) == 1
    let r = recoverFloor(cfg, readFile(exportPath), [h.attestationKey],
                         [h.credentialHost])
    check r.verdict.value == 5'u64
    check r.raised.wrote
    check r.raised.previous.isNone
    check readLastAppliedSequence(cfg) == 5'u64
    recordFloorRecovered(Target, r, sequenceStatePath(cfg), h.evidence)
    let audit = outboxRecords(h.site.outbox).filterIt(
      it.trigger == "floor-recovered")
    check audit.len == 1
    check audit[0].field("recovered") == "5"
    check audit[0].field("previous") == "missing"
    check seqOf(audit[0]).valid
    # Sequence 3 is refused by the floor (C2), and no floor-missing.
    let t3 = engineAgentTick(c3, recordingDeps(a), h.evidence)
    check t3.outcome.kind == aoConverged
    check a.sequences == @[5'u64]
    var c6 = cfg
    c6.sources = @[manifestFile(h.root / "src", 6)]
    let t6 = engineAgentTick(c6, recordingDeps(a), h.evidence)
    check t6.outcome.kind == aoApplied
    check a.sequences == @[5'u64, 6'u64]
    check readLastAppliedSequence(cfg) == 6'u64

  test "the sink exports the highest floor the host reported, not a tick that found none":
    # The ticks after the recovery reported 5 and 6. Then an older floor
    # file comes back (a restore of a stale copy): the latest heartbeat
    # reports 2, and the export must still be 6, the highest the host held.
    writeLastAppliedSequence(cfg, 2)
    var c1 = cfg
    c1.sources = @[manifestFile(h.root / "src", 1)]
    check engineAgentTick(c1, recordingDeps(a), h.evidence).outcome.kind ==
      aoConverged
    h.ship()
    let x = floorExportFor(sink.storeDir, @[enrolled(h)], h.credentialHost,
                           Target)
    check x.found
    check x.value == 6'u64
    check floorExportFor(sink.storeDir, @[enrolled(h)], h.credentialHost,
                         "another-target").found == false
    check floorExportFor(sink.storeDir, @[], h.credentialHost, Target).found ==
      false

  # Forged and altered exports: each refused, with nothing written.
  let good = parseFloorRecord(readFile(exportPath))
  proc altered(f: proc (r: var EvidenceRecord)): string =
    var r = good.record
    f(r)
    renderFloorRecord(good.hostId, good.sinkSeq, encodeEvidenceRecord(r))
  proc refusedWithNothingWritten(text: string; keys: openArray[string];
                                 bound: openArray[string];
                                 target = Target): bool =
    let fresh = AgentConfig(target: target, stateDir: scratch("refused"))
    try:
      discard recoverFloor(fresh, text, keys, bound)
      false
    except FloorRecordError:
      not fileExists(sequenceStatePath(fresh))

  test "the export as the sink wrote it verifies":
    let fresh = AgentConfig(target: Target, stateDir: scratch("verifies"))
    check recoverFloor(fresh, good.render(),
      [h.attestationKey], [h.credentialHost]).raised.floor == good.record.
      floorValueOf().value

  test "an export whose floor was changed is refused":
    let lowered = altered(proc (r: var EvidenceRecord) =
      for f in r.fields.mitems:
        if f[0] == FloorField: f[1] = "1")
    check refusedWithNothingWritten(lowered, [h.attestationKey],
                                    [h.credentialHost])

  test "an export for another target is refused":
    let other = altered(proc (r: var EvidenceRecord) =
      for f in r.fields.mitems:
        if f[0] == "target": f[1] = "another")
    check refusedWithNothingWritten(other, [h.attestationKey],
                                    [h.credentialHost], target = "another")
    # The record unchanged, asked for another target.
    check refusedWithNothingWritten(good.render(),
      [h.attestationKey], [h.credentialHost], target = "another")

  test "an export whose signature was changed, or that is signed by another key, is refused":
    let badSig = altered(proc (r: var EvidenceRecord) =
      for f in r.fields.mitems:
        if f[0] == EvidenceSeqSignatureField: f[1] = "00".repeat(64))
    check refusedWithNothingWritten(badSig, [h.attestationKey],
                                    [h.credentialHost])
    let otherKey = ensureAttestationKey(root / "other.key").publicKeyHex
    check refusedWithNothingWritten(good.render(), [otherKey], [])

  test "an export naming another host is refused":
    let otherId = "ab".repeat(32)
    let moved = renderFloorRecord(otherId, good.sinkSeq, good.body)
    # Bound to this host's own credential id.
    check refusedWithNothingWritten(moved, [h.attestationKey],
                                    [h.credentialHost])
    # With the key given explicitly: the signature binds the id it names.
    check refusedWithNothingWritten(moved, [h.attestationKey], [])

  test "a record that is not a tick heartbeat, or not an export, is refused":
    let other = altered(proc (r: var EvidenceRecord) =
      r.detector = $edStore)
    check refusedWithNothingWritten(other, [h.attestationKey],
                                    [h.credentialHost])
    check refusedWithNothingWritten("not an export\n", [h.attestationKey],
                                    [h.credentialHost])

  test "a recovery never lowers a floor that is there":
    let higher = AgentConfig(target: Target, stateDir: root / "higher")
    writeLastAppliedSequence(higher, 9)
    let r = recoverFloor(higher, good.render(),
      [h.attestationKey], [h.credentialHost])
    check r.raised.previous == some(9'u64)
    check not r.raised.wrote
    check readLastAppliedSequence(higher) == 9'u64
    # An unreadable floor is left as it is.
    let torn = AgentConfig(target: Target, stateDir: root / "torn")
    createDir(parentDir(sequenceStatePath(torn)))
    writeFile(sequenceStatePath(torn), "")
    expect FloorRecordError:
      discard recoverFloor(torn, good.render(),
        [h.attestationKey], [h.credentialHost])
    check readFile(sequenceStatePath(torn)) == ""
    # Nor is a dangling link taken for an absent floor (or read as 0).
    let linked = AgentConfig(target: Target, stateDir: root / "linked")
    createDir(parentDir(sequenceStatePath(linked)))
    createSymlink(root / "linked" / "nowhere", sequenceStatePath(linked))
    expect FloorRecordError:
      discard recoverFloor(linked, good.render(),
        [h.attestationKey], [h.credentialHost])
    check symlinkExists(sequenceStatePath(linked))
    check not fileExists(root / "linked" / "nowhere")

  test "bootstrap writes the enrolled target's floor, 0 for a new host":
    let st = root / "boot-new" / "state"
    let w = writeBootstrapFloor(Target, BootstrapFloor(), st)
    check w.path == st / "deploy-agent" / (Target & ".seq")
    check readFile(w.path) == "0\n"
    check w.raised.wrote
    for d in [st, st / "deploy-agent"]:
      check (getFilePermissions(d) * {fpGroupRead, fpGroupWrite, fpGroupExec,
        fpOthersRead, fpOthersWrite, fpOthersExec}).card == 0
    # The agent then finds a floor, not a lost one.
    let enrolledCfg = AgentConfig(target: Target, stateDir: st,
                                  floorRequired: true)
    check not floorMissing(enrolledCfg)
    # No agent, no floor.
    check writeBootstrapFloor("", BootstrapFloor(), root / "boot-none").path == ""
    check not dirExists(root / "boot-none")

  test "bootstrap keeps a floor that is there, byte for byte, and --floor-from writes the recovered value":
    let st = root / "boot-kept" / "state"
    let cfgK = AgentConfig(target: Target, stateDir: st)
    writeLastAppliedSequence(cfgK, 7)
    var before: Stat
    discard stat(sequenceStatePath(cfgK).cstring, before)
    let w = writeBootstrapFloor(Target, BootstrapFloor(), st)
    var after: Stat
    discard stat(sequenceStatePath(cfgK).cstring, after)
    check not w.raised.wrote
    check w.raised.floor == 7'u64
    check before.st_ino == after.st_ino
    # A known host re-bootstrapped: its floor comes from the sink's record.
    let st2 = root / "boot-recovered" / "state"
    let opts = BootstrapOptions(agentTarget: Target, floorFrom: exportPath,
                                floorAttestationKey: h.attestationKey)
    let v = verifyBootstrapFloor(opts, st2)
    check v.found
    check v.verdict.value == 5'u64
    let w2 = writeBootstrapFloor(Target, v, st2)
    check readLastAppliedSequence(AgentConfig(target: Target,
      stateDir: st2)) == 5'u64
    check w2.raised.wrote
    # A kept floor below the recovered value is raised to it; above, kept.
    writeLastAppliedSequence(cfgK, 3)
    check writeBootstrapFloor(Target, v, st).raised.floor == 5'u64
    writeLastAppliedSequence(cfgK, 11)
    check writeBootstrapFloor(Target, v, st).raised.floor == 11'u64

  test "bootstrap refuses a --floor-from it cannot verify, before anything is written":
    let st = root / "boot-refused" / "state"
    for opts in [
        BootstrapOptions(agentTarget: Target, floorFrom: exportPath),
        BootstrapOptions(floorFrom: exportPath,
                         floorAttestationKey: h.attestationKey),
        BootstrapOptions(agentTarget: Target,
                         floorAttestationKey: h.attestationKey),
        BootstrapOptions(agentTarget: "another", floorFrom: exportPath,
                         floorAttestationKey: h.attestationKey),
        BootstrapOptions(agentTarget: Target, floorFrom: exportPath,
          floorAttestationKey: ensureAttestationKey(root / "other2.key").
            publicKeyHex)]:
      expect AddonBootstrapError:
        discard verifyBootstrapFloor(opts, st)
    check not dirExists(st)
    check not verifyBootstrapFloor(BootstrapOptions(agentTarget: Target),
                                   st).found

  sink.server.stop()

proc floorAlerts(r: CheckReport; h: HostFixture; trigger: string): seq[Alert] =
  r.alerts.filterIt(it.host == h.credentialHost and
    it.detector == "DET-AO-7" and it.trigger == trigger)

proc checkAt(sink: SinkFixture; h: HostFixture): CheckReport =
  runEvidenceCheck(CheckInputs(storeDir: sink.storeDir,
    hosts: @[enrolled(h)], nowMs: int64(epochTime() * 1000),
    silenceFactor: 3, sinkHostId: sinkHostOf(sink.storeDir)))

suite "a floor that went down is seen off the host":
  # A host applied sequence 5; then it is re-bootstrapped without
  # --floor-from (bootstrap cannot tell a re-bootstrap from a first one, so
  # it writes 0), and a validly signed, unexpired, OLDER sequence 3 applies.
  # Bootstrap cannot prevent it; the off-host check must show it.
  let sink = startSink(root / "regressed-sink")
  var h = newHost(root, "regressed-host", sink)
  h.withSequence()
  sink.enrol(h)
  let st = h.root / "agent"
  let cfg = AgentConfig(target: Target, anchors: anchors, stateDir: st)
  let a = Applied()
  discard writeBootstrapFloor(Target, BootstrapFloor(), st)
  var c5 = cfg
  c5.sources = @[manifestFile(h.root / "src", 5)]
  discard engineAgentTick(c5, recordingDeps(a), h.evidence)
  discard engineAgentTick(c5, recordingDeps(a), h.evidence)
  h.ship()
  let before = checkAt(sink, h)
  removeFile(sequenceStatePath(cfg))
  discard writeBootstrapFloor(Target, BootstrapFloor(), st)   # 0 again
  var c3 = cfg
  c3.sources = @[manifestFile(h.root / "src", 3)]
  discard engineAgentTick(c3, recordingDeps(a), h.evidence)   # applies 3
  discard engineAgentTick(c3, recordingDeps(a), h.evidence)   # floor 3 again
  discard engineAgentTick(c3, recordingDeps(a), h.evidence)
  h.ship()
  let after = checkAt(sink, h)

  test "a tick reporting a lower floor than an earlier one raises floor-regressed, once":
    check a.sequences == @[5'u64, 3'u64]   # the replay the alert is about
    check floorAlerts(before, h, "floor-regressed").len == 0
    let r = floorAlerts(after, h, "floor-regressed")
    check r.len == 1
    if r.len == 1:
      check "sequence floor 3, lower than the 5" in r[0].detail
      check "target " & Target in r[0].detail

  sink.server.stop()

suite "the first floor of a host that never applied":
  let sink = startSink(root / "initial-sink")
  var h = newHost(root, "initial-host", sink)
  h.withSequence()
  sink.enrol(h)

  test "--initial writes floor 0 only where there is no floor at all":
    let fresh = AgentConfig(target: Target, stateDir: scratch("initial") / "st")
    let path = initialiseFloor(fresh)
    check path == sequenceStatePath(fresh)
    check readFile(path) == "0\n"
    check readLastAppliedSequence(AgentConfig(target: Target,
      stateDir: fresh.stateDir, floorRequired: true)) == 0'u64
    for d in [fresh.stateDir, parentDir(path)]:
      check (getFilePermissions(d) * {fpGroupRead, fpGroupWrite, fpGroupExec,
        fpOthersRead, fpOthersWrite, fpOthersExec}).card == 0
    # Anything there, in any form, is refused and left as it is.
    proc place(kind: string): AgentConfig =
      result = AgentConfig(target: Target, stateDir: scratch("present-" & kind))
      let p = sequenceStatePath(result)
      createDir(parentDir(p))
      case kind
      of "floor": writeFile(p, "7\n")
      of "empty": writeFile(p, "")
      of "dangling": createSymlink(result.stateDir / "nowhere", p)
      of "link":
        writeFile(result.stateDir / "elsewhere", "9\n")
        createSymlink(result.stateDir / "elsewhere", p)
      of "dir": createDir(p)
      of "fifo": doAssert mkfifo(p.cstring, 0o600) == 0
    for kind in ["floor", "empty", "dangling", "link", "dir", "fifo"]:
      let c = place(kind)
      let p = sequenceStatePath(c)
      var st0: Stat
      doAssert lstat(p.cstring, st0) == 0
      var refused = false
      try: discard initialiseFloor(c)
      except FloorRecordError: refused = true
      checkpoint kind
      check refused
      var st1: Stat
      check lstat(p.cstring, st1) == 0
      check st1.st_ino == st0.st_ino and st1.st_mode == st0.st_mode
      if kind == "floor": check readFile(p) == "7\n"
      if kind == "link": check readFile(c.stateDir / "elsewhere") == "9\n"

  test "the initial floor is recorded, numbered, and raised off the host":
    let path = h.root / "agent" / "deploy-agent" / (Target & ".seq")
    check recordFloorInitialised(Target, path, "alice", h.evidence) == ""
    let rec = outboxRecords(h.site.outbox).filterIt(
      it.trigger == "floor-initialised")
    check rec.len == 1
    check rec[0].detector == $edRollback
    check rec[0].category == ecDetection
    check rec[0].field("operator") == "alice"
    check rec[0].field(FloorField) == "0"
    check seqOf(rec[0]).valid
    # An initialisation is never a floor carrier.
    check floorCarrierRefusal(rec[0], Target).len > 0
    h.ship()
    let r = floorAlerts(checkAt(sink, h), h, "floor-initialised")
    check r.len == 1

  test "floor-recover takes --from or --initial, never both":
    check runFloorRecoverCommand(Target, "", "") == 2
    check runFloorRecoverCommand(Target, "x.floor", "", initial = true) == 2
    check runFloorRecoverCommand(Target, "", "ab", initial = true) == 2
    check runFloorRecoverCommand("", "", "", initial = true) == 2

  sink.server.stop()

removeDir(root)
