## Unit tests for AR7's acceptance check (``repro_addon/arch_acceptance``;
## reprobuild-pm ``spec/ReproOS-Add-On-Mode.md`` §12.5, milestone AR7
## verification ``addon_arch_development_host_acceptance``).
##
## Each case builds a state directory the way the switch leaves it on the
## host -- ``generations/<id>/log/apply.log`` written with the switch's own
## ``appendAuditRecord``, the stored ``addon-user.profile`` in the canonical
## text form, ``generations/<id>/root-snapshot`` and ``addon-agent`` written
## with the records' own writers' formats -- and judges it. The milestone's
## negative controls are cases here:
##
## - a generation log with no snapshot number, as a profile with
##   ``rootSnapshot`` ``off`` leaves it, is caught by condition 3;
## - a generation with a ``secret`` object, and a deploy-agent apply, before
##   the decision-110 lift, are each caught by condition 2.
##
## *Mocking.* None of the add-on's code is replaced. The state directory is
## a fixture tree in a temporary directory, because the build host has no
## add-on state; the gate record is a JSON text shaped as reprobuild-pm's
## ``Measurements/*.json`` records are (``reprobuild``, ``date``,
## ``vmCells``). The live half -- a real host's state after the runbook --
## is AR7's acceptance record itself.

import std/[json, os, strutils, tables, times, unittest]

import repro_infra/[audit_log, state_dir]
import repro_addon/[agent_record, arch_acceptance, root_snapshot]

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

proc addGeneration(state, gen: string; profile = PlainProfile;
                   snapshotNumber = 7; key = Key1; owned = true;
                   agent = false; guard: seq[string] = @[];
                   storedProfile = true) =
  ## One generation as the switch leaves it.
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
  for g in guard:
    appendAuditRecord(log, AuditRecord(timestamp: ApplyTime + 2,
      operationKind: NetworkGuardOp, resourceAddress: "generation:" & gen,
      outcome: g, recordClass: "live-state"))
  if storedProfile:
    writeFile(generationDir(state, gen) / "addon-user.profile", profile)
  if owned and snapshotNumber > 0:
    writeFile(generationSnapshotPath(state, gen), key & "\n")
  if agent:
    writeFile(agentRecordPath(state, gen),
      render(AgentRecord(deploymentId: "d-1", sequence: 5)))

proc inputs(state: string): ArchAcceptanceInputs =
  ArchAcceptanceInputs(stateDir: state, engineCommit: E, engineOnAgents: true,
    gateRecordJson: gateRecord(), profileCommit: "infra@0909f3297",
    a14RecordText: "A14 candidate: rpi2 (Raspberry Pi OS 13 armhf)",
    runbookAttested: true)

suite "AR7 acceptance: a host that meets §12.5":
  test "bootstrap, two operator generations with their snapshots, no secret":
    let s = newState()
    addGeneration(s, "0", storedProfile = false, snapshotNumber = -1)
    addGeneration(s, "1", snapshotNumber = 7, key = Key1)
    addGeneration(s, "2", snapshotNumber = 8, key = Key2)
    let r = checkArchAcceptance(inputs(s))
    checkpoint render(r)
    check r.passed
    check "generation 2: snapshot root#8 repro-addon=" & Key2 in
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
    addGeneration(s, "2", agent = true, key = Key2, snapshotNumber = 8)
    check not checkArchAcceptance(inp).conditionOf(2).ok
    inp.decision110AllowsAgent = true
    check checkArchAcceptance(inp).conditionOf(2).ok

suite "AR7 acceptance: condition 4":
  const LinkProfile = "addOn {\n  rootSnapshot = \"required\"\n" &
    "  omarchyAccount = \"zahary\"\n  networkGuard {\n    timeout = 300\n" &
    "    keep = [\"eno1 192.168.100.0/24\"]\n    outOfBand = [\"wt0\"]\n  }\n}\n" &
    "linux.networkLink {\n  name = \"home0\"\n  kind = \"ipvlan\"\n" &
    "  parentMac = \"d8:5e:d3:a9:dc:df\"\n  addresses = [\"10.100.0.4/24\"]\n}\n"

  test "a network generation whose log does not show the guard fails":
    let s = newState()
    addGeneration(s, "1", profile = LinkProfile)
    let r = checkArchAcceptance(inputs(s))
    checkpoint render(r)
    check not r.conditionOf(4).ok
    check "pending marker" in r.conditionOf(4).details.join("\n")

  test "a network generation whose log shows armed and disarmed passes":
    let s = newState()
    addGeneration(s, "1", profile = LinkProfile, guard = @["armed", "disarmed"])
    check checkArchAcceptance(inputs(s)).conditionOf(4).ok

  test "removing the link is a network generation too":
    let s = newState()
    addGeneration(s, "1", profile = LinkProfile, guard = @["armed", "disarmed"])
    addGeneration(s, "2", key = Key2, snapshotNumber = 8)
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
