# Reprobuild ↔ Runquota integration: denial policy

## Audience

This document describes how reprobuild reacts when the runquota daemon (or
inline gate) refuses to grant a resource lease for an action's process
launch. It is the authoritative reference for what reprobuild *should* do
on denial; the implementation in `libs/repro_runquota/` and
`libs/repro_build_engine/` must match it.

## Background

Every action that reprobuild launches under runquota is preceded by a
lease *offer* to the runquota authority:

* The client (`repro_runquota.offerCandidates` or `waitForQueuedGrant`)
  describes the resources the action expects to use (CPU millicores,
  resident memory, IO slots, named-pool units).
* The authority either grants the lease immediately, places the lease in
  its queue (to be granted later when other leases release), or **denies**
  the lease outright.

A denial means the daemon decided the lease cannot be admitted at all.
The denial message names the budget that was exceeded — for example:

```
runquota denied lease: lease request exceeds machine memory budget: local
runquota denied lease: lease request exceeds shared CPU budget: local
runquota denied lease: lease request exceeds named-pool budget: cargo-network
```

The daemon is host-wide, so its budget is the host's: `runquotad` reads
`C:\ProgramData\runquota\runquotad.toml` / `/etc/runquota/runquotad.toml`,
and with no `memory_bytes` there its budget is 75% of physical memory; with no
`cpu_milli`, one core (`1000` milli-CPU) per logical processor. Change it with
`runquota config set machine.memory_bytes 96GiB` (or `machine.cpu_milli`,
`pools.NAME`), which also reloads a running daemon.

**A daemon reprobuild starts behaves exactly as that configuration says.**
When reprobuild starts `runquotad` automatically it passes no CPU, memory or
pool flag (`autoRunQuotaBudgetArgs`), so it arrives at the same budget as the
installed service and nothing is pinned against `runquota config set`. Until
2026-09-30 it passed a flat 16 GiB; until 2026-10-01 it also passed
`--cpu-milli` = the build's own parallelism × 1000 and `--pool` flags. The
engine's parallelism (`REPROBUILD_MAX_PARALLELISM`) still bounds how many
actions the engine runs; it is no longer the host's lease budget.

**Named pools are declared, not passed as flags.** Each build tells the
daemon which named pools its graph uses (the convention `compile` / `fetch`
and every recipe `buildPool`) on its own session, before its first lease
(`runQuotaPoolDeclaration`, `declareRunQuotaPools`). That reaches a daemon
reprobuild did not start too. The host file overrides a declared capacity,
and a declaration leaves with its session. A `runquotad` too old to accept
declarations is warned about once per process, naming the pools; its leases
in pools it does not size are then refused as described below.

**An action wider than its pool is refused by name.** An action that asks for
more `poolUnits` than its pool holds could never start, so the build is refused,
with or without RunQuota. For an action the recipe declares, this happens before
anything runs; for one that a `create-action` record adds, when the record is
read. The message names the action, the pool, the units and the capacity. A pool
that the graph uses but does not declare holds one unit for each action the
build runs at once (`REPROBUILD_MAX_PARALLELISM`, or the width of a jobserver
the build joins), so there the answer can differ between two builds; the message
says so. Declare the pool to get the same answer everywhere.

`REPROBUILD_RUNQUOTA_MEMORY_BYTES` remains the one per-invocation override. It
is passed as `--memory-bytes` to a daemon reprobuild spawns, and reprobuild
warns every time that it overrides the host file (or the 75% default), how far
that daemon reaches (Windows: every workspace on the host until `runquotad`
stops; POSIX: every invocation of the user until it idles out), and that `runquota config set machine.memory_bytes` will not change it
because the key is pinned. It passes nothing when the value equals the file's.
When a daemon is already running the variable cannot apply, and reprobuild
says so, naming the budget in force, unless the two agree. The setting is
forwarded into daemon-hosted and nested builds so they use the same capacity.
A flag given to `runquotad` pins its key: it overrides the host file and
the built-in default, and a reload applies it again. That is why the
auto-spawn passes no budget flag, and why this variable, which somebody sets
on purpose for one daemon, is the one exception.

On an unprovisioned POSIX host (no `runquotad` service running), reprobuild
uses **one shared daemon per user**. The first invocation that needs RunQuota
starts it on the user's well-known socket, `runquotad.sock` in
`/run/user/<uid>/runquota` on Linux when that directory exists and belongs to
the user, otherwise in `/tmp/runquota-<uid>`. Every later invocation of that
user, concurrent ones included, adopts the same daemon, so it sees all of
that user's builds at once. Set `RUNQUOTA_USER_ENDPOINT_DIR` to an absolute
directory to use a separate one (tests do this to stay isolated).

- **It outlives the invocation that started it** and stops by itself after a
  period with no client connection: `REPROBUILD_RUNQUOTA_IDLE_EXIT_SECONDS`,
  default 600, a positive whole number of seconds (anything else is an error
  before anything is started). The period is fixed when the daemon starts;
  an adopted daemon keeps its own. A running build holds a connection, so it
  is never stopped under one.
- **The endpoint is published.** reprobuild exports `RUNQUOTA_SOCKET` and
  `RUNQUOTA_ENDPOINT_SCOPE=private` and keeps them, so every command it runs
  — including the command `repro exec` runs — reaches the same daemon, with
  `runquota status`, `runquota config reload` and the rest of the CLI. A
  nested `repro` that inherits them starts the daemon again if it has idled
  out meanwhile; another client can start one with `runquota daemon start
  --socket "$RUNQUOTA_SOCKET" --idle-exit-after N`.
- **The directory is owner-only.** It is created with mode `0700`; one owned
  by the user with another mode is repaired, and one owned by anybody else is
  refused with an error naming it (remove it, or set
  `RUNQUOTA_USER_ENDPOINT_DIR`).
- **Two lock files sit beside the socket.** `runquotad.sock.lock` is held by
  the live daemon for its whole life, so a daemon killed with SIGKILL is
  recognised as gone although its socket is left behind; that socket is then
  removed and a new daemon started. `runquotad.sock.start` serialises
  concurrent invocations, so two of them never start two daemons.
- **It is detached from the invocation.** It runs in a session of its own,
  in `/`, with standard input from `/dev/null` and its output appended to
  `runquotad.log` in the same directory, and it inherits none of the
  invocation's descriptors above 2, so a caller reading reprobuild's output
  reaches end of file when reprobuild exits although the daemon lives on. If
  it exits before it listens, the error shows the end of that log.
- **A daemon from another reprobuild install makes way**, as on Windows: an
  idle one is asked to exit and this install's is started instead; a busy one
  serves on until its clients are gone.

The Nix package defaults `RUNQUOTAD_BIN` and `RUNQUOTA_BIN` to its pinned
runtime dependency, which supports `--idle-exit-after`; explicit environment
values override these defaults. A provisioned host's existing service and
Windows' shared daemon keep their own lifetimes.

The shared daemon stays a child of the invocation that started it until that
invocation exits, and reprobuild reaps it without blocking. A caller that
inherits `SIGCHLD` as ignored (or with `SA_NOCLDWAIT`) still gets a working
daemon; only the exit status of one that dies before it listens is lost, and
the error says its state could not be observed instead of naming a status.

Denials happen for one of two distinct reasons:

1. **Hard denial** — the request exceeds the *machine's static capacity*
   (e.g. asks for 32 GiB on a 16 GiB host). No amount of waiting will let
   the request through with the current daemon configuration. The
   operator must either grow the machine's budget (`runquota config
   set`), shrink the request, or size the named pool (`runquota config set
   pools.NAME N`, or the build's own pool declaration).

2. **Soft / transient denial** — the request would exceed a budget that
   is currently saturated by other live leases. Once a competing lease
   releases its share, the same request would be admitted. (Today the
   daemon delivers most transient pressure as a *queued* decision rather
   than a denial; future daemons may introduce additional shapes of
   transient denial.)

From the client's perspective the two are not always distinguishable —
denial diagnostics describe the budget but not the future. Reprobuild
must therefore treat every denial uniformly.

## Policy

**Reprobuild MUST treat every runquota denial as a request to delay,
not as a build-stopping error.** The build does not fail because of a
denied lease.

Concretely:

1. On denial, reprobuild logs a clearly-attributed diagnostic (the
   daemon's denial message, the candidate's `commandStatsId`, and the
   attempt counter).

2. Reprobuild waits before re-attempting the same offer. The wait grows
   on successive denials of the same candidate (exponential backoff,
   bounded to a reasonable cap such as a few seconds) so that hot loops
   neither overload the daemon nor waste CPU.

3. Reprobuild re-offers the lease until the denial deadline expires. The
   deadline defaults to 30 seconds and can be changed with
   `REPRO_RUNQUOTA_DENIAL_TIMEOUT` (milliseconds). The scheduler treats a
   still-denied candidate the same way it treats a queued candidate: the action stays
   in the runnable set, the pool reservation remains held, and other
   independent actions continue to make progress.

4. Reprobuild MUST NOT silently down-scale the lease request. The
   request shape is part of the recipe's resource declaration; lying
   about it would corrupt the daemon's accounting and surface as a
   silent over-commit. If the operator wants reduced requests they
   express that in the recipe.

5. Reprobuild MUST NOT bypass runquota and launch unqualified
   processes after a denial. The lease authority is the source of truth
   for admission; bypassing it would race against the leases the daemon
   has already granted to other clients and break shared-pool fairness.

6. When a lease is still denied at the deadline, reprobuild surfaces
   that as a static-capacity deadlock — distinct from a failed command —
   so operators can recognise "the daemon's machine capacity is too
   small for this build" as a configuration problem rather than a code
   problem. The deadlock fails the action it stopped without starting it:
   its `reason` is `runquota static-capacity deadlock`
   (`RunQuotaStaticCapacityDeadlockReason`) and its stderr is the deadlock
   diagnostic, which names the budget and the remedies. Its dependents are
   blocked, independent actions go on, and the build ends failed. It is
   reported like any other failed build: the failed action is printed, the
   failure report is written, and `--write-report` writes the full report.
   The engine does not raise it out of `runBuild`: a raise would replace
   the build's result, and with it every report the CLI writes from that
   result.

The implementation MUST NOT exit with an ordinary `ReproRunQuotaError` on a
denial. Once the bounded denial deadline expires the client library raises
the distinct `ReproRunQuotaDeadlockError`; protocol-level failures continue
to use `ReproRunQuotaError`. The build engine catches the deadlock and turns
it into the failed action described in point 6.

## Examples

### Helper-process mode (`runWithRunQuota`)

The synchronous path used by the runquota CLI helper acquires its lease
via `waitForQueuedGrant`. On denial it logs the diagnostic, sleeps for
the current backoff, and re-offers the candidate. The helper's caller
sees the same `ReproRunQuotaExecution` shape whether the lease was
granted on the first try or the fortieth.

### Inline batch path (`offerWithRunQuotaBatch`)

The build engine's inline launcher submits up to N candidates per round
trip. Granted candidates spawn their child immediately; queued
candidates carry a lease handle for `pollRunQuotaGrants`; **denied
candidates surface as a `rqokDeferred` offer**. The engine reinserts the
deferred action onto the ready queue with a backoff-stamped deadline so
the next scheduler tick re-offers it.

A denied candidate must never be turned into an `asFailed` ActionResult
solely because of the denial.

**A batch that fails part-way gives back everything it accepted.** The
batch owns every decision the daemon returned until it hands the whole
result to the scheduler. If anything fails before then -- a launch the
parent cannot perform, a missing decision, a static-capacity deadlock on
a re-offered denial -- it rolls back before raising: queued leases are
cancelled, leases granted to candidates it had not started yet are
released, and every child it already launched is cancelled and reaped
through its own process handle, which finishes and releases its lease.
Each step is attempted even when an earlier one fails. The raised error
keeps the initiating failure's text and kind (a deadlock stays a
`ReproRunQuotaDeadlockError`), then says what was rolled back, and names
the lease ids and child pids of anything it could not resolve. The
scheduler marks the staged actions failed with that text (for a deadlock,
with the deadlock reason of point 6), and the
session close at the end of the build succeeds instead of being refused
with `session still owns leases`.

The engine's teardown follows the same rule. Each per-action cleanup and
the session close is guarded on its own; when the build is already
unwinding, the exception that started it stays the one raised and the
teardown failures are appended to its message. A close the daemon
refuses is never swallowed: with nothing else in flight it is the
build's failure, exactly as the daemon worded it.
`tests/integration/t_batched_launch_partial_failure_keeps_ownership.nim`
pins both halves against a real `runquotad`.

### Static capacity exceeded forever

If the request statically exceeds the daemon's machine budget (for example a
build that asks for 32 GiB on a 16 GiB host), reprobuild retries with visible
backoff until the denial deadline expires, then fails the action with a
distinct `static-capacity deadlock` (point 6). The fix is to grow the daemon's configured budget,
lower the recipe's request, or run the build on a larger host. Reprobuild does
not autonomously down-scale or bypass the caller's resource declaration.

## Diagnostics & observability

Every denial-and-retry cycle MUST emit at least the following on the
build's diagnostic stream:

* `runquota.denied` event with: candidate ID, command stats ID, daemon
  diagnostic text, current backoff (ms), attempt counter.
* When the backoff caps out, the diagnostic is escalated (e.g. flagged
  as a warning instead of an info-level event) so operators see the
  "stuck" state without grep'ing.
* The first successful grant after one or more denials emits a single
  `runquota.granted-after-retry` event with the total attempt count so
  post-hoc analysis can spot pressure hotspots.

## Memory caps on actions

RunQuota grants each host lease a memory cap: a factor (2 by default) times
the largest peak a successful run of the same command id reached, a size
declared with `runquota expect-growth`, or, while no successful run is
recorded, the memory that was free when the lease was granted. Reprobuild
applies it to each action it launches under a lease, as `runquota run` does
for its command. It is on (`kill`) by default on Linux and macOS and off
by default on Windows. The host file's `[enforcement] memoryCap` (`"off"`,
`"advisory"` or `"kill"`) chooses otherwise, and `RUNQUOTA_MEMORY_CAP`
overrides both for one build: a mode or a size, `off` to lift the cap
(each action still measured), or `none` to run with no cap at all. On
Linux the cap applies only where RunQuota has a cgroup root (below).

When the host file does not choose a mode, the default is narrowed for
each build, never widened. The cap needs RunQuota's placement on Linux,
which is on by default there wherever the host can place trees under
`runquota.slice`; so the default cap is enforced on such a host. Where
placement is off (the host file's `[enforcement] cgroups = "off"`,
`RUNQUOTA_CGROUP_ROOT=off`, or a host that cannot place, which a default
placement quietly accepts) the cap is off too, and the build header says
why; where the host file or `RUNQUOTA_CGROUP_ROOT` asks for placement that
has no usable root, the cap stays on and the header says it is not
enforced. On Linux below a systemd unit whose policy
could stop the whole unit after one action's cap kill (no `Delegate=yes`,
or `OOMPolicy=stop` or `kill`, or a policy that cannot be read), it is
`advisory`: measured and reported, never killed. RunQuota asks systemd
about this at most every ten minutes and keeps the answer in between.
Each action has a command id of its own, so the rule that makes
`runquota run` advisory for a command id derived from the program name
does not apply to Reprobuild's actions.

**Actions whose peak depends on state outside the command** get no cap
from their history. cargo is the case: its target directory decides whether
a run compiles every crate or finds them all fresh, so an up-to-date run
peaks at about 25 MiB and the next run that compiles at well over 1 GiB,
with the same command line. A cap learned from the fresh runs would kill
the next compile. Such an action asks RunQuota for the cap of a command with
no recorded maximum instead: the memory free when it starts, or a size
declared with `runquota expect-growth` when that is larger. Its successful
runs are still recorded. Every cargo action the standard library and the
Rust convention create is marked this way (`cargo.build`, `cargo.install`,
`cargo.test`, `cargo nextest run`, and the delegated cargo build and test of
a workspace cargo builds as a whole). A recipe marks an action whose tool is
incremental in the same way itself:

```nim
shell("cd engine && cargo build --release", stateDependentPeak = true)
buildAction(id, call, ..., stateDependentPeak = true)
withStateDependentPeak(action)   # any action already recorded, e.g. a typed call's
```

A RunQuota daemon too old to read the mark caps the action as before.

**Actions that run a parallel tool** ask RunQuota for a width range, not
one slot, and receive the slots granted through the tool's own width flag:
the engine writes the grant after the flag when the lease is granted. The
standard library's typed calls for cargo, nextest, Playwright, `nim c`,
make, ninja, `cmake --build` and `meson compile` do this themselves, asking
for 1 to 64 slots. A recipe does it for a command that is not a typed call
by naming the flag, and chooses the range in whole slots:

```nim
buildAction(id, call, ..., sizedBy = "-j")                  # 1..64 slots
buildAction(id, call, ..., sizedBy = "-j", width = 2 .. 8)  # 2 to 8
buildAction(id, call, ..., sizedBy = "-j", width = 4 .. 4)  # exactly 4
buildAction(id, makeCall, ..., width = 1 .. 4)              # a typed call: its own `-j`
```

The flag must set only how many workers the command runs at once: the
grant is not part of the action's cache key. `buildAction` refuses a
`width` on an action with no width flag, and a range that is not
`1 <= min <= preferred <= 4096`. RunQuota grants the widest width that is
free within the range. It denies a lease whose minimum is above the host's
CPU budget, so the action fails with `lease request exceeds shared CPU
budget` rather than wait. A daemon too old to read ranges is sent the
preferred width, capped to its budget, so `n .. n` can run narrower there.

* **Resolved once per build**, from the environment of the process running
  the build (for a build handed to the Reprobuild daemon, the caller's
  environment, which the daemon installs for the request), never from an
  action's own declared environment. With the cap off and the variable
  unset, or the variable `none`, launching an action reads no file and
  touches no cgroup for it.
* **Where it is enforced.** Linux: each capped action's process tree
  leaves the build's own cgroup for a cgroup v2 leaf of its own under the
  cgroup root RunQuota's launchers use (`RUNQUOTA_CGROUP_ROOT`, or the host
  file's `[enforcement] cgroups`, on by default on Linux):
  `<root>/memory-capped/cap-<pid>-<n>`.
  `memory-capped` is a sibling of RunQuota's session-group directories under
  that root, and Reprobuild writes no CPU setting there (no `cpu.weight`,
  no `cpu.max`), so it competes at the kernel's default weight; actions
  with no cap stay in the build's cgroup. When the build runs inside a
  cgroup with a limit its caller set on purpose (for example `systemd-run
  --user --scope -p Delegate=yes -p MemoryMax=16G -- repro build`), the root
  is that cgroup's `runquota` child, so the caller's limit and each
  action's cap both hold. Windows: a Job Object. macOS: a walk of the
  tree's memory footprint. An engine that
  itself runs inside a leased tree (`RUNQUOTA_PARENT_LEASE` set) applies
  no cap: its own launcher's cap already covers its actions.
* **A killed action fails**, with the reason `memory cap exceeded` and a
  report on its stderr: the cap and how it was computed, the peak, both ways
  to declare that the growth is expected (`RUNQUOTA_MEMORY_CAP=off` for one
  run, `runquota expect-growth <id> --to <size>` from then on), and the
  suggestion to report it to the project that owns the action. The engine
  never retries it and publishes none of its outputs. A cap computed from
  the free memory says that it is not a regression.
* **A cap reached without a kill, or passed in advisory mode**, on an
  action that otherwise succeeded, is a warning in the build output and in
  the run report (`runQuota.reprobuildActionsMemoryCap.warnings`).
* **A cap that applies but is not enforced** (on Linux, no cgroup root) is
  said once per build, not once per action. The build header states the
  cap's state for Reprobuild's actions either way, and says it "will be"
  enforced until an action has run with it in place.
* **An invalid `RUNQUOTA_MEMORY_CAP`** refuses the build at its first
  leased process launch, before any lease is asked for. A build that runs
  its actions without RunQuota (`--no-runquota`, or the fallback when no
  daemon is reachable) has no grant and so no cap: it ignores the variable,
  and its header says the cap does not apply.
* **The RunQuota helper** (the launch path that starts `repro internal
  runquota-helper` per action) gets the build's resolved policy on its
  command line (`--memory-cap`); a helper image older than the engine
  rejects that option as an unknown flag, and each action's failure then
  says so. Any other helper failure is reported in the helper's own words.

## Test surface

Tests that assert a denied lease causes an `asFailed` ActionResult are
documenting the *legacy* fail-fast behaviour and must be rewritten.
Replacement coverage:

* "denied lease retries with backoff and eventually starts" — set up the
  daemon to deny the first N offers and grant the (N+1)-th, then assert
  `asSucceeded` plus the expected retry count in the diagnostic stream.
* "every denial emits a runquota.denied event" — counts the diagnostic
  events versus the synthetic denial schedule.
* "deadlock detection" — a build whose every action statically exceeds
  the machine budget surfaces a distinct error after a bounded number
  of retries, with a diagnostic that names the budget rather than the
  action.
