## An operator's containment of an add-on host, and its release (spec §13
## decision 51; A11 drill finding D5; RESP-4).
##
##   repro system addon contain --operator NAME --reason TEXT
##       1. writes the containment marker (``<state>/addon/contained``, not
##          yet naming a record) and gives the fetch timer, the fetch unit
##          and the apply unit a runtime drop-in conditioning them on the
##          marker's absence (``ConditionPathExists=!``, see
##          ``ContainDropInName``), so no tick STARTS; nothing is stopped;
##       2. waits, for at most ``ContainQuiesceMs``, until a tick already
##          running has finished and written its heartbeat;
##       3. records ``addon-containment`` / ``operator-contained`` (attested
##          by the host's key, naming the operator and the reason), written
##          durably into the outbox. After steps 1 and 2 no tick heartbeat
##          can follow the record, and the check reads one that does as
##          ``ticked-while-contained``;
##       4. names the record in the marker, stops the fetch side, so no
##          network-fed input is fetched, then, under the host apply lock (a
##          switch in progress finishes first), the apply unit, and clears
##          the agent units' failed state, so the host reads as it was
##          before the compromise;
##       5. only then ships the record to the sink, so the off-host check
##          can tell the deploy agent's silence that follows from an
##          attacker's (it then reports the agent ``contained``, not
##          ``silent``). The operator's decision of 2026-12-08 ("Stop first,
##          then ship"; spec §13 decision 51 as amended): a ship that blocks
##          or fails (a sink that does not answer, a compromised shipping
##          unit, bounded at the confined run's timeout) no longer keeps the
##          agent running. A record that did not reach the sink stays
##          queued; the shipping unit's path unit and timer ship it later,
##          and until then the check reads the agent as silent;
##       6. at every boot while the marker exists, the re-assert unit writes
##          the drop-ins again, and the apply unit refuses to run.
##   On a host already contained, ``contain`` records again, the agent
##   staying stopped. While the containment record is still queued (the
##   sink has not acknowledged it) it records afresh and replaces the queued
##   entry (the operator's decision of 2026-12-08, "Contain re-records").
##   Once it has left the host it writes a re-issue citing the original the
##   sink received (2026-12-09, "Re-record cites original"): the check
##   judges liveness at that original's receipt and staleness at the
##   re-issue's own time, so re-running contain is always safe, and a
##   containment the sink refused as stale is honoured once re-issued.
##   repro system addon release --operator NAME --reason TEXT
##       records ``operator-released`` and ships it, removes the marker and
##       the drop-ins, and starts the fetch timer again.
##
## Neither verb changes a generation. A containment that the check cannot
## verify (unsigned, or recorded after the agent had already gone silent)
## does not suppress the silence alert.

import std/[json, os, strutils, times]

import repro_peer_cache/identity
import repro_peer_cache/types

import repro_core/host_apply_lock

import ./attestation
import ./contain_marker
import ./evidence
import ./evidence_ship
import ./generation0
import ./host_exec
import ./ledger
import ./mutations
import ./record_dir

export contain_marker

type
  ContainmentError* = object of CatchableError

  ContainResult* = object
    record*: string           ## the local record
    shipped*: bool            ## the sink acknowledged it
    shipError*: string
    already*: bool
    stopped*: bool            ## the agent's units were stopped (contain)
    rerecorded*: bool         ## a contain on a host already contained, whose
                              ## record was still queued, recorded again
    reissued*: bool           ## a contain on a host already contained, whose
                              ## record had left the host, re-issued it
    cites*: ContainmentCitation
      ## The original containment a re-issue cites (decision 51, 2026-12-09)
    superseded*: seq[string]  ## the queued containment entries it replaced
    supersedeErrors*: seq[string]
      ## Queued entries it could not remove (each still ships, and is
      ## refused at the sink as older than the new record).
    busyAtRecord*: seq[string]
      ## The agent's units still running when ``contain`` recorded (its
      ## wait timed out); empty when none was.

const
  ContainedUnits* = [AgentFetchTimer, AgentFetchUnit]
    ## Stopped and masked first: no more network-fed input.
  ContainedApplyUnit* = AgentApplyUnit

proc shipNow(site: EvidenceSite): tuple[shipped: bool; error: string] =
  ## Ship the outbox now, through the shipping run itself; ``shipped`` when
  ## nothing stayed queued.
  if not fileExists(EvidenceConfPath):
    return (false, "this host has no Evidence sink")
  try:
    let conf = loadEvidenceConf()
    # In the shipping unit's confinement (§13 decision 181): this root
    # process decodes nothing the sink sends.
    let r = shipFor(defaultShipSite(), conf, site.host)
    (r.pending == 0 and r.error.len == 0, r.error)
  except CatchableError as e:
    (false, e.msg)

proc unitLoaded(u: string): bool =
  ## The unit exists on this host (a host whose agent is the full engine's
  ## ``repro deploy-agent`` has no add-on agent units, finding 6).
  try:
    let r = runSystemctl(["show", "-p", "LoadState", "--value", u])
    r.exitCode == 0 and r.output.strip() notin ["not-found", ""]
  except CatchableError: false

proc systemctlAll(verb: openArray[string]; units: openArray[string]): string =
  ## "" when systemctl accepted the request, otherwise its output. Units
  ## this host does not have are left out.
  var args = @verb
  var any = units.len == 0
  for u in units:
    if unitLoaded(u):
      args.add(u)
      any = true
  if not any: return ""
  try:
    let r = runSystemctl(args)
    if r.exitCode != 0: return r.output.strip()
  except CatchableError as e:
    return e.msg
  ""

const ContainDropInName* = "50-repro-contained.conf"
  ## The runtime drop-in each contained unit gets, under
  ## ``/run/systemd/system/<unit>.d/``. A runtime MASK cannot be used: the
  ## agent's units are files in ``/etc/systemd/system``, which takes
  ## precedence over ``/run`` (systemd.unit(5) "Unit File Load Path"), so
  ## ``systemctl mask --runtime`` leaves them startable (measured in the
  ## A11 drill gate on debian-13 at reprobuild 1a9f6aa697). Drop-ins are
  ## merged from every directory, and a condition PID 1 checks needs no
  ## access from the unit's own sandbox.

proc containDropIn*(markerPath: string): string =
  "[Unit]\n" &
  "# Contained by an operator (repro system addon contain, spec §13\n" &
  "# decision 51): nothing starts while the marker exists.\n" &
  "ConditionPathExists=!" & markerPath & "\n"

proc writeContainDropIns(markerPath: string; runDir = "/run/systemd/system"):
    seq[string] =
  for u in @ContainedUnits & @[ContainedApplyUnit]:
    try:
      let d = runDir / (u & ".d")
      createDir(d)
      writeFile(d / ContainDropInName, containDropIn(markerPath))
    except CatchableError as e:
      result.add(u & ": " & e.msg)

proc removeContainDropIns(runDir = "/run/systemd/system") =
  for u in @ContainedUnits & @[ContainedApplyUnit]:
    try: removeFile(runDir / (u & ".d") / ContainDropInName)
    except OSError: discard

proc blockAgentStarts*(markerPath: string): seq[string] =
  ## Make the agent's units unstartable while ``markerPath`` exists (a
  ## runtime drop-in each, then a manager reload). Nothing running is
  ## stopped. The problems systemctl reported, if any.
  result = writeContainDropIns(markerPath)
  let r = systemctlAll(["daemon-reload"], [])
  if r.len > 0: result.add(r)

proc stopAgent*(): seq[string] =
  ## Stop the fetch side, then the apply side under the apply lock, and
  ## clear their failed state.
  let a = systemctlAll(["stop"], ContainedUnits)
  if a.len > 0: result.add(a)
  var lock = acquireHostApplyLock("repro system addon contain")
  try:
    let b = systemctlAll(["stop"], [ContainedApplyUnit])
    if b.len > 0: result.add(b)
  finally:
    lock.release()
  discard systemctlAll(["reset-failed"], [AgentFetchUnit, ContainedApplyUnit])

proc maskAgent*(markerPath: string): seq[string] =
  ## ``blockAgentStarts``, then ``stopAgent``.
  result = blockAgentStarts(markerPath)
  result.add(stopAgent())

const
  ContainQuiesceMs* = 180_000
    ## How long ``contain`` waits for a running tick to finish before it
    ## records. A tick that has not finished by then is stopped after the
    ## record, and a heartbeat it still writes reads as
    ## ``ticked-while-contained``, which is then what happened.
  ContainQuiescePollMs* = 250
  BusyStates = ["active", "activating", "deactivating", "reloading",
                "refreshing"]

proc busyAgentUnitsWith*(units: openArray[string];
                         ask: proc (u: string): tuple[ok: bool; state: string]):
    seq[string] =
  ## The units of ``units`` that are running, as ``ask`` reports their
  ## ``ActiveState``. A unit whose state cannot be read counts as running:
  ## ``contain`` then waits for it and, at the end of the wait, names it,
  ## rather than record over a tick it could not see (A11 round 24).
  for u in units:
    let a = ask(u)
    if not a.ok:
      when not mutated("contain-busy-unknown-is-idle"):
        result.add(u)
    elif a.state in BusyStates:
      result.add(u)

proc askActiveState(u: string): tuple[ok: bool; state: string] =
  ## ``(true, "")`` for a unit this host does not have.
  try:
    let lr = runSystemctl(["show", "-p", "LoadState", "--value", u])
    if lr.exitCode != 0: return (false, "")
    if lr.output.strip() in ["not-found", ""]: return (true, "")
    let r = runSystemctl(["show", "-p", "ActiveState", "--value", u])
    if r.exitCode != 0: return (false, "")
    (true, r.output.strip())
  except CatchableError:
    (false, "")

proc busyAgentUnits*(): seq[string] =
  ## The agent's tick units that are running now (a oneshot tick is
  ## ``activating`` until it exits), or whose state systemctl could not
  ## report. The fetch timer only waits, so it is not one of them.
  busyAgentUnitsWith([AgentFetchUnit, ContainedApplyUnit], askActiveState)

proc nextContainmentSequence*(stateDir: string; nowMs = 0'i64): uint64 =
  ## Strictly increasing per host, kept root-only beside the marker: the
  ## larger of the last one plus one and the time in milliseconds. The time
  ## floor means a counter file lost or rolled back (a crash before its
  ## data reached the disk, a restore) cannot hand out a sequence the
  ## check already accepted, which would refuse a genuine contain or
  ## release as replayed. The file is written durably (fsync, rename,
  ## directory fsync) all the same (A11 review round 2).
  let p = stateDir / "addon" / "containment-sequence"
  var n = 0'u64
  try: n = parseBiggestUInt(readFile(p).strip()).uint64
  except CatchableError: discard
  inc n
  when not mutated("containment-sequence-unsynced"):
    let t = if nowMs > 0: nowMs else: int64(epochTime() * 1000)
    n = max(n, uint64(t))
  createDir(parentDir(p))
  when mutated("containment-sequence-unsynced"):
    writeFile(p & ".tmp", $n & "\n")
    moveFile(p & ".tmp", p)
  else:
    writeFileAtomic(p, $n & "\n", 0o600)
  n

proc credentialHostId(): string =
  ## The sink credential's host id (the id the sink stamps), "" when the
  ## host has no credential.
  if not (fileExists(EvidenceCredentialCertPath) and
          fileExists(EvidenceCredentialKeyPath)): return ""
  try: $loadOrCreateHostIdentity(EvidenceCredentialCertPath,
                                 EvidenceCredentialKeyPath).hostId
  except CatchableError: ""

proc recordContainmentAs*(site: EvidenceSite; credentialHost, action,
                          operator, reason: string; sequence: uint64;
                          atMs = int64(epochTime() * 1000);
                          supersedes: seq[string] = @[];
                          reissues = ContainmentCitation()): string =
  ## The record of a containment or a release, carrying a statement of its
  ## own signed by the attestation key: host, credential id, action,
  ## operator, reason, a strictly increasing sequence and the time (finding
  ## 3). The generation attestation alone would bind none of it. Exported
  ## so a test writes the record the contain verb writes.
  var fields = @[("outcome", "aoOperatorAction"), ("operator", operator),
                 ("reason", reason)]
  if supersedes.len > 0:
    # A re-record (decision 51, 2026-12-08): the queued records it replaces,
    # for the investigator; the check judges the statement alone.
    fields.add(("supersedes", supersedes.join(" ")))
  when not mutated("contain-unsigned"):
    let c = ContainmentStatement(host: site.host,
      credentialHost: credentialHost, action: action, operator: operator,
      reason: reason, sequence: sequence, atMs: atMs, reissues: reissues)
    let signed = signContainment(c, site.attestationKey)
    fields.add(("containment", signed.statement))
    fields.add(("containmentSignature", signed.signature))
  recordEvidence(EvidenceEvent(detector: edContainment, category: ecAudit,
    trigger: (if action == "contain": "operator-contained"
              else: "operator-released"),
    kind: (if action == "contain": "contained" else: "released"),
    fields: fields, attest: true), site)

proc recordContainment(stateDir: string; site: EvidenceSite;
                       action, operator, reason: string;
                       supersedes: seq[string] = @[];
                       reissues = ContainmentCitation()): string =
  recordContainmentAs(site, credentialHostId(), action, operator, reason,
                      nextContainmentSequence(stateDir), supersedes = supersedes,
                      reissues = reissues)

type Citation* = tuple[ok: bool; why: string; c: ContainmentCitation;
                       ofReissue: bool]
  ## ``ofReissue``: the record is itself a re-issue, ``c`` its root original.

proc citationOfRecord*(recordPath: string): Citation =
  ## The citation a re-issue of the containment recorded at ``recordPath``
  ## (the local record the marker names, root's) carries: its own sequence,
  ## time and statement digest, or, for a re-issue, the original it cites
  ## (a re-issue of a re-issue cites the root original).
  try:
    let doc = parseJson(readFile(recordPath))
    let statement = doc{"containment"}.getStr()
    if statement.len == 0:
      return (false, recordPath & " carries no containment statement", result.c, false)
    let st = parseContainment(statement)
    if st.action != "contain":
      return (false, recordPath & " is not a containment", result.c, false)
    if st.isReissue: return (true, "", st.reissues, true)
    (true, "", ContainmentCitation(sequence: st.sequence, atMs: st.atMs,
                                    digest: containmentDigest(statement)), false)
  except CatchableError as e:
    (false, recordPath & ": " & e.msg, result.c, false)

proc markerRecord*(stateDir: string): string =
  ## The local record the marker names, "" when none.
  try:
    for l in readFile(containedMarkerPath(stateDir)).splitLines():
      if l.startsWith("record="): return l["record=".len .. ^1]
  except IOError, OSError: discard
  ""

const ContainedEntrySuffix* = "-contained.evr"
  ## An outbox entry of a containment record (``outboxName`` of the kind
  ## ``contained``).

proc queuedContainmentEntries*(outbox: string): seq[string] =
  ## The containment records still queued in ``outbox``: not yet
  ## acknowledged by the sink (an entry leaves only once acknowledged).
  for p in outboxEntries(outbox):
    if extractFilename(p).endsWith(ContainedEntrySuffix):
      result.add(extractFilename(p))

type
  ContainOps* = object
    ## The host effects ``runContainWith`` makes, in its order; a test
    ## replaces them to observe that order.
    blockStarts*: proc(markerPath: string): seq[string]
    busyUnits*: proc(): seq[string]
    sleepMs*: proc(ms: int)
    record*: proc(supersedes: seq[string]; reissues: ContainmentCitation): string
      ## Write the record; ``supersedes`` names the queued entries it
      ## replaces (a re-record), empty otherwise; ``reissues``, when set,
      ## the original containment it re-issues (decision 51, 2026-12-09).
    citation*: proc(): Citation
      ## What a re-issue of the containment the marker names would cite.
    ship*: proc(): tuple[shipped: bool; error: string]
    stop*: proc(): seq[string]
    queuedContainments*: proc(): seq[string]
      ## The outbox entries of containment records not yet acknowledged.
    dropQueued*: proc(names: seq[string]): seq[string]
      ## Remove those entries; the problems, if any.

proc containmentRecorded*(stateDir: string): bool =
  ## The marker exists and names the record its contain wrote. A marker
  ## that does not is a contain that stopped before its record (step 1 or
  ## 2): the host cannot start a tick, and running ``contain`` again
  ## finishes it.
  try:
    for l in readFile(containedMarkerPath(stateDir)).splitLines():
      if l.startsWith("record=") and l.len > "record=".len: return true
  except IOError, OSError:
    discard
  false

proc writeMarker(stateDir, operator, reason, record: string) =
  createDir(stateDir / "addon")
  var text = "operator=" & operator & "\nreason=" &
    reason.replace("\n", " ") & "\nat=" & $now().utc & "\n"
  if record.len > 0: text.add("record=" & record & "\n")
  # 0644, as the marker always was: only its existence is read elsewhere.
  writeFileAtomic(containedMarkerPath(stateDir), text, 0o644)

proc quiesce(ops: ContainOps; timeoutMs: int): seq[string] =
  ## Wait until no tick runs; the units still running at the timeout.
  var waited = 0
  result = ops.busyUnits()
  while result.len > 0 and waited < timeoutMs:
    ops.sleepMs(ContainQuiescePollMs)
    waited += ContainQuiescePollMs
    result = ops.busyUnits()

proc runContainWith*(ops: ContainOps; operator, reason: string;
                     stateDir: string; quiesceMs = ContainQuiesceMs):
    ContainResult =
  ## ``contain``'s steps (see the header) through ``ops``.
  if operator.len == 0 or reason.len == 0:
    raise newException(ContainmentError, "--operator and --reason are required")
  if not fileExists(stateDir / "addon-ledger"):
    raise newException(ContainmentError, "this is not an add-on host")
  let done = when mutated("contain-resume-reports-already"):
               # FALSIFYING BUILD: a marker naming no record (a contain
               # stopped before its record) reads as a containment made.
               isContained(stateDir)
             else:
               containmentRecorded(stateDir)
  var supersede: seq[string]
  var reissue: ContainmentCitation
  if done:
    # The operator's decision of 2026-12-08 ("Contain re-records"; spec §13
    # decision 51): a containment whose record the sink has not seen yet --
    # its outbox entry still queued, e.g. the sink was down -- is recorded
    # again, so the record that reaches the sink is fresh enough for the
    # 10-minute staleness check; the queued one is replaced, so at most one
    # containment record is ever queued. One the sink acknowledged is not
    # recorded again: a newer record would be judged against the agent's
    # liveness at its own receipt and could undo a containment the check
    # honours (A11 round 30).
    #
    # The operator's decision of 2026-12-09 ("Re-record cites original"):
    # once the record has left the host, re-running contain re-issues it,
    # citing the original containment the sink received. The check judges a
    # re-issue's liveness at that original's receipt, so a re-issue never
    # turns a containment the check honours into silence, and the 10-minute
    # staleness test applies to the re-issue's own time: a containment the
    # sink refused as stale is honoured once re-issued. A re-issue still
    # queued is replaced by a new one citing the same root original.
    let queued = when mutated("contain-rerecord-never"): newSeq[string]()
                 else:
                   if ops.queuedContainments != nil: ops.queuedContainments()
                   else: newSeq[string]()
    let cite: Citation = if ops.citation != nil: ops.citation()
                         else: (false, "no citation", ContainmentCitation(), false)
    if queued.len > 0:
      supersede = queued
      result.rerecorded = true
      # The marker's record is the one queued: a re-issue keeps citing the
      # root original; an original the sink never saw is recorded afresh.
      if cite.ok and cite.ofReissue and not mutated("contain-reissue-uncited"):
        reissue = cite.c
    else:
      when mutated("contain-rerecord-never"):
        result.already = true
        return
      if not cite.ok:
        # Nothing to cite (the marker's record unreadable): a fresh record
        # could undo an honoured containment, so nothing is written.
        result.already = true
        result.shipError = "cannot re-issue: " & cite.why
        return
      result.reissued = true
      when not mutated("contain-reissue-uncited"):
        reissue = cite.c
  let marker = containedMarkerPath(stateDir)
  var problems: seq[string]
  when mutated("contain-records-before-quiesce"):
    # FALSIFYING BUILD: the record first, while a tick can still start or
    # finish and write its heartbeat after it.
    result.record = ops.record(supersede, reissue)
    writeMarker(stateDir, operator, reason, result.record)
    problems.add(ops.blockStarts(marker))
  else:
    # 1. No tick starts; 2. a running one finishes and writes its heartbeat.
    writeMarker(stateDir, operator, reason, "")
    problems.add(ops.blockStarts(marker))
    result.busyAtRecord = quiesce(ops, quiesceMs)
    # 3. The record, durable in the outbox; the marker names it. A
    # re-record then drops the queued record it replaces (its local copy
    # stays): the new one is written first, so a containment record is
    # queued throughout.
    result.record = ops.record(supersede, reissue)
    result.cites = reissue
    writeMarker(stateDir, operator, reason, result.record)
    if supersede.len > 0:
      result.supersedeErrors = ops.dropQueued(supersede)
      result.superseded = supersede
  when mutated("contain-ships-before-stop"):
    # FALSIFYING BUILD: the order before the operator's decision of
    # 2026-12-08, the ship before the stop: a ship that blocks keeps the
    # agent running.
    let early = ops.ship()
    result.shipped = early.shipped
    result.shipError = early.error
  # 4. The units stop, at once ("Stop first, then ship").
  let stopProblems = ops.stop()
  result.stopped = stopProblems.len == 0
  problems.add(stopProblems)
  when not mutated("contain-ships-before-stop"):
    # 5. Then the record leaves the host. A ship that fails or times out
    # leaves it queued for the shipping unit; it is never reported as a
    # failed containment.
    let s = ops.ship()
    result.shipped = s.shipped
    result.shipError = s.error
  if problems.len > 0:
    raise newException(ContainmentError, "the record was written and the " &
      "marker set, but systemctl refused: " & problems.join("; ") &
      (if result.shipped: "; the record reached the sink"
       else: "; the record did not reach the sink (" & result.shipError &
             "), it stays queued"))

proc runContain*(operator, reason: string; stateDir = "/var/lib/repro/system";
                 site = defaultSite()): ContainResult =
  let ops = ContainOps(
    blockStarts: blockAgentStarts,
    busyUnits: busyAgentUnits,
    sleepMs: proc(ms: int) = sleep(ms),
    record: proc(supersedes: seq[string]; reissues: ContainmentCitation): string =
      recordContainment(stateDir, site, "contain", operator, reason, supersedes,
                        reissues),
    citation: proc(): Citation =
      let r = markerRecord(stateDir)
      if r.len == 0: (false, "the marker names no record", ContainmentCitation(), false)
      else: citationOfRecord(r),
    queuedContainments: proc(): seq[string] = queuedContainmentEntries(site.outbox),
    dropQueued: proc(names: seq[string]): seq[string] =
      for n in names:
        let why = removeDelegatedEntry(site.outbox, n)
        if why.len > 0: result.add(why),
    ship: proc(): tuple[shipped: bool; error: string] = shipNow(site),
    stop: stopAgent)
  runContainWith(ops, operator, reason, stateDir)

proc reapplyContainment*(stateDir = "/var/lib/repro/system"): bool =
  ## At boot: mask the agent's units again while the marker exists (a
  ## runtime mask does not survive a reboot). True when it did.
  if not isContained(stateDir): return false
  discard maskAgent(containedMarkerPath(stateDir))
  true

proc runRelease*(operator, reason: string; stateDir = "/var/lib/repro/system";
                 site = defaultSite()): ContainResult =
  if operator.len == 0 or reason.len == 0:
    raise newException(ContainmentError, "--operator and --reason are required")
  if not isContained(stateDir):
    raise newException(ContainmentError, "this host is not contained")
  result.record = recordContainment(stateDir, site, "release", operator,
                                    reason)
  let s = shipNow(site)
  result.shipped = s.shipped
  result.shipError = s.error
  removeFile(containedMarkerPath(stateDir))
  removeContainDropIns()
  var problems: seq[string]
  let a = systemctlAll(["daemon-reload"], [])
  if a.len > 0: problems.add(a)
  let b = systemctlAll(["start"], [AgentFetchTimer])
  if b.len > 0: problems.add(b)
  if problems.len > 0:
    raise newException(ContainmentError, "released, but systemctl refused: " &
      problems.join("; "))

proc runContainCommand*(operator, reason: string; release = false): int =
  ## ``repro system addon contain|release --operator NAME --reason TEXT``
  ## (``release`` for the second).
  let verb = if release: "release" else: "contain"
  if operator.len == 0 or reason.len == 0:
    stderr.write("repro system addon " & verb & ": --operator and --reason " &
      "are required\n")
    return 2
  try:
    let r = if release: runRelease(operator, reason)
            else: runContain(operator, reason)
    if r.already:
      stdout.write("already contained (" & containedMarkerPath() & ")" &
        (if r.shipError.len > 0: "; " & r.shipError else: "") & "\n")
      return 0
    if r.reissued:
      stdout.write("already contained; the containment was re-issued, citing " &
        "the original at containment sequence " & $r.cites.sequence & "\n")
    stdout.write((if release: "released" else: "contained") & "; record " &
      r.record & "\n")
    if r.rerecorded:
      stdout.write("the earlier containment record had not reached the sink; " &
        "recorded again, replacing " & $(r.superseded.len - r.supersedeErrors.len) &
        " queued record(s)\n")
      for e in r.supersedeErrors:
        stdout.write("warning: a queued containment record was not removed (" &
          e & "); it still ships, and the sink refuses it as older\n")
    if not release and r.stopped:
      stdout.write("the agent's units are stopped\n")
    if r.busyAtRecord.len > 0:
      stdout.write("warning: " & r.busyAtRecord.join(", ") & " still ran " &
        "when the record was made, and was stopped after it; a heartbeat it " &
        "wrote reads as ticked-while-contained\n")
    if r.shipped:
      stdout.write("the record reached the sink\n")
    else:
      stdout.write("the record did NOT reach the sink (" & r.shipError &
        "); it stays queued and the shipping unit sends it later; until it " &
        "arrives the off-host check reads the agent as silent" &
        (if release: "" else: ". The containment itself is in place") & "\n")
    0
  except CatchableError as e:
    stderr.write("repro system addon " & verb & ": " & e.msg & "\n")
    1
