## Ephemeral-State-Leases §4.5, "A sweep that does not finish counts against
## the reaper": the daemon's lease-reap sweep runs on a WORKER THREAD, so that
## a provider request that never returns cannot stop the daemon.
##
## § WHY THE SWEEP CANNOT RUN ON THE EVENT LOOP
##
## Provider requests carry no deadline (Low-Level-Provider-Protocol.md §2.6,
## "Timeouts"): a provider that hangs without dying is not detected by the
## protocol. A sweep that reaches such a provider waits forever. The daemon
## used to run its sweep inline in the event loop, between accepts, so the
## loop that would have started the next tick was the loop that was waiting:
## no tick came due, no verdict was written, `repro health` went on reading the
## last one (`ok`), and nothing else the loop serves — status, stop, renews,
## service converges — was answered either.
##
## So the loop only DECIDES when a tick is due, and this worker sweeps:
##
##   * a tick that finds the worker idle hands it one sweep and returns at
##     once; the worker records that sweep's verdict when it finishes, and the
##     loop collects what to log (`takeLeaseReapOutcome`);
##   * a tick that finds the worker still sweeping starts NO second sweep. It
##     records an unsuccessful tick naming the record and the request the
##     running sweep is waiting on and when it started
##     (`recordLeaseReapSweepStillRunning`), so a hung sweep reaches the
##     reaper health finding in `LeaseReapUnhealthyTickThreshold` ticks.
##
## § WHAT CROSSES BETWEEN THE TWO THREADS, AND HOW
##
## Under ORC reference counts are not atomic, so no `ref` or closure may be
## reachable from both threads at once. Everything that crosses does so as a
## value, under `LeaseReapWorkerObj.lock`:
##
##   * loop -> worker: the sweep's `now`, and a COPY of the loop thread's
##     attrs-marshaller registry. That registry (`extensionRegistry`) is a
##     THREADVAR, populated at module init on the daemon's main thread, so a
##     fresh thread has none and could reconstruct no in-process record. Its
##     entries are a string and two `{.nimcall.}` procs — plain function
##     pointers — so a copy shares nothing.
##   * worker -> loop: the finished sweep's `LeaseReapTickOutcome` (strings
##     and counts), moved out under the lock.
##   * what the running sweep is waiting on goes through the worker's
##     `LeaseReapProgressCell`, which has its own lock and holds only values.
##
## The rest of the sweep's state belongs to the worker alone while the daemon
## runs: the provider-session pool (`lease_registry`'s `leaseReapSessionPool`)
## and the reaper's typed-handler table (`repro_resources/reaper`), both of
## which hold reference-counted values and neither of which the loop touches.
## The service-instance registry, which the loop does use, is reached through
## a `ServiceInstanceRegistryGuard` (`instance_registry`). The artifact
## registry the loop writes is locked in `lease_registry`.
##
## § STOPPING WHILE A SWEEP HANGS
##
## A daemon asked to stop does not wait for a sweep that may never finish.
## `stopLeaseReapWorker` gives a running sweep a short grace to finish; if it
## does not, the worker is ABANDONED: the daemon returns without joining it,
## does not close the session pool it may be using, and detaches the instance
## registry it may still reach. The abandoned thread, if its request ever
## returns, finishes that sweep against the store — reaping what it can, as
## any sweep may, under the same per-record locks (§4.6) — and exits without
## starting another. A record it never reaches is left for the next daemon,
## which resumes it (§4.5 rule 5). In a `repro daemon serve` process this is
## brief: the process exits as soon as the daemon returns, which ends the
## thread and closes the provider sessions' pipes. The worker's shared-memory
## object is deliberately never freed once abandoned: the abandoned thread
## still uses it, and nothing can know when it stops.

import std/[locks, options, os, tables, times]
from repro_project_dsl import extensionRegistry, ExtensionMarshaler

import ./protocol                 # DaemonLeaseScope
import ./lease_registry
import ./instance_registry

const
  LeaseReapWorkerStopGraceMs* = 3_000
    ## How long a stopping daemon waits for a RUNNING sweep before it
    ## abandons the worker.
    ##
    ## A sweep that is making progress usually finishes within this: an idle
    ## sweep is a directory listing, and a reap is a handful of provider round
    ## trips. Waiting lets it finish cleanly — its verdict written, the pool
    ## closed by the daemon — rather than be cut off by the process exit.
    ## A sweep that is waiting on a request that will never return gains
    ## nothing from a longer wait, and a stop that takes much longer than this
    ## makes `repro daemon stop` and a dev self-restart look hung themselves,
    ## which is the very symptom §4.5 exists to remove. A sweep cut off here
    ## loses nothing durable: the store is the source of truth (§4.3) and the
    ## next daemon resumes every record left in it.

type
  AttrsMarshallerSnapshot = seq[tuple[typeId: string;
                                      marshaller: ExtensionMarshaler]]

  LeaseReapWorkerObj = object
    lock: Lock
    cond: Cond
      ## Signalled by the loop when it posts a sweep or asks the worker to
      ## stop.
    thread: Thread[LeaseReapWorker]
    scope: DaemonLeaseScope
    overrideRoot: string
      ## Written once by `startLeaseReapWorker` before the thread starts, and
      ## only read afterwards.
    guard: ServiceInstanceRegistryGuard
      ## Not owned: the daemon allocates and frees it (see `instance_registry`).
    progress: LeaseReapProgressCell
      ## What the running sweep is waiting on. `running` is set by the loop
      ## when it posts a sweep and cleared by the worker, under `lock`, in the
      ## same step that clears `busy` — so the loop never sees a busy worker
      ## with no progress to report.
    # loop -> worker, under `lock`
    requested: bool
    sweepNow: Time
    marshallers: AttrsMarshallerSnapshot
    stop: bool
    # worker -> loop, under `lock`
    busy: bool
      ## A sweep has been posted and has not finished. Set by the loop, cleared
      ## by the worker.
    hasOutcome: bool
    outcome: LeaseReapTickOutcome

  LeaseReapWorker* = ptr LeaseReapWorkerObj
    ## The daemon's lease-reap worker. Shared memory: see the module header for
    ## why it is never freed once abandoned.

proc snapshotAttrsMarshallers(): AttrsMarshallerSnapshot =
  ## A copy of THIS thread's attrs-marshaller registry; see the module header.
  result = @[]
  for typeId, marshaller in extensionRegistry:
    result.add((typeId: typeId, marshaller: marshaller))

proc installAttrsMarshallers(snapshot: AttrsMarshallerSnapshot) =
  ## Make the loop's marshallers this thread's too. Taken before every sweep
  ## rather than once, so a type the daemon thread registered after the worker
  ## started is reconstructable by the next sweep, exactly as it was when the
  ## sweep ran on that thread.
  for entry in snapshot:
    extensionRegistry[entry.typeId] = entry.marshaller

proc leaseReapWorkerMain(worker: LeaseReapWorker) {.thread.} =
  # `{.cast(gcsafe).}`: the sweep reads module globals (the provider driver
  # registry, the reaper's handler table, the session pool) that are not
  # `{.threadvar.}` precisely so a sweep can reach them from whichever thread
  # runs it. The module header says which thread owns which, and why none of
  # them is shared with the loop while this thread runs.
  {.cast(gcsafe).}:
    while true:
      var now: Time
      var marshallers: AttrsMarshallerSnapshot
      acquire(worker.lock)
      while not worker.requested and not worker.stop:
        wait(worker.cond, worker.lock)
      if worker.stop:
        # A sweep posted but not yet started is dropped: a stopping daemon
        # starts nothing new. The next daemon's first sweep covers it.
        worker.requested = false
        worker.busy = false
        endLeaseReapSweep(addr worker.progress)
        release(worker.lock)
        break
      worker.requested = false
      now = worker.sweepNow
      marshallers = move worker.marshallers
      release(worker.lock)

      installAttrsMarshallers(marshallers)
      # The real instance-reap handler, for this sweep only, installed and
      # restored ON THIS THREAD: the reaper's handler table is this thread's
      # while the daemon runs (`repro_resources/reaper`).
      var outcome: LeaseReapTickOutcome
      installServiceInstanceReapHandler(worker.guard)
      try:
        # Never raises; a whole-sweep failure comes back in the outcome.
        outcome = runAndRecordLeaseReapTick(worker.scope,
          overrideRoot = worker.overrideRoot, now = now,
          progress = addr worker.progress)
      finally:
        uninstallServiceInstanceReapHandler()

      withLock worker.lock:
        worker.outcome = move outcome
        worker.hasOutcome = true
        endLeaseReapSweep(addr worker.progress)
        worker.busy = false

proc startLeaseReapWorker*(scope: DaemonLeaseScope; overrideRoot: string;
                           guard: ServiceInstanceRegistryGuard):
    LeaseReapWorker =
  ## Start the worker that sweeps the `scope` store (`overrideRoot` as for
  ## `leaseStoreRootForScope`). It waits for `requestLeaseReapSweep`.
  result = createShared(LeaseReapWorkerObj)
  initLock(result.lock)
  initCond(result.cond)
  initLeaseReapProgressCell(result.progress)
  result.scope = scope
  result.overrideRoot = overrideRoot
  result.guard = guard
  createThread(result.thread, leaseReapWorkerMain, result)

proc requestLeaseReapSweep*(worker: LeaseReapWorker; now = getTime()):
    Option[LeaseReapTickOutcome] =
  ## A tick has come due. Hand the worker a sweep against `now`, or — when
  ## its previous sweep is still running — start none and record this tick as
  ## unsuccessful, naming what that sweep is waiting on (§4.5).
  ##
  ## Returns `none` when a sweep was started (its outcome arrives later,
  ## through `takeLeaseReapOutcome`) and the still-running tick's outcome, for
  ## the caller to log, when one was not. Never blocks on the sweep and never
  ## raises.
  var stillRunning = false
  var progress: LeaseReapSweepProgress
  withLock worker.lock:
    if worker.busy:
      stillRunning = true
      progress = leaseReapSweepProgress(addr worker.progress)
    else:
      worker.busy = true
      worker.requested = true
      worker.sweepNow = now
      worker.marshallers = snapshotAttrsMarshallers()
      beginLeaseReapSweep(addr worker.progress, now)
      signal(worker.cond)
  if not stillRunning:
    return none(LeaseReapTickOutcome)
  # Outside the worker's lock: this writes the verdict file, and the worker
  # must be able to finish (and take that lock) meanwhile.
  some(recordLeaseReapSweepStillRunning(progress, worker.scope,
    overrideRoot = worker.overrideRoot, now = now))

proc takeLeaseReapOutcome*(worker: LeaseReapWorker):
    Option[LeaseReapTickOutcome] =
  ## The outcome of the sweep that finished since the last call, if any — its
  ## verdict is already recorded; this is what to LOG, which stays on the
  ## loop's thread with the rest of the daemon's logging.
  withLock worker.lock:
    if worker.hasOutcome:
      worker.hasOutcome = false
      result = some(move worker.outcome)

proc stopLeaseReapWorker*(worker: LeaseReapWorker;
                          graceMs = LeaseReapWorkerStopGraceMs): bool =
  ## Stop the worker. Returns `true` when it was JOINED — it was idle, or its
  ## sweep finished within `graceMs` — and its memory released; `false` when a
  ## sweep was still running and the worker was ABANDONED (see the module
  ## header for what that leaves behind and why it is safe).
  ##
  ## A caller that gets `false` must not close the reap session pool and must
  ## detach the instance registry before that registry goes away; the daemon
  ## does both (`runUserDaemonForeground`).
  if worker == nil:
    return true
  withLock worker.lock:
    worker.stop = true
    signal(worker.cond)
  let deadline = epochTime() + float(max(0, graceMs)) / 1000.0
  var idle = false
  while true:
    withLock worker.lock:
      idle = not worker.busy
    if idle or epochTime() >= deadline:
      break
    sleep(10)
  if not idle:
    return false
  joinThread(worker.thread)
  # Every reference-counted field is released explicitly: the object lives in
  # shared memory, so nothing destroys its fields for us.
  worker.overrideRoot = ""
  worker.marshallers = @[]
  worker.outcome = LeaseReapTickOutcome()
  deinitLeaseReapProgressCell(worker.progress)
  deinitCond(worker.cond)
  deinitLock(worker.lock)
  freeShared(worker)
  true
