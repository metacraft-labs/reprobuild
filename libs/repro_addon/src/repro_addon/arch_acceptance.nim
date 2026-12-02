## AR7's acceptance check for `arch`, the add-on's development host
## (reprobuild-pm ``spec/ReproOS-Add-On-Mode.md`` §12.5; milestone AR7,
## verification ``addon_arch_development_host_acceptance``).
##
## §12.5 lets one real host, ``arch``, run add-on mode before A13, under six
## conditions. AR7's gate is "one entry per condition of spec §12.5,
## measured against named commits and the date". This module reads what the
## add-on leaves on the host -- its state directory, copied off the host --
## plus the few facts the host cannot hold (the engine commit and its gate
## record, the profile's infra commit, A14's candidate record, the owner's
## decision), and judges each condition. It writes nothing and never
## contacts the host.
##
## What each condition is checked against (state-directory layout:
## ``repro_infra/state_dir``, ``root_snapshot``, ``agent_record``):
##
## 1. *Order.* The gate record (a reprobuild-pm ``Measurements/*.json``)
##    names ``E`` as its ``reprobuild`` commit; every product cell
##    (``mutation`` empty) is ``green`` at ``E``; AR5's three guard gates are
##    among them on the Omarchy VM; the record is dated no later than the
##    host's first apply; and ``E`` is on ``agents`` (the caller says so,
##    from ``git merge-base --is-ancestor``).
## 2. *Scope until A7 and A8.* Until the owner decision of spec §13
##    decision 110 lifts it: no generation's stored profile declares a
##    ``secrets.secretFile``, and no generation carries an ``addon-agent``
##    record (a deploy-agent apply; spec §9; ``agent_record``). A lift of
##    the secret half does not lift the agent half unless the decision says
##    so (``decision110AllowsAgent``).
## 3. *A root snapshot precedes every apply.* Each generation's log has the
##    ``addon.root-snapshot`` / ``taken`` record naming
##    ``snapper:<config>#<number>`` with a number, and its key is the one the
##    committed generation owns (``generations/<id>/root-snapshot``). When
##    snapper's own creation time is supplied, it is no later than the
##    generation's first log record. The pending marker is deleted at
##    commit, so the order "snapshot, then marker" is the switch's (§7.2
##    step 4, AR4's gates); what is checked here is that it was taken, for
##    this generation, and when.
## 4. *Root actions from the runbook, the network under the guard.* The
##    operator attests that every apply ran from the runbook in a root pane
##    (no host record can show it). Every generation whose ``network``
##    objects differ from the previous generation's must show the guard
##    armed and disarmed in its log (``addon.network-guard`` records
##    ``armed`` and ``disarmed``). The engine at reprobuild ``d7fa28b748``
##    keeps the guard's state only in the pending marker and writes no such
##    record, so this check FAILS for any network generation until the
##    engine logs it: an unverifiable condition is not a passed one.
## 5. *Profile in infra.* The profile's source is an infra commit
##    (``infra@<sha>``).
## 6. *Not A14's first host.* A14's candidate record does not name
##    ``arch``.
##
## Generation 0 (bootstrap's own, which records no operator profile) is not
## subject to conditions 2-4 and is reported as such.

import std/[algorithm, json, os, re, sequtils, sets, strutils, tables, times]

import repro_infra/[audit_log, profile, state_dir]
import repro_addon/[agent_record, root_snapshot]

type
  ArchAcceptanceInputs* = object
    stateDir*: string
      ## A copy of the host's add-on state directory (``/var/lib/repro/system``).
    engineCommit*: string
      ## ``E``: the landed ``agents`` commit whose engine was applied.
    engineOnAgents*: bool
      ## ``E`` is an ancestor of reprobuild ``origin/agents`` (the caller
      ## checks it with git; a review branch does not count).
    gateRecordJson*: string
      ## The text of the measurement record of condition 1.
    profileCommit*: string
      ## The infra commit the applied profile came from: ``infra@<sha>``.
    a14RecordText*: string
      ## The text of A14's candidate record.
    decision110*: string
      ## The owner decision lifting condition 2 ("" while it is in force):
      ## the date, the owner and the spec §13 decision recording it.
    decision110AllowsAgent*: bool
      ## The lift also admits deploy-agent applies (2(b)), not only secrets.
    runbookAttested*: bool
      ## The operator attests that every apply ran from the runbook in a
      ## root pane (§12.5 condition 4, first half).
    snapshotCreated*: Table[int, int64]
      ## snapper's creation time (Unix seconds) of each snapshot number of
      ## configuration ``root``, from its ``info.xml``; optional.

  ConditionResult* = object
    condition*: int          ## 1..6, as numbered in spec §12.5
    ok*: bool
    details*: seq[string]    ## why it failed, or what it saw

  ArchAcceptanceReport* = object
    conditions*: seq[ConditionResult]
    generations*: seq[string]  ## the generation ids read, in order

const
  RootSnapshotOp* = "addon.root-snapshot"
  NetworkGuardOp* = "addon.network-guard"
  GuardGates* = [
    "e2e_omarchy_addon_network_guard_reverts_lost_address",
    "e2e_omarchy_addon_network_guard_disarm_conditions",
    "e2e_omarchy_addon_network_refuses_lan_duplicate"]
  OmarchyBase* = "omarchy-amd64"
  StoredProfileNames = ["addon-user.profile", "addon-own.profile"]

proc passed*(r: ArchAcceptanceReport): bool =
  r.conditions.len == 6 and r.conditions.allIt(it.ok)

proc conditionOf*(r: ArchAcceptanceReport; n: int): ConditionResult =
  for c in r.conditions:
    if c.condition == n: return c
  raise newException(KeyError, "no condition " & $n)

proc generationIds(stateDir: string): seq[string] =
  ## Every generation directory, in id order (ids sort as the switch
  ## allocates them).
  let root = generationsRoot(stateDir)
  if not dirExists(root): return
  for kind, p in walkDir(root):
    if kind == pcDir: result.add(extractFilename(p))
  result.sort(proc (a, b: string): int =
    if a.len != b.len: cmp(a.len, b.len) else: cmp(a, b))

proc storedProfile(stateDir, gen: string): tuple[found: bool; text: string] =
  for name in StoredProfileNames:
    let p = generationDir(stateDir, gen) / name
    if fileExists(p): return (true, readFile(p))
  (false, "")

proc networkLinks(p: SystemProfile): HashSet[string] =
  ## The network objects of a profile, by address and content, so a
  ## generation that adds, removes or changes one is "affecting the
  ## network" (§4.5).
  for r in p.resources:
    if r.kind == srkLinuxNetworkLink:
      result.incl(r.address & "\0" & $r)

proc checkOrder(inp: ArchAcceptanceInputs; firstApply: int64): ConditionResult =
  result = ConditionResult(condition: 1, ok: true)
  template fail(msg: string) =
    result.ok = false
    result.details.add(msg)
  if inp.engineCommit.len < 7:
    fail("no engine commit E was named")
  if not inp.engineOnAgents:
    fail("E (" & inp.engineCommit & ") is not on reprobuild agents: a gate " &
      "on a review branch or another commit does not count (§12.5 condition 1)")
  var rec: JsonNode
  try: rec = parseJson(inp.gateRecordJson)
  except CatchableError as e:
    fail("the gate record is not JSON: " & e.msg)
    return
  let recCommit = rec{"reprobuild"}.getStr("")
  if inp.engineCommit.len == 0 or not recCommit.startsWith(inp.engineCommit):
    fail("the gate record measured reprobuild " & recCommit &
      ", not E " & inp.engineCommit)
  var seenGuard = initHashSet[string]()
  var products = 0
  for cell in rec{"vmCells"}.getElems():
    if cell{"mutation"}.getStr("") != "": continue
    inc products
    let gate = cell{"gate"}.getStr("?")
    let base = cell{"base"}.getStr("?")
    if cell{"verdict"}.getStr("") != "green":
      fail("product cell " & gate & " on " & base & " is " &
        cell{"verdict"}.getStr("?"))
    if not cell{"tipAtStart"}.getStr("").startsWith(inp.engineCommit):
      fail("product cell " & gate & " on " & base & " ran at " &
        cell{"tipAtStart"}.getStr("?") & ", not E")
    if base == OmarchyBase and gate in GuardGates: seenGuard.incl(gate)
  if products == 0:
    fail("the gate record holds no product cell")
  for g in GuardGates:
    if g notin seenGuard:
      fail("AR5's " & g & " is not a product cell on " & OmarchyBase)
  # Dated before the first apply on arch (the record carries a date; the
  # first apply is the earliest generation-log record).
  let date = rec{"date"}.getStr("")
  if date.len < 10:
    fail("the gate record carries no date")
  elif firstApply > 0:
    let applyDay = fromUnix(firstApply).utc.format("yyyy-MM-dd")
    if date[0 ..< 10] > applyDay:
      fail("the gate record (" & date & ") is dated after the first apply (" &
        applyDay & ")")

proc checkProfileCommit(inp: ArchAcceptanceInputs): ConditionResult =
  result = ConditionResult(condition: 5, ok: true)
  if not inp.profileCommit.match(re"^infra@[0-9a-f]{7,40}$"):
    result.ok = false
    result.details.add("the profile's source is not an infra commit " &
      "(infra@<sha>): '" & inp.profileCommit & "'")

proc checkA14(inp: ArchAcceptanceInputs): ConditionResult =
  result = ConditionResult(condition: 6, ok: true)
  if inp.a14RecordText.strip.len == 0:
    result.ok = false
    result.details.add("A14's candidate record was not supplied")
  elif inp.a14RecordText.contains(re"(?<![A-Za-z0-9_.-])arch(?![A-Za-z0-9_-])"):
    result.ok = false
    result.details.add("A14's candidate record names arch: a development " &
      "host does not count as A14's first production host (§12.5 condition 6)")

proc checkArchAcceptance*(inp: ArchAcceptanceInputs): ArchAcceptanceReport =
  ## Judge §12.5's six conditions on a copy of ``arch``'s state directory.
  var c2 = ConditionResult(condition: 2, ok: true)
  var c3 = ConditionResult(condition: 3, ok: true)
  var c4 = ConditionResult(condition: 4, ok: true)
  template fail2(msg: string) =
    c2.ok = false
    c2.details.add(msg)
  template fail3(msg: string) =
    c3.ok = false
    c3.details.add(msg)
  template fail4(msg: string) =
    c4.ok = false
    c4.details.add(msg)

  let lifted = inp.decision110.strip.len > 0
  if not inp.runbookAttested:
    fail4("the operator has not attested that every apply ran from the " &
      "runbook in a root pane")

  var firstApply = 0'i64
  var previousLinks = initHashSet[string]()
  let gens = generationIds(inp.stateDir)
  result.generations = gens
  if gens.len == 0:
    fail3("no generation in " & generationsRoot(inp.stateDir))

  for gen in gens:
    let log = readAuditLog(applyLogPath(inp.stateDir, gen))
    if log.truncatedTail:
      fail3("generation " & gen & ": its log has a truncated tail")
    for r in log.records:
      if firstApply == 0 or r.timestamp < firstApply: firstApply = r.timestamp

    let (hasProfile, text) = storedProfile(inp.stateDir, gen)
    # Condition 2, the agent half: an `addon-agent` record that exists is a
    # deploy-agent apply, readable or not (fail closed).
    if fileExists(agentRecordPath(inp.stateDir, gen)) and
        not (lifted and inp.decision110AllowsAgent):
      fail2("generation " & gen & " was applied by the deploy agent " &
        "(addon-agent record): §12.5 condition 2 allows operator applies only")
    if not hasProfile:
      c3.details.add("generation " & gen & ": no stored operator profile " &
        "(bootstrap's generation 0); conditions 2-4 do not apply to it")
      continue

    var prof: SystemProfile
    try:
      prof = parseSystemProfile(text, addOnDefaults = true, stored = true)
    except CatchableError as e:
      fail2("generation " & gen & ": its stored profile does not parse (" &
        e.msg & "); cannot show it holds no secret object")
      fail4("generation " & gen & ": its stored profile does not parse")
      continue

    # Condition 2, the secret half.
    if prof.secretFiles.len > 0 and not lifted:
      var names: seq[string]
      for s in prof.secretFiles: names.add(s.service & "/" & s.name)
      fail2("generation " & gen & " declares secret object(s) " &
        names.join(", ") & " before spec §13 decision 110 lifted §12.5 " &
        "condition 2")

    # Condition 3.
    var taken: seq[AuditRecord]
    for r in log.records:
      if r.operationKind == RootSnapshotOp and r.outcome == "taken":
        taken.add(r)
    if taken.len == 0:
      fail3("generation " & gen & ": its log names no root snapshot " &
        "(rootSnapshot is not `required`, or the apply took none)")
    else:
      let t = taken[^1]
      var number = 0
      var config = ""
      if t.resourceAddress =~ re"^snapper:([^#]+)#([0-9]+)$":
        config = matches[0]
        number = parseInt(matches[1])
      if number <= 0:
        fail3("generation " & gen & ": the snapshot's number was never " &
          "recorded (" & t.resourceAddress & ")")
      let key = t.diagnostic.replace("repro-addon=", "").strip
      if not isSnapshotKey(key):
        fail3("generation " & gen & ": the snapshot record carries no key (" &
          t.diagnostic & ")")
      let owned = readGenerationSnapshotKey(inp.stateDir, gen)
      if not owned.known:
        fail3("generation " & gen & ": its root-snapshot ownership file " &
          "cannot be read")
      elif owned.key.len > 0 and owned.key != key:
        fail3("generation " & gen & ": it owns snapshot " & owned.key &
          " but its log names " & key)
      if number > 0 and config == "root" and number in inp.snapshotCreated:
        var earliest = t.timestamp
        for r in log.records: earliest = min(earliest, r.timestamp)
        if inp.snapshotCreated[number] > earliest:
          fail3("generation " & gen & ": snapshot root#" & $number &
            " was created after the generation's first log record")
      if number > 0:
        c3.details.add("generation " & gen & ": snapshot " & config & "#" &
          $number & " repro-addon=" & key)

    # Condition 4, the network half.
    let links = networkLinks(prof)
    if links != previousLinks:
      var armed, disarmed = false
      for r in log.records:
        if r.operationKind == NetworkGuardOp:
          if r.outcome == "armed": armed = true
          if r.outcome == "disarmed": disarmed = true
      if not (armed and disarmed):
        fail4("generation " & gen & " changes network objects, but its log " &
          "does not show the guard " &
          (if not armed: "armed" else: "disarmed") &
          " (the engine keeps the guard's state only in the pending " &
          "marker; it writes no " & NetworkGuardOp & " record)")
    previousLinks = links

  if lifted:
    c2.details.add("lifted by: " & inp.decision110 &
      (if inp.decision110AllowsAgent: " (secrets and deploy-agent applies)"
       else: " (secrets only; deploy-agent applies stay forbidden)"))

  result.conditions = @[checkOrder(inp, firstApply), c2, c3, c4,
                        checkProfileCommit(inp), checkA14(inp)]

proc render*(r: ArchAcceptanceReport): string =
  ## One line per condition, then its details indented.
  for c in r.conditions:
    result.add("condition " & $c.condition & ": " &
      (if c.ok: "ok" else: "FAILED") & "\n")
    for d in c.details: result.add("  " & d & "\n")
