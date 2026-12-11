## `repro infra plan` / `repro infra apply` and `repro system audit`
## CLI surface (M69).
##
## Thin command layer over the `repro_infra` library. Per
## System-Profile-And-Infra-Apply.md:
##
##   * `repro infra plan` runs FULLY non-elevated / read-only and
##     produces an `RBIP` plan envelope; the plan output names the
##     privileged operations and states the single elevation prompt
##     is coming and why.
##   * `repro infra apply [<plan-id>]` re-checks plan staleness
##     (`EPlanStale`), then applies — through the M81 single broker
##     (one prompt), the already-elevated fast path (zero prompts),
##     or `--no-elevate` (privileged subset skipped).
##   * `repro system audit` reads the RBSL audit log of the current
##     (or a named) generation.
##
## M69 Phase A operates on a hand-authored `system.nim` profile; the
## `repro system add/remove/list/...` profile-editing family is
## deferred to a later phase.

import std/[algorithm, json, options, os, sequtils, sets, strutils, tables, times]

import repro_core/file_lock
from repro_core/paths import extendedPath
import repro_core/host_apply_lock
import repro_elevation
import repro_infra
import repro_profile
import repro_profile_intent
import repro_profile_compile
import repro_profile_compile/binary_cache_build_actions as bc_actions
import repro_binary_cache_client
import repro_dsl_stdlib/packages_schema
import repro_cli_support/home as cli_home
import repro_cli_support/disk as cli_disk
import repro_cli_support/infra_install_root
import repro_cli_support/infra_host_registry
import repro_infra/addon_diagnostics
# Add-on mode owns Linux filesystem and ledger operations. Keep those imports
# out of the portable engine; ordinary system/infra commands still exist here.
when defined(linux):
  import repro_addon/addon_apply as addon_apply
  import repro_addon/cli as addon_cli
  import repro_addon/addon_secrets as addon_secrets
  import repro_addon/full_host_secrets
  import repro_addon/locked_buffer
  import repro_addon/mutations as addon_mutations
  import repro_addon/secrets_ops as addon_secrets_ops
  import repro_addon/switch as addon_switch
  # `repro infra image` (A16) writes Linux filesystems and runs the add-on's
  # assembly; the portable engine refuses the subcommand by name.
  import repro_cli_support/infra_image
import repro_infra/host_base
import repro_infra/addon_diagnostics
from repro_home_intent/host_identity import selectHost, EHostIdentity
from repro_cli_support/self_spawn_image import selfSpawnIoMonitorPath
import repro_cli_support/cli_program
from repro_binary_cache_client/cli_dispatch import loadProducerKeypair, defaultCacheUrl
from repro_project_dsl/target_platform import consumerPlatformForTarget

# ---------------------------------------------------------------------------
# M83 Phase D + F3: compile-then-adapt path for `system.nim` profiles.
#
# Phase F3 removed the legacy-parser auto-fallback. Profile compilation
# failure on the apply path is now a HARD ERROR with a uniform diagnostic
# (formatted via the shared `formatProfileCompileError` helper in
# `repro_cli_support/home`). The hand-rolled `parseSystemProfile` parser
# remains a library proc for the structural editor (`repro system
# add/remove/list/why`), which legitimately needs to read source text +
# edit it byte-for-byte preserving comments and formatting.
# ---------------------------------------------------------------------------

proc compileAndAdaptSystemProfile*(profilePath, stateDir: string;
    target: SystemPlanTarget = defaultSystemPlanTarget();
    declaredInputs: seq[string] = @[]):
    tuple[compiled: bool; text: string; cached: bool; compileError: string;
          adaptError: string; buildActions: seq[ProfileBuildAction];
          projection: Projection; baseOs: BaseOsIntent] =
  ## Run the Phase C build-engine edge against `profilePath`, decode
  ## the RBPI artifact, and render the adapted `SystemProfile` back
  ## into the canonical declarative text the M69 lib's APIs consume.
  ##
  ## `result.compiled` is the ONLY success signal, and it is set at
  ## exactly one place: after the decode + render completed without
  ## raising. Callers must branch on it.
  ##
  ## It is deliberately NOT inferable from `result.text`. A profile
  ## that compiles CLEANLY and declares no live-state resources — one
  ## whose `resources:` block holds only action edges
  ## (`inlineExecCall(...)`, `expandArchive.build(...)`) — renders to
  ## the EMPTY canonical text, because `renderSystemProfileToText`
  ## emits one block per resource and there are none. That is a
  ## legitimate desired state ("this host declares no live state; its
  ## work is the build-action half"), not a failure, and the apply
  ## path parses "" as zero resources and converges.
  ##
  ## On success: `result.text` is the canonical text and the caller
  ## passes it down to `runInfraApply(text, opts)`. On compile
  ## failure: `result.compiled` is false and `result.compileError`
  ## carries the diagnostic; apply-path callers propagate as a hard
  ## error via `formatProfileCompileError`.
  ##
  ## Windows-System-Resources Phase G + CLI-wiring: `result.buildActions`
  ## carries the profile's action-edge intent items (decoded from the
  ## RBPI envelope's ``ProfileIntent.buildActions`` seq). The apply
  ## path threads these into ``ApplyOptions.buildActions`` so the
  ## injected ``BuildActionDispatcher`` closure dispatches them through
  ## ``runBuild`` + the elevation broker hook. Profiles that declare no
  ## action edges leave this seq empty — the apply driver skips the
  ## dispatcher entirely when empty (see ``dispatchBuildActions``).
  ##
  ## `target` is the host being planned and what its host-registry entry
  ## selects (`infra_host_registry.systemPlanTargetFor`): runtime
  ## predicates are evaluated for it, its system activities select
  ## activity-scoped resources, and an add-on target projects every
  ## selected field through the `add-on-debian` realisation profile
  ## (`result.projection`). The default is the running machine with the
  ## `default` activity, realised in full -- a plan with no registry.
  ##
  ## A profile that compiles but that the system adapter refuses for this
  ## target (a home-scope resource, an undeclared activity, an
  ## `EAddOnOutOfScope` field) sets `result.adaptError` instead of
  ## `result.compileError`: the operator is told the profile cannot be used
  ## as a system profile for this host, not that it failed to compile.
  let opts = ProfileCompileOptions(
    stateDir: stateDir,
    # Guarded like every internal-verb spawn: the compile wraps its actions
    # in `<publicCliPath> internal io monitor` (`self_spawn_image`).
    publicCliPath: selfSpawnIoMonitorPath(),
    # Empty: `compileProfileToRbpi` resolves the sources through
    # `reprobuildRepoRoot()`, which honours `$REPROBUILD_REPO_ROOT` and the
    # installed package's `$REPROBUILD_SOURCE_ROOT` alike.
    repoRoot: "",
    workDir: profilePath.parentDir,
    verbose: false,
    forceRebuild: false,
    declaredInputs: declaredInputs)
  var intent: ProfileIntent
  try:
    let artifact = compileProfileToRbpi(profilePath, opts)
    intent = decodeRbpi(artifact.rbpiBytes)
  except ProfileCompileError as err:
    result.compileError = err.msg
    return
  except CatchableError as err:
    result.compileError = err.msg
    return
  # The `baseOs:` section is image-time intent (ReproOS Add-On Mode
  # §6.5.1): handed to `repro infra image`, never rendered into the text.
  result.baseOs = intent.baseOs
  var adapted: SystemAdaptation
  try:
    adapted = adaptSystemProfile(intent, target)
    result.text = renderSystemProfileToText(adapted.profile)
    result.projection = adapted.projection
  except CatchableError as err:
    result.adaptError = err.msg
    return
  result.buildActions = selectedBuildActions(intent.buildActions, target)
  # A unit that runs from a package its host does not realise is refused
  # here, at plan time, not when the unit fails to start (§8.2).
  let unrealised = unitPrefixRefusal(adapted.profile, intent.buildActions,
                                     result.buildActions)
  if unrealised.len > 0:
    result.adaptError = unrealised
    result.buildActions = @[]
    return
  result.compiled = true

proc resolveSystemProfileText*(profilePath: string;
                               originalText, stateDir,
                               commandName: string;
                               outText: var string;
                               planCommand = "";
                               outBuildActions: ptr seq[ProfileBuildAction] = nil;
                               target: SystemPlanTarget = defaultSystemPlanTarget();
                               declaredInputs: seq[string] = @[];
                               outProjection: ptr Projection = nil):
    bool =
  ## Drive the Phase F3 compile path for a `system.nim`. Sets `outText`
  ## to the canonical text rendered from the adapted profile when the
  ## compile path succeeds.
  ##
  ## Returns `false` (with a uniform actionable error already on
  ## stderr) when the compile failed; the caller exits non-zero. The
  ## `originalText` argument is retained for compatibility (callers
  ## still read the source for non-compile uses like drift previews)
  ## but is no longer consulted on a compile failure.
  ##
  ## Windows-System-Resources Phase G + CLI-wiring: when
  ## ``outBuildActions != nil`` the compiled profile's ``buildActions``
  ## seq is copied into the caller-supplied target so the apply driver
  ## can populate ``ApplyOptions.buildActions``. Callers that do not
  ## drive an apply (e.g. ``repro infra plan``) leave the pointer nil
  ## and the seq is discarded.
  ##
  ## SUCCESS IS `outcome.compiled`, NOT `outcome.text.len > 0`. Keying
  ## on the rendered text failed a profile that compiled cleanly but
  ## rendered no live-state resources — a `resources:` block holding
  ## only action edges renders to "" — and reported it as
  ## "profile compilation failed" with an EMPTY diagnostic, because
  ## there was no error to quote. Two things were wrong at once: a
  ## valid profile was refused, and the refusal named no cause. Both
  ## come from inferring failure from absent output instead of from an
  ## actual error.
  discard originalText  # retained for caller compatibility; see docstring
  let outcome = compileAndAdaptSystemProfile(profilePath, stateDir, target,
    declaredInputs)
  if outcome.compiled:
    outText = outcome.text
    if outBuildActions != nil:
      outBuildActions[] = outcome.buildActions
    if outProjection != nil:
      outProjection[] = outcome.projection
    return true
  if outcome.adaptError.len > 0:
    stderr.writeLine(commandName & ": " & profilePath & " compiled, but " &
      "cannot be used as a system profile\n" &
      "  diagnostic:\n" &
      "    " & outcome.adaptError.strip().replace("\n", "\n    "))
    return false
  # A compile failure with nothing to say is still a compile failure,
  # but the operator must not be handed a diagnostic-shaped blank. Say
  # so explicitly rather than printing an empty `diagnostic:` block.
  let diagnostic =
    if outcome.compileError.strip().len > 0: outcome.compileError
    else: "the profile compile failed without reporting a diagnostic"
  stderr.writeLine(cli_home.formatProfileCompileError(
    commandName, profilePath, diagnostic,
    planCommand = planCommand))
  false

# ---------------------------------------------------------------------------
# Windows-System-Resources Phase G + CLI-wiring: populate the apply
# options with the action-edge intent items + a build-action dispatcher
# closure that drives them through ``runBuild`` with the elevation
# broker hook attached. This is the production seam that connects the
# profile macro's action-edge output (Phase G) to ``runInfraApply``'s
# build-action dispatch step (Phase G's ``dispatchBuildActions``).
#
# Without this wiring, production ``repro infra apply`` against a
# profile that uses ``expandArchive.build(...)`` or bare
# ``inlineExecCall(...)`` inside its ``resources:`` block would see an
# empty ``opts.buildActions``, skip the dispatcher entirely, and
# silently DROP the action edge — the spec's "no silent fallback"
# posture explicitly forbids that.
# ---------------------------------------------------------------------------

proc attachBuildActionDispatcher*(opts: var ApplyOptions;
                                  buildActions: seq[ProfileBuildAction];
                                  stateDir: string) =
  ## Wire the Phase G + Phase E closures into ``opts``:
  ##
  ##   * ``opts.buildActions`` is copied from the compiled profile so
  ##     the apply driver's ``dispatchBuildActions`` step sees the
  ##     declared action edges.
  ##   * ``opts.buildActionDispatcher`` is constructed via
  ##     ``mkBuildActionDispatcher(cacheRoot, ctx)`` so a non-empty
  ##     ``buildActions`` seq actually flows through ``runBuild`` + the
  ##     ``mkInfraApplyBrokerSpawn(ctx)`` broker hook.
  ##
  ## ``stateDir`` is the apply's per-user state directory; the engine's
  ## action-cache + CAS for the action-edge half live under
  ## ``<stateDir>/<ApplyBuildActionsCacheDirName>``. Distinct from the
  ## profile-compile cache (``<stateDir>/profile-cache/``) so a cache
  ## sweep for one half doesn't perturb the other.
  ##
  ## ``FixtureContext.filePrefix = stateDir``: the inline-exec dispatch
  ## doesn't consume the context for ``pokInlineExecCall`` but the
  ## parameter is kept so the same dispatcher interface scales to the
  ## broker-subprocess path (which threads a populated context through
  ## the dispatch loop). Mirroring the test seam's pattern in
  ## ``libs/repro_profile_compile/tests/t_smoke_phase_g_action_edges_integration.nim``.
  opts.buildActions = buildActions
  if buildActions.len == 0:
    # Empty action-edge set: leave the dispatcher nil. The apply
    # driver's ``dispatchBuildActions`` short-circuits on an empty seq
    # and never consults the dispatcher field.
    return
  let cacheRoot = stateDir / ApplyBuildActionsCacheDirName
  let ctx = FixtureContext(filePrefix: stateDir)
  opts.buildActionDispatcher = mkBuildActionDispatcher(cacheRoot, ctx)

# ---------------------------------------------------------------------------
# Shared option parsing.
# ---------------------------------------------------------------------------

type
  InfraCliFlags* = object
    stateDir: string
    profilePath: string
    platformCpu*, platformOs*, platformAbi*, platformLibc*: string
    platformCpuGiven*, platformOsGiven*, platformAbiGiven*,
      platformLibcGiven*: bool
      ## `repro infra cache-keys --platform-*`: the platform of the host
      ## the keys are derived FOR. A flag that was not given keeps this
      ## host's value (`localPlatformTriple`), so a bare `cache-keys`
      ## prints what an apply here would look up; a flag that WAS given
      ## is taken as given, including an empty value, because a musl or
      ## unknown-libc host derives with `--platform-libc=` and nothing
      ## else can clear a host default.
    host: string
    hostGiven: bool
      ## `--host` was passed (even as `--host=`), so an empty value is
      ## refused rather than read as "no flag" (`selectHost`).
    homeProfileDir: string
      ## `--home-profile-dir`: the home profile whose `hosts:` registry says
      ## who manages each host's system (GM10, `infra_host_registry`).
      ## Default: the `home.nim` beside the system profile.
    planId: string
    generationId: string
    keepGenerations, keepDays: int
    keepGenerationsGiven, keepDaysGiven: bool
      ## `--keep-generations N` / `--keep-days D` on `repro infra apply`:
      ## an add-on host's generation retention (ReproOS Add-On Mode §5.2);
      ## refused on any other host, where they mean nothing.
    noElevate: bool
    noPreview: bool
    acceptFeatureDestroy: bool
    acceptPasswdDestroy: bool
    reconcileDrift: bool                  ## also set by `--accept-drift`
    acceptBooting: bool
      ## `--accept-booting`: an add-on host's switch while it is still
      ## booting (ReproOS Add-On Mode §13 decision 201); refused on any
      ## other host, where it means nothing.
    forceUnlock: bool
      ## `--force-unlock`: the operator escape hatch for a wedged apply
      ## lock. Takes `<state-dir>/locks/apply.lock` regardless of who
      ## owns it, so a hung owner can be displaced deliberately instead
      ## of the operator deleting the lock file by hand. The displaced
      ## process is NOT terminated — see `repro_infra/apply_lock.nim`.
    acceptDrift: bool
      ## M82 Phase C: a plan-time flag. When the planner detects
      ## external drift since the previously-applied generation,
      ## passing this flag annotates the drift findings as accepted
      ## (the apply proceeds under M82 Phase A's live-state-refresh
      ## model in either case; the flag's effect is the annotation
      ## that the operator acknowledged the drift). `--reconcile-drift`
      ## is the spelling `repro system rollback` already accepts;
      ## under M82 Phase C the two are aliases at plan time so the
      ## same flag works across `repro infra plan` and rollback.
    json: bool
      ## `--json` on the planner and the read-only `repro system` reports:
      ## print one JSON document on stdout instead of the text report
      ## (diagnostics stay on stderr, exit codes are unchanged).

proc resolveInfraHost(flags: InfraCliFlags; command: string;
                      host: var string): bool =
  ## The host identity of one `repro infra` / `repro system` command, from
  ## the ONE resolver `repro home` uses (`host_identity.selectHost`:
  ## `$REPRO_HOST`, else `--host`, else the lower-cased OS hostname; a
  ## `--host` that `$REPRO_HOST` contradicts, or an empty `--host`, is
  ## refused). The same name keys the host registry (GM10) and is recorded in
  ## the plan and the generation, so the registry line and the `host` line of
  ## a report cannot disagree. False (after a diagnostic naming the command)
  ## when the host cannot be resolved; callers exit 2, as `repro home` does.
  try:
    host = selectHost(flags.host, flags.hostGiven).name
    true
  except EHostIdentity as err:
    stderr.writeLine(command & ": " & err.msg)
    false

proc recordedHostNote(stateDir, host: string): string =
  ## A note for the report when the CURRENT generation recorded a different
  ## host identity than this run resolves, or "" when it did not (or there is
  ## no readable current generation). The recorded identity is provenance,
  ## never a lookup key -- every generation stays listed and stays a rollback
  ## target whatever host it recorded -- so a change of identity (the
  ## pre-unification `localhost` / upper-case `%COMPUTERNAME%`, a renamed
  ## machine) is reported rather than refused (CLI/infra/README.md §Host
  ## identity).
  var current, recorded: string
  try:
    current = readCurrentGenerationId(stateDir)
    if current.len == 0:
      return ""
    recorded = readGenerationEnvelope(
      pointerPath(stateDir, current)).hostIdentity
  except CatchableError:
    # An unreadable current generation is reported by the commands that
    # need it (history, rollback); a note is not the place to fail.
    return ""
  if recorded == host:
    return ""
  "the current generation " & current & " recorded host '" & recorded &
    "'; this run is host '" & host & "' (earlier generations stay listed " &
    "and remain rollback targets)"

proc resolveProfilePath(flags: InfraCliFlags; stateDir: string): string =
  if flags.profilePath.len > 0:
    return flags.profilePath
  systemProfilePath(stateDir)

proc retentionBound(flag: string; value: int): int =
  ## A retention bound: a non-negative integer (0 keeps only what is
  ## always kept).
  if value < 0:
    raise newException(ValueError, flag & " expects a non-negative integer, got " & $value)
  value

proc infraFlagsOf[T](c: T): InfraCliFlags =
  ## The flags of one `repro infra` / `repro system` subcommand, from its
  ## configuration object parsed from repro's description
  ## (`repro_cli_support/cli_description`). Each subcommand declares only
  ## the flags it reads; a field it does not declare keeps its default.
  ## Raises `ValueError` for a value the description cannot refuse itself
  ## (a negative retention bound).
  when compiles(c.stateDir): result.stateDir = c.stateDir
  when compiles(c.profile): result.profilePath = c.profile
  when compiles(c.host):
    result.host = c.host.get("")
    result.hostGiven = c.host.isSome
  when compiles(c.homeProfileDir): result.homeProfileDir = c.homeProfileDir
  when compiles(c.plan): result.planId = c.plan
  when compiles(c.generation): result.generationId = c.generation
  when compiles(c.keepGenerations):
    if c.keepGenerations.isSome:
      result.keepGenerations = retentionBound("--keep-generations",
        c.keepGenerations.get)
      result.keepGenerationsGiven = true
  when compiles(c.keepDays):
    if c.keepDays.isSome:
      result.keepDays = retentionBound("--keep-days", c.keepDays.get)
      result.keepDaysGiven = true
  when compiles(c.elevate): result.noElevate = not c.elevate
  when compiles(c.noPreview): result.noPreview = c.noPreview
  when compiles(c.acceptFeatureDestroy):
    result.acceptFeatureDestroy = c.acceptFeatureDestroy
  when compiles(c.acceptPasswdDestroy):
    result.acceptPasswdDestroy = c.acceptPasswdDestroy
  when compiles(c.forceUnlock): result.forceUnlock = c.forceUnlock
  when compiles(c.acceptBooting): result.acceptBooting = c.acceptBooting
  when compiles(c.json): result.json = c.json
  when compiles(c.reconcileDrift):
    # At plan time `--reconcile-drift` and `--accept-drift` are one switch
    # (M82 Phase C); the rollback path reads the historical name. Either
    # sets both bits.
    let drift = c.reconcileDrift or c.acceptDrift
    result.reconcileDrift = drift
    result.acceptDrift = drift
  when compiles(c.platformCpu):
    result.platformCpu = c.platformCpu.get("")
    result.platformCpuGiven = c.platformCpu.isSome
    result.platformOs = c.platformOs.get("")
    result.platformOsGiven = c.platformOs.isSome
    result.platformAbi = c.platformAbi.get("")
    result.platformAbiGiven = c.platformAbi.isSome
    result.platformLibc = c.platformLibc.get("")
    result.platformLibcGiven = c.platformLibc.isSome

# ---------------------------------------------------------------------------
# GM10: the host registry gate.
# ---------------------------------------------------------------------------

proc systemStateRefused*(stateDir, command: string; create = true): bool =
  ## Prepare the system state before a machine-scope command reads,
  ## creates or compiles anything below it (`prepareSystemState`): on
  ## Windows, at the default location, an elevated token is required and
  ## what is missing is created protected first
  ## (System-Profile-And-Infra-Apply.md SPIA-AREQ1, SPIA-AREQ2). True, with
  ## the reason written, when the command must stop.
  try:
    prepareSystemState(stateDir, create)
    false
  except ESystemStateDirInvalid as e:
    stderr.writeLine(command & ": " & e.msg)
    stderr.writeLine("  Nothing was compiled, planned or changed.")
    true

proc gateHostSystemManagement*(flags: InfraCliFlags; host, profilePath,
                              stateDir, command: string;
                              verdict: var HostRegistryVerdict;
                              target: var SystemPlanTarget): bool =
  ## Read the host registry (`infra_host_registry`) and refuse a host whose
  ## system is managed elsewhere, or whose registry mode disagrees with the
  ## base it runs (`checkHostSystemMode`, `EAddOnModeMismatch`; an add-on
  ## host on a base without a realisation profile is
  ## `EAddOnUnsupportedBase`). On success `target` is the system-scope
  ## target the registry selects (`systemPlanTargetFor`). Runs BEFORE the system profile is
  ## compiled and before any plan, lock or generation is written, so a
  ## refused host leaves the state directory as it was. Returns false (after
  ## printing why) when the command must stop. `host` is the command's
  ## resolved identity (`resolveInfraHost`), the name the plan and the
  ## generation record too.
  ##
  ## First of all, the system state directory must be one only
  ## administrators can change (`requireSystemStateProtected`): the Windows
  ## system profile, and the `home.nim` read as its registry, live in it.
  try:
    requireSystemStateProtected(stateDir)
  except ESystemStateDirInvalid as e:
    stderr.writeLine(command & ": " & e.msg)
    stderr.writeLine("  Nothing was compiled, planned or changed.")
    return false
  try:
    let registry = resolveHostRegistryPath(flags.homeProfileDir, profilePath)
    verdict = readHostRegistry(registry, host, stateDir)
  except EHostRegistry as e:
    stderr.writeLine(command & ": " & e.msg)
    stderr.writeLine("  Who manages this host's system is unknown, so " &
      "nothing was planned or changed.")
    return false
  let refusal = managedElsewhereRefusal(verdict, command)
  if refusal.len > 0:
    stderr.writeLine(refusal)
    return false
  let base = observeHostBase()
  try:
    checkHostSystemMode(verdict, base)
    target = systemPlanTargetFor(verdict, base)
  except EAddOn as e:
    stderr.writeLine(command & ": refusing host " & host & ": " & e.msg)
    stderr.writeLine("  host registry : " &
      (if verdict.registryPath.len > 0: verdict.registryPath else: "none"))
    stderr.writeLine("  observed base : " & describeHostBase(base))
    return false
  true

# ---------------------------------------------------------------------------
# repro infra plan
# ---------------------------------------------------------------------------

const
  SystemPlanJsonSchema* = "reprobuild.system.plan.v1"
    ## The schema of `repro system plan --json` / `repro infra plan --json`.
  SystemListJsonSchema* = "reprobuild.system.list.v1"
  SystemHistoryJsonSchema* = "reprobuild.system.history.v1"
  SystemAuditJsonSchema* = "reprobuild.system.audit.v1"

proc planOperationJson(op: PlannedOperationRecord): JsonNode =
  %*{"address": op.address, "kind": op.kindTag, "privileged": op.privileged,
     "action": op.action, "baselineDigest": op.baselineDigestHex,
     "desiredDigest": op.desiredDigestHex, "summary": op.summary}

proc driftFindingJson(f: DriftFinding): JsonNode =
  %*{"address": f.address, "kind": f.kind,
     "recordedDigest": f.recordedDigestHex,
     "observedDigest": f.observedDigestHex,
     "desiredDigest": f.desiredDigestHex,
     "classification": $f.classification, "accepted": f.accepted}

proc systemTargetJson(t: SystemPlanTarget): JsonNode =
  var activities = toSeq(t.activities)
  activities.sort()
  %*{"activities": activities, "realisation": $t.realisation,
     "description": describeSystemTarget(t)}

proc registryJson(v: HostRegistryVerdict): JsonNode =
  %*{"path": v.registryPath, "declared": v.management.declared,
     "description": describeRegistry(v)}


proc acceptBootingRefused(flags: InfraCliFlags; stateDir, command: string):
    bool =
  ## `--accept-booting` is an add-on host's switch while it is still
  ## booting (ReproOS Add-On Mode §7.1, §13 decision 201) and is refused on
  ## any other host: true, with the refusal written, when ``flags`` carry
  ## it and ``stateDir`` is not an add-on host's. Every full-engine command
  ## that accepts the flag (`plan`, `apply`, `system rollback`) asks here.
  if not flags.acceptBooting: return false
  var addOnHost = false
  when defined(linux):
    addOnHost = addon_apply.isAddonHost(stateDir)
  if addOnHost: return false
  stderr.writeLine(command & ": --accept-booting is an add-on host's " &
    "switch while it is still booting; this host is not an add-on host")
  true
proc runInfraPlan(flags: InfraCliFlags; namespace = "infra"): int =
  ## The system-profile planner: `repro infra plan` and `repro system plan`
  ## (`namespace` is the word the operator typed, so the diagnostics and the
  ## `apply with:` hint name the command they ran). With `--json` the report
  ## is one `SystemPlanJsonSchema` document on stdout built from the same
  ## plan, drift findings and partition as the text form; refusals stay on
  ## stderr and the exit codes do not change.
  let command = "repro " & namespace & " plan"
  let applyCommand = "repro " & namespace & " apply"
  let stateDir = (if flags.stateDir.len > 0: flags.stateDir
                  else: resolveSystemStateDir())
  setStateDirOverride(stateDir)
  if systemStateRefused(stateDir, command, create = true):
    return 1
  if acceptBootingRefused(flags, stateDir, command):
    return 2
  let profilePath = resolveProfilePath(flags, stateDir)
  if not fileExists(profilePath):
    stderr.writeLine(command & ": no system profile at " & profilePath)
    return 1
  var host: string
  if not resolveInfraHost(flags, command, host):
    return 2
  var registry: HostRegistryVerdict
  var target: SystemPlanTarget
  if not gateHostSystemManagement(flags, host, profilePath, stateDir,
      command, registry, target):
    return 1
  let originalText = readFile(profilePath)
  # M83 Phase F3: compile-then-adapt is the ONLY path; a compile
  # failure exits non-zero with a uniform actionable error.
  var profileText: string
  var projection: Projection
  if not resolveSystemProfileText(profilePath, originalText, stateDir,
      command, profileText,
      planCommand = command, target = target,
      outProjection = addr projection):
    return 1
  ensureSystemStateDir(stateDir)
  var addOnJson = newJNull()
  when defined(linux):
    # ReproOS add-on mode: the add-on's plan is the collision pass over the
    # operator's profile (spec §7.1); it writes nothing and prints the
    # ledger diff and the collision report, then the plain plan follows.
    if addon_apply.isAddonHost(stateDir):
      # A host that keeps sealed secrets: the plan opens an envelope, so
      # this command re-runs where its heap cannot be swapped.
      let nr = addon_cli.noSwapIfSecrets()
      if nr >= 0: return nr
      try:
        let r = addon_apply.runAddonApply(addon_apply.AddonApplyOptions(
          stateDir: stateDir, hostIdentity: host, userProfileText: profileText,
          reconcileDrift: flags.reconcileDrift,
          acceptBooting: flags.acceptBooting, planOnly: true))
        if flags.json:
          # Every add-on section as structured keys, never the text the
          # plain report prints (CLI-UX-AREQ4).
          addOnJson = addon_cli.addonSectionsJson(r)
        else:
          echo command & " (add-on)"
          stdout.write(addon_cli.renderAddonSections(r))
      except CatchableError as e:
        stderr.writeLine(command & ": " & e.msg)
        return 2
  # M82 Phase C: pass the state dir so the planner can read the
  # previously-applied generation's recorded `postWriteDigest` per
  # resource and surface external drift. The `--accept-drift` /
  # `--reconcile-drift` flag annotates findings as operator-accepted.
  # The plan an apply of this text on this host will run: with the
  # carried-state requirements every apply adds (``withCarriedRequirements``),
  # so a plan made here is not stale when it is applied.
  let plannedText = when defined(posix): withCarriedRequirements(profileText)
                    else: profileText
  let planResult = producePlan(plannedText, host,
    opts = PlannerOptions(stateDir: stateDir,
                          destroyResources: undeclaredDropIns(stateDir, plannedText),
                          acceptDrift: flags.acceptDrift))
  let env = planResult.envelope
  writePlanFile(planPath(stateDir, env.planId), env)

  let hostNote = recordedHostNote(stateDir, host)
  # Every weakening of a unit's hardening floor, in every plan (ReproOS
  # Add-On Mode §10.1, CONF-2); the add-on's own plan above lists its own.
  # The text parsed for `producePlan` above, so it parses here too.
  let floorExceptions = floorExceptionPlanLines(parseSystemProfile(profileText))
  var changeCount = 0
  for op in env.operations:
    if op.action != "no-op":
      inc changeCount
  # Name the privileged operations and state the single prompt is
  # coming and why (the M81 partition notice).
  let partition = planPartition(profileText, env)
  let notice = partition.renderPlanPrivilegeNotice(
    alreadyElevated = isProcessElevated())

  if flags.json:
    var ignored = newJArray()
    for e in ignoredEntries(projection):
      ignored.add(%describeEntry(e))
    var operations = newJArray()
    for op in env.operations:
      operations.add(planOperationJson(op))
    var drift = newJArray()
    for f in planResult.driftFindings:
      drift.add(driftFindingJson(f))
    let doc = %*{
      "schemaId": SystemPlanJsonSchema,
      "command": command,
      "profile": profilePath,
      "host": host,
      "registry": registryJson(registry),
      "system": systemTargetJson(target),
      "ignored": ignored,
      "note": hostNote,
      "planId": env.planId,
      "profileDigest": env.profileDigestHex,
      "createdTimestamp": env.createdTimestamp,
      "floorExceptions": floorExceptions,
      "operations": operations,
      "changeCount": changeCount,
      "drift": drift,
      "privilegeNotice": notice,
      "applyCommand": applyCommand & " --plan " & env.planId,
      "addOn": addOnJson}
    echo pretty(doc)
    return 0

  echo command
  echo "  profile : " & profilePath
  echo "  host    : " & host
  echo "  registry: " & describeRegistry(registry)
  echo "  system  : " & describeSystemTarget(target)
  for e in ignoredEntries(projection):
    echo "  ignored : " & describeEntry(e)
  if hostNote.len > 0:
    echo "  note    : " & hostNote
  echo "  plan-id : " & env.planId
  for l in floorExceptions:
    echo "  floor exception: " & l
  for op in env.operations:
    let marker = if op.action == "no-op": "  " else: "* "
    echo "  " & marker & op.summary & "  [" & op.action & "]"
  if changeCount == 0:
    echo "  (no changes — apply would be a no-op)"
  else:
    echo "  " & $changeCount & " operation(s) would change the system."
  # M82 Phase C: surface plan-time external drift, if any.
  let driftText = renderDriftFindings(planResult.driftFindings)
  if driftText.len > 0:
    echo ""
    echo driftText
  if notice.len > 0:
    echo ""
    echo notice
  echo ""
  echo "  apply with: " & applyCommand & " --plan " & env.planId
  return 0

# ---------------------------------------------------------------------------
# repro infra apply
# ---------------------------------------------------------------------------

proc reproExePath(): string =
  ## The `repro` binary the broker re-execs: the running engine, by the path
  ## that re-enters it (`publicCliImagePath`; under the portable Linux
  ## launcher `getAppFilename()` names the glibc loader instead).
  ##
  ## The broker runs as `<this> --privileged-broker …`, a mode only `repro`
  ## implements, so the path goes through the same self-spawn guard as the
  ## internal verbs (Distribution-And-Packaging.md §5.2): for the CLI it is
  ## exactly `publicCliImagePath()`, and an embedded caller that has not
  ## declared itself `repro` gets "", which `launchAndDriveBroker` refuses
  ## instead of launching the caller's own image as the broker.
  selfSpawnIoMonitorPath()

var cliHostLock: HostApplyLock
  ## The host lock `takeInfraApplyLock` took for this command.

proc releaseInfraApplyLock(stateDir: string) =
  ## The two locks `takeInfraApplyLock` took, in reverse order.
  releaseApplyLock(stateDir)
  cliHostLock.release()

proc takeInfraApplyLock(stateDir, command: string;
                        flags: InfraCliFlags): bool =
  ## Acquire the per-host apply lock for a mutating `repro infra` /
  ## `repro system` command, and TELL THE OPERATOR what happened.
  ##
  ## A refusal names the holder, how long it has held the lock and when
  ## it last made progress, so "another apply is in progress" is
  ## actionable rather than a dead end. A reclaim that displaced a
  ## still-running process says so loudly: the lock moved, the process
  ## did not, and the operator must confirm it is gone.
  ##
  ## The host-wide apply lock comes FIRST, then the state directory's: one
  ## order everywhere (`repro_core/host_apply_lock`), so no two commands
  ## can each hold one and wait for the other.
  try:
    cliHostLock = acquireHostApplyLock(command & " (state " & stateDir & ")",
      privileged = isProcessElevated())
  except ELockTimeout as e:
    stderr.writeLine(command & ": " & e.msg)
    return false
  var policy = defaultApplyLockPolicy()
  policy.forceUnlock = flags.forceUnlock
  let acq = tryAcquireApplyLock(stateDir, policy)
  if not acq.acquired:
    cliHostLock.release()
    stderr.writeLine(command & ": another system apply is in progress (" &
      describeApplyLockHolder(stateDir, acq) & ").")
    stderr.writeLine("  The owner is alive and not provably stalled, so " &
      "the lock stays with it. If you are certain it is hung, stop it " &
      "and re-run with --force-unlock.")
    return false
  if acq.reclaim in ReclaimedFromLiveOwner:
    stderr.writeLine(command & ": reclaimed the apply lock from pid " &
      $acq.previousOwner & " (" & $acq.reclaim & "; held for " &
      $acq.heldForSeconds & "s, last progress " &
      $acq.sinceHeartbeatSeconds & "s ago).")
    stderr.writeLine("  That process was NOT terminated. Verify it is " &
      "gone before trusting this apply — two concurrent applies would " &
      "both mutate system state.")
  elif acq.reclaim == alrDeadOwner:
    stderr.writeLine(command & ": reclaimed a stale apply lock left by " &
      "dead pid " & $acq.previousOwner & ".")
  elif acq.reclaim == alrMalformed:
    stderr.writeLine(command & ": reclaimed an unreadable apply lock.")
  true

proc canonicalPlatformCpu*(token: string): string =
  ## The cache's spelling of a CPU family: `armhf`, `armv7l` and `armv7h`
  ## all mean `armv7`, `amd64` means `x86_64`, `arm64` means `aarch64`
  ## (`packages_schema.parsePlatformCpuToken`). A token no host derives —
  ## `unknown`, `any`, a typo — is refused by name: a key derived from it
  ## would be one that no apply ever looks up, so the entry published under
  ## it would be unreachable and the mistake invisible.
  let parsed = parsePlatformCpuToken(token)
  if not parsed.ok or parsed.cpu == pcAny:
    raise newException(ValueError,
      "--platform-cpu '" & token & "' names no CPU family the binary cache " &
      "keys by (x86_64, aarch64, armv7, x86); an entry published under it " &
      "could never be substituted")
  $parsed.cpu

proc cacheKeysPlatform*(flags: InfraCliFlags; stateDir: string):
    PlatformTriple =
  ## The platform `repro infra cache-keys` derives for: each `--platform-*`
  ## flag that was GIVEN (an empty value included), and this host's value
  ## for the rest.
  result = bc_actions.localPlatformTriple(stateDir)
  if flags.platformCpuGiven:
    result.cpu = canonicalPlatformCpu(flags.platformCpu)
  if flags.platformOsGiven:
    if flags.platformOs.len == 0 or flags.platformOs == "unknown":
      raise newException(ValueError,
        "--platform-os must name an OS a host derives (linux, darwin, " &
        "windows); got '" & flags.platformOs & "'")
    result.os = flags.platformOs
  if flags.platformAbiGiven: result.abi = flags.platformAbi
  if flags.platformLibcGiven: result.libcVariant = flags.platformLibc

proc renderCacheKeys*(actions: seq[ProfileBuildAction];
                      platform: PlatformTriple): string =
  ## The `repro infra cache-keys` report: one block per build-action edge
  ## with the entry key an apply on `platform` looks up, the identity
  ## flags that publish under it, and the `expectedOutputDigest` that binds
  ## what the apply accepts (or a note that the edge pins none, so an apply
  ## never substitutes it: the key binds no input content). Edges whose
  ## outputs are not all under their `cwd` are listed as not substitutable,
  ## which is what the apply concludes about them too (`outputRelPaths`).
  for action in actions:
    let idy = bc_actions.buildActionCacheIdentity(action, platform)
    result.add(action.id & "\n")
    if not bc_actions.isSubstitutable(action):
      result.add("  not substitutable: an output is not under cwd\n")
      continue
    result.add("  entry-key: " & deriveCacheEntryKeyHex(idy) & "\n")
    result.add("  publish:   repro cache publish " &
      deriveCacheEntryKeyHex(idy) & " <prefix> " &
      bc_actions.publishIdentityFlags(idy).join(" ") & "\n")
    # Every substitutable edge says what binds the bytes an apply takes:
    # the key binds the edge's declaration, not what it reads, so an apply
    # substitutes only an edge that pins its digest (Binary-Caches.md
    # §"Publishing for a host that cannot build", "The entry key is an
    # address").
    if action.expectedOutputDigest.len > 0:
      result.add("  expectedOutputDigest: " & action.expectedOutputDigest &
        "\n")
    elif action.substituteOnly:
      result.add("  expectedOutputDigest: (none; an apply never " &
        "substitutes this edge and it fails as substitute-only until the " &
        "profile pins the `output-digest blake3:…` that " &
        "`repro cache publish` prints)\n")
    else:
      result.add("  expectedOutputDigest: (none; an apply never " &
        "substitutes this edge, it builds locally, until the profile pins " &
        "the `output-digest blake3:…` that `repro cache publish` prints)\n")

proc runInfraCacheKeys(flags: InfraCliFlags): int =
  ## `repro infra cache-keys [--profile P] [--state-dir D] [--platform-cpu C]
  ## [--platform-os O] [--platform-abi A] [--platform-libc L]`.
  ##
  ## Compiles the profile exactly as `plan` and `apply` do and prints, for
  ## every build-action edge, the binary-cache entry key an apply of that
  ## profile derives on the given platform (default: this host), with the
  ## `repro cache publish` flags that publish an output prefix under it.
  ## This is how a build host publishes an edge's outputs AHEAD of a host
  ## that cannot build them (Binary-Caches.md §"Publishing for a host that
  ## cannot build"): the key is a function of the edge's declaration and
  ## the consuming platform only, so it can be derived anywhere the profile
  ## compiles. Because it binds nothing the edge reads, an apply takes an
  ## entry only for an edge that pins `expectedOutputDigest`; the report
  ## says so for each edge.
  ## Nothing is applied, planned or written outside the profile-compile
  ## cache under the state directory.
  let stateDir = (if flags.stateDir.len > 0: flags.stateDir
                  else: resolveSystemStateDir())
  setStateDirOverride(stateDir)
  if systemStateRefused(stateDir, "repro infra cache-keys", create = true):
    return 1
  let profilePath = resolveProfilePath(flags, stateDir)
  if not fileExists(profilePath):
    stderr.writeLine("repro infra cache-keys: no system profile at " &
      profilePath)
    return 1
  var profileText: string
  var actions: seq[ProfileBuildAction]
  if not resolveSystemProfileText(profilePath, readFile(profilePath),
      stateDir, "repro infra cache-keys", profileText,
      planCommand = "repro infra cache-keys",
      outBuildActions = addr actions):
    return 1
  let platform = cacheKeysPlatform(flags, stateDir)
  echo "repro infra cache-keys"
  echo "  profile : " & profilePath
  echo "  platform: cpu=" & platform.cpu & " os=" & platform.os &
    " abi=" & platform.abi & " libc=" & platform.libcVariant
  if actions.len == 0:
    echo "  (the profile declares no build-action edges)"
    return 0
  stdout.write(renderCacheKeys(actions, platform))
  return 0

proc prefixRecordDirtyLines*(prefix: string): seq[string] =
  ## The lines of an installed prefix's build record
  ## (`share/repro/cross-build-info`) that say it was built from a modified
  ## tree (`-dirty`); empty when it has no record or none does. A prefix
  ## built from uncommitted changes is fine to run and is not published
  ## (Distribution-And-Packaging §5.3).
  let record = prefix / "share" / "repro" / "cross-build-info"
  if not fileExists(record):
    return
  const DirtySuffix = "-dirty"   # what `git describe --dirty` appends
  for line in readFile(record).splitLines():
    if DirtySuffix in line:
      result.add(line)

proc publishBuildForProfileEdge*(spec, mirrorRoot, targetTriple,
                                 stateDir: string): int =
  ## `repro build --publish=<profile>#<edge>` (CLI/build.md §"Publishing for
  ## an appliance"): compile `<profile>` as `cache-keys` does, find the
  ## substitute-only build-action edge `<edge>`, derive the key an apply on
  ## the consuming platform of `targetTriple` (the build host's when empty)
  ## looks it up under -- the same `buildActionCacheIdentity` derivation
  ## `cache-keys` prints -- and publish the build's install mirror there.
  ## The publication object check runs inside `publishInProcess`. Returns
  ## the exit code; 2 for a refusal about the inputs.
  const who = "repro build --publish"
  let hash = spec.rfind('#')
  if hash <= 0 or hash == spec.high:
    stderr.writeLine(who & ": expected <profile.nim>#<edge-id>, got '" &
      spec & "'")
    return 2
  let profilePath = absolutePath(spec[0 ..< hash])
  let edgeId = spec[hash + 1 .. ^1]
  if not fileExists(profilePath):
    stderr.writeLine(who & ": no system profile at " & profilePath)
    return 2
  createDir(stateDir)
  setStateDirOverride(stateDir)
  var profileText: string
  var actions: seq[ProfileBuildAction]
  if not resolveSystemProfileText(profilePath, readFile(profilePath),
      stateDir, who, profileText, planCommand = who,
      outBuildActions = addr actions):
    return 1
  var found = -1
  var ids: seq[string]
  for i, action in actions:
    ids.add(action.id)
    if action.id == edgeId: found = i
  if found < 0:
    stderr.writeLine(who & ": the profile " & profilePath & " has no " &
      "build-action edge '" & edgeId & "'; its edges: " &
      (if ids.len > 0: ids.join(", ") else: "(none)"))
    return 2
  let action = actions[found]
  if not action.substituteOnly:
    stderr.writeLine(who & ": edge '" & edgeId & "' is not substitute-only: " &
      "the host it belongs to builds it, so a producer does not publish " &
      "for it (declare it `substituteOnly` to publish for it)")
    return 2
  if not bc_actions.isSubstitutable(action):
    stderr.writeLine(who & ": edge '" & edgeId & "' is not substitutable: " &
      "an output is not under its cwd")
    return 2
  let rels = bc_actions.outputRelPaths(action)
  var prefix = ""
  for candidate in [mirrorRoot, mirrorRoot / "usr"]:
    var all = dirExists(candidate)
    for rel in rels:
      if rel.len > 0 and not (fileExists(candidate / rel) or
          dirExists(candidate / rel)):
        all = false
    if all:
      prefix = candidate
      break
  if prefix.len == 0:
    stderr.writeLine(who & ": the build's install mirror " & mirrorRoot &
      " does not hold edge '" & edgeId & "''s outputs (" & rels.join(", ") &
      ") at the mirror or under its usr/")
    return 2
  let dirty = prefixRecordDirtyLines(prefix)
  if dirty.len > 0:
    stderr.writeLine(who & ": the prefix at " & prefix & " was built from " &
      "a modified tree, and is not published (Distribution-And-Packaging " &
      "5.3); commit and build again. Its record says:\n  " &
      dirty.join("\n  "))
    return 2
  let platform =
    if targetTriple.len > 0: consumerPlatformForTarget(targetTriple)
    else: bc_actions.localPlatformTriple(stateDir)
  let idy = bc_actions.buildActionCacheIdentity(action, platform)
  let key = deriveCacheEntryKeyHex(idy)
  let keypair =
    # Unset variables (ValueError), a missing, malformed or mismatched key
    # file (AuthError), an unreadable one (IOError): each is refused by
    # name, after the build and before anything is uploaded.
    try: loadProducerKeypair()
    except CatchableError as e:
      stderr.writeLine(who & ": " & e.msg)
      return 2
  # The profile pins the bytes (`expectedOutputDigest`), and the apply
  # refuses an entry that digests otherwise, so a mismatch is refused here,
  # before the upload, rather than published as an entry nothing can use.
  # Only a well-formed pin is published under: an empty one reads as "no
  # pin" to publishInProcess, and an uppercase one is an entry the apply's
  # exact comparison never matches. Same rule as publishBuildActionOutputs.
  let pinned = action.expectedOutputDigest
  if not bc_actions.isWellFormedDigestPin(pinned):
    stderr.writeLine(who & ": edge '" & edgeId & "' pins '" & pinned &
      "', which is not a blake3:<64 lowercase hex> digest; an edge that " &
      "pins no bytes is never substituted, so nothing is published")
    return 2
  let res = publishInProcess(PublishInProcessRequest(entryKeyHex: key,
    prefixDir: prefix, identity: idy, endpoint: defaultCacheUrl(),
    keypair: keypair,
    expectedRawDigestHex: pinned.substr(bc_actions.DigestPinTagPrefix.len)))
  if not res.ok:
    if res.rawArchiveDigestHex.len > 0 and
        pinned != bc_actions.DigestPinTagPrefix & res.rawArchiveDigestHex:
      stderr.writeLine(who & ": the profile pins edge '" & edgeId & "' to " &
        pinned & ", but " & prefix & " digests to blake3:" &
        res.rawArchiveDigestHex & "; nothing is published. If this build " &
        "is the one the appliance should run, set the edge's " &
        "expectedOutputDigest to that value and publish again")
    else:
      stderr.writeLine(who & ": " & res.error)
    return (if res.statusCode == 0: 2 else: 1)
  echo "published " & key & " for " & profilePath.extractFilename & "#" &
    edgeId & " (" & platform.cpu & "/" & platform.os & "/" & platform.abi &
    "/" & platform.libcVariant & ") from " & prefix
  echo "output-digest blake3:" & res.rawArchiveDigestHex
  0

proc runInfraApply(flags: InfraCliFlags; positional: seq[string];
                   namespace = "infra"): int =
  ## The system-profile applier: `repro infra apply` and `repro system
  ## apply` (`namespace` is the word the operator typed, so the diagnostics
  ## name the command they ran and the plan command that goes with it).
  let command = "repro " & namespace & " apply"
  let planCommand = "repro " & namespace & " plan"
  let stateDir = (if flags.stateDir.len > 0: flags.stateDir
                  else: resolveSystemStateDir())
  setStateDirOverride(stateDir)
  if systemStateRefused(stateDir, command, create = true):
    return 1
  if flags.keepGenerationsGiven or flags.keepDaysGiven:
    var addOnHost = false
    when defined(linux):
      addOnHost = addon_apply.isAddonHost(stateDir)
    if not addOnHost:
      stderr.writeLine(command & ": --keep-generations and " &
        "--keep-days set an add-on host's generation retention; this host " &
        "is not an add-on host")
      return 2
  if acceptBootingRefused(flags, stateDir, command):
    return 2
  let profilePath = resolveProfilePath(flags, stateDir)
  if not fileExists(profilePath):
    stderr.writeLine(command & ": no system profile at " &
      profilePath)
    return 1
  var host: string
  if not resolveInfraHost(flags, command, host):
    return 2
  var registry: HostRegistryVerdict
  var target: SystemPlanTarget
  if not gateHostSystemManagement(flags, host, profilePath, stateDir,
      command, registry, target):
    return 1
  let originalText = readFile(profilePath)
  # M83 Phase F3: compile-then-adapt is the ONLY path; a compile
  # failure exits non-zero with a uniform actionable error.
  var profileText: string
  var profileBuildActions: seq[ProfileBuildAction]
  if not resolveSystemProfileText(profilePath, originalText, stateDir,
      command, profileText,
      planCommand = planCommand,
      outBuildActions = addr profileBuildActions, target = target):
    return 1

  var planId = flags.planId
  if planId.len == 0 and positional.len > 0:
    planId = positional[0]
  if planId.len == 0 and not flags.noPreview:
    stderr.writeLine(command & ": no plan id given; either run `" &
      planCommand & "` first and pass --plan <id>, or pass " &
      "--no-preview to compute and apply a fresh plan without preview.")
    return 2

  if not takeInfraApplyLock(stateDir, command, flags):
    return 1
  defer: releaseInfraApplyLock(stateDir)

  when defined(linux):
    # A host a conversion brought carried state to applies nothing that
    # could reach it before the restore (ReproOS Add-On Mode §11.1). The
    # library's apply refuses it too (every entry point reaches that); it
    # is asked here as well because this command writes the full host's
    # secrets before it calls the library.
    try:
      requireCarriedStateReady(parseSystemProfile(profileText))
    except ECarriedStatePending as e:
      stderr.writeLine(command & ": " & e.msg)
      return 2
    except ESystemProfileInvalid as e:
      stderr.writeLine(command & ": " & e.msg)
      return 2

  when defined(linux):
    # ReproOS add-on mode: on a host the add-on was bootstrapped on, every
    # generation is the add-on's own objects plus this profile, and the
    # ownership ledger decides what may be removed. A plain infra apply here
    # would bypass the ledger, so the apply goes through the add-on layer.
    if addon_apply.isAddonHost(stateDir):
      let nr = addon_cli.noSwapIfSecrets()
      if nr >= 0: return nr
      if profileBuildActions.len > 0:
        stderr.writeLine(command & ": this is an add-on host, and " &
          "add-on generations do not carry build actions yet; the profile " &
          "declares " & $profileBuildActions.len)
        return 2
      # The generation retention policy (§5.2): only what was given
      # overrides the default; nothing given keeps the default.
      var retention = none(addon_apply.RetentionPolicy)
      if flags.keepGenerationsGiven or flags.keepDaysGiven:
        var p = addon_apply.DefaultRetention
        if flags.keepGenerationsGiven: p.keepGenerations = flags.keepGenerations
        if flags.keepDaysGiven: p.keepDays = flags.keepDays
        retention = some(p)
      try:
        # `--plan` on an add-on host pins the add-on plan id the plan
        # printed ("add-on plan-id"); the apply refuses with EPlanStale
        # when what it observes now gives another (spec §7.1).
        let r = addon_apply.runAddonApply(addon_apply.AddonApplyOptions(
          stateDir: stateDir, hostIdentity: host, userProfileText: profileText,
          reconcileDrift: flags.reconcileDrift, planId: planId,
          acceptBooting: flags.acceptBooting, retention: retention))
        stdout.write(addon_cli.renderAddonSections(r))
        echo command & " (add-on): generation " & r.generationId &
          " (previous " & r.previousGenerationId & "), applied " &
          $r.infra.appliedCount & ", removed " & $r.removed.len &
          ", restored " & $r.restored.len
        if r.drift.len > 0:
          stderr.writeLine(command & ": " & $r.drift.len &
            " object(s) left in place as actionable drift")
          return 1
        return 0
      except EPlanStale as e:
        stderr.writeLine(command & ": " & e.msg)
        for a in e.drifted:
          stderr.writeLine("  drifted: " & a)
        return 3
      except EAddOn as e:
        stderr.writeLine(command & ": " & e.msg)
        return 2
      except addon_apply.AddonCollisionError as e:
        stderr.writeLine(command & ": " & e.msg)
        return 2
      except addon_apply.AddonDriftError as e:
        stderr.writeLine(command & ": " & e.msg)
        return 2
      except CatchableError as e:
        stderr.writeLine(command & ": " & e.msg)
        return 1

  # A host realised in full materialises the profile's secrets itself
  # (ReproOS Add-On Mode §10.3, as a full host has them): from the latest
  # envelope, through the add-on's secrets library, before any unit the
  # apply starts loads them, refusing before anything is applied when one
  # cannot be served. The units whose secrets changed are restarted after
  # the apply if it did not restart them already -- and only after an apply
  # that succeeds, so they are recorded as pending first
  # (`FullHostPendingRestartsPath`): an apply that stops early (a stale
  # plan, an apply error, drift) leaves them for the next one, which finds
  # the secrets already current and would otherwise restart nothing.
  # "Already": each pending unit's systemd invocation id is read once the
  # secrets are materialised, and a unit the apply itself restarted or
  # started (its unit file changed, `enable --now`) has a new one and runs
  # the new secrets, so it is not restarted a second time.
  var secretConsumers: seq[string]
  var invocationBefore: Table[string, string]
  when defined(linux):
    let fullProfile = parseSystemProfile(profileText)
    let layout = addon_secrets.defaultSecretsLayout()
    if fullProfile.secretFiles.len > 0 or
        addon_secrets_ops.hostHasSecrets(layout):
      let nr = addon_secrets_ops.reexecInNoSwapScope()
      if nr >= 0: return nr
      var changed: seq[string]
      try:
        changed = materialiseFullHostSecrets(layout, fullProfile.secretFiles)
      except CatchableError as e:
        stderr.writeLine(command & ": secrets: " & e.msg)
        return 1
      var units: seq[tuple[name: string; credentials: seq[string]]]
      for r in fullProfile.resources:
        if r.kind == srkSystemdSystemUnit:
          units.add((r.suName, r.suCredentials))
      secretConsumers = consumersOf(units, changed)
      if changed.len > 0:
        echo "  secrets      : materialised for " & changed.join(", ")
      when not addon_mutations.mutated("full-host-restart-forgets-pending"):
        try:
          addPendingRestarts(secretConsumers)
        except CatchableError as e:
          stderr.writeLine(command & ": secrets: recording the " &
            "units to restart failed: " & e.msg)
          return 1
      # What the boot unit re-materialises after a reboot, and the boot
      # unit itself (the one every credential-loading unit is after).
      try:
        for line in recordFullHostSecrets(fullProfile.secretFiles,
                                          reproExePath()):
          echo "  secrets      : " & line
      except CatchableError as e:
        stderr.writeLine(command & ": secrets at boot: " & e.msg)
        return 1
      # Which instance of each pending unit runs now, after the secrets
      # were materialised: one the apply starts from here on loads them.
      try:
        for u in readPendingRestarts() & secretConsumers:
          invocationBefore[u] = addon_switch.unitProperty(u, "InvocationID")
      except CatchableError as e:
        stderr.writeLine(command & ": secrets: " & e.msg)
        return 1

  var opts: ApplyOptions
  opts.stateDir = stateDir
  opts.hostIdentity = host
  opts.reproExe = reproExePath()
  opts.planId = planId
  opts.elevationMode = if flags.noElevate: emNoElevate else: emBroker
  opts.forceBroker = getEnv(ForceBrokerEnvVar).len > 0
  opts.noPreview = flags.noPreview
  opts.acceptPasswdDestroy = flags.acceptPasswdDestroy
  # Windows-System-Resources Phase G + CLI-wiring: attach the action-
  # edge dispatcher closure + the profile's ``buildActions`` seq. The
  # apply driver's ``dispatchBuildActions`` step dispatches each entry
  # through ``runBuild`` + the elevation broker hook
  # (``mkInfraApplyBrokerSpawn``). A profile with no action edges
  # leaves ``buildActions`` empty and the dispatcher is never consulted.
  attachBuildActionDispatcher(opts, profileBuildActions, stateDir)

  # Read BEFORE the apply commits a generation: afterwards the current
  # generation is this run's own.
  let hostNote = recordedHostNote(stateDir, host)
  var applyResult: ApplyResult
  try:
    applyResult = runInfraApply(profileText, opts)
  except EPlanStale as e:
    stderr.writeLine(command & ": " & e.msg)
    for a in e.drifted:
      stderr.writeLine("  drifted: " & a)
    return 3
  except EPasswdDestroy as e:
    stderr.writeLine(command & ": " & e.msg)
    return 1
  except EInfra as e:
    stderr.writeLine(command & ": " & e.msg)
    return 1

  echo command
  echo "  plan-id      : " & applyResult.planId
  echo "  host         : " & host
  echo "  registry     : " & describeRegistry(registry)
  echo "  system       : " & describeSystemTarget(target)
  if hostNote.len > 0:
    echo "  note         : " & hostNote
  echo "  generation   : " & applyResult.generationId
  echo "  applied      : " & $applyResult.appliedCount
  echo "  no-op        : " & $applyResult.noOpCount
  if applyResult.skippedCount > 0:
    echo "  skipped      : " & $applyResult.skippedCount &
      " (privileged; not elevated)"
  if applyResult.driftCount > 0:
    echo "  drift        : " & $applyResult.driftCount &
      " (fail-closed; re-plan)"
  if applyResult.errorCount > 0:
    echo "  errors       : " & $applyResult.errorCount
  echo "  broker used  : " & $applyResult.usedBroker &
    " (launches: " & $applyResult.brokerLaunchCount & ")"
  echo "  audit log    : " & applyResult.auditLogPath
  if applyResult.liveJudged.len > 0:
    # What the carried-state live check read from systemd (§11.1).
    echo "  live check   : " & applyResult.liveJudged.join(" ")
  if applyResult.restartNeeded:
    echo "  NOTE: a reboot is required to finish one or more changes; " &
      "Reprobuild does not auto-reboot."
  for d in applyResult.diagnostics:
    echo "  - " & d
  if applyResult.driftCount > 0 or applyResult.errorCount > 0:
    return 1
  # A unit whose secrets changed reads them only at start: restart it if
  # it runs, and start it again if it has failed -- a consumer whose
  # credential was missing (the boot's secrets step deferred to this
  # apply) fails, and `try-restart` would leave it failed
  # (``restartForChangedSecrets``, A12 round-2 review); a unit that is
  # merely stopped stays stopped. Not a unit the apply has already
  # restarted or started since the secrets were materialised (its
  # invocation id changed, see above): it runs them. This apply's
  # consumers and every one an earlier, unsuccessful apply left pending; a
  # pending unit the profile no longer declares is dropped (it is not
  # running this profile's secrets any more). What is restarted leaves the
  # record; what fails stays in it for the next apply.
  when defined(linux):
    var pending = secretConsumers
    try:
      pending = readPendingRestarts() & secretConsumers
    except CatchableError as e:
      stderr.writeLine(command & ": secrets: " & e.msg)
      return 1
    pending.sort()
    pending = pending.deduplicate(isSorted = true)
    var declared: HashSet[string]
    for r in parseSystemProfile(profileText).resources:
      if r.kind == srkSystemdSystemUnit: declared.incl r.suName
    var left: seq[string]
    var failed = ""
    for unit in pending:
      if unit notin declared: continue
      if failed.len > 0:
        left.add(unit)
        continue
      try:
        let current = addon_switch.unitProperty(unit, "InvocationID")
        if unit in invocationBefore and current.len > 0 and
            current != invocationBefore[unit] and
            addon_switch.unitIsActive(unit):
          echo "  restarted    : " & unit & " (by the apply, after its " &
            "secrets changed)"
        elif addon_switch.restartForChangedSecrets(unit):
          echo "  restarted    : " & unit & " (it had failed; its secrets " &
            "changed)"
        else:
          echo "  restarted    : " & unit & " (its secrets changed; if it runs)"
      except CatchableError as e:
        failed = "restarting " & unit & " for its changed secrets failed: " &
          e.msg
        left.add(unit)
    try:
      writePendingRestarts(left)
    except CatchableError as e:
      stderr.writeLine(command & ": secrets: " & e.msg)
      return 1
    if failed.len > 0:
      stderr.writeLine(command & ": " & failed)
      return 1
  if applyResult.skippedCount > 0:
    # Partial success — the non-privileged subset applied, the
    # privileged ones were skipped.
    return 4
  return 0

# ---------------------------------------------------------------------------
# repro system audit
# ---------------------------------------------------------------------------

proc runSystemAudit(flags: InfraCliFlags; positional: seq[string]): int =
  let stateDir = (if flags.stateDir.len > 0: flags.stateDir
                  else: resolveSystemStateDir())
  setStateDirOverride(stateDir)
  if systemStateRefused(stateDir, "repro system audit", create = false):
    return 1
  var generationId =
    if positional.len > 0: positional[0]
    else: readCurrentGenerationId(stateDir)
  if generationId.len == 0:
    stderr.writeLine("repro system audit: no current system generation " &
      "(run `repro system apply` first).")
    return 1
  # An id that names no generation is refused, so a mistyped id does not
  # read as a generation whose apply logged nothing (spec/CLI/system/
  # audit.md, "Exit Codes"; reprobuild-pm issue 2026-11-17-system-audit-
  # unknown-generation-reads-as-empty-log). A generation that exists but
  # has no `apply.log` is still reported, as zero records, and says so
  # (`logExists`, "(no log file)"): its apply had nothing to log, or died
  # before its first record.
  if not generationDirExists(stateDir, generationId):
    stderr.writeLine("repro system audit: no system generation '" &
      generationId & "' under " & generationsRoot(stateDir) &
      " (`repro system history` lists the committed ones).")
    return 1
  let logPath = applyLogPath(stateDir, generationId)
  let logExists = fileExists(extendedPath(logPath))
  let auditResult = readAuditLog(logPath)
  if flags.json:
    var records = newJArray()
    var liveStateRecords = 0
    var buildActionRecords = 0
    for rec in auditResult.records:
      if rec.isBuildActionRecord(): inc buildActionRecords
      else: inc liveStateRecords
      records.add(%*{"timestamp": rec.timestamp,
        "time": $fromUnix(rec.timestamp).utc(), "outcome": rec.outcome,
        "recordClass": rec.recordClass, "operationKind": rec.operationKind,
        "resourceAddress": rec.resourceAddress,
        "fingerprint": rec.fingerprintHex, "preDigest": rec.preDigestHex,
        "postDigest": rec.postDigestHex, "diagnostic": rec.diagnostic,
        "restartNeeded": rec.restartNeeded})
    echo pretty(%*{"schemaId": SystemAuditJsonSchema,
      "generation": generationId, "log": logPath, "logExists": logExists,
      "liveStateRecords": liveStateRecords,
      "buildActionRecords": buildActionRecords,
      "truncatedTail": auditResult.truncatedTail, "records": records})
    return 0
  echo "repro system audit"
  echo "  generation : " & generationId
  echo "  log        : " & logPath & (if logExists: "" else: " (no log file)")
  echo "  records    : " & $auditResult.records.len
  # Break the count down by population. An apply converges live-state
  # resources AND build-action edges; the summary counters pool them,
  # so the audit view states each half explicitly rather than leaving
  # a reader to guess which resources a number refers to.
  var liveStateRecords = 0
  var buildActionRecords = 0
  for rec in auditResult.records:
    if rec.isBuildActionRecord(): inc buildActionRecords
    else: inc liveStateRecords
  echo "    live-state   : " & $liveStateRecords
  echo "    build-action : " & $buildActionRecords
  for rec in auditResult.records:
    let ts = $fromUnix(rec.timestamp).utc()
    echo "  [" & ts & "] " & rec.outcome & "  " & rec.recordClass &
      "  " & rec.operationKind & "  " & rec.resourceAddress
    if rec.fingerprintHex.len > 0:
      echo "      fingerprint " & rec.fingerprintHex
    if rec.diagnostic.len > 0:
      echo "      " & rec.diagnostic
    if rec.restartNeeded:
      echo "      (reboot required)"
  if auditResult.truncatedTail:
    echo "  WARNING: the log ends with a truncated record (an apply " &
      "was interrupted); the records above are intact."
  return 0

# ===========================================================================
# repro system add / remove / list / why / sync / history / rollback
# (M69 Phase B — the system-scope analogue of the M60-M64 home commands).
#
# `add` / `remove` edit `system.nim` through the formatting-preserving
# structural editor (`repro_infra/intent.nim`); `list` / `why` query
# the parsed profile; `sync` drives the Phase-A `repro infra apply`
# path; `history` enumerates the RBSG generation envelopes; `rollback`
# re-applies a prior generation.
# ===========================================================================

proc systemProfilePathOrCreate(flags: InfraCliFlags;
                               stateDir: string): string =
  ## The `system.nim` path. `repro system add` may target a file that
  ## does not exist yet — the editor creates it on first add.
  if flags.profilePath.len > 0: flags.profilePath
  else: systemProfilePath(stateDir)

proc buildResourceFromArgs(kindTag: string;
                           fieldArgs: openArray[string]): SystemResource =
  ## Build a `SystemResource` from `repro system add <kind> key=value
  ## ...` positional arguments. Reuses the Phase-A `parseSystemProfile`
  ## parser by rendering the arguments into a single stanza and
  ## parsing it — so `add` and a hand-authored stanza go through the
  ## SAME validation, and a list field (`workloads=[a,b]`) parses
  ## identically.
  var stanza = kindTag & " {\n"
  for fa in fieldArgs:
    let eq = fa.find('=')
    if eq <= 0:
      raise newException(ValueError,
        "expected key=value, got '" & fa & "'")
    let key = fa[0 ..< eq].strip()
    let raw = fa[eq + 1 .. ^1]
    # A list literal or a bool/identifier passes through verbatim; a
    # bare string is quoted so the parser unquotes it back.
    let rendered =
      if raw.startsWith("["): raw
      elif raw.toLowerAscii() in ["true", "false"]: raw
      elif key in ["kind", "startType", "state"]: raw
      else: "\"" & raw & "\""
    stanza.add("  " & key & " = " & rendered & "\n")
  stanza.add("}\n")
  let parsed = parseSystemProfile(stanza)
  if parsed.resources.len != 1:
    raise newException(ValueError,
      "internal: add stanza did not parse to exactly one resource")
  parsed.resources[0]

proc runSystemAdd(flags: InfraCliFlags; positional: seq[string]): int =
  let stateDir = (if flags.stateDir.len > 0: flags.stateDir
                  else: resolveSystemStateDir())
  setStateDirOverride(stateDir)
  if systemStateRefused(stateDir, "repro system add", create = true):
    return 1
  if positional.len == 0:
    stderr.writeLine("usage: repro system add <kind> key=value ...")
    return 2
  let kindTag = positional[0]
  let fieldArgs = if positional.len > 1: positional[1 .. ^1] else: @[]
  let resource = buildResourceFromArgs(kindTag, fieldArgs)
  let profilePath = systemProfilePathOrCreate(flags, stateDir)
  # Create an empty profile file on first add so the editor has a
  # document to splice into.
  if not fileExists(profilePath):
    let parent = parentDir(profilePath)
    if parent.len > 0: createDir(parent)
    writeFile(profilePath, "")
  var doc = loadSystemIntent(profilePath)
  addResource(doc, resource)
  writeSystemIntent(doc)
  echo "repro system add"
  echo "  profile  : " & profilePath
  echo "  added    : " & $resource.kind & "  " & resource.address
  echo "  apply with: repro system sync"
  return 0

proc runSystemRemove(flags: InfraCliFlags; positional: seq[string]): int =
  let stateDir = (if flags.stateDir.len > 0: flags.stateDir
                  else: resolveSystemStateDir())
  setStateDirOverride(stateDir)
  if systemStateRefused(stateDir, "repro system remove", create = true):
    return 1
  if positional.len == 0:
    stderr.writeLine("usage: repro system remove <address>")
    return 2
  let address = positional[0]
  let profilePath = systemProfilePathOrCreate(flags, stateDir)
  if not fileExists(profilePath):
    stderr.writeLine("repro system remove: no system profile at " &
      profilePath)
    return 1
  var doc = loadSystemIntent(profilePath)
  if not removeResource(doc, address):
    stderr.writeLine("repro system remove: no resource with address '" &
      address & "' in " & profilePath)
    return 1
  writeSystemIntent(doc)
  echo "repro system remove"
  echo "  profile  : " & profilePath
  echo "  removed  : " & address
  echo "  apply with: repro system sync"
  return 0

proc runSystemList(flags: InfraCliFlags): int =
  let stateDir = (if flags.stateDir.len > 0: flags.stateDir
                  else: resolveSystemStateDir())
  setStateDirOverride(stateDir)
  if systemStateRefused(stateDir, "repro system list", create = false):
    return 1
  let profilePath = systemProfilePathOrCreate(flags, stateDir)
  if not fileExists(profilePath):
    if flags.json:
      echo pretty(%*{"schemaId": SystemListJsonSchema,
        "profile": profilePath, "exists": false, "resources": newJArray()})
      return 0
    echo "repro system list"
    echo "  (no system profile at " & profilePath & ")"
    return 0
  let profile = parseSystemProfile(readFile(profilePath))
  if flags.json:
    var resources = newJArray()
    for r in profile.resources:
      resources.add(%*{"kind": $r.kind, "address": r.address})
    echo pretty(%*{"schemaId": SystemListJsonSchema, "profile": profilePath,
      "exists": true, "resources": resources})
    return 0
  echo "repro system list"
  echo "  profile   : " & profilePath
  echo "  resources : " & $profile.resources.len
  for r in profile.resources:
    echo "  - " & $r.kind & "  " & r.address
  return 0

proc runSystemWhy(flags: InfraCliFlags; positional: seq[string]): int =
  let stateDir = (if flags.stateDir.len > 0: flags.stateDir
                  else: resolveSystemStateDir())
  setStateDirOverride(stateDir)
  if systemStateRefused(stateDir, "repro system why", create = false):
    return 1
  if positional.len == 0:
    stderr.writeLine("usage: repro system why <address>")
    return 2
  let address = positional[0]
  let profilePath = systemProfilePathOrCreate(flags, stateDir)
  if not fileExists(profilePath):
    stderr.writeLine("repro system why: no system profile at " &
      profilePath)
    return 1
  let profile = parseSystemProfile(readFile(profilePath))
  for r in profile.resources:
    if r.address == address:
      echo "repro system why " & address
      echo "  declared in : " & profilePath
      echo "  kind        : " & $r.kind
      echo "  target      : " & realWorldIdentity(r)
      echo "  destructive rollback: " & $isDestructiveRollback(r)
      let op = toPrivilegedOperation(r)
      echo "  privileged  : " & $requiresElevation(op.kind) &
        " (a system-scope resource — applied through the elevation broker)"
      return 0
  stderr.writeLine("repro system why: no resource with address '" &
    address & "' in " & profilePath)
  return 1

proc runSystemSync(flags: InfraCliFlags): int =
  ## `repro system sync` — apply the current `system.nim`. Drives the
  ## Phase-A `repro infra apply` path with a fresh plan (no preview),
  ## the system-scope analogue of `repro home apply`.
  let stateDir = (if flags.stateDir.len > 0: flags.stateDir
                  else: resolveSystemStateDir())
  setStateDirOverride(stateDir)
  if systemStateRefused(stateDir, "repro system sync", create = true):
    return 1
  let profilePath = systemProfilePathOrCreate(flags, stateDir)
  if not fileExists(profilePath):
    stderr.writeLine("repro system sync: no system profile at " &
      profilePath)
    return 1
  var host: string
  if not resolveInfraHost(flags, "repro system sync", host):
    return 2
  var registry: HostRegistryVerdict
  var target: SystemPlanTarget
  if not gateHostSystemManagement(flags, host, profilePath, stateDir,
      "repro system sync", registry, target):
    return 1
  let originalText = readFile(profilePath)
  # M83 Phase F3: compile-then-adapt is the ONLY path; a compile
  # failure exits non-zero with a uniform actionable error.
  var profileText: string
  var profileBuildActions: seq[ProfileBuildAction]
  if not resolveSystemProfileText(profilePath, originalText, stateDir,
      "repro system sync", profileText,
      planCommand = "repro infra plan",
      outBuildActions = addr profileBuildActions, target = target):
    return 1
  if not takeInfraApplyLock(stateDir, "repro system sync", flags):
    return 1
  defer: releaseInfraApplyLock(stateDir)
  # M82 Phase C: surface plan-time drift BEFORE the apply runs. `sync`
  # has `--no-preview` baked in, so we synthesize the same drift output
  # the explicit `infra plan` flow prints; the apply itself then
  # proceeds (drift is REPORTED, not blocking).
  let driftPreview = producePlan(profileText, host,
    opts = PlannerOptions(stateDir: stateDir,
                          acceptDrift: flags.acceptDrift))
  let driftText = renderDriftFindings(driftPreview.driftFindings)
  if driftText.len > 0:
    echo driftText
    echo ""
  var opts: ApplyOptions
  opts.stateDir = stateDir
  opts.hostIdentity = host
  opts.reproExe = reproExePath()
  opts.planId = ""
  opts.elevationMode = if flags.noElevate: emNoElevate else: emBroker
  opts.forceBroker = getEnv(ForceBrokerEnvVar).len > 0
  opts.noPreview = true
  opts.acceptPasswdDestroy = flags.acceptPasswdDestroy
  # Windows-System-Resources Phase G + CLI-wiring: same action-edge
  # attachment as ``repro infra apply``. ``repro system sync`` is the
  # other CLI surface that drives ``runInfraApply``; both seams must
  # populate ``opts.buildActions`` so a profile that mixes live-state
  # and action-edge resources dispatches both halves correctly.
  attachBuildActionDispatcher(opts, profileBuildActions, stateDir)
  let hostNote = recordedHostNote(stateDir, host)
  var applyResult: ApplyResult
  try:
    applyResult = runInfraApply(profileText, opts)
  except EInfra as e:
    stderr.writeLine("repro system sync: " & e.msg)
    return 1
  echo "repro system sync"
  echo "  host         : " & host
  echo "  registry     : " & describeRegistry(registry)
  echo "  system       : " & describeSystemTarget(target)
  if hostNote.len > 0:
    echo "  note         : " & hostNote
  echo "  generation   : " & applyResult.generationId
  echo "  applied      : " & $applyResult.appliedCount
  echo "  no-op        : " & $applyResult.noOpCount
  if applyResult.skippedCount > 0:
    echo "  skipped      : " & $applyResult.skippedCount &
      " (privileged; not elevated)"
  if applyResult.driftCount > 0:
    echo "  drift        : " & $applyResult.driftCount &
      " (fail-closed; re-plan)"
  if applyResult.errorCount > 0:
    echo "  errors       : " & $applyResult.errorCount
  echo "  broker used  : " & $applyResult.usedBroker &
    " (launches: " & $applyResult.brokerLaunchCount & ")"
  echo "  audit log    : " & applyResult.auditLogPath
  if applyResult.liveJudged.len > 0:
    # What the carried-state live check read from systemd (§11.1).
    echo "  live check   : " & applyResult.liveJudged.join(" ")
  if applyResult.restartNeeded:
    echo "  NOTE: a reboot is required to finish one or more changes; " &
      "Reprobuild does not auto-reboot."
  for d in applyResult.diagnostics:
    echo "  - " & d
  if applyResult.driftCount > 0 or applyResult.errorCount > 0:
    return 1
  if applyResult.skippedCount > 0:
    return 4
  return 0

proc runSystemHistory(flags: InfraCliFlags): int =
  ## `repro system history` — list the system-scope generations, the
  ## M62 `repro home history` analogue at system scope.
  let stateDir = (if flags.stateDir.len > 0: flags.stateDir
                  else: resolveSystemStateDir())
  setStateDirOverride(stateDir)
  if systemStateRefused(stateDir, "repro system history", create = false):
    return 1
  let generations = enumerateSystemGenerations(stateDir)
  if flags.json:
    var gens = newJArray()
    for rec in generations:
      let e = rec.envelope
      gens.add(%*{"generationId": rec.generationId,
        "activationTimestamp": e.activationTimestamp,
        "activationTime": $fromUnix(e.activationTimestamp).utc(),
        "active": rec.isActive, "host": e.hostIdentity, "planId": e.planId,
        "profileDigest": e.profileDigestHex, "appliedCount": e.appliedCount,
        "noOpCount": e.noOpCount,
        "previousGenerationId": e.previousGenerationId})
    echo pretty(%*{"schemaId": SystemHistoryJsonSchema,
      "stateDir": stateDir, "generations": gens})
    return 0
  echo "repro system history"
  echo "  state-dir   : " & stateDir
  echo "  generations : " & $generations.len
  for rec in generations:
    let ts = $fromUnix(rec.envelope.activationTimestamp).utc()
    let marker = if rec.isActive: "* " else: "  "
    echo "  " & marker & rec.generationId & "  [" & ts & "]  " &
      "applied=" & $rec.envelope.appliedCount &
      " no-op=" & $rec.envelope.noOpCount &
      " host=" & rec.envelope.hostIdentity
  if generations.len == 0:
    echo "  (no system generations — run `repro system sync` first)"
  return 0

proc runSystemRollbackCmd(flags: InfraCliFlags; positional: seq[string]): int =
  ## `repro system rollback [<generation-id>]` — the M64 home-rollback
  ## analogue at system scope. Re-applies a prior generation's
  ## `system.nim` and actively reverts resources the active generation
  ## added that the target does not declare.
  let stateDir = (if flags.stateDir.len > 0: flags.stateDir
                  else: resolveSystemStateDir())
  setStateDirOverride(stateDir)
  if systemStateRefused(stateDir, "repro system rollback", create = true):
    return 1
  # The add-on's rollback (`addon_cli.runAddonRollbackCommand`) is the only
  # one `--accept-booting` means anything to; the dispatcher sends an
  # add-on host there, so here it is refused, as `plan` and `apply` refuse
  # it (§13 decision 201).
  const refuseBooting =
    when defined(linux):
      not addon_mutations.mutated("system-rollback-accept-booting-not-refused")
    else: true
  if refuseBooting and
      acceptBootingRefused(flags, stateDir, "repro system rollback"):
    return 2
  var targetId = flags.generationId
  if targetId.len == 0 and positional.len > 0:
    targetId = positional[0]
  # A rollback re-applies a generation's system profile, so a host whose
  # system the registry says is managed elsewhere is refused exactly as
  # `repro infra apply` refuses it (GM10). The registry is resolved against
  # the system profile path even when that file does not exist: the rollback
  # reads the generation's copy, but the configuration it belongs to is the
  # directory `--profile` (or the state dir's default) names.
  var host: string
  if not resolveInfraHost(flags, "repro system rollback", host):
    return 2
  var registry: HostRegistryVerdict
  # The rollback re-applies a recorded generation, so it needs the gate's
  # refusals (managed elsewhere, mode mismatch) but not its selection.
  var unusedTarget: SystemPlanTarget
  if not gateHostSystemManagement(flags, host,
      systemProfilePathOrCreate(flags, stateDir), stateDir,
      "repro system rollback", registry, unusedTarget):
    return 1
  let hostNote = recordedHostNote(stateDir, host)
  if not takeInfraApplyLock(stateDir, "repro system rollback", flags):
    return 1
  defer: releaseInfraApplyLock(stateDir)
  var opts: SystemRollbackOptions
  opts.stateDir = stateDir
  opts.hostIdentity = host
  opts.reproExe = reproExePath()
  opts.targetGenerationId = targetId
  opts.acceptFeatureDestroy = flags.acceptFeatureDestroy
  opts.acceptPasswdDestroy = flags.acceptPasswdDestroy
  opts.reconcileDrift = flags.reconcileDrift
  opts.forceBroker = getEnv(ForceBrokerEnvVar).len > 0
  var outcome: SystemRollbackOutcome
  try:
    outcome = runSystemRollback(opts)
  except EFeatureDestroy as e:
    stderr.writeLine("repro system rollback: " & e.msg)
    return 1
  except EPasswdDestroy as e:
    stderr.writeLine("repro system rollback: " & e.msg)
    return 1
  except EPlanStale as e:
    # System-scope rollback always confirms drift: a drifted resource
    # blocks the rollback unless `--reconcile-drift` is passed.
    stderr.writeLine("repro system rollback: " & $e.drifted.len &
      " resource(s) drifted since the target generation was applied; " &
      "system-scope rollback requires explicit confirmation — re-run " &
      "with --reconcile-drift to overwrite the drift.")
    for a in e.drifted:
      stderr.writeLine("  drifted: " & a)
    return 3
  except EInfra as e:
    stderr.writeLine("repro system rollback: " & e.msg)
    return 1
  echo "repro system rollback"
  echo "  host            : " & host
  if hostNote.len > 0:
    echo "  note            : " & hostNote
  echo "  from generation : " & outcome.fromGenerationId
  echo "  to generation   : " & outcome.toGenerationId
  echo "  new generation  : " & outcome.apply.generationId
  echo "  applied         : " & $outcome.appliedCount
  echo "  no-op           : " & $outcome.noOpCount
  if outcome.driftedAddresses.len > 0:
    echo "  reconciled drift: " & $outcome.driftedAddresses.len &
      " resource(s) (--reconcile-drift)"
  echo "  broker used     : " & $outcome.apply.usedBroker &
    " (launches: " & $outcome.apply.brokerLaunchCount & ")"
  if outcome.apply.errorCount > 0:
    echo "  errors          : " & $outcome.apply.errorCount
    return 1
  return 0

# ---------------------------------------------------------------------------
# Dispatch.
# ---------------------------------------------------------------------------

proc installRootOptionsOf*(c: ReproCommandLineInfraInstallRoot):
    InstallRootOptions =
  ## What ``repro infra install-root`` was given, its command line parsed
  ## from repro's description (``repro_cli_support/cli_description``, which
  ## holds the defaults: ``/mnt``, ``/``, ``reproos``).
  InstallRootOptions(target: c.target, source: c.source, device: c.device,
    diskoSource: c.disko, hostName: c.hostname, kernelSource: c.kernel,
    initrdSource: c.initrd, skipRsync: c.noRsync, skipGrub: c.noGrub,
    skipFstab: c.noFstab, extraExcludes: c.exclude, dryRun: c.dryRun)

proc runInfraInstallRootCli(c: ReproCommandLineInfraInstallRoot): int =
  ## ``repro infra install-root --target /mnt --device /dev/vda``.
  ##
  ## M9.R.41: install-time root-mirror.  Distinct from ``repro infra
  ## apply``: it does NOT reconcile a system profile in place — it
  ## materialises a content-addressed REPLICA of the live root onto a
  ## freshly-formatted target, then generates the target-side fstab +
  ## installs GRUB.  Used by the M9.R.18 reproos-installer's Phase 5
  ## driver to close the install -> boot loop.
  let loader: DiskoLoader = proc(path: string): DiskPlanOutcome =
    loadDiskoFromSource(path)
  let outcome = runInstallRoot(installRootOptionsOf(c), loader)
  if outcome.failure:
    stderr.writeLine("repro infra install-root: " & outcome.failureMsg)
    case outcome.failureKind
    of irfMissingTarget, irfMissingSource: return 2
    of irfRsyncFailed, irfGrubInstallFailed,
       irfFstabWriteFailed, irfGrubCfgWriteFailed,
       irfDiskoLoadFailed, irfBootArtifactMissing: return 1
  echo "repro infra install-root"
  echo "  rsync exit       : " & $outcome.rsyncExitCode
  echo "  mount entries    : " & $outcome.mountPlan.len
  for (dev, mp) in outcome.mountPlan:
    let shown = if mp.len == 0: "/" else: mp
    echo "    " & dev & "  ->  " & shown
  if outcome.fstabPath.len > 0:
    echo "  fstab            : " & outcome.fstabPath
  if outcome.grubCfgPath.len > 0:
    echo "  grub.cfg         : " & outcome.grubCfgPath
  echo "  grub-install exit: " & $outcome.grubInstallExit
  return 0

# ---------------------------------------------------------------------------
# repro infra image (ReproOS Add-On Mode §6.5.2)
# ---------------------------------------------------------------------------

proc imageCompileStateDir(): string =
  ## Where `repro infra image` keeps its profile-compile cache: per user, so
  ## the command needs no privilege (the system state directory is root's).
  let xdg = getEnv("XDG_CACHE_HOME")
  (if xdg.len > 0: xdg else: getHomeDir() / ".cache") / "reprobuild" /
    "infra-image" / "state"

proc compileForTarget*(command, host, profilePath, homeProfileDir,
                       arch: string; outText: var string;
                       outBaseOs: var BaseOsIntent): bool =
  ## Compile `profilePath` for `host` as an add-on target on ANOTHER machine
  ## (the image's, or the SSH target's): the registry may not say the host
  ## is managed elsewhere and a declared mode must be `addOn`; the running
  ## machine's base is not observed. Runtime predicates see the target's
  ## architecture (`arch`, an add-on arch, or "" for this machine's).
  let stateDir = imageCompileStateDir()
  createDir(stateDir)
  var verdict: HostRegistryVerdict
  try:
    verdict = readHostRegistry(resolveHostRegistryPath(homeProfileDir,
      profilePath), host, stateDir)
  except EHostRegistry as e:
    stderr.writeLine(command & ": " & e.msg)
    return false
  let refusal = managedElsewhereRefusal(verdict, command)
  if refusal.len > 0:
    stderr.writeLine(refusal)
    return false
  if verdict.management.declared and verdict.management.spelled and
      verdict.management.mode != mmAddOn:
    stderr.writeLine(command & ": the host registry declares " & host &
      "'s system as " & $verdict.management.mode & ", not addOn; " &
      "nothing was built")
    return false
  var activities = initHashSet[string]()
  for a in verdict.management.systemActivities: activities.incl a
  var target = systemPlanTarget(host, activities, srAddOnDebian)
  target.facts.platform = "linux"
  case arch
  of "amd64": target.facts.arch = "x86_64"
  of "arm64": target.facts.arch = "arm64"
  of "armhf": target.facts.arch = "arm32"
  else: discard
  let outcome = compileAndAdaptSystemProfile(profilePath, stateDir, target)
  if not outcome.compiled:
    stderr.writeLine(command & ": " & profilePath & ": " &
      (if outcome.adaptError.len > 0: outcome.adaptError
       else: outcome.compileError))
    return false
  outText = outcome.text
  outBaseOs = outcome.baseOs
  true

when not defined(linux):
  proc runInfraImageCli(c: ReproCommandLineInfraImage): int =
    stderr.writeLine("repro infra image: synthesising an add-on host image " &
      "runs on Linux only (it writes ext4 and FAT filesystems and runs the " &
      "add-on's assembly)")
    2
else:
  proc runInfraImageCli(c: ReproCommandLineInfraImage): int =
    ## `repro infra image ...`, its command line parsed from repro's
    ## description (`repro_cli_support/cli_description`).
    var o = InfraImageOptions(compress: c.compress,
      addonBinary: c.addonBinary, addonSha256: c.addonSha256.toLowerAscii(),
      output: c.output, debCache: c.debCache, workDir: c.workDir,
      keepWork: c.keepWork, assemblyTimeoutSec: c.assemblyTimeout)
    let host = c.host.get("")
    let hostGiven = c.host.isSome
    let profile = c.profile
    let homeDir = c.homeProfileDir
    let required = [("--profile", profile), ("--addon-binary", o.addonBinary),
                    ("--addon-sha256", o.addonSha256), ("--output", o.output)]
    for (name, v) in required:
      if v.len == 0: raise newException(ValueError, name & " is required")
    try:
      o.host = selectHost(host, hostGiven).name
    except EHostIdentity as e:
      stderr.writeLine("repro infra image: " & e.msg)
      return 2
    if not fileExists(profile):
      stderr.writeLine("repro infra image: no system profile at " & profile)
      return 1
    o.profilePath = profile.absolutePath
    o.profileDir = o.profilePath.parentDir
    # The section is read first, without the target's arch (it names it).
    var probeText: string
    var baseOs: BaseOsIntent
    if not compileForTarget("repro infra image", o.host, o.profilePath, homeDir,
                            "", probeText, baseOs):
      return 1
    if not baseOs.declared:
      stderr.writeLine("repro infra image: EBaseOsUndeclared: " & profile &
        " declares no baseOs: section; nothing was built")
      return 1
    if not compileForTarget("repro infra image", o.host, o.profilePath, homeDir,
                            baseOs.arch, o.profileText, o.baseOs):
      return 1
    o.log = proc(line: string) = stderr.writeLine("repro infra image: " & line)
    try:
      let r = synthesiseImage(o)
      echo "repro infra image"
      echo "  host     : " & o.host
      echo "  upstream : " & o.baseOs.image & " (sha256 " & o.baseOs.sha256 & ")"
      echo "  output   : " & r.output
      echo "  sha256   : " & r.outputSha256
      echo "  manifest : " & r.manifestPath
      echo "  plan     : " & r.assembly.planDigest
      echo "  current  : " & r.assembly.generationId
      for p in r.assembly.storePrefixes: echo "  store    : " & p
      return 0
    except EInfraImage as e:
      stderr.writeLine("repro infra image: " & e.msg)
      return 1

proc runInfraCommand*(conf: ReproCommandLineInfra): int =
  ## `repro infra <subcommand>`, its command line parsed from repro's
  ## description (`repro_cli_support/cli_description`).
  let sub = case conf.command
    of ReproCommandLineInfraCommand.plan: "plan"
    of ReproCommandLineInfraCommand.apply: "apply"
    of ReproCommandLineInfraCommand.cacheKeys: "cache-keys"
    of ReproCommandLineInfraCommand.installRoot: "install-root"
    of ReproCommandLineInfraCommand.image: "image"
  try:
    case conf.command
    of ReproCommandLineInfraCommand.plan:
      return runInfraPlan(infraFlagsOf(conf.plan))
    of ReproCommandLineInfraCommand.apply:
      let c = conf.apply
      return runInfraApply(infraFlagsOf(c),
        (if c.planId.len > 0: @[c.planId] else: @[]))
    of ReproCommandLineInfraCommand.cacheKeys:
      return runInfraCacheKeys(infraFlagsOf(conf.cacheKeys))
    of ReproCommandLineInfraCommand.installRoot:
      return runInfraInstallRootCli(conf.installRoot)
    of ReproCommandLineInfraCommand.image:
      return runInfraImageCli(conf.image)
  except ValueError as e:
    stderr.writeLine("repro infra " & sub & ": " & e.msg)
    return 2
  except CatchableError as e:
    stderr.writeLine("repro infra " & sub & ": error: " & e.msg)
    return 1

proc runInfraCommand*(args: seq[string]): int =
  ## ``repro infra <args>`` in this process, through the generated parser.
  runReproArgs(@["infra"] & args, proc (c: ReproCommandLine): int =
    runInfraCommand(c.infra))

proc runSystemAddonCommand*(conf: ReproCommandLineSystem;
                            argv: seq[string]): int =
  ## ``repro system addon|state|secret|adopt ...``: the add-on's own command
  ## line (``repro_infra/addon_command_line``, which the static add-on
  ## binary parses too), mounted in repro's description. repro's parser has
  ## accepted ``argv`` (repro's whole command line); the words after the
  ## mount point go to the add-on's generated parser
  ## (``addon_cli.runAddonArgs``), which reads them from the same
  ## declarations into the add-on's typed configuration.
  type Sub = ReproCommandLineSystemCommand
  let sub = case conf.command
    of Sub.state: "state"
    of Sub.secret: "secret"
    of Sub.adopt: "adopt"
    else: "addon"
  try:
    when defined(linux):
      let words = reproWordsAfterMount(argv, ["system", sub])
      case conf.command
      of Sub.state:
        # `repro system state <verb>`: the declared state set (ReproOS Add-On
        # Mode §11.1). A restore runs on a host realised in full after a
        # conversion, so the verbs answer on every Linux host, not only an
        # add-on one.
        return addon_cli.runAddonArgs(@["system", "addon", "state"] & words)
      of Sub.secret:
        # `repro system secret put --service S --name N [--target T]`: an
        # add-on host's verb is `repro system addon secret put`, which this
        # hands over to; a host realised in full seals into its one envelope
        # (`full_host_secrets`), materialised by the next `repro infra apply`
        # and, after a reboot, by `repro system secret materialise --boot`
        # (the boot unit that apply installs).
        case conf.secret.command
        of ReproCommandLineSystemSecretCommand.materialise:
          return runFullHostSecretMaterialiseCommand(
            conf.secret.materialise.boot)
        of ReproCommandLineSystemSecretCommand.put:
          if addon_apply.isAddonHost(resolveSystemStateDir()):
            return addon_cli.runAddonArgs(@["system", "addon", "secret"] &
              words)
          let p = conf.secret.put
          return runFullHostSecretPutCommand(p.service, p.name, p.target)
      of Sub.adopt:
        # System-scope adoption exists for add-on hosts (spec §11.2 step 3);
        # a full system profile has no unowned objects to claim.
        if not addon_apply.isAddonHost(resolveSystemStateDir()):
          stderr.writeLine("repro system adopt: only an add-on host has " &
            "objects to adopt; this host carries no ownership ledger")
          return 2
        return addon_cli.runAddonArgs(@["system", "adopt"] & words)
      else:
        return addon_cli.runAddonArgs(@["system", "addon"] & words)
    else:
      stderr.writeLine("repro system " & sub & ": supported only on Linux")
      return 2
  except ValueError as e:
    stderr.writeLine("repro system " & sub & ": " & e.msg)
    return 2
  except CatchableError as e:
    stderr.writeLine("repro system " & sub & ": error: " & e.msg)
    return 1

proc runSystemCommand*(conf: ReproCommandLineSystem;
                       argv: seq[string]): int =
  ## `repro system <subcommand>`. M69 Phase B wires the full
  ## `add/remove/list/why/sync/history/rollback` profile-editing
  ## family (the system-scope analogue of the M60-M64 `repro home`
  ## commands), alongside the Phase-A `audit` reader; `plan` and `apply`
  ## are `repro infra plan|apply` under this namespace's name, run by the
  ## same procs. The command line is
  ## parsed from repro's description (`repro_cli_support/cli_description`).
  ## The add-on's own subcommands (`addon`, `state`, `secret`, `adopt`),
  ## mounted from the add-on's description, reach `runSystemAddonCommand`
  ## with ``argv``, repro's whole command line.
  let sub = case conf.command
    of ReproCommandLineSystemCommand.add: "add"
    of ReproCommandLineSystemCommand.remove: "remove"
    of ReproCommandLineSystemCommand.list: "list"
    of ReproCommandLineSystemCommand.why: "why"
    of ReproCommandLineSystemCommand.plan: "plan"
    of ReproCommandLineSystemCommand.apply: "apply"
    of ReproCommandLineSystemCommand.sync: "sync"
    of ReproCommandLineSystemCommand.history: "history"
    of ReproCommandLineSystemCommand.rollback: "rollback"
    of ReproCommandLineSystemCommand.audit: "audit"
    of ReproCommandLineSystemCommand.addon: "addon"
    of ReproCommandLineSystemCommand.state: "state"
    of ReproCommandLineSystemCommand.secret: "secret"
    of ReproCommandLineSystemCommand.adopt: "adopt"
  try:
    case conf.command
    of ReproCommandLineSystemCommand.add:
      let c = conf.add
      return runSystemAdd(infraFlagsOf(c), @[c.kind] & c.fields)
    of ReproCommandLineSystemCommand.remove:
      return runSystemRemove(infraFlagsOf(conf.remove), @[conf.remove.address])
    of ReproCommandLineSystemCommand.list:
      return runSystemList(infraFlagsOf(conf.list))
    of ReproCommandLineSystemCommand.why:
      return runSystemWhy(infraFlagsOf(conf.why), @[conf.why.address])
    of ReproCommandLineSystemCommand.plan:
      # The planner `repro infra plan` runs, under its `repro system` name
      # (symmetric with `repro home plan|apply`).
      return runInfraPlan(infraFlagsOf(conf.plan), namespace = "system")
    of ReproCommandLineSystemCommand.apply:
      let c = conf.apply
      return runInfraApply(infraFlagsOf(c),
        (if c.planId.len > 0: @[c.planId] else: @[]), namespace = "system")
    of ReproCommandLineSystemCommand.sync:
      return runSystemSync(infraFlagsOf(conf.sync))
    of ReproCommandLineSystemCommand.history:
      return runSystemHistory(infraFlagsOf(conf.history))
    of ReproCommandLineSystemCommand.rollback:
      let c = conf.rollback
      # An add-on host rolls back through the add-on switch (ReproOS
      # Add-On Mode §7.5): its generations are the add-on's own objects
      # plus the operator's profile, not a whole-system profile. Add-on
      # mode manages Linux hosts only (its §1), so on any other target the
      # ordinary system rollback is the only one, as in `infra plan/apply`.
      when defined(linux):
        if addon_apply.isAddonHost(resolveSystemStateDir()):
          # The add-on's rollback takes a generation and the drift switch
          # only; the whole-system rollback's other flags mean nothing to
          # it, so they are refused rather than ignored.
          let addonFlags = ReproCommandLineSystemRollback(target: c.target,
            generation: c.generation, reconcileDrift: c.reconcileDrift,
            acceptDrift: c.acceptDrift, acceptBooting: c.acceptBooting)
          if c != addonFlags:
            stderr.writeLine("repro system rollback: on an add-on host only " &
              "a generation, --reconcile-drift and --accept-booting apply")
            return 2
          return addon_cli.runAddonRollbackCommand(
            (if c.generation.len > 0: c.generation else: c.target),
            c.reconcileDrift or c.acceptDrift, c.acceptBooting)
      return runSystemRollbackCmd(infraFlagsOf(c),
        (if c.target.len > 0: @[c.target] else: @[]))
    of ReproCommandLineSystemCommand.audit:
      let c = conf.audit
      return runSystemAudit(infraFlagsOf(c),
        (if c.generation.len > 0: @[c.generation] else: @[]))
    of ReproCommandLineSystemCommand.addon,
        ReproCommandLineSystemCommand.state,
        ReproCommandLineSystemCommand.secret,
        ReproCommandLineSystemCommand.adopt:
      return runSystemAddonCommand(conf, argv)
  except ValueError as e:
    stderr.writeLine("repro system " & sub & ": " & e.msg)
    return 2
  except CatchableError as e:
    stderr.writeLine("repro system " & sub & ": error: " & e.msg)
    return 1

proc runSystemCommand*(args: seq[string]): int =
  ## ``repro system <args>`` in this process, through the generated parser.
  let argv = @["system"] & args
  runReproArgs(argv, proc (c: ReproCommandLine): int =
    runSystemCommand(c.system, argv))

