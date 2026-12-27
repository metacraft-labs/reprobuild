import std/[json, options, os, strutils, tables, times]
when defined(posix):
  # ``finishSignal`` decodes the raw wait status the process backend keeps
  # but does not interpret on its deadline branch. See the note there.
  import std/posix
from repro_core/paths import extendedPath
import repro_core/command_stats_key
when defined(posix):
  from repro_core/owned_directory import namespaceMapsOwnerAway,
    OverflowUidFile, UidMapFile

# Windows: the sibling runquota repository now ships a Windows port
# (named-pipe transport + Job-Object-based process spawning), so the real
# runquota_* libraries link cleanly on every platform we target.
import runquota_client
export runquota_client.RunQuotaLease
import runquota_codec
import runquota_core
import runquota_core/image_digest
import runquota_core/measurement
from runquota_core/cpu_profile import MaxAfterLeases
export MaxAfterLeases
import runquota_ipc except connectDefault
import runquota_process
import runquota_protocol
import runquota_client/pressure_text
import repro_runquota/build_pressure
import repro_runquota/action_memory_cap
import repro_runquota/store_status
import repro_runquota/bridge_width
import repro_runquota/session_unavailable
import repro_runquota/attribution
export attribution

export action_memory_cap
export bridge_width
# The helper's command line is declared in repro's description; only its
# spellings are read here, at compile time (no parser is linked).
from repro_cli_support/cli_description import reproLongFlags

export build_pressure

const
  RunQuotaBypassFlag* = "--no-runquota"
    ## The command-line spelling of the RunQuota full bypass, as the build
    ## parser declares it (``noRunquota`` in ``cli_description``). Every
    ## diagnostic that names the bypass takes it from here, so the remedy it
    ## prints is a flag ``repro build`` accepts.
  RunQuotaUnresponsiveRemedy* =
    "Retry the build, restart runquotad (`runquota daemon restart`), or " &
    "rerun with the unsafe single-process fallback `" & RunQuotaBypassFlag &
    "` (or `REPROBUILD_NO_RUNQUOTA=1` on a command that has no such flag)."
    ## The remedy both wedged-daemon diagnostics print: the grant wait in
    ## ``awaitGrantLoop`` and the build engine's inline lease path.

type
  ReproRunQuotaError* = object of CatchableError
    launchedInputs*: seq[int]
      ## Set by ``offerWithRunQuotaBatch`` only: the indices of the batch's
      ## requests whose command had been launched when the batch failed. The
      ## rollback cancelled and reaped them, but they started; every other
      ## request of the batch failed before a process of it existed. Empty
      ## everywhere else.
  ReproRunQuotaDeadlockError* = object of ReproRunQuotaError
  ReproRunQuotaRolledBackLaunchError* = object of ReproRunQuotaError
    ## Starting a granted command failed AFTER its process was launched
    ## (the daemon refused ``markRunning``), and the child was cancelled and
    ## reaped before the error was raised. Every other failure to start a
    ## granted command happens before any process exists; this type is what
    ## lets a caller report the two differently.

  ReproRunQuotaSession* = ref object
    client: RunQuotaClient
    session: RunQuotaSession
    nextCandidateId: uint64
    active*: bool
    memoryCap*: ReproMemoryCapPolicy
      ## What this session's launches do about the grant's memory cap,
      ## resolved once by the build that opened it
      ## (`currentReproMemoryCapPolicy`). The zero value is inactive: a
      ## session nobody gave a policy applies no cap.
    attribution*: ReproRunAttribution
      ## What this session's run is attributed to (`gitAttribution`): stated
      ## when it registered, and the repository each finished execution's
      ## task belongs to (`finishCompleted`'s ``taskName``).
    parent: Option[ParentLeaseRef]
      ## The lease this build runs under (`RUNQUOTA_PARENT_LEASE` in the
      ## engine's own environment), when the daemon grants sub-leases: every
      ## lease this session asks for is then a SUB-LEASE of it, never a host
      ## lease (``offerDecisions``). Cleared when the daemon says the parent
      ## cannot be used (`invalid argument`): the session falls back to host
      ## leases, since there is no parent to wait behind.

  ReproResourceRequest* = object
    label*: string
    commandStatsId*: string
    cpuMilli*: uint32
    memoryBytes*: uint64
    namedPool*: string
    namedPoolUnits*: uint32
    namedPoolCapacity*: uint32
      ## The capacity the build declares for ``namedPool`` (its
      ## ``buildPool(name, capacity)``), sent to the daemon as a pool
      ## declaration before the lease is requested. Zero declares nothing.
      ## The daemon admits against it only where its host file and flags
      ## leave the pool unsized (``declareRunQuotaPools``).
    interactive*: bool
      ## Somebody is waiting at a prompt for this lease: a dev-env activation
      ## (``repro exec``/``shell``/``run``) compiling the recipe it needs before
      ## it can start the user's command. Offered at RunQuota's
      ## ``priorityInteractive`` so that, when capacity frees up, it is granted
      ## ahead of queued build work instead of behind it. It does not preempt
      ## anything already running.
    cpuMinMilli*: uint32
    cpuPreferredMilli*: uint32
      ## A CPU RANGE instead of the single ``cpuMilli`` (negotiated widths):
      ## RunQuota grants the widest width in ``cpuMinMilli ..
      ## cpuPreferredMilli`` that is free, and the request waits while not
      ## even the minimum is. Zero ``cpuPreferredMilli`` (the default) asks
      ## for exactly ``cpuMilli``; a zero minimum with a preferred width means
      ## one slot. A daemon too old to grant ranges is asked for the
      ## preferred width, capped to its budget (``runquota_client``).
    stateDependentPeak*: bool
      ## The command's peak memory depends on state it does not name (an
      ## incremental tool's kept output: cargo's target directory), so the
      ## daemon is asked never to cap it from the command's history
      ## (``runquota_client.withStateDependentPeak``). A daemon too old to
      ## read it is not sent it and caps as it always did.
    expectedMemoryBytes*: uint64
      ## The peak memory the caller EXPECTS, sent apart from the reservation
      ## ``memoryBytes`` (``runquota_client.withExpectedMemory``). The daemon
      ## then admits the lease at the larger of the two and does not consult
      ## the figure it learned for ``commandStatsId``. Zero states nothing. A
      ## daemon too old to read it is not sent it. A daemon whose budget can
      ## never hold it refuses the lease, and the lease is then asked for
      ## again without it (``withoutExpectedMemory``).

  ReproCommandSpec* = object
    argv*: seq[string]
    cwd*: string
    env*: seq[string]
    stdoutLimit*: int
    stderrLimit*: int
    isolatedEnv*: bool
      ## The child's environment is EXACTLY ``env``: nothing is inherited
      ## from this process. Off (the zero value), ``env`` is layered over the
      ## inherited environment, which can replace a variable but never remove
      ## one. The build engine sets it for actions launched with an
      ## allowlisted environment (``BuildEngineConfig.hermeticEnv``) and for an
      ## action that declares its whole environment
      ## (``BuildAction.isolateHostEnvironment``). Carried through the helper's
      ## argv as ``--isolated-env``.
    unsetEnv*: seq[string]
      ## Names removed from the inherited environment before ``env`` is
      ## layered over it, so the child does not have them at all. A layer
      ## can only replace a variable; this is how the build engine keeps the
      ## source roots it seeded for its own compiles out of an action
      ## (``repro_build_engine.withheldSourceRootNames``) instead of handing
      ## it an empty value, which `getEnv(name, default)` reads as set.
      ## Ignored when ``isolatedEnv`` is on. Carried through the helper's
      ## argv as ``--unset-env``.
    widthFlag*: string
      ## How the command takes a parallelism width, for a child that does not
      ## take jobserver tokens: ``--test-threads`` (Rust's libtest, nextest),
      ## ``-j``, ``--workers`` (Playwright), or any other flag. The GRANTED
      ## width, in whole slots, is passed with it when the lease is granted
      ## (``applyGrantedWidth``), and exported as ``RUNQUOTA_RUN_WIDTH``.
      ## A flag ending in ``=`` or ``:`` takes the width joined to it
      ## (``--parallelBuild:``); any other takes it as the next argument.
      ## Empty: the command line is left alone.

  ReproRunQuotaExecution* = object
    leaseId*: uint64
    exitCode*: int
    exited*: bool
    signaled*: bool
    signal*: int
    stdout*: string
    stderr*: string
    stdoutBytes*: uint64
    stderrBytes*: uint64
    elapsedMillis*: uint64
    expectedUncontendedMillis*: uint64
      ## The daemon's learned expected uncontended duration of this command
      ## at its granted width, from the finish's acknowledgement; 0 when it
      ## knew none or was not asked (the ``pressure-reports`` measurement
      ## is off). What build-wait pressure measures a run's slowdown by.
    peakResidentMemoryBytes*: uint64
    processCount*: uint32
    backendName*: string
    leaseFinishedSent*: bool
    leaseReleased*: bool
    memoryCapGrant*: GrantMemoryCap
      ## The memory cap the lease was granted with.
    memoryCapBlock*: FinishMemoryCap
      ## The memory-cap block sent with the finish (`present` false when the
      ## launch applied no cap).
    memoryCapExceeded*: bool
      ## The tree was killed by its memory cap: the finish was
      ## `lfCapExceeded`. The action failed for the cap, not for its own
      ## exit status.
    memoryCapNote*: string
      ## "memory cap not enforced: <why>" when a cap applied and the
      ## platform did not put it in place, else "".
    memoryCapReport*: string
      ## The breach report, where the launcher knew the action's name (the
      ## RunQuota helper); the inline path leaves it to the engine, which
      ## does (`actionMemoryCapReport`).

  ReproRunQuotaRunningProcess* = object
    lease: RunQuotaLease
    child: LaunchedProcess
    memoryCap: ActionMemoryCap
      ## The memory cap this launch applied (inactive when none).
    active*: bool
    completed*: bool
    execution*: ReproRunQuotaExecution
    afterKnown: bool
    afterLeases: seq[uint64]
      ## The leases of the actions this one waited for, declared by the
      ## engine (`declareAfter`) and sent with the finish for sizing replay.
    attribution: ReproRunAttribution
      ## The session's, copied at launch: the repository the execution's
      ## task is declared in when it finishes.

  ReproRunQuotaUpgradeRequired* = object of ReproRunQuotaError
    ## This process runs under a parent lease (`RUNQUOTA_PARENT_LEASE`) and
    ## its daemon predates sub-leases. The build stops here rather than take
    ## host leases, which would wait behind the reservation its own ancestor
    ## holds. Never a reason to fall back to running without RunQuota: the
    ## daemon is there, it is only too old.

  ReproDirectRunningProcess* = object
    ## A directly launched command that uses RunQuota's argv-preserving,
    ## output-draining process backend without acquiring a daemon lease.
    ## Reprobuild uses this for its explicitly unsafe RunQuota bypass, and
    ## for the actions of a build that joined a jobserver bridge, whose width
    ## is the bridge's tokens.
    child: LaunchedProcess
    active*: bool
    completed*: bool
    execution*: ReproRunQuotaExecution
    report: ReproActionReport
      ## The action's reporting-only sub-lease inside a bridge
      ## (``attachReport``); inactive otherwise.

  ReproBridgeReporter* = ref object
    ## Reports the actions of a build that joined a jobserver bridge. The
    ## engine has no statistics key of its own, so each action is recorded
    ## as a REPORTING-ONLY sub-lease of the bridge's lease
    ## (`RUNQUOTA_BRIDGE_LEASE`) under its own command stats id, the way the
    ## rustc wrapper reports each unit: one thousandth of a slot and no
    ## memory of its own, taken out of the bridge's lease, so nothing reaches
    ## the host ledger, and finished with the action's totals so its learned
    ## estimates keep growing. Reporting never decides whether or how an
    ## action runs: with no bridge lease, no daemon, a daemon that predates
    ## sub-leases, or any failure, the actions run unreported. A ref, because
    ## each report's lease points at the session held here.
    client: RunQuotaClient
    session: RunQuotaSession
    bridge: ParentLeaseRef
    active: bool

  ReproActionReport* = object
    ## One action's reporting-only sub-lease (``beginReport``).
    lease: RunQuotaLease
    reporter: ReproBridgeReporter
    active: bool

  ReproRunQuotaQueuedProcess* = object
    candidateId*: uint64
    lease: RunQuotaLease
    command: ReproCommandSpec
    request: ReproResourceRequest
      ## What was asked for, so the request can be offered again
      ## (`reofferRefusedQueued`).
    subLease*: bool
      ## Whether the queued lease is a sub-lease of the session's parent.
    active*: bool
    reason*: string
      ## The daemon's stated reason for queueing the candidate (its queue
      ## diagnostic), e.g. "waiting for resource budget: candidate does not fit
      ## current CPU, memory, IO, or pool budget". Carried so the scheduler can
      ## say WHAT it is waiting on; it used to be dropped on the floor here,
      ## which is how a queued ``repro exec`` became a silent hang.

  ReproRunQuotaGrant* = object
    candidateId*: uint64
    queued*: bool
    active*: bool
    diagnostic*: string
    invalidArgument: bool
      ## The decision's code is `invalid argument`. For a sub-lease that
      ## says its PARENT cannot be used (ended, unknown, another owner's),
      ## not that the request can never fit (`reofferRefusedQueued`).
    lease: RunQuotaLease

  ReproRunQuotaOfferKind* = enum
    rqokStarted
    rqokQueued

  ReproRunQuotaOffer* = object
    kind*: ReproRunQuotaOfferKind
    running*: ReproRunQuotaRunningProcess
    queued*: ReproRunQuotaQueuedProcess

proc effectiveCpu(request: ReproResourceRequest): uint32 =
  if request.cpuMilli == 0'u32: 1000'u32 else: request.cpuMilli

proc widthRange(request: ReproResourceRequest): tuple[min, pref: uint32] =
  ## The range asked for, or (0, 0) for a single value.
  if request.cpuPreferredMilli == 0'u32:
    return (0'u32, 0'u32)
  let minimum = if request.cpuMinMilli == 0'u32: 1000'u32
    else: request.cpuMinMilli
  (minimum, max(minimum, request.cpuPreferredMilli))

proc runQuotaStatsKey*(request: ReproResourceRequest): string =
  ## The command stats key RunQuota records ``request`` under: its
  ## ``commandStatsId`` bounded by ``boundedCommandStatsKey``.
  ##
  ## Every key reprobuild hands RunQuota goes through here, whoever chose
  ## it. When a recipe declares no ``commandStatsId`` the action's id is the
  ## key, and an id is a dotted path of any length; a recipe's own key is
  ## not checked either. RunQuota's protocol cuts a key past 64 bytes
  ## without an error, so without this bound two actions whose keys share
  ## their first 64 bytes would pool one history: durations, peak memory
  ## and the learned lease size. Bounding here, rather than where each key
  ## is chosen, covers every default and every recipe alike. The
  ## ``commandStatsId`` field itself is left as written, because the action
  ## cache's compatibility key is derived from it.
  boundedCommandStatsKey(request.commandStatsId)

proc effectiveMemory(request: ReproResourceRequest): uint64 =
  if request.memoryBytes == 0'u64: 128'u64 * 1024'u64 * 1024'u64
  else: request.memoryBytes

# Windows: now that the runquota Windows port is live, these helpers compile
# unconditionally; the daemon and host backend take care of the platform
# differences underneath the public API.
proc toRunQuotaRequest*(request: ReproResourceRequest): ResourceRequest =
  let cpu = request.effectiveCpu()
  var resources = resourceVector(milliCpu(cpu), bytes(request.effectiveMemory()))
  if request.namedPool.len > 0 and request.namedPoolUnits > 0'u32:
    resources = resources.withNamedPool(request.namedPool, request.namedPoolUnits)
  result = ResourceRequest(
    label: request.label,
    commandStatsId: request.runQuotaStatsKey(),
    resources: resources,
    deadline: noDeadline(),
    priority: (if request.interactive: priorityInteractive else: priorityNormal),
    metadata: metadataNone())
  let range = request.widthRange()
  if range.pref > 0'u32:
    # Not resizable: the width reaches the child once, as a flag.
    result = result.withWidthRange(milliCpu(range.min), milliCpu(range.pref))
  if request.stateDependentPeak:
    # The client library drops it for a daemon that predates it.
    result = result.withStateDependentPeak()
  if request.expectedMemoryBytes > 0'u64:
    # Dropped for a daemon that predates it, too.
    result = result.withExpectedMemory(request.expectedMemoryBytes)

proc withoutExpectedMemory(request: ReproResourceRequest):
    ReproResourceRequest =
  ## The request a denial is answered with. An expected peak is not capped at
  ## the host's budget, so on a small host it can turn a request that fits
  ## into one that never can; the reservation alone decides then, as it did
  ## before the peak was stated.
  result = request
  result.expectedMemoryBytes = 0'u64

proc diagnosticText(diagnostic: Diagnostic): string =
  if diagnostic.detail.len > 0:
    diagnostic.message & ": " & diagnostic.detail
  else:
    diagnostic.message

const
  # Denial backoff per docs/runquota-policy.md: a denied lease MUST NOT
  # break the build.  On every denial reprobuild waits and re-offers the
  # same candidate; the wait grows on successive denials of the same
  # candidate so a stuck build neither overloads the daemon nor wastes
  # CPU.  ``denialBackoffMaxMs`` is the cap; ``denialBackoffStartMs`` is
  # the first wait after a fresh candidate's initial denial.
  denialBackoffStartMs = 100
  denialBackoffMaxMs = 5000
  denialDeadlockTimeoutMsDefault = 30_000

proc nextDenialBackoff(backoffMs: int): int =
  if backoffMs <= 0: denialBackoffStartMs
  else: min(backoffMs * 2, denialBackoffMaxMs)

const
  # Grant-wait observability + liveness (Interactive-UX-And-Progress.md
  # Principle 1 "a silent multi-second hang is a defect" and Principle 2
  # "every failure teaches the remedy"; Build-Engine-And-Scheduler.md
  # "RunQuota Discovery": an unresponsive RunQuota MUST fail with a
  # diagnostic, not hang).
  #
  # The crucial distinction the grant-wait draws is **liveness vs
  # silence**, NOT "decision vs no-decision".  The real daemon protocol
  # (runquota_daemon ``rqGrantNext`` handler) answers every GrantNext
  # round-trip with a ``LeaseDecisionBatch`` whose ``decisions`` are
  # *empty* while the candidate is still legitimately queued — it does
  # NOT send any intermediate "queued"/"denied" decision during normal
  # queueing.  So an empty batch is LIVENESS, not silence: a candidate
  # may sit behind a long-running predecessor (realistic for the pinned
  # llvm-project / mold / wild LTO builds) for far longer than any
  # deadline while the daemon answers every poll promptly.  The
  # unresponsive deadline must therefore measure *transport silence*
  # (the daemon is answering NOTHING at all), never queue time.
  #
  # ``grantHeartbeatMsDefault`` — how often, while a candidate is
  # legitimately queued and the daemon is still answering, we emit a
  # progress line so the wait is never silent.  This NEVER fails a wait.
  #
  # ``grantUnresponsiveMsDefault`` — the bounded deadline applied ONLY to
  # daemon *unresponsiveness*: the wall-clock time we may go with no proof
  # of life at all before we conclude the daemon is wedged/mid-restart and
  # raise an actionable ``ReproRunQuotaError``.  ANY proof the daemon is
  # alive — a received GrantNext response (even an empty batch), a granted
  # or denied decision, or a successful ``daemonStatus`` liveness probe —
  # resets the clock.  Only genuine silence (the daemon answers neither
  # the grant stream nor a status probe) accrues toward it.  The default
  # is deliberately generous so heavy legitimate queueing under load is
  # never mistaken for a wedged daemon.
  #
  # ``grantBoundedReadMsDefault`` — the small per-attempt read window for
  # the grant stream.  Short enough that liveness is rechecked frequently
  # (a queued-but-alive daemon's empty batch is observed within a couple
  # of seconds) without busy-spinning.
  grantHeartbeatMsDefault = 5_000
  grantUnresponsiveMsDefault = 600_000  # 10 minutes of total silence.
  grantBoundedReadMsDefault = 1_500
  runQuotaQueueAnnounceAfterMs* = 1_000
    ## How long a scheduler must be fully blocked at RunQuota before it says
    ## so. Long enough that ordinary momentary queueing stays quiet, short
    ## enough that nobody wonders whether the tool is working.

proc envIntMs(name: string; fallback: int): int =
  ## Read a millisecond override from ``name``.  Empty/invalid/<=0 values
  ## fall back to ``fallback`` so a malformed env var can never silently
  ## disable the heartbeat or shrink the deadline to zero.
  let raw = getEnv(name, "")
  if raw.len == 0:
    return fallback
  try:
    let parsed = parseInt(raw.strip())
    if parsed > 0: parsed else: fallback
  except ValueError:
    fallback

proc denialDeadlockTimeoutMs*(): int =
  envIntMs("REPRO_RUNQUOTA_DENIAL_TIMEOUT", denialDeadlockTimeoutMsDefault)

proc grantHeartbeatMs*(): int =
  envIntMs("REPRO_RUNQUOTA_GRANT_HEARTBEAT", grantHeartbeatMsDefault)

proc grantUnresponsiveMs*(): int =
  envIntMs("REPRO_RUNQUOTA_GRANT_TIMEOUT", grantUnresponsiveMsDefault)

proc grantBoundedReadMs*(): int =
  envIntMs("REPRO_RUNQUOTA_GRANT_READ_TIMEOUT", grantBoundedReadMsDefault)

proc reportGrantHeartbeat*(label, statsId: string; waitedMs: int) =
  ## Emit a ``runquota.waiting`` progress line so a legitimately-queued
  ## candidate is never a silent hang (Interactive-UX Principle 1).  This
  ## is informational only — it does not change the wait's outcome.
  let id = if statsId.len > 0: statsId else: label
  try:
    stderr.writeLine "runquota.waiting " & id &
      " still waiting for a RunQuota grant waitedMs=" & $waitedMs
    # Flushed, not merely written. The whole point of this line is that a
    # queued candidate is "never a silent hang" — and stderr is block-
    # buffered whenever it is a pipe or a file rather than a console, which
    # is every CI log, every `2>&1 | tee`, and every agent harness. Without
    # the flush the heartbeats sit in a 4 KiB buffer and a build that is
    # legitimately queued behind an exhausted pool looks exactly like a
    # wedged one; if the wait is then killed, the buffer is discarded and
    # the evidence never existed.
    flushFile(stderr)
  except IOError, OSError:
    discard

type
  GrantPollOutcome* = enum
    ## Result of one bounded tick of the grant-await loop.  These mirror
    ## the REAL daemon protocol, not an idealised one:
    ##
    ## * ``gpoAliveQueued`` — the daemon answered the outstanding GrantNext
    ##   within the bounded read window with a batch that did NOT grant the
    ##   candidate (in practice an *empty* batch — the daemon sends no
    ##   intermediate "queued" decision).  This is the legitimately-queued
    ##   case AND proof the daemon is alive: it RESETS the unresponsive
    ##   clock and keeps waiting.
    ## * ``gpoGranted`` — the candidate's lease was granted.
    ## * ``gpoDenied`` — the candidate was denied; the caller re-offers
    ##   with backoff (a denial MUST NOT break the build).
    ## * ``gpoNoFrame`` — no complete frame arrived within the bounded read
    ##   window.  This is AMBIGUOUS on its own (a merely-slow daemon vs a
    ##   wedged one); the loop runs a liveness probe to disambiguate before
    ##   deciding whether it counts as silence.
    gpoAliveQueued
    gpoGranted
    gpoDenied
    gpoNoFrame

  GrantPollResult* = object
    outcome*: GrantPollOutcome
    lease*: RunQuotaLease       ## valid when ``outcome == gpoGranted``.
    diagnostic*: string         ## denial text when ``outcome == gpoDenied``.

  LivenessOutcome* = enum
    ## Result of a liveness probe run after a ``gpoNoFrame`` tick.
    livAlive       ## the daemon answered the probe — it is alive.
    livSilent      ## the probe got no answer within its window (silence).

  GrantAwaitResult* = object
    granted*: bool
    lease*: RunQuotaLease
    denialMessage*: string

proc awaitGrantLoop*(
    candidateId: uint64;
    label, statsId: string;
    poll: proc(): GrantPollResult {.closure.};
    liveness: proc(): LivenessOutcome {.closure.};
    heartbeatMs, unresponsiveMs: int;
    nowMs: proc(): int {.closure.};
    napMs: proc(ms: int) {.closure.};
    heartbeat: proc(label, statsId: string; waitedMs: int) {.closure.}):
    GrantAwaitResult =
  ## Testable core of the queued-grant wait.  Distinguishes a daemon that
  ## is *alive but legitimately queueing the candidate* from one that is
  ## *transport-silent*.  The deadline measures SILENCE, never queue time:
  ##
  ## * ``gpoGranted`` ends the wait with success; ``gpoDenied`` ends it so
  ##   the caller re-offers with backoff.  A poll that *raises* (dead/closed
  ##   connection, protocol error) propagates immediately.
  ## * ``gpoAliveQueued`` — the daemon answered the GrantNext round-trip but
  ##   the candidate is still queued (an empty decision batch on the real
  ##   daemon).  A received frame is PROOF OF LIFE: it RESETS the
  ##   unresponsive clock.  We keep waiting indefinitely, emitting a
  ##   heartbeat every ``heartbeatMs`` so it is never silent.  This is the
  ##   regression the previous implementation got wrong — it treated this
  ##   case as accruing toward the deadline and so spuriously failed any
  ##   candidate queued behind a long-running predecessor.
  ## * ``gpoNoFrame`` — the bounded read saw no frame.  We do NOT
  ##   immediately count this as silence: we run a ``liveness`` probe.  If
  ##   the probe says ``livAlive`` the daemon is up (the candidate is just
  ##   queued and the daemon had nothing to send this window) → reset the
  ##   clock and keep waiting.  Only an unbroken run of ``livSilent``
  ##   probes lasting longer than ``unresponsiveMs`` of wall-clock time
  ##   trips the deadline and raises an actionable error.
  let startMs = nowMs()
  var lastProgressMs = startMs
  var lastHeartbeatMs = startMs

  proc maybeHeartbeat(now: int) =
    if now - lastHeartbeatMs >= heartbeatMs:
      heartbeat(label, statsId, now - startMs)
      lastHeartbeatMs = now

  while true:
    let res = poll()
    case res.outcome
    of gpoGranted:
      return GrantAwaitResult(granted: true, lease: res.lease)
    of gpoDenied:
      return GrantAwaitResult(granted: false, denialMessage: res.diagnostic)
    of gpoAliveQueued:
      # A received frame (even an empty batch) is liveness: reset the clock.
      let now = nowMs()
      lastProgressMs = now
      maybeHeartbeat(now)
      napMs(25)
    of gpoNoFrame:
      # Nothing arrived on the grant stream this window.  Disambiguate
      # "alive but quiet (still queued)" from "transport silence" with a
      # liveness probe BEFORE letting the deadline accrue.
      case liveness()
      of livAlive:
        let now = nowMs()
        lastProgressMs = now
        maybeHeartbeat(now)
        napMs(25)
      of livSilent:
        let now = nowMs()
        if now - lastProgressMs >= unresponsiveMs:
          raise newException(ReproRunQuotaError,
            "runquota stopped responding while a lease for '" & label &
            "' was queued: no grant-stream frame and no status reply for " &
            $unresponsiveMs & "ms (the daemon may be wedged or mid-restart). " &
            RunQuotaUnresponsiveRemedy & " Raise REPRO_RUNQUOTA_GRANT_TIMEOUT " &
            "if this build legitimately queues longer than " &
            $unresponsiveMs & "ms under load.")
        maybeHeartbeat(now)
        napMs(25)

proc reportDenialRetry(label, statsId, diagnostic: string;
                       attempt: int; backoffMs: int) =
  ## Emit the canonical ``runquota.denied`` diagnostic so build operators
  ## see "stuck" candidates without grep'ing.  See
  ## docs/runquota-policy.md ("Diagnostics & observability") for the
  ## contract — every retry must carry the candidate identity, the
  ## daemon's diagnostic, and the current backoff so post-hoc analysis
  ## can spot pressure hotspots.
  let id = if statsId.len > 0: statsId else: label
  try:
    stderr.writeLine "runquota.denied " & id & " attempt=" & $attempt &
      " backoffMs=" & $backoffMs & " reason=" & diagnostic
    flushFile(stderr)
  except IOError, OSError:
    discard

proc waitAfterDenial(label, statsId, diagnostic: string;
                     attempt: int; firstDeniedMs: var int;
                     backoffMs: var int) =
  ## A daemon denial is distinct from normal queue pressure. Current
  ## runquotad versions deny requests that cannot fit their static machine or
  ## named-pool capacity and queue requests that merely do not fit *now*.
  ## Keep the policy's retry window for compatibility with authorities that
  ## can produce transient denials, but surface the required static-capacity
  ## deadlock instead of retrying forever.
  let nowMs = int(epochTime() * 1000.0)
  if firstDeniedMs < 0:
    firstDeniedMs = nowMs
  backoffMs = nextDenialBackoff(backoffMs)
  reportDenialRetry(label, statsId, diagnostic, attempt, backoffMs)
  let waitedMs = nowMs - firstDeniedMs
  let timeoutMs = denialDeadlockTimeoutMs()
  if waitedMs >= timeoutMs:
    let id = if statsId.len > 0: statsId else: label
    raise newException(ReproRunQuotaDeadlockError,
      "runquota static-capacity deadlock for '" & id & "' after " &
      $attempt & " denied offers over " & $waitedMs & "ms: " & diagnostic &
      ". The request cannot be admitted by the current daemon configuration. " &
      "Adjust the action resource request, or raise the host's budget with " &
      "`runquota config set machine.memory_bytes|machine.cpu_milli|" &
      "pools.NAME VALUE`, which reloads the running runquotad (a key a " &
      "runquotad flag pins is not changed by it; `runquota config show` " &
      "lists them). Raise " &
      "REPRO_RUNQUOTA_DENIAL_TIMEOUT if the authority can deny transiently.")
  sleep(backoffMs)

proc reportGrantedAfterRetry(label, statsId: string; attempts: int) =
  if attempts <= 1:
    return
  let id = if statsId.len > 0: statsId else: label
  try:
    stderr.writeLine "runquota.granted-after-retry " & id &
      " attempts=" & $attempts
  except IOError, OSError:
    discard

proc reportQueuedReason(label, statsId, reason: string) =
  ## Emit the daemon's stated reason for queueing a candidate, once.
  ##
  ## Flushed for the same reason the heartbeat is: this line exists to keep
  ## a long wait from looking like a hang, and stderr is block-buffered
  ## whenever it is not a console.
  if reason.len == 0:
    return
  let id = if statsId.len > 0: statsId else: label
  try:
    stderr.writeLine "runquota.queued " & id & " reason=" & reason
    flushFile(stderr)
  except IOError, OSError:
    discard

proc waitForQueuedGrant(session: var RunQuotaSession;
                        request: ResourceRequest): RunQuotaLease =
  const CandidateId = 1'u64
  var request = request
  # Denied leases MUST NOT break the build (docs/runquota-policy.md).
  # We loop forever, re-offering the same candidate after a backoff on
  # every denial.  A protocol-level error from the daemon is still a
  # hard failure (raises) — denial is distinct from "daemon crashed".
  var attempts = 0
  var backoffMs = 0
  var firstDeniedMs = -1
  while true:
    inc attempts
    let firstDecisions = session.offerCandidates(
      [toCandidate(CandidateId, request)])
    var sawQueued = false
    var denied = false
    var denialMessage = ""
    for decision in firstDecisions:
      if decision.clientCandidateId != CandidateId:
        continue
      if decision.lease.active and not decision.queued:
        reportGrantedAfterRetry(request.label, request.commandStatsId, attempts)
        return decision.lease
      if decision.lease.active and decision.queued:
        sawQueued = true
        # Say WHY, once, at the moment the daemon queues us.
        #
        # The heartbeat below reports that we are still waiting; it cannot
        # report what we are waiting FOR, because by then the decision that
        # carried the reason is gone. And the reason is the whole difference
        # between "queued behind another build, this will clear" and
        # "queued on host memory pressure, and nothing I do to this build
        # will change that" -- the second looked exactly like a wedged
        # daemon, for as long as an operator was willing to wait.
        reportQueuedReason(request.label, request.commandStatsId,
          decision.diagnostic.diagnosticText())
      else:
        denied = true
        denialMessage = decision.diagnostic.diagnosticText()
    if denied:
      waitAfterDenial(request.label, request.commandStatsId,
        denialMessage, attempts, firstDeniedMs, backoffMs)
      # See `withoutExpectedMemory`.
      request.expectedMemory = ExpectedMemory()
      continue
    if not sawQueued:
      raise newException(ReproRunQuotaError,
        "runquota did not return a decision for the offered lease")

    # Wait for the queued candidate to be granted.  The previous
    # implementation polled here forever with no timeout and no output, so
    # a wedged/mid-restart daemon that never delivered a grant froze the
    # whole build silently (observed: a `just test` frozen for hours).
    #
    # ``awaitGrantLoop`` keeps waiting (with a heartbeat) for as long as
    # the daemon proves it is alive — a received GrantNext frame (an empty
    # batch while the candidate is legitimately queued IS liveness) or a
    # successful ``daemonStatus`` probe — and raises an actionable
    # ``ReproRunQuotaError`` only when the daemon goes genuinely silent
    # (neither the grant stream nor a status probe answers for a generous
    # bounded deadline) or the connection dies (``pollNextGrantBounded`` /
    # the probe raises).
    let sessionPtr = addr session
    let boundedReadMs = grantBoundedReadMs()

    proc poll(): GrantPollResult =
      let polled = sessionPtr[].pollNextGrantBounded(boundedReadMs)
      case polled.kind
      of grantPollTimeout:
        return GrantPollResult(outcome: gpoNoFrame)
      of grantPollFrame:
        for decision in polled.decisions:
          if decision.clientCandidateId != CandidateId:
            continue
          if decision.lease.active and not decision.queued:
            return GrantPollResult(outcome: gpoGranted, lease: decision.lease)
          if not decision.lease.active:
            return GrantPollResult(outcome: gpoDenied,
              diagnostic: decision.diagnostic.diagnosticText())
        # A frame arrived but it did not grant/deny our candidate (an empty
        # batch, or an unrelated candidate's decision): the daemon is alive
        # and the candidate is still queued.
        return GrantPollResult(outcome: gpoAliveQueued)

    proc livenessProbe(): LivenessOutcome =
      # Disambiguate "alive but quiet" from "transport silence" after a
      # bounded grant read returned no frame.  A successful status
      # round-trip proves the daemon is alive even with no grant yet; a
      # status probe that times out is silence.  A genuinely dead/closed
      # connection raises ``RunQuotaClientError`` here and propagates as a
      # hard failure (the dead-connection / daemon-restart case).
      try:
        # Bound the probe with the same per-tick read window the grant
        # stream uses (~1.5s).  Passing no ``timeoutMs`` would default to
        # ``0`` = an UNBOUNDED blocking read, so a daemon that accepts the
        # connection but never answers (wedged / mid-restart) would block
        # here forever in ``recv`` — making ``livSilent`` and the
        # ``unresponsiveMs`` deadline unreachable and re-introducing the
        # very silent hang this loop exists to prevent.  A bounded probe
        # returns ``livSilent`` on a connected-but-silent daemon so the
        # deadline can accrue and fire.
        discard sessionPtr[].client[].daemonStatus(timeoutMs = boundedReadMs)
        livAlive
      except RunQuotaClientError:
        # ``daemonStatus`` uses the bounded read window above; a wedged
        # daemon that accepts the connection but never answers surfaces as
        # this error.  Treat it as silence so the deadline can accrue.  A
        # truly closed connection also lands here, but then the NEXT poll's
        # ``pollNextGrantBounded`` (or this probe) keeps reporting silence
        # and the bounded deadline fires — never an infinite hang.
        livSilent

    let awaited = awaitGrantLoop(
      CandidateId, request.label, request.commandStatsId,
      poll = poll,
      liveness = livenessProbe,
      heartbeatMs = grantHeartbeatMs(),
      unresponsiveMs = grantUnresponsiveMs(),
      nowMs = proc(): int = int(epochTime() * 1000.0),
      napMs = proc(ms: int) = sleep(ms),
      heartbeat = reportGrantHeartbeat)
    if awaited.granted:
      reportGrantedAfterRetry(request.label, request.commandStatsId, attempts)
      return awaited.lease
    waitAfterDenial(request.label, request.commandStatsId,
      awaited.denialMessage, attempts, firstDeniedMs, backoffMs)
    request.expectedMemory = ExpectedMemory()
    continue

# ---------------------------------------------------------------------------
# Sub-leases of an inherited parent
# ---------------------------------------------------------------------------
#
# A build started inside another supervised tree (`runquota run`, `runquota
# acquire`, an action of an outer build) finds `RUNQUOTA_PARENT_LEASE` in its
# own environment. Its actions' leases are then SUB-LEASES of that parent,
# granted from the parent's width by the daemon, never from the host ledger:
# asking the host would queue behind the parent whenever the parent holds the
# budget, and would count the same work twice whenever it did not.
#
# The terms are the ones every supervising client takes: no memory of its own
# (the parent's reservation covers the tree), the minimum clamped to the
# parent's granted CPU when its supervisor exported it
# (`RUNQUOTA_PARENT_CPU_MILLI`), and a denial -- a request the parent can
# never hold -- fails at once instead of being retried. A parent the daemon
# refuses as unusable (`invalid argument`: ended, unknown or another user's)
# falls back to host leases, since there is nothing to wait behind, whether
# the daemon says so at once or later, of a sub-lease that was queued when the
# parent ended. A daemon that predates sub-leases is never asked for host
# leases instead: the build stops and names the upgrade (`parentForSession`),
# because such a host lease would wait behind the reservation its own parent
# holds.

proc subLeaseRange(request: ReproResourceRequest): tuple[min, pref: uint32] =
  ## The CPU range a sub-lease asks for: the request's range, or its single
  ## value at both ends; the minimum clamped to the parent's grant
  ## (`clampMinToParent`) and the preferred width never below it.
  let range = request.widthRange()
  var minimum = range.min
  var preferred = range.pref
  if preferred == 0'u32:
    minimum = request.effectiveCpu()
    preferred = minimum
  minimum = clampMinToParent(minimum)
  (minimum, max(minimum, preferred))

proc subLeaseDeniedText(request: ReproResourceRequest; parent: ParentLeaseRef;
                        reason: string): string =
  let range = request.subLeaseRange()
  "runquota denied a sub-lease of parent lease " & $parent & " (" &
    ParentLeaseEnvVar & ") for " & request.label & " (cpu " & $range.min &
    ".." & $range.pref & " milli): " & reason & ". A sub-lease its parent " &
    "can never hold fails the build; the host is not asked instead, " &
    "because that request would wait behind the parent."

proc unusableParentText(parent: ParentLeaseRef; reason: string): string =
  "repro: " & ParentLeaseEnvVar & "=" & $parent & " cannot be used (" &
    reason & "); taking host leases"

var unusableParentNoted = false
  ## Whether this process has said that its inherited parent cannot be used.
  ## Every session the process opens finds the same variable, and one build
  ## opens several (its provider compile's, its own, an inline node's), so
  ## the notice is given once per process rather than once per session.

proc noteUnusableParent(parent: ParentLeaseRef; reason: string) =
  ## Prints `unusableParentText` the first time this process drops its
  ## parent, and nothing after that.
  if unusableParentNoted:
    return
  unusableParentNoted = true
  stderr.writeLine(unusableParentText(parent, reason))

proc parentForSession(client: RunQuotaClient): Option[ParentLeaseRef] =
  ## The inherited parent this session's leases are sub-leases of, or none
  ## when there is no variable. Raises `ReproRunQuotaUpgradeRequired` when
  ## there is one and the daemon predates sub-leases: a host lease would
  ## wait behind the reservation that parent already holds, for ever when it
  ## holds the whole budget, so the build stops and names the upgrade, as
  ## every supervising client does (`subLeaseUpgradeRefusal`). A parent the
  ## daemon does not know is another matter: that one falls back to host
  ## leases when the daemon says so (`leaseWaiting`, `parentRefused`).
  result = parentLeaseFromEnvironment()
  if result.isSome and not client.supportsSubLeases():
    raise newException(ReproRunQuotaUpgradeRequired,
      "repro: " & client.subLeaseUpgradeRefusal(result.get()))

proc leaseWaiting(session: var RunQuotaSession;
                  parent: var Option[ParentLeaseRef];
                  request: ReproResourceRequest): RunQuotaLease =
  ## One lease for a caller that has nothing else to do while it waits: a
  ## sub-lease of `parent` when there is one (cleared if the daemon refuses
  ## it as unusable), else a host lease (`waitForQueuedGrant`).
  if parent.isSome:
    let range = request.subLeaseRange()
    try:
      return session.requestSubLeaseWaiting(parent.get(), request.label,
        request.runQuotaStatsKey, milliCpu(range.min), milliCpu(range.pref),
        bytes(0'u64))
    except RunQuotaClientError as refusal:
      if session.client[].lastDiagnostic.code != diagInvalidArgument:
        raise newException(ReproRunQuotaError,
          subLeaseDeniedText(request, parent.get(), refusal.msg))
      noteUnusableParent(parent.get(), refusal.msg)
      parent = none(ParentLeaseRef)
  session.waitForQueuedGrant(request.toRunQuotaRequest())

proc finishSignal(completion: ProcessCompletion;
                  child: LaunchedProcess): uint32 =
  ## NOT EXPORTED, and that is a decision rather than an omission.
  ## `t_every_launch_path_is_monitored` audits this module's FULL export
  ## surface, so an export here is a claim that the engine may call it —
  ## and nothing outside this file has any business deciding what a finish
  ## says. The gate for both helpers is end-to-end
  ## (`t_finish_outcome_reaches_the_spine`), which reads the rows back out
  ## of a real store rather than calling the mapping directly.
  ##
  ## The signal the child actually died of — INCLUDING the case the process
  ## backend records and does not decode.
  ##
  ## ``buildCompletion`` fills ``signaled``/``signal`` only when the wait
  ## was not bounded by a deadline; on its timeout branch it stores the raw
  ## ``waitStatus`` and leaves both fields at zero. The kill is still in
  ## there, undecoded, and this is the one place that needs it: a
  ## ``LeaseFinished`` claiming a deadline kill beside ``exit_status = 0``
  ## AND ``signal = 0`` is a finish whose own evidence disagrees, and
  ## ``runquotad`` REFUSES to store any row made of it. Reporting the
  ## deadline without the kill would trade a mislabelled execution for an
  ## absent one, which is the worse of the two.
  ##
  ## READ FROM THE KERNEL'S RECORD, NOT ASSUMED FROM THE CODE PATH. The
  ## deadline branch escalates SIGTERM to SIGKILL, so "it must have been 9"
  ## is nearly always right and is exactly the kind of nearly-right that
  ## this store must not contain: a child that honours the SIGTERM inside
  ## the one-second grace dies of 15. ``waitStatus`` says which, and when
  ## it says nothing (``WIFSIGNALED`` false — a status never filled in)
  ## this returns 0 and the caller degrades rather than inventing one.
  if completion.signaled:
    return uint32(max(completion.signal, 0))
  when defined(posix):
    if completion.timedOut:
      let status = cint(child.waitStatus)
      if WIFSIGNALED(status):
        return uint32(max(int(WTERMSIG(status)), 0))
  0'u32

proc deadlineKill(completion: ProcessCompletion; child: LaunchedProcess;
                  kill: var KillEvidence): bool =
  ## The evidence for a DEADLINE kill, or false when this supervisor holds
  ## none.
  ##
  ## NOT EXPORTED, for the reason ``finishSignal`` above is not.
  ##
  ## ``lfTimedOut`` DEMANDS EVIDENCE, WHERE THE OLD WIRE MERELY INVITED
  ## IT. A deadline claim used to travel beside a signal field the client
  ## was free to leave at zero, and ``runquotad`` refused the resulting row
  ## after the fact; ``KillEvidence`` asks for it up front, so this is the
  ## proc that decides whether the deadline may be claimed at all.
  ##
  ## AND WINDOWS CAN NOW ANSWER. ``finishSignal``'s decode is POSIX-only
  ## because it reads a wait status; on Windows ``waitStatus`` holds the
  ## raw EXIT CODE of the killed child, which is evidence of exactly the
  ## same kind and which ``killedWithExitCode`` accepts. Before
  ## ``KillEvidence`` there was nowhere to put it, so every timed-out
  ## execution on Windows degraded to ``cancelled`` and ``timeout`` was a
  ## termination no Windows run could reach.
  if not completion.timedOut:
    return false
  when defined(posix):
    killEvidence(0'u32, finishSignal(completion, child), kill)
  elif defined(windows):
    killEvidence(
      if child.waitStatus > 0: uint32(child.waitStatus) else: 0'u32,
      0'u32, kill)
  else:
    false

proc finishOutcome(completion: ProcessCompletion;
                   child: LaunchedProcess): LeaseFinish =
  ## What this supervisor saw, said in the vocabulary the spine records.
  ##
  ## THE DEADLINE IS TESTED FIRST, AND NOT FOLDED INTO ``cancelled``.
  ## ``waitForCompletion`` reaches its deadline by calling ``terminate()``,
  ## which sets ``cancelSent`` — so a timed-out completion carries BOTH
  ## ``cancelled`` and ``timedOut``, and testing ``cancelled`` first would
  ## make the deadline unreachable rather than merely under-reported.
  ##
  ## WHAT THE OLD COLLAPSE ACTUALLY PRODUCED, MEASURED RATHER THAN
  ## ASSUMED: ``cancelled`` beside no signal, which the daemon's mapping
  ## resolved past its OOM, deadline and signal tests to ``refused`` — and
  ## every timed-out execution landed on the spine as work that never ran.
  ## The deadline is the most specific fact available here and the only one
  ## no other party can reconstruct — RunQuota imposes no deadlines, so if
  ## this client does not say it, the store can never learn it.
  ##
  ## AND NOT OTHERWISE. A cancel the child honoured promptly carries
  ## ``cancelled`` and NOT ``timedOut``; only ``timedOut`` produces
  ## ``lfTimedOut``, so ``timeout`` on the spine means a deadline fired and
  ## nothing else.
  ##
  ## THE SIGNAL TEST NOW SITS ABOVE THE CANCEL TEST, WHICH REVERSES THE
  ## OLD ORDER AND PRESERVES THE OLD ANSWER. ``terminate()`` sets
  ## ``cancelSent``, so a child that dies of the SIGTERM arrives here with
  ## BOTH ``cancelled`` and ``signaled``; the old code called that
  ## ``leaseFinishCancelled`` and put the signal in a SEPARATE wire field,
  ## and the daemon's mapping — which tested that field before it read the
  ## outcome — recorded ``signalled``. ``cancelled()`` now has no field to
  ## carry a signal in, so the same execution has to be NAMED ``crashed``
  ## here to land on the same word there. ``t_finish_outcome_reaches_the
  ## _spine``'s middle arm is exactly this case and is what caught it.
  ##
  ## WHICH DEADLINE, SPELLED OUT RATHER THAN LEFT TO THE READER. Nothing
  ## in reprobuild passes a ``timeout`` to ``waitForCompletion`` — the
  ## three leased wait sites in this file all use the unbounded default —
  ## so the ONLY producer of ``timedOut`` reachable from here is
  ## ``cancelAndWait``'s three-second SIGTERM grace: an action asked to
  ## stop that had to be SIGKILLed when the grace expired. That is a
  ## deadline the supervisor held and the supervisor alone observed, and
  ## ``timeout`` is the most specific of the five terminations that is
  ## true of it. It is NOT a per-action time budget; reprobuild has none,
  ## and a reader who needs that distinction has the build's own abort to
  ## look at. Recording it here rather than letting a future reader infer
  ## a budget that does not exist.
  ##
  ## WIRE SKEW, RECORDED RATHER THAN GUARDED. ``leaseFinishFromWire``
  ## bounds the wire ordinal by the RECEIVER's ``high(LeaseFinishKind)``,
  ## and the finish's whole shape changed with RQSP major 2 — so a daemon
  ## built against major 1 does not merely misread this frame, it refuses
  ## the HELLO and no lease is taken at all. That is the honest failure and
  ## it needs no guard here: reprobuild builds ``runquotad`` from
  ## ``../runquota`` in the same tree that supplies these types
  ## (``scripts/run_tests.sh`` step 2), so client and daemon share one
  ## definition by construction.
  ##
  ## AND THE DEADLINE IS ONLY CLAIMED WHEN THE FINISH CAN CARRY IT. This
  ## used to be a rule the daemon enforced after the fact: ``lfTimedOut``
  ## is a kill claim, a kill claim with no evidence was refused outright,
  ## and a client that made one lost the row. It is now a rule the TYPE
  ## enforces — ``timedOut`` takes a ``KillEvidence`` and there is no way
  ## to build one out of nothing — so a timed-out completion whose kill
  ## could not be recovered degrades to ``cancelled()``, which is true of
  ## it and storable. A LOST EXECUTION IS WORSE THAN A COARSE ONE: the
  ## coarse row still carries the duration, the peak RSS and the profile,
  ## and a reader can see that something ended it.
  ##
  ## A KILL FOR MEMORY IS NAMED BEFORE ANYTHING ELSE, as RunQuota's own
  ## launchers name it (`runquota_exec.finishOutcome`): the same signal reads
  ## as a crash otherwise. The launch that applied the cap classified how
  ## the tree ended (`capKilled`: by its cap; `oomKilledOutsideCap`: by
  ## another limit or a host-wide OOM), and either conclusion needs kill
  ## evidence. A cap kill is named only with the measurement that goes with
  ## it, because the daemon refuses a cap-exceeded finish without the
  ## memory-cap block. Neither flag is ever set on a launch with no cap.
  var kill: KillEvidence
  let killSignal = finishSignal(completion, child)
  let killStatus =
    if completion.exited and completion.exitCode > 0:
      uint32(completion.exitCode)
    else: 0'u32
  var memoryKill: KillEvidence
  if (completion.capKilled or completion.oomKilledOutsideCap) and
      killEvidence(killStatus, (if completion.signaled: killSignal else: 0'u32),
        memoryKill):
    if completion.capKilled and completion.memoryCapMeasured:
      return capExceeded(memoryKill)
    return oomKilled(memoryKill)
  if deadlineKill(completion, child, kill):
    timedOut(kill)
  elif completion.signaled and killSignal != 0'u32:
    crashed(killSignal)
  elif completion.cancelled or completion.timedOut:
    cancelled()
  elif completion.exited and completion.exitCode > 0:
    failed(uint32(completion.exitCode))
  elif completion.exited:
    succeeded()
  else:
    # NEITHER EXITED NOR SIGNALLED NOR CANCELLED: the wait came back with
    # no verdict at all. The old code called this ``leaseFinishFailed``
    # with exit status 0 — a clean exit reported as a failure, which is
    # the same shape of untruth these types exist to prevent.
    cancelled()

const GrantedWidthEnvVar* = "RUNQUOTA_RUN_WIDTH"
  ## The granted width in whole slots, exported to a command that declares a
  ## width flag -- the same variable `runquota run` exports, for scripts and
  ## tools the flag does not reach.

proc grantedSlots*(grantedMilli: uint32): int =
  ## Whole slots in a grant; a fraction rounds up (it was reserved).
  max(1, int((uint64(grantedMilli) + 999'u64) div 1000'u64))

const
  WidthPlaceholderPrefix = "@@RUNQUOTA_WIDTH:"
  WidthPlaceholderSuffix = "@@"

proc widthPlaceholder(kept: int): string =
  ## Stands for the granted width until the grant is known. `kept` is a
  ## value the command line already gave the flag (0: none usable): it is
  ## kept when it is within the grant, and replaced by the grant otherwise.
  WidthPlaceholderPrefix & $kept & WidthPlaceholderSuffix

proc widthPlaceholderArgv*(argv: openArray[string]; flag: string):
    seq[string] =
  ## `argv` with `flag` carrying a PLACEHOLDER for the granted width, decided
  ## before the command is wrapped for launch. The wrappers around an action
  ## (the umask shell, the monitor) re-quote and prefix its argv, so the
  ## flag's place can only be found on the action's own argv; the grant is
  ## known only at launch, where `fillWidthPlaceholders` substitutes it into
  ## whatever the wrappers made of it.
  ##
  ## A value the command line already gives the flag is kept if it is a
  ## whole number from 1 to the grant (the author asked for less), and
  ## replaced by the grant otherwise (more, 0, or not a number). With no such
  ## flag it goes before the first `--` (which passes the rest of the line
  ## on to something else), or at the end (a joined flag goes ahead of a
  ## trailing positional word instead). argv[0] is never touched. A flag
  ## ending in `=` or `:` takes the value joined to it.
  result = @argv
  if flag.len == 0 or argv.len == 0:
    return
  let joined = flag[^1] in {'=', ':'}
  proc kept(value: string): int =
    if value.len == 0 or value.len > 6 or not value.allCharsInSet(Digits):
      return 0
    parseInt(value)
  var i = 1
  while i < result.len:
    let arg = result[i]
    if arg == "--":
      break
    if joined:
      if arg.startsWith(flag):
        result[i] = flag & widthPlaceholder(kept(arg[flag.len .. ^1]))
        return
    else:
      if arg == flag:
        if i + 1 < result.len and result[i + 1].len > 0 and
            result[i + 1][0] != '-':
          result[i + 1] = widthPlaceholder(kept(result[i + 1]))
        else:
          result.insert(widthPlaceholder(0), i + 1)
        return
      if arg.startsWith(flag & "="):
        result[i] = flag & "=" & widthPlaceholder(kept(arg[flag.len + 1 .. ^1]))
        return
      if flag.len == 2 and flag[0] == '-' and arg.len > 2 and
          arg.startsWith(flag) and arg[2 .. ^1].allCharsInSet(Digits):
        # `-j8`: a short flag with its value attached.
        result[i] = flag & widthPlaceholder(kept(arg[2 .. ^1]))
        return
    inc i
  if joined:
    # A joined flag is an option. Tools that read everything after their first
    # positional word as the program's own arguments (``nim c x.nim``: nim
    # answers "arguments can only be given if the '--run' option is selected")
    # must see it BEFORE a trailing positional, so it goes ahead of the last
    # word when that is not itself an option. argv[0] and the subcommand
    # (index 1 of a three-word line) stay where they are.
    if i >= 3 and i == result.len and not result[i - 1].startsWith("-"):
      dec i
    result.insert(flag & widthPlaceholder(0), i)
  else:
    result.insert(widthPlaceholder(0), i)
    result.insert(flag, i)

proc fillWidthPlaceholders*(text: string; slots: int): string =
  ## Every width placeholder in `text` replaced by the width it stands for
  ## under a grant of `slots`. Substring replacement, so a placeholder the
  ## umask wrapper quoted into a shell string is filled as well.
  result = ""
  var pos = 0
  while true:
    let start = text.find(WidthPlaceholderPrefix, pos)
    if start < 0:
      result.add text[pos .. ^1]
      return
    let valueStart = start + WidthPlaceholderPrefix.len
    let stop = text.find(WidthPlaceholderSuffix, valueStart)
    if stop < 0:
      result.add text[pos .. ^1]
      return
    let value = text[valueStart ..< stop]
    var width = slots
    if value.len > 0 and value.len <= 6 and value.allCharsInSet(Digits):
      let asked = parseInt(value)
      if asked >= 1 and asked <= slots:
        width = asked
    result.add text[pos ..< start]
    result.add $width
    pos = stop + WidthPlaceholderSuffix.len

proc filledWidth*(argv: openArray[string]; slots: int): int =
  ## The width `fillWidthPlaceholders` gives the width flag in `argv` under a
  ## grant of `slots`: the value the command line already asked for when it
  ## is within the grant, the grant otherwise, and the grant when `argv`
  ## carries no placeholder at all. The width the command actually RUNS at,
  ## which is what an engine sharing the host's cores without a lease counts
  ## as held.
  result = max(1, slots)
  for arg in argv:
    let start = arg.find(WidthPlaceholderPrefix)
    if start < 0:
      continue
    let valueStart = start + WidthPlaceholderPrefix.len
    let stop = arg.find(WidthPlaceholderSuffix, valueStart)
    if stop < 0:
      continue
    let value = arg[valueStart ..< stop]
    if value.len > 0 and value.len <= 6 and value.allCharsInSet(Digits):
      let asked = parseInt(value)
      if asked >= 1 and asked < result:
        result = asked
    return

proc withWidthFlag*(argv: openArray[string]; flag: string;
                    slots: int): seq[string] =
  ## `argv` with `flag` carrying `slots` (see `widthPlaceholderArgv` for
  ## where it goes and when a written value is kept).
  for arg in widthPlaceholderArgv(argv, flag):
    result.add fillWidthPlaceholders(arg, max(1, slots))

proc applyGrantedWidth*(command: ReproCommandSpec;
                        grantedMilli: uint32): ReproCommandSpec =
  ## The command as it is launched under a grant of `grantedMilli`: its
  ## width flag carries the granted slots and `RUNQUOTA_RUN_WIDTH` names
  ## them. A command without a width flag is launched as it is.
  ##
  ## The command's argv already carries placeholders where the width goes
  ## (`widthPlaceholderArgv`, applied by the engine before wrapping); here
  ## they are filled in, wherever the wrappers put them.
  result = command
  if command.widthFlag.len == 0:
    return
  let slots = grantedSlots(grantedMilli)
  result.argv = @[]
  for arg in command.argv:
    result.argv.add fillWidthPlaceholders(arg, slots)
  result.env.add(GrantedWidthEnvVar & "=" & $slots)

const NoRunQuotaEnvVar* = "REPROBUILD_NO_RUNQUOTA"
  ## Reprobuild's own switch for running a command's actions with no RunQuota
  ## lease (`--no-runquota` on the commands that have the flag).

const ParentMemoryBytesVar* = "RUNQUOTA_PARENT_MEMORY_BYTES"
  ## The memory a parent lease was granted, in bytes, `0` when it holds
  ## none: what a nested RunQuota client clamps its memory request to.
  ## Spelled here rather than imported: the RunQuota client this tree builds
  ## against does not name it yet.

proc withParentLease*(command: ReproCommandSpec;
                      parent: ParentLeaseRef;
                      cpuMilli: uint32;
                      memoryBytes = 0'u64): ReproCommandSpec =
  ## The command as it is launched under lease `parent`: its environment
  ## names that lease as the parent of anything RunQuota-aware it starts
  ## (`RUNQUOTA_PARENT_LEASE`). A nested `runquota jobserver` or other
  ## sub-lease client then takes its width from this action's grant instead
  ## of asking the host for slots a second time, which would count the same
  ## work twice and could wait on the very slots this action holds.
  ##
  ## The entry replaces an inherited value. A build started from inside
  ## another RunQuota-supervised tree would otherwise hand its actions that
  ## tree's lease, and a sub-lease against it would be drawn from a grant
  ## that is not theirs.
  ##
  ## The value names the daemon run the lease was granted under as well as
  ## its id (`ParentLeaseRef`): lease ids restart with every daemon run, and
  ## a daemon of another run refuses the reference rather than reading it as
  ## one of its own leases.
  ##
  ## Beside it goes the CPU that lease was granted
  ## (`RUNQUOTA_PARENT_CPU_MILLI`, `cpuMilli`): the lease's width is known
  ## only to this engine and the daemon, and the daemon refuses a sub-lease
  ## whose minimum exceeds it as one that can never be granted, so a nested
  ## client clamps its minimum to this value instead.
  ##
  ## And the memory that lease was granted (`RUNQUOTA_PARENT_MEMORY_BYTES`,
  ## `memoryBytes`; `0` for an action's sub-lease, which holds no memory of
  ## its own), which a nested client clamps its memory request to. It is
  ## always written, replacing an inherited value like the other two: under
  ## `runquota run -- repro build` the action would otherwise see the run's
  ## memory beside its own lease, and a nested `acquire --mem` would be
  ## clamped to memory its parent does not hold, then denied.
  ##
  ## AND THE COMMAND IS NOT TOLD TO BYPASS RUNQUOTA. The engine names its
  ## bypass (`REPROBUILD_NO_RUNQUOTA=1`) in every action's environment, so
  ## that a `repro` nested in an action it launched WITHOUT a lease runs
  ## unmanaged inside that action instead of asking the host for leases the
  ## action would wait behind. Under a lease that is no longer needed: a
  ## nested build takes sub-leases of this lease, which wait on nothing but
  ## the lease itself. So the variable is set to `0` here, beside the
  ## parent, and a `repro build` in this action's tree is a nested RunQuota
  ## client like any other (both `repro`'s flag parser and the engine read
  ## `0` as false; an empty value would read as true to the parser).
  result = command
  result.env.add(NoRunQuotaEnvVar & "=0")
  result.env.add(ParentCpuMilliEnvVar & "=" & $cpuMilli)
  result.env.add(ParentMemoryBytesVar & "=" & $memoryBytes)
  result.env.add(ParentLeaseEnvVar & "=" & $parent)

proc applyGrant*(command: ReproCommandSpec; lease: RunQuotaLease;
                 daemonSubLeases: bool): ReproCommandSpec =
  ## `command` as it is launched under `lease`: the granted width in its
  ## width flag (``applyGrantedWidth``) and, when the daemon that granted
  ## the lease speaks sub-leases (`daemonSubLeases`: the minor its connection
  ## negotiated is at or above `SubLeaseMinor`, `supportsSubLeases`), the
  ## lease as the parent of its own RunQuota clients (``withParentLease``).
  ##
  ## AGAINST AN OLDER DAEMON THE PARENT IS NOT NAMED. No client in the
  ## action's tree could take a sub-lease of it there: a nested
  ## `repro build` stops with `ReproRunQuotaUpgradeRequired`
  ## (`parentForSession`), which fails the action, and a `runquota` client
  ## refuses the same way. So the command keeps the environment every
  ## leased action had before sub-leases: the engine's
  ## `REPROBUILD_NO_RUNQUOTA=1` and no parent, under which a nested build
  ## runs its actions unmanaged inside this lease. Fleet hosts run daemons
  ## below that minor, and a build that runs `repro build` inside an action
  ## must keep working there.
  ##
  ## The answer is the granting connection's own (the inline session's, or
  ## the helper's), never a probe of some other endpoint: it is that daemon
  ## a nested client would ask.
  let sized = command.applyGrantedWidth(lease.resources.cpu.value)
  if not daemonSubLeases:
    return sized
  sized.withParentLease(lease.parentLeaseReference(),
    lease.resources.cpu.value, lease.resources.memory.value)

# ---------------------------------------------------------------------------
# The advertised frontier
# ---------------------------------------------------------------------------

type
  FrontierSizer* = object
    ## How many candidates a build keeps OFFERED (queued at RunQuota, not yet
    ## granted). It offers more while grants arrive as fast as it offers --
    ## RunQuota has room it is not using -- and fewer once its queued
    ## candidates wait: advertising a long queue only holds places in the
    ## daemon's order that the build cannot use any sooner. Additive
    ## increase, multiplicative decrease, between ``floor`` and ``cap``.
    width*: int
    floor*: int
    cap*: int
    waitThresholdMillis*: int
    lastShrinkMillis*: int

const
  DefaultFrontierWaitMillis* = 1000
    ## A queued candidate that waits longer than this halves the frontier.
    ## One second is long beside a grant on an idle host (a round trip) and
    ## short beside a build.
  FrontierWaitEnv* = "REPRO_RUNQUOTA_FRONTIER_WAIT_MS"

proc frontierWaitMillis*(): int =
  ## `REPRO_RUNQUOTA_FRONTIER_WAIT_MS`, or the default when it is unset or
  ## not a positive whole number.
  let text = getEnv(FrontierWaitEnv).strip()
  if text.len > 0 and text.len <= 9 and text.allCharsInSet(Digits):
    let value = parseInt(text)
    if value > 0:
      return value
  DefaultFrontierWaitMillis

proc initFrontierSizer*(cap: int;
                        waitThresholdMillis = DefaultFrontierWaitMillis):
    FrontierSizer =
  ## Starts at ``cap`` (the build's configured parallelism), so a build on an
  ## idle host offers what it always did. The floor keeps two candidates on
  ## offer, so one that does not fit cannot hold back one that would.
  let top = max(1, cap)
  FrontierSizer(width: top, floor: min(top, 2), cap: top,
    waitThresholdMillis: max(1, waitThresholdMillis),
    lastShrinkMillis: low(int) div 2)

proc noteGrantedAtOnce*(sizer: var FrontierSizer; count: int) =
  ## `count` candidates were granted in the answer to their offer: grants
  ## arrive as fast as the build offers, so it may offer more.
  if count > 0:
    sizer.width = min(sizer.cap, sizer.width + count)

proc noteQueuedGrant*(sizer: var FrontierSizer; waitedMillis: int) =
  ## A queued candidate was granted after `waitedMillis`. A short wait is a
  ## grant rate that keeps up: one more on offer.
  if waitedMillis < sizer.waitThresholdMillis:
    sizer.width = min(sizer.cap, sizer.width + 1)

proc noteOldestWait*(sizer: var FrontierSizer; oldestWaitMillis,
                     nowMillis: int) =
  ## The longest-waiting queued candidate has waited `oldestWaitMillis`.
  ## Past the threshold the frontier halves, at most once per threshold, so
  ## one long wait is not counted again at every turn of the loop.
  if oldestWaitMillis >= sizer.waitThresholdMillis and
      nowMillis - sizer.lastShrinkMillis >= sizer.waitThresholdMillis:
    sizer.width = max(sizer.floor, sizer.width div 2)
    sizer.lastShrinkMillis = nowMillis

proc launchSpec(command: ReproCommandSpec): CommandSpec =
  ## The one place a ``ReproCommandSpec`` becomes RunQuota's ``CommandSpec``.
  ##
  ## ``inheritEnv`` arrived in runquota 2c50aaf. A runquota older than that
  ## cannot start a child from nothing, so there ``isolatedEnv`` degrades to
  ## layering: the declared entries still win, and what leaks through is only
  ## what the lookup would have seen anyway. Keys stay sound either way,
  ## because an action is keyed on the variables it was OBSERVED reading.
  when compiles(commandSpec(["x"], inheritEnv = false, unsetEnv = ["x"])):
    commandSpec(
      command.argv,
      cwd = command.cwd,
      env = command.env,
      stdoutLimit = command.stdoutLimit,
      stderrLimit = command.stderrLimit,
      inheritEnv = not command.isolatedEnv,
      unsetEnv = command.unsetEnv)
  elif compiles(commandSpec(["x"], inheritEnv = false)):
    commandSpec(
      command.argv,
      cwd = command.cwd,
      env = command.env,
      stdoutLimit = command.stdoutLimit,
      stderrLimit = command.stderrLimit,
      inheritEnv = not command.isolatedEnv)
  else:
    commandSpec(
      command.argv,
      cwd = command.cwd,
      env = command.env,
      stdoutLimit = command.stdoutLimit,
      stderrLimit = command.stderrLimit)

proc acquireCliArgs*(request: ReproResourceRequest;
                     command: ReproCommandSpec): seq[string] =
  result = @[
    "acquire",
    "--cpu", $request.effectiveCpu(),
    "--mem", $request.effectiveMemory(),
    "--label", request.label,
    "--"
  ]
  result.add(command.argv)

const
  RunQuotaHelperCommandWords* = ["internal", "runquota-helper"]
    ## The words that select the helper's command line (`repro internal
    ## runquota-helper`; its hidden `__repro-runquota-helper` spelling is
    ## the same declaration).
  HelperFlags = reproLongFlags(@["internal", "runquota-helper"])
    ## The long spelling of each flag of the helper's command line, from
    ## repro's description.

proc helperCliArgs*(request: ReproResourceRequest;
                    command: ReproCommandSpec;
                    resultPath: string;
                    memoryCap = ReproMemoryCapPolicy()): seq[string] =
  ## The command line the RunQuota helper is started with: the words the
  ## generated parser of repro's command line reads back to these values.
  ## Each value is attached to its flag (``--<long>=<value>``), so an empty
  ## value or one that starts with ``-`` (a width flag such as ``-j``) stays
  ## that flag's; the command follows ``--``.
  result = @RunQuotaHelperCommandWords & @[
    HelperFlags.resultPath & "=" & resultPath,
    HelperFlags.label & "=" & request.label,
    HelperFlags.stats & "=" & request.runQuotaStatsKey,
    HelperFlags.cpu & "=" & $request.effectiveCpu(),
    HelperFlags.mem & "=" & $request.effectiveMemory(),
    HelperFlags.pool & "=" & request.namedPool,
    HelperFlags.poolUnits & "=" & $request.namedPoolUnits,
    HelperFlags.poolCapacity & "=" & $request.namedPoolCapacity,
    HelperFlags.cpuMin & "=" & $request.cpuMinMilli,
    HelperFlags.cpuPref & "=" & $request.cpuPreferredMilli,
    HelperFlags.widthFlag & "=" & command.widthFlag,
    HelperFlags.cwd & "=" & command.cwd,
    HelperFlags.stdoutLimit & "=" & $command.stdoutLimit,
    HelperFlags.stderrLimit & "=" & $command.stderrLimit
  ]
  if command.isolatedEnv:
    result.add(HelperFlags.isolatedEnv)
  # Only when set, so the helper command line of every other action is the
  # one it was before the flag existed.
  if request.stateDependentPeak:
    result.add(HelperFlags.stateDependentPeak)
  if request.expectedMemoryBytes > 0'u64:
    result.add(HelperFlags.expectMem & "=" & $request.expectedMemoryBytes)
  # The build's memory-cap policy, only when it is active: an inactive one
  # adds nothing, and the helper then applies no cap.
  let capArg = encodePolicyArg(memoryCap)
  if capArg.len > 0:
    result.add(HelperFlags.memoryCap & "=" & capArg)
  for entry in command.env:
    result.add(HelperFlags.env & "=" & entry)
  for name in command.unsetEnv:
    result.add(HelperFlags.unsetEnv & "=" & name)
  result.add("--")
  result.add(command.argv)

when defined(windows):
  import std/winlean

  proc waitNamedPipeW(name: WideCString; ms: uint32): int32 {.
    stdcall, dynlib: "kernel32", importc: "WaitNamedPipeW".}

  proc getNamedPipeServerProcessIdW(handle: Handle;
                                    serverPid: ptr int32): WINBOOL {.
    stdcall, dynlib: "kernel32", importc: "GetNamedPipeServerProcessId".}

  proc openProcessHandle(access: int32; inheritHandle: WINBOOL;
                         processId: int32): Handle {.
    stdcall, dynlib: "kernel32", importc: "OpenProcess".}

  proc terminateProcessHandle(handle: Handle; exitCode: int32): WINBOOL {.
    stdcall, dynlib: "kernel32", importc: "TerminateProcess".}

  proc getExitCodeProcessW(handle: Handle; exitCode: ptr int32): WINBOOL {.
    stdcall, dynlib: "kernel32", importc: "GetExitCodeProcess".}

  proc closeHandleLocal(handle: Handle): WINBOOL {.
    stdcall, dynlib: "kernel32", importc: "CloseHandle".}

  proc createFileWLocal(name: WideCString; access: int32; share: int32;
                        security: pointer; disposition: int32;
                        flags: int32; templ: Handle): Handle {.
    stdcall, dynlib: "kernel32", importc: "CreateFileW".}

  const
    rqWinGenericRead = 0x80000000'i32
    rqWinGenericWrite = 0x40000000'i32
    rqWinOpenExisting = 3'i32
    rqWinProcessQueryLimitedInfo = 0x1000'i32
    rqWinProcessTerminate = 0x0001'i32
    rqWinStillActive = 259'i32
    rqWinInvalidHandle = cast[Handle](-1)
    # The Win32 error codes this classifier must tell APART. They used
    # to be one code path -- "CreateFileW failed, call it stale" -- and
    # folding them is what let a healthy, privileged daemon be reported
    # as nobody-is-home. Each is a DIFFERENT fact about the pipe:
    rqWinErrorFileNotFound = 2'i32
      ## ``ERROR_FILE_NOT_FOUND`` -- the pipe is genuinely gone. THE
      ## ONLY absence signal there is.
    rqWinErrorPathNotFound = 3'i32
      ## ``ERROR_PATH_NOT_FOUND`` -- same, for a malformed or missing
      ## pipe namespace component.
    rqWinErrorAccessDenied = 5'i32
      ## ``ERROR_ACCESS_DENIED`` -- a server IS listening and its DACL
      ## does not grant this token what the client asked for. The
      ## OPPOSITE of absent.
    rqWinErrorInvalidParameter = 87'i32
      ## What ``OpenProcess`` returns for a PID that does not exist,
      ## which is the one OpenProcess failure that proves the owner is
      ## gone rather than merely out of reach.
    rqWinErrorPipeBusy = 231'i32
      ## ``ERROR_PIPE_BUSY`` -- every instance is connected. Present and
      ## SERVING; the client's answer is to wait, never to kill.

  type
    WindowsPipeStatus* = enum
      ## Result of probing the canonical Windows runquota named pipe.
      ##
      ## The three-value version of this enum folded every
      ## ``CreateFileW`` failure that was not "pipe absent" into
      ## ``wpsStale``, and ``wpsStale`` is the one value that authorises
      ## the caller to TERMINATE the owner and take the name. That made
      ## "I am not allowed to talk to it" and "nobody is home"
      ## indistinguishable, which they are not: the first is a live
      ## service the caller must leave alone.
      ##
      ## Only ``wpsStale`` may lead to a terminate, and only
      ## ``wpsAbsent`` may lead to a spawn on that name. Every other
      ## value means SOMETHING HOLDS THE NAME — do neither.
      wpsAbsent
        ## The pipe does not exist in NPFS. ``WaitNamedPipeW`` said so,
        ## or ``CreateFileW`` returned ``ERROR_FILE_NOT_FOUND`` /
        ## ``ERROR_PATH_NOT_FOUND``. Safe to spawn.
      wpsHealthy
        ## Pipe exists, opened, and the kernel-reported owner process is
        ## alive. Caller should attempt the Hello/HelloOk round-trip.
      wpsStale
        ## Pipe exists, the kernel named an owner PID, and that PID is
        ## PROVEN gone. This is the only value that authorises recovery,
        ## and by construction it carries ``serverPid > 0`` — see
        ## ``StalePipeOwner``.
      wpsBusy
        ## ``ERROR_PIPE_BUSY``: a server is there and every instance is
        ## currently connected. Present and serving. Waiting is the
        ## answer; terminating would kill a working daemon and spawning
        ## would contend for a name somebody already holds.
      wpsAccessDenied
        ## ``ERROR_ACCESS_DENIED``: a server is there and this token may
        ## not open it with the access the client needs. Measured
        ## against the MSI-installed service pipe, whose DACL is
        ## ``O:BA G:SY D:(A;;FA;;;SY)(A;;FA;;;BA)(A;;FR;;;WD)`` — SYSTEM
        ## and Administrators get everything, everyone else gets
        ## ``FILE_GENERIC_READ`` alone, so a UAC-filtered medium-
        ## integrity token gets error 5 for the ``GENERIC_READ |
        ## GENERIC_WRITE`` this probe asks for and the same call from an
        ## elevated shell returns a handle. The actionable fact is
        ## ELEVATION, and the caller must say so rather than declaring
        ## the daemon dead.
      wpsIndeterminate
        ## The pipe is there and nothing about it could be established:
        ## an unrecognised ``CreateFileW`` error, or the handle opened
        ## but no owner PID came back, or the owner PID could not be
        ## probed for liveness. NOT an authorisation to act. The
        ## previous code called all of these ``wpsStale`` and the
        ## no-owner-PID case in particular then reached
        ## ``terminateStalePipeOwner(0)``.

    WindowsPipeProbe* = object
      ## Diagnostic record returned by ``probeWindowsPipeOwner``. The
      ## status enum drives client-side flow; the ``serverPid`` field
      ## is non-zero when the kernel reported a valid owner, even if
      ## the process has since exited. ``ownerAlive`` is the freshly
      ## measured liveness; ``failureReason`` is human-readable
      ## diagnostic copy threaded into ``ReproRunQuotaError``.
      ##
      ## INVARIANT: ``status == wpsStale`` implies ``serverPid > 0``.
      ## ``stalePipeOwner`` is where it is enforced and
      ## ``terminateStalePipeOwner`` is why it matters.
      status*: WindowsPipeStatus
      serverPid*: int32
      ownerAlive*: bool
      failureReason*: string

    StalePipeOwner* = object
      ## A pipe owner the probe PROVED is gone, and the only thing
      ## ``terminateStalePipeOwner`` accepts.
      ##
      ## The field is deliberately not exported. Outside this module the
      ## only way to fill one is ``stalePipeOwner``, which refuses any
      ## probe that is not ``wpsStale`` and any PID that is not
      ## positive — so "terminate the owner of a pipe whose owner was
      ## never identified" stops being an expressible call rather than
      ## an unlikely one. It used to be expressible, and the
      ## access-denied misclassification reached it: error 5 became
      ## ``wpsStale`` with ``serverPid == 0`` and the recovery path
      ## called ``terminateStalePipeOwner(0)`` before spawning a
      ## competitor onto a name a live service was holding.
      pidValue: int32

  proc probeWindowsPipeOwner*(pipePath: string): WindowsPipeProbe =
    ## **Stale-pipe detection** (M9.R.13c.1). Probes the canonical
    ## runquota named pipe and classifies it as absent / healthy / stale.
    ##
    ## The stale case (pipe exists in NPFS, no live server process owns
    ## it) is what made every from-source build wedge indefinitely on
    ## the M9.R.13b agent's iter 12 → 14 sequence. Before this milestone
    ## the operator had to manually kill the dead ``runquotad.exe``
    ## (typically a crashed instance from a prior interrupted build);
    ## after this milestone the client detects the dead owner and the
    ## caller (``startAutoRunQuotaIfNeeded``) recovers automatically.
    ##
    ## ``WaitNamedPipeW(0)`` returns instantly with a hint about
    ## existence (we use 50ms timeout for a fast probe). When the pipe
    ## exists we open it with ``CreateFileW`` (no IPC traffic — just a
    ## handle for ``GetNamedPipeServerProcessId``). If the kernel
    ## reports a server PID we additionally probe its liveness via
    ## ``OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION) +
    ## GetExitCodeProcess`` — a non-``STILL_ACTIVE`` exit code or an
    ## inaccessible process => stale.
    result = WindowsPipeProbe(status: wpsAbsent)
    let wide = newWideCString(pipePath)
    if waitNamedPipeW(wide, 50'u32) == 0:
      result.failureReason = "WaitNamedPipeW reported pipe absent"
      return result
    # Pipe exists — open a transient handle so we can query the owner.
    let handle = createFileWLocal(
      wide,
      rqWinGenericRead or rqWinGenericWrite,
      0'i32,
      nil,
      rqWinOpenExisting,
      0'i32,
      0
    )
    if handle == rqWinInvalidHandle:
      # THE FAILURE THIS CLASSIFIER EXISTS FOR. ``CreateFileW`` on a
      # pipe that exists fails for reasons that are not each other, and
      # the previous version of this branch returned ``wpsStale`` for
      # all of them -- i.e. told the caller "nobody is home, kill the
      # owner and take the name" on the strength of an error code that
      # in the measured case meant the exact opposite.
      let err = osLastError().int32
      case err
      of rqWinErrorFileNotFound, rqWinErrorPathNotFound:
        # WaitNamedPipeW saw it and CreateFileW did not: the owner shut
        # down in between. Genuinely absent now.
        result.status = wpsAbsent
        result.failureReason =
          "CreateFileW for " & pipePath & ": pipe went away between the " &
          "WaitNamedPipeW probe and the open (Windows error " & $err & ")"
      of rqWinErrorAccessDenied:
        result.status = wpsAccessDenied
        result.failureReason =
          "CreateFileW failed for " & pipePath & ": Windows error 5 " &
          "(ERROR_ACCESS_DENIED). A runquota daemon IS serving this pipe " &
          "and this process may not open it for read+write: the pipe's " &
          "DACL grants FILE_GENERIC_READ to Everyone and full access only " &
          "to SYSTEM and Administrators, which is what the MSI-installed " &
          "service creates. A UAC-filtered (medium-integrity) token gets " &
          "this error; the same call from an ELEVATED process succeeds. " &
          "Re-run from an elevated prompt, or stop the installed " &
          "runquota service if this build should own the daemon. Nothing " &
          "was terminated and no competing daemon was started: the name " &
          "is held by a live service."
      of rqWinErrorPipeBusy:
        result.status = wpsBusy
        result.failureReason =
          "CreateFileW for " & pipePath & ": Windows error 231 " &
          "(ERROR_PIPE_BUSY). Every instance of a LIVE server is " &
          "connected; wait for one rather than treating the pipe as dead."
      else:
        result.status = wpsIndeterminate
        result.failureReason =
          "CreateFileW failed for " & pipePath & ": Windows error " & $err &
          ". The pipe is present and its state could not be established, " &
          "so no owner was identified and nothing will be terminated."
      return result
    var serverPid: int32 = 0
    let pidOk = getNamedPipeServerProcessIdW(handle, addr serverPid)
    discard closeHandleLocal(handle)
    if pidOk == 0 or serverPid == 0:
      # NOT stale. We opened the pipe, so a server is there; we simply
      # cannot name it. Calling this stale is what produced a
      # terminate-with-PID-0 -- a call that can only ever be a bug,
      # because there is no process 0 to terminate and the thing that
      # actually holds the name is untouched by it. The honest answer
      # is "present, unidentified", and the caller neither kills nor
      # spawns on that.
      result.status = wpsIndeterminate
      result.failureReason =
        "GetNamedPipeServerProcessId returned no owner PID for " & pipePath &
        " (Windows error " & $osLastError().int32 & "); the pipe opened, " &
        "so a server holds it, but this probe cannot identify the owner " &
        "and will not act on one it has not identified"
      return result
    result.serverPid = serverPid
    # Owner PID known — probe liveness via GetExitCodeProcess. If we
    # can't open the process (access denied or PID reused after exit)
    # we treat the pipe as stale; the recovery path will fall back to a
    # fresh spawn either way.
    let owner = openProcessHandle(
      rqWinProcessQueryLimitedInfo, WINBOOL(0), serverPid)
    if owner == 0:
      let err = osLastError().int32
      if err == rqWinErrorInvalidParameter:
        # ERROR_INVALID_PARAMETER from OpenProcess means the PID does
        # not name a process. That is proof the owner is gone, and the
        # only OpenProcess failure that is.
        result.status = wpsStale
        result.failureReason =
          "owner PID " & $serverPid & " of " & pipePath &
          " no longer exists (OpenProcess: Windows error 87) but the " &
          "pipe persists in NPFS"
      else:
        # Anything else -- ERROR_ACCESS_DENIED above all -- says the
        # process is there and out of this token's reach, which is the
        # same mistake one level down: a daemon running as SYSTEM is
        # alive, not stale, and must not be terminated or competed with.
        result.status = wpsIndeterminate
        result.failureReason =
          "OpenProcess on owner PID " & $serverPid & " of " & pipePath &
          " failed: Windows error " & $err &
          (if err == rqWinErrorAccessDenied:
             ". The owner is running under an account this process cannot " &
             "open (a service running as SYSTEM, typically); it is ALIVE, " &
             "not stale. Re-run elevated if this build must manage it."
           else:
             ". Liveness could not be measured, so the owner is not " &
             "assumed dead.")
      return result
    var exitCode: int32 = 0
    let exitOk = getExitCodeProcessW(owner, addr exitCode)
    discard closeHandleLocal(owner)
    if exitOk == 0:
      result.status = wpsIndeterminate
      result.failureReason =
        "GetExitCodeProcess on owner PID " & $serverPid & " of " & pipePath &
        " failed: Windows error " & $osLastError().int32 &
        "; liveness unmeasured, so the owner is not assumed dead"
      return result
    if exitCode != rqWinStillActive:
      result.status = wpsStale
      result.ownerAlive = false
      result.failureReason =
        "owner PID " & $serverPid & " has exited (exit code " &
        $exitCode & ") but pipe persists in NPFS"
      return result
    result.status = wpsHealthy
    result.ownerAlive = true

  proc stalePipeOwner*(probe: WindowsPipeProbe): StalePipeOwner =
    ## The only constructor for ``StalePipeOwner``, and therefore the
    ## only door to ``terminateStalePipeOwner``.
    ##
    ## Both refusals are ``doAssert`` rather than a quiet fallback on
    ## purpose. "Terminate the owner of a pipe whose owner I could not
    ## identify" is not a degraded request to be serviced conservatively;
    ## it is a statement that the caller's state machine reached a
    ## decision it had no evidence for, and the useful behaviour is to
    ## stop with the reason on screen. Every call site reaches this
    ## through a ``case`` on ``WindowsPipeStatus``, so a new status that
    ## forgets the distinction fails to compile before it can fire.
    doAssert probe.status == wpsStale,
      "stalePipeOwner: refusing to build a terminate target from a " &
      $probe.status & " probe. Only wpsStale means the owner was " &
      "identified AND proven dead; every other status means something " &
      "holds the pipe. Reason recorded by the probe: " & probe.failureReason
    doAssert probe.serverPid > 0,
      "stalePipeOwner: wpsStale probe carries PID " & $probe.serverPid &
      ", which breaks the WindowsPipeProbe invariant. A terminate with a " &
      "non-positive PID is always a bug: there is no such process to kill " &
      "and whatever really holds the pipe survives untouched."
    StalePipeOwner(pidValue: probe.serverPid)

  proc ownerPid*(owner: StalePipeOwner): int32 =
    ## Read accessor; the field itself stays module-private so the type
    ## cannot be filled in from outside.
    owner.pidValue

  proc terminateStalePipeOwner*(owner: StalePipeOwner): bool =
    ## Terminate the owner of a stale runquota pipe so the kernel
    ## reclaims the NPFS object. Returns true on success or when the
    ## owner is already dead. The caller's job is to then spawn a fresh
    ## ``runquotad`` — the recovery path in
    ## ``startAutoRunQuotaIfNeeded`` does both atomically.
    ##
    ## Takes a ``StalePipeOwner`` and not a PID. The argument type IS
    ## the precondition: a caller cannot reach this with the PID of a
    ## process it never identified, because it cannot produce the
    ## argument. The assertion below covers the one remaining way to
    ## make an empty one — Nim permits ``StalePipeOwner()`` even with a
    ## private field — so a zero cannot reach ``OpenProcess`` by any
    ## route.
    let pid = owner.pidValue
    doAssert pid > 0,
      "terminateStalePipeOwner: PID " & $pid & ". A default-constructed " &
      "StalePipeOwner reached the terminate path; the only legitimate " &
      "source is stalePipeOwner(probe) on a wpsStale probe."
    let handle = openProcessHandle(
      rqWinProcessTerminate or rqWinProcessQueryLimitedInfo,
      WINBOOL(0), pid)
    if handle == 0:
      # Likely the process already exited between probe and terminate —
      # treat as success so the caller spawns a fresh daemon.
      return true
    defer: discard closeHandleLocal(handle)
    var exitCode: int32 = 0
    if getExitCodeProcessW(handle, addr exitCode) != 0 and
       exitCode != rqWinStillActive:
      # Already exited; nothing to terminate.
      return true
    result = terminateProcessHandle(handle, 1'i32) != 0
    # Poll briefly so the kernel has time to reap the process and free
    # the NPFS handle. 500ms is enough for a clean Job-Object teardown.
    for _ in 0 ..< 50:
      var ec: int32 = 0
      if getExitCodeProcessW(handle, addr ec) != 0 and
         ec != rqWinStillActive:
        return true
      sleep(10)

  proc defaultRunQuotaWindowsPipePath*(): string =
    ## Canonical per-user runquota pipe path. Mirrors
    ## ``runquota_ipc.defaultEndpoint`` for the Windows branch so callers
    ## that need the literal pipe string (the stale-pipe recovery flow)
    ## don't have to crack the ``Endpoint`` object.
    let endpoint = defaultEndpoint()
    if endpoint.kind == endpointNamedPipe:
      endpoint.path
    else:
      ""

type
  RunQuotaDaemonAnswer* = enum
    ## What the endpoint `connectDefault` resolves to said to a `Hello`.
    rdaAnswered
      ## A daemon completed the handshake: it serves this client.
    rdaRefused
      ## A daemon answered with an RQSP `Error` frame: it is alive, serving
      ## its other clients, and refuses this one. Waiting does not change
      ## that answer, and neither does stopping the daemon -- the next one
      ## refuses the same client for the same reason.
    rdaUnreachable
      ## Nothing answered: no endpoint, nobody listening, a connection closed
      ## or a handshake deadline passed without an answer.

  RunQuotaDaemonProbe* = object
    answer*: RunQuotaDaemonAnswer
    refusal*: string
      ## For `rdaRefused`: the daemon's diagnostic, its message and then its
      ## detail in parentheses when it gave one. Empty otherwise.

proc refusalText(diagnostic: Diagnostic): string =
  result = diagnostic.message
  if diagnostic.detail.len > 0:
    result.add(" (" & diagnostic.detail & ")")

proc probeRunQuotaDaemon*(): RunQuotaDaemonProbe =
  ## The `Hello` round trip of `isRunQuotaDaemonReachable`, keeping apart
  ## the two ways it can fail. A launcher that adopts a shared daemon needs
  ## the difference: a daemon that does not answer may be shutting down and
  ## is worth waiting for, one that refuses is not (`adoptOrStartUserRunQuota`
  ## in `repro_cli_support`). The Windows pipe classification runs first, exactly
  ## as it does for `isRunQuotaDaemonReachable`.
  when defined(windows):
    let endpoint = defaultEndpoint()
    if endpoint.kind == endpointNamedPipe:
      let probe = probeWindowsPipeOwner(endpoint.path)
      case probe.status
      of wpsAbsent, wpsStale:
        # Nothing to talk to, and the caller may act on the name.
        return RunQuotaDaemonProbe(answer: rdaUnreachable)
      of wpsAccessDenied:
        # A daemon is there and this token may not use it. Reported as
        # UNREACHABLE, because it is -- but ``startAutoRunQuotaIfNeeded``
        # reads the same probe and refuses to terminate or spawn on the
        # strength of it. Returning early also avoids a
        # ``connectDefault`` that would fail with the same error 5 after
        # a timeout, turning a millisecond answer into a wedge.
        return RunQuotaDaemonProbe(answer: rdaUnreachable)
      of wpsHealthy, wpsBusy, wpsIndeterminate:
        # Something is serving the name. Let the Hello/HelloOk
        # round-trip below decide; the one thing none of these may do is
        # authorise recovery.
        discard
  try:
    var client = connectDefault()
    client.close()
    RunQuotaDaemonProbe(answer: rdaAnswered)
  except RunQuotaRefusedError as refused:
    RunQuotaDaemonProbe(answer: rdaRefused,
      refusal: refusalText(refused.diagnostic))
  except CatchableError:
    RunQuotaDaemonProbe(answer: rdaUnreachable)

proc isRunQuotaDaemonReachable*(): bool =
  ## Cheap probe used by the CLI to decide whether to fall back to the
  ## path-mode bypass. On Windows we first do a fast WaitNamedPipeW
  ## existence check so an absent daemon fails in milliseconds. M9.R.13c
  ## extends this with a stale-pipe classifier (``probeWindowsPipeOwner``):
  ## a pipe whose server process has exited would previously hang the
  ## Hello round-trip indefinitely, but we now classify it as
  ## unreachable so ``startAutoRunQuotaIfNeeded`` can terminate the dead
  ## owner and spawn fresh. The Hello/HelloOk round-trip still runs for
  ## the healthy case; a healthy classifier means the round-trip will
  ## complete in milliseconds.
  ##
  ## A daemon that REFUSES this client is not reachable either; callers that
  ## must tell the two apart use `probeRunQuotaDaemon`.
  probeRunQuotaDaemon().answer == rdaAnswered

# ---------------------------------------------------------------------------
# A per-user daemon BESIDE the one at the per-user socket.
#
# A daemon at the per-user socket that refuses this client's
# handshake can be neither asked to make way nor used, and stopping it would
# end every other client of the user. So `repro` starts its own beside it, on
# a socket named by its candidate's image: every invocation of that image
# computes the same name and finds the same daemon. It is a per-user daemon
# like the other (idle exit, hold, lifetime lock), in the same verified
# directory, with a log of its own.
# ---------------------------------------------------------------------------

const besideSocketPrefix = "runquotad-"
const besideDigestChars = 12

proc besideUserSocketName*(digest: string): string =
  ## `runquotad-<first 12 hex of digest>.sock` for an image digest
  ## (`sha256:<hex>`); empty for a digest that is not one.
  if not digest.startsWith(ImageDigestPrefix) or
      digest.len < ImageDigestPrefix.len + besideDigestChars:
    return ""
  besideSocketPrefix &
    digest[ImageDigestPrefix.len ..< ImageDigestPrefix.len + besideDigestChars] &
    ".sock"

proc isBesideUserSocket*(path, userSocket: string): bool =
  ## Whether `path` is a daemon-beside socket in the per-user directory of
  ## `userSocket`: what a nested `repro` inherits from one that started one.
  let name = path.extractFilename
  path.parentDir == userSocket.parentDir and
    name.startsWith(besideSocketPrefix) and name.endsWith(".sock") and
    name.len == besideSocketPrefix.len + besideDigestChars + ".sock".len

when defined(posix):
  proc userDaemonLogPath*(socket: string): string =
    ## The log of the per-user daemon at `socket`: `runquotad.log` beside the
    ## per-user socket, and `runquotad-<digest12>.log` beside a daemon-beside
    ## socket, so two daemons of one user never write one file.
    if socket.extractFilename.startsWith(besideSocketPrefix):
      socket.changeFileExt("log")
    else:
      socket.parentDir / userEndpointLogName

type
  RunQuotaHandover* = enum
    ## What became of a running ``runquotad`` this invocation would adopt.
    rhAdopt
      ## Keep using it: it runs the image this install would start, it may
      ## not or cannot be retired, or it is still serving other clients and
      ## will make way once they leave. The caller adopts it as before.
    rhVacated
      ## It ran another build, retired, and has exited: the endpoint is free
      ## and the caller starts this install's ``runquotad``.

  RunQuotaHandoverReport* = object
    handover*: RunQuotaHandover
    note*: string
      ## What the operator should know, or ``""`` when there is nothing to
      ## say (the daemon is this install's, or a service manager owns it).

# ---------------------------------------------------------------------------
# The hold on the daemon this invocation adopted.
#
# AN ADOPTED DAEMON IS KEPT. A daemon that has been asked to retire -- by
# this invocation, or later by another install's -- exits the moment no
# client connection is open, and the connection this invocation's build will
# use is not opened until its first lease: seconds later, after the graph is
# loaded. Without a connection of our own in between, the daemon could exit
# in that gap with nobody starting its replacement, and the build would find
# no daemon at all. So whenever ``decideRunQuotaHandover`` adopts a daemon
# that can be asked to retire, the connection it asked on is KEPT OPEN for
# the rest of the invocation (``releaseAdoptedDaemonHold``): no daemon
# retires under an invocation that adopted it.
#
# PER THREAD, because an invocation is: the user daemon runs builds on
# threads of one process, and each pairs ``startAutoRunQuotaIfNeeded`` with
# ``releaseAutoRunQuotaProcess`` on its own thread. A process-wide hold would
# let one build's release drop the hold another build still relies on.
# ---------------------------------------------------------------------------

#
# ONE HOLD PER INVOCATION, NOT PER STEP. `repro test` and `repro build` run
# the auto-start twice -- once while they prepare the dev env, and again when
# the build opens its session -- and each step paired it with a release. The
# first release let go of an adopted, retiring daemon from another build, and
# it exited before the build's step, which then found no daemon.
# Inside `withInvocationRunQuotaHold` a step's release is deferred to the end
# of the scope, so the hold covers the whole command.
# ---------------------------------------------------------------------------

var
  adoptedDaemonHold {.threadvar.}: RunQuotaClient
  adoptedDaemonHeld {.threadvar.}: bool
  invocationHoldDepth {.threadvar.}: int

proc closeAdoptedDaemonHold() =
  if adoptedDaemonHeld:
    adoptedDaemonHold.close()
    adoptedDaemonHeld = false

proc releaseAdoptedDaemonHold*() =
  ## Close the connection that keeps an adopted daemon from retiring, if
  ## this thread holds one. Idempotent; called when a step is done with
  ## RunQuota (``releaseAutoRunQuotaProcess``). Inside
  ## ``withInvocationRunQuotaHold`` it does nothing: the scope releases the
  ## hold when the invocation ends. Process exit closes it as well, so a path
  ## that never calls this only keeps the old daemon until the process ends.
  if invocationHoldDepth > 0:
    return
  closeAdoptedDaemonHold()

template withInvocationRunQuotaHold*(body: untyped) =
  ## Keep any hold this thread takes on a RunQuota daemon until ``body``
  ## ends, across every step inside it that releases its own. For one
  ## top-level command on its own thread; the user daemon's builds, which
  ## share a process, do not use it.
  inc invocationHoldDepth
  try:
    body
  finally:
    dec invocationHoldDepth
    releaseAdoptedDaemonHold()

proc holdsAdoptedDaemon*(): bool =
  ## Whether this thread holds a connection to a daemon it adopted.
  adoptedDaemonHeld

proc holdAdoptedDaemon(client: var RunQuotaClient) =
  ## Keep ``client`` open until ``releaseAdoptedDaemonHold``. A hold this
  ## thread already had is closed first: one is enough to keep the daemon,
  ## and the newer one is the connection to the daemon now serving.
  closeAdoptedDaemonHold()
  adoptedDaemonHold = client
  adoptedDaemonHeld = true

proc holdRunQuotaDaemon*(): bool =
  ## Connect to the daemon at the default endpoint and HOLD the connection
  ## until ``releaseAdoptedDaemonHold``; ``false`` when nothing answers.
  ##
  ## The hold of an arm ``decideRunQuotaHandover`` does not cover: on POSIX
  ## every invocation that adopts OR STARTS the shared per-user daemon keeps
  ## one connection to it until it ends (see the
  ## RunQuota host configuration notes on the shared per-user daemon) -- a daemon that could not be asked to retire, and the one
  ## this invocation has just started, included. Without it the daemon could
  ## idle out, or be retired by another install's ``repro``, in the gap
  ## before the build opens its first session. The launcher uses it as its
  ## readiness probe too: the first connection that answers is the one kept.
  var client: RunQuotaClient
  try:
    client = connectDefault()
  except CatchableError:
    return false
  holdAdoptedDaemon(client)
  true

# ---------------------------------------------------------------------------
# The settings a retired daemon hands to its replacement.
#
# An operator who caps the per-user daemon without a host file does it with
# budget flags (`runquotad --memory-bytes …`). The daemon `repro` starts in
# place of a retired one passes no budget flag by design ("What the auto-spawn
# passes", RunQuota-Host-Configuration.md), so those flags were lost at every
# image change, silently: a host capped at 16 GiB that way came back with the
# daemon's default of 75% of physical memory after another install's `repro`
# ran.
# So before a daemon is asked to retire, what it pinned by flag is read from
# its own `topology` report and turned back into the flags that set it, and
# the replacement is started with them. A pin that cannot be turned back into
# a flag keeps the daemon from being asked at all.
#
# The flags are left in a file beside the per-user socket, because a busy
# daemon exits after its last client and a LATER invocation starts its
# replacement. It holds the pins of the daemon being retired now, or
# nothing: it is written when that daemon agrees to retire and cleared by
# every other answer (a daemon that stays, or one not asked), so flags left
# for a daemon an operator has since stopped or replaced by hand are not
# applied to a later start. It is read back through an allowlist and removed
# by the start that applies it, which also drops it if that start fails. The
# replacement it starts has no idle exit: after one, the next start would
# have nothing to carry. Only the POSIX per-user start applies it; on
# Windows a daemon with pinned budget flags is not asked to retire.
# ---------------------------------------------------------------------------

type
  RunQuotaCarriedSettings* = object
    args*: seq[string]
      ## The `runquotad` flags that reproduce what the daemon pinned by flag.
    uncarried*: seq[string]
      ## Pinned keys no flag here can reproduce, or why the pins could not be
      ## read. Non-empty means the daemon must not be asked to retire.

const carriedSettingsName = "runquotad.carried-flags"

proc carriedSettingsPath*(socket: string): string =
  ## Where the flags a retired per-user daemon hands on are left: beside its
  ## socket, in the private endpoint directory.
  socket.parentDir / carriedSettingsName

proc isPoolName(name: string): bool =
  name.len > 0 and name.allCharsInSet({'A' .. 'Z', 'a' .. 'z', '0' .. '9',
    '_', '-', '.'})

proc carriedDaemonSettings*(topology: JsonNode): RunQuotaCarriedSettings =
  ## The flags that reproduce what a daemon pinned by flag, read from its
  ## `topology` inspection (`host_config.pinned_by_flags` and the values in
  ## force). A daemon that does not report its pins cannot have them carried.
  if topology.isNil or topology.kind != JObject or
      not topology.hasKey("host_config") or
      topology["host_config"]{"pinned_by_flags"}.isNil or
      topology["host_config"]["pinned_by_flags"].kind != JArray:
    result.uncarried.add("its pinned settings (it does not report them)")
    return
  var memory = -1'i64
  var cpu = -1'i64
  let machines = topology{"machines"}
  if not machines.isNil and machines.kind == JArray:
    for machine in machines:
      if machine{"id"}.getStr == DefaultMachineId:
        memory = machine{"memory_bytes"}.getBiggestInt(-1)
        cpu = machine{"cpu_milli"}.getBiggestInt(-1)
  let pools = topology{"pools"}
  for node in topology["host_config"]["pinned_by_flags"]:
    let key = node.getStr
    if key == "machine.memory_bytes" and memory > 0:
      result.args.add(["--memory-bytes", $memory])
    elif key == "machine.cpu_milli" and cpu > 0:
      result.args.add(["--cpu-milli", $cpu])
    elif key.startsWith("pools.") and isPoolName(key["pools.".len .. ^1]):
      let name = key["pools.".len .. ^1]
      var units = -1
      if not pools.isNil and pools.kind == JArray:
        for pool in pools:
          if pool{"name"}.getStr == name and pool{"source"}.getStr == "flag":
            units = pool{"units"}.getInt(-1)
      if units >= 0:
        result.args.add(["--pool", name & "=" & $units])
      else:
        result.uncarried.add(key)
    else:
      result.uncarried.add(key)

proc validCarriedArgs(args: seq[string]): bool =
  ## Only the three budget flags, each with a value of its own shape.
  if args.len mod 2 != 0:
    return false
  var i = 0
  while i < args.len:
    let value = args[i + 1]
    case args[i]
    of "--memory-bytes", "--cpu-milli":
      if value.len == 0 or not value.allCharsInSet(Digits):
        return false
    of "--pool":
      let parts = value.split('=', maxsplit = 1)
      if parts.len != 2 or not isPoolName(parts[0]) or parts[1].len == 0 or
          not parts[1].allCharsInSet(Digits):
        return false
    else:
      return false
    i += 2
  true

proc writeCarriedSettings*(socket: string; args: seq[string]) =
  ## Leave `args` for the start that replaces the daemon at `socket`; with
  ## no args, remove any left before. Owner-only, like the directory.
  let path = carriedSettingsPath(socket)
  if args.len == 0:
    discard tryRemoveFile(path)
    return
  writeFile(path, args.join("\n") & "\n")
  setFilePermissions(path, {fpUserRead, fpUserWrite})

proc readCarriedSettings*(socket: string): tuple[args: seq[string];
                                                 warning: string] =
  ## The flags a retired daemon left for its replacement, or none. A file
  ## that holds anything but the allowlisted budget flags is not applied,
  ## and the warning says so.
  let path = carriedSettingsPath(socket)
  if not fileExists(path):
    return
  var args: seq[string]
  try:
    for line in readFile(path).splitLines():
      if line.len > 0:
        args.add(line)
  except CatchableError as error:
    result.warning = "could not read " & path & ": " & error.msg
    return
  if not validCarriedArgs(args):
    result.warning = path & " holds something other than --memory-bytes, " &
      "--cpu-milli and --pool settings; not applied"
    return
  result.args = args

proc clearCarriedSettings*(socket: string) =
  ## The start that applied the carried flags is done with them.
  discard tryRemoveFile(carriedSettingsPath(socket))

proc withCarriedSettings*(budgetArgs, carried: seq[string]): seq[string] =
  ## The budget flags to start a replacement with: `budgetArgs` (the
  ## auto-spawn's own, at most the explicit `REPROBUILD_RUNQUOTA_MEMORY_BYTES`
  ## override), and every carried flag `budgetArgs` does not already set. An
  ## explicit override is a statement for this start, so it wins.
  result = budgetArgs
  var i = 0
  while i + 1 < carried.len:
    let flag = carried[i]
    var already = false
    if flag != "--pool":
      already = flag in budgetArgs
    else:
      let name = carried[i + 1].split('=', maxsplit = 1)[0]
      for j in 0 ..< budgetArgs.len - 1:
        if budgetArgs[j] == "--pool" and
            budgetArgs[j + 1].split('=', maxsplit = 1)[0] == name:
          already = true
    if not already:
      result.add([flag, carried[i + 1]])
    i += 2

proc decideRunQuotaHandover*(candidate: string;
                             vacateWaitMs = 5_000): RunQuotaHandoverReport =
  ## Ask the ``runquotad`` at the default endpoint to make way for
  ## ``candidate`` -- the ``runquotad`` this invocation would start in its
  ## place -- unless it already runs that image
  ## (reprobuild-specs/RunQuota-Host-Configuration.md, "A daemon from another
  ## build makes way").
  ##
  ## WHY. On Windows the daemon outlives every build, so after an installer
  ## replaced the bundle it kept serving the new ``repro`` from the old image
  ## for as long as its user stayed logged on.
  ## Since 2026-11-11 the shared per-user daemon on POSIX outlives every
  ## build too, and its adopt-or-start asks the same question of it
  ## (reprobuild-specs/RunQuota-Host-Configuration.md, "The shared per-user
  ## daemon (POSIX)").
  ##
  ## WHAT IT NEVER DOES is end work in flight. A daemon that retires keeps
  ## serving every client it has and exits once none is connected. When it
  ## reports no other client, this proc waits for the exit, at most
  ## ``vacateWaitMs``, asking again while it waits so that a daemon some
  ## other client reached meanwhile -- or this install's daemon, already
  ## started by a concurrent invocation -- is recognised at once instead of
  ## after the whole wait. Whenever the caller is to adopt a daemon that
  ## can retire -- this install's, or one serving others -- this proc HOLDS
  ## a connection to it (see
  ## ``releaseAdoptedDaemonHold``), so it cannot exit under the build that
  ## adopted it; a later build starts the new one.
  ##
  ## Identity is the image's content digest (``imageDigestOf``), never a
  ## version string: two installs can share a version and differ by many
  ## commits. A candidate that cannot be digested proves nothing, so nothing
  ## is asked.
  result = RunQuotaHandoverReport(handover: rhAdopt)
  if candidate.len == 0:
    return
  let digest = imageDigestOf(candidate)
  if digest.len == 0:
    return
  let endpoint = defaultEndpoint()
  let reason = "repro would start " & candidate
  var client: RunQuotaClient
  try:
    client = connectDefault()
  except CatchableError:
    # Gone between the caller's probe and here: nothing to adopt, and the
    # caller's own spawn path is what handles an absent daemon.
    result.handover = rhVacated
    return
  if not client.supportsRetirement():
    let version = client.daemonVersion
    let minor = client.capabilities.protocolMinor
    client.close()
    result.note = "the running runquotad (" & version & ", protocol minor " &
      $minor & ") predates RetireDaemon, so it cannot be asked to make way " &
      "for " & candidate & "; if it is from a replaced install, stop it " &
      "once no build is running and the next build starts this one's"
    return
  # WHAT IT PINNED GOES WITH IT, OR IT STAYS (see "The settings a retired
  # daemon hands to its replacement" above). The daemon's image is known
  # only from its answer to the request, so a daemon whose pins cannot be
  # carried is not asked at all: it is adopted and held, whichever image it
  # runs (for this install's own it changes nothing; it would have stayed).
  var carried: RunQuotaCarriedSettings
  try:
    carried = carriedDaemonSettings(parseJson(
      client.inspectionJson("topology")))
  except CatchableError as error:
    carried.uncarried.add("its pinned settings (they could not be read: " &
      error.msg & ")")
  when not defined(posix):
    # Only the POSIX per-user start applies carried flags: elsewhere a
    # replacement would be started without them, so a pinned daemon stays.
    if carried.args.len > 0:
      carried.uncarried.add("its pinned budget (" & carried.args.join(" ") &
        "), which a replacement on this platform is not started with")
  if carried.uncarried.len > 0:
    # Flags an earlier request left are not this daemon's to hand on.
    when defined(posix):
      writeCarriedSettings(endpoint.path, @[])
    holdAdoptedDaemon(client)
    result.note = "the running runquotad pins " &
      carried.uncarried.join(", ") & " by flag, which a replacement could " &
      "not be given, so it was not asked to make way for " & candidate &
      "; if it is from another build, stop it and start it again with " &
      "those flags, or set them in the host file"
    return
  var answer: DaemonRetirementMessage
  try:
    answer = client.retireDaemon(expectedImageDigest = digest,
      reason = reason)
  except CatchableError as error:
    client.close()
    if not daemonReachable(endpoint):
      # It went while being asked: the endpoint is free, as on the arm above.
      result.handover = rhVacated
      return
    result.note = "could not ask the running runquotad to make way for " &
      candidate & ": " & error.msg
    return
  # The file holds the pins of the daemon being retired NOW, or nothing: a
  # daemon that stays (current, refused, managed) leaves no file behind, so
  # flags an earlier request left -- for a daemon an operator has since
  # stopped or replaced by hand -- are never applied to a later start.
  when defined(posix):
    try:
      writeCarriedSettings(endpoint.path,
        if answer.decision == retirementRetiring: carried.args else: @[])
    except CatchableError as error:
      if answer.decision == retirementRetiring and carried.args.len > 0:
        result.note = "the running runquotad is retiring, but the budget " &
          "it pinned (" & carried.args.join(" ") & ") could not be left " &
          "for its replacement (" & error.msg & "); the replacement starts " &
          "without it"
  case answer.decision
  of retirementManaged:
    # The service manager owns its lifetime; no client can retire it, so
    # there is nothing to hold it against.
    client.close()
    return
  of retirementCurrent:
    # THIS INSTALL'S DAEMON, adopted and held: another install's `repro`
    # could otherwise retire it in the gap before this build's session.
    holdAdoptedDaemon(client)
    return
  of retirementRefused:
    holdAdoptedDaemon(client)
    result.note = "the running runquotad (pid " & $answer.daemonProcessId &
      ") is from another build than " & candidate & " and did not make " &
      "way: " & answer.detail
    return
  of retirementDeclined:
    # A BUSY DAEMON IS JOINED, NOT RETIRED: two current builds of one user
    # must not retire each other's daemon in turn, under work in flight.
    # Another client is using it, so it stays, and nothing marks it
    # retiring: when this build and the others leave, it idles out as any
    # per-user daemon does, and the next build after that starts this
    # install's. Held like `current`, so it cannot idle out under this build
    # before its session opens.
    holdAdoptedDaemon(client)
    result.note = "the running runquotad (pid " & $answer.daemonProcessId &
      ", image " & answer.daemonImageDigest & ") is from another build " &
      "than " & candidate & " (" & digest & ") and is serving other " &
      "clients, so this build joins it; once it is idle, the next build " &
      "starts this install's. `runquota daemon pin` makes every session of " &
      "this user name one runquotad"
    return
  of retirementRetiring:
    if answer.otherConnections > 0'u32:
      # ADOPTED, AND HELD: this connection stays open until the invocation is
      # done, so the daemon cannot exit between now and the build's session.
      holdAdoptedDaemon(client)
      result.note = "the running runquotad (pid " & $answer.daemonProcessId &
        ") is from another build than " & candidate & "; it serves this " &
        "build and exits once its " & $answer.otherConnections &
        " other client(s) and this build disconnect, and the next build " &
        "starts this install's"
      return
    # CLOSED BEFORE THE WAIT: this connection is one of the daemon's clients,
    # and a retiring daemon exits only once none is left.
    client.close()
    var waited = 0
    while waited <= vacateWaitMs:
      var probe: RunQuotaClient
      try:
        probe = connectDefault()
      except CatchableError:
        # Nothing answers (or the answer was the close of a daemon that has
        # decided to go): the endpoint is being freed for this install's.
        result.handover = rhVacated
        return
      var again: DaemonRetirementMessage
      var asked = false
      if probe.supportsRetirement():
        try:
          again = probe.retireDaemon(expectedImageDigest = digest,
            reason = reason)
          asked = true
        except CatchableError:
          discard
      if asked and again.decision in {retirementCurrent, retirementManaged}:
        # A concurrent invocation already replaced it with a daemon this
        # install would start (or one a service manager owns): adopt that,
        # held as on the first arm when it is ours.
        if again.decision == retirementCurrent:
          holdAdoptedDaemon(probe)
        else:
          probe.close()
        return
      if asked and ((again.decision == retirementRetiring and
          again.otherConnections > 0'u32) or
          again.decision == retirementDeclined):
        # Another client reached the retiring daemon before it went, so it
        # serves on; adopt it and hold it, as above, without waiting longer.
        # A daemon at `DeclinedRetirementMinor` answers this second request
        # `declined` (it is busy again); it was already marked retiring by
        # the first, which stands, so it is the same case.
        holdAdoptedDaemon(probe)
        result.note = "the running runquotad (pid " &
          $again.daemonProcessId & ") is from another build than " &
          candidate & " and is retiring, but another client reached it " &
          "first; it serves this build and exits after it"
        return
      probe.close()
      sleep(50)
      waited += 50
    # STILL ANSWERING AFTER THE WHOLE WAIT, with nobody else on it each time
    # it was asked: it is serving clients too short-lived to be counted. It
    # is retiring and serves this build; hold it so it stays for the build.
    var last: RunQuotaClient
    try:
      last = connectDefault()
    except CatchableError:
      result.handover = rhVacated
      return
    holdAdoptedDaemon(last)
    result.note = "the running runquotad (pid " & $answer.daemonProcessId &
      ") is from another build than " & candidate & " and is retiring, " &
      "but did not exit within " & $vacateWaitMs & " ms; it serves this build"

type
  RunQuotaPoolDeclaration* = object
    ## What declaring a build's pools to the daemon came to.
    supported*: bool
      ## False when the daemon predates ``DeclarePools``: nothing was sent,
      ## and it admits only the pools its host file or ``--pool`` flags size.
    diagnostic*: string
      ## Why the declaration did not happen, when it did not.
    pools*: seq[DeclaredPoolWire]
      ## Per pool: the capacity declared, the cap in force and its source
      ## (``flag`` / ``host-file`` / ``declared``).

var poolDeclarationUnsupportedReported = false

proc reportPoolDeclarationUnsupported*(declaration: RunQuotaPoolDeclaration;
                                       pools: openArray[string]) =
  ## Say ONCE per process that the daemon could not be told this build's
  ## pools, naming them, so a later ``lease request exceeds named-pool
  ## budget`` refusal has its cause on the screen beside it.
  if declaration.supported or pools.len == 0 or
      poolDeclarationUnsupportedReported:
    return
  poolDeclarationUnsupportedReported = true
  try:
    stderr.writeLine("repro: warning: " & declaration.diagnostic &
      "; this build uses the pools " & pools.join(", ") & ", so its leases " &
      "in any of them that runquotad does not size will be refused. Update " &
      "runquotad, or size them in its host file (runquota config set " &
      "pools.NAME N).")
  except IOError, OSError:
    discard

proc declarePoolsOn(session: var RunQuotaSession;
                    pools: openArray[tuple[name: string; capacity: uint32]]):
    RunQuotaPoolDeclaration =
  var wire: seq[NamedPoolCapWire] = @[]
  for pool in pools:
    if pool.name.len > 0 and pool.capacity > 0'u32:
      wire.add(NamedPoolCapWire(name: pool.name, units: pool.capacity))
  if wire.len == 0:
    return RunQuotaPoolDeclaration(supported: true)
  if not session.client[].supportsPoolDeclarations():
    return RunQuotaPoolDeclaration(supported: false,
      diagnostic: "the running runquotad (" &
        session.client[].daemonVersion & ", protocol minor " &
        $session.client[].capabilities.protocolMinor & ") predates pool " &
        "declarations")
  let answer = session.declarePools(wire)
  RunQuotaPoolDeclaration(supported: true, pools: answer.pools)

proc declareRunQuotaPools*(session: ReproRunQuotaSession;
                           pools: openArray[tuple[name: string;
                                                  capacity: uint32]]):
    RunQuotaPoolDeclaration =
  ## Tell the daemon the named pools this build uses and the capacity the
  ## build declares for each (its ``buildPool(name, capacity)``), before any
  ## lease in them is requested.
  ##
  ## THIS IS HOW A RECIPE'S POOLS REACH RUNQUOTA, and it replaced passing them
  ## as ``runquotad --pool`` flags when reprobuild spawned the daemon
  ## (reprobuild-specs/RunQuota-Host-Configuration.md, "Pools a build
  ## declares"). Flags reached only a daemon this process started, and they
  ## pinned the pool for that daemon's whole life against the host file and
  ## ``runquota config set``. A declaration reaches whatever daemon serves the
  ## host -- the installed service, or one another build started -- and sits
  ## UNDER the host file: the operator's ``[pools]`` entry wins, and it leaves
  ## with this session.
  ##
  ## A REFUSAL IS RETURNED, NOT RAISED, like ``declareRunQuotaExtension``'s:
  ## a daemon too old to take the declaration is a reason to warn, and the
  ## leases it then refuses carry their own diagnostic.
  if session.isNil or not session.active:
    return RunQuotaPoolDeclaration(supported: false,
      diagnostic: "runquota session is not active")
  try:
    declarePoolsOn(session.session, pools)
  except CatchableError as err:
    RunQuotaPoolDeclaration(supported: false, diagnostic: err.msg)

proc refuseInvalidMemoryCap(cap: ActionMemoryCap) =
  ## A `RUNQUOTA_MEMORY_CAP` that is none of the accepted values refuses
  ## the launch, before the lease is marked starting (so the lease is
  ## released having started nothing), naming the variable.
  if cap.resolution.error.len > 0:
    raise newException(ReproRunQuotaError, cap.resolution.error)

proc runWithRunQuota*(request: ReproResourceRequest;
                      command: ReproCommandSpec;
                      memoryCap = ReproMemoryCapPolicy()):
    ReproRunQuotaExecution =
  ## ``memoryCap`` is the build's memory-cap policy, resolved by the engine
  ## that started this helper and passed on its command line; the helper
  ## reads neither the host file nor the variable itself.
  var client = connectDefault()
  try:
    var session = client.registerSession("reprobuild action", "0.1.0")
    # The helper path's own session: declare the one pool this lease uses,
    # exactly as the inline path declares the build's (see
    # ``declareRunQuotaPools``), so the lease is admissible on a daemon this
    # build did not start.
    if request.namedPool.len > 0:
      let declaration = declarePoolsOn(session,
        [(name: request.namedPool, capacity: request.namedPoolCapacity)])
      reportPoolDeclarationUnsupported(declaration, [request.namedPool])
    # Under an inherited parent (the engine that started this helper runs
    # inside another supervised tree), a sub-lease of it.
    var parent = parentForSession(client)
    var lease = session.leaseWaiting(parent, request)
    result.leaseId = lease.id.value
    try:
      let cap = resolveActionMemoryCap(memoryCap, lease.memoryCap)
      refuseInvalidMemoryCap(cap)
      lease.markStarting()
      var spec = launchSpec(command.applyGrant(lease,
        client.supportsSubLeases()))
      spec.applyActionMemoryCap(cap)
      var child = launchProcess(spec)
      let capNote = cap.actionMemoryCapNote(child.info)
      try:
        lease.markRunning(
          childProcessId = child.info.processId,
          processGroupId = child.info.processGroupId,
          cleanupRegistered = true)
      except CatchableError:
        # THE DAEMON DID NOT ANSWER THE REPORT. The daemon records a running
        # lease before it acknowledges `LeaseRunning`, so an unanswered child
        # may be charged by nothing after a daemon restart. This launcher has
        # not reaped it and still owns it, so it ends it (as the inline path,
        # `startGrantedWithRunQuota`, does) and the error goes on.
        try:
          discard child.cancelAndWait()
          child.close()
        except CatchableError:
          discard
        raise
      let completion = child.waitForCompletion()
      let outcome = finishOutcome(completion, child)
      let capBlock = cap.finishBlock(completion)
      child.close()
      lease.finish(
        outcome = outcome,
        peakMemoryBytes = completion.peakResidentMemoryBytes,
        processCount = completion.processCount,
        totals = completion.totals,
        cpuProfile = completion.cpuProfile,
        sizing = completion.finishSizing(),
        memoryCap = capBlock)
      result = ReproRunQuotaExecution(
        leaseId: lease.id.value,
        exitCode: completion.exitCode,
        exited: completion.exited,
        signaled: completion.signaled,
        signal: completion.signal,
        stdout: completion.stdout,
        stderr: completion.stderr,
        stdoutBytes: completion.stdoutBytes,
        stderrBytes: completion.stderrBytes,
        elapsedMillis: completion.elapsedMillis,
        peakResidentMemoryBytes: completion.peakResidentMemoryBytes,
        processCount: completion.processCount,
        backendName: child.info.backend.name,
        leaseFinishedSent: true,
        memoryCapGrant: lease.memoryCap,
        memoryCapBlock: capBlock,
        memoryCapExceeded: outcome.kind == lfCapExceeded,
        memoryCapNote: capNote,
        memoryCapReport: actionMemoryCapReport(request.label,
          request.runQuotaStatsKey, lease.memoryCap, capBlock,
          killed = outcome.kind == lfCapExceeded))
    except CatchableError:
      if lease.active and lease.state == leaseClientStarting:
        lease.finish(outcome = launchFailed())
        result.leaseFinishedSent = true
      raise
    finally:
      if lease.active:
        lease.release()
        result.leaseReleased = true
      if session.active:
        session.closeSession()
  except ReproRunQuotaDeadlockError:
    raise
  except CatchableError as err:
    raise newException(ReproRunQuotaError, err.msg)
  finally:
    client.close()

proc noteMemoryCap(execution: var ReproRunQuotaExecution;
                   grant: GrantMemoryCap; capBlock: FinishMemoryCap;
                   outcome: LeaseFinish; note: string) =
  ## What the execution says of its memory cap: the grant and the block the
  ## finish carried, whether the cap killed the tree, and the launch's
  ## not-enforced note.
  execution.memoryCapGrant = grant
  execution.memoryCapBlock = capBlock
  execution.memoryCapExceeded = outcome.kind == lfCapExceeded
  execution.memoryCapNote = note

proc executionFromCompletion(leaseId: uint64; completion: ProcessCompletion;
                             backendName: string; leaseFinishedSent,
                             leaseReleased: bool): ReproRunQuotaExecution =
  ReproRunQuotaExecution(
    leaseId: leaseId,
    exitCode: completion.exitCode,
    exited: completion.exited,
    signaled: completion.signaled,
    signal: completion.signal,
    stdout: completion.stdout,
    stderr: completion.stderr,
    stdoutBytes: completion.stdoutBytes,
    stderrBytes: completion.stderrBytes,
    elapsedMillis: completion.elapsedMillis,
    peakResidentMemoryBytes: completion.peakResidentMemoryBytes,
    processCount: completion.processCount,
    backendName: backendName,
    leaseFinishedSent: leaseFinishedSent,
    leaseReleased: leaseReleased)

proc openBridgeReporter*(project = ""; entryPoint = ""): ReproBridgeReporter =
  ## The reporter for a build that joined a jobserver bridge, or nil when its
  ## actions run unreported: no `RUNQUOTA_BRIDGE_LEASE`, no daemon, or one
  ## that predates sub-leases. Never raises.
  let bridge = bridgeLeaseFromEnvironment()
  if bridge.isNone:
    return nil
  var reporter = ReproBridgeReporter(bridge: bridge.get())
  try:
    reporter.client = connectDefault()
    if not reporter.client.supportsSubLeases():
      reporter.client.close()
      return nil
    reporter.session = reporter.client.registerSession(
      "reprobuild bridge actions", "0.1.0", project, entryPoint)
    reporter.active = true
    reporter
  except CatchableError:
    try:
      reporter.client.close()
    except CatchableError:
      discard
    nil

proc disable(reporter: ReproBridgeReporter) =
  ## Stops reporting for the rest of the build. Closing the CONNECTION
  ## withdraws a reporting request left queued (``requestReportingSubLease``)
  ## and ends what the session still holds.
  if reporter.isNil or not reporter.active:
    return
  reporter.active = false
  try:
    reporter.client.close()
  except CatchableError:
    discard

proc close*(reporter: ReproBridgeReporter) =
  ## Ends the reporter's session at the end of the build.
  if reporter.isNil or not reporter.active:
    return
  try:
    reporter.session.closeSession()
  except CatchableError:
    discard
  reporter.disable()

proc beginReport*(reporter: ReproBridgeReporter;
                  label, commandStatsId: string): ReproActionReport =
  ## The reporting-only sub-lease for one action about to launch, or an
  ## inactive report. A request refused, denied or not granted within its
  ## bound leaves this action unreported and turns reporting off for the
  ## rest of the build: the work must never wait on its own record.
  if reporter.isNil or not reporter.active:
    return
  try:
    result.lease = reporter.session.requestReportingSubLease(reporter.bridge,
      label, boundedCommandStatsKey(commandStatsId))
    result.reporter = reporter
    result.active = true
  except CatchableError:
    reporter.disable()

proc abandonReport*(report: var ReproActionReport) =
  ## Gives back a report whose action never started (its launch failed).
  if not report.active:
    return
  report.active = false
  if not report.reporter.active:
    return
  try:
    report.lease.finish(outcome = launchFailed())
  except CatchableError:
    discard
  try:
    report.lease.release()
  except CatchableError:
    report.reporter.disable()

proc attachReport*(running: sink ReproDirectRunningProcess;
                   report: ReproActionReport): ReproDirectRunningProcess =
  ## `running`, with `report` tied to the action it records: the sub-lease
  ## is marked starting and running with the child's identity, and is
  ## finished with its totals when the action is reaped (``finishCompleted``,
  ## ``cancelAndWait``). Never raises: a failed mark leaves the action
  ## unreported.
  result = running
  result.report = report
  if not result.report.active:
    return
  try:
    result.report.lease.markStarting()
    result.report.lease.markRunning(
      childProcessId = result.child.info.processId)
  except CatchableError:
    result.report.active = false
    result.report.reporter.disable()

proc finishReport(running: var ReproDirectRunningProcess;
                  completion: ProcessCompletion) =
  ## Finishes and releases the action's report with what `wait4` returned.
  ## A failure leaves the action unreported; it never changes its result.
  if not running.report.active:
    return
  running.report.active = false
  if not running.report.reporter.active:
    return
  try:
    running.report.lease.finish(
      outcome = finishOutcome(completion, running.child),
      peakMemoryBytes = completion.peakResidentMemoryBytes,
      processCount = completion.processCount,
      totals = completion.totals,
      cpuProfile = completion.cpuProfile,
      sizing = completion.finishSizing())
    running.report.lease.release()
  except CatchableError:
    running.report.reporter.disable()

proc startDirect*(command: ReproCommandSpec): ReproDirectRunningProcess =
  ## Launch ``command.argv`` directly, with no shell and no RunQuota lease.
  ## The shared process backend preserves argument boundaries and drains child
  ## output while the command runs, including on Windows.
  try:
    result.child = launchProcess(launchSpec(command))
    result.active = true
  except CatchableError as err:
    raise newException(ReproRunQuotaError, err.msg)

proc processId*(running: ReproDirectRunningProcess): int =
  int(running.child.info.processId)

proc leaseId*(running: ReproRunQuotaRunningProcess): uint64 =
  ## The daemon-assigned id of the lease this process runs under. Read-only:
  ## it exists so a caller whose cleanup could not establish completion or
  ## release can name the lease it left unresolved
  ## (RunQuota-Protocol-And-Client-Libraries.md, "Ownership Across a Batched
  ## Client Launch").
  running.lease.id.value

proc processId*(running: ReproRunQuotaRunningProcess): int =
  ## The OS process id of the launched child, for the same disclosure as
  ## ``leaseId``. 0 when no child was launched.
  int(running.child.info.processId)

proc leaseId*(queued: ReproRunQuotaQueuedProcess): uint64 =
  ## The daemon-assigned id of the queued lease, so a failed cancellation can
  ## name the lease it may have left queued.
  queued.lease.id.value

proc pollCompletion*(running: var ReproDirectRunningProcess): bool =
  if running.completed:
    return true
  if not running.active:
    return false
  running.child.pollCompletion()

proc finishCompleted*(running: var ReproDirectRunningProcess):
    ReproRunQuotaExecution =
  if running.completed:
    return running.execution
  if not running.active:
    raise newException(ReproRunQuotaError, "direct process is not active")
  try:
    if not running.child.pollCompletion():
      discard running.child.waitForCompletion()
    let completion = running.child.completion
    let backendName = running.child.info.backend.name
    running.finishReport(completion)
    running.child.close()
    running.execution = executionFromCompletion(
      0'u64,
      completion,
      backendName,
      leaseFinishedSent = false,
      leaseReleased = false)
    running.completed = true
    running.active = false
    running.execution
  except CatchableError as err:
    raise newException(ReproRunQuotaError, err.msg)

proc cancelAndWait*(running: var ReproDirectRunningProcess):
    ReproRunQuotaExecution =
  if running.completed:
    return running.execution
  if not running.active:
    raise newException(ReproRunQuotaError, "direct process is not active")
  try:
    let completion = running.child.cancelAndWait()
    let backendName = running.child.info.backend.name
    running.finishReport(completion)
    running.child.close()
    running.execution = executionFromCompletion(
      0'u64,
      completion,
      backendName,
      leaseFinishedSent = false,
      leaseReleased = false)
    running.completed = true
    running.active = false
    running.execution
  except CatchableError as err:
    raise newException(ReproRunQuotaError, err.msg)

# ---------------------------------------------------------------------------
# Why the engine has no RunQuota session, and what its bypass fallback may do.
#
# The engine falls back to running actions unleased when RunQuota cannot be
# used and the build mode allows it. That is right when no daemon exists at
# all, and wrong to do in SILENCE when an endpoint exists and refuses this
# process: a process started before its user joined the rendezvous group is
# refused by the socket's mode (`EACCES`), and its build then ran outside
# every budget with nothing said but the generic bypass header. So the
# failure is classified, and:
#
# * every kind but `refAbsent` is warned about, once per engine run, naming
#   the endpoint, the error and what it usually means;
# * `RUNQUOTA_STRICT` turns every kind, absence included, into a refusal of
#   the build before any action launches unleased;
# * a refusal by the CLASS the build names (`RUNQUOTA_CLASS`,
#   `refClassRefused`) stops the build whatever `RUNQUOTA_STRICT` says: the
#   work asked for a reservation, and running it unleased would put it
#   outside every budget, which is what the class socket's refusal exists to
#   prevent. Once a class is named every failure to reach it is such a
#   refusal (`runquota_client.connectForClass` lists them), as RunQuota's
#   own launchers decide (`tryConnectDefault`, `unleasedFallback`).
#
# This mirrors RunQuota's own client library (`unleasedFallback`), so `repro`
# and `runquota run` say the same thing about the same endpoint. It is
# written here rather than imported because the RunQuota revision this tree
# builds against predates it.
# ---------------------------------------------------------------------------

const
  RunQuotaStrictEnvVar* = "RUNQUOTA_STRICT"
    ## Set to anything but empty or `0`: no action runs unleased because
    ## RunQuota could not be used; the build fails instead.

type
  RunQuotaEndpointFailureKind* = enum
    refNone          ## connected: there is no failure
    refAbsent        ## no endpoint at the path (ENOENT, ENOTDIR)
    refRefused       ## the endpoint exists and may not be used (EACCES, EPERM)
    refNotListening  ## a socket file with nothing listening (ECONNREFUSED)
    refUntrusted     ## the endpoint failed RunQuota's trust checks
    refOther         ## anything else, including a refused Hello
    refClassRefused  ## the class `RUNQUOTA_CLASS` names cannot be reached:
                     ## its socket refused this process, or any other
                     ## failure while a class is named. Never run unleased.

  RunQuotaEndpointFailure* = object
    kind*: RunQuotaEndpointFailureKind
    endpoint*: string
      ## The path the failure is about: for `refClassRefused`, the path
      ## whose connect failed (the class's socket, or the shared endpoint
      ## when the class has no socket and the client went there); the
      ## endpoint connected to otherwise.
    errorName*: string
    detail*: string
    byCredentials*: bool
      ## `refClassRefused` only: the kernel refused the connect to
      ## `endpoint` for THIS PROCESS'S credentials (`EACCES` or `EPERM` from
      ## `connect(2)` or the endpoint's `stat`, for the socket's mode or a
      ## directory on its path), the one class refusal that depends on
      ## which process connects (`runQuotaRefusedByCredentials`). Never
      ## set for a path the client's own trust check refused.
    classCause*: ClassRefusalCause
      ## `refClassRefused` only: why the class could not be reached, as the
      ## client read it from the connect that failed
      ## (`ClassSocketRefusedError.cause`), or as `runQuotaFailureUnderClass`
      ## reads it from a failure the client did not classify. The hint
      ## follows it (`runQuotaFailureHint`), as RunQuota's own launchers'
      ## does (`runquota_client.failureHint`).

  ReproRunQuotaConnectError* = object of ReproRunQuotaError
    ## ``openRunQuotaSession`` could not get a session; ``failure`` says why.
    failure*: RunQuotaEndpointFailure

proc runQuotaOsErrorName(code: int32): string =
  when defined(windows):
    case code
    of 2: "ERROR_FILE_NOT_FOUND"
    of 3: "ERROR_PATH_NOT_FOUND"
    of 5: "ERROR_ACCESS_DENIED"
    of 123: "ERROR_INVALID_NAME"
    of 206: "ERROR_FILENAME_EXCED_RANGE"
    of 231: "ERROR_PIPE_BUSY"
    else: "error " & $code
  else:
    if code == EACCES: "EACCES"
    elif code == EPERM: "EPERM"
    elif code == ECONNREFUSED: "ECONNREFUSED"
    elif code == ENOENT: "ENOENT"
    elif code == ENOTDIR: "ENOTDIR"
    elif code == ETIMEDOUT: "ETIMEDOUT"
    elif code == ECONNRESET: "ECONNRESET"
    elif code == EPIPE: "EPIPE"
    elif code == ENAMETOOLONG: "ENAMETOOLONG"
    else: "errno " & $code

proc runQuotaOsErrorKind(code: int32): RunQuotaEndpointFailureKind =
  when defined(windows):
    case code
    of 2, 3: refAbsent
    of 5: refRefused
    else: refOther
  else:
    if code == ENOENT or code == ENOTDIR: refAbsent
    elif code == EACCES or code == EPERM: refRefused
    elif code == ECONNREFUSED: refNotListening
    else: refOther

proc singleLine(text: string): string =
  text.replace('\n', ' ').replace('\r', ' ').strip()

const RunQuotaClassEnvVar = "RUNQUOTA_CLASS"
  ## The class this process's work claims (`runquota_client.connectDefault`
  ## reads the same variable to pick the class's socket).

proc runQuotaClassNamed(): string =
  getEnv(RunQuotaClassEnvVar).strip()

proc runQuotaFailureUnderClass*(failure: RunQuotaEndpointFailure;
                                className = runQuotaClassNamed();
                                daemonRefused = false;
                                pathTooLong = false):
    RunQuotaEndpointFailure =
  ## `failure` as it stands once `className` is named: a class refusal
  ## (`refClassRefused`), whatever the failure was, because work that asked
  ## for a class's reservation is never run unleased instead. A refusal of
  ## this process's credentials (`refRefused`, the kernel's `EACCES` or
  ## `EPERM`) stays one (`byCredentials`), so the hint still names the group
  ## this process lacks and the per-user daemon still declines a request it
  ## cannot serve under its own credentials. Unchanged with no class, or
  ## when it already is a class refusal.
  ##
  ## Its cause (`classCause`) is read from the failure as the client reads
  ## a connect's (`runquota_client.tryConnectDefault` does the same): the
  ## kernel's refusal is `crcKernelDenied`, a failed trust check
  ## `crcUntrusted`, a daemon that answered no (`daemonRefused`: an RQSP
  ## `Error`, such as a registration refused for a class the host does not
  ## declare) `crcDaemonRefused`, and everything else `crcNoAnswer`.
  ##
  ## A PATH TOO LONG (`pathTooLong`: the client raised
  ## `EndpointPathTooLongError`, `ENAMETOOLONG` or Windows' 206 / 123
  ## before any connect) is `crcPathTooLong`, as runquota's own
  ## `asClassRefusal` reads it. As "no answer" its hint said to start a
  ## daemon, for a path no daemon can ever listen at.
  if className.len == 0 or failure.kind in {refNone, refClassRefused}:
    return failure
  let cause =
    if pathTooLong: crcPathTooLong
    elif daemonRefused: crcDaemonRefused
    else:
      case failure.kind
      of refRefused: crcKernelDenied
      of refUntrusted: crcUntrusted
      of refAbsent, refNotListening, refOther, refNone, refClassRefused:
        crcNoAnswer
  RunQuotaEndpointFailure(kind: refClassRefused,
    endpoint: failure.endpoint, errorName: "class " & className & " refused",
    detail: failure.errorName & (if failure.detail.len > 0:
      ": " & failure.detail else: ""),
    byCredentials: failure.kind == refRefused, classCause: cause)

proc runQuotaFailureAfterConnect*(error: ref CatchableError):
    RunQuotaEndpointFailure =
  ## A failure after the connect that the session open did not classify
  ## (the declaration of the build's pools, say): `refOther`, or, with a
  ## class named, a class refusal (`runQuotaFailureUnderClass`) whose cause
  ## is `crcDaemonRefused` when a daemon answered no (an RQSP `Error`,
  ## `RunQuotaRefusedError`) and `crcNoAnswer` otherwise.
  runQuotaFailureUnderClass(RunQuotaEndpointFailure(kind: refOther,
    errorName: "error", detail: error.msg),
    daemonRefused = error of RunQuotaRefusedError)

proc classifyRunQuotaFailure*(endpoint: string;
                              error: ref CatchableError):
    RunQuotaEndpointFailure =
  ## The failure of a connect (or of the Hello and session registration
  ## after it) to ``endpoint``, classified.
  ##
  ## WITH A CLASS NAMED, EVERY FAILURE IS A CLASS REFUSAL
  ## (`refClassRefused`), named by the class's socket when the client
  ## derived one: `connectDefault` raises `ClassSocketRefusedError` for every
  ## failure to reach the class, and a failure after it (the session's
  ## registration refused on the shared socket, where a daemon with class
  ## sockets refuses a class claim) is still the class that could not be
  ## had. RunQuota's launchers classify it the same way
  ## (`tryConnectDefault`).
  ##
  ## A CLASS REFUSAL IS JUDGED BY THE CONNECT THAT FAILED, as the client
  ## reports it (`ClassSocketRefusedError.cause`, `failedEndpoint`): the path
  ## is the one whose connect failed -- the shared endpoint when the class
  ## has no socket and the client went there -- and `byCredentials` is the
  ## kernel's own refusal of that connect (`crcKernelDenied`, `EACCES` or
  ## `EPERM` from `connect(2)`, which judges the process's effective ids).
  ## It is not a second look at the class socket: `access(2)` there judged
  ## the real ids, said "refused" for a socket the client's own trust check
  ## had refused before any connect, and looked at a class socket that did
  ## not exist when the shared endpoint was what refused.
  if error of ClassSocketRefusedError:
    let refusal = (ref ClassSocketRefusedError)(error)
    let failedAt =
      if refusal.failedEndpoint.len > 0: refusal.failedEndpoint
      elif refusal.socketPath.len > 0: refusal.socketPath
      else: endpoint
    return RunQuotaEndpointFailure(kind: refClassRefused, endpoint: failedAt,
      errorName: "class " & refusal.className & " refused",
      detail: singleLine(error.msg),
      byCredentials: refusal.cause == crcKernelDenied,
      classCause: refusal.cause)
  if error of EndpointTrustError:
    result = RunQuotaEndpointFailure(kind: refUntrusted, endpoint: endpoint,
      errorName: "trust check", detail: singleLine(error.msg))
  elif error of OSError and (ref OSError)(error).errorCode != 0:
    let code = (ref OSError)(error).errorCode
    var text = osErrorMsg(OSErrorCode(code)).singleLine()
    if text.len == 0: text = singleLine(error.msg)
    result = RunQuotaEndpointFailure(kind: runQuotaOsErrorKind(code),
      endpoint: endpoint, errorName: runQuotaOsErrorName(code),
      detail: text)
  else:
    result = RunQuotaEndpointFailure(kind: refOther, endpoint: endpoint,
      errorName: "error", detail: singleLine(error.msg))
  # A daemon that answered with an RQSP `Error` (the registration of a class
  # the host does not declare, on the shared socket) is serving: under a
  # class that is a refusal by the daemon, not a daemon to start.
  result = runQuotaFailureUnderClass(result,
    daemonRefused = error of RunQuotaRefusedError,
    pathTooLong = error of EndpointPathTooLongError)

proc runQuotaRefusedByCredentials*(failure: RunQuotaEndpointFailure): bool =
  ## Whether ``failure`` is a refusal of THIS PROCESS'S credentials: the
  ## endpoint refused the connect (`refRefused`), or the class's socket did
  ## (`refClassRefused` with `byCredentials`). It is the one failure that
  ## depends on which process connects, so the per-user repro-daemon
  ## declines a request for it and the client builds under its own
  ## credentials (`daemonRunQuotaEndpointDecline`).
  failure.kind == refRefused or
    (failure.kind == refClassRefused and failure.byCredentials)

proc resolvedRunQuotaEndpoint(): string =
  try: defaultEndpoint().path
  except CatchableError: ""

proc probeRunQuotaEndpoint*(): RunQuotaEndpointFailure =
  ## ``isRunQuotaDaemonReachable`` that says WHY not: ``refNone`` when a
  ## Hello round trip succeeds, the classified failure otherwise.
  ##
  ## It connects as the helpers it decides for do (`connectDefault`, which
  ## goes to the socket of the class `RUNQUOTA_CLASS` names when there is
  ## one). The build engine's helper path takes this answer as whether its
  ## actions are leased at all; asking the shared endpoint directly answered
  ## "unreachable" wherever only the class socket is, and the build then ran
  ## every action unleased beside a daemon its helpers could have used.
  ##
  ## A refusal by that class's socket is `refClassRefused`, and the failure
  ## names the class socket's path, not the shared endpoint's: it is the
  ## path that refused, and the one the operator must look at.
  ##
  ## WITH A CLASS NAMED, THE PROBE ALSO REGISTERS A SESSION, as each helper
  ## does before its lease. A daemon with class sockets accepts the `Hello`
  ## on the shared socket for a class the host does not declare, and
  ## refuses only the registration. A probe that stopped at the `Hello`
  ## answered "reachable", and every helper then failed its own action on
  ## the refusal instead of the build stopping once, before any launch.
  let endpoint = resolvedRunQuotaEndpoint()
  try:
    var client = connectDefault()
    try:
      if runQuotaClassNamed().len > 0:
        var session = client.registerSession("repro runquota probe", "0.1.0")
        discard session
    finally:
      client.close()
    RunQuotaEndpointFailure(kind: refNone, endpoint: endpoint)
  except CatchableError as error:
    classifyRunQuotaFailure(endpoint, error)

proc runQuotaStrictRequested*(): bool =
  ## Any value but empty or `0`: a typo must not quietly mean "off".
  let value = getEnv(RunQuotaStrictEnvVar).strip()
  value.len > 0 and value != "0"

# ---------------------------------------------------------------------------
# WHICH GROUP a refused endpoint admits, so the hint can name it.
#
# The host endpoint lives in a directory that only its group may search
# (`/run/runquota`, 0750 `runquota:runquota`), and its socket is writable by
# that group only (0660). A process whose credentials lack the group -- the
# common case is a session started before its user was added to the group,
# whose supplementary groups were fixed at login -- is refused by the mode
# with `EACCES`, both when it `stat`s the socket and when it connects. The
# hint names that group, the path that admits it and its mode, and the two
# remedies that give a process the group: a new login session, or running
# the one command under `sg <group>` (https://man7.org/linux/man-pages/man1/sg.1.html,
# `newgrp(1)`'s one-command form). Both work only once the user is a member,
# so the hint first reads the group database: a user who is not a member is
# told an administrator must add it, and offered neither remedy.
#
# Read from the filesystem and this process's own credentials, never
# guessed: a group is named only when the path's mode grants the group what
# it denies to others, this process is not the path's owner, and the group
# is not among this process's effective and supplementary groups. Otherwise
# the hint stays the generic one.
# ---------------------------------------------------------------------------

type
  RunQuotaMissingGroup* = object
    ## The group a refused endpoint admits and this process does not carry.
    found*: bool
    gid*: int64
    name*: string
      ## The group's name, or its number when the group database has none.
    path*: string
      ## The directory or socket whose mode admits the group.
    mode*: int
      ## That path's permission bits.
    user*: string
      ## This process's user name (its number when the user database has
      ## none).
    userIsMember*: bool
      ## Whether the group database lists that user in the group (as its
      ## primary group or a member): then only this process's credentials
      ## lack it, and a new session or `sg` gives it the group.

when defined(posix):
  proc processCarriesGid(gid: Gid): bool =
    ## Whether `gid` is this process's effective group or one of its
    ## supplementary groups (`getgroups(2)`).
    if getegid() == gid:
      return true
    let count = getgroups(0, nil)
    if count <= 0:
      return false
    var groups = newSeq[Gid](int(count))
    let got = getgroups(count, cast[ptr array[0..255, Gid]](addr groups[0]))
    for i in 0 ..< max(int(got), 0):
      if groups[i] == gid:
        return true
    false

  proc groupNameOf(gid: Gid): string =
    let entry = getgrgid(gid)
    if entry != nil and entry.gr_name != nil and entry.gr_name[0] != '\0':
      $entry.gr_name
    else:
      $int64(gid)

  proc userOfProcess(): tuple[name: string; primary: Gid; known: bool] =
    let entry = getpwuid(getuid())
    if entry == nil or entry.pw_name == nil or entry.pw_name[0] == '\0':
      return ($int64(getuid()), Gid(0), false)
    ($entry.pw_name, entry.pw_gid, true)

  proc userListedInGroup(user: string; primary: Gid; gid: Gid): bool =
    ## Whether the group database lists `user` in `gid`: as its primary
    ## group, or among the group's members (`getgrgid(3)`'s `gr_mem`).
    if primary == gid:
      return true
    let entry = getgrgid(gid)
    if entry == nil or entry.gr_mem == nil:
      return false
    var i = 0
    while entry.gr_mem[i] != nil:
      if $entry.gr_mem[i] == user:
        return true
      inc i
    false

  proc groupOnlyAdmission(path: string; groupBit, otherBit: int):
      RunQuotaMissingGroup =
    ## `path`'s group, when its mode grants `groupBit` to the group and
    ## withholds `otherBit` from everyone else, and this process is neither
    ## its owner nor a member of its group.
    var info: Stat
    if lstat(path.cstring, info) != 0:
      return
    let mode = int(info.st_mode) and 0o7777
    if (mode and groupBit) == 0 or (mode and otherBit) != 0:
      return
    if info.st_uid == geteuid() or processCarriesGid(info.st_gid):
      return
    let user = userOfProcess()
    RunQuotaMissingGroup(found: true, gid: int64(info.st_gid),
      name: groupNameOf(info.st_gid), path: path, mode: mode,
      user: user.name,
      userIsMember: user.known and
        userListedInGroup(user.name, user.primary, info.st_gid))

proc runQuotaMissingGroup*(endpoint: string): RunQuotaMissingGroup =
  ## The group whose membership would admit this process to `endpoint`, or
  ## `found: false` when the modes do not say (see the section above). The
  ## directory is checked first: without search permission on it the
  ## socket's own mode cannot even be read.
  when defined(posix):
    if endpoint.len == 0 or not endpoint.isAbsolute:
      return
    let directory = endpoint.parentDir
    result = groupOnlyAdmission(directory, 0o010, 0o001)
    if not result.found:
      result = groupOnlyAdmission(endpoint, 0o020, 0o002)
  else:
    discard endpoint

proc runQuotaMissingGroupHint*(missing: RunQuotaMissingGroup): string =
  ## The refused hint that names the group, its path and the remedies. A
  ## user the group database lists in the group gets the two remedies that
  ## give a process the group; any other user is told it must be added
  ## first, because neither remedy works before that.
  let lead = "This process does not carry the group `" & missing.name &
    "` (gid " & $missing.gid & ") that " & missing.path & " (mode " &
    toOct(missing.mode, 4) & ") admits"
  if missing.userIsMember:
    lead & ": its user `" & missing.user & "` was added to the group after " &
      "the session that started it began. Start a new login session, or " &
      "run the command under `sg " & missing.name & " -c '<command>'`."
  else:
    lead & ", and its user `" & missing.user & "` is not a member of it. " &
      "An administrator must add the user to `" & missing.name & "`; a " &
      "login session started after that carries the group."

# ---------------------------------------------------------------------------
# AN ENDPOINT THE PROCESS'S USER NAMESPACE CANNOT NAME.
#
# A process in a user namespace that maps only its own ids (an Agent Harbor
# sandbox, `unshare --map-current-user`, a rootless container) sees every
# host account and group it has no mapping for as the kernel's overflow ids
# (`/proc/sys/kernel/overflowuid` and `overflowgid`, 65534 unless
# reconfigured). The host endpoint directory then reads `65534 65534 0750`,
# and the process's own unmapped supplementary groups read as 65534 too. So
# `runQuotaMissingGroup` finds "the group" among the process's groups and
# names none, and the hint fell back to "start a new login session" -- a
# remedy that cannot work there: `setgroups(2)` is not permitted in such a
# namespace (`sg` fails), a login inside it is in the same namespace, and
# RunQuota's owner check cannot verify the daemon's account when the owner
# reads as the overflow uid. Measured on a fleet host, 2026-12-09.
#
# The classification is `namespaceMapsOwnerAway` (repro_core's
# owned_directory, the rule Tool-Owned-Caches.md settles for ancestors) for
# the owner against `uid_map` and, by the same rule, for the group against
# `gid_map`: the id is the overflow id, the namespace is not the initial
# one, and the map does not map the id itself. It is read for the endpoint's
# directory and its socket, whichever can be inspected. It only changes the
# hint; nothing is trusted or refused differently because of it.
# ---------------------------------------------------------------------------

type
  RunQuotaUnmappedEndpoint* = object
    ## An endpoint path whose owner or group this process's user namespace
    ## does not map.
    found*: bool
    path*: string
    ownerUid*: int64
    groupGid*: int64
    ownerUnmapped*: bool
    groupUnmapped*: bool

when defined(linux):
  const
    OverflowGidFile = "/proc/sys/kernel/overflowgid"
    GidMapFile = "/proc/self/gid_map"

  proc readOverflowId(path: string): int =
    try: parseInt(readFile(path).strip())
    except CatchableError: -1

  proc readIdMap(path: string): string =
    try: readFile(path)
    except CatchableError: ""

proc classifyUnmappedEndpointPath*(path: string; ownerUid, groupGid: int64;
                                   uidMapText, gidMapText: string;
                                   overflowUid, overflowGid: int):
    RunQuotaUnmappedEndpoint =
  ## The pure classification behind `runQuotaUnmappedEndpoint`, for one
  ## path whose `lstat(2)` read `ownerUid` and `groupGid`, given this
  ## process's `/proc/self/uid_map` and `gid_map` texts and the kernel's
  ## overflow ids. Outside a user namespace (an identity map of every id)
  ## nothing is unmapped, whatever the ids.
  when defined(posix):
    let ownerUnmapped = namespaceMapsOwnerAway(int(ownerUid), uidMapText,
      overflowUid)
    let groupUnmapped = namespaceMapsOwnerAway(int(groupGid), gidMapText,
      overflowGid)
    if ownerUnmapped or groupUnmapped:
      result = RunQuotaUnmappedEndpoint(found: true, path: path,
        ownerUid: ownerUid, groupGid: groupGid,
        ownerUnmapped: ownerUnmapped, groupUnmapped: groupUnmapped)
  else:
    discard (path, ownerUid, groupGid, uidMapText, gidMapText, overflowUid,
      overflowGid)

proc runQuotaUnmappedEndpoint*(endpoint: string): RunQuotaUnmappedEndpoint =
  ## Whether `endpoint`'s directory, or else the socket itself, is owned by
  ## a user or a group this process's user namespace does not map (see the
  ## section above). `found: false` outside Linux, outside a user namespace,
  ## when `/proc` cannot be read, and when neither path can be inspected.
  when defined(linux):
    if endpoint.len == 0 or not endpoint.isAbsolute:
      return
    let uidMap = readIdMap(UidMapFile)
    let gidMap = readIdMap(GidMapFile)
    let overflowUid = readOverflowId(OverflowUidFile)
    let overflowGid = readOverflowId(OverflowGidFile)
    if uidMap.len == 0 or gidMap.len == 0 or overflowUid < 0 or
        overflowGid < 0:
      return
    for path in [endpoint.parentDir, endpoint]:
      var info: Stat
      if lstat(path.cstring, info) != 0:
        continue
      result = classifyUnmappedEndpointPath(path, int64(info.st_uid),
        int64(info.st_gid), uidMap, gidMap, overflowUid, overflowGid)
      if result.found:
        return
  else:
    discard endpoint

proc runQuotaUnmappedEndpointHint*(unmapped: RunQuotaUnmappedEndpoint):
    string =
  ## The hint for an endpoint this process's user namespace cannot name. It
  ## says why, and offers only remedies that act outside the namespace: no
  ## new login session and no `sg`, which cannot give a process in it the
  ## endpoint's group.
  var unnamed: seq[string]
  if unmapped.ownerUnmapped:
    unnamed.add "owner (uid " & $unmapped.ownerUid & ")"
  if unmapped.groupUnmapped:
    unnamed.add "group (gid " & $unmapped.groupGid & ")"
  # The owner clause only when the owner is the one the namespace cannot
  # name: an owner it maps is checked against the daemon's account as usual.
  let ownerClause =
    if unmapped.ownerUnmapped:
      ", and the endpoint's owner cannot be verified as the daemon's account"
    else:
      ""
  "This process runs in a user namespace that does not map the " &
    unnamed.join(" or ") & " of " & unmapped.path & ": the kernel shows " &
    "every account and group the namespace has no mapping for as its " &
    "overflow id, as in a sandbox or container that maps only its own " &
    "user. A new login session or `sg` inside the namespace cannot give " &
    "this process the endpoint's group (`setgroups` is not permitted " &
    "there)" & ownerClause & ". Run the command outside the namespace, " &
    "or have whatever " &
    "creates the namespace carry the endpoint in with an owner and group " &
    "it maps, naming them in `RUNQUOTA_ENDPOINT_OWNER_UID` and " &
    "`RUNQUOTA_ENDPOINT_GROUP`."

proc serviceManagerRestartRemedy(): string =
  ## How to restart the service manager a per-user daemon inherits its
  ## groups from. On Linux the daemon is a transient unit of the user's
  ## `systemd --user` manager (`systemd-run --user`), which `user@<uid>`
  ## runs and which outlives every login session while the user lingers.
  when defined(linux):
    "as root, `systemctl restart user@" & $getuid() & ".service`, or " &
      "reboot the host"
  elif defined(posix):
    "reboot the host"
  else:
    "sign out of every session of the user, or reboot the host"

proc runQuotaDaemonMissingGroupHint*(missing: RunQuotaMissingGroup;
                                     command = "build"): string =
  ## The hint for a refusal met by the per-user repro-daemon itself while
  ## it decides whether to host a ``command`` request (``build``,
  ## ``watch``); ``missing`` is `runQuotaMissingGroup` read in the daemon's
  ## process (``found: false`` when the modes do not say which group).
  ##
  ## NOT `runQuotaMissingGroupHint`: that one's remedies, a new login
  ## session and `sg <group>`, act on the CALLER, and the daemon does not
  ## take its groups from the caller. It inherits them from the service
  ## manager that started it, which on Linux is the user's `systemd
  ## --user`: that manager logged in before the user joined the group, and
  ## it outlives every login session while the user lingers. Measured on a
  ## fleet host on 2026-12-05: the caller carried `runquota`, the daemon
  ## (child of a `systemd --user` running since before the grant) did not,
  ## and only `--daemon off` built. So the hint names the group the daemon
  ## lacks, says that a new login or `sg` does not reach the daemon, and
  ## names the remedies that do: restarting that manager, and building
  ## without the daemon.
  ##
  ## NOT EVERY DAEMON IS THE MANAGER'S. Where the manager cannot be reached
  ## (no user bus), the launcher falls back to a detached fork, logged as
  ## `backend=posix-fork`, and `repro daemon serve` runs one in the
  ## starting process. Such a daemon took its groups from the session that
  ## started it, so restarting the manager does nothing for it and
  ## `repro daemon stop` does, provided the next daemon is started from a
  ## session that carries the group. The worker that writes this hint cannot
  ## tell the two apart (it has already taken the request's environment and,
  ## on Linux, the caller's cgroup), so the hint names both and how to tell.
  var reason = ""
  if missing.found:
    reason = "This repro-daemon does not carry the group `" &
      missing.name & "` (gid " & $missing.gid & ") that " & missing.path &
      " (mode " & toOct(missing.mode, 4) & ") admits"
    if missing.userIsMember:
      reason.add ", although its user `" & missing.user & "` is a " &
        "member of it: it inherited its groups from what started it, " &
        "normally the user's service manager, which logged in before the " &
        "user was added."
    else:
      reason.add ", and its user `" & missing.user & "` is not a member " &
        "of it. An administrator must add the user to `" & missing.name &
        "` first."
  else:
    reason = "This repro-daemon may not connect to the socket: it " &
      "inherited its groups from what started it, normally the user's " &
      "service manager, which logged in before they last changed (for " &
      "example, before its user was added to the endpoint's group)."
  reason & " A new login session, or `sg` around the command, changes the " &
    "caller's groups, not the daemon's. Restart the service manager that " &
    "starts the daemon so it starts again with the user's current groups (" &
    serviceManagerRestartRemedy() & "); a daemon started without one (its " &
    "log says `backend=posix-fork`, or it was started by `repro daemon " &
    "serve`) is replaced by `repro daemon stop` and a daemon started from " &
    "a session that carries the group. Until then `--daemon=auto` runs " &
    "the " & command & " in the caller's process, and `--daemon=off` does " &
    "not use the daemon at all."

proc runQuotaDaemonRefusedHint*(failure: RunQuotaEndpointFailure;
                                command = "build"): string =
  ## `runQuotaDaemonMissingGroupHint` for an endpoint failure met by the
  ## daemon's own probe: the group is read from the endpoint's modes only
  ## for a `refused` failure.
  let missing =
    if runQuotaRefusedByCredentials(failure):
      runQuotaMissingGroup(failure.endpoint)
    else: RunQuotaMissingGroup()
  runQuotaDaemonMissingGroupHint(missing, command)

proc runQuotaFailureHint*(failure: RunQuotaEndpointFailure): string =
  ## What the failure usually means, and what to do about it ("" when there
  ## is nothing to add to the error's own words).
  case failure.kind
  of refRefused, refUntrusted:
    # First: an endpoint this process's user namespace cannot name. Its
    # owner and group read as the overflow ids, and so do the process's own
    # unmapped groups, so the group reading below would find "the group"
    # carried and fall back to a new login, which cannot help there.
    let unmapped = runQuotaUnmappedEndpoint(failure.endpoint)
    if unmapped.found:
      return runQuotaUnmappedEndpointHint(unmapped)
    if failure.kind == refUntrusted:
      return ""
    let missing = runQuotaMissingGroup(failure.endpoint)
    if missing.found:
      return runQuotaMissingGroupHint(missing)
    "This process does not carry the group that may connect to the " &
      "socket (for example, its user was added to the group after the " &
      "session started); start a new login session."
  of refNotListening:
    "No daemon is listening there: it is stopped, or exited and left its " &
      "socket behind; start it (`runquota daemon start` or the host service)."
  of refAbsent:
    "No daemon is provisioned at that path."
  of refClassRefused:
    # THE HINT FOLLOWS THE CAUSE (`classCause`), read from the connect that
    # failed, at the path that failed (`endpoint`), as RunQuota's launchers
    # give it (`runquota_client.failureHint`). One hint for every class
    # refusal told a process that lacked a group to start a daemon that was
    # running, and one whose daemon was down to ask the operator.
    #
    # The `case` has no `else`, so a cause the client adds fails to compile
    # here until its hint is written, mirroring `failureHint` there.
    let path =
      if failure.endpoint.len > 0: failure.endpoint else: "the class socket"
    let remedy =
      case failure.classCause
      of crcKernelDenied:
        # The one cause that depends on which process connects: the group
        # it lacks first, when the modes say which.
        let missing = runQuotaMissingGroup(failure.endpoint)
        if missing.found:
          runQuotaMissingGroupHint(missing) & " If its user is not in " &
            "that group, the host file decides who may claim the class, " &
            "so ask its operator."
        else:
          "This process does not carry the group that may connect to " &
            path & " (for example, its user was added to the group after " &
            "the session started); start a new login session. If its " &
            "user is not in that group, the host file decides who may " &
            "claim the class, so ask its operator."
      of crcNoAnswer:
        "No daemon answered at " & path & ": start it (`runquota daemon " &
          "start` or the host service), or wait for the one that is " &
          "starting."
      of crcDaemonRefused:
        "The daemon at " & path & " answered and refused this client: the " &
          "host file decides who may claim the class, so ask its operator."
      of crcUntrusted:
        "This client refused " & path & " before connecting: it is not " &
          "the daemon's socket, or its owner, group or mode is not one the " &
          "endpoint policy accepts. Ask the host's operator."
      of crcWrongClass:
        "The socket at " & path & " answers for another class, so it is " &
          "not this class's socket; ask the host's operator."
      of crcPathTooLong:
        # No daemon can ever listen at such a path: never "start a daemon".
        "A socket path there does not fit the platform; shorten the " &
          "endpoint's directory (RUNQUOTA_SOCKET, " &
          "RUNQUOTA_USER_ENDPOINT_DIR or --socket), or remove the NUL " &
          "character from a pipe name that holds one."
      of crcInvalidClass:
        "Name a valid class in " & RunQuotaClassEnvVar & "."
      of crcUnsupportedEndpoint:
        "This platform has no RunQuota endpoint (neither Unix sockets nor " &
          "named pipes), so no daemon can serve a class here."
    remedy & " Or unset " & RunQuotaClassEnvVar & " to run the work " &
      "without the class."
  of refOther, refNone:
    ""

proc runQuotaFailureReason*(failure: RunQuotaEndpointFailure): string =
  ## `cannot use the RunQuota daemon at <path>: <NAME> (<text>)`.
  result = "cannot use the RunQuota daemon at " &
    (if failure.endpoint.len > 0: failure.endpoint
     else: "an endpoint that could not be resolved") &
    ": " & failure.errorName
  if failure.detail.len > 0:
    result.add " (" & failure.detail & ")"

proc withRunQuotaHint(text: string; failure: RunQuotaEndpointFailure): string =
  let hint = runQuotaFailureHint(failure)
  if hint.len > 0: text & " " & hint else: text

proc runQuotaEndpointErrorText*(endpoint: string; error: ref CatchableError;
                                context = ""; lead = ""): string =
  ## A failure to use the RunQuota endpoint, said the way the warning says
  ## it: `cannot use the RunQuota daemon at <path>: EACCES (Permission
  ## denied)<context>. <hint>`. Every error path that reaches the endpoint
  ## outside the session open (`repro`'s auto-start, a daemon's own probe)
  ## reports through this, so none of them surfaces the OS error's bare
  ## `Permission denied` and the path alone.
  ##
  ## `lead`, when given, replaces the `cannot use the RunQuota daemon at
  ## <path>: ` opening for a caller whose message already names the
  ## endpoint; the classified reason, `context` and the hint follow it.
  let failure = classifyRunQuotaFailure(endpoint, error)
  var reason = runQuotaFailureReason(failure)
  if lead.len > 0:
    reason = lead & failure.errorName
    if failure.detail.len > 0:
      reason.add " (" & failure.detail & ")"
  withRunQuotaHint(reason & context & ".", failure)

proc runQuotaUnleasedFallback*(failure: RunQuotaEndpointFailure;
                               strict = runQuotaStrictRequested()):
    tuple[run: bool, message: string] =
  ## Whether the engine may launch unleased after ``failure``, and the line
  ## to print (a warning) or raise (a strict refusal) first; an empty line
  ## when there is nothing to say (no daemon at all, not strict).
  ##
  ## A CLASS REFUSAL (`refClassRefused`) IS NEVER RUN UNLEASED, strict or
  ## not: the build asked for a class's reservation it may not have, and
  ## running it unleased would put it outside every budget instead. That is
  ## not a daemon that is missing, which is the case the fallback exists for.
  if failure.kind == refClassRefused:
    return (false, withRunQuotaHint("repro: " &
      runQuotaFailureReason(failure) & "; not running the command.",
      failure))
  if strict:
    return (false, withRunQuotaHint("repro: " & RunQuotaStrictEnvVar &
      " is set and no lease can be had: " & runQuotaFailureReason(failure) &
      "; not running the command.", failure))
  if failure.kind in {refNone, refAbsent}:
    return (true, "")
  (true, withRunQuotaHint("repro: warning: " &
    runQuotaFailureReason(failure) & "; running the command without a lease.",
    failure) & " Set " & RunQuotaStrictEnvVar & "=1 to refuse instead.")

# ---------------------------------------------------------------------------
# A session whose connection to the SHARED PER-USER daemon fails before the
# `Hello` completes goes through the launcher's adopt-or-start, then retries.
#
# The adopt-or-start is `adoptOrStartUserRunQuota` in `repro_cli_support`,
# whose comment states its three cases. The per-user daemon exits by itself
# once no client connection has been open for its idle period (`runquotad
# --idle-exit-after`), so a session can
# connect in the instant it is going: the connection is closed before its
# `HelloOk`, or the socket is already gone, or nothing is listening yet. That
# is the launcher's case 3 (a daemon holds the lifetime lock and does not
# answer: wait for it to exit, then start this install's) or case 2 (nobody
# holds it: start one), and it is not a reason to report the daemon
# unreachable. Before this, the build's session made one `connectDefault` and
# reported "runquota daemon unreachable" with a remedy to build or install a
# `runquotad` that was present and working: observed on a pre-push gate whose
# interface extraction connected while the shared daemon was idling out, with
# a new daemon started by another invocation eight seconds later.
#
# WHY A HOOK. The adopt-or-start lives in `repro_cli_support`, which imports
# this library; this library cannot import it back. So the CLI installs it
# here once, at its module initialisation (`installRunQuotaLauncherHooks`),
# before any build engine session can open; a program that links only this
# library (a test, a tool) installs nothing and keeps the single connect.
#
# WHAT IS RECOVERED, AND WHAT IS NOT. Only a connection to the per-user
# socket (`RUNQUOTA_SOCKET` equal to `runquota_ipc.userEndpoint`, the same
# condition as `startAutoRunQuotaIfNeeded`'s first arm): a daemon at any
# other endpoint is managed by whoever named it, and repro never starts a
# replacement there. And only a failure before the daemon has answered: a
# daemon that answers the `Hello` with an RQSP `Error` frame
# (`RunQuotaRefusedError`, or a class socket's refusal) is alive and refuses
# this client, and neither waiting nor restarting it changes its answer. The
# retry is made once; whatever it raises is the session's error.
# ---------------------------------------------------------------------------

type
  RunQuotaEndpointRecovery* = proc (): bool {.nimcall, gcsafe.}
    ## Make a daemon answer at the per-user endpoint: adopt the one there,
    ## wait for one that is exiting, or start this install's. Returns whether
    ## a daemon now answers; `false` when the caller may not start one
    ## (auto-start disabled, RunQuota bypassed, no `runquotad` to start).
    ## Raises when the adopt-or-start fails, with an error that names the
    ## socket and the lifetime lock. It may leave a hold on the daemon on
    ## the calling thread (`holdRunQuotaDaemon`); `openRunQuotaSession`
    ## releases one it did not find there.
  RunQuotaDaemonLocator* = proc (): string {.nimcall, gcsafe.}
    ## The `runquotad` this invocation would start, or "" when it finds
    ## none. For the engine's diagnostic: a daemon that is present must not
    ## be reported as one to build or install.

var
  runQuotaEndpointRecovery: RunQuotaEndpointRecovery = nil
  runQuotaDaemonLocator: RunQuotaDaemonLocator = nil
    ## Written once, by `installRunQuotaLauncherHooks` at the CLI's module
    ## initialisation, before any thread that opens a session exists; read
    ## only afterwards.

proc installRunQuotaLauncherHooks*(recover: RunQuotaEndpointRecovery;
                                   locate: RunQuotaDaemonLocator) =
  ## Install the launcher's adopt-or-start and daemon search (see the
  ## section above). Either may be `nil`: Windows has no per-user socket to
  ## recover, and keeps its own start path.
  runQuotaEndpointRecovery = recover
  runQuotaDaemonLocator = locate

proc locatedRunQuotaDaemonBinary*(): string =
  ## The `runquotad` the installed locator finds, or "" when none is
  ## installed or it finds none. Never raises: it only shapes a diagnostic.
  var locate: RunQuotaDaemonLocator
  {.cast(gcsafe).}:
    locate = runQuotaDaemonLocator
  if locate == nil:
    return ""
  try:
    locate()
  except CatchableError:
    ""

proc sessionUsesUserEndpoint*(): bool =
  ## Whether the session connects to the shared per-user socket: an
  ## inherited or published `RUNQUOTA_SOCKET` equal to `userEndpoint()`, or
  ## a daemon-beside socket in its directory (`isBesideUserSocket`), which
  ## the per-user adopt-or-start starts and recovers the same way.
  when defined(windows):
    false
  else:
    let socket = getEnv("RUNQUOTA_SOCKET")
    if socket.len == 0:
      return false
    try:
      let userSocket = userEndpoint().path
      socket == userSocket or isBesideUserSocket(socket, userSocket)
    except CatchableError:
      # A malformed `RUNQUOTA_USER_ENDPOINT_DIR`: the adopt-or-start would
      # refuse it too, and the connect error already stands.
      false

proc connectSessionClient(endpoint: string): RunQuotaClient =
  ## `connectDefault`, recovering the per-user endpoint once (see above).
  ##
  ## A CLASS REFUSAL IS RECOVERED ONLY WHEN NOBODY ANSWERED
  ## (`ClassSocketRefusedError.cause` is `crcNoAnswer`): the class socket
  ## gone with no daemon at the shared endpoint either, nothing listening,
  ## a connection closed or timed out before `HelloOk`. That is what a
  ## per-user daemon idling out looks like to a class build, as to any
  ## other. A daemon that answered no, a kernel that refused this process's
  ## credentials, a socket the client's trust check refused, an invalid
  ## class or a socket of another class are the host's answer, and a
  ## restarted daemon gives the same one: they are raised at once. When the
  ## retry also fails, its error (a class refusal again) is the session's.
  var firstError: ref CatchableError = nil
  try:
    return connectDefault()
  except RunQuotaRefusedError:
    # The daemon answered, and its answer was no.
    raise
  except ClassSocketRefusedError as refusal:
    if refusal.cause != crcNoAnswer:
      raise
    firstError = refusal
  except CatchableError as first:
    firstError = first
  block recovery:
    var recover: RunQuotaEndpointRecovery
    {.cast(gcsafe).}:
      recover = runQuotaEndpointRecovery
    if recover == nil or not sessionUsesUserEndpoint():
      raise firstError
    # A hold this thread did not have before belongs to this recovery: the
    # session's own connection keeps the daemon from then on, and nothing
    # else on this thread would ever release it.
    # Released on EVERY path out, not only after a successful retry: the
    # adopt-or-start can take a hold and then raise (its deadline) or leave
    # no daemon answering, and a hold left behind on a pooled build thread
    # would keep that daemon from ever idling out.
    let heldBefore = holdsAdoptedDaemon()
    try:
      var recovered = false
      try:
        recovered = recover()
      except CatchableError as failed:
        failed.msg = failed.msg & " (the build's session had failed to " &
          "connect to " & endpoint & ": " & firstError.msg & ")"
        raise
      if not recovered:
        raise firstError
      result = connectDefault()
    finally:
      if not heldBefore:
        releaseAdoptedDaemonHold()

proc openRunQuotaSession*(name = "reprobuild action";
                          version = "0.1.0"; project = "";
                          entryPoint = "";
                          attribution = ReproRunAttribution()):
    ReproRunQuotaSession =
  ## ``project`` / ``entryPoint`` are the sizing declarations; the client
  ## library prefers `RUNQUOTA_PROJECT` / `RUNQUOTA_ENTRY_POINT` only when
  ## these are empty, so a caller that wants the variables to win reads
  ## them first (`buildSizingDeclaration`).
  ##
  ## A connection to the shared per-user daemon that fails before its
  ## `Hello` completes goes through the launcher's adopt-or-start and is
  ## retried once (`connectSessionClient`).
  ##
  ## Raises ``ReproRunQuotaConnectError`` carrying the classified failure,
  ## so a caller that falls back can say why (``runQuotaUnleasedFallback``).
  result = ReproRunQuotaSession()
  let endpoint = resolvedRunQuotaEndpoint()
  try:
    result.client = connectSessionClient(endpoint)
    # THE RUN'S ATTRIBUTION is stated when the session registers, which is
    # the only time a `runs` row is written (`RunAttributionMinor`; an older
    # daemon is sent none and its run's columns stay NULL).
    result.session = result.client.registerSession(name, version, project,
      entryPoint, attribution.stated)
    result.attribution = attribution
    result.nextCandidateId = 1'u64
    result.active = true
    result.parent = parentForSession(result.client)
  except ReproRunQuotaUpgradeRequired:
    # The daemon answered; it is only too old for this build's parent. Not
    # a connection failure, which a caller may answer by running unleased.
    result.client.close()
    raise
  except CatchableError as err:
    result.client.close()
    var raised = newException(ReproRunQuotaConnectError, err.msg)
    raised.failure = classifyRunQuotaFailure(endpoint, err)
    raise raised

proc runQuotaSessionUnreachableText(underlying, endpoint,
                                    daemonBinary: string): string =
  ## The human part of `runQuotaSessionUnreachableMessage`.
  ##
  ## IT TELLS THE OPERATOR TO BUILD OR INSTALL A DAEMON ONLY WHEN NONE WAS
  ## FOUND. With one present the remedy said the same thing anyway -- build
  ## the sibling, set `RUNQUOTAD_BIN`, install it -- and an operator whose
  ## `runquotad` was there and working had nothing to act on but the bypass
  ## when its connection reached a per-user daemon in the instant that daemon
  ## was idling out.
  ## The first sentence is unchanged, because release smoke checks look for
  ## it.
  result = "runquota daemon unreachable and bypass is disabled. " &
    "Underlying error: " & underlying & ". "
  const bypassRemedy = "bypass runquota explicitly with `--no-runquota` or " &
    "`REPROBUILD_NO_RUNQUOTA=1`."
  if daemonBinary.len == 0:
    result.add "Searched for runquotad binary on PATH, " &
      "$RUNQUOTAD_BIN, and ../runquota/build/bin/ relative to " &
      "repro.exe. Remediation: " &
      "(a) build the sibling runquota daemon (e.g. " &
      "`cd ../runquota && just build`); " &
      "(b) set $RUNQUOTAD_BIN to an absolute path; " &
      "(c) install runquotad system-wide and re-run; " &
      "(d) " & bypassRemedy
    return
  let where = if endpoint.len > 0: endpoint else: "its endpoint"
  result.add "The runquotad this invocation found is " & daemonBinary &
    ", so the binary is not what is missing: the daemon at " & where &
    " did not serve this build's connection. "
  var remedies: seq[string] = @[]
  let autoStart = getEnv("REPROBUILD_AUTO_RUNQUOTA", "1").normalize
  if autoStart in ["0", "false", "no", "off"]:
    remedies.add "let repro start that runquotad itself: " &
      "REPROBUILD_AUTO_RUNQUOTA=" & getEnv("REPROBUILD_AUTO_RUNQUOTA") &
      " turns its auto-start off"
  let perUserLog =
    when defined(posix):
      if sessionUsesUserEndpoint() and endpoint.len > 0:
        userDaemonLogPath(endpoint)
      else: ""
    else: ""
  if perUserLog.len > 0:
    remedies.add "read what the shared per-user daemon reported in " &
      perUserLog & ", and re-run"
  else:
    remedies.add "start the daemon at " & where &
      " (`runquota daemon start`, or the host service) or unset the " &
      "RUNQUOTA_SOCKET that names it, and re-run"
  remedies.add bypassRemedy
  result.add "Remediation: "
  for i, remedy in remedies:
    if i > 0: result.add "; "
    result.add "(" & $char(ord('a') + i) & ") " & remedy
  if not result.endsWith("."):
    result.add "."

proc runQuotaSessionUnreachableMessage*(underlying, endpoint: string;
                                        daemonBinary = locatedRunQuotaDaemonBinary()):
    string =
  ## The build engine's error when it must have a lease and cannot open a
  ## session (`fallbackToRunQuotaBypass` is false). `underlying` is the
  ## session's error, `endpoint` the endpoint it used ("" when unknown), and
  ## `daemonBinary` the `runquotad` this invocation would start ("" when
  ## none was found).
  ##
  ## The text (`runQuotaSessionUnreachableText`) ends with one record line
  ## (`repro_runquota/session_unavailable`) carrying the same three facts.
  ## The pre-push gate and `repro lock refresh` recognise the failure by it,
  ## never by this wording, and say that RunQuota, not the recipe, could not
  ## serve the solve (Unified-Locking-And-Hooks.md §13.5, "A solve RunQuota
  ## could not serve", amended 2026-12-04).
  runQuotaSessionUnreachableText(underlying, endpoint, daemonBinary) & "\n" &
    runQuotaSessionUnavailableRecord(RunQuotaSessionUnavailable(
      endpoint: endpoint, daemonBinary: daemonBinary,
      underlying: underlying))

proc runQuotaSessionRefusedMessage*(failure: RunQuotaEndpointFailure): string =
  ## The build engine's error when it must have a lease and the endpoint
  ## REFUSED this process (`refRefused`: `EACCES`, `EPERM`), or the class it
  ## names could not be had (`refClassRefused`). Unlike
  ## `runQuotaSessionUnreachableMessage` it offers no daemon to build,
  ## install or start -- one is there -- but the classified reason and the
  ## hint that names the group this process lacks. The first sentence is
  ## the same, because release smoke checks look for it.
  ##
  ## It ends with the same record line as
  ## `runQuotaSessionUnreachableMessage`: a refused endpoint did not serve
  ## the session either, and the pre-push gate and `repro lock refresh` must
  ## not blame the recipe for it (Unified-Locking-And-Hooks.md §13.5, "A
  ## solve RunQuota could not serve"). Its `underlying` is the classified
  ## reason; the hint is in the text above it. No `runquotad` was looked
  ## for, so `daemon-binary` is empty.
  let reason = runQuotaFailureReason(failure)
  "runquota daemon unreachable and bypass is disabled. Underlying error: " &
    withRunQuotaHint(reason & ".", failure) &
    " Otherwise bypass runquota explicitly with `" & RunQuotaBypassFlag &
    "` or `REPROBUILD_NO_RUNQUOTA=1`.\n" &
    runQuotaSessionUnavailableRecord(RunQuotaSessionUnavailable(
      endpoint: failure.endpoint, underlying: reason))

proc runQuotaEndpointText*(): string
  ## Defined below, with the queue diagnostics.

proc buildPressureEnabled*(): bool =
  ## The ``pressure-reports`` measurement switch (``RUNQUOTA_MEASUREMENT``;
  ## off by default).
  pressureReportsEnabled()

proc sendPressureReport*(session: ReproRunQuotaSession;
                         report: PressureReportMessage): bool =
  ## Send one build-wait pressure report on the build's session. One-way:
  ## nothing is read back, and a daemon that predates pressure reports is
  ## sent nothing. Returns whether it was written.
  if session.isNil or not session.active:
    return false
  session.session.reportPressure(report)

proc pressureFailureJson(report: StoreStatusReport; error: string): JsonNode =
  ## What ``repro pressure --json`` prints when it has no answer to print:
  ## the store status, the remedy and the error, so a tool reading stdout
  ## gets an object rather than nothing.
  result = %*{
    "endpoint": runQuotaEndpointText(),
    "error": error
  }
  addStoreStatus(result, report)

proc runPressureCommand*(group = ""; json = false): int =
  ## ``repro pressure [--group G] [--json]``: the build-wait pressure of the
  ## RunQuota daemon this process would use, as ``runquota pressure``
  ## prints it. ``group`` limits the session groups (and their sessions) to
  ## those of that name. Exit 0 when the daemon answered, 1 when it could
  ## not be reached or predates pressure reports. The command line is
  ## parsed by repro's generated parser, which exits 2 on bad arguments.
  ##
  ## Both modes report the store status (``repro_runquota/store_status``):
  ## ``--json`` adds ``capture_enabled``, ``store_status`` and ``remedy``
  ## to the daemon's answer (and prints them on their own, with ``error``,
  ## when there is no answer), and text mode prints one stderr line when
  ## the status is not ``ready``.
  const command = "repro pressure"
  var answer = ""
  var connected = false
  try:
    var client = connectDefault()
    connected = true
    defer: client.close()
    answer = client.queryPressure(psAll, group)
  except CatchableError as err:
    # A daemon that answered the handshake and then could not serve the
    # query (one that predates pressure reports) is reachable but
    # unusable; only a failed connection is judged against the endpoint's
    # provisioning.
    var report =
      if connected:
        StoreStatusReport(captureEnabled: false, status: ssDaemonUnreachable,
          reason: "runquotad at " & runQuotaEndpointText() &
            " could not answer QueryPressure (" & err.msg & ")",
          remedy: "upgrade or restart runquotad at that endpoint: " &
            startDaemonRemedy(defaultEndpoint().path))
      else:
        unreachableReport(err.msg)
    if json:
      echo $pressureFailureJson(report, err.msg)
      stderr.writeLine(command & ": " & err.msg & " (endpoint " &
        runQuotaEndpointText() & ")")
    else:
      # ONE LINE: the notice's reason already names the error and the
      # endpoint.
      writeStoreStatusNotice(command, report)
    return 1
  var root: JsonNode
  try:
    root = parseJson(answer)
    if root.kind != JObject:
      raise newException(ValueError, "the answer is not a JSON object")
  except CatchableError as err:
    let report = StoreStatusReport(captureEnabled: false,
      status: ssDaemonUnreachable,
      reason: "the daemon's answer could not be read (" & err.msg & ")",
      remedy: "runquota pressure (asks the daemon at " &
        runQuotaEndpointText() & " directly)")
    if json:
      echo $pressureFailureJson(report,
        "could not read the daemon's answer: " & err.msg)
      stderr.writeLine(command & ": could not read the daemon's answer: " &
        err.msg)
    else:
      writeStoreStatusNotice(command, report)
    return 1
  let report = pressureStoreStatus(root, buildPressureEnabled())
  if json:
    # The daemon's answer as it was sent, with three keys added beside its
    # own; none of the daemon's keys is renamed or removed.
    addStoreStatus(root, report)
    echo $root
    return 0
  try:
    echo renderPressureText(answer)
  except CatchableError as err:
    stderr.writeLine(command & ": could not read the daemon's answer: " &
      err.msg)
    return 1
  writeStoreStatusNotice(command, report)
  0

# ---------------------------------------------------------------------------
# Domain extensions (M17)
# ---------------------------------------------------------------------------
#
# Reprobuild attaches its own per-execution facts as an extension on
# RunQuota's execution spine (OS-5). It does NOT open RunQuota's database:
# `runquotad` is the only sanctioned reader and the only writer, so both
# the declaration and every row travel over the socket the session is
# already holding.

proc extNull*(): ExtensionCellWire = wireNull()
proc extText*(value: string): ExtensionCellWire = wireText(value)
proc extInt*(value: int64): ExtensionCellWire = wireInt(value)
proc extReal*(value: float64): ExtensionCellWire = wireReal(value)

proc declareRunQuotaExtension*(session: ReproRunQuotaSession;
                               extensionId, owner: string;
                               schemaVersion: int64;
                               migrations: openArray[LadderStep]): string =
  ## Registers the extension, returning "" on acceptance and the daemon's
  ## refusal otherwise.
  ##
  ## ``migrations`` is the table's ladder AS DATA (``runquota_ladder``):
  ## RunQuota composes the DDL from it, and a product sends no SQL
  ## (RunQuota-Observation-Store §"Declarations are data").
  ##
  ## A REFUSAL IS RETURNED, NOT RAISED. Capture must degrade rather than
  ## fail (OS-4): a daemon that will not store this schema is a reason to
  ## write no rows, never a reason to fail a build.
  if session.isNil or not session.active:
    return "runquota session is not active"
  try:
    session.session.declareExtension(extensionId, owner, schemaVersion,
      migrations)
  except CatchableError as err:
    err.msg

proc recordRunQuotaExtensionRow*(session: ReproRunQuotaSession;
                                 leaseId: uint64; extensionId: string;
                                 schemaVersion: int64;
                                 columns: openArray[string];
                                 values: openArray[ExtensionCellWire]) =
  ## One row, one buffered write, no reply. Silent on every failure for
  ## the same reason ``lease.observe`` is: losing an observation is always
  ## preferable to perturbing the work being observed.
  if session.isNil or not session.active:
    return
  try:
    session.session.recordExtensionRow(leaseId, extensionId, schemaVersion,
      columns, values)
  except CatchableError:
    discard

proc recordRunQuotaRunExtensionRow*(session: ReproRunQuotaSession;
                                    rowIndex: uint32; extensionId: string;
                                    schemaVersion: int64;
                                    columns: openArray[string];
                                    values: openArray[ExtensionCellWire]) =
  ## One row of a RUN-KEYED extension, keyed by this session's run and
  ## ``rowIndex`` (`RunExtensionMinor`). Silent on every failure, as
  ## ``recordRunQuotaExtensionRow`` is.
  if session.isNil or not session.active:
    return
  try:
    session.session.recordRunExtensionRow(rowIndex, extensionId,
      schemaVersion, columns, values)
  except CatchableError:
    discard

proc runQuotaSessionLeases*(session: ReproRunQuotaSession): seq[string]

proc close*(session: ReproRunQuotaSession) =
  if session.isNil:
    return
  try:
    if session.active and session.session.active:
      try:
        session.session.closeSession()
      except CatchableError as err:
        # The refusal names no lease. Ask the daemon while the connection is
        # still open (the ``finally`` below tears it down), and say which
        # lease and action it is refusing over.
        let leftover = runQuotaSessionLeases(session)
        if leftover.len == 0:
          raise
        raise newException(ReproRunQuotaError,
          err.msg & " (unreleased: " & leftover.join("; ") & ")")
  finally:
    session.client.close()
    session.active = false

type ReproRunQuotaLaunchedHook* = proc (processId: int) {.closure.}
  ## Told a started child's pid the moment its process exists: after the
  ## fork, before RunQuota is told the lease runs (`markRunning`, a round
  ## trip to the daemon with no deadline of its own). A caller that must
  ## record what it started -- a canonical work key records the process tree
  ## that writes its work tree -- learns of the child before anything can
  ## hold the start up, and even when the start then fails and its rollback
  ## cannot stop the child. An exception from the hook fails the start,
  ## which then cancels the child it launched.

proc startGrantedWithRunQuota(session: ReproRunQuotaSession;
                              lease: RunQuotaLease;
                              command: ReproCommandSpec;
                              onLaunched: ReproRunQuotaLaunchedHook = nil):
    ReproRunQuotaRunningProcess =
  if not session.active:
    raise newException(ReproRunQuotaError, "runquota session is not active")
  var lease = lease
  var child: LaunchedProcess
  var launched = false
  try:
    # THE MEMORY CAP, from the build's policy and this lease's grant. With
    # the policy inactive (the cap off, the variable unset) this is a
    # field test and nothing else: no file, no cgroup, no system call.
    let cap = resolveActionMemoryCap(session.memoryCap, lease.memoryCap)
    refuseInvalidMemoryCap(cap)
    lease.markStarting()
    var spec = launchSpec(command.applyGrant(lease,
      session.client.supportsSubLeases()))
    spec.applyActionMemoryCap(cap)
    child = launchProcess(spec)
    launched = true
    if onLaunched != nil:
      onLaunched(int(child.info.processId))
    lease.markRunning(
      childProcessId = child.info.processId,
      processGroupId = child.info.processGroupId,
      cleanupRegistered = true)
    var running = ReproRunQuotaRunningProcess(
      lease: lease,
      child: child,
      memoryCap: cap,
      active: true,
      completed: false,
      attribution: session.attribution)
    running.execution.memoryCapNote = cap.actionMemoryCapNote(child.info)
    return running
  except CatchableError as err:
    # Until this proc returns it is the only owner of the lease and, once
    # ``launchProcess`` succeeded, of the child: nobody else holds a handle to
    # either. So it resolves both before unwinding -- the child cancelled and
    # reaped (a ``markRunning`` that failed after the launch would otherwise
    # orphan it), the lease finished and released -- and each step is guarded
    # on its own so a failing one neither skips the next nor replaces the
    # launch failure the caller has to see (RunQuota-Protocol-And-Client-
    # Libraries.md, "Ownership Across a Batched Client Launch").
    var cleanupFailures: seq[string]
    var unresolved: seq[string]
    var outcome = launchFailed()
    if launched:
      try:
        let completion = child.cancelAndWait()
        outcome = finishOutcome(completion, child)
        if outcome.kind == lfCapExceeded:
          # A cap kill needs its block, which this rollback does not send:
          # the kill is reported as the memory kill it also is.
          outcome = oomKilled(outcome.kill)
        child.close()
      except CatchableError as cleanupErr:
        cleanupFailures.add("cancelling child pid " &
          $child.info.processId & ": " & cleanupErr.msg)
        unresolved.add("child pid " & $child.info.processId)
    try:
      if lease.active and lease.state == leaseClientStarting:
        lease.finish(outcome = outcome)
    except CatchableError as cleanupErr:
      cleanupFailures.add("finishing lease " & $lease.id.value & ": " &
        cleanupErr.msg)
    try:
      if lease.active:
        lease.release()
    except CatchableError as cleanupErr:
      cleanupFailures.add("releasing lease " & $lease.id.value & ": " &
        cleanupErr.msg)
      unresolved.add("lease " & $lease.id.value)
    if cleanupFailures.len == 0:
      if launched:
        raise newException(ReproRunQuotaRolledBackLaunchError, err.msg, err)
      raise err
    var message = err.msg & "; cleanup after the failed launch also failed: " &
      cleanupFailures.join("; ")
    if unresolved.len > 0:
      message.add("; unresolved: " & unresolved.join(", "))
    if launched:
      raise newException(ReproRunQuotaRolledBackLaunchError, message, err)
    raise newException(ReproRunQuotaError, message, err)

proc startWithRunQuota*(session: ReproRunQuotaSession;
                        request: ReproResourceRequest;
                        command: ReproCommandSpec):
    ReproRunQuotaRunningProcess =
  if not session.active:
    raise newException(ReproRunQuotaError, "runquota session is not active")
  try:
    let lease = session.session.leaseWaiting(session.parent, request)
    return session.startGrantedWithRunQuota(lease, command)
  except ReproRunQuotaDeadlockError:
    raise
  except ReproRunQuotaRolledBackLaunchError:
    # Keeps its kind: the command did start before it was rolled back.
    raise
  except CatchableError as err:
    raise newException(ReproRunQuotaError, err.msg)

proc inheritedParentLeaseSet*(): bool =
  ## Whether this process runs under an inherited parent lease
  ## (`RUNQUOTA_PARENT_LEASE` names one). It is nearer than any jobserver
  ## bridge the process also finds: a bridge removes the variable from its
  ## command's environment, so one seen here was exported below the bridge.
  parentLeaseFromEnvironment().isSome

proc helperLeasesAreSubLeases*(): bool =
  ## For a build whose leases are taken by out-of-process helpers, which
  ## opens no session of its own: whether those leases will be sub-leases of
  ## an inherited parent, asked of the daemon once (a `Hello`).
  ##
  ## Raises `ReproRunQuotaUpgradeRequired` when there is a parent and the
  ## daemon predates sub-leases (`parentForSession`), so the build stops
  ## once, before its first leased launch, as an inline session does when
  ## it opens; each helper would otherwise fail its own action. False when
  ## there is no parent, or the daemon cannot be reached (each helper then
  ## meets that itself). A parent the daemon turns out not to know still
  ## answers true: each helper falls back to a host lease then, and the
  ## caller's local pool gate only stays on longer than it had to.
  ##
  ## IT CONNECTS AS THE HELPERS DO (`connectDefault`, as `runWithRunQuota`
  ## does): to the socket of the class `RUNQUOTA_CLASS` names when there is
  ## one, else to the shared endpoint. Asking the shared endpoint directly
  ## answered "no daemon" wherever only the class socket is reachable (a CI
  ## container given that socket alone), so the build kept no local pool
  ## gate and skipped the refusal, while every helper reached the daemon.
  if parentLeaseFromEnvironment().isNone:
    return false
  var client: RunQuotaClient
  try:
    client = connectDefault()
  except CatchableError:
    return false
  try:
    discard parentForSession(client)
  finally:
    client.close()
  true

proc subLeasing*(session: ReproRunQuotaSession): bool =
  ## Whether this session's leases are sub-leases of an inherited parent.
  ## RunQuota then gates no named pool for them (a sub-lease carries none),
  ## so the engine keeps its local pool gate.
  not session.isNil and session.active and session.parent.isSome

proc offerDecisions(session: ReproRunQuotaSession; candidateId: uint64;
                    request: ReproResourceRequest):
    tuple[decisions: seq[OfferedLease]; subLease: bool] =
  ## The daemon's decisions for one candidate, without waiting: a sub-lease
  ## of the session's parent when it has one, else a host lease. A parent
  ## the daemon refuses as unusable is said once and dropped, and the
  ## candidate is offered to the host instead. `subLease` says which was
  ## asked for: a denied sub-lease is final, a denied host lease is retried.
  if session.parent.isSome:
    let parent = session.parent.get()
    let range = request.subLeaseRange()
    try:
      return (session.session.offerSubLease(parent, candidateId,
        request.label, request.runQuotaStatsKey, milliCpu(range.min),
        milliCpu(range.pref), bytes(0'u64)), true)
    except RunQuotaClientError as refusal:
      if session.client.lastDiagnostic.code != diagInvalidArgument:
        raise newException(ReproRunQuotaError,
          subLeaseDeniedText(request, parent, refusal.msg))
      noteUnusableParent(parent, refusal.msg)
      session.parent = none(ParentLeaseRef)
  (session.session.offerCandidates(
    [toCandidate(candidateId, request.toRunQuotaRequest())]), false)

proc parentRefused(session: ReproRunQuotaSession;
                   decision: OfferedLease): bool =
  ## Whether a sub-lease's decision refused the PARENT as unusable (`invalid
  ## argument`: unknown, ended, or another owner's) rather than the request.
  ## The daemon may say so in the decision instead of refusing the message
  ## (``offerDecisions``); either way the parent is said once and dropped,
  ## and the caller offers the request to the host instead, since no
  ## reservation stands to wait behind.
  if session.parent.isNone or decision.diagnostic.code != diagInvalidArgument:
    return false
  noteUnusableParent(session.parent.get(),
    decision.diagnostic.diagnosticText())
  session.parent = none(ParentLeaseRef)
  true

proc offerWithRunQuotaRetry(session: ReproRunQuotaSession;
                            request: ReproResourceRequest;
                            command: ReproCommandSpec;
                            attempts: var int;
                            backoffMs: var int;
                            firstDeniedMs: var int;
                            onLaunched: ReproRunQuotaLaunchedHook = nil):
    ReproRunQuotaOffer =
  ## A denied lease is retried with backoff until the daemon grants or queues
  ## it, bounded by the static-capacity deadlock deadline. Protocol failures
  ## and requests that remain impossible beyond that deadline raise.
  if not session.active:
    raise newException(ReproRunQuotaError, "runquota session is not active")
  var request = request
  let rqRequest = request.toRunQuotaRequest()
  while true:
    inc attempts
    let candidateId = session.nextCandidateId
    inc session.nextCandidateId
    var decisions: seq[OfferedLease]
    var viaSubLease = false
    try:
      (decisions, viaSubLease) = session.offerDecisions(candidateId, request)
    except CatchableError as err:
      raise newException(ReproRunQuotaError, err.msg)
    var sawDecision = false
    var denied = false
    var parentDropped = false
    var denialMessage = ""
    for decision in decisions:
      if decision.clientCandidateId != candidateId:
        continue
      sawDecision = true
      if decision.lease.active and not decision.queued:
        reportGrantedAfterRetry(rqRequest.label, rqRequest.commandStatsId,
          attempts)
        try:
          return ReproRunQuotaOffer(
            kind: rqokStarted,
            running: session.startGrantedWithRunQuota(decision.lease, command,
              onLaunched))
        except ReproRunQuotaRolledBackLaunchError as err:
          # Keeps its kind: the command did start before it was rolled back.
          raise newException(ReproRunQuotaRolledBackLaunchError, err.msg)
        except CatchableError as err:
          raise newException(ReproRunQuotaError, err.msg)
      if decision.lease.active and decision.queued:
        return ReproRunQuotaOffer(
          kind: rqokQueued,
          queued: ReproRunQuotaQueuedProcess(
            candidateId: candidateId,
            lease: decision.lease,
            command: command,
            request: request,
            subLease: viaSubLease,
            active: true,
            reason: decision.diagnostic.diagnosticText()))
      denied = true
      denialMessage = decision.diagnostic.diagnosticText()
      if viaSubLease:
        if session.parentRefused(decision):
          parentDropped = true
          break
        raise newException(ReproRunQuotaError,
          subLeaseDeniedText(request, session.parent.get(), denialMessage))
    if parentDropped:
      # Offered again at once, to the host.
      continue
    if denied:
      waitAfterDenial(rqRequest.label, rqRequest.commandStatsId,
        denialMessage, attempts, firstDeniedMs, backoffMs)
      request = request.withoutExpectedMemory()
      continue
    if not sawDecision:
      raise newException(ReproRunQuotaError,
        "runquota did not return a decision for the offered lease")

proc offerWithRunQuota*(session: ReproRunQuotaSession;
                        request: ReproResourceRequest;
                        command: ReproCommandSpec): ReproRunQuotaOffer =
  ## Offer one process, retrying denials up to the static-capacity deadline.
  var attempts = 0
  var backoffMs = 0
  var firstDeniedMs = -1
  session.offerWithRunQuotaRetry(request, command, attempts, backoffMs,
    firstDeniedMs)

proc reofferRefusedQueued*(session: ReproRunQuotaSession;
                           queued: var ReproRunQuotaQueuedProcess;
                           grant: ReproRunQuotaGrant):
    Option[ReproRunQuotaOffer] =
  ## A queued request the daemon refused while it waited, offered to the host
  ## again without what it was refused for. Two refusals have such an answer:
  ##
  ## A HOST LEASE THAT STATED ITS PEAK (`expectedMemoryBytes`). A budget
  ## reloaded to a smaller one refuses a queued request it can never hold,
  ## and the stated peak may be all that made it too large. It is asked again
  ## without the peak (`withoutExpectedMemory`), as after an immediate denial.
  ##
  ## A QUEUED SUB-LEASE WHOSE PARENT ENDED GOES TO THE HOST. The daemon
  ## refuses a queued sub-lease with `invalid argument` when its parent
  ## stops holding its reservation while it waits. That says the parent is
  ## unusable, exactly as the same code does when the refusal comes at once
  ## (`offerDecisions`, `parentRefused`), and there is no reservation left
  ## to wait behind: the session drops its parent (said once per process)
  ## and the request is offered to the host, started or queued there
  ## (`offerWithRunQuota`). `queued` is spent either way.
  ##
  ## None for any other decision, which the caller treats as before: a
  ## sub-lease DENIED is final, and the denial of a host lease that stated no
  ## peak is the daemon's.
  ## Raises what `offerWithRunQuota` raises.
  if grant.candidateId != queued.candidateId or grant.active:
    return none(ReproRunQuotaOffer)
  if not queued.subLease:
    if queued.request.expectedMemoryBytes == 0'u64:
      return none(ReproRunQuotaOffer)
    queued.active = false
    return some(session.offerWithRunQuota(
      queued.request.withoutExpectedMemory(), queued.command))
  if not grant.invalidArgument:
    return none(ReproRunQuotaOffer)
  queued.active = false
  if session.parent.isSome:
    noteUnusableParent(session.parent.get(), grant.diagnostic)
    session.parent = none(ParentLeaseRef)
  # A HOST DENIAL HERE IS RETRIED IN PLACE, blocking the caller's grant poll
  # for the backoff (`waitAfterDenial` sleeps). There is no path that hands
  # a denied candidate back to the scheduler instead: the batch offer
  # retries its denials the same way (`offerWithRunQuotaBatch`), and the
  # deferred offer kind that would let both requeue it does not exist yet.
  # A current daemon denies only a request that can never fit its static
  # capacity, so the wait ends in the static-capacity deadlock error rather
  # than in a grant; it does not hold a build that can progress.
  some(session.offerWithRunQuota(queued.request, queued.command))

proc maxOfferBatchSize*(session: ReproRunQuotaSession): int =
  ## Maximum number of candidates the daemon will accept in a single
  ## OfferCandidates frame. Negotiated at Hello time. Falls back to the
  ## protocol default if the session is not (yet) active.
  if session.isNil or not session.active:
    return int(DefaultMaxCandidatesPerBatch)
  let limit = session.client.flow.maxCandidatesPerBatch
  if limit == 0'u32:
    int(DefaultMaxCandidatesPerBatch)
  else:
    int(limit)

# Defined beside the scheduler-facing process API further down; the batch
# rollback below resolves what it owns through these same procs rather than
# through a second, private copy of the cancel/release logic.
proc cancelQueued*(queued: var ReproRunQuotaQueuedProcess)
proc cancelAndWait*(running: var ReproRunQuotaRunningProcess;
                    taskName = ""): ReproRunQuotaExecution

proc rollbackBatchOwnership(offers: var seq[ReproRunQuotaOffer];
                            unstarted: var Table[uint64, OfferedLease]):
    string =
  ## Resolve every decision a failing ``offerWithRunQuotaBatch`` still owns,
  ## in the order RunQuota-Protocol-And-Client-Libraries.md, "Ownership Across
  ## a Batched Client Launch" gives: cancel the queued requests, release the
  ## granted (or queued) leases nothing was started for, then cancel and wait
  ## for each child actually launched -- through its own process handle, so
  ## the child is reaped and not merely forgotten -- which finishes and
  ## releases its lease.
  ##
  ## Returns the text to append to the initiating error: what was rolled back
  ## (so a staged action failed only by association says so), every cleanup
  ## step that failed, and the lease ids and child pids that could not be
  ## resolved. Each step is guarded on its own: one failing release must not
  ## leave the children after it running. Never raises.
  var cleanupFailures: seq[string]
  var unresolvedLeases: seq[string]
  var unresolvedPids: seq[string]
  var cancelledQueued = 0
  var releasedUnstarted = 0
  var drainedPids: seq[string]
  for offer in offers.mitems:
    if offer.kind == rqokQueued and offer.queued.active:
      let leaseId = $offer.queued.lease.id.value
      try:
        offer.queued.cancelQueued()
        inc cancelledQueued
      except CatchableError as err:
        cleanupFailures.add("cancelling queued lease " & leaseId & ": " &
          err.msg)
        unresolvedLeases.add(leaseId)
  for decision in unstarted.mvalues:
    if not decision.lease.active:
      continue
    let leaseId = $decision.lease.id.value
    try:
      decision.lease.release()
      inc releasedUnstarted
    except CatchableError as err:
      cleanupFailures.add("releasing unstarted lease " & leaseId & ": " &
        err.msg)
      unresolvedLeases.add(leaseId)
  unstarted.clear()
  for offer in offers.mitems:
    if offer.kind == rqokStarted and offer.running.active and
        not offer.running.completed:
      let leaseId = $offer.running.lease.id.value
      let pid = $offer.running.child.info.processId
      try:
        discard offer.running.cancelAndWait()
        drainedPids.add(pid)
      except CatchableError as err:
        # Whether the child was reaped before the lease traffic failed is not
        # observable from here, so both identities are disclosed.
        cleanupFailures.add("cancelling child pid " & pid & " (lease " &
          leaseId & "): " & err.msg)
        unresolvedLeases.add(leaseId)
        unresolvedPids.add(pid)
  var rolledBack: seq[string]
  if drainedPids.len > 0:
    rolledBack.add("cancelled and reaped " & $drainedPids.len &
      " started child(ren) (pid " & drainedPids.join(", ") & ")")
  if cancelledQueued > 0:
    rolledBack.add("cancelled " & $cancelledQueued & " queued lease(s)")
  if releasedUnstarted > 0:
    rolledBack.add("released " & $releasedUnstarted &
      " lease(s) granted to candidates that were never started")
  if rolledBack.len > 0:
    result.add("; batch launch rolled back: " & rolledBack.join(", "))
  if cleanupFailures.len > 0:
    result.add("; rollback failed: " & cleanupFailures.join("; "))
  if unresolvedLeases.len > 0 or unresolvedPids.len > 0:
    result.add("; unresolved after rollback: leases [" &
      unresolvedLeases.join(", ") & "], child pids [" &
      unresolvedPids.join(", ") & "]")

type ReproRunQuotaStartedHook* = proc (index, processId: int) {.closure.}
  ## Told which batch member's process was just launched, and its pid, the
  ## moment that process exists (see `ReproRunQuotaLaunchedHook`): before
  ## RunQuota is told it runs and before the batch moves on to the next
  ## member. A batch can go on for a long time after a start (a later member
  ## that is denied is retried with backoff), and a caller that must record
  ## what it started (a canonical work key records the process tree that
  ## writes its work tree) cannot wait for the whole batch to return. An
  ## exception from the hook fails the batch, which rolls back what it
  ## started.

proc memberLaunchHook(onStarted: ReproRunQuotaStartedHook;
                      index: int): ReproRunQuotaLaunchedHook =
  ## `onStarted` bound to batch member `index`, or nil without one.
  if onStarted == nil:
    return nil
  result = proc (processId: int) = onStarted(index, processId)

proc offerWithRunQuotaBatch*(session: ReproRunQuotaSession;
                             requests: openArray[ReproResourceRequest];
                             commands: openArray[ReproCommandSpec];
                             onStarted: ReproRunQuotaStartedHook = nil):
    seq[ReproRunQuotaOffer] =
  ## Pipelined launch: submit up to ``maxCandidatesPerBatch`` candidates
  ## to the daemon in a single round-trip, then start the granted ones
  ## locally. Returns one offer per input, in the same order. Granted
  ## offers spawn their child process; queued offers carry the lease so
  ## the scheduler can adopt them later via ``pollRunQuotaGrants``.
  ##
  ## This eliminates the previous O(N) round-trip blow-up where the
  ## scheduler waited on every offer response before issuing the next
  ## one — the dominant contributor to the runquota=on vs runquota=off
  ## ratio gap at parallel=32.
  ##
  ## All or nothing for ownership: when it raises, nothing it accepted is
  ## left behind. Children it started have been cancelled and reaped, queued
  ## and never-started leases released, and the error carries the initiating
  ## failure first, then what was rolled back and anything that could not be
  ## (``rollbackBatchOwnership``).
  if requests.len != commands.len:
    raise newException(ReproRunQuotaError,
      "runquota batch offer: requests and commands have different lengths")
  if not session.active:
    raise newException(ReproRunQuotaError, "runquota session is not active")
  result = newSeq[ReproRunQuotaOffer](requests.len)
  if requests.len == 0:
    return
  let batchLimit = max(1, session.maxOfferBatchSize())
  var processed = 0
  # Decisions the daemon has returned for the current chunk that have not yet
  # been turned into an entry of ``result``. Each one is taken OUT of this
  # table before it is acted on, so at any moment every accepted lease is
  # owned by exactly one place: this table (granted or queued, nothing
  # started), ``result`` (a running child or a queued handle), or the callee
  # that is starting it, which resolves its own lease if it fails. That
  # invariant is what lets the rollback below account for every decision
  # without releasing anything twice.
  var unstarted = initTable[uint64, OfferedLease]()
  # The request whose command is being started right now, or -1. A start
  # that fails after its process was launched rolls that process back itself
  # (``ReproRunQuotaRolledBackLaunchError``); the index is what lets the
  # error below say which request it was.
  var startingIndex = -1
  try:
    while processed < requests.len:
      # Sub-leases are asked for one at a time: `RequestSubLease` carries
      # one candidate.
      let subLeasing = session.parent.isSome
      let chunk =
        if subLeasing: 1
        else: min(batchLimit, requests.len - processed)
      var candidates = newSeq[LeaseCandidate](chunk)
      var candidateIds = newSeq[uint64](chunk)
      for i in 0 ..< chunk:
        let cid = session.nextCandidateId
        inc session.nextCandidateId
        candidateIds[i] = cid
        candidates[i] = toCandidate(cid, requests[processed + i].toRunQuotaRequest())
      var decisions: seq[OfferedLease]
      var viaSubLease = false
      if subLeasing:
        (decisions, viaSubLease) = session.offerDecisions(candidateIds[0],
          requests[processed])
      else:
        decisions = session.session.offerCandidates(candidates)
      for decision in decisions:
        unstarted[decision.clientCandidateId] = decision
      for i in 0 ..< chunk:
        let cid = candidateIds[i]
        let inputIndex = processed + i
        var decision: OfferedLease
        if not unstarted.pop(cid, decision):
          raise newException(ReproRunQuotaError,
            "runquota did not return a decision for offered candidate " & $cid)
        if decision.lease.active and not decision.queued:
          startingIndex = inputIndex
          result[inputIndex] = ReproRunQuotaOffer(
            kind: rqokStarted,
            running: session.startGrantedWithRunQuota(
              decision.lease, commands[inputIndex],
              memberLaunchHook(onStarted, inputIndex)))
          startingIndex = -1
        elif decision.lease.active and decision.queued:
          result[inputIndex] = ReproRunQuotaOffer(
            kind: rqokQueued,
            queued: ReproRunQuotaQueuedProcess(
              candidateId: cid,
              lease: decision.lease,
              command: commands[inputIndex],
              request: requests[inputIndex],
              subLease: viaSubLease,
              active: true,
              reason: decision.diagnostic.diagnosticText()))
        elif viaSubLease and session.parentRefused(decision):
          # The parent is unusable: this request goes to the host instead.
          var attempts = 1
          var backoff = 0
          var firstDeniedMs = -1
          result[inputIndex] = session.offerWithRunQuotaRetry(
            requests[inputIndex], commands[inputIndex], attempts, backoff,
            firstDeniedMs)
        elif viaSubLease:
          # A sub-lease its parent can never hold: final, at once. Retrying
          # cannot make it fit, and the host must not be asked instead.
          raise newException(ReproRunQuotaError,
            subLeaseDeniedText(requests[inputIndex], session.parent.get(),
              decision.diagnostic.diagnosticText()))
        else:
          # Per docs/runquota-policy.md: a denied candidate MUST delay
          # and retry, not fail the build.  The other batch members have
          # already been processed (started/queued); re-offer just this
          # one synchronously with backoff until it lands as started or
          # queued.  This serialises retries within the batch — a future
          # rqokDeferred offer kind (tracked in the spec doc) would let
          # the engine reinsert deferred candidates onto the ready queue
          # so unrelated work keeps flowing in parallel.
          var deniedRetryBackoff = 0
          var deniedRetryAttempts = 1
          var firstDeniedMs = -1
          let deniedMessage = decision.diagnostic.diagnosticText()
          waitAfterDenial(requests[inputIndex].label,
            requests[inputIndex].runQuotaStatsKey, deniedMessage,
            deniedRetryAttempts, firstDeniedMs, deniedRetryBackoff)
          startingIndex = inputIndex
          result[inputIndex] = session.offerWithRunQuotaRetry(
            requests[inputIndex].withoutExpectedMemory(),
            commands[inputIndex], deniedRetryAttempts,
            deniedRetryBackoff, firstDeniedMs,
            memberLaunchHook(onStarted, inputIndex))
          startingIndex = -1
      processed += chunk
  except CatchableError as err:
    # The partial ``result`` never reaches the caller, so nothing else can
    # resolve what it holds: roll the batch back before unwinding, and keep
    # the initiating error's text and kind (a static-capacity deadlock stays a
    # deadlock -- the scheduler reports it as a build-level outcome). The
    # initiating exception itself rides along as ``parent``.
    # Which requests had a process before the rollback cancels them: the
    # caller reports those as commands that started, and every other one as
    # never started.
    var launchedInputs: seq[int]
    for index, offer in result:
      if offer.kind == rqokStarted and offer.running.active:
        launchedInputs.add(index)
    if startingIndex >= 0 and err of ReproRunQuotaRolledBackLaunchError:
      launchedInputs.add(startingIndex)
    let rollback = rollbackBatchOwnership(result, unstarted)
    let message = err.msg & rollback
    var raised =
      if err of ReproRunQuotaDeadlockError:
        (ref ReproRunQuotaError)(newException(ReproRunQuotaDeadlockError,
          message, err))
      else: newException(ReproRunQuotaError, message, err)
    raised.launchedInputs = launchedInputs
    raise raised

proc pollRunQuotaGrants*(session: ReproRunQuotaSession):
    seq[ReproRunQuotaGrant] =
  if not session.active:
    raise newException(ReproRunQuotaError, "runquota session is not active")
  try:
    for decision in session.session.pollNextGrant():
      result.add(ReproRunQuotaGrant(
        candidateId: decision.clientCandidateId,
        queued: decision.queued,
        active: decision.lease.active,
        diagnostic: decision.diagnostic.diagnosticText(),
        lease: decision.lease))
  except CatchableError as err:
    raise newException(ReproRunQuotaError, err.msg)

type
  ReproRunQuotaGrantPoll* = object
    ## One bounded read of the grant stream. ``frameReceived`` is liveness: the
    ## daemon answered the outstanding GrantNext (usually with an EMPTY batch
    ## while our candidates are still legitimately queued). ``false`` means no
    ## complete frame arrived inside the window, which on its own does not tell
    ## a quiet daemon from a wedged one -- ``probeRunQuotaLiveness`` does.
    frameReceived*: bool
    requestDeferred*: bool
      ## No frame, because the GrantNext this read needed could not be
      ## written within the bound: the daemon was not draining its socket.
      ## Nothing was sent and the connection is intact; the next read sends
      ## it. Silence, like any other read that saw no frame -- reported so a
      ## caller can say so, not so it can fail.
    grants*: seq[ReproRunQuotaGrant]

proc pollRunQuotaGrantsBounded*(session: ReproRunQuotaSession;
                                timeoutMs: int): ReproRunQuotaGrantPoll =
  ## ``pollRunQuotaGrants`` with the read bounded to ``timeoutMs``.
  ##
  ## The unbounded form blocks in ``recv`` until the daemon answers, so a
  ## daemon that accepts the connection and then never answers (wedged, or
  ## mid-restart) froze the build engine's scheduler loop with nothing on
  ## screen. This form returns after ``timeoutMs`` either way and keeps the
  ## GrantNext parked, so the caller can keep its own clock and say so.
  ##
  ## The bound covers sending the GrantNext as well. A daemon too busy to
  ## take it within the bound is silence too (``requestDeferred``), judged by
  ## the caller's clock like any other read that saw no frame; it is not an
  ## error, since nothing was sent and the connection is intact. Only a
  ## transport that is broken -- a closed peer, or a frame cut off part-way --
  ## raises.
  if not session.active:
    raise newException(ReproRunQuotaError, "runquota session is not active")
  try:
    let polled = session.session.pollNextGrantBounded(max(1, timeoutMs))
    case polled.kind
    of grantPollTimeout:
      result.frameReceived = false
      result.requestDeferred = polled.writeDeferred
    of grantPollFrame:
      result.frameReceived = true
      for decision in polled.decisions:
        result.grants.add(ReproRunQuotaGrant(
          candidateId: decision.clientCandidateId,
          queued: decision.queued,
          active: decision.lease.active,
          diagnostic: decision.diagnostic.diagnosticText(),
          invalidArgument: decision.diagnostic.code == diagInvalidArgument,
          lease: decision.lease))
  except CatchableError as err:
    raise newException(ReproRunQuotaError, err.msg)

proc probeRunQuotaLiveness*(session: ReproRunQuotaSession;
                            timeoutMs: int): bool =
  ## A bounded status round trip on the session's own connection. ``true``
  ## proves the daemon is alive and answering; ``false`` is silence (or a
  ## dead connection). Never blocks longer than ``timeoutMs``.
  ##
  ## A silent probe leaves the session usable for the next grant poll: a
  ## status request that could not be written within the bound was never
  ## sent and takes no in-flight slot, and one whose answer did not arrive
  ## in time gives its slot back, its late answer dropped (``runquota_client``
  ## ``writeRequestFrame`` / ``abandonRequest``). Only a status request cut
  ## off part-way breaks the connection (it is shut down); a later poll that
  ## has to send a GrantNext then raises, and one still waiting on a GrantNext
  ## already sent reads end of input, which is silence the caller's clock
  ## ends like any other.
  if session.isNil or not session.active:
    return false
  try:
    discard session.client.daemonStatus(timeoutMs = max(1, timeoutMs))
    true
  except CatchableError:
    false

proc runQuotaDaemonMemoryBudget*(): Option[uint64] =
  ## The memory budget the running daemon enforces on its local machine, from
  ## its ``topology`` inspection subject; ``none`` when no daemon answers.
  ## Asked only to say whether ``REPROBUILD_RUNQUOTA_MEMORY_BYTES`` matches
  ## the daemon a command found already running.
  try:
    var client = connectDefault()
    defer: client.close()
    let topology = parseJson(client.inspectionJson("topology"))
    for machine in topology{"machines"}:
      if machine{"id"}.getStr == DefaultMachineId:
        return some(uint64(machine{"memory_bytes"}.getBiggestInt))
  except CatchableError:
    discard
  none(uint64)

proc runQuotaEndpointText*(): string =
  ## The RunQuota endpoint this process talks to, as a reader would type it:
  ## the ``RUNQUOTA_SOCKET`` override when set, otherwise the host-wide default.
  ## Named in every queue diagnostic because "which daemon?" is the first
  ## question when a wait is caused by somebody else's work.
  let overridePath = getEnv("RUNQUOTA_SOCKET")
  let endpoint =
    if overridePath.len > 0: endpointForPath(overridePath)
    else: defaultEndpoint()
  if overridePath.len > 0 and overridePath != endpoint.path:
    endpoint.path & " (RUNQUOTA_SOCKET=" & overridePath & ")"
  else:
    endpoint.path

proc formatLeaseBytes(bytes: BiggestInt): string =
  const gib = 1024.0 * 1024.0 * 1024.0
  const mib = 1024.0 * 1024.0
  if float(bytes) >= gib:
    formatFloat(float(bytes) / gib, ffDecimal, 1) & " GiB"
  else:
    formatFloat(float(bytes) / mib, ffDecimal, 0) & " MiB"

proc summarizeRunQuotaLeaseHolders*(leasesJson: string;
                                    excludeSessionId = 0'u64): seq[string] =
  ## Render the daemon's ``leases`` inspection document as one line per lease
  ## that currently HOLDS capacity (everything except queued candidates), e.g.
  ##
  ##   lease 14 "npm-vendor-geminiCliSource" session 8 state=supervisor_lost cpu=1000m mem=1.5 GiB
  ##
  ## This is the "what am I waiting on" half of a queue diagnostic. The
  ## daemon's own queue reason says only that a candidate does not fit; it
  ## does not say who is holding the budget, and the answer is routinely
  ## another workspace's build -- or a lease whose supervisor died and which
  ## still pins memory. Pure (a JSON string in, lines out) so it is testable
  ## without a daemon. Malformed input yields no lines rather than raising: a
  ## diagnostic must never be the thing that fails.
  try:
    let doc = parseJson(leasesJson)
    if doc.kind != JObject or not doc.hasKey("leases") or
        doc["leases"].kind != JArray:
      return
    for lease in doc["leases"]:
      if lease.kind != JObject:
        continue
      let state = lease{"state"}.getStr()
      if state == "queued":
        continue
      let sessionId = uint64(lease{"session_id"}.getBiggestInt())
      if excludeSessionId != 0'u64 and sessionId == excludeSessionId:
        continue
      let resources = lease{"resources"}
      var line = "lease " & $lease{"id"}.getBiggestInt() & " \"" &
        lease{"label"}.getStr() & "\" session " & $sessionId &
        " state=" & state
      if resources != nil and resources.kind == JObject:
        line.add(" cpu=" & $resources{"cpu_milli"}.getBiggestInt() & "m")
        line.add(" mem=" &
          formatLeaseBytes(resources{"memory_bytes"}.getBiggestInt()))
        let pools = resources{"named_pools"}
        if pools != nil and pools.kind == JArray:
          for pool in pools:
            line.add(" pool:" & pool{"name"}.getStr() & "=" &
              $pool{"units"}.getBiggestInt())
      result.add(line)
  except CatchableError:
    result = @[]

# ---------------------------------------------------------------------------
# Suspended sessions: the leases a nested engine pass can never wait out.
#
# The scheduler runs some built-in nodes INLINE, on its own thread, and a node
# may run a whole nested engine pass (the HL-10 lock-update node evaluates the
# recipe: an interface extract, a provider compile). While it does, the outer
# scheduler is suspended: it polls nothing and reaps nothing, so a lease its
# session holds cannot be released until the node returns. A nested pass
# queued behind such a lease alone waits for something only its own caller
# can end -- hold-and-wait inside one thread.
#
# The engine marks its session suspended for the length of an inline node
# (``withRunQuotaSessionSuspended``); a nested pass's queue diagnostic splits
# the daemon's lease holders into those of a suspended session and the rest
# (``splitRunQuotaLeaseHolders``), and fails at once when only the former hold
# capacity (Build-Engine-And-Scheduler.md §"Inline nodes that run nested
# engine passes").
#
# Per THREAD: a nested pass suspends the scheduler of the thread it runs on.
# A worker thread runs nothing that takes a lease (``builtin_dispatch``), so a
# session suspended on one thread never explains a wait on another.
# ---------------------------------------------------------------------------

var suspendedRunQuotaSessions {.threadvar.}: seq[uint64]

proc runQuotaSessionId*(session: ReproRunQuotaSession): uint64 =
  ## The daemon's id for ``session``; ``0`` for nil or an inactive session.
  if session.isNil or not session.active:
    return 0'u64
  session.session.id.value

proc suspendedRunQuotaSessionIds*(): seq[uint64] =
  ## The sessions of this thread whose scheduler is suspended in an inline
  ## node, innermost last.
  suspendedRunQuotaSessions

proc suspendRunQuotaSession*(session: ReproRunQuotaSession) =
  ## Mark ``session`` suspended: its scheduler is about to run something
  ## inline and will release none of its leases until it returns. Paired with
  ## ``resumeRunQuotaSession``; prefer ``withRunQuotaSessionSuspended``.
  let id = runQuotaSessionId(session)
  if id != 0'u64:
    suspendedRunQuotaSessions.add(id)

proc resumeRunQuotaSession*(session: ReproRunQuotaSession) =
  ## Undo the innermost ``suspendRunQuotaSession`` of ``session``. Matched by
  ## id rather than position, so a session closed in between (its id then
  ## reads ``0``) cannot leave a stale entry behind.
  if session.isNil:
    return
  let id = session.session.id.value
  for i in countdown(suspendedRunQuotaSessions.high, 0):
    if suspendedRunQuotaSessions[i] == id:
      suspendedRunQuotaSessions.delete(i)
      return

template withRunQuotaSessionSuspended*(session: ReproRunQuotaSession;
                                       body: untyped) =
  ## Run ``body`` with ``session`` marked suspended (see above).
  let suspendedSession = session
  suspendRunQuotaSession(suspendedSession)
  try:
    body
  finally:
    resumeRunQuotaSession(suspendedSession)

type
  RunQuotaLeaseHolderSplit* = object
    ## The daemon's capacity holders, split by whether a suspended scheduler
    ## of this thread owns them. ``known`` is false when the daemon could not
    ## be asked; a caller must then decide nothing from the split.
    known*: bool
    suspended*: seq[string]
      ## Leases of a suspended session: released only after the waiter's
      ## own caller returns.
    others*: seq[string]
      ## Every other lease holding capacity: these can end on their own.

proc splitRunQuotaLeaseHolders*(leasesJson: string;
                                suspendedSessions: openArray[uint64]):
    RunQuotaLeaseHolderSplit =
  ## Pure: the holder lines of ``summarizeRunQuotaLeaseHolders``, split by
  ## the session that owns each. Malformed input yields ``known = false``.
  try:
    let doc = parseJson(leasesJson)
    if doc.kind != JObject or not doc.hasKey("leases") or
        doc["leases"].kind != JArray:
      return
    result.known = true
    for lease in doc["leases"]:
      if lease.kind != JObject or lease{"state"}.getStr() == "queued":
        continue
      let sessionId = uint64(lease{"session_id"}.getBiggestInt())
      # One lease at a time through the summarizer keeps a single rendering
      # of a holder line.
      let lines = summarizeRunQuotaLeaseHolders($(%*{"leases": [lease]}))
      if sessionId in suspendedSessions:
        result.suspended.add(lines)
      else:
        result.others.add(lines)
  except CatchableError:
    result = RunQuotaLeaseHolderSplit()

proc runQuotaLeaseHolderSplit*(session: ReproRunQuotaSession):
    RunQuotaLeaseHolderSplit =
  ## ``splitRunQuotaLeaseHolders`` over the daemon's current lease table,
  ## against this thread's suspended sessions. Best effort: ``known = false``
  ## on any failure.
  if session.isNil or not session.active:
    return
  try:
    result = splitRunQuotaLeaseHolders(
      session.client.inspectionJson("leases"), suspendedRunQuotaSessions)
  except CatchableError:
    result = RunQuotaLeaseHolderSplit()

proc runQuotaLeaseHolders*(session: ReproRunQuotaSession): seq[string] =
  ## Best-effort snapshot of who holds the daemon's capacity right now, via
  ## the ``leases`` inspection subject on the session's own connection. Empty
  ## on any failure. Callers invoke it only right after the daemon has
  ## answered a grant poll, i.e. while it is demonstrably responsive.
  if session.isNil or not session.active:
    return
  try:
    result = summarizeRunQuotaLeaseHolders(
      session.client.inspectionJson("leases"))
  except CatchableError:
    result = @[]

proc summarizeSessionLeases*(leasesJson: string; sessionId: uint64): seq[string] =
  ## One line per lease of ``sessionId`` that is not finished, in ANY state
  ## (queued included): exactly the set the daemon's ``CloseSession`` refuses
  ## on ("session still owns leases"). Names the lease id, its label (the
  ## action) and its state, so a refused close says which lease leaked and
  ## which action held it. Pure; malformed input yields no lines.
  try:
    let doc = parseJson(leasesJson)
    if doc.kind != JObject or not doc.hasKey("leases") or
        doc["leases"].kind != JArray:
      return
    for lease in doc["leases"]:
      if lease.kind != JObject or
          uint64(lease{"session_id"}.getBiggestInt()) != sessionId:
        continue
      let state = lease{"state"}.getStr()
      if state == "finished":
        continue
      result.add("lease " & $lease{"id"}.getBiggestInt() & " \"" &
        lease{"label"}.getStr() & "\" state=" & state &
        " child=" & $lease{"child_process_id"}.getBiggestInt())
  except CatchableError:
    result = @[]

proc runQuotaSessionLeases*(session: ReproRunQuotaSession): seq[string] =
  ## The leases the daemon still counts against ``session``'s close. Best
  ## effort: empty on any failure, since it only enriches a failure report.
  if session.isNil or not session.active:
    return
  try:
    result = summarizeSessionLeases(session.client.inspectionJson("leases"),
      session.session.id.value)
  except CatchableError:
    result = @[]

const
  runQuotaQueueTimeoutEnv* = "REPRO_RUNQUOTA_QUEUE_TIMEOUT"
    ## Milliseconds. Bounds how long a scheduler whose every in-flight action
    ## is QUEUED at RunQuota (so nothing of its own is making progress) keeps
    ## waiting before it fails with a diagnostic naming what it waited on.
  devEnvRunQuotaQueueTimeoutMsDefault* = 120_000
    ## The bound a dev-env activation (``repro exec``/``shell``/``run``/
    ## ``tasks``) uses when ``REPRO_RUNQUOTA_QUEUE_TIMEOUT`` is unset: two
    ## minutes of being unable to start even its own small recipe compile
    ## because other work holds the whole budget. A ``just`` recipe that
    ## waited longer than that with nothing to show was indistinguishable from
    ## a hang, which is the defect this bound exists to remove.

proc runQuotaQueueTimeoutMs*(fallback: int): int =
  ## ``REPRO_RUNQUOTA_QUEUE_TIMEOUT`` when it holds a positive integer,
  ## otherwise ``fallback`` (``0`` = no bound, heartbeats only).
  let raw = getEnv(runQuotaQueueTimeoutEnv, "").strip()
  if raw.len == 0:
    return fallback
  try:
    let parsed = parseInt(raw)
    if parsed > 0: parsed else: fallback
  except ValueError:
    fallback

type
  RunQuotaQueueWaitVerdict* = enum
    ## What the scheduler should do on one tick of a RunQuota queue wait.
    rqwKeepWaiting   ## not blocked, or blocked but nothing to say yet
    rqwAnnounce      ## just became blocked: say what we are waiting on, once
    rqwHeartbeat     ## still blocked: say so again, with how long
    rqwTimedOut      ## blocked past the bound: fail with a diagnostic

  RunQuotaQueueWait* = object
    ## State of a scheduler's "am I stuck behind somebody else's leases?"
    ## clock. ``blocked`` means every in-flight action of THIS scheduler is
    ## queued at RunQuota, so nothing of its own is making progress -- the
    ## only state in which a wait can look like a hang. Queueing while some of
    ## our own actions run is ordinary contention and is left to the progress
    ## renderer.
    blockedSinceMs*: int
    lastReportMs*: int
    announced*: bool

proc initRunQuotaQueueWait*(): RunQuotaQueueWait =
  RunQuotaQueueWait(blockedSinceMs: -1, lastReportMs: -1, announced: false)

proc stepRunQuotaQueueWait*(wait: var RunQuotaQueueWait; blocked: bool;
                            nowMs, announceAfterMs, heartbeatMs,
                            timeoutMs: int): RunQuotaQueueWaitVerdict =
  ## Advance the queue-wait clock by one scheduler tick. Pure, so the policy
  ## is unit-tested without a daemon:
  ##
  ## * not blocked -> reset; the next block starts a fresh clock;
  ## * blocked for ``timeoutMs`` (> 0) -> ``rqwTimedOut``;
  ## * blocked for ``announceAfterMs`` -> ``rqwAnnounce`` exactly once (a
  ##   candidate queued for a few milliseconds is ordinary and says nothing);
  ## * after that, ``rqwHeartbeat`` every ``heartbeatMs``.
  ##
  ## ``timeoutMs <= 0`` never times out; the wait is then bounded only by the
  ## daemon-silence deadline, but it is never silent.
  if not blocked:
    wait = initRunQuotaQueueWait()
    return rqwKeepWaiting
  if wait.blockedSinceMs < 0:
    wait.blockedSinceMs = nowMs
  let blockedMs = nowMs - wait.blockedSinceMs
  if timeoutMs > 0 and blockedMs >= timeoutMs:
    return rqwTimedOut
  if not wait.announced:
    if blockedMs < announceAfterMs:
      return rqwKeepWaiting
    wait.announced = true
    wait.lastReportMs = nowMs
    return rqwAnnounce
  if heartbeatMs > 0 and nowMs - wait.lastReportMs >= heartbeatMs:
    wait.lastReportMs = nowMs
    return rqwHeartbeat
  rqwKeepWaiting

proc holdersText(holders: openArray[string]): string =
  if holders.len == 0:
    return "  (the daemon did not report any lease holding capacity)"
  for i, holder in holders:
    if i > 0:
      result.add("\n")
    result.add("  " & holder)

proc runQuotaQueueWaitMessage*(actions: openArray[string];
                               reason, endpoint: string;
                               holders: openArray[string];
                               waitedMs: int): string =
  ## The line printed when a scheduler becomes fully blocked at RunQuota and on
  ## each heartbeat after that. Names the actions, the daemon's reason, the
  ## endpoint, and who holds the capacity.
  result = "runquota.waiting " & actions.join(", ") &
    " queued at RunQuota for " & $(waitedMs div 1000) & "s" &
    " (endpoint " & endpoint & ")"
  if reason.len > 0:
    result.add(": " & reason)
  result.add("\n  capacity is held by:\n" & holdersText(holders))

proc runQuotaQueueTimeoutMessage*(actions: openArray[string];
                                  reason, endpoint: string;
                                  holders: openArray[string];
                                  waitedMs: int): string =
  ## The failure a bounded queue wait ends with. Principle 2 of
  ## Interactive-UX-And-Progress.md: name the offender and the fix.
  result = "gave up after " & $(waitedMs div 1000) & "s waiting for a " &
    "RunQuota grant for " & actions.join(", ") & " (endpoint " & endpoint &
    ")"
  if reason.len > 0:
    result.add(": " & reason)
  result.add(".\n  Nothing of this command could start because the RunQuota " &
    "budget is held by:\n" & holdersText(holders))
  result.add("\n  Remedies: wait for that work to finish and retry; stop it; " &
    "a lease in state=supervisor_lost belongs to a process that died and " &
    "keeps its budget until runquotad is restarted; raise the bound with " &
    runQuotaQueueTimeoutEnv & "=<milliseconds>; or bypass RunQuota for this " &
    "command with REPROBUILD_NO_RUNQUOTA=1 (unsafe: its processes are then " &
    "not admitted against the host budget).")

proc runQuotaSelfBlockedMessage*(actions: openArray[string];
                                 reason, endpoint: string;
                                 suspendedHolders: openArray[string];
                                 waitedMs: int): string =
  ## The failure of a queue wait that cannot end: every lease holding the
  ## capacity belongs to a scheduler of this thread that is suspended in an
  ## inline node -- the one this wait runs inside -- so it is released only
  ## after this wait returns. Names the actions, the daemon's reason and the
  ## holders, so the report points at the scheduler that ran the node.
  result = "the RunQuota lease for " & actions.join(", ") & " (endpoint " &
    endpoint & ") can never be granted"
  if reason.len > 0:
    result.add(": " & reason)
  result.add(".\n  The capacity it waits for is held only by leases of a " &
    "build scheduler in this process that is suspended while it runs this " &
    "nested pass inline, and that scheduler releases them only after the " &
    "pass returns (waited " & $(waitedMs div 1000) & "s):\n" &
    holdersText(suspendedHolders))
  result.add("\n  Waiting longer cannot help: this is a defect in the " &
    "scheduler that started the nested pass while it held those leases. " &
    "Report it with this message.")

proc startGrantedWithRunQuota*(session: ReproRunQuotaSession;
                               queued: var ReproRunQuotaQueuedProcess;
                               grant: ReproRunQuotaGrant;
                               onLaunched: ReproRunQuotaLaunchedHook = nil):
    ReproRunQuotaRunningProcess =
  if not queued.active:
    raise newException(ReproRunQuotaError, "runquota queued process is not active")
  if grant.candidateId != queued.candidateId:
    raise newException(ReproRunQuotaError, "runquota grant candidate mismatch")
  if not grant.active or grant.queued:
    raise newException(ReproRunQuotaError,
      "runquota denied queued lease: " & grant.diagnostic)
  queued.active = false
  session.startGrantedWithRunQuota(grant.lease, queued.command, onLaunched)

proc cancelQueued*(queued: var ReproRunQuotaQueuedProcess) =
  if not queued.active:
    return
  if queued.lease.active:
    queued.lease.release()
  queued.active = false

proc releaseUnclaimedGrant*(grant: var ReproRunQuotaGrant) =
  ## Give back a lease the daemon granted that no queued process will start.
  ##
  ## The daemon delivers each grant exactly once (it marks the row delivered
  ## when it answers the GrantNext), so a grant the caller does not consume
  ## stays GRANTED, child 0, until the session closes, and the close is then
  ## refused with "session still owns leases".
  if grant.active and not grant.queued and grant.lease.active:
    grant.lease.release()

proc pollCompletion*(running: var ReproRunQuotaRunningProcess): bool =
  if running.completed:
    return true
  if not running.active:
    return false
  running.child.pollCompletion()

proc sizingDataEnabled*(): bool =
  ## Whether this process takes the `sizing-data` measurement
  ## (`RUNQUOTA_MEASUREMENT`, off by default): the engine then computes each
  ## action's `after` list, which costs a walk of its dependencies per
  ## finish, and the launcher sends memory profiles and IO bytes.
  measureSizingData in clientMeasurements()

proc declareAfter*(running: var ReproRunQuotaRunningProcess;
                   leases: seq[uint64]) =
  ## The leases (of this build's session) of the actions this one waited
  ## for. More than `MaxAfterLeases` is not declared at all: the replay then
  ## falls back to the recorded offset, which is weaker but not wrong,
  ## whereas a truncated list would claim the rest were not waited for.
  if leases.len > MaxAfterLeases:
    running.afterKnown = false
    running.afterLeases = @[]
    return
  running.afterKnown = true
  running.afterLeases = leases

proc sizingOf(running: ReproRunQuotaRunningProcess;
              completion: ProcessCompletion): FinishSizing =
  result = completion.finishSizing()
  result.afterKnown = running.afterKnown
  result.afterLeases = running.afterLeases

proc taskOf(running: var ReproRunQuotaRunningProcess;
            taskName: string): string =
  ## The task the execution ran, declared on its session's connection the
  ## first time it is named (``declareTask``), or "" -- no task -- outside a
  ## repository, for a daemon below ``IdentityMinor``, or when the
  ## declaration cannot be made. Never raises: a task is an observation.
  if taskName.len == 0 or not running.attribution.inRepository or
      running.lease.session.isNil:
    return ""
  try:
    running.lease.session[].declareTask(running.attribution.canonicalRemote,
      TaskKindAction, taskNameFor(taskName))
  except CatchableError:
    ""

proc finishCompleted*(running: var ReproRunQuotaRunningProcess;
                      taskName = ""): ReproRunQuotaExecution =
  ## ``taskName`` is the action's id: its execution is recorded under the
  ## task of that name in the session's repository (`taskOf`).
  if running.completed:
    return running.execution
  if not running.active:
    raise newException(ReproRunQuotaError, "runquota process is not active")
  try:
    if not running.child.pollCompletion():
      discard running.child.waitForCompletion()
    let completion = running.child.completion
    let outcome = finishOutcome(completion, running.child)
    let capBlock = running.memoryCap.finishBlock(completion)
    running.child.close()
    var leaseFinishedSent = false
    var leaseReleased = false
    let task = running.taskOf(taskName)
    try:
      running.lease.finish(
        outcome = outcome,
        peakMemoryBytes = completion.peakResidentMemoryBytes,
        processCount = completion.processCount,
        totals = completion.totals,
        cpuProfile = completion.cpuProfile,
        askExpectedDuration = pressureReportsEnabled(),
        sizing = running.sizingOf(completion),
        memoryCap = capBlock,
        taskId = task)
      leaseFinishedSent = true
    finally:
      if running.lease.active:
        running.lease.release()
        leaseReleased = true
    let capNote = running.execution.memoryCapNote
    running.execution = executionFromCompletion(
      running.lease.id.value,
      completion,
      running.child.info.backend.name,
      leaseFinishedSent,
      leaseReleased)
    running.execution.noteMemoryCap(running.lease.memoryCap, capBlock,
      outcome, capNote)
    running.execution.expectedUncontendedMillis =
      running.lease.expectedUncontendedMillis
    running.completed = true
    running.active = false
    running.execution
  except CatchableError as err:
    raise newException(ReproRunQuotaError, err.msg)

proc cancelAndWait*(running: var ReproRunQuotaRunningProcess;
                    taskName = ""): ReproRunQuotaExecution =
  if running.completed:
    return running.execution
  if not running.active:
    raise newException(ReproRunQuotaError, "runquota process is not active")
  try:
    let completion = running.child.cancelAndWait()
    let outcome = finishOutcome(completion, running.child)
    let capBlock = running.memoryCap.finishBlock(completion)
    running.child.close()
    var leaseFinishedSent = false
    var leaseReleased = false
    let task = running.taskOf(taskName)
    try:
      running.lease.finish(
        outcome = outcome,
        peakMemoryBytes = completion.peakResidentMemoryBytes,
        processCount = completion.processCount,
        totals = completion.totals,
        cpuProfile = completion.cpuProfile,
        sizing = running.sizingOf(completion),
        memoryCap = capBlock,
        taskId = task)
      leaseFinishedSent = true
    finally:
      if running.lease.active:
        running.lease.release()
        leaseReleased = true
    let capNote = running.execution.memoryCapNote
    running.execution = executionFromCompletion(
      running.lease.id.value,
      completion,
      running.child.info.backend.name,
      leaseFinishedSent,
      leaseReleased)
    running.execution.noteMemoryCap(running.lease.memoryCap, capBlock,
      outcome, capNote)
    running.completed = true
    running.active = false
    running.execution
  except CatchableError as err:
    raise newException(ReproRunQuotaError, err.msg)

proc executionJson(execution: ReproRunQuotaExecution; runnerError = ""): JsonNode =
  %*{
    "runner_error": runnerError,
    "lease_id": execution.leaseId,
    "exit_code": execution.exitCode,
    "exited": execution.exited,
    "signaled": execution.signaled,
    "signal": execution.signal,
    "stdout": execution.stdout,
    "stderr": execution.stderr,
    "backend_name": execution.backendName,
    "runquota_socket": getEnv("RUNQUOTA_SOCKET", ""),
    "lease_finished_sent": execution.leaseFinishedSent,
    "lease_released": execution.leaseReleased,
    "memory_cap_exceeded": execution.memoryCapExceeded,
    "memory_cap_applied": execution.memoryCapBlock.present,
    "memory_cap_report": execution.memoryCapReport,
    "memory_cap_note": execution.memoryCapNote
  }

proc runRunQuotaHelper*(request: ReproResourceRequest;
                        command: ReproCommandSpec;
                        resultPath: string;
                        memoryCap = ReproMemoryCapPolicy()): int =
  ## The RunQuota helper (``repro internal runquota-helper``): runs
  ## ``command`` under a lease for ``request`` and writes the execution, a
  ## failure included, to ``resultPath`` as JSON. Exit 2 when there is no
  ## result path or no command; 0 otherwise. Its command line is parsed from
  ## repro's description (``repro_cli_support/runquota_helper_cli``).
  if resultPath.len == 0 or command.argv.len == 0:
    return 2
  try:
    writeFile(extendedPath(resultPath), $executionJson(runWithRunQuota(
      request, command, memoryCap)))
  except CatchableError as err:
    var failed = ReproRunQuotaExecution(
      exitCode: 1,
      exited: true,
      stderr: err.msg,
      backendName: "runquota-client")
    writeFile(extendedPath(resultPath), $executionJson(failed, err.msg))
  0
