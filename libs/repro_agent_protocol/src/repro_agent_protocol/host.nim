## The integration host (spec §"Parties", §"Authority", §"Lifecycle").
##
## The host is the protocol's trusted computing base. It holds sessions,
## grants, intents, plans, approvals and the audit log, and it executes
## every operation itself: source operations directly against the session
## workspace (through `paths`), everything else through a `Backend`, which
## is where Reprobuild, the generation system and the Remix libraries are
## plugged in.
##
## Every entry point takes the `Connection` the request arrived on. The
## channel of the connection, not anything the request says, decides
## whether it may carry consent (I-AGT-3), and the session a provider
## connection is attached to, not a session id in the request, decides
## whose authority is used.

import std/[algorithm, os, sequtils, sets, strutils, tables, times]

import cbor

import nimcrypto/[hmac, sha2, sysrand]

import repro_core/[durable_replace, file_lock]

import ./[types, capabilities, canonical, audit, paths, remix_args]

type
  Clock* = proc (): int64 {.gcsafe, raises: [].}
    ## Seconds since the Unix epoch. Injected so tests can move time.

  Workspace* = object
    id*: string
    sessionId*: string
    package*: string
    root*: string ## absolute, symlink-free

  Backend* = ref object of RootObj
    ## The operations the host does not perform itself. Each method returns
    ## an `OpResult`; it raises only for programming errors and for
    ## `OperationCancelled`. The base methods fail every operation, so a
    ## backend implements exactly the families it supports.
    execution*: Execution
      ## The plan executing right now, set by the host around every
      ## backend call and nil otherwise. A backend reaches the cancellation
      ## checkpoint and the commit point through it (`checkpoint`,
      ## `commit`).

  Pump* = proc (waitMs: int) {.gcsafe.}
    ## Serve other requests for up to `waitMs`. The socket server installs
    ## one that runs the async dispatcher, which is how a cancellation
    ## reaches a host that is inside a backend call.

  Execution* = ref object
    ## The cancellation state of the executing plan (§"Cancellation").
    planIdHex*: string
    sessionId*: string
    op*: Operation       ## the operation running now
    package*: string     ## the package of its workspace, "" for none
    cancelledBy*: string ## who cancelled; "" while not cancelled
    committed*: bool
      ## The running operation passed its commit point: a cancellation is
      ## now `too-late`.
    pump: Pump
    earlier*: string
      ## What `commit` or `progress` saved for an earlier operation that has
      ## not come to its end, "" for none.
    keep: proc (recovery: string; required: bool) {.gcsafe.}
      ## Saves what a later host needs to finish the running operation, ""
      ## for nothing. When it cannot be saved and is `required`, it refuses.

  Unfinished = object
    ## An operation past its commit point whose end is not known: what the
    ## backend needs to finish it, and what its audit record names.
    sessionId, planId, kind: string
    recovery: string ## the backend's own, opaque to the host; "" for none

  OperationCancelled* = object of CatchableError
    ## Raised by `checkpoint` users and `commit` when the executing plan
    ## was cancelled; the host turns it into a failed result.

  Session* = ref object
    id*: string
    provider*: string
    secretDigest: Digest32
    state*: SessionState
    grants*: seq[Grant]
    epoch*: uint64
    intents: OrderedSet[string] ## hex intent ids, in capture order
    evidence: Table[string, EvidenceRecord]
      ## Results this session's executions produced, by hex result id. A
      ## plan may cite only these as evidence.
    expiresAt*: int64
      ## Fixed by the host when it grants the session, returned with the
      ## secret, and measured on the host's clock (§"Session states").
    attachment: Connection
      ## The connection that last proved the secret, nil when none is
      ## attached. Never persisted: a restart leaves every session without
      ## one.
    attachGen*: uint64
      ## The attachment generation: how many times a connection has
      ## proved the secret.
    running*: string
      ## The operation kind executing right now, "" when idle.
    lastResults*: seq[EvidenceRecord]
      ## The results of the most recent execution, in operation order.
    lastIntent*: string
      ## Hex id of the most recently captured intent.
    plannedSinceIntent*: bool
      ## Whether a plan was submitted after `lastIntent` was captured.
    desktop*: string
      ## The desktop the session was created from (§"Parties").
    items: Table[string, string]
      ## The captured `context.file` items, by grant: grant text to hex
      ## item id. At most one per grant, fixed once captured.

  EvidenceRecord* = object
    ## One executed operation's result, as the consent surface shows it.
    planId*: Digest32
    index*: int
    kind*: OperationKind
    status*: OpStatus
    detail*: string
    output*: string

  PendingPlan = object
    plan: Plan
    id: Digest32
    approvalRequired: seq[int]

  ApprovalRecord = object
    approvalId: string
    sessionId: string
    intentId: Digest32
    planId: Digest32
    operations: seq[int]
    epoch: uint64
    issuedAt, expiresAt: int64
    mac: array[32, byte]
    consumed: bool

  Host* = ref object
    clock: Clock
    backend*: Backend
    audit*: AuditLog
    bootKey: array[32, byte]
      ## Approval MAC key. Fresh per host start and never persisted, so a
      ## restart voids every approval (§"Crash recovery").
    sessions: Table[string, Session]
    intentsById: Table[string, Intent]
    contextItems: Table[string, ContextItem]
      ## Captured items by hex id. Their bytes are stored beside the state
      ## (`contextDir`), never in it and never in the audit log.
    plans: Table[string, PendingPlan]
    approvals: Table[string, ApprovalRecord]
    workspaces*: Table[string, Workspace]
    workspacesRoot*: string
    counter: int
    statePath: string
      ## Where sessions, workspaces and admissions are persisted ("" for
      ## an in-memory host). Approvals and plans are never persisted: a
      ## restart voids them by construction (§"Crash recovery").
    stateLock: ReproFileLock
      ## `stateLockPath`, held from before the state is read until `close`.
    closed: bool
    admitted: HashSet[string]
      ## Providers a session may be created for. Agent Harbor is admitted
      ## by default; any other provider only after `admitProvider`.
    pump*: Pump
      ## Installed by `transport.startServer`; nil for a host driven
      ## directly, whose backend calls then simply wait.
    executing: Execution
      ## The one plan executing on this host, nil when none is. Execution
      ## is serialised host-wide: a second `execute` refuses `busy`.
    unfinished: Unfinished
      ## Persisted, so that the next host can finish it.

  Connection* = ref object
    ## One accepted socket connection. `channel` is fixed by which socket
    ## accepted it; `sessionId` is set by a successful `attach`.
    channel*: AgentChannel
    families*: set[Family]
    helloDone*: bool
    sessionId*: string
    closer*: proc () {.gcsafe.}
      ## Installed by the transport: closes this connection. The host
      ## calls it when another connection replaces this one as its
      ## session's attachment.
    onEvent*: proc (e: HostEvent) {.gcsafe.}
      ## Installed by the transport on a provider connection: sends one
      ## event. nil for a connection that cannot receive events.
    desktop*: string
      ## The desktop session of a consent peer (`desktop.desktopOfPid`),
      ## set by the transport at accept; "" when unknown. A session records
      ## the desktop of the surface that created it, and a surface reaches
      ## only its own desktop's sessions (§"Parties").

  HostEventKind* = enum
    hePlanDecided = "plan.decided"
    heIntentCaptured = "intent.captured"

  HostEvent* = object
    ## A message the host sends a provider on its own initiative
    ## (§"Messages", events): only to the session's current attachment,
    ## never queued.
    case kind*: HostEventKind
    of hePlanDecided:
      plan*: Digest32
      approved*: bool
      approval*: string ## the approval id when approved
    of heIntentCaptured:
      intent*: Digest32
      text*: string
      context*: seq[ContextEntry]

  PlanReceipt* = object
    planId*: Digest32
    approvalRequired*: seq[int]

  ExecutionReport* = object
    planId*: Digest32
    results*: seq[OpResult]

# ---------------------------------------------------------------------
# Backend defaults.

method resolveOwnership*(b: Backend; target: string): OpResult {.base.} =
  OpResult(status: osFailed, detail: "ownership is not supported")
method createCheckout*(b: Backend; package, root: string): OpResult {.base.} =
  OpResult(status: osFailed, detail: "checkout is not supported")
method reapplyCheckout*(b: Backend; package, root: string;
                        op: Operation): OpResult {.base.} =
  ## Check out `package` as it is NOW and re-apply an earlier change to it
  ## (`op.arg("release")`). A conflict is a completed result that says so:
  ## the workspace is kept, conflict markers and all, for the provider to
  ## resolve.
  OpResult(status: osFailed, detail: "reapply is not supported")
method composeCheckout*(b: Backend; package, root: string;
                        op: Operation): OpResult {.base.} =
  ## Compose the Remixes `op.arg("releases")` names for `package` and lay the
  ## composition out as a workspace (M6). A blocked member or an unresolved
  ## conflict is a FAILED result, so no workspace is created.
  OpResult(status: osFailed, detail: "composition is not supported")
method runBuild*(b: Backend; ws: Workspace; op: Operation): OpResult {.base.} =
  OpResult(status: osFailed, detail: "build is not supported")
method runTest*(b: Backend; ws: Workspace; op: Operation): OpResult {.base.} =
  OpResult(status: osFailed, detail: "test is not supported")
method diff*(b: Backend; ws: Workspace): OpResult {.base.} =
  ## The workspace's change against what was checked out, as a unified
  ## diff in `output`. Only the backend knows the workspace's base.
  OpResult(status: osFailed, detail: "diff is not supported")
method preview*(b: Backend; ws: Workspace; op: Operation): OpResult {.base.} =
  OpResult(status: osFailed, detail: "preview is not supported")
method activeGeneration*(b: Backend): string {.base.} = ""
method generation*(b: Backend; ws: Workspace; op: Operation): OpResult {.base.} =
  ## Stage, activate or roll back. `ws.id` is empty for activate and
  ## rollback, whose target is a generation id.
  OpResult(status: osFailed, detail: "generations are not supported")
method recover*(b: Backend; recovery: string;
                progress: proc (recovery: string)): string {.base.} =
  ## Finish the operation a host that ended left past its commit point,
  ## from what the backend gave to `commit` or `progress`. Returns what
  ## became of it, for the audit log. Raises when it could not be finished:
  ## the next start then tries again, with what `progress` saved last.
  raise newException(OSError, "this backend finishes no operation")
method remix*(b: Backend; ws: Workspace; op: Operation): OpResult {.base.} =
  OpResult(status: osFailed, detail: "remix is not supported")

# ---------------------------------------------------------------------
# Cancellation points, for backends.

proc checkpoint*(b: Backend; waitMs = 10): bool =
  ## Wait up to `waitMs` while letting the host serve other requests, and
  ## say whether the executing plan has been cancelled. A backend calls it
  ## wherever it waits (for a child process, say) and, on true, stops the
  ## operation and raises `OperationCancelled`, discarding partial output.
  let e = b.execution
  if e.isNil or e.pump.isNil:
    sleep(waitMs)
  else:
    e.pump(waitMs)
  not e.isNil and e.cancelledBy.len > 0

proc hasPump*(e: Execution): bool =
  ## Whether `checkpoint` runs the host's own loop while it waits.
  not e.pump.isNil

proc raiseCancelled*(b: Backend) {.noreturn.} =
  raise newException(OperationCancelled,
    if b.execution.isNil: "cancelled" else: b.execution.cancelledBy)

proc commit*(b: Backend; recovery = "") =
  ## Cross the running operation's commit point: the step after which the
  ## operation completes or rolls back but is never abandoned (for
  ## `generation.activate`, the switch of the active generation). Raises
  ## `OperationCancelled` when a cancellation came first, so nothing was
  ## committed; afterwards every cancellation is answered `too-late`.
  ##
  ## `recovery` is what `recover` needs to finish the operation if this host
  ## ends before the backend calls `settled`. It is saved first; when that
  ## fails the operation is refused and nothing was committed.
  let e = b.execution
  if e.isNil:
    return
  if e.cancelledBy.len > 0:
    b.raiseCancelled()
  if recovery.len > 0 and not e.keep.isNil:
    e.keep(recovery, required = true)
  e.committed = true

proc progress*(b: Backend; recovery: string) =
  ## Replace what `commit` saved by what is known now. The operation is
  ## past its commit point and goes on: what cannot be written now is
  ## written with the next change of the state.
  let e = b.execution
  if not e.isNil and not e.keep.isNil:
    e.keep(recovery, required = false)

proc settled*(b: Backend) =
  ## The operation came to its end, completed or taken back: a later host
  ## has nothing to finish.
  b.progress("")

# ---------------------------------------------------------------------
# Construction and helpers.

proc systemClock*(): int64 {.gcsafe, raises: [].} =
  try: getTime().toUnix() except CatchableError: 0

proc randomHex(n: int): string =
  var b = newSeq[byte](n)
  if randomBytes(b) != n:
    raise newException(OSError, "system random source failed")
  for x in b:
    result.add "0123456789abcdef"[int(x shr 4)]
    result.add "0123456789abcdef"[int(x and 0xf)]

const StateVersion = 1'u64
  ## The form of the persisted state. A state without a version has the same
  ## form and is read; a later version refuses to load.

proc encodeState(h: Host): seq[byte] =
  ## The persisted host state, deterministic CBOR.
  var sessions, workspaces, intents, admitted: seq[CborItem]
  for id, s in h.sessions:
    var grants, ints, items: seq[CborItem]
    for g in s.grants: grants.add cText($g)
    for g, item in s.items:
      items.add cMap([tp("grant", cText(g)), tp("item", cText(item))])
    for i in s.intents: ints.add cText(i)
    sessions.add cMap([tp("id", cText(s.id)), tp("provider", cText(s.provider)),
      tp("secret", cDigest(s.secretDigest)), tp("state", cText($s.state)),
      tp("grants", cArray(grants)), tp("epoch", cUInt(s.epoch)),
      tp("intents", cArray(ints)),
      tp("items", cArray(items)),
      tp("desktop", cText(s.desktop)),
      tp("expires", cUInt(uint64(max(s.expiresAt, 0))))])
  for id, w in h.workspaces:
    workspaces.add cMap([tp("id", cText(w.id)), tp("session", cText(w.sessionId)),
      tp("package", cText(w.package)), tp("root", cText(w.root))])
  for hex, i in h.intentsById:
    intents.add cBytes(encodeIntent(i))
  for p in h.admitted:
    admitted.add cText(p)
  encodeDeterministic(cMap([tp("version", cUInt(StateVersion)),
    tp("sessions", cArray(sessions)),
    tp("workspaces", cArray(workspaces)), tp("intents", cArray(intents)),
    tp("admitted", cArray(admitted)), tp("counter", cUInt(uint64(h.counter))),
    tp("unfinished", cMap([tp("session", cText(h.unfinished.sessionId)),
      tp("plan", cText(h.unfinished.planId)),
      tp("kind", cText(h.unfinished.kind)),
      tp("recovery", cText(h.unfinished.recovery))]))]))

proc contextDir(h: Host): string =
  ## Where captured items' bytes are stored, one file per item named by
  ## its id; "" for an in-memory host.
  if h.statePath.len == 0: "" else: h.statePath & ".context"

proc storeContextItem(h: Host; hex: string; item: ContextItem) =
  ## Written (and renamed into place) before the capture is acknowledged.
  let dir = h.contextDir
  if dir.len == 0:
    return
  createDir(dir)
  replaceFileDurably(dir / hex, encodeContextItem(item),
                     tmpPath = dir / (hex & ".tmp"))

proc persist(h: Host) =
  ## Write the state atomically and durably before the change it records is
  ## acknowledged. A failure raises, leaves the state as it was and leaves
  ## no temporary file.
  if h.statePath.len == 0:
    return
  replaceFileDurably(h.statePath, encodeState(h),
                     tmpPath = h.statePath & ".tmp")

proc persistBestEffort(h: Host) =
  ## Persist for an action that only takes authority away: the action has
  ## taken effect in memory and stands even when the state cannot be
  ## written now (a full disk); the next successful `persist` writes it.
  try:
    h.persist()
  except IOError, OSError:
    discard

template persistOrUndo(h: Host; undo: untyped) =
  ## Persist a change that gives authority or takes in content. When the
  ## state cannot be written, `undo` takes the change out of memory and the
  ## request refuses, so a refused request has no effect. `undo` also
  ## records that (`recordUndone`), after the record of the change.
  try:
    h.persist()
  except IOError, OSError:
    undo
    refuse(arOperationFailed, "the host could not save the change")

proc loadState(h: Host): seq[tuple[session, intent, item, grant: string]] =
  ## Restores the state and returns what a session refers to and the host
  ## could not restore. A host reads every state it wrote, so no count of
  ## the state is bounded here.
  # The state is this host's own file and grows with its sessions' history,
  # so the bound of a frame does not apply to it.
  let v = decodeRecord(readFile(h.statePath).toBytes, maxBytes = high(int))
  let version = v.field("version")
  if not version.isNil and asUInt(version, "version") > StateVersion:
    refuse(arMalformed, "the state was written by a later host")
  for e in asArray(v.field("sessions"), "sessions", high(int)):
    var s = Session(id: asText(e.field("id"), "id"),
      provider: asText(e.field("provider"), "provider"),
      secretDigest: asDigest(e.field("secret"), "secret"),
      state: parseEnumStrict[SessionState](asText(e.field("state"), "state"),
                                           arMalformed),
      epoch: asUInt(e.field("epoch"), "epoch"),
      expiresAt: int64(asUInt(e.field("expires"), "expires")))
    for g in asArray(e.field("grants"), "grants", MaxGrantsPerSession):
      s.grants.add parseGrant(asText(g, "grant"))
    for i in asArray(e.field("intents"), "intents", high(int)):
      s.intents.incl asText(i, "intent")
    let desktop = e.field("desktop")
    if not desktop.isNil:
      s.desktop = asText(desktop, "desktop")
    let items = e.field("items")
    if not items.isNil:
      for it in asArray(items, "items", MaxGrantsPerSession):
        let hex = asText(it.field("item"), "item")
        # An item whose stored bytes are gone or do not match is not
        # restored: delivering it refuses, and the host does not re-read
        # the path to make up for it.
        var restored = false
        try:
          let item = decodeContextItem(
            readFile(h.contextDir / hex).toBytes)
          if contextItemId(item).hex == hex and item.sessionId == s.id:
            s.items[asText(it.field("grant"), "grant")] = hex
            h.contextItems[hex] = item
            restored = true
        except AgentRefusal, IOError, OSError:
          discard
        if not restored:
          result.add (s.id, "", hex, asText(it.field("grant"), "grant"))
    h.sessions[s.id] = s
  for e in asArray(v.field("workspaces"), "workspaces", high(int)):
    let w = Workspace(id: asText(e.field("id"), "id"),
      sessionId: asText(e.field("session"), "session"),
      package: asText(e.field("package"), "package"),
      root: asText(e.field("root"), "root"))
    h.workspaces[w.id] = w
  for e in asArray(v.field("intents"), "intents", high(int)):
    # An intent this host cannot read (one an earlier form of the protocol
    # wrote) is not restored; a plan that cites it refuses.
    try:
      let i = decodeIntent(asBytes(e, "intent").toBytes)
      h.intentsById[intentId(i).hex] = i
    except AgentRefusal:
      discard
  for s in h.sessions.values:
    var known: OrderedSet[string]
    for hex in s.intents:
      if h.intentsById.hasKey(hex):
        known.incl hex
      else:
        result.add (s.id, hex, "", "")
    s.intents = known
  for p in asArray(v.field("admitted"), "admitted", high(int)):
    h.admitted.incl asText(p, "provider")
  h.counter = int(asUInt(v.field("counter"), "counter"))
  let u = v.field("unfinished")
  if not u.isNil:
    h.unfinished = Unfinished(
      sessionId: asText(u.field("session"), "session"),
      planId: asText(u.field("plan"), "plan"),
      kind: asText(u.field("kind"), "kind"),
      recovery: asText(u.field("recovery"), "recovery"))

proc dropContextItems(h: Host; s: Session; only = "") =
  ## Forget a session's captured items (all, or the one of grant `only`)
  ## once nothing may receive them: the session ended or the grant was
  ## revoked. Best effort on disk, like every withdrawal.
  var gone: seq[string]
  for g, hex in s.items:
    if only.len == 0 or g == only:
      gone.add g
  for g in gone:
    let hex = s.items[g]
    s.items.del g
    h.contextItems.del hex
    if h.contextDir.len > 0:
      try: removeFile(h.contextDir / hex)
      except OSError: discard

proc replayRevocations(h: Host) =
  ## A revocation takes effect even when the state cannot be saved, so the
  ## state may be older than one the log holds. Grants are fixed at a
  ## session's creation, so applying a revocation again changes nothing.
  for r in h.audit.records:
    if r.family != "session" or r.decision != "revoke" or
        not h.sessions.hasKey(r.sessionId):
      continue
    let s = h.sessions[r.sessionId]
    if r.kind == "revoke" and s.state != ssClosed:
      s.state = ssRevoked
    elif r.kind == "revoke-grant":
      s.grants.keepItIf($it != r.grant)

proc keepUnfinished(h: Host; u: Unfinished; required: bool) =
  ## Save `u` durably. When that fails and it is `required`, refuse and
  ## leave what was saved before.
  if not required:
    h.unfinished = u
    h.persistBestEffort()
    return
  let before = h.unfinished
  h.unfinished = u
  try:
    h.persist()
  except IOError, OSError:
    h.unfinished = before
    refuse(arOperationFailed, "the host could not save the operation")

proc finishUnfinished(h: Host) =
  ## Finish what the previous host left past its commit point (§"Crash
  ## recovery"). Runs before the host serves anyone.
  let u = h.unfinished
  if u.recovery.len == 0:
    return
  var became = "failed"
  try:
    became = h.backend.recover(u.recovery, proc (recovery: string) =
      h.unfinished.recovery = recovery
      h.persistBestEffort())
    h.unfinished = Unfinished()
  except CatchableError as e:
    became.add ": " & e.msg # kept: the next start tries again
  discard h.audit.appendWithdrawal(AuditRecord(time: h.clock(),
    sessionId: u.sessionId,
    provider: (if h.sessions.hasKey(u.sessionId):
                 h.sessions[u.sessionId].provider else: ""),
    family: "generation", kind: u.kind, decision: "recover",
    reason: became, planId: u.planId))

proc stateLockPath*(statePath: string): string = statePath & ".lock"
  ## The lock the host over `statePath` holds (spec §"Crash recovery").

proc close*(h: Host) =
  ## The host's end: another may start over its state. A closed host refuses
  ## every request that is audited and writes neither its state nor its
  ## audit log. Stop its server first (`transport.stop`). While a plan
  ## executes this raises IOError and changes nothing: cancel the plan and
  ## wait for its end. A process that ends without `close` gives the state
  ## free as well.
  if not h.executing.isNil:
    raise newException(IOError, "plan " & h.executing.planIdHex &
      " is executing")
  h.closed = true
  releaseExclusiveFileLock(h.stateLock)

proc newHost*(backend: Backend; workspacesRoot: string; auditPath = "";
              clock: Clock = systemClock; statePath = ""): Host =
  ## A host. `workspacesRoot` is created and resolved to its symlink-free
  ## absolute form, which `paths` requires. With `statePath`, sessions,
  ## workspaces and admissions persist, and a host started over an existing
  ## state resumes it the way §"Crash recovery" requires: every live session
  ## comes back SUSPENDED with its epoch advanced, so it must be re-attached
  ## with its secret, and every approval of the previous run is void (the
  ## boot key that MACed them is gone). An activation that the previous host
  ## left past its commit point is finished first, which can take as long as
  ## its health checks; so `backend` is given ready to use.
  ##
  ## One host per state: it holds `stateLockPath` until `close`. While
  ## another holds it, this raises OSError and has read and changed nothing.
  var lock: ReproFileLock
  if statePath.len > 0:
    let held =
      try: tryAcquireExclusiveFileLock(stateLockPath(statePath), lock)
      except IOError as e: raise newException(OSError, e.msg)
    if not held:
      raise newException(OSError, "another integration host runs over " &
        statePath & " (it holds " & stateLockPath(statePath) & ")")
  var started = false
  defer:
    if not started: releaseExclusiveFileLock(lock)
  createDir(workspacesRoot)
  result = Host(clock: clock, backend: backend,
                audit: newAuditLog(auditPath),
                workspacesRoot: expandFilename(workspacesRoot),
                statePath: statePath, stateLock: lock,
                admitted: toHashSet([DefaultProvider]))
  if randomBytes(result.bootKey) != result.bootKey.len:
    raise newException(OSError, "system random source failed")
  if statePath.len > 0 and fileExists(statePath):
    let missing = result.loadState()
    result.replayRevocations()
    for s in result.sessions.values:
      # What a session may no longer receive is not kept for it.
      let live = s.state in {ssActive, ssSuspended} and clock() < s.expiresAt
      for grant in toSeq(s.items.keys):
        if not live or s.grants.allIt($it != grant):
          result.dropContextItems(s, only = grant)
    for lost in missing:
      let s = result.sessions[lost.session]
      if lost.item.len > 0 and (s.state notin {ssActive, ssSuspended} or
          clock() >= s.expiresAt or s.grants.allIt($it != lost.grant)):
        continue # dropped on purpose, when the session or the grant ended
      discard result.audit.appendWithdrawal(AuditRecord(time: clock(),
        sessionId: s.id, provider: s.provider,
        family: "session", kind: "restart", decision: "not-restored",
        intentId: lost.intent, grant: lost.grant, resultDigest: lost.item))
    for id, s in result.sessions:
      if s.state == ssActive:
        s.state = ssSuspended
        inc s.epoch
        # Crash recovery's records may use the audit reserve.
        discard result.audit.appendWithdrawal(AuditRecord(time: clock(),
          sessionId: id, provider: s.provider, family: "session",
          kind: "restart", decision: "recover"))
    result.finishUnfinished()
    # A record that is still owed exists only in memory. Until it is
    # written, the state keeps naming what could not be restored.
    if not result.audit.owes:
      result.persistBestEffort()
  started = true

proc newConnection*(channel: AgentChannel): Connection =
  Connection(channel: channel)

proc secretDigestOf(secret: string): Digest32 =
  id("reproos.agent.session-secret.v1", secret.toBytes)

proc ctEqual(a, b: openArray[byte]): bool =
  ## Constant-time comparison, so MAC and secret checks leak no prefix.
  if a.len != b.len:
    return false
  var acc = 0'u8
  for i in 0 ..< a.len:
    acc = acc or (a[i] xor b[i])
  acc == 0

proc record(h: Host; conn: Connection; family, kind, decision: string;
            reason = ""; plan = ""; intent = ""; approval = "";
            grant = ""; resultDigest = ""): uint64 =
  let sid = if conn.isNil: "" else: conn.sessionId
  let provider =
    if sid.len > 0 and h.sessions.hasKey(sid): h.sessions[sid].provider
    else: ""
  h.audit.append(AuditRecord(time: h.clock(), sessionId: sid,
    provider: provider, family: family, kind: kind, decision: decision,
    reason: reason, planId: plan, intentId: intent, approvalId: approval,
    grant: grant, resultDigest: resultDigest))

proc recordWithdrawal(h: Host; conn: Connection; family, kind,
                      decision: string; reason = ""; plan = "";
                      grant = "") =
  ## Record an action that only takes authority away (§"Audit"): it is
  ## written when it can be, owed when it cannot, and never holds the
  ## action back.
  let sid = if conn.isNil: "" else: conn.sessionId
  let provider =
    if sid.len > 0 and h.sessions.hasKey(sid): h.sessions[sid].provider
    else: ""
  discard h.audit.appendWithdrawal(AuditRecord(time: h.clock(),
    sessionId: sid, provider: provider, family: family, kind: kind,
    decision: decision, reason: reason, planId: plan, grant: grant))

template forSession(conn: Connection; sid: string; body: untyped) =
  ## Run `body`, which records what the consent surface did to session
  ## `sid`: its connection is attached to none, and a record names one.
  let attachedTo = conn.sessionId
  conn.sessionId = sid
  try:
    body
  finally:
    conn.sessionId = attachedTo

proc recordUndone(h: Host; conn: Connection; sessionId, family, kind: string;
                  intent = ""; grant = "") =
  ## Record that a change the log already holds was taken back, because the
  ## host could not save it.
  let provider =
    if h.sessions.hasKey(sessionId): h.sessions[sessionId].provider else: ""
  discard h.audit.appendWithdrawal(AuditRecord(time: h.clock(),
    sessionId: sessionId, provider: provider, family: family, kind: kind,
    decision: "undone", reason: "not saved", intentId: intent, grant: grant))

template audited(h: Host; conn: Connection; family, kind: string;
                 body: untyped): untyped =
  ## Run `body`; a refusal it raises is recorded before it propagates, so
  ## every refused request is in the audit log (I-AGT-6). A refusal the log
  ## cannot take (it is down to its reserve, or owes a withdrawal) is still
  ## answered. A closed host refuses without a record: the log may be the
  ## next host's by now.
  if h.closed: refuse(arOperationFailed, "the host is closed")
  try:
    body
  except AgentRefusal as e:
    try:
      discard h.record(conn, family, kind, "refused", reason = $e.reason)
    except AgentRefusal, IOError, OSError:
      discard
    raise

proc requireChannel(conn: Connection; ch: AgentChannel; what: string) =
  if conn.channel != ch:
    refuse(arWrongChannel, what & " is only accepted on the " & $ch &
      " channel")

proc expireIfDue(h: Host; s: Session) =
  ## At its expiry a session closes from any non-terminal state.
  if s.state in {ssActive, ssSuspended} and h.clock() >= s.expiresAt:
    s.state = ssClosed
    inc s.epoch
    s.attachment = nil
    h.dropContextItems(s)

proc requireLive(h: Host; sid: string): Session =
  if not h.sessions.hasKey(sid):
    refuse(arSessionUnknown, "no session " & sid)
  result = h.sessions[sid]
  let wasOpen = result.state in {ssActive, ssSuspended}
  h.expireIfDue(result)
  if wasOpen and result.state == ssClosed:
    refuse(arSessionNotLive, "session " & sid & " expired")
  if result.state != ssActive:
    refuse(arSessionNotLive, "session " & sid & " is " & $result.state)

proc attachedSession(h: Host; conn: Connection): Session =
  conn.requireChannel(chProvider, "a provider request")
  if conn.sessionId.len == 0:
    refuse(arNotAttached, "the connection is not attached to a session")
  h.requireLive(conn.sessionId)

proc holds(s: Session; g: Grant): bool = g in s.grants

proc ofOtherDesktop(conn: Connection; s: Session): bool =
  ## Whether a consent connection names a session another desktop created:
  ## to that surface such a session does not exist (§"Parties").
  conn.channel == chConsent and s.desktop != conn.desktop

proc requireOwnDesktop(h: Host; conn: Connection; sid: string) =
  ## Refuse, as an unknown session, one of another desktop.
  if h.sessions.hasKey(sid) and conn.ofOtherDesktop(h.sessions[sid]):
    refuse(arSessionUnknown, "no session " & sid)

proc requireOwnDesktopPlan(h: Host; conn: Connection; planIdHex, sid: string) =
  ## Refuse, as an unknown plan, a plan of another desktop's session.
  if h.sessions.hasKey(sid) and conn.ofOtherDesktop(h.sessions[sid]):
    refuse(arPlanUnknown, planIdHex)

proc emit(h: Host; sessionId: string; e: HostEvent) =
  ## Send `e` to the session's current attachment, if any. Events are not
  ## queued: a session that resumes submits its plans again.
  if not h.sessions.hasKey(sessionId):
    return
  let a = h.sessions[sessionId].attachment
  if a.isNil or a.onEvent.isNil:
    return
  try:
    a.onEvent(e)
  except CatchableError:
    discard # a broken attachment is the transport's to notice

proc bumpEpoch(h: Host; s: Session) =
  ## Any change to a session's authority voids its outstanding approvals
  ## (§"Revocation").
  inc s.epoch

# ---------------------------------------------------------------------
# Hello.

proc hello*(h: Host; conn: Connection; protocol: uint64;
            families: set[Family]): set[Family] =
  ## Negotiate: the served families are the intersection of what the peer
  ## announces and what this host implements (all of v1).
  h.audited(conn, "hello", "hello"):
    if protocol != ProtocolVersion:
      refuse(arUnsupportedProtocol, "protocol " & $protocol)
    conn.families = families
    conn.helloDone = true
    try:
      discard h.record(conn, "hello", "hello", "allowed")
    except AgentRefusal, IOError, OSError:
      discard # negotiation has no effect, so the log does not gate it
    families

# ---------------------------------------------------------------------
# Consent channel.

proc admitProvider*(h: Host; conn: Connection; provider: string;
                    conformanceEvidence: Digest32) =
  ## Admit an alternative provider (M7: "only after permission, audit,
  ## cancellation, generation, and Remix conformance"). The consent surface
  ## calls this with the digest of the provider's PASSING conformance report
  ## (`conformance.admitAfterConformance` is the only caller that checks the
  ## verdict); the digest is in the audit log, so every admission names the
  ## evidence it rests on.
  h.audited(conn, "session", "admit"):
    conn.requireChannel(chConsent, "provider admission")
    if not isIdentifier(provider):
      refuse(arMalformed, "provider name " & provider.escape)
    discard h.record(conn, "session", "admit", "admit", grant = provider,
                     resultDigest = conformanceEvidence.hex)
    let known = provider in h.admitted
    h.admitted.incl provider
    h.persistOrUndo:
      h.recordUndone(conn, "", "session", "admit", grant = provider)
      if not known: h.admitted.excl provider

proc isAdmitted*(h: Host; provider: string): bool = provider in h.admitted

proc createSession*(h: Host; conn: Connection; provider: string;
                    grants: seq[Grant];
                    lifetimeSeconds = 8 * 3600'i64): tuple[id, secret: string] =
  ## The user accepted a provider's grant request on the consent surface.
  ## Approval-only grants cannot be held (they are conferred per plan) and
  ## refuse the whole request.
  h.audited(conn, "session", "create"):
    conn.requireChannel(chConsent, "session creation")
    if provider notin h.admitted:
      refuse(arProviderNotAdmitted, provider & " has not passed conformance")
    if grants.len > MaxGrantsPerSession:
      refuse(arBoundsExceeded, "too many grants")
    var live = 0
    for s in h.sessions.values:
      if s.state in {ssActive, ssSuspended}:
        inc live
    if live >= MaxSessionsPerUser:
      refuse(arTooManySessions, "at most " & $MaxSessionsPerUser)
    for g in grants:
      validateGrant(g)
      if isApprovalOnly(g):
        refuse(arApprovalOnlyGrant, $g & " is conferred per plan only")
    inc h.counter
    let sid = "s" & $h.counter & "-" & randomHex(8)
    let secret = randomHex(32)
    h.sessions[sid] = Session(id: sid, provider: provider,
      secretDigest: secretDigestOf(secret), state: ssActive,
      grants: sortedUnique(grants), expiresAt: h.clock() + lifetimeSeconds,
      desktop: conn.desktop)
    var logged = false
    try:
      conn.forSession(sid):
        for g in sortedUnique(grants):
          discard h.record(conn, "session", "create", "grant", grant = $g)
          logged = true
        discard h.record(conn, "session", "create", "allowed")
    except AgentRefusal, IOError, OSError:
      # A session the log does not hold was never created.
      if logged:
        h.recordUndone(conn, sid, "session", "create")
      h.sessions.del sid
      raise
    h.persistOrUndo:
      h.recordUndone(conn, sid, "session", "create")
      h.sessions.del sid
    (sid, secret)

proc captureIntent*(h: Host; conn: Connection; sessionId, text: string;
                    contextItems: seq[ContextEntry] = @[]): Intent =
  ## The consent surface captured the user's request. Context entries must
  ## name grants the session holds, and the item captured under a
  ## `context.file` grant exactly: an intent cannot smuggle context, and
  ## its identity binds the contents the user selected.
  h.audited(conn, "intent", "capture"):
    conn.requireChannel(chConsent, "intent capture")
    h.requireOwnDesktop(conn, sessionId)
    if text.len > MaxIntentTextBytes:
      refuse(arBoundsExceeded, "intent text")
    let s = h.requireLive(sessionId)
    if contextItems.len > MaxGrantsPerSession:
      refuse(arBoundsExceeded, "too many context entries")
    for e in contextItems:
      validateGrant(e.grant)
      if not s.holds(e.grant):
        refuse(arCapabilityNotHeld, "context item " & $e.grant)
      if e.hasItem:
        let hex = s.items.getOrDefault($e.grant)
        if hex.len == 0:
          refuse(arUnknownTarget, "the file of " & $e.grant &
            " was not captured when the user selected it")
        if e.item.hex != hex or e.digest != h.contextItems[hex].digest:
          refuse(arUnknownTarget, "not the item captured under " & $e.grant)
      elif e != ContextEntry(grant: e.grant):
        refuse(arMalformed, "no item is captured under " & $e.grant)
    let intent = Intent(sessionId: sessionId, text: text,
                        contextItems: sortedEntries(contextItems),
                        capturedAt: h.clock())
    let iid = intentId(intent).hex
    # Recorded first: an intent the log cannot take is refused, and must
    # not reach the provider when it next attaches.
    conn.forSession(sessionId):
      discard h.record(conn, "intent", "capture", "allowed", intent = iid)
    let (known, last, planned) = (iid in s.intents, s.lastIntent,
                                  s.plannedSinceIntent)
    s.intents.incl iid
    s.lastIntent = iid
    s.plannedSinceIntent = false
    h.intentsById[iid] = intent
    h.persistOrUndo:
      h.recordUndone(conn, sessionId, "intent", "capture", intent = iid)
      s.lastIntent = last
      s.plannedSinceIntent = planned
      if not known:
        s.intents.excl iid
        h.intentsById.del iid
    h.emit(sessionId, HostEvent(kind: heIntentCaptured,
                                intent: intentId(intent), text: text,
                                context: intent.contextItems))
    intent

proc canonicalContextPath(path: string): string =
  ## The path with every symlink resolved; refuses when it names nothing.
  if not path.isAbsolute:
    refuse(arBadScope, "a context file is named by an absolute path")
  try:
    expandFilename(path)
  except OSError:
    refuse(arUnknownTarget, "no file at " & path)

proc captureContextFile*(h: Host; conn: Connection; sessionId, path: string;
                         bytes: openArray[byte]): ContextItem =
  ## The user selected the file at `path` and the consent surface read
  ## `bytes` from it (§"Path safety"). The host canonicalises the path and
  ## compares it with the session's `context.file` grants, each likewise
  ## canonicalised, exactly and never by prefix. The bytes become the
  ## grant's one immutable item; a second capture under the same grant
  ## refuses, so nothing can make the host take the path's later contents.
  h.audited(conn, "context", "capture"):
    conn.requireChannel(chConsent, "context capture")
    h.requireOwnDesktop(conn, sessionId)
    let s = h.requireLive(sessionId)
    if bytes.len > MaxContextItemBytes:
      refuse(arBoundsExceeded, "a context file of " & $bytes.len & " bytes")
    let canon = canonicalContextPath(path)
    var grant: Grant
    var found = false
    for g in s.grants:
      if g.kind != ckContextFile: continue
      let gc =
        try: expandFilename(g.scope)
        except OSError: g.scope
      if gc == canon or g.scope == canon:
        grant = g
        found = true
        break
    if not found:
      refuse(arCapabilityNotHeld, "no context.file grant for " & canon)
    if s.items.hasKey($grant):
      refuse(arImmutableTarget, "the file of " & $grant &
        " was already captured")
    let item = ContextItem(sessionId: sessionId, grant: grant,
                           digest: id(ContextBytesContext, bytes),
                           capturedAt: h.clock(), bytes: @bytes)
    let hex = contextItemId(item).hex
    conn.forSession(sessionId):
      discard h.record(conn, "context", "capture", "allowed", grant = $grant,
                       resultDigest = item.digest.hex)
    s.items[$grant] = hex
    h.contextItems[hex] = item
    try:
      h.storeContextItem(hex, item)
      h.persist()
    except IOError, OSError:
      h.recordUndone(conn, sessionId, "context", "capture", grant = $grant)
      h.dropContextItems(s, only = $grant)
      refuse(arOperationFailed, "the host could not save the change")
    item

proc contextItemOf*(h: Host; sessionId: string; grant: Grant): string =
  ## The hex id of the item captured under `grant`, "" when none was.
  if h.sessions.hasKey(sessionId):
    result = h.sessions[sessionId].items.getOrDefault($grant)

proc contextEntryOf*(i: ContextItem): ContextEntry =
  ## The reference by which an intent cites a captured item.
  ContextEntry(grant: i.grant, item: contextItemId(i), digest: i.digest)

proc itemForFetch(h: Host; conn: Connection; sessionId,
                  itemIdHex: string): ContextItem =
  let s = h.attachedSession(conn)
  if sessionId != s.id:
    refuse(arNotAttached, "the connection is not attached to " & sessionId)
  if not h.contextItems.hasKey(itemIdHex) or
      h.contextItems[itemIdHex].sessionId != s.id or
      not s.holds(h.contextItems[itemIdHex].grant):
    refuse(arUnknownTarget, "no context item " & itemIdHex)
  result = h.contextItems[itemIdHex]
  discard h.record(conn, "context", "fetch", "allowed",
                   grant = $result.grant, resultDigest = result.digest.hex)

proc fetchContextItem*(h: Host; conn: Connection; sessionId,
                       itemIdHex: string): ContextItem =
  ## Hand the attached provider one captured item, by id. Every delivery
  ## is audited; a resumed session receives the same item again. An item
  ## that does not exist, one of another session and one whose grant was
  ## revoked are the same refusal, so an id tells a provider nothing about
  ## other sessions.
  h.audited(conn, "context", "fetch"):
    h.itemForFetch(conn, sessionId, itemIdHex)

proc fetchContextItem*(h: Host; conn: Connection;
                       request: CborItem): ContextItem =
  ## The same, from a `context.fetch` request. Its fields are read here, so
  ## a malformed request is in the audit log like every other refused fetch.
  h.audited(conn, "context", "fetch"):
    h.itemForFetch(conn, asText(request.field("session"), "session"),
                   asDigest(request.field("item"), "item").hex)

proc showEvidence*(h: Host; conn: Connection; sessionId,
                   resultIdHex: string): EvidenceRecord =
  ## What the consent surface shows for one piece of a plan's evidence:
  ## the before/after preview, a test run, a diff, an ownership record.
  h.audited(conn, "evidence", "show"):
    conn.requireChannel(chConsent, "evidence display")
    h.requireOwnDesktop(conn, sessionId)
    if not h.sessions.hasKey(sessionId):
      refuse(arSessionUnknown, sessionId)
    let s = h.sessions[sessionId]
    if not s.evidence.hasKey(resultIdHex):
      refuse(arEvidenceUnknown, resultIdHex)
    s.evidence[resultIdHex]

proc captureFeedback*(h: Host; conn: Connection; sessionId,
                      planIdHex, text: string): Intent =
  ## The user's response to a previewed or rejected plan, captured as a
  ## new intent the provider refines against. Feedback never approves
  ## anything: it is an intent, and an intent executes nothing.
  h.audited(conn, "intent", "feedback"):
    let intent = h.captureIntent(conn, sessionId, text)
    conn.forSession(sessionId):
      discard h.record(conn, "intent", "feedback", "feedback",
                       plan = planIdHex, intent = intentId(intent).hex)
    intent

proc cancelRunning(h: Host; conn: Connection; sessionId, why: string;
                   uses: Grant = Grant(); onlyIfUses = false) =
  ## Cancel the executing plan of `sessionId` (if it has one and it has not
  ## passed its commit point), audited before the cancellation can take
  ## effect. With `onlyIfUses`, only when the running operation needs
  ## `uses`.
  let e = h.executing
  if e.isNil or e.sessionId != sessionId or e.committed or
      e.cancelledBy.len > 0:
    return
  if onlyIfUses and uses notin requiredGrants(e.op, e.package):
    return
  let saved = conn.sessionId
  conn.sessionId = sessionId
  h.recordWithdrawal(conn, "plan", "cancel", "cancel", reason = why,
                     plan = e.planIdHex)
  conn.sessionId = saved
  e.cancelledBy = why

proc revokeGrant*(h: Host; conn: Connection; sessionId: string; g: Grant) =
  h.audited(conn, "session", "revoke-grant"):
    conn.requireChannel(chConsent, "revocation")
    h.requireOwnDesktop(conn, sessionId)
    if not h.sessions.hasKey(sessionId):
      refuse(arSessionUnknown, sessionId)
    let s = h.sessions[sessionId]
    conn.forSession(sessionId):
      h.recordWithdrawal(conn, "session", "revoke-grant", "revoke",
                         grant = $g)
    let i = s.grants.find(g)
    if i >= 0:
      s.grants.delete(i)
    h.dropContextItems(s, only = $g)
    h.bumpEpoch(s)
    h.cancelRunning(conn, sessionId, "revocation of " & $g, g,
                    onlyIfUses = true)
    h.persistBestEffort()

proc revokeSession*(h: Host; conn: Connection; sessionId: string) =
  h.audited(conn, "session", "revoke"):
    conn.requireChannel(chConsent, "revocation")
    h.requireOwnDesktop(conn, sessionId)
    if not h.sessions.hasKey(sessionId):
      refuse(arSessionUnknown, sessionId)
    let s = h.sessions[sessionId]
    conn.forSession(sessionId):
      h.recordWithdrawal(conn, "session", "revoke", "revoke")
    if s.state != ssClosed:
      s.state = ssRevoked
    h.dropContextItems(s)
    h.bumpEpoch(s)
    h.cancelRunning(conn, sessionId, "revocation of the session")
    h.persistBestEffort()

# ---------------------------------------------------------------------
# Plan checking.

proc packageOfTarget(h: Host; s: Session; op: Operation): string =
  ## For a workspace-targeting operation, the package of that workspace,
  ## refusing a workspace of another session (`immutable-target`) or one
  ## that does not exist (`unknown-target`).
  if not usesWorkspaceTarget(op.kind):
    return ""
  if not h.workspaces.hasKey(op.target):
    refuse(arUnknownTarget, "no workspace " & op.target)
  let ws = h.workspaces[op.target]
  if ws.sessionId != s.id:
    refuse(arImmutableTarget, "workspace " & op.target &
      " belongs to another session")
  ws.package

proc checkPlan(h: Host; conn: Connection; s: Session;
               plan: Plan): seq[int] =
  ## §"Plan" checks 1-6, in order; returns the indices of the operations
  ## that need an approval.
  if plan.sessionId != s.id:
    refuse(arIntentNotInSession, "plan names session " & plan.sessionId)
  if plan.operations.len == 0 or plan.operations.len > MaxOperationsPerPlan:
    refuse(arBoundsExceeded, "a plan has 1.." & $MaxOperationsPerPlan &
      " operations")
  if plan.intentId.hex notin s.intents:
    refuse(arIntentNotInSession, "intent " & plan.intentId.hex)
  for e in plan.evidence:
    # Evidence the user is shown must be what this host produced for this
    # session, not a digest the provider made up.
    if not s.evidence.hasKey(e.hex):
      refuse(arEvidenceUnknown, "evidence " & e.hex &
        " is not a result of this session")
  for op in plan.operations:
    if familyOf(op.kind) notin conn.families:
      refuse(arUnsupportedFamily, $familyOf(op.kind) & " was not negotiated")
  for op in plan.operations:
    if usesPathArg(op.kind):
      let p = op.arg("path")
      if not (op.kind == okSourceList and p == ".") and
          not isCanonicalRelPath(p):
        refuse(arPathEscape, "operation path " & p.escape)
    if op.kind == okSourceWrite and op.arg("content").len > MaxSourceWriteBytes:
      refuse(arBoundsExceeded, "source write larger than 1 MiB")
    checkRemixArgs(op)
  let declared = sortedUnique(plan.declaredCapabilities)
  for g in declared:
    validateGrant(g)
  var needsApproval: seq[int]
  for i, op in plan.operations:
    let pkg = h.packageOfTarget(s, op)
    for g in requiredGrants(op, pkg):
      if g notin declared:
        refuse(arCapabilityNotDeclared, $g & " for operation " & $i)
      if isApprovalOnly(g):
        if i notin needsApproval:
          needsApproval.add i
      elif not s.holds(g):
        refuse(arCapabilityNotHeld, $g & " for operation " & $i)
  for g in declared:
    if not isApprovalOnly(g) and not s.holds(g):
      refuse(arCapabilityNotHeld, "declared " & $g)
  for op in plan.operations:
    if op.kind in {okGenerationStage, okGenerationActivate,
                   okGenerationRollback} and
        plan.baseGeneration != h.backend.activeGeneration():
      refuse(arApprovalStaleBase, "plan is based on " & plan.baseGeneration &
        ", active is " & h.backend.activeGeneration())
  needsApproval

proc attach*(h: Host; conn: Connection; sessionId, secret: string) =
  ## Bind a provider connection to a session. The secret is the one the
  ## consent surface handed the provider at session creation; a
  ## connection can be attached once. A session has at most one
  ## attachment (§"Session states"): a connection that proves the secret
  ## while another is attached replaces it, with the effects of a
  ## suspension followed by a resume, and the older connection is closed.
  h.audited(conn, "session", "attach"):
    conn.requireChannel(chProvider, "attach")
    if not conn.helloDone:
      refuse(arMalformed, "hello first")
    if conn.sessionId.len > 0:
      refuse(arMalformed, "already attached")
    if not h.sessions.hasKey(sessionId):
      refuse(arSessionUnknown, sessionId)
    let s = h.sessions[sessionId]
    if not ctEqual(secretDigestOf(secret), s.secretDigest):
      refuse(arSessionSecretMismatch, sessionId)
    if s.state in {ssActive, ssSuspended} and h.clock() >= s.expiresAt:
      h.expireIfDue(s)
      h.persistBestEffort()
      refuse(arSessionNotLive, "session " & sessionId & " expired")
    let old = s.attachment
    if not old.isNil and old != conn and s.state == ssActive:
      # The suspension half of a replacement: recorded before it takes
      # effect, it voids the session's approvals and cancels its running
      # operation exactly as the loss of the connection would.
      conn.sessionId = sessionId
      h.recordWithdrawal(conn, "session", "attach", "replace",
                         reason = "attachment " & $s.attachGen)
      s.state = ssSuspended
      h.bumpEpoch(s)
      h.cancelRunning(conn, s.id, "the replacement of the provider's connection")
      conn.sessionId = ""
    if not old.isNil and old != conn:
      s.attachment = nil
      old.sessionId = ""
      if not old.closer.isNil:
        old.closer()
    template detachAgain() =
      # As if the connection had been lost at once: a live session waits for
      # another attachment, and this connection may try again.
      if s.state == ssActive:
        conn.sessionId = sessionId
        h.recordWithdrawal(conn, "session", "attach", "suspend",
                           reason = "the attachment did not complete")
        s.state = ssSuspended
        h.bumpEpoch(s)
      s.attachment = nil
      conn.sessionId = ""
    try:
      if s.state == ssSuspended:
        # Active only once that is recorded: a refused attempt must not
        # cost a second record, which may use the audit reserve.
        conn.sessionId = sessionId
        discard h.record(conn, "session", "attach", "recover")
        s.state = ssActive
      discard h.requireLive(sessionId)
      conn.sessionId = sessionId
      inc s.attachGen
      s.attachment = conn
      discard h.record(conn, "session", "attach", "allowed",
                       reason = "attachment " & $s.attachGen)
      h.persist()
    except AgentRefusal:
      detachAgain()
      raise
    except IOError, OSError:
      detachAgain()
      refuse(arOperationFailed, "the host could not save the change")

proc attachedIntents*(h: Host; conn: Connection): seq[Intent] =
  ## What a provider that just attached learns of its session: the intents,
  ## in capture order, without the oldest when the list would exceed
  ## `MaxAttachIntentsBytes`.
  if not h.sessions.hasKey(conn.sessionId):
    return
  var room = MaxAttachIntentsBytes - 5 # the list's own header
  for hex in h.sessions[conn.sessionId].intents:
    result.add h.intentsById[hex]
  var first = result.len
  while first > 0:
    room -= encodeDeterministic(encodeIntentEntry(result[first - 1])).len
    if room < 0:
      break
    dec first
  result = result[first .. ^1]

proc submitPlan*(h: Host; conn: Connection; plan: Plan): PlanReceipt =
  h.audited(conn, "plan", "submit"):
    let s = h.attachedSession(conn)
    let needs = h.checkPlan(conn, s, plan)
    let pid = planId(plan)
    h.plans[pid.hex] = PendingPlan(plan: plan, id: pid,
                                   approvalRequired: needs)
    s.plannedSinceIntent = true
    discard h.record(conn, "plan", "submit", "allowed", plan = pid.hex,
                     intent = plan.intentId.hex)
    PlanReceipt(planId: pid, approvalRequired: needs)

proc showPlan*(h: Host; conn: Connection; planIdHex: string): Plan =
  ## What the consent surface shows: the plan exactly as the host holds
  ## it, so the user approves the bytes that will run.
  h.audited(conn, "plan", "show"):
    conn.requireChannel(chConsent, "plan display")
    if not h.plans.hasKey(planIdHex):
      refuse(arPlanUnknown, planIdHex)
    h.requireOwnDesktopPlan(conn, planIdHex, h.plans[planIdHex].plan.sessionId)
    h.plans[planIdHex].plan

iterator pendingPlansNeedingApproval*(h: Host; sessionId: string):
    tuple[planIdHex: string; plan: Plan] =
  ## The submitted plans of `sessionId` that wait for the user's approval,
  ## for the consent surface to present.
  for pid, p in h.plans:
    if p.plan.sessionId == sessionId and p.approvalRequired.len > 0:
      yield (pid, p.plan)

# ---------------------------------------------------------------------
# Approvals (consent channel).

proc approvalMac(h: Host; a: ApprovalRecord): array[32, byte] =
  let body = approvalBody(a.approvalId, a.sessionId, a.intentId, a.planId,
                          a.operations, a.epoch, a.issuedAt, a.expiresAt)
  let digest = id(ApprovalContext, body)
  sha256.hmac(h.bootKey, digest).data

proc approvePlan*(h: Host; conn: Connection; planIdHex: string;
                  lifetimeSeconds = DefaultApprovalLifetimeSeconds): string =
  ## The user accepted the plan on the consent surface. Returns the
  ## approval handle the provider names when it executes the plan.
  h.audited(conn, "approval", "approve"):
    conn.requireChannel(chConsent, "approval")
    if not h.plans.hasKey(planIdHex):
      refuse(arPlanUnknown, planIdHex)
    h.requireOwnDesktopPlan(conn, planIdHex, h.plans[planIdHex].plan.sessionId)
    let p = h.plans[planIdHex]
    let s = h.requireLive(p.plan.sessionId)
    let now = h.clock()
    var a = ApprovalRecord(approvalId: "a-" & randomHex(16),
      sessionId: s.id, intentId: p.plan.intentId, planId: p.id,
      operations: p.approvalRequired, epoch: s.epoch, issuedAt: now,
      expiresAt: min(now + lifetimeSeconds, s.expiresAt))
    a.mac = h.approvalMac(a)
    conn.forSession(s.id):
      discard h.record(conn, "approval", "approve", "approve",
                       plan = planIdHex, intent = p.plan.intentId.hex,
                       approval = a.approvalId)
    h.approvals[a.approvalId] = a
    h.emit(s.id, HostEvent(kind: hePlanDecided, plan: p.id, approved: true,
                           approval: a.approvalId))
    a.approvalId

proc rejectPlan*(h: Host; conn: Connection; planIdHex: string) =
  h.audited(conn, "approval", "reject"):
    conn.requireChannel(chConsent, "rejection")
    if not h.plans.hasKey(planIdHex):
      refuse(arPlanUnknown, planIdHex)
    h.requireOwnDesktopPlan(conn, planIdHex, h.plans[planIdHex].plan.sessionId)
    let sid = h.plans[planIdHex].plan.sessionId
    let pid = h.plans[planIdHex].id
    h.plans.del(planIdHex)
    let saved = conn.sessionId
    conn.sessionId = sid
    h.recordWithdrawal(conn, "approval", "reject", "reject", plan = planIdHex)
    conn.sessionId = saved
    h.emit(sid, HostEvent(kind: hePlanDecided, plan: pid, approved: false))

proc checkApproval(h: Host; s: Session; p: PendingPlan;
                   approvalId: string): string =
  ## Every validity condition of §"Approval", in the spec's order; returns
  ## the approval id to consume.
  if approvalId.len == 0:
    refuse(arApprovalRequired, "operations " & $p.approvalRequired)
  if not h.approvals.hasKey(approvalId):
    refuse(arApprovalUnknown, approvalId)
  let a = h.approvals[approvalId]
  if not ctEqual(h.approvalMac(a), a.mac):
    refuse(arApprovalUnknown, "MAC does not verify")
  if a.sessionId != s.id:
    refuse(arApprovalWrongSession, approvalId)
  if a.planId != p.id or planId(p.plan) != a.planId:
    refuse(arApprovalPlanMismatch, approvalId)
  if a.intentId != p.plan.intentId:
    refuse(arApprovalIntentMismatch, approvalId)
  if h.clock() >= a.expiresAt:
    refuse(arApprovalExpired, approvalId)
  if a.consumed:
    refuse(arApprovalConsumed, approvalId)
  if a.epoch != s.epoch:
    refuse(arApprovalStaleEpoch, approvalId)
  approvalId

# ---------------------------------------------------------------------
# Execution.

proc workspaceOf(h: Host; op: Operation): Workspace =
  if usesWorkspaceTarget(op.kind): h.workspaces[op.target] else: Workspace()

proc runOne(h: Host; s: Session; op: Operation): OpResult =
  case op.kind
  of okOwnershipResolve:
    result = h.backend.resolveOwnership(op.target)
  of okCheckoutCreate, okCheckoutReapply, okRemixCompose:
    inc h.counter
    let wid = "w" & $h.counter & "-" & randomHex(6)
    let root = h.workspacesRoot / wid
    createDir(root)
    result =
      case op.kind
      of okCheckoutCreate: h.backend.createCheckout(op.target, root)
      of okCheckoutReapply: h.backend.reapplyCheckout(op.target, root, op)
      else: h.backend.composeCheckout(op.target, root, op)
    if result.status == osCompleted:
      h.workspaces[wid] = Workspace(id: wid, sessionId: s.id,
                                    package: op.target, root: root)
      result.detail = wid
      result.workspace = wid
    else:
      removeDir(root)
  of okSourceRead:
    let ws = h.workspaces[op.target]
    result = OpResult(status: osCompleted,
                      output: readBeneath(ws.root, op.arg("path")))
  of okSourceWrite:
    let ws = h.workspaces[op.target]
    writeBeneath(ws.root, op.arg("path"), op.arg("content"))
    result = OpResult(status: osCompleted)
  of okSourceList:
    let ws = h.workspaces[op.target]
    var names = ""
    for n in listBeneath(ws.root, op.arg("path")):
      names.add n & "\n"
    result = OpResult(status: osCompleted, output: names)
  of okSourceDiff:
    result = h.backend.diff(h.workspaceOf(op))
  of okBuildRun:
    result = h.backend.runBuild(h.workspaceOf(op), op)
  of okTestRun:
    result = h.backend.runTest(h.workspaceOf(op), op)
  of okPreviewStart, okPreviewStop:
    result = h.backend.preview(h.workspaceOf(op), op)
  of okGenerationStage, okGenerationActivate, okGenerationRollback:
    result = h.backend.generation(h.workspaceOf(op), op)
  of okRemixCapture, okRemixExport, okRemixSubmit:
    result = h.backend.remix(h.workspaceOf(op), op)

proc execute*(h: Host; conn: Connection; planIdHex: string;
              approvalId = ""): ExecutionReport =
  ## Execute a submitted plan. The plan is re-checked against the
  ## session's CURRENT grants (a revocation since submission refuses), an
  ## approval is validated and consumed when the plan needs one, and
  ## operations run in order, stopping at the first failure (§"Partial
  ## results").
  h.audited(conn, "plan", "execute"):
    let s = h.attachedSession(conn)
    if not h.executing.isNil:
      refuse(arBusy, "plan " & h.executing.planIdHex & " is executing")
    if not h.plans.hasKey(planIdHex):
      refuse(arPlanUnknown, planIdHex)
    let p = h.plans[planIdHex]
    if p.plan.sessionId != s.id:
      refuse(arPlanUnknown, planIdHex & " is not a plan of this session")
    let needs = h.checkPlan(conn, s, p.plan)
    var consumed = ""
    if needs.len > 0 or approvalId.len > 0:
      consumed = h.checkApproval(s, p, approvalId)
      h.approvals[consumed].consumed = true
      discard h.record(conn, "approval", "consume", "consume",
                       plan = planIdHex, approval = consumed)
    h.plans.del(planIdHex)
    result.planId = p.id
    s.lastResults = @[]
    let ex = Execution(planIdHex: planIdHex, sessionId: s.id, pump: h.pump)
    if h.statePath.len > 0:
      ex.earlier = h.unfinished.recovery
      ex.keep = proc (recovery: string; required: bool) {.gcsafe.} =
        h.keepUnfinished(
          if recovery.len == 0: Unfinished()
          else: Unfinished(sessionId: ex.sessionId, planId: ex.planIdHex,
                           kind: $ex.op.kind, recovery: recovery), required)
    h.executing = ex
    h.backend.execution = ex
    defer:
      ex.keep = nil
      h.executing = nil
      h.backend.execution = nil
    var failed = false
    for i, op in p.plan.operations:
      # A cancellation, a revocation or a disconnection while an earlier
      # operation ran stops the plan here.
      if failed or ex.cancelledBy.len > 0 or s.state != ssActive:
        result.results.add OpResult(status: osNotRun)
        continue
      try:
        discard h.record(conn, $familyOf(op.kind), $op.kind, "allowed",
                         plan = planIdHex, approval = consumed)
      except AgentRefusal:
        # The log cannot take the decision (it owes a withdrawal, or is
        # down to its reserve), so the operation does not start.
        failed = true
        result.results.add OpResult(status: osNotRun)
        continue
      var r: OpResult
      s.running = $op.kind
      ex.op = op
      ex.package = h.packageOfTarget(s, op)
      ex.committed = false
      try:
        r = h.runOne(s, op)
      except OperationCancelled as e:
        r = OpResult(status: osFailed,
                     detail: $arCancelled & ": by " & e.msg)
      except AgentRefusal as e:
        r = OpResult(status: osFailed, detail: $e.reason & ": " & e.msg)
      except OSError, IOError:
        r = OpResult(status: osFailed, detail: getCurrentExceptionMsg())
      s.running = ""
      r.resultId = resultIdOf(p.id, i, op.kind, r.status, r.detail, r.output)
      s.evidence[r.resultId.hex] = EvidenceRecord(planId: p.id, index: i,
        kind: op.kind, status: r.status, detail: r.detail, output: r.output)
      s.lastResults.add s.evidence[r.resultId.hex]
      # What an operation did has happened: its record, like a
      # withdrawal's, is owed when the log cannot take it, never lost and
      # never a reason to drop the report.
      discard h.audit.appendWithdrawal(AuditRecord(time: h.clock(),
        sessionId: s.id, provider: s.provider, family: $familyOf(op.kind),
        kind: $op.kind, decision: "result", reason: $r.status,
        planId: planIdHex, resultDigest: r.resultId.hex))
      if r.status != osCompleted:
        failed = true
      result.results.add r
    h.persistBestEffort() # workspaces the plan created

proc cancel*(h: Host; conn: Connection; planIdHex: string): string =
  ## §"Cancellation": a provider cancels a plan of its own session, the
  ## consent surface any plan. A plan that is executing is cancelled: the
  ## running operation stops at its next checkpoint and the rest of the
  ## plan does not run; the answer is "cancelling". A submitted plan that
  ## has not started is withdrawn, so no approval can execute it; the
  ## answer is "withdrawn". A running operation past its commit point
  ## refuses `too-late` (the user rolls back instead).
  h.audited(conn, "plan", "cancel"):
    let e = h.executing
    let running = not e.isNil and e.planIdHex == planIdHex
    let sid =
      if running: e.sessionId
      elif h.plans.hasKey(planIdHex): h.plans[planIdHex].plan.sessionId
      else: refuse(arPlanUnknown, planIdHex)
    h.requireOwnDesktopPlan(conn, planIdHex, sid)
    let by =
      if conn.channel == chConsent: "the user"
      else:
        if h.attachedSession(conn).id != sid:
          refuse(arPlanUnknown, planIdHex & " is not a plan of this session")
        "the provider"
    if running and e.cancelledBy.len > 0:
      return "cancelling"
    if running and e.committed:
      refuse(arTooLate, $e.op.kind & " passed its commit point; " &
        (if e.op.kind == okRemixSubmit: "what was sent cannot be taken back"
         else: "roll back instead"))
    let saved = conn.sessionId
    conn.sessionId = sid
    h.recordWithdrawal(conn, "plan", "cancel", "cancel", reason = by,
                       plan = planIdHex)
    conn.sessionId = saved
    if running:
      e.cancelledBy = by
      "cancelling"
    else:
      h.plans.del(planIdHex)
      "withdrawn"

proc executingPlan*(h: Host): string =
  ## The hex id of the plan executing now, "" when none is.
  if h.executing.isNil: "" else: h.executing.planIdHex

proc sessionsOf*(h: Host; conn: Connection): seq[string] =
  ## The sessions a consent surface shows: those created from its own
  ## desktop, sorted by id.
  conn.requireChannel(chConsent, "the session list")
  for id, s in h.sessions:
    if not conn.ofOtherDesktop(s):
      result.add id
  result.sort()

proc cancellable*(h: Host; sessionId: string): bool =
  ## Whether `sessionId` has a running operation a cancellation can still
  ## stop.
  let e = h.executing
  not e.isNil and e.sessionId == sessionId and not e.committed and
    e.cancelledBy.len == 0

# ---------------------------------------------------------------------
# Lifecycle.

proc disconnect*(h: Host; conn: Connection) =
  ## The provider's connection closed (cleanly or by a crash). Its session
  ## is suspended, its approvals voided until it re-attaches, and its
  ## running operation cancelled.
  ## Only the loss of the session's CURRENT attachment suspends it; a
  ## connection that was replaced is already detached and changes nothing.
  if conn.channel != chProvider or conn.sessionId.len == 0:
    return
  if h.sessions.hasKey(conn.sessionId) and not h.closed:
    let s = h.sessions[conn.sessionId]
    if s.attachment == conn:
      s.attachment = nil
    if s.state == ssActive:
      h.recordWithdrawal(conn, "session", "disconnect", "suspend")
      s.state = ssSuspended
      h.bumpEpoch(s)
      h.cancelRunning(conn, s.id, "the provider's disconnection")
      h.persistBestEffort()
  conn.sessionId = ""

proc owesAudit*(h: Host): bool = h.audit.owes
  ## Whether a withdrawal took effect that the audit log does not hold yet;
  ## while it does, the host serves no request that has an effect.

proc session*(h: Host; sessionId: string): Session =
  ## Read access for the consent surface's view (`surface`).
  if not h.sessions.hasKey(sessionId):
    refuse(arSessionUnknown, sessionId)
  h.sessions[sessionId]

proc sessionState*(h: Host; sessionId: string): SessionState =
  if not h.sessions.hasKey(sessionId):
    refuse(arSessionUnknown, sessionId)
  h.sessions[sessionId].state

proc sessionGrants*(h: Host; sessionId: string): seq[Grant] =
  if not h.sessions.hasKey(sessionId):
    refuse(arSessionUnknown, sessionId)
  h.sessions[sessionId].grants
