## Unit tests for the development host's acceptance check
## (``repro_addon/arch_acceptance``; add-on mode spec §12.5).
##
## Each case builds a state directory the way the switch leaves it on the
## host -- ``generations/<id>/log/apply.log`` written with the switch's own
## ``appendAuditRecord``, ``recordGuardEvent`` and ``recordRolledBack``, the
## committed generation's envelope and the evidence records with their own
## writers, the stored ``addon-user.profile`` in the canonical text form,
## ``generations/<id>/root-snapshot`` and ``addon-agent`` in the records'
## formats -- and judges it. The milestone's
## negative controls are cases here:
##
## - a generation log with no snapshot number, as a profile with
##   ``rootSnapshot`` ``off`` leaves it, is caught by condition 3;
## - a generation with a ``secret`` object, and a deploy-agent apply, before
##   the decision-110 lift, are each caught by condition 2.
##
## The generations that rightly take no root snapshot (generation 0, a
## rollback, the revert of a failed attempt) pass, and each has a control in
## which the engine's record of its kind is missing or says something else.
##
## *Mocking.* None of the add-on's code is replaced. The state directory is
## a fixture tree in a temporary directory, because the build host has no
## add-on state; the gate record is a JSON text shaped as the VM gates'
## measurement records are (``reprobuild``, ``date``, ``vmCells``). The live half -- a real host's state after the runbook --
## is AR7's acceptance record itself.

import std/[json, os, strutils, tables, times, unittest]

import repro_infra/[audit_log, gen_envelope, state_dir]
import repro_addon/[addon_apply, agent_record, arch_acceptance, evidence,
  root_snapshot, static_tree]

const
  E = "0123456789abcdef0123456789abcdef01234567"
  Key1 = "0123456789abcdef0123456789abcdef"
  Key2 = "fedcba9876543210fedcba9876543210"
  # An instant on 2026-12-10, after the gate record's date.
  ApplyTime = 1797000000'i64

  PlainProfile = "addOn {\n  rootSnapshot = \"required\"\n" &
    "  omarchyAccount = \"zahary\"\n}\n"
  SecretProfile = PlainProfile &
    "secrets.secretFile {\n  service = \"nut\"\n  name = \"upsmon-arch\"\n}\n"

const
  LinkProfile = "addOn {\n  rootSnapshot = \"required\"\n" &
    "  omarchyAccount = \"zahary\"\n  networkGuard {\n    timeout = 300\n" &
    "    keep = [\"eno1 192.168.100.0/24\"]\n    outOfBand = [\"wt0\"]\n  }\n}\n" &
    "linux.networkLink {\n  name = \"home0\"\n  kind = \"ipvlan\"\n" &
    "  parentMac = \"d8:5e:d3:a9:dc:df\"\n  addresses = [\"10.100.0.4/24\"]\n}\n"

proc gateRecord(commit = E; date = "2026-12-05"; guardGreen = true): string =
  var cells = newJArray()
  for g in GuardGates:
    cells.add(%*{"gate": g, "base": OmarchyBase, "mutation": "",
      "tipAtStart": commit, "verdict": (if guardGreen: "green" else: "red")})
  cells.add(%*{"gate": "e2e_addon_confirm_or_revert", "base": OmarchyBase,
    "mutation": "", "tipAtStart": commit, "verdict": "green"})
  # A falsifier's cell is red by design and must not count.
  cells.add(%*{"gate": "e2e_addon_confirm_or_revert", "base": OmarchyBase,
    "mutation": "guard-skips-arm", "tipAtStart": commit, "verdict": "red"})
  $(%*{"reprobuild": commit, "date": date, "vmCells": cells})

proc newState(): string =
  result = getTempDir() / ("t_addon_arch_acceptance_" & $epochTime().int64 &
    "_" & $getCurrentProcessId())
  removeDir(result)
  createDir(result)

const
  # Generation ids are digests: their text order is not the commit order.
  G0 = "f0000000000000000000000000000000"
  G1 = "30000000000000000000000000000000"
  G2 = "a0000000000000000000000000000000"
  G3 = "10000000000000000000000000000000"

proc addGeneration(state, gen: string; profile = PlainProfile;
                   snapshotNumber = 7; key = Key1; owned = true;
                   agent = false; guard: seq[string] = @[];
                   storedProfile = true; previous = ""; committed = true) =
  ## One generation as the switch leaves it, committed after ``previous``;
  ## or, with ``committed = false``, an attempt that did not commit.
  createDir(generationLogDir(state, gen))
  let log = applyLogPath(state, gen)
  appendAuditRecord(log, AuditRecord(timestamp: ApplyTime,
    operationKind: "addon.switch", resourceAddress: "generation:" & gen,
    outcome: "applied", recordClass: "live-state"))
  if snapshotNumber >= 0:
    appendAuditRecord(log, AuditRecord(timestamp: ApplyTime + 1,
      operationKind: RootSnapshotOp,
      resourceAddress: (if snapshotNumber > 0: "snapper:root#" & $snapshotNumber
                        else: "snapper:(unrecorded)"),
      outcome: "taken", diagnostic: "repro-addon=" & key,
      recordClass: "live-state"))
  # The guard's records as the switch writes them.
  for g in guard:
    doAssert recordGuardEvent(state, gen, repeat('a', 32), g, "") == ""
  if storedProfile:
    writeFile(generationDir(state, gen) / AddonUserProfileName, profile)
  if committed:
    writeGenerationEnvelope(pointerPath(state, gen), GenerationEnvelope(
      schemaVersion: GenSchemaVersion, generationId: gen,
      activationTimestamp: ApplyTime, hostIdentity: "arch",
      profileText: profile, previousGenerationId: previous))
  if owned and committed and snapshotNumber > 0:
    writeFile(generationSnapshotPath(state, gen), key & "\n")
  if agent:
    writeFile(agentRecordPath(state, gen),
      render(AgentRecord(deploymentId: "d-1", sequence: 5)))

proc addGeneration0(state: string) =
  ## Bootstrap's: the switch stores an empty operator profile for it.
  addGeneration(state, G0, profile = "\n", snapshotNumber = -1)

proc applyEvidence(state, purpose, previous: string) =
  ## The record a committed apply leaves (``recordApplyEvidence``), on a host
  ## without an Evidence sink, so with no attestation and no generation id.
  discard recordEvidence(EvidenceEvent(detector: edApply, category: ecAudit,
    trigger: "applied", kind: "apply", fields: @[("purpose", purpose),
      ("sequence", "0"), ("previousGeneration", previous)], attest: true),
    EvidenceSite(stateDir: state, dir: state / "addon" / "evidence",
      confPath: state / "no-evidence.conf",
      attestationKey: state / "no-attestation.key", host: "arch"))

proc failedEvidence(state, purpose, asGeneration: string) =
  ## The record an operator's apply that was rolled back leaves.
  discard recordEvidence(EvidenceEvent(detector: edRollback,
    category: ecDetection, trigger: "rolled-back", fields: @[
      ("purpose", purpose), ("sequence", "0"),
      ("message", "the switch was rolled back to x (re-applied as " &
        "generation " & asGeneration & "): the network guard fired")],
    attest: true),
    EvidenceSite(stateDir: state, dir: state / "addon" / "evidence",
      confPath: state / "no-evidence.conf",
      attestationKey: state / "no-attestation.key", host: "arch"))

proc inputs(state: string): ArchAcceptanceInputs =
  ArchAcceptanceInputs(stateDir: state, engineCommit: E, engineOnAgents: true,
    gateRecordJson: gateRecord(), profileCommit: "infra@0909f3297",
    a14RecordText: "A14 candidate: rpi2 (Raspberry Pi OS 13 armhf)",
    runbookAttested: true)

suite "AR7 acceptance: a host that meets §12.5":
  test "bootstrap, two operator generations with their snapshots, no secret":
    let s = newState()
    addGeneration0(s)
    addGeneration(s, G1, snapshotNumber = 7, key = Key1, previous = G0)
    addGeneration(s, G2, snapshotNumber = 8, key = Key2, previous = G1)
    let r = checkArchAcceptance(inputs(s))
    checkpoint render(r)
    check r.passed
    check r.generations == @[G0, G1, G2]
    check "generation " & G2 & ": snapshot root#8 repro-addon=" & Key2 in
      r.conditionOf(3).details.join("\n")

suite "AR7 acceptance: condition 3 (the negative control)":
  test "a log with no snapshot number (rootSnapshot off) fails condition 3":
    let s = newState()
    addGeneration(s, "1", snapshotNumber = -1)   # rootSnapshot: off
    let r = checkArchAcceptance(inputs(s))
    check not r.conditionOf(3).ok
    check "names no root snapshot" in r.conditionOf(3).details.join("\n")

  test "a snapshot whose number was never recorded fails condition 3":
    let s = newState()
    addGeneration(s, "1", snapshotNumber = 0)
    check not checkArchAcceptance(inputs(s)).conditionOf(3).ok

  test "a log naming another key than the generation owns fails condition 3":
    let s = newState()
    addGeneration(s, "1", key = Key1, owned = false)
    writeFile(generationSnapshotPath(s, "1"), Key2 & "\n")
    check not checkArchAcceptance(inputs(s)).conditionOf(3).ok

  test "a snapshot snapper created after the apply began fails condition 3":
    let s = newState()
    addGeneration(s, "1", snapshotNumber = 7)
    var inp = inputs(s)
    inp.snapshotCreated[7] = ApplyTime + 60
    check not checkArchAcceptance(inp).conditionOf(3).ok
    inp.snapshotCreated[7] = ApplyTime - 1
    check checkArchAcceptance(inp).conditionOf(3).ok

suite "AR7 acceptance: generations that rightly take no root snapshot":
  proc rehearsal(): string =
    ## The runbook's steps 4 and 5: bootstrap, the trivial generation, and a
    ## rollback to generation 0.
    result = newState()
    addGeneration0(result)
    addGeneration(result, G1, previous = G0)
    applyEvidence(result, "apply", G0)
    addGeneration(result, G2, profile = "\n", snapshotNumber = -1,
      previous = G1)

  test "a rehearsed rollback passes, and rolling forward again":
    let s = rehearsal()
    applyEvidence(s, "rollback", G1)
    addGeneration(s, G3, snapshotNumber = 8, key = Key2, previous = G2)
    applyEvidence(s, "apply", G2)
    let r = checkArchAcceptance(inputs(s))
    checkpoint render(r)
    check r.passed
    check "a rollback to the profile of " & G0 in
      r.conditionOf(3).details.join("\n")

  test "a rollback without its evidence record fails condition 3":
    let r = checkArchAcceptance(inputs(rehearsal()))
    checkpoint render(r)
    check not r.conditionOf(3).ok

  test "a fresh apply without a snapshot fails, though its profile is an old one":
    let s = rehearsal()
    applyEvidence(s, "apply", G1)
    check not checkArchAcceptance(inputs(s)).conditionOf(3).ok
    # A second record that calls it a rollback contradicts the first.
    applyEvidence(s, "rollback", G1)
    check not checkArchAcceptance(inputs(s)).conditionOf(3).ok

  test "a rollback's record does not exempt a profile no generation had":
    let s = newState()
    addGeneration0(s)
    addGeneration(s, G1, previous = G0)
    addGeneration(s, G2, snapshotNumber = -1, previous = G1, profile =
      "addOn {\n  rootSnapshot = \"off\"\n  omarchyAccount = \"zahary\"\n}\n")
    applyEvidence(s, "rollback", G1)
    check not checkArchAcceptance(inputs(s)).conditionOf(3).ok

  test "only the first generation is bootstrap's, and only with an empty profile":
    let s = newState()
    addGeneration0(s)
    addGeneration(s, G1, profile = "\n", snapshotNumber = -1, previous = G0)
    let r = checkArchAcceptance(inputs(s))
    checkpoint render(r)
    check not r.conditionOf(3).ok
    check r.conditionOf(3).details.join("\n").count("names no root snapshot") == 1

  test "a generation without a stored profile fails conditions 2 and 4":
    let s = newState()
    addGeneration0(s)
    addGeneration(s, G1, previous = G0, storedProfile = false)
    let r = checkArchAcceptance(inputs(s))
    check not r.conditionOf(2).ok
    check not r.conditionOf(4).ok

  test "a generation missing from the copy fails condition 3":
    let s = newState()
    addGeneration0(s)
    addGeneration(s, G2, previous = G1)
    let r = checkArchAcceptance(inputs(s))
    check not r.conditionOf(3).ok
    check "is missing from the state directory" in
      r.conditionOf(3).details.join("\n")

  test "a pending switch fails condition 3":
    let s = newState()
    addGeneration0(s)
    check checkArchAcceptance(inputs(s)).conditionOf(3).ok
    writePendingMarker(s, PendingMarker(status: "in-progress", attempt: G1))
    check not checkArchAcceptance(inputs(s)).conditionOf(3).ok

suite "AR7 acceptance: the network guard's revert":
  proc reverted(record = true; revertProfile = PlainProfile): string =
    ## The runbook's step 6 with the guard firing: the attempt G2 took its
    ## snapshot and armed the guard, and G3 is its revert to G1.
    result = newState()
    addGeneration0(result)
    addGeneration(result, G1, previous = G0)
    addGeneration(result, G2, profile = LinkProfile, snapshotNumber = 8,
      key = Key2, guard = @["armed"], committed = false)
    addGeneration(result, G3, profile = revertProfile, snapshotNumber = -1,
      previous = G1)
    if record:
      recordRolledBack(result, G2, G1, G3, "the network guard fired", false)

  test "an attempt the guard reverted, and its revert, pass":
    let r = checkArchAcceptance(inputs(reverted()))
    checkpoint render(r)
    check r.passed
    check r.generations == @[G0, G1, G3, G2]
    check "the revert of a failed attempt to " & G1 in
      r.conditionOf(3).details.join("\n")

  test "a second attempt after the revert is judged against it":
    let s = reverted()
    addGeneration(s, "b0", profile = LinkProfile, snapshotNumber = 9,
      previous = G3)
    let r = checkArchAcceptance(inputs(s))
    check r.conditionOf(3).ok
    check not r.conditionOf(4).ok          # it shows no guard

  test "without the rolled-back record both the attempt and the revert fail":
    let r = checkArchAcceptance(inputs(reverted(record = false)))
    checkpoint render(r)
    let d = r.conditionOf(3).details.join("\n")
    check not r.conditionOf(3).ok
    check "generation " & G2 & " did not commit" in d
    check "generation " & G3 & ": its log names no root snapshot" in d
    check not r.conditionOf(4).ok

  test "a revert that does not hold the profile it went back to fails":
    check not checkArchAcceptance(inputs(reverted(
      revertProfile = PlainProfile & "\n# not the same\n"))).conditionOf(3).ok

  test "a reverted attempt that never armed the guard fails condition 4":
    let s = newState()
    addGeneration0(s)
    addGeneration(s, G2, profile = LinkProfile, committed = false)
    addGeneration(s, G3, profile = "\n", snapshotNumber = -1, previous = G0)
    recordRolledBack(s, G2, G0, G3, "a step failed", false)
    let r = checkArchAcceptance(inputs(s))
    check r.conditionOf(3).ok
    check not r.conditionOf(4).ok

  test "a reverted attempt without a snapshot passes only as a rollback":
    let s = newState()
    addGeneration0(s)
    addGeneration(s, G1, previous = G0)
    addGeneration(s, G2, profile = "\n", snapshotNumber = -1,
      committed = false)
    addGeneration(s, G3, snapshotNumber = -1, previous = G1)
    recordRolledBack(s, G2, G1, G3, "a step failed", false)
    check not checkArchAcceptance(inputs(s)).conditionOf(3).ok
    failedEvidence(s, "apply", G3)
    check not checkArchAcceptance(inputs(s)).conditionOf(3).ok
    failedEvidence(s, "rollback", G3)
    check checkArchAcceptance(inputs(s)).conditionOf(3).ok

  test "the reverted attempt's snapshot number may be used again":
    # The revert deleted root#8, and snapper gave 8 to the retry's.
    let s = reverted()
    addGeneration(s, "b0", profile = LinkProfile, snapshotNumber = 8,
      previous = G3, guard = @["armed", "disarmed"])
    var inp = inputs(s)
    inp.snapshotCreated[8] = ApplyTime - 1
    check checkArchAcceptance(inp).passed
    inp.snapshotCreated[8] = ApplyTime + 1000
    let r = checkArchAcceptance(inp)
    let d = r.conditionOf(3).details.join("\n")
    check "generation b0: snapshot root#8 was created after" in d
    check "generation " & G2 & ": snapshot root#8 was created after" notin d

  test "the revert of an attempt that never got an id fails, and says so":
    let s = newState()
    addGeneration0(s)
    addGeneration(s, G1, previous = G0)
    addGeneration(s, G3, snapshotNumber = -1, previous = G1)
    recordRolledBack(s, "", G1, G3, "the switch died at step 2", false)
    let r = checkArchAcceptance(inputs(s))
    check not r.conditionOf(3).ok
    check "an attempt that never got an id" in
      r.conditionOf(3).details.join("\n")

  proc stageEnvelope(state, gen: string; text = PlainProfile) =
    ## What a guarded switch stages: the composed profile, from which the
    ## switch leaves the network links out.
    writeGenerationEnvelope(stagedEnvelopePath(state, gen), GenerationEnvelope(
      schemaVersion: GenSchemaVersion, generationId: gen,
      activationTimestamp: ApplyTime, hostIdentity: "arch",
      profileText: text, previousGenerationId: G1))

  test "a guarded attempt that stored no profile must still show the guard":
    # The staged text shows no link, so only the envelope's being there tells
    # that the network changed. b0 is the record-only replay's directory.
    proc attempt(guard: seq[string]; replayed: bool): ArchAcceptanceReport =
      let s = newState()
      addGeneration0(s)
      addGeneration(s, G1, previous = G0)
      addGeneration(s, G2, committed = false, storedProfile = false,
        snapshotNumber = 8, key = Key2, guard = guard)
      stageEnvelope(s, G2)
      if replayed:
        addGeneration(s, "b0", profile = LinkProfile, committed = false,
          snapshotNumber = 8, key = Key2)
      addGeneration(s, G3, snapshotNumber = -1, previous = G1)
      recordRolledBack(s, G2, G1, G3, "a step failed", false)
      checkArchAcceptance(inputs(s))
    for replayed in [false, true]:
      check attempt(@["armed"], replayed).passed
      check not attempt(@[], replayed).conditionOf(4).ok

  test "a guarded attempt's secret shows in its staged envelope":
    let s = newState()
    addGeneration0(s)
    addGeneration(s, G1, previous = G0)
    addGeneration(s, G2, committed = false, storedProfile = false,
      snapshotNumber = 8, key = Key2, guard = @["armed"])
    stageEnvelope(s, G2, SecretProfile)
    addGeneration(s, G3, snapshotNumber = -1, previous = G1)
    recordRolledBack(s, G2, G1, G3, "a step failed", false)
    check not checkArchAcceptance(inputs(s)).conditionOf(2).ok

suite "AR7 acceptance: an interrupted switch":
  test "a try that recovery replayed to completion passes":
    # The replay commits under a new id and carries the snapshot key on.
    let s = newState()
    addGeneration0(s)
    addGeneration(s, G2, committed = false, storedProfile = false)
    addGeneration(s, G1, previous = G0)
    let r = checkArchAcceptance(inputs(s))
    checkpoint render(r)
    check r.passed
    check "generation " & G2 & ": an interrupted try of the switch that " &
      "ended as generation " & G1 in r.conditionOf(3).details.join("\n")

  test "a try whose snapshot belongs to no other switch fails":
    let s = newState()
    addGeneration0(s)
    addGeneration(s, G2, committed = false)
    addGeneration(s, G1, previous = G0, snapshotNumber = 8, key = Key2)
    check not checkArchAcceptance(inputs(s)).conditionOf(3).ok

  test "a try without a snapshot fails":
    let s = newState()
    addGeneration0(s)
    addGeneration(s, G2, committed = false, snapshotNumber = -1)
    addGeneration(s, G1, previous = G0)
    check not checkArchAcceptance(inputs(s)).conditionOf(3).ok

  test "a reverted attempt takes the profile its record-only replay stored":
    # A switch without network changes: G2 failed before it stored its
    # profile, b0 is the replay that recorded its writes, G3 the revert.
    proc tries(profile: string): ArchAcceptanceReport =
      let s = newState()
      addGeneration0(s)
      addGeneration(s, G2, committed = false, storedProfile = false)
      addGeneration(s, "b0", profile = profile, committed = false)
      addGeneration(s, G3, profile = "\n", snapshotNumber = -1, previous = G0)
      recordRolledBack(s, G2, G0, G3, "a step failed", false)
      checkArchAcceptance(inputs(s))
    check tries(PlainProfile).passed
    check not tries(SecretProfile).conditionOf(2).ok

  test "two tries of one switch do not vouch for each other":
    let s = newState()
    addGeneration0(s)
    addGeneration(s, G1, committed = false)
    addGeneration(s, G2, committed = false)
    check not checkArchAcceptance(inputs(s)).conditionOf(3).ok

suite "AR7 acceptance: condition 2 (the negative controls)":
  test "a secret object before the decision-110 lift fails condition 2":
    let s = newState()
    addGeneration(s, "1", profile = SecretProfile)
    let r = checkArchAcceptance(inputs(s))
    check not r.conditionOf(2).ok
    check "nut/upsmon-arch" in r.conditionOf(2).details.join("\n")

  test "a deploy-agent apply before the lift fails condition 2":
    let s = newState()
    addGeneration(s, "1", agent = true)
    let r = checkArchAcceptance(inputs(s))
    check not r.conditionOf(2).ok
    check "deploy agent" in r.conditionOf(2).details.join("\n")

  test "an unreadable agent record still counts as a deploy-agent apply":
    let s = newState()
    addGeneration(s, "1")
    writeFile(agentRecordPath(s, "1"), "garbage\n")
    check not checkArchAcceptance(inputs(s)).conditionOf(2).ok

  test "after a secrets-only lift, a secret passes and an agent apply does not":
    let s = newState()
    addGeneration(s, "1", profile = SecretProfile)
    var inp = inputs(s)
    inp.decision110 = "2026-12-20 Zahary Karadjov, spec §13 decision 200"
    check checkArchAcceptance(inp).conditionOf(2).ok
    addGeneration(s, "2", agent = true, key = Key2, snapshotNumber = 8,
      previous = "1")
    check not checkArchAcceptance(inp).conditionOf(2).ok
    inp.decision110AllowsAgent = true
    check checkArchAcceptance(inp).conditionOf(2).ok

suite "AR7 acceptance: condition 4":
  test "the checker reads the record the switch writes":
    check NetworkGuardOp == NetworkGuardLogOp

  test "each generation is compared with the one it was committed after":
    # In text order G2 would follow G1; it was committed after G0.
    let s = newState()
    addGeneration0(s)
    addGeneration(s, G2, profile = LinkProfile, previous = G0,
      guard = @["armed", "disarmed"])
    addGeneration(s, G1, profile = LinkProfile, previous = G2,
      snapshotNumber = 8, key = Key2)
    let r = checkArchAcceptance(inputs(s))
    checkpoint render(r)
    check r.conditionOf(4).ok

  test "a network generation whose log does not show the guard fails":
    let s = newState()
    addGeneration(s, "1", profile = LinkProfile)
    let r = checkArchAcceptance(inputs(s))
    checkpoint render(r)
    check not r.conditionOf(4).ok
    check "no " & NetworkGuardOp & " record" in r.conditionOf(4).details.join("\n")

  test "a network generation whose log shows armed and disarmed passes":
    let s = newState()
    addGeneration(s, "1", profile = LinkProfile, guard = @["armed", "disarmed"])
    check checkArchAcceptance(inputs(s)).conditionOf(4).ok

  test "removing the link is a network generation too":
    let s = newState()
    addGeneration(s, "1", profile = LinkProfile, guard = @["armed", "disarmed"])
    addGeneration(s, "2", key = Key2, snapshotNumber = 8, previous = "1")
    let r = checkArchAcceptance(inputs(s))
    checkpoint render(r)
    check not r.conditionOf(4).ok
    check r.conditionOf(4).details.len == 1
    check r.conditionOf(4).details[0].startsWith("generation 2 changes network objects")

  test "without the operator's attestation condition 4 fails":
    let s = newState()
    addGeneration(s, "1")
    var inp = inputs(s)
    inp.runbookAttested = false
    check not checkArchAcceptance(inp).conditionOf(4).ok

suite "AR7 acceptance: conditions 1, 5 and 6":
  test "a gate record at another commit, or not on agents, fails condition 1":
    let s = newState()
    addGeneration(s, "1")
    var inp = inputs(s)
    inp.gateRecordJson = gateRecord(commit = "d7fa28b748" & "0".repeat(30))
    check not checkArchAcceptance(inp).conditionOf(1).ok
    inp = inputs(s)
    inp.engineOnAgents = false
    check not checkArchAcceptance(inp).conditionOf(1).ok

  test "a red guard gate, or a record dated after the first apply, fails":
    let s = newState()
    addGeneration(s, "1")
    var inp = inputs(s)
    inp.gateRecordJson = gateRecord(guardGreen = false)
    check not checkArchAcceptance(inp).conditionOf(1).ok
    inp.gateRecordJson = gateRecord(date = "2027-01-01")
    check not checkArchAcceptance(inp).conditionOf(1).ok

  test "a profile not from an infra commit fails condition 5":
    let s = newState()
    addGeneration(s, "1")
    var inp = inputs(s)
    inp.profileCommit = "/root/repro-addon/profile"
    check not checkArchAcceptance(inp).conditionOf(5).ok

  test "an A14 record naming arch fails condition 6; Arch Linux does not":
    let s = newState()
    addGeneration(s, "1")
    var inp = inputs(s)
    inp.a14RecordText = "A14 candidates: rpi2, arch"
    check not checkArchAcceptance(inp).conditionOf(6).ok
    inp.a14RecordText = "A14 candidate: rpi2; architecture armhf; not Arch Linux"
    check checkArchAcceptance(inp).conditionOf(6).ok
