## The acceptance check for `arch`, the add-on's development host: the six
## conditions under which one real Arch host runs add-on mode before the
## general rollout (add-on mode spec §12.5).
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
## 1. *Order.* The gate record (the JSON measurement record of the VM
##    gates: ``reprobuild``, ``date``, ``vmCells``) names ``E`` as its ``reprobuild`` commit; every product cell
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
## 3. *A root snapshot precedes every apply.* The log of each fresh apply of
##    an operator profile has the
##    ``addon.root-snapshot`` / ``taken`` record naming
##    ``snapper:<config>#<number>`` with a number, and its key is the one the
##    committed generation owns (``generations/<id>/root-snapshot``). When
##    snapper's own creation time is supplied, it is no later than the
##    generation's first log record. The pending marker is deleted at
##    commit, so the order "snapshot, then marker" is the switch's (§7.2
##    step 4, AR4's gates); what is checked here is that it was taken, for
##    this generation, and when. A generation without the record passes only
##    when the engine's own records show it is of a kind that takes none
##    (§7.2; ``snapshotExemption``); everything else is a fresh apply that
##    took no snapshot.
## 4. *Root actions from the runbook, the network under the guard.* The
##    operator attests that every apply ran from the runbook in a root pane
##    (no host record can show it). Every generation whose ``network``
##    objects differ from the previous generation's must show the guard
##    armed and disarmed in its log (``addon.network-guard`` records
##    ``armed`` and ``disarmed``, which the switch writes as the guard is
##    armed and disarmed: ``addon_apply.recordGuardEvent``). An attempt
##    that was reverted shows it armed and the attempt ``rolled-back``. A
##    generation whose log lacks either fails: an unverifiable condition is
##    not a passed one.
## 5. *Profile in infra.* The profile's source is an infra commit
##    (``infra@<sha>``).
## 6. *Not A14's first host.* A14's candidate record does not name
##    ``arch``.
##
## *Order and kinds.* A generation id is a digest, so ids say nothing about
## order: the committed generations are read in commit order from their
## envelopes (``pointer.bin``), and each must name the one before it. A
## directory without that envelope is an attempt that did not commit; it is
## judged against the generation its ``rolled-back`` record says the host
## went back to. An interrupted switch that recovery replayed leaves one
## directory per try, all naming the same root snapshot key: such a leftover
## belongs to the generation or attempt that shares its key. Any other
## attempt fails. Bootstrap's generation 0 is the first of the chain with an
## empty operator profile.
##
## *What fails although the host may be right,* because no record the engine
## leaves can show it; the operator judges these by hand:
##
## - a rollback that was interrupted and then finished or reverted by
##   recovery: its evidence does not say ``rollback``, or there is none;
## - an interrupted revert whose first try left a directory (a revert has no
##   snapshot key to link it by);
## - the revert of an attempt that never got an id;
## - an attempt killed before its log named its root snapshot, or that stored
##   no profile anywhere;
## - a commit interrupted between the envelope and ``current``: its replay
##   commits a second generation after the same one.

import std/[algorithm, json, os, re, sequtils, sets, strutils, tables, times]

import repro_infra/[audit_log, gen_envelope, profile, state_dir]
import repro_addon/[agent_record, root_snapshot, static_tree]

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
    generations*: seq[string]
      ## the committed generation ids in commit order, then the attempts that
      ## did not commit

const
  RootSnapshotOp* = "addon.root-snapshot"
  NetworkGuardOp* = "addon.network-guard"
  GuardGates* = [
    "e2e_omarchy_addon_network_guard_reverts_lost_address",
    "e2e_omarchy_addon_network_guard_disarm_conditions",
    "e2e_omarchy_addon_network_refuses_lan_duplicate"]
  OmarchyBase* = "omarchy-amd64"
  UserProfileName = "addon-user.profile"
    ## ``addon_apply.AddonUserProfileName``: the operator profile a
    ## generation applied. The switch writes it for every generation, an
    ## empty one for generation 0.

type
  SwitchEvidence = object
    ## What one evidence record of an apply says (``addon_apply.
    ## recordApplyEvidence``).
    trigger, purpose, previousGeneration, message: string

  RolledBack = object
    ## One ``addon.switch`` / ``rolled-back`` record (``addon_apply.
    ## recordRolledBack``): ``log`` is the generation whose log holds it.
    ## (An attempt that never got an id is recorded in the log of its own
    ## revert, so there ``log`` is ``asGeneration``.)
    log, backTo, asGeneration: string

proc passed*(r: ArchAcceptanceReport): bool =
  r.conditions.len == 6 and r.conditions.allIt(it.ok)

proc conditionOf*(r: ArchAcceptanceReport; n: int): ConditionResult =
  for c in r.conditions:
    if c.condition == n: return c
  raise newException(KeyError, "no condition " & $n)

proc commitChain(records: seq[GenerationRecord]):
    tuple[ids: seq[string]; loose: seq[string]] =
  ## The committed generations in commit order: from the one with no
  ## predecessor, each followed by the one that names it. ``loose`` are those
  ## the chain does not reach (a generation is missing, or two follow the
  ## same one). Timestamps are not used: a clock step would reorder them.
  var left = records
  var at = ""
  while true:
    let next = left.filterIt(it.envelope.previousGenerationId == at)
    if next.len != 1: break
    at = next[0].generationId
    result.ids.add(at)
    left.keepItIf(it.generationId != at)
  result.loose = left.mapIt(it.generationId)

proc uncommittedIds(stateDir: string; committed: HashSet[string]): seq[string] =
  ## The generation directories that hold no committed generation.
  let root = generationsRoot(stateDir)
  if not dirExists(root): return
  for kind, p in walkDir(root):
    if kind == pcDir and extractFilename(p) notin committed:
      result.add(extractFilename(p))
  result.sort()

proc storedProfile(stateDir, gen: string): tuple[found: bool; text: string] =
  ## The operator profile ``gen`` applied, as the switch stored it.
  try: (true, readFile(generationDir(stateDir, gen) / UserProfileName))
  except CatchableError: (false, "")

proc wasGuarded(stateDir, gen: string): bool =
  ## Only a switch that changes the network under the guard stages its
  ## envelope (``ApplyPhaseHooks.stageEnvelope``).
  fileExists(stagedEnvelopePath(stateDir, gen))

proc stagedProfile(stateDir, gen: string): tuple[found: bool; text: string] =
  ## The composed profile in the staged envelope of a guarded attempt that
  ## stored no profile of its own. It names the attempt's secrets, but never
  ## its network links: the switch leaves those out (``wasGuarded`` tells).
  try: (true, readGenerationEnvelope(
         stagedEnvelopePath(stateDir, gen)).profileText)
  except CatchableError: (false, "")

proc readSwitchEvidence(stateDir: string): seq[SwitchEvidence] =
  ## The evidence records of applies, from the state directory's own evidence
  ## directory (``generation0.EvidenceDirPath`` on the host). One that cannot
  ## be read is left out: a record only ever exempts, so its loss fails the
  ## generation it was about.
  let dir = stateDir / "addon" / "evidence"
  if not dirExists(dir): return
  for kind, p in walkDir(dir):
    if kind != pcFile or not p.endsWith(".json"): continue
    try:
      let d = parseFile(p)
      if d{"detector"}.getStr notin ["addon-apply", "addon-rollback"]: continue
      result.add(SwitchEvidence(trigger: d{"trigger"}.getStr,
        purpose: d{"purpose"}.getStr,
        previousGeneration: d{"previousGeneration"}.getStr,
        message: d{"message"}.getStr))
    except CatchableError: discard

proc rolledBackRecords(gen: string; log: seq[AuditRecord]): seq[RolledBack] =
  for r in log:
    if r.operationKind != "addon.switch" or r.outcome != "rolled-back": continue
    # The reason before it is free text, so only the end is matched.
    if r.diagnostic =~ re"(?s)^.* -> back to ([0-9A-Za-z-]+) as ([0-9A-Za-z-]+)$":
      result.add(RolledBack(log: gen, backTo: matches[0],
                            asGeneration: matches[1]))

proc snapshotKeys(log: seq[AuditRecord]): seq[string] =
  ## The keys of the root snapshots a log says were taken. A key is a random
  ## token drawn for one switch; its replays carry it on.
  for r in log:
    if r.operationKind == RootSnapshotOp and r.outcome == "taken":
      let key = r.diagnostic.replace("repro-addon=", "").strip
      if isSnapshotKey(key): result.add(key)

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

  # What the host holds: the committed generations in commit order, and the
  # attempts that did not commit.
  var committed: seq[GenerationRecord]
  try:
    committed = enumerateSystemGenerations(inp.stateDir)
  except CatchableError as e:
    fail3("a generation's envelope cannot be read (" & e.msg & "); the order " &
      "of the generations is unknown")
  let (chain, loose) = commitChain(committed)
  let committedIds = chain & loose
  let attempts = uncommittedIds(inp.stateDir, committedIds.toHashSet)
  result.generations = committedIds & attempts
  if committed.len == 0:
    fail3("no committed generation in " & generationsRoot(inp.stateDir))
  if loose.len > 0:
    fail3("the commit order does not reach generation " & loose.join(", ") &
      ": a generation is missing from the state directory, or two were " &
      "committed after the same one")
  if hasPendingMarker(inp.stateDir):
    fail3("a switch is pending; finish it (`repro system addon recover`) " &
      "before the acceptance copy is taken")

  var logs: Table[string, seq[AuditRecord]]
  var profiles: Table[string, string]
  var linksOf: Table[string, HashSet[string]]
  var rolledBack: seq[RolledBack]
  let evidence = readSwitchEvidence(inp.stateDir)
  for gen in result.generations:
    try:
      let log = readAuditLog(applyLogPath(inp.stateDir, gen))
      if log.truncatedTail:
        fail3("generation " & gen & ": its log has a truncated tail")
      logs[gen] = log.records
    except CatchableError as e:
      fail3("generation " & gen & ": its log cannot be read (" & e.msg & ")")
      logs[gen] = @[]
    rolledBack.add(rolledBackRecords(gen, logs[gen]))
    let (found, text) = storedProfile(inp.stateDir, gen)
    if found: profiles[gen] = text

  proc sameSwitch(a, b: string): bool =
    ## Two directories of one switch: a try that was interrupted, and the
    ## replay that recovery (or the revert, to record its writes) made.
    let keys = snapshotKeys(logs[a])
    snapshotKeys(logs[b]).anyIt(it in keys)

  for gen in attempts:
    # A try that stored no profile applied the one its replay stored.
    if gen in profiles: continue
    for other in result.generations:
      if other in profiles and sameSwitch(gen, other):
        profiles[gen] = profiles[other]
        break
    if gen notin profiles:
      let (found, text) = stagedProfile(inp.stateDir, gen)
      if found: profiles[gen] = text

  proc snapshotExemption(gen, previous: string; isAttempt: bool;
                         backAs: string): string =
    ## Why ``gen``, whose log names no root snapshot, rightly has none
    ## (§7.2), or "": generation 0, an operator's rollback and the revert of
    ## a failed attempt. Each is shown by a record the engine wrote, and a
    ## generation that went back to another one must hold that one's profile.
    let text = profiles.getOrDefault(gen)
    if isAttempt:
      # A rollback that failed: its evidence record names the generation its
      # own revert committed.
      if backAs.len > 0 and evidence.anyIt(it.trigger == "rolled-back" and
          it.purpose == "rollback" and
          ("(re-applied as generation " & backAs & ")") in it.message):
        return "a rollback that was itself reverted"
      return ""
    if previous.len == 0:
      if gen in profiles and text.strip.len == 0:
        return "bootstrap's generation 0, which has no operator profile"
      return ""
    if rolledBack.anyIt(it.asGeneration == gen and it.backTo == previous and
                        it.log in attempts) and
        text == profiles.getOrDefault(previous):
      return "the revert of a failed attempt to " & previous
    let about = evidence.filterIt(it.trigger == "applied" and
                                  it.previousGeneration == previous)
    if about.len > 0 and about.allIt(it.purpose == "rollback"):
      for g in committedIds:
        if g == gen: break
        if g != previous and profiles.getOrDefault(g) == text:
          return "a rollback to the profile of " & g
    ""

  var firstApply = 0'i64
  for gen in result.generations:
    let isAttempt = gen in attempts
    for r in logs[gen]:
      if firstApply == 0 or r.timestamp < firstApply: firstApply = r.timestamp

    # What the switch started from. For an attempt, the generation the host
    # went back to.
    var previous, backAs, partOf = ""
    if isAttempt:
      let back = rolledBack.filterIt(it.log == gen)
      if back.len == 0:
        for other in result.generations:
          if other != gen and sameSwitch(gen, other) and
              (other in committedIds or rolledBack.anyIt(it.log == other)):
            partOf = other
            break
      if partOf.len > 0: discard
      elif back.len == 0 or back[^1].backTo notin committedIds or
          back[^1].asGeneration notin committedIds:
        fail3("generation " & gen & " did not commit, and its log does not " &
          "show that it was rolled back to a committed generation, nor does " &
          "it share a root snapshot with one that shows how it ended")
      else:
        previous = back[^1].backTo
        backAs = back[^1].asGeneration
    else:
      let i = committedIds.find(gen)
      if i > 0: previous = committedIds[i - 1]

    # Condition 2, the agent half: an `addon-agent` record that exists is a
    # deploy-agent apply, readable or not (fail closed).
    if fileExists(agentRecordPath(inp.stateDir, gen)) and
        not (lifted and inp.decision110AllowsAgent):
      fail2("generation " & gen & " was applied by the deploy agent " &
        "(addon-agent record): §12.5 condition 2 allows operator applies only")
    if partOf.len > 0:
      # Conditions 2-4 are judged where the switch ended.
      c3.details.add("generation " & gen & ": an interrupted try of the " &
        "switch that ended as generation " & partOf)
      continue
    if gen notin profiles:
      # The switch stores one for every generation, generation 0 included.
      fail2("generation " & gen & ": it has no stored operator profile; " &
        "cannot show it holds no secret object")
      fail4("generation " & gen & ": it has no stored operator profile")
      continue

    var prof: SystemProfile
    try:
      prof = parseSystemProfile(profiles[gen], addOnDefaults = true, stored = true)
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
    for r in logs[gen]:
      if r.operationKind == RootSnapshotOp and r.outcome == "taken":
        taken.add(r)
    if taken.len == 0:
      let why = snapshotExemption(gen, previous, isAttempt, backAs)
      if why.len > 0:
        c3.details.add("generation " & gen & ": no root snapshot, rightly: " &
          why)
      else:
        if rolledBack.anyIt(it.log == gen and it.asGeneration == gen):
          fail3("generation " & gen & " reverted an attempt that never got " &
            "an id, so no record shows whether that attempt took a root " &
            "snapshot")
        fail3("generation " & gen & ": its log names no root snapshot " &
          "(rootSnapshot is not `required`, or the apply took none), and no " &
          "record of the engine shows it is generation 0, a rollback or a " &
          "revert")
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
      # A revert deletes its attempt's snapshot, and snapper may give the
      # number to a later one, whose date says nothing about the attempt.
      if not isAttempt and number > 0 and config == "root" and
          number in inp.snapshotCreated:
        var earliest = t.timestamp
        for r in logs[gen]: earliest = min(earliest, r.timestamp)
        if inp.snapshotCreated[number] > earliest:
          fail3("generation " & gen & ": snapshot root#" & $number &
            " was created after the generation's first log record")
      if number > 0:
        c3.details.add("generation " & gen & ": snapshot " & config & "#" &
          $number & " repro-addon=" & key)

    # Condition 4, the network half.
    linksOf[gen] = networkLinks(prof)
    if wasGuarded(inp.stateDir, gen) or
        linksOf[gen] != linksOf.getOrDefault(previous):
      var armed, ended = false
      for r in logs[gen]:
        if r.operationKind == NetworkGuardOp:
          if r.outcome == "armed": armed = true
          if r.outcome == "disarmed": ended = true
      # A reverted attempt never disarms: `previous` is set only when its log
      # shows that it was rolled back.
      if isAttempt and previous.len > 0: ended = true
      if not (armed and ended):
        fail4("generation " & gen & " changes network objects, but its log " &
          "does not show the guard " &
          (if not armed: "armed" else: "disarmed") &
          " (no " & NetworkGuardOp & " record with that outcome)")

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
