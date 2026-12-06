## Ephemeral-State-Leases §4.5, "A sweep that does not finish counts against
## the reaper": a lease-reaper sweep whose provider request never returns must
## neither stop the daemon nor leave `repro health` reading `ok`.
##
## Provider requests carry no deadline (Low-Level-Provider-Protocol §2.6,
## "Timeouts"), so one hung `observe` can hold a sweep forever. Before the
## fix the daemon ran that sweep INLINE in its event loop: the loop that would
## have started the next tick was the loop that was blocked, so no further
## tick came due, no verdict was written, `repro health` kept reading the last
## one, and the daemon stopped answering its control API altogether.
##
## Hermetic, in the shape of `t_l4_daemon_leases.nim`: a THROWAWAY daemon
## (its own socket, state dir and `--state-root` lease store, all under
## `$HOME`) runs the real `runUserDaemonForeground` on a spawned thread and is
## driven over the real IPC stack. The record's type is served by an
## in-process provider registered through the ordinary resource-provider
## registry, so the sweep reaches it exactly as it reaches a linked driver.
##
## WHY A STUB PROVIDER, and why that is not a mock of the thing under test.
## What is being tested is the daemon's handling of a provider request that
## does not return; the only way to have one on demand, deterministically and
## without a real out-of-tree provider that can be made to wedge, is a driver
## whose `observe` waits on a gate the test controls. Everything around it —
## the store, the record locks, the sweep, the verdict file, the daemon loop,
## its IPC endpoint — is the production code. The gate is RELEASED at the end
## of every case, so the hung request does return and the process exits
## cleanly; that release is also how the "the sweep's own outcome is recorded
## when it finishes" half is measured.
##
## Cases:
##   (a) a sweep hung in `observe`: each tick that finds it still running is
##       recorded UNSUCCESSFUL, naming the record, the `observe` request and
##       when the sweep started, so ten of them make the verdict the one the
##       `lease-reaper` health row reports as `fail`
##       (`leaseReapTickIsUnhealthy`, the single place that threshold is
##       applied). Meanwhile the daemon still answers its control API. Once
##       the gate is released the sweep finishes, reaps the record, and its own
##       outcome is recorded, resetting the counter.
##   (b) control: the same store and type with an `observe` that answers — the
##       verdict reads successful ticks and the record is reaped. Without it a
##       daemon that recorded EVERY tick as unsuccessful would pass (a).
##   (c) shutdown is not held hostage by a hung sweep: a daemon asked to stop
##       while its sweep is hung stops within a bound, and the abandoned
##       sweep, once its request returns, still finishes against the store.
##   (d) the cost of moving the sweep off the loop, closed: a `repro up` that
##       attaches to a shared service instance AFTER the sweep selected it
##       and BEFORE its handler runs renewed the lease, so the handler keeps
##       the instance instead of stopping it under the new consumer
##       (Shared-Development-Services §4.5). The converge is driven from the
##       transport's own "about to call the handler" announcement, which puts
##       it exactly in that gap, through the real `reapRecord`. POSIX only:
##       the instance is a real `sh` child, as in `t_l4_daemon_leases` (m).
##   (e) a dev self-restart while the sweep hangs stops (abandons) that sweep
##       BEFORE it launches its successor, so the successor's startup sweep
##       never runs on the store alongside it. Measured by the order of the
##       two lines the daemon logs. POSIX only: the successor is a real
##       forked image (a script that exits at once).

import std/[os, options, times, tables, locks, random, strutils, unittest]

import repro_core
import repro_daemon_core
import repro_daemon_core/instance_registry   # the guard, probe, materialiser
import repro_resources
import repro_resources/service_identity
import repro_resources/service_registry
import repro_project_dsl          # TypedExtensionBox / registerExtension

# ---------------------------------------------------------------------------
# A provider whose `observe` can be made to hang until the test releases it.
#
# PLAIN globals under a `Lock`, not threadvars: the daemon runs on a thread the
# test spawned, and its sweep on whichever thread the daemon chooses, while
# the test thread arms and releases the gate.
# ---------------------------------------------------------------------------

const HungTypeId = "hung.stub"

type
  HungAttrs = object
    value: string

var gateLock: Lock
initLock(gateLock)
var hangObserve: bool        ## arm: the next `observe` waits for `released`
var released: bool           ## release every waiting `observe`
var observeEntered: int      ## how many `observe` calls reached the gate
var world: Table[string, string]   ## resourceId -> realized value

proc hungIdentity(inst: ResourceInstance): string =
  "hung:" & inst.address

proc hungDigest(inst: ResourceInstance): Digest256 =
  let a = TypedExtensionBox[HungAttrs](inst.attrs).val
  digestString(inst.typeId & "\x00" & inst.address & "\x00" & a.value)

proc hungObserve(inst: ResourceInstance;
                 recorded: Option[ResourceBinding]): ObservedState {.gcsafe.} =
  {.cast(gcsafe).}:
    var wait = false
    withLock gateLock:
      wait = hangObserve and not released
      if hangObserve:
        inc observeEntered
    # The hang itself. A poll rather than a condition variable, so that the
    # release cannot be lost to a wakeup that races the wait: the flag is the
    # whole protocol.
    while wait:
      sleep(10)
      withLock gateLock:
        wait = not released
    withLock gateLock:
      let id = hungIdentity(inst)
      if world.hasKey(id):
        result.present = true
        result.digest = digestString(
          inst.typeId & "\x00" & inst.address & "\x00" & world[id])
      else:
        result.present = false

proc hungApply(inst: ResourceInstance; action: ResourceActionKind;
               observed: ObservedState): ResourceBinding {.gcsafe.} =
  {.cast(gcsafe).}:
    withLock gateLock:
      let id = hungIdentity(inst)
      case action
      of rakDestroy:
        world.del(id)
        result = ResourceBinding(address: inst.address, typeId: inst.typeId,
          resourceId: id, present: false)
      else:
        world[id] = TypedExtensionBox[HungAttrs](inst.attrs).val.value
        result = ResourceBinding(address: inst.address, typeId: inst.typeId,
          resourceId: id, postWriteDigest: hungDigest(inst), present: true)

proc registerHungProvider() =
  ## The driver registry is a plain global; the attrs marshaller registry is a
  ## THREADVAR, so this is called on every thread that reconstructs a record
  ## of this type by itself: the test thread (to materialize it) and the
  ## daemon's thread (which is where a production daemon registers its linked
  ## types, at module init).
  registerResourceProvider(ResourceProviderDef(
    typeId: HungTypeId,
    determinism: rdVolatile,
    driver: ResourceProviderDriver(
      identity: hungIdentity,
      digest: hungDigest,
      observe: hungObserve,
      apply: hungApply)))
  registerExtension[HungAttrs](HungTypeId)

proc armGate() =
  withLock gateLock:
    hangObserve = true
    released = false
    observeEntered = 0

proc releaseGate() =
  withLock gateLock:
    released = true

proc observeWasEntered(): bool =
  withLock gateLock:
    result = observeEntered > 0

proc worldHas(address: string): bool =
  withLock gateLock:
    result = world.hasKey("hung:" & address)

proc materializeExpired(store: StateStore; address: string) =
  ## A real, reconstructable record whose lease lapsed an hour ago, so the
  ## daemon's FIRST sweep selects it. Materialized with the gate disarmed:
  ## only the reaper's `observe` is meant to hang.
  let past = getTime() - initDuration(hours = 1)
  resetDesiredResources()
  discard resource(HungTypeId, address, HungAttrs(value: "up"))
  discard resource(HungTypeId, address & "-consumer", HungAttrs(value: "probe"),
    consumes = @[leased(address, "smoke", delayed(initDuration(minutes = 1)))])
  discard reconcileResources(collectedResources(), store = some(store),
    now = past)

# ---------------------------------------------------------------------------
# Throwaway daemon (the real `runUserDaemonForeground`, on a thread).
# ---------------------------------------------------------------------------

type DaemonArgs = tuple[config: UserDaemonConfig]

proc runThrowawayDaemon(args: DaemonArgs) {.thread.} =
  {.cast(gcsafe).}:
    registerHungProvider()
    discard runUserDaemonForeground(args.config)

proc scratchRoot(sub: string): string =
  getHomeDir() / ".cache" /
    ("repro-hung-sweep-" & $getCurrentProcessId() & "-" & $rand(999_999) &
     "-" & sub)

proc throwawayConfig(root, stateRoot: string): UserDaemonConfig =
  result = defaultUserDaemonConfig()
  result.endpoint = root / "daemon.sock"
  result.stateDir = root / "state"
  result.logPath = root / "state" / "logs" / "daemon.log"
  result.leaseStoreRoot = stateRoot

proc daemonAnswers(endpoint: string; timeoutMs: int): bool =
  ## Does the daemon answer a `status` request over its IPC endpoint within
  ## `timeoutMs`? A daemon whose loop is blocked still has a bound listener,
  ## so the connection is accepted by the kernel and then never served; the
  ## client's handshake bound turns that into `running == false`.
  try:
    discard waitForUserDaemonStatus(endpoint, timeoutMs)
    true
  except CatchableError:
    false

proc waitForVerdict(stateRoot: string; timeoutS: float;
                    done: proc (h: LeaseReapTickHealth): bool):
    Option[LeaseReapTickHealth] =
  let deadline = epochTime() + timeoutS
  result = readLeaseReapTickHealth(dlsUser, stateRoot)
  while epochTime() < deadline and (result.isNone or not done(result.get)):
    sleep(50)
    result = readLeaseReapTickHealth(dlsUser, stateRoot)

proc waitUntil(timeoutS: float; cond: proc (): bool): bool =
  let deadline = epochTime() + timeoutS
  while epochTime() < deadline:
    if cond():
      return true
    sleep(25)
  cond()

# Bounds. Generous on purpose: the host this runs on is shared and slow, and
# every wait below polls for its condition rather than sleeping for the bound,
# so a healthy run finishes in a fraction of it.
const
  ReapIntervalMs = 100
    ## Short enough that twelve intervals take about a second.
  VerdictTimeoutS = 60.0
  ShutdownBoundS = 30.0
    ## How long a daemon asked to stop with a hung sweep may take to return.
    ## Its own grace for the sweep is a few seconds; the rest is slack for the
    ## host.

suite "Ephemeral-State-Leases §4.5: a sweep that does not finish counts against the reaper":

  setup:
    withLock gateLock:
      world = initTable[string, string]()
      hangObserve = false
      released = false
      observeEntered = 0
    registerHungProvider()
    randomize()

  test "(a) a hung observe makes every overlapping tick unsuccessful, and the daemon keeps serving":
    let root = scratchRoot("hung")
    let stateRoot = root / "lease-state"
    removeDir(root)
    let store = openStateStore(stateRoot)
    materializeExpired(store, "hung-state")
    check hasStateRecord(store, "hung-state")
    check worldHas("hung-state")
    check readLeaseReapTickHealth(dlsUser, stateRoot).isNone

    armGate()
    putEnv("REPRO_DAEMON_LEASE_REAP_INTERVAL_MS", $ReapIntervalMs)
    let config = throwawayConfig(root, stateRoot)
    var thread: Thread[DaemonArgs]
    createThread(thread, runThrowawayDaemon, (config: config,))
    defer:
      # Whatever happened above, let the hung request return, so the sweep
      # finishes and the daemon (fixed or not) can be stopped and joined.
      releaseGate()
      try: requestUserDaemonShutdown(config.endpoint) except CatchableError: discard
      joinThread(thread)
      removeDir(root)

    # The daemon's first sweep reaches the record and hangs in `observe`.
    check waitUntil(VerdictTimeoutS, observeWasEntered)

    # Twelve-plus intervals: wait for the verdict to cross the threshold the
    # health row gates on rather than for a fixed time.
    let health = waitForVerdict(stateRoot, VerdictTimeoutS,
      proc (h: LeaseReapTickHealth): bool = leaseReapTickIsUnhealthy(h))
    check health.isSome
    if health.isSome:
      let h = health.get
      check h.consecutiveUnsuccessful >= LeaseReapUnhealthyTickThreshold
      # The same decision the `lease-reaper` row of `repro health` makes to
      # report `fail` (`repro_cli_support`, `leaseReaperCheck`).
      check leaseReapTickIsUnhealthy(h)
      check h.lastTickUnix > 0
      # No sweep has ever completed against this store: the one sweep that
      # started is still running.
      check h.lastSuccessUnix == 0
      # The finding names the record, the request the sweep is waiting on,
      # and when that sweep started.
      check h.stuck.len == 1
      if h.stuck.len == 1:
        let line = h.stuck[0]
        checkpoint("stuck finding: " & line)
        check line.contains("address=hung-state")
        check line.contains("typeId=" & HungTypeId)
        check line.contains("`observe`")
        check line.contains("started ")
      # Nothing was reaped: the record is still there to be resumed.
      check hasStateRecord(store, "hung-state")

    # The daemon still serves its control API while the sweep hangs.
    check daemonAnswers(config.endpoint, 15_000)

    # Release the request. The sweep finishes, reaps the record, and records
    # its OWN outcome — a success, which resets the counter.
    releaseGate()
    check waitUntil(VerdictTimeoutS,
      proc (): bool = not hasStateRecord(store, "hung-state"))
    check not worldHas("hung-state")
    let after = waitForVerdict(stateRoot, VerdictTimeoutS,
      proc (h: LeaseReapTickHealth): bool = h.consecutiveUnsuccessful == 0)
    check after.isSome
    if after.isSome:
      check after.get.consecutiveUnsuccessful == 0
      check after.get.lastSuccessUnix > 0
      check not leaseReapTickIsUnhealthy(after.get)

  test "(b) control: an observe that answers is reaped and recorded successful":
    let root = scratchRoot("answers")
    let stateRoot = root / "lease-state"
    removeDir(root)
    let store = openStateStore(stateRoot)
    materializeExpired(store, "hung-state")
    check hasStateRecord(store, "hung-state")

    # The gate is NOT armed: `observe` answers at once.
    putEnv("REPRO_DAEMON_LEASE_REAP_INTERVAL_MS", $ReapIntervalMs)
    let config = throwawayConfig(root, stateRoot)
    var thread: Thread[DaemonArgs]
    createThread(thread, runThrowawayDaemon, (config: config,))
    defer:
      try: requestUserDaemonShutdown(config.endpoint) except CatchableError: discard
      joinThread(thread)
      removeDir(root)

    check daemonAnswers(config.endpoint, 15_000)
    check waitUntil(VerdictTimeoutS,
      proc (): bool = not hasStateRecord(store, "hung-state"))
    check not worldHas("hung-state")
    let health = waitForVerdict(stateRoot, VerdictTimeoutS,
      proc (h: LeaseReapTickHealth): bool = h.lastSuccessUnix > 0)
    check health.isSome
    if health.isSome:
      check health.get.consecutiveUnsuccessful == 0
      check health.get.lastSuccessUnix > 0
      check health.get.stuck.len == 0
      check not leaseReapTickIsUnhealthy(health.get)

  test "(c) a daemon asked to stop while its sweep hangs stops within a bound":
    let root = scratchRoot("shutdown")
    let stateRoot = root / "lease-state"
    removeDir(root)
    let store = openStateStore(stateRoot)
    materializeExpired(store, "hung-state")

    armGate()
    putEnv("REPRO_DAEMON_LEASE_REAP_INTERVAL_MS", $ReapIntervalMs)
    let config = throwawayConfig(root, stateRoot)
    var thread: Thread[DaemonArgs]
    createThread(thread, runThrowawayDaemon, (config: config,))
    var joined = false
    defer:
      releaseGate()
      if not joined:
        try: requestUserDaemonShutdown(config.endpoint) except CatchableError: discard
        joinThread(thread)
      removeDir(root)

    check waitUntil(VerdictTimeoutS, observeWasEntered)

    # Ask it to stop while `observe` is still hung. The request is served (the
    # loop is not blocked), and the daemon returns without waiting for a sweep
    # that may never finish.
    let stopStarted = epochTime()
    try: requestUserDaemonShutdown(config.endpoint) except CatchableError: discard
    let stopped = waitUntil(ShutdownBoundS, proc (): bool = not running(thread))
    check stopped
    checkpoint("daemon stopped after " & $(epochTime() - stopStarted) & " s")
    # Still hung: stopping did not wait for the request, and did not answer it.
    check hasStateRecord(store, "hung-state")
    if stopped:
      joinThread(thread)
      joined = true

    # The abandoned sweep is not killed in-process; once its request returns
    # it finishes against the store like any other, so the record a successor
    # would otherwise resume is reaped here.
    releaseGate()
    check waitUntil(VerdictTimeoutS,
      proc (): bool = not hasStateRecord(store, "hung-state"))
    # And it records its own outcome, as every finished sweep does. Waiting
    # for it is also what keeps the abandoned thread from writing the verdict
    # into the directory the cleanup above removes.
    let after = waitForVerdict(stateRoot, VerdictTimeoutS,
      proc (h: LeaseReapTickHealth): bool = h.lastSuccessUnix > 0)
    check after.isSome
    if after.isSome:
      check after.get.consecutiveUnsuccessful == 0

  when defined(posix):
    test "(d) an instance renewed between the sweep's selection and its handler is kept":
      let root = scratchRoot("instance-renewed")
      let stateRoot = root / "lease-state"
      removeDir(root)
      createDir(stateRoot)
      defer: removeDir(root)

      let key = serviceInstanceKey(
        DslServiceDef(packageName: "hungSweepPkg", serviceName: "zitadel",
          identity: ServiceIdentityDef(kind: sikStable,
            stableId: "com.example.hung-sweep.renewed"),
          scope: sscWorkspace),
        ServiceScopeContext(projectRoot: root, workspaceRoot: root,
          workspaceId: "hung-sweep-renewed", user: "tester"),
        [], "dev")
      let address = serviceInstanceAddress(key)
      let snapshot = ServiceInterfaceSnapshot(serviceName: "zitadel",
        packageName: "hungSweepPkg", projectName: "p", activityName: "sso",
        handleType: "H", compatibilityMajor: 1, fingerprint: "f",
        projectFingerprint: "pf", members: @[])
      let probe = serviceInstanceLivenessProbe()

      var registry = openServiceInstanceRegistry(stateRoot, probe)
      let registryPtr = addr registry
      let guard = newServiceInstanceRegistryGuard(registryPtr)
      defer:
        detachServiceInstanceRegistry(guard)
        freeServiceInstanceRegistryGuard(guard)

      let started = materialiseServiceInstanceProcess(
        @["sh", "-c", "while :; do sleep 1; done"], root,
        serviceInstanceOutputLogPath(stateRoot, key))
      doAssert not started.exitedEarly,
        "fixture instance died during its start grace window: " &
        describeEarlyServiceInstanceExit(started, address)
      let process = started.process
      defer: discard stopServiceInstanceProcess(process, graceMs = 1500)
      # One dated holder whose lease lapsed an hour ago: due.
      discard recordMaterialisedInstance(registry, key, snapshot, process,
        "holder:first", delayed(initDuration(minutes = 1)),
        getTime() - initDuration(hours = 1))
      let store = openStateStore(stateRoot)
      let selected = readStateRecord(store, address)
      check isReapable(selected, getTime())

      installServiceInstanceReapHandler(guard)
      defer: uninstallServiceInstanceReapHandler()

      # The converge lands in the gap: after `reapRecord` re-read the record
      # under its lock and found it due, before the handler runs. It goes
      # through the guard, as the daemon's converge handler does.
      var transport = inProcessTransport()
      var convergedInGap = false
      var attached = false
      transport.onRequest = proc (address, typeId: string;
                                  request: ReapRequestKind) =
        if request == rrqHandler and not convergedInGap:
          convergedInGap = true
          withServiceInstanceRegistry(guard):
            let decision = convergeServiceInstance(registryPtr[], key,
              snapshot, "holder:second",
              freshLiftGeneration(artifactPath = "<constructed in-process>",
                ownerPackage = "hungSweepPkg", ownerProject = "p",
                identity = "same-generation-by-construction"),
              delayed(initDuration(minutes = 1)), getTime())
            attached = decision.outcome in
              {scoAttachSilently, scoAttachWithWarning}

      let attempt = reapRecord(store, transport, selected, now = getTime())
      check convergedInGap
      check attached
      check attempt.kind == raKept
      check hasStateRecord(store, address)
      check probe(process.processIdentity) != silDead

      # Control: once the renewed lease lapses too, the same handler does
      # stop the instance and the record goes. Without this, a handler that
      # kept EVERY instance would pass the half above.
      let later = getTime() + initDuration(minutes = 5)
      let current = readStateRecord(store, address)
      check isReapable(current, later)
      let reaped = reapRecord(store, inProcessTransport(), current,
        now = later)
      check reaped.kind == raReaped
      check not hasStateRecord(store, address)
      let deadline = epochTime() + 10.0
      while epochTime() < deadline and
          probe(process.processIdentity) != silDead:
        sleep(50)
      check probe(process.processIdentity) == silDead

  when defined(posix):
    test "(e) a dev self-restart abandons a hung sweep before launching its successor":
      let root = scratchRoot("dev-restart")
      let stateRoot = root / "lease-state"
      removeDir(root)
      createDir(root)
      let store = openStateStore(stateRoot)
      materializeExpired(store, "hung-state")

      # The "source image" the dev daemon watches. Its successor is this
      # script, which exits at once: the case is about what THIS daemon does
      # before launching it, not about the successor.
      let sourceExe = root / "repro-daemon-source"
      writeFile(sourceExe, "#!/bin/sh\nexit 0\n")
      setFilePermissions(sourceExe, {fpUserRead, fpUserWrite, fpUserExec})

      armGate()
      putEnv("REPRO_DAEMON_LEASE_REAP_INTERVAL_MS", $ReapIntervalMs)
      putEnv("REPRO_DAEMON_DEV_RESTART_POLL_MS", "50")
      putEnv("REPRO_DAEMON_DEV_RESTART_STABLE_MS", "50")
      var config = throwawayConfig(root, stateRoot)
      config.devMode = true
      config.sourceExe = sourceExe
      var thread: Thread[DaemonArgs]
      createThread(thread, runThrowawayDaemon, (config: config,))
      var joined = false
      defer:
        releaseGate()
        if not joined:
          try: requestUserDaemonShutdown(config.endpoint) except CatchableError: discard
          joinThread(thread)
        delEnv("REPRO_DAEMON_DEV_RESTART_POLL_MS")
        delEnv("REPRO_DAEMON_DEV_RESTART_STABLE_MS")
        removeDir(root)

      check waitUntil(VerdictTimeoutS, observeWasEntered)

      # A new source image: the daemon restarts itself while `observe` hangs.
      writeFile(sourceExe, "#!/bin/sh\n# rebuilt\nexit 0\n")
      let restarted = waitUntil(ShutdownBoundS,
        proc (): bool = not running(thread))
      check restarted
      if restarted:
        joinThread(thread)
        joined = true

      let log = readFile(config.logPath)
      let abandonedAt = log.find("lease reap sweep still running at shutdown")
      let launchedAt = log.find("dev restart launching")
      checkpoint("daemon log:\n" & log)
      check launchedAt >= 0
      check abandonedAt >= 0
      check abandonedAt < launchedAt

      # As in (c): the abandoned sweep finishes once released and records its
      # own outcome before the cleanup removes the store.
      releaseGate()
      check waitUntil(VerdictTimeoutS,
        proc (): bool = not hasStateRecord(store, "hung-state"))
      discard waitForVerdict(stateRoot, VerdictTimeoutS,
        proc (h: LeaseReapTickHealth): bool = h.lastSuccessUnix > 0)
