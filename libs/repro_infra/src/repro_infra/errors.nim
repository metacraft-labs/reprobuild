## Typed exception hierarchy for the M69 system-scope / infra-apply
## layer.
##
## Mirrors the M62/M68 error conventions: each error carries enough
## structured context for the CLI to render a useful diagnostic and
## for the M69 gates to assert against named fields.

type
  EInfra* = object of CatchableError
    ## Root of the system-scope / infra exception hierarchy.

  EPendingSwitch* = object of EInfra
    ## An interrupted add-on switch is on the host and could not be
    ## recovered before an apply; the apply refused to run on top of it.

  EApplyLockTakenOver* = object of EInfra
    ## The state directory's apply lock, which this process took, no
    ## longer names this process: another apply took it (``--force-unlock``,
    ## or a reclaim of an owner it judged hung or dead) or removed it.
    ## Raised at the first check after the takeover, before the next write;
    ## raised by the check after the commit, it means `current` may name
    ## this apply's generation although another apply holds the lock
    ## (``apply_lock.fenceApplyLock``).
    lockPath*: string
    newOwner*: int
      ## The pid the lock record names now, or 0 when there is no record.
  ESystemStateDirInvalid* = object of EInfra
    ## The per-host system state directory could not be resolved
    ## (e.g. `PROGRAMDATA` unset on Windows).

  ESystemProfileInvalid* = object of EInfra
    ## The `system.nim` profile could not be parsed, or named an
    ## unknown resource / value kind.
    detail*: string

  EPlanCyclicDependency* = object of EInfra
    ## M82 Phase B: the planner's resource dependency graph contains a
    ## CYCLE — the apply order cannot be topologically determined.
    ## Causes:
    ##
    ##   * explicit `depends_on` edges that form a cycle in the
    ##     user's `system.nim` (e.g. A depends_on B; B depends_on A);
    ##   * an explicit edge that closes a cycle with an implicit
    ##     producer -> consumer edge from
    ##     `producer_consumer_map.ProducerConsumerMap`.
    ##
    ## The exception's `cyclePath` lists the resources participating in
    ## the cycle, in traversal order with the first node repeated at
    ## the end (e.g. `@["A", "B", "C", "A"]`) so the operator can see
    ## exactly where the cycle closes.
    cyclePath*: seq[string]

  EPlanStale* = object of EInfra
    ## `repro infra apply <plan-id>` was given a plan whose recorded
    ## observations no longer match the live world — the user must
    ## re-plan. Raised BEFORE any mutation.
    planId*: string
    drifted*: seq[string]

  EPlanHostMismatch* = object of EInfra
    ## `repro infra apply <plan-id>` was given a plan produced for a
    ## DIFFERENT host identity than the apply resolves -- a plan made with
    ## `--host` for another host, or one recorded under the identity rule
    ## before `repro infra` shared `repro home`'s (`localhost`, the
    ## upper-case `%COMPUTERNAME%`). Raised BEFORE any mutation; the remedy
    ## is to re-plan as this host.
    planId*: string
    planHost*: string
    applyHost*: string

  EPlanCorrupt* = object of EInfra
    ## An `RBIP` plan envelope failed magic / version / length /
    ## checksum validation.
    field*: string

  EAuditLogCorrupt* = object of EInfra
    ## An `RBSL` audit-log envelope failed validation.
    field*: string

  EFeatureDestroy* = object of EInfra
    ## A rollback would disable a Windows Optional Feature or
    ## uninstall a Capability and `--accept-feature-destroy` was not
    ## passed. Symmetric with `--accept-passwd-destroy`.
    operationAddress*: string

  EPasswdDestroy* = object of EInfra
    ## An apply / rollback would REMOVE a user account
    ## (`passwd.user` destroy) and `--accept-passwd-destroy` was not
    ## passed. The symmetric counterpart of `EFeatureDestroy` — a
    ## `passwd.user` destroy deletes a real account, so it is gated
    ## even when the account was created by a prior apply.
    operationAddress*: string

  EElevationRefused* = object of EInfra
    ## A privileged operation could not be applied because the apply
    ## was run `--no-elevate`, the OS prompt was declined, or the
    ## broker launch failed. A partial-success condition, not a crash.

proc raiseSystemStateDirInvalid*(msg: string) {.noreturn.} =
  raise newException(ESystemStateDirInvalid,
    "repro infra: " & msg)

proc raiseSystemProfileInvalid*(detail: string) {.noreturn.} =
  var e = newException(ESystemProfileInvalid,
    "repro infra: invalid system profile: " & detail)
  e.detail = detail
  raise e

proc raisePlanStale*(planId: string; drifted: seq[string]) {.noreturn.} =
  var e = newException(EPlanStale,
    "repro infra: plan '" & planId & "' is stale — " & $drifted.len &
    " resource(s) drifted since the plan was produced; re-run " &
    "`repro infra plan`.")
  e.planId = planId
  e.drifted = drifted
  raise e

proc raisePlanProfileChanged*(planId, why: string) {.noreturn.} =
  ## A stored plan made from another profile text than the one the apply
  ## runs: stale as a whole, not because one resource drifted.
  var e = newException(EPlanStale,
    "repro infra: plan '" & planId & "' is stale — " & why &
    "; nothing was applied. Re-run `repro infra plan`.")
  e.planId = planId
  e.drifted = @[why]
  raise e

proc raisePlanHostMismatch*(planId, planHost, applyHost: string) {.noreturn.} =
  var e = newException(EPlanHostMismatch,
    "repro infra: plan '" & planId & "' was made for host '" & planHost &
    "', but this apply is host '" & applyHost & "'; nothing was " &
    "applied. Re-run `repro infra plan` as this host and apply that plan " &
    "(or pass --host " & planHost & " if the plan's host is the one meant).")
  e.planId = planId
  e.planHost = planHost
  e.applyHost = applyHost
  raise e

proc raisePlanCorrupt*(field: string; msg: string) {.noreturn.} =
  var e = newException(EPlanCorrupt,
    "repro infra: corrupt RBIP plan envelope (" & field & "): " & msg)
  e.field = field
  raise e

proc raiseAuditLogCorrupt*(field: string; msg: string) {.noreturn.} =
  var e = newException(EAuditLogCorrupt,
    "repro infra: corrupt RBSL audit log (" & field & "): " & msg)
  e.field = field
  raise e

proc raiseFeatureDestroy*(address: string) {.noreturn.} =
  var e = newException(EFeatureDestroy,
    "repro infra: operation '" & address & "' would disable an " &
    "Optional Feature / uninstall a Capability; pass " &
    "--accept-feature-destroy to allow it.")
  e.operationAddress = address
  raise e

proc raisePasswdDestroy*(address: string) {.noreturn.} =
  var e = newException(EPasswdDestroy,
    "repro infra: operation '" & address & "' would REMOVE a user " &
    "account; pass --accept-passwd-destroy to allow it.")
  e.operationAddress = address
  raise e

proc raiseElevationRefused*(msg: string) {.noreturn.} =
  raise newException(EElevationRefused, "repro infra: " & msg)

proc raisePlanCyclicDependency*(cyclePath: seq[string]) {.noreturn.} =
  ## Raise the M82 Phase B "the dependency graph has a cycle" error.
  ## `cyclePath` is the cycle's nodes in traversal order with the first
  ## node repeated at the end so the diagnostic shows the closing edge.
  var arrow = ""
  for i, node in cyclePath:
    if i > 0: arrow.add(" -> ")
    arrow.add(node)
  var e = newException(EPlanCyclicDependency,
    "repro infra: resource dependency graph has a cycle: " & arrow &
    " (refusing to plan — edit `depends_on` so the graph is acyclic).")
  e.cyclePath = cyclePath
  raise e
