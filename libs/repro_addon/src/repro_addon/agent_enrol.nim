## ``repro system addon agent-enrol --target T --manifest URL... [--profile-
## compiler P] [--poll-interval S] [--cache-url U] [--agent-state A]``
## (ReproOS-Add-On-Mode.md §9.1; §13 decision 210, mirroring decision 44's
## ``evidence-enrol``).
##
## Gives an add-on host that was bootstrapped without the deploy agent's
## split units -- rpi2, whose agent is the full engine's ``repro
## deploy-agent`` (deviations D2 and D8) -- the objects a bootstrap with
## ``--target`` and ``--manifest`` would have given it, without rebuilding
## the host:
##
## 1. refuses unless this is an add-on host; when generation 0 already
##    carries the agent it does nothing if it is this configuration (a
##    re-run) and refuses otherwise (``agent-repin`` moves its pins);
## 2. inherits the sequence floor from the full engine agent's state
##    (``<agent-state>/deploy-agent/<target>.seq``): a missing, empty or
##    corrupt floor refuses, and so does one below a sequence an add-on
##    generation already committed (a downgrade) or below the add-on
##    agent's own floor; when the add-on agent keeps its floor elsewhere,
##    the floor is written there before the switch;
## 3. applies ONE switch whose own profile is generation 0's plus
##    ``agent.conf``, the agent's hosts file, the A8 split-agent units
##    (``repro-agent-apply``, ``repro-agent-fetch``) and the fetch timer --
##    and, on a host that ships evidence, the egress observer and the
##    evidence configuration's tick interval -- ledgered, retained and
##    reachable by ``repro system rollback`` like every other switch;
## 4. records itself: an ``addon-bootstrap`` audit record (``agent-enrol``,
##    outcome ``aoOperatorAction``).

import std/[json, os, strutils]

import repro_core/host_apply_lock
import repro_deploy_agent

import ./addon_apply
import ./evidence
import ./fingerprint
import ./generation0
import ./ledger
import ./nft_tables
import ./own_profile
import ./preflight
import ./store_custody
import ./store_root
import ./mutations

type
  AgentEnrolOptions* = object
    stateDir*: string
    target*: string
    sources*: seq[string]
    profileCompiler*: string
    pollIntervalSec*: int
    cacheUrl*: string
      ## The binary cache the fetch unit must reach; "" reads it from the
      ## host's ``/etc/repro/caches.conf``.
    engineAgentState*: string
      ## The full engine agent's ``--state-dir``; "" is ``AgentStateDir``.
    addonAgentState*: string
      ## Where the split agent keeps its floor; "" is ``AgentStateDir``.

  AgentEnrolResult* = object
    generationId*: string
    floor*: uint64
    floorWritten*: bool
    alreadyEnrolled*: bool
    observed*: bool

  AgentEnrolError* = object of CatchableError

  FilesRealiser* = proc (files: seq[tuple[name, content: string]]):
      tuple[path, idHex, digest: string] {.closure.}
    ## ``store_root.realiseFilesPrefix`` in production; a test realises
    ## into a directory of its own.

  AgentApplyFn* = proc (o: AddonApplyOptions): AddonApplyResult {.closure.}

proc samePlace(a, b: string): bool =
  try:
    if dirExists(a) and dirExists(b): return sameFile(a, b)
  except OSError: discard
  normalizedPath(absolutePath(a)) == normalizedPath(absolutePath(b))

proc highestCommittedAgentSequence*(stateDir: string): uint64 =
  ## The highest manifest sequence any retained add-on generation was
  ## committed from (0: none came from a manifest).
  let root = stateDir / "generations"
  if not dirExists(root): return 0
  for kind, p in walkDir(root):
    if kind == pcDir:
      result = max(result, generationAgentSequence(stateDir, extractFilename(p)))

proc readFloor(cfg: AgentConfig; whose: string): uint64 =
  try: readLastAppliedSequence(cfg)
  except CatchableError as e:
    raise newException(AgentEnrolError, whose & "'s sequence floor is " &
      "unreadable: " & e.msg)

proc inheritedFloor*(engineState, addonState, target: string;
                     committed: uint64): tuple[floor: uint64; write: bool] =
  ## The floor the split agent starts from: the full engine agent's, which
  ## must exist and parse, and be at least every sequence an add-on
  ## generation committed (``committed``) and the add-on agent's own floor.
  ## ``write`` when the add-on agent keeps its floor in another directory
  ## and does not have this one yet.
  # Both agents are enrolled for ``target``: a floor that is a link or a
  # directory is refused, never read through (``floorRequired``, G58).
  let src = AgentConfig(target: target, stateDir: engineState,
                        floorRequired: true)
  if not fileExists(sequenceStatePath(src)):
    raise newException(AgentEnrolError, "the engine agent's sequence floor " &
      "for target '" & target & "' is missing (" & sequenceStatePath(src) &
      "): nothing to inherit, and an agent without a floor would accept " &
      "any older manifest; nothing was written")
  result.floor = readFloor(src, "the engine agent")
  when not mutated("agent-enrol-accepts-downgrade"):
    if committed > result.floor:
      raise newException(AgentEnrolError, "an add-on generation was " &
        "committed from sequence " & $committed & ", above the engine " &
        "agent's floor " & $result.floor & ": inheriting it would let the " &
        "agent apply an older manifest again (a downgrade); nothing was " &
        "written")
  if samePlace(engineState, addonState): return
  let dst = AgentConfig(target: target, stateDir: addonState,
                        floorRequired: true)
  if not floorMissing(dst):
    let d = readFloor(dst, "the add-on agent")
    when not mutated("agent-enrol-accepts-downgrade"):
      if d > result.floor:
        raise newException(AgentEnrolError, "the add-on agent's floor " &
          $d & " (" & sequenceStatePath(dst) & ") is above the engine " &
          "agent's " & $result.floor & "; refusing to lower it (a " &
          "downgrade); nothing was written")
    if d == result.floor: return
  result.write = true

proc cacheUrlOf*(cachesConf: string): string =
  ## The ``url = "..."`` of a caches.conf (``renderCachesConf``).
  for l in cachesConf.splitLines():
    let t = l.strip()
    if t.startsWith("url = \"") and t.endsWith("\""):
      return t["url = \"".len ..< ^1]
  ""

proc withTickInterval*(evidenceConf: string; agent: AgentUnitsInputs): string =
  ## The evidence configuration with the tick interval a host with this
  ## agent has (``renderEvidenceConf``): the off-host silence check expects
  ## a tick that often from now on.
  let tick = agentPollSec(agent) + AgentPollRandomDelaySec
  var lines: seq[string]
  var found = false
  for l in evidenceConf.splitLines():
    if l.startsWith("tick-interval = "):
      lines.add("tick-interval = " & $tick)
      found = true
    else: lines.add(l)
  if not found:
    raise newException(AgentEnrolError, "the evidence configuration has no " &
      "tick-interval line")
  lines.join("\n")

proc heartbeatOf(evidenceConf: string): int =
  for l in evidenceConf.splitLines():
    if l.startsWith("heartbeat-interval = "):
      try: return parseInt(l["heartbeat-interval = ".len .. ^1].strip())
      except ValueError: discard
  0

proc enrolledAs*(own: string; agent: AgentUnitsInputs): bool =
  ## Whether generation 0 already carries this agent configuration: its
  ## ``agent.conf`` is the one ``agent`` renders (a file's source is named
  ## by the SHA-256 of its bytes).
  let src = fileBlockSourceOf(own, AgentConfPath)
  src.len > 0 and src.endsWith("/" & sha256Hex(renderAgentConf(agent)))

proc runAgentEnrol*(opts: AgentEnrolOptions; apply: AgentApplyFn = nil;
                    realise: FilesRealiser = nil; nft = "";
                    reproExeOverride = ""): AgentEnrolResult =
  let stateDir = if opts.stateDir.len > 0: opts.stateDir else: DefaultStateDir
  if not isAddonHost(stateDir):
    raise newException(AgentEnrolError, "this is not an add-on host (no " &
      "ledger under " & stateDir & ")")
  let own = readFile(ownProfilePath(stateDir))
  var cacheUrl = opts.cacheUrl
  if cacheUrl.len == 0:
    try: cacheUrl = cacheUrlOf(readFile(CachesConfPath))
    except CatchableError: discard
  var agent = try:
      resolveAgentInputs(opts.target, opts.sources, cacheUrl,
                         opts.profileCompiler)
    except ValueError as e:
      raise newException(AgentEnrolError, e.msg & "; nothing was written")
  agent.pollIntervalSec = opts.pollIntervalSec
  if unitContentOf(own, AgentFetchUnit).len > 0:
    if enrolledAs(own, agent):
      result.alreadyEnrolled = true
      result.observed = ownObserved(own)
      return
    raise newException(AgentEnrolError, "generation 0 already carries a " &
      "deploy agent with another configuration (" & AgentConfPath & "); " &
      "move its origins with agent-repin; nothing was written")
  # Held from the floor check to the switch (re-entrant: the switch takes
  # it again): the engine agent, which keeps running until the next
  # manifest drops it, cannot commit a sequence in between.
  var hostLock = acquireHostApplyLock("repro system addon agent-enrol")
  defer: hostLock.release()
  let engineState = if opts.engineAgentState.len > 0: opts.engineAgentState
                    else: AgentStateDir
  let addonState = if opts.addonAgentState.len > 0: opts.addonAgentState
                   else: AgentStateDir
  let fl = inheritedFloor(engineState, addonState, opts.target,
                          highestCommittedAgentSequence(stateDir))
  result.floor = fl.floor
  # The engine generation 0's units run: the re-assertion's, as the last
  # switch re-pointed it.
  var reproExe = reproExeOverride
  if reproExe.len == 0:
    reproExe = reassertExeOf(unitContentOf(own, ReassertUnit))
  if not reproExe.startsWith(StoreRoot & "/") or
      (apply == nil and not fileExists(reproExe)):
    raise newException(AgentEnrolError, "generation 0's re-assertion unit " &
      "names no add-on binary in the store (" & reproExe & "); nothing " &
      "was written")
  var inp = Gen0Inputs(reproExe: reproExe, agent: agent)
  # A host that ships evidence gets the egress observer with the agent
  # (bootstrap's rule, decision 43), and the silence check's tick interval.
  var evidenceConf = ""
  let confSrc = fileBlockSourceOf(own, EvidenceConfPath)
  if confSrc.len > 0:
    evidenceConf = try: readFile(confSrc)
                   except CatchableError as e:
                     raise newException(AgentEnrolError, "generation 0's " &
                       "evidence configuration cannot be read (" & e.msg &
                       "); nothing was written")
    let nftBin = if nft.len > 0: nft else: nftBinary()
    if nft.len == 0:
      let problem = egressObserverProblem(nftBin)
      if problem.len > 0:
        raise newException(AgentEnrolError, problem & "; nothing was written")
    inp.egress = EgressObserverInputs(nft: nftBin,
                                      allowedAddresses: agent.allowedAddresses)
    inp.evidence.heartbeatSec = heartbeatOf(evidenceConf)
    result.observed = true
  # On an Omarchy base the apply unit reads the home, as the re-assert
  # unit does (AR6; ``missingGeneration0Objects``'s rule).
  let objects = agentObjects(inp, homeReadOnly = "ProtectHome=read-only\n" in
                             unitContentOf(own, ReassertUnit))
  var files: seq[tuple[name, content: string]]
  for o in objects:
    if o.kind == ookEtcFile: files.add((contentFileName(o), o.content))
  var newConf = ""
  if evidenceConf.len > 0:
    newConf = withTickInterval(evidenceConf, agent)
    files.add((sha256Hex(newConf), newConf))
  var fp: tuple[path, idHex, digest: string]
  if realise != nil:
    fp = realise(files)
  else:
    let r = realiseFilesPrefix(files)
    fp = (r.path, prefixIdHex(r.id), r.digest)
    recordRealised(custodySite(stateDir), r.path, r.digest)
  var entries = @[LedgerEntry(class: lcStorePrefix, path: fp.path,
                              sha256: fp.idHex, value: fp.digest)]
  if result.observed:
    entries.add(LedgerEntry(class: lcNftTable, path: EgressTableKey))
  var newOwn = own
  if newConf.len > 0:
    newOwn = replaceFileSource(newOwn, EvidenceConfPath,
                               fp.path & "/" & sha256Hex(newConf))
  newOwn.add("\n" & renderOwnProfile(objects, fp.path))
  if fl.write:
    writeLastAppliedSequence(AgentConfig(target: opts.target,
                                         stateDir: addonState), fl.floor)
    result.floorWritten = true
  let userText = if fileExists(userProfilePath(stateDir)):
                   readFile(userProfilePath(stateDir)) else: ""
  let o = AddonApplyOptions(stateDir: stateDir,
    hostIdentity: readHostname(), userProfileText: userText,
    storedTarget: true, ownProfileText: newOwn, bootstrapEntries: entries,
    purpose: "agent-enrol")
  let r = if apply != nil: apply(o) else: runAddonApply(o)
  result.generationId = r.generationId
  if apply == nil:
    discard recordEvidence(EvidenceEvent(detector: edBootstrap,
      category: ecAudit, trigger: "agent-enrol", kind: "agent-enrol",
      fields: @[("outcome", "aoOperatorAction"), ("target", opts.target),
                ("sequenceFloor", $fl.floor), ("purpose", "agent-enrol"),
                ("bootId", bootIdNow())],
      attest: fileExists(EvidenceConfPath)), defaultSite(stateDir))

proc runAgentEnrolCommand*(opts: AgentEnrolOptions): int =
  const verb = "repro system addon agent-enrol"
  if opts.target.len == 0 or opts.sources.len == 0:
    stderr.write(verb & ": --target and at least one --manifest are " &
      "required\n")
    return 2
  try:
    let r = runAgentEnrol(opts)
    if r.alreadyEnrolled:
      stdout.write("generation 0 already carries this deploy agent; " &
        "nothing was written\n")
      return 0
    stdout.write("generation:      " & r.generationId & "\n" &
      "sequence floor:  " & $r.floor & " (inherited from the engine " &
        "agent" & (if r.floorWritten: ", written for the add-on agent"
                   else: "") & ")\n" &
      "egress observer: " & (if r.observed: "installed" else:
        "none (no Evidence sink)") & "\n" &
      "next: drop the engine agent's units (repro-deploy-agent.*) from " &
        "the next manifest\n")
    0
  except AgentEnrolError as e:
    stderr.write(verb & ": refused: " & e.msg & "\n")
    2
  except CatchableError as e:
    stderr.write(verb & ": " & e.msg & "\n")
    1
