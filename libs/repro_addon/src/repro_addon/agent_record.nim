## What a deploy-agent apply records in the add-on generation it commits
## (ReproOS Add-On Mode §7.4: "the deploy-agent `deploymentId` and sequence,
## when the apply came from the agent"), and the operator's `pause` marker
## that holds the agent after a local rollback (§9.3).
##
## The record is `generations/<id>/addon-agent`, beside the generation's
## ledger, profiles and base identity, written when the generation commits.
## A generation without one was applied by an operator (or by bootstrap).
##
## The pause itself is the deploy agent's own marker; this module finds every
## agent of the host so an operator rollback can pause all of them (see the
## section below).

import std/[os, posix, strutils]

import repro_deploy_agent/agent
import repro_deploy_agent/agent_mutations
from repro_deploy_agent/secrets import RamfsMagic, fdFsType
import repro_infra

import ./etc_write
import ./ledger
import ./record_dir

const
  AgentRecordName* = "addon-agent"
  AgentRecordHeader* = "# repro-addon-agent v1"

type
  AgentRecord* = object
    deploymentId*: string
    sequence*: uint64
    migratedFrom*: string
      ## The agent generation (in the agent's own state directory) this
      ## add-on generation took over, when it is the migration of a host
      ## whose agent applied outside the add-on switch (§9, "Migration").
    profileDigest*: string
      ## The producer-side digest the apply verified the profile against
      ## (``attestation.manifestProfileDigestOf``), so the generation's
      ## attestation can name it (spec §10.5). "" in a record written
      ## before it existed.
    closuresDigest*: string
      ## ``attestation.closureDigestsDigest`` of the manifest's pinned
      ## closures; "" when it pinned none.
    operatorPlan*: string
      ## The digest of the plan an operator reviewed and applied this
      ## manifest by (`repro deploy-agent --operator-apply`, spec §10.1);
      ## "" for an unattended apply.

  AgentRecordError* = object of CatchableError

proc present*(r: AgentRecord): bool =
  r.deploymentId.len > 0 or r.sequence > 0'u64 or r.migratedFrom.len > 0

proc oneLine(v, what: string): string =
  if '\n' in v or '\r' in v or '\t' in v:
    raise newException(AgentRecordError, what & " holds a line break or " &
      "a tab: " & v.escape)
  v

proc render*(r: AgentRecord): string =
  result = AgentRecordHeader & "\n"
  result.add("deployment\t" & oneLine(r.deploymentId, "deploymentId") & "\n")
  result.add("sequence\t" & $r.sequence & "\n")
  if r.migratedFrom.len > 0:
    result.add("migrated-from\t" & oneLine(r.migratedFrom, "migratedFrom") &
      "\n")
  if r.profileDigest.len > 0:
    result.add("profile-digest\t" & oneLine(r.profileDigest, "profileDigest") &
      "\n")
  if r.closuresDigest.len > 0:
    result.add("closures-digest\t" &
      oneLine(r.closuresDigest, "closuresDigest") & "\n")
  if r.operatorPlan.len > 0:
    result.add("operator-plan\t" & oneLine(r.operatorPlan, "operatorPlan") &
      "\n")

proc parseAgentRecord*(text: string): AgentRecord =
  let lines = text.splitLines()
  if lines.len == 0 or lines[0] != AgentRecordHeader:
    raise newException(AgentRecordError, "not a repro-addon agent record")
  for i in 1 ..< lines.len:
    if lines[i].len == 0: continue
    let f = lines[i].split('\t', 1)
    if f.len != 2:
      raise newException(AgentRecordError, "malformed agent record line " &
        $(i + 1))
    case f[0]
    of "deployment": result.deploymentId = f[1]
    of "sequence":
      try: result.sequence = parseBiggestUInt(f[1]).uint64
      except ValueError:
        raise newException(AgentRecordError, "malformed sequence " & f[1])
    of "migrated-from": result.migratedFrom = f[1]
    of "profile-digest": result.profileDigest = f[1]
    of "closures-digest": result.closuresDigest = f[1]
    of "operator-plan": result.operatorPlan = f[1]
    else: discard              # a later field; this build does not need it

proc agentRecordPath*(stateDir, generationId: string): string =
  generationDir(stateDir, generationId) / AgentRecordName

proc readAgentRecord*(stateDir, generationId: string): AgentRecord =
  ## The generation's agent record; an empty one (``present`` false) when
  ## the generation did not come from the agent or the record is unreadable.
  try: parseAgentRecord(readFile(agentRecordPath(stateDir, generationId)))
  except CatchableError: AgentRecord()

proc anyAgentGeneration*(stateDir: string): bool =
  ## Whether any generation of this add-on state carries an agent record:
  ## the agent has applied through the switch here at least once.
  let root = generationsRoot(stateDir)
  if not dirExists(root): return false
  for kind, p in walkDir(root):
    if kind == pcDir and fileExists(p / AgentRecordName):
      return true
  false

# ---------------------------------------------------------------------------
# Pausing the agents of this host (§9.3).
#
# The marker is the deploy agent's own (`repro_deploy_agent/agent`,
# `<agent state>/deploy-agent/pause`): every tick of that agent reads it and
# reports ``aoPaused``. The operator's `repro system rollback` knows the
# add-on's state directory, not the agents' flags, so every agent that
# applies through the switch registers its state directory with the add-on
# (`<stateDir>/addon/agent-state-dirs`), and a rollback pauses each one
# registered there, together with the two agent states an add-on host has
# by construction (the A8 split's `/var/lib/repro/agent` and the
# single-process agent's `/var/lib/repro/agent/state`) where they exist.
# ---------------------------------------------------------------------------

const
  AgentStatesName* = "agent-state-dirs"
  WellKnownAgentStates* = ["/var/lib/repro/agent",
                           "/var/lib/repro/agent/state"]

proc agentStatesPath*(stateDir: string): string =
  stateDir / "addon" / AgentStatesName

proc registeredAgentStates*(stateDir: string): seq[string] =
  try:
    for l in readFile(agentStatesPath(stateDir)).splitLines():
      let d = l.strip()
      if d.len > 0 and d.isAbsolute and d notin result: result.add(d)
  except IOError, OSError:
    discard

proc registerAgentState*(stateDir, agentStateDir: string) =
  ## Record that an agent with state ``agentStateDir`` applies here (the
  ## agent's apply hook calls this on every apply; idempotent).
  let d = absolutePath(agentStateDir)
  var known = registeredAgentStates(stateDir)
  if d in known: return
  known.add(d)
  let path = agentStatesPath(stateDir)
  createDir(parentDir(path))
  # Durable like every other add-on record (the file and its directory
  # fsynced around the rename): a power cut after the agent's apply must
  # not lose the registration a later rollback pauses it through.
  writeFileAtomic(path, known.join("\n") & "\n", 0o644)

proc agentStatesToPause*(stateDir: string): seq[string] =
  ## Every agent state directory on this host a pause must reach.
  result = registeredAgentStates(stateDir)
  for d in WellKnownAgentStates:
    if dirExists(d) and d notin result: result.add(d)

const MaxOperatorNameLen = 64
  ## Longer than any login name a Debian or Ubuntu host accepts (32).

proc isSafeOperatorName(s: string): bool =
  ## A name that can stand alone as the value of a ``key=value`` line of a
  ## pause marker or an evidence record: printable ASCII, no space, no
  ## ``=``, bounded. Anything else is not trusted as a user name.
  if s.len == 0 or s.len > MaxOperatorNameLen: return false
  for c in s:
    if c <= ' ' or c > '~' or c == '=': return false
  true

proc currentOperator*(): string =
  ## Who ran the command, for the pause marker and the records (spec §9.3):
  ## the sudo caller when there is one (``SUDO_USER``), then ``LOGNAME``,
  ## then ``USER``. A value that is not a plain user name (control
  ## characters, spaces, ``=``, more than 64 bytes) is skipped, and with no
  ## usable name the real user id is reported as ``uid <n>``.
  for v in ["SUDO_USER", "LOGNAME", "USER"]:
    let s = getEnv(v).strip()
    if isSafeOperatorName(s): return s
  "uid " & $getuid()

proc pauseAgents*(stateDir, generation: string;
                  operator = currentOperator()): seq[string] =
  ## Pause every agent of this host (an operator rollback, §9.3); returns
  ## the agent state directories paused.
  for d in agentStatesToPause(stateDir):
    writePauseMarker(d, generation, operator)
    result.add(d)

proc resumeAgents*(stateDir: string): seq[string] =
  ## ``repro system addon resume``: the agent states whose pause was lifted.
  for d in agentStatesToPause(stateDir):
    if clearPauseMarker(d): result.add(d)

# ---------------------------------------------------------------------------
# A rollback's pause, before its commit (§9.3, milestone A18).
#
# `repro system rollback` writes every agent's marker durably, under the host
# apply lock, BEFORE its switch commits, and takes them back only when the
# switch fails without committing. Each marker is written as every other
# add-on record is: never through a link (`O_NOFOLLOW` on every component, a
# fresh `O_EXCL` temporary renamed over the leaf), the file fsynced before
# the rename and its directory after it (`etc_write.writeFileNoFollow`). A
# marker an agent already had (an earlier rollback's) is remembered, so a
# failed rollback puts it back rather than unpausing that agent.
# ---------------------------------------------------------------------------

type PausedAgent* = object
  ## One agent state directory a rollback paused, and what its marker held
  ## before, so the pause can be taken back exactly.
  dir*: string
  hadMarker*: bool   ## a marker was there before this rollback wrote its own
  prior*: string     ## that marker's bytes

const PauseMarkerMode = 0o644
  ## The mode the deploy agent's own ``writeStateFileDurably`` gives it.

proc pauseAgentDurably*(dir, generation, operator: string): PausedAgent =
  ## Write the pause marker of the agent whose state is ``dir`` naming
  ## ``generation`` and ``operator``, durably and never through a link;
  ## returns what it replaced. Raises (``SymlinkOnPath``, ``OSError``) with
  ## the marker unchanged.
  result.dir = dir
  let path = pauseMarkerPath(dir)
  createDirsNoFollow(parentDir(path))
  case leafNoFollow(path).kind
  of lkAbsent: discard
  of lkFile:
    result.hadMarker = true
    result.prior = readRecordFileNoFollow(path)
  else:
    # A link (or anything but a file) where the marker goes: the deploy
    # agent reads it as paused, and the write below would refuse it anyway.
    raise newException(SymlinkOnPath, path & " is not a regular file; " &
      "the agent's pause marker is not written through it")
  writeFileNoFollow(path, pauseMarkerText(generation, operator),
                    PauseMarkerMode)

proc unpauseAgentDurably*(p: PausedAgent) =
  ## Take back ``pauseAgentDurably``: the earlier marker's bytes again, or
  ## no marker. Durable as the pause was.
  let path = pauseMarkerPath(p.dir)
  if p.hadMarker:
    writeFileNoFollow(path, p.prior, PauseMarkerMode)
  else:
    discard removeLeafNoFollow(path)

proc unpauseAgentsDurably*(paused: openArray[PausedAgent]): seq[string] =
  ## ``unpauseAgentDurably`` for each, every one attempted; the failures,
  ## one line each (empty when all were taken back).
  for p in paused:
    try:
      unpauseAgentDurably(p)
    except CatchableError as e:
      result.add(pauseMarkerPath(p.dir) & ": " & e.msg)

proc pauseAgentsDurably*(dirs: openArray[string]; generation, operator: string;
                         between: proc (point: string) = nil):
    seq[PausedAgent] =
  ## Pause every agent in ``dirs`` (``pauseAgentDurably``), in order.
  ## ``between`` is called after each marker but the last with
  ## ``"between-pause-markers"``: the rollback's test seam and crash point.
  ## A marker that cannot be written takes back the ones written before it
  ## and raises: the rollback is refused before it commits. A
  ## ``CrashPointKill`` (a test standing for the process being killed) is
  ## let through with everything written so far left in place, as a kill
  ## would leave it.
  for i, d in dirs:
    try:
      result.add(pauseAgentDurably(d, generation, operator))
      if between != nil and i < dirs.high: between("between-pause-markers")
    except CrashPointKill:
      raise
    except CatchableError as e:
      let left = unpauseAgentsDurably(result)
      e.msg = "cannot pause the deploy agent of " & d & ": " & e.msg &
        (if left.len > 0: "; and could not take back the pause of " &
           left.join("; ") else: "")
      raise

# ---------------------------------------------------------------------------
# The legacy secrets directory of a full-engine agent (§10.3, "Legacy
# delivery", approved by the operator 2026-10-31).
#
# A deploy agent that keeps its `--secrets-dir` delivery (§9) writes units
# that load their secrets with hand-written `LoadCredential=` lines naming
# files in that directory. The switch accepts such a line only when its
# source is under a directory registered here. The agent's apply hook
# registers its own `--secrets-dir` on every apply, so a later operator
# rollback, recovery or replay of one of its generations accepts the same
# lines without knowing the agent's flags.
# ---------------------------------------------------------------------------

const LegacySecretsDirsName* = "legacy-secrets-dirs"

proc legacySecretsDirsPath*(stateDir: string): string =
  stateDir / "addon" / LegacySecretsDirsName

const LegacySecretsRoot* = "/var/lib/repro/agent"
  ## Every agent secrets directory lies below this one (spec §10.3,
  ## "Legacy delivery"): one root `--secrets-dir /etc` cannot widen the
  ## accepted sources to all of /etc.

proc legacySecretsPathError*(path: string): string =
  ## "" when ``path`` is an absolute, normalised path a unit directive
  ## carries verbatim: no `.`, `..`, empty segment or trailing `/`, and none
  ## of `%` (a specifier), `\` or `"` (systemd C-unescapes a LoadCredential=
  ## path, so `\x2e\x2e` would read as `..`), `:`, or a line break.
  if path.len < 2 or not path.isAbsolute:
    return path & " is not an absolute path"
  if path.endsWith("/") or "//" in path: return path & " is not normalised"
  for seg in path[1 .. ^1].split('/'):
    if seg in ["", ".", ".."]: return path & " is not normalised"
  for c in ['%', '\\', '"', ':', '\n', '\r']:
    if c in path:
      return path & " holds a character a unit directive does not carry " &
        "verbatim (" & escape($c) & ")"
  ""

proc legacySecretsDirError*(dir: string): string =
  ## "" when ``dir`` may be an agent secrets directory by its text: a clean
  ## path (``legacySecretsPathError``) strictly below ``LegacySecretsRoot``.
  result = legacySecretsPathError(dir)
  if result.len == 0 and not dir.startsWith(LegacySecretsRoot & "/"):
    result = dir & " is not below " & LegacySecretsRoot

proc legacySecretsTrustError*(isDir, isLink: bool; uid: int; mode: int):
    string =
  ## "" when a directory with these properties may be trusted as an agent
  ## secrets directory: a real directory (not a link), owned by root, and
  ## neither group- nor world-writable.
  if isLink: return "is a symbolic link"
  if not isDir: return "is not a directory"
  if uid != 0: return "is not owned by root (uid " & $uid & ")"
  if (mode and 0o022) != 0:
    return "is group- or world-writable (mode " & toOct(mode and 0o7777, 4) & ")"
  ""

type
  LegacyStat* = tuple[exists, isDir, isLink: bool; uid, mode: int]
  LegacyStatFn* = proc(path: string): LegacyStat {.gcsafe.}

proc lstatLegacy*(path: string): LegacyStat =
  ## ``lstat`` of ``path`` as the trust check reads it.
  var st: Stat
  if lstat(path.cstring, st) != 0: return (false, false, false, -1, 0)
  (true, S_ISDIR(st.st_mode), S_ISLNK(st.st_mode), int(st.st_uid),
   int(st.st_mode))

proc legacySecretsDirTrustError*(dir: string;
                                 statOf: LegacyStatFn = lstatLegacy): string =
  ## ``legacySecretsDirError``, then ``legacySecretsTrustError`` of every
  ## directory from /var/lib/repro down to ``dir`` as it is on the host now
  ## (``statOf``, ``lstat`` by default): a group-writable /var/lib/repro or
  ## /var/lib/repro/agent would let someone other than root swap the
  ## directory under the check.
  result = legacySecretsDirError(dir)
  if result.len > 0: return
  var chain = @[parentDir(LegacySecretsRoot), LegacySecretsRoot]
  var cur = LegacySecretsRoot
  for seg in dir[LegacySecretsRoot.len + 1 .. ^1].split('/'):
    cur = cur & "/" & seg
    chain.add(cur)
  for p in chain:
    let st = statOf(p)
    if not st.exists: return p & " does not exist"
    let why = legacySecretsTrustError(st.isDir, st.isLink, st.uid, st.mode)
    if why.len > 0: return p & " " & why

var
  OPathFlag {.importc: "O_PATH", header: "<fcntl.h>".}: cint
  ODirectoryFlag {.importc: "O_DIRECTORY", header: "<fcntl.h>".}: cint
  ONoFollowFlag {.importc: "O_NOFOLLOW", header: "<fcntl.h>".}: cint
  OCloExecFlag {.importc: "O_CLOEXEC", header: "<fcntl.h>".}: cint

proc hostView*(path: string): string =
  ## ``path`` as PID 1 -- and so systemd, which reads every
  ## ``LoadCredential=`` source -- sees it: through ``/proc/1/root`` when
  ## this process can follow it (root), else as it is. The engine's agent
  ## may run in a mount namespace of its own (a unit's ``ProtectSystem=``),
  ## where a mount PID 1 sees need not be visible.
  if geteuid() == 0 and dirExists("/proc/1/root/"): "/proc/1/root" & path
  else: path

proc ramfsMountError*(path: string): string =
  ## "" when ``path`` (opened as given, its last component never followed)
  ## is the root of a ramfs mount: on a ramfs (``fstatfs``, the
  ## descriptor's own filesystem) and on another device than its parent
  ## directory. Else why not. A ramfs page is never written to a disk or
  ## to swap (add-on spec §10.3, *Where plaintext lives*); a directory
  ## that is only *inside* a ramfs is refused too, because the rule names
  ## the mount that serves the registered directory and nothing else.
  when agentMutated("engine-agent-secrets-dir-any-fs"):
    return ""
  let fd = posix.open(path.cstring,
    O_RDONLY or ODirectoryFlag or ONoFollowFlag or OCloExecFlag)
  if fd < 0:
    return "cannot be opened as a directory without following a link: " &
      osErrorMsg(osLastError())
  defer: discard posix.close(fd)
  let t = fdFsType(fd)
  if t != RamfsMagic:
    return "is not a ramfs mount (filesystem type 0x" & toHex(int(t), 8) &
      "); its plaintext would reach a disk or swap"
  var st, pst: Stat
  if fstat(fd, st) != 0 or stat(cstring(path & "/.."), pst) != 0:
    return "cannot be stat'ed: " & osErrorMsg(osLastError())
  if st.st_dev == pst.st_dev:
    return "is inside a ramfs but is not the mount's root"
  ""

proc legacySecretsSinkError*(dir: string; hostRoot = "<auto>"): string =
  ## The rules a registered legacy secrets directory meets whenever it is
  ## registered or an apply names it (add-on spec §10.3, *Legacy delivery*;
  ## decision 199): ``legacySecretsDirTrustError`` for its path and every
  ## directory from /var/lib/repro down to it, and a ramfs mount point
  ## (``ramfsMountError``), both as PID 1 sees them. ``hostRoot`` names the
  ## prefix to read through ("" for none; by default ``hostView``'s).
  let root = if hostRoot == "<auto>": hostView("") else: hostRoot
  result = legacySecretsDirTrustError(dir, proc(p: string): LegacyStat =
    lstatLegacy(root & p))
  if result.len == 0:
    let why = ramfsMountError(root & dir)
    if why.len > 0: result = dir & " " & why

proc registeredLegacySecretsDirs*(stateDir: string): seq[string] =
  ## The current agent's secrets directory, when it is registered and still
  ## trusted (``legacySecretsDirTrustError``); empty otherwise. At most one:
  ## a registration replaces the one before.
  try:
    for l in readFile(legacySecretsDirsPath(stateDir)).splitLines():
      let d = l.strip()
      if d.len > 0 and legacySecretsDirTrustError(d).len == 0:
        return @[d]
  except IOError, OSError:
    discard

proc registerLegacySecretsDir*(stateDir, dir: string) =
  ## Record the agent's `--secrets-dir`, replacing any directory registered
  ## before (only the current agent's is accepted; durable like the
  ## agent-state registry). Refuses one ``legacySecretsSinkError`` names:
  ## since decision 199 the directory is a ramfs mount, so a registration
  ## never accepts a directory on disk.
  ##
  ## A *read* of the registry (``registeredLegacySecretsDirs``, for a
  ## rollback, a recovery or a replay) holds the directory to the path and
  ## ownership rules only. Those units only name the files; what writes
  ## plaintext into the directory is the agent, which refuses one that is
  ## not a ramfs mount before it opens a sealed section. A boot-time
  ## recovery that runs before the agent has mounted the sink again must
  ## not be refused for it.
  let why = legacySecretsSinkError(dir)
  if why.len > 0:
    raise newException(AgentRecordError, "cannot register the legacy " &
      "secrets directory: " & why & " (run `repro deploy-agent secrets-sink` " &
      "with the agent's --target, --state-dir, --secrets-key, --secrets-dir " &
      "and --allowed-signers to make it the ramfs sink, moving what it " &
      "holds off the disk)")
  let path = legacySecretsDirsPath(stateDir)
  if fileExists(path):
    try:
      if readFile(path) == dir & "\n": return
    except IOError, OSError: discard
  createDir(parentDir(path))
  writeFileAtomic(path, dir & "\n", 0o644)
