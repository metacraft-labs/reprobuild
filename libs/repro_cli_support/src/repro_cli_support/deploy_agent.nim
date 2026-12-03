## `repro deploy-agent` CLI surface —
## Windows-Runner-Binary-Cache-Deploy M5.
##
## Thin command layer over ``repro_deploy_agent``. One invocation runs a
## SINGLE agent tick (poll → verify → monotonic apply); a systemd/service
## timer re-invokes it on an interval, mirroring the Linux
## ``mcl-deploy-agent`` oneshot + timer shape (see nixos-modules
## ``modules/deployment/pull-agent.nix``). The tick:
##
##   * polls every ``--manifest <PATH|URL>`` source,
##   * verifies each against the ``--allowed-signers <FILE>`` set (one
##     130-char hex ECDSA-P256 pubkey per line — the cache's trust-anchor
##     format),
##   * applies the highest valid sequence for ``--target`` via the M4
##     ``runInfraApply`` path (build-action outputs substituted from the
##     binary cache when ``caches.conf`` names one with its trusted keys;
##     see Binary-Caches.md §"Apply-time substitution and publishing").
##
## Exit codes: 0 = applied OR already-converged OR waiting (nothing to do
## yet); 1 = apply failed / source error (retryable — the timer retries);
## 2 = rejected / ambiguous / usage error (non-retryable). The outcome →
## code mapping itself is ``deployAgentExitCode`` in
## ``repro_deploy_agent/tick_status``, shared with the status record so the
## number an operator reads from ``LastTaskResult`` and the number in the
## record are the same number by construction.
##
## Every tick also leaves a durable, machine-readable record of its outcome —
## on FAILURE and success alike — in three places, because three different
## readers need three different shapes:
##
##   * ``<stateDir>/deploy-agent/<safe-target>.last-tick.json`` — the latest
##     tick only, for a monitoring probe (``tick_status.nim``);
##   * ``<stateDir>/deploy-agent/<safe-target>.tick-history.jsonl`` — one
##     bounded, append-only line per tick, for reconstructing WHEN a box
##     started failing and whether it flapped (``tick_history.nim``);
##   * the Windows Application event log, source ``ReprobuildDeployAgent``,
##     which survives the state dir and is queryable remotely with
##     ``Get-WinEvent`` (``tick_event_log.nim``, Windows only).
##
## Under Task Scheduler (how the ``windowsScheduledTask`` resource deploys
## this loop) stdout and stderr are discarded, so the echoes below are not
## observability; those three are. See ``tick_status.nim`` for the incident
## that made them necessary.

import std/[algorithm, base64, json, options, os, sequtils, sets, strutils]

import repro_deploy_agent
import repro_deploy_agent/apply_hook
import repro_deploy_agent/secrets
import repro_peer_cache/auth as peerAuth
import repro_home_intent/host_identity
import repro_profile
from repro_core import ReprobuildSourceRevision
import ./infra
import ./cli_program
import ./infra_host_registry
import repro_infra/addon_diagnostics
import repro_infra/host_base
# Add-on mode owns Linux filesystem and ledger operations, so its closure
# reaches `repro_addon/linux_fs` and its `<sys/vfs.h>` bindings. Keep those
# imports out of the portable engine, exactly as `./infra` does -- this
# module is linked into `apps/repro/repro.nim`, which builds for macOS and
# Windows too. `scripts/check_portable_engine_closure.sh` is the gate.
when defined(linux):
  import std/posix
  import repro_addon/addon_apply
  import repro_addon/agent_record
  import repro_addon/agent_split
  import repro_addon/agent_switch
  import repro_addon/contain_marker
  import repro_addon/engine_sink
  import repro_addon/engine_split
  import repro_addon/evidence as addonEvidence
  import repro_addon/operator_apply
  from repro_infra/apply import BuildActionDispatcher
  import repro_addon/tick_evidence
  import repro_addon/verified_compile
  from repro_core/source_root import publicCliImagePath
  from repro_dsl_stdlib/packages/apt_closure import AptDebFetcher
# Portable (constants and a template): the engine agent's pin check uses it on
# every host.
import repro_deploy_agent/agent_mutations
import repro_elevation
import repro_profile_compile
from repro_profile_compile/compile import CompileFailure,
  resolveProfileNimCompiler, resolveProfileCCompiler

type
  DeployAgentFlags = object
    target: string
    sources: seq[string]
    allowedSigners: string
    stateDir: string
    cacheRoot: string
    fetchTimeoutMs: int
    hostIdentity: string
    hostGiven: bool
      ## `--host` was passed at all: an empty `--host=` is refused by the
      ## resolver, not read as "no flag".
    secretsKey: string
    secretsDir: string
    operatorPlan: bool
      ## `--operator-plan`: review the pending manifest (spec §10.1).
    operatorApply: Option[string]
      ## `--operator-apply <plan-digest>`: apply the reviewed plan once.

proc operatorMode(f: DeployAgentFlags): bool =
  f.operatorPlan or f.operatorApply.isSome

proc agentFlagsText(f: DeployAgentFlags; host: string): string =
  ## The flags this invocation was given, spelled for the operator to
  ## re-run with `--operator-apply`.
  result = "--target " & quoteShell(f.target)
  for m in f.sources: result.add(" --manifest " & quoteShell(m))
  result.add(" --allowed-signers " & quoteShell(f.allowedSigners))
  result.add(" --state-dir " & quoteShell(f.stateDir))
  if f.hostGiven: result.add(" --host " & quoteShell(host))
  if f.secretsKey.len > 0:
    result.add(" --secrets-key " & quoteShell(f.secretsKey) &
      " --secrets-dir " & quoteShell(f.secretsDir))

proc operatorFlagRefusal(f: DeployAgentFlags): string =
  ## Why `--operator-plan` / `--operator-apply` cannot be taken as given
  ## ("" when they can, or neither was given).
  if f.operatorPlan and f.operatorApply.isSome:
    return "--operator-plan and --operator-apply are mutually exclusive: " &
      "review with the first, then apply with the second"
  if f.operatorApply.isSome:
    let d = f.operatorApply.get()
    if d.strip().len == 0:
      return "--operator-apply needs the plan digest `--operator-plan` " &
        "printed"
    if d.len != 32 or not d.allCharsInSet({'0'..'9', 'a'..'f'}):
      return "--operator-apply '" & d & "' is not a plan digest (32 " &
        "lower-case hex digits, as `--operator-plan` prints it)"
  ""

proc runDeployAgentKeygen(keyPath: string): int =
  ## ``repro deploy-agent keygen --secrets-key <FILE>`` — generate the
  ## sealed-secrets recipient key ON THIS HOST (or read the one already
  ## there) and print its public half, for the producer to seal to
  ## (Deploy-Agent.md §Recipient key generation). The private key never
  ## leaves the host.
  ##
  ## stdout carries exactly one line, the 130-char hex public key, so the
  ## command composes (`... keygen --secrets-key K > recipient-pubkey.txt`);
  ## what happened goes to stderr. Exit 0 on success, 1 when the key cannot
  ## be created or the existing one is unusable, 2 on a usage error.
  if keyPath.len == 0:
    stderr.writeLine("repro deploy-agent keygen: --secrets-key <FILE> is required")
    return 2
  let key =
    try:
      ensureRecipientKeyFile(keyPath)
    except CatchableError as e:
      stderr.writeLine("repro deploy-agent keygen: " & e.msg)
      return 1
  if key.created:
    stderr.writeLine("repro deploy-agent keygen: generated a new recipient key at " &
      keyPath)
  else:
    stderr.writeLine("repro deploy-agent keygen: kept the existing recipient key at " &
      keyPath)
  echo peerAuth.publicKeyHex(key.publicKey)
  0

const CompiledProfileStdioMarker* = "REPRO-COMPILED-PROFILE "
  ## The line ``compile-profile --stdio`` writes its result on (base64 of a
  ## JSON object ``{"canonical", "actions"}``, each base64), so whatever the
  ## compiler prints around it cannot be mistaken for it.

const
  SystemBaseThisHost* = "this-host"
    ## ``--system-base this-host``: realise an ``addOn`` selection for the
    ## base of the machine the compile runs on, observed as ``repro infra``
    ## observes it. What an agent passes when it compiles on its own host.
  CompileProfileTargetExit* = 3
    ## ``compile-profile``'s exit code when it understood its command line
    ## but cannot compile for the target it names: a selection or base it
    ## refuses (``ValueError``), or ``this-host`` on a base no add-on
    ## realisation covers, an unreadable ``os-release`` included
    ## (``EAddOnUnsupportedBase``). Distinct from the usage exit (2), which
    ## an agent takes as "this compiler predates ``--system-base``" and
    ## retries without it: a target refusal must never be retried, because
    ## the retry would compile for the Debian realisation on a host that is
    ## not Debian (ReproOS-Add-On-Mode §13 decision 134). Mirrored by
    ## ``repro_addon/verified_compile``.

proc compileTargetFor*(host, platform, arch: string; systemMode = "";
                       systemActivities: seq[string] = @[];
                       systemBase = "";
                       observe: proc(): HostBase {.nimcall.} = observeHostBase):
    SystemPlanTarget =
  ## The plan target of an agent compile: the ``default`` activity, with the
  ## predicate facts overridden by whatever the caller names. A producer
  ## compiles for its target's facts, and the target's agent compiles with
  ## the same ones from the signed pin, so one compiler revision gives one
  ## output on both (Deploy-Agent.md §"The compiled-profile pin").
  ##
  ## ``systemMode`` (``addOn`` or ``full``) and ``systemActivities`` are the
  ## producer's selection for a canonical-text manifest: the system
  ## activities the target's host-registry entry selects and how they are
  ## realised, exactly what ``system: {mode: ..., activities: [...]}`` gives
  ## ``repro infra plan`` on that host. Without them the target is the
  ## ``default`` activity realised in full, as before.
  ##
  ## ``systemBase`` says which base an ``addOn`` selection is realised for
  ## (ReproOS-Add-On-Mode §8.1, §8.3): ``this-host`` (``SystemBaseThisHost``)
  ## observes the machine the compile runs on, as ``repro infra plan`` does
  ## (``add-on-arch`` on an Arch-family base, ``add-on-debian`` on a
  ## Debian-family one, ``EAddOnUnsupportedBase`` otherwise) -- what the
  ## agent's own compile on its host asks for; ``debian`` or ``arch`` names
  ## the target's family from elsewhere (a producer compiling for another
  ## machine); "" is ``debian``, the producer's default. The realisation
  ## decides only which fields are refused, never the compiled text, so it
  ## is not part of the pin: a producer's ``add-on-debian`` compile and an
  ## Arch host's ``add-on-arch`` compile of the same accepted profile give
  ## the same digest, and the host refuses what its base cannot run.
  if systemBase.len > 0 and systemMode != "addOn":
    raise newException(ValueError, "--system-base applies only to " &
      "--system-mode addOn, got '" & systemBase & "' with mode '" &
      systemMode & "'")
  if systemMode.len == 0 and systemActivities.len == 0:
    result = defaultSystemPlanTarget(host)
  else:
    let realisation = case systemMode
      of "", "full": srFull
      of "addOn":
        case systemBase
        of "", "debian": srAddOnDebian
        of "arch": srAddOnArch
        of SystemBaseThisHost:
          addOnRealisationFor(observe(), "the host this agent " &
            "compiles on")
        else: raise newException(ValueError, "--system-base must be " &
          "debian, arch or " & SystemBaseThisHost & ", got '" & systemBase &
          "'")
      else: raise newException(ValueError, "--system-mode must be addOn " &
        "or full, got '" & systemMode & "'")
    result = systemPlanTarget(host, toHashSet(systemActivities), realisation)
  if platform.len > 0: result.facts.platform = platform
  if arch.len > 0: result.facts.arch = arch

proc resolveCompileTarget*(host, platform, arch, systemMode: string;
    systemActivities: seq[string]; systemBase: string;
    observe: proc(): HostBase {.nimcall.} = observeHostBase):
    tuple[target: SystemPlanTarget; exitCode: int; message: string] =
  ## ``compileTargetFor`` as ``compile-profile`` uses it: exit code 0 and
  ## the target, or ``CompileProfileTargetExit`` and why not. ``observe``
  ## is the base observation ``this-host`` reads (a seam for tests; the
  ## command always observes the running machine).
  try:
    result.target = compileTargetFor(host, platform, arch, systemMode,
      systemActivities, systemBase, observe)
  except ValueError, EAddOnUnsupportedBase:
    result.exitCode = CompileProfileTargetExit
    result.message = getCurrentException().msg

const CompileProfileFailureExit* = 1
  ## ``compile-profile``'s exit code when it understood its command line
  ## and its target but produced no compile: a profile the realisation
  ## refuses, unreadable ``--stdio`` input, a bundle it cannot stage. Like
  ## ``CompileProfileTargetExit`` it is never retried; only the usage exit
  ## (2) is (ReproOS-Add-On-Mode §13 decision 134, as amended).

proc readAllStdin(): string = stdin.readAll()

proc runDeployAgentCompileProfile*(c: ReproCommandLineDeployAgentCompileProfile;
    observe: proc(): HostBase {.nimcall.} = observeHostBase;
    readInput: proc(): string {.nimcall.} = readAllStdin): int =
  ## ``repro deploy-agent compile-profile --staged <module.nim>
  ## --canonical-out <file> --actions-out <file> [--state-dir D]
  ## [--host H] [--platform P] [--arch A] [--digest-out F]
  ## [--revision-out F] [--system-mode addOn|full]
  ## [--system-activities a,b] [--system-base debian|arch|this-host]``:
  ## compile a
  ## staged manifest profile (its bundle beside it, as
  ## ``stageProfileSources`` writes it) to the canonical resource text and
  ## the build actions, through the same Phase-F3 path ``repro infra apply``
  ## uses, and write both; apply nothing. ``--digest-out`` also writes the
  ## ``compiledProfileDigest`` of the two, the pin a producer signs, and
  ## ``--revision-out`` the source revision of this compiler, which it pins
  ## beside the digest.
  ##
  ## ``compile-profile --stdio [--host H] [--platform P] [--arch A]``
  ## reads ``{"profileText", "profileFiles": [{"path", "content"}]}`` (each
  ## text base64) on stdin, compiles it in a scratch directory under
  ## ``$TMPDIR``, and prints the result on one ``CompiledProfileStdioMarker``
  ## line. It is how a root process has a profile compiled by an
  ## unprivileged one (``repro_addon/verified_compile``).
  ##
  ## The unprivileged fetch unit of a ReproOS add-on host runs this as its
  ## profile compiler, so the compiler never runs as root (ReproOS add-on
  ## §9.1).
  ##
  ## Exit codes: 0 compiled; 2 a command line it does not understand (the
  ## only one an agent retries, without ``--system-base``); 3 a target it
  ## cannot compile for (``CompileProfileTargetExit``); 1 anything else
  ## (``CompileProfileFailureExit``). ``observe`` (the base ``this-host``
  ## reads) and ``readInput`` (the ``--stdio`` request) are the running
  ## machine's and stdin; tests pass their own.
  var staged = c.staged
  let canonicalOut = c.canonicalOut
  let actionsOut = c.actionsOut
  var stateDir = c.stateDir
  let digestOut = c.digestOut
  let revisionOut = c.revisionOut
  var host = c.host.get("")
  let hostGiven = c.host.isSome
  let platform = c.platform
  let arch = c.arch
  var systemMode = c.systemMode
  let systemBase = c.systemBase
  var systemActivities: seq[string]
  for name in c.systemActivities:
    if name.strip().len > 0: systemActivities.add(name.strip())
  let stdio = c.stdio
  if c.probeCCompiler:
    if c != ReproCommandLineDeployAgentCompileProfile(probeCCompiler: true):
      stderr.writeLine("repro deploy-agent compile-profile: " &
        "--probe-c-compiler takes no other option")
      return 2
    # The toolchain a compile here would use, without compiling: the Nim
    # compiler and the C compiler (ReproOS add-on mode §13 decision 31: a
    # host that compiles profiles needs both). Exit 1, naming what is
    # missing, when either does not resolve. Bootstrap's preflight asks it.
    try:
      let nim = resolveProfileNimCompiler()
      let cc = resolveProfileCCompiler()
      echo "nim: " & nim
      echo "cc: " & (if cc.len > 0: cc else: "the Nim default (on PATH)")
      return 0
    except CompileFailure as e:
      stderr.writeLine(e.msg)
      return 1
  # One spelling of the selection (``canonicalSystemSelection``): the compile
  # and the digest below both use it, so ``addOn`` alone, ``addOn`` with
  # ``default`` and ``addOn`` with ``,`` all bind the add-on mode's
  # ``default`` under one digest, and ``full`` alone binds none.
  (systemMode, systemActivities) =
    canonicalSystemSelection(systemMode, systemActivities)
  var profileText = ""
  var workspace = ""
  if stdio:
    if staged.len > 0 or canonicalOut.len > 0 or actionsOut.len > 0:
      stderr.writeLine("repro deploy-agent compile-profile: --stdio takes " &
        "its profile on stdin and prints its result; --staged and the " &
        "output files do not apply")
      return 2
    var files: seq[ProfileFile]
    try:
      let j = parseJson(readInput())
      profileText = base64.decode(j["profileText"].getStr())
      for f in j{"profileFiles"}.getElems():
        files.add(ProfileFile(path: f["path"].getStr(),
                              content: base64.decode(f["content"].getStr())))
      workspace = getTempDir() / ("repro-compile-" & $getCurrentProcessId())
      if dirExists(workspace): removeDir(workspace)
      staged = stageProfileSources(workspace / "source", profileText, files)
    except CatchableError as e:
      # Not a command-line error: the retry an agent makes on exit 2 could
      # not help, so it must not be asked for.
      stderr.writeLine("repro deploy-agent compile-profile: unreadable " &
        "--stdio input: " & e.msg)
      return CompileProfileFailureExit
    # A dynamic user has no home: the compiler's caches go to the scratch.
    for v in ["HOME", "XDG_CACHE_HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME"]:
      putEnv(v, workspace / "home")
    createDir(workspace / "home")
    stateDir = workspace / "state"
  elif staged.len == 0 or canonicalOut.len == 0 or actionsOut.len == 0:
    stderr.writeLine("repro deploy-agent compile-profile: --staged, " &
      "--canonical-out and --actions-out are required (or --stdio)")
    return 2
  else:
    profileText = readFile(staged)
  if stateDir.len == 0: stateDir = staged.parentDir / ".compile-state"
  var bundlePaths: seq[string]
  for f in walkDirRec(staged.parentDir):
    if f != staged: bundlePaths.add(f)
  var text = ""
  var actions: seq[ProfileBuildAction]
  if not hostGiven:
    host = try: selectHost("", false).name except CatchableError: ""
  let resolved = resolveCompileTarget(host, platform, arch, systemMode,
                                      systemActivities, systemBase, observe)
  if resolved.exitCode != 0:
    stderr.writeLine("repro deploy-agent compile-profile: " & resolved.message)
    return resolved.exitCode
  let target = resolved.target
  if not resolveSystemProfileText(staged, profileText, stateDir,
      "repro deploy-agent compile-profile", text,
      planCommand = "repro infra plan", outBuildActions = addr actions,
      target = target, declaredInputs = bundlePaths):
    return CompileProfileFailureExit
  let actionsJson = $(%actions)
  if stdio:
    echo CompiledProfileStdioMarker & base64.encode($(%*{
      "canonical": base64.encode(text), "actions": base64.encode(actionsJson),
      "revision": ReprobuildSourceRevision}))
    try: removeDir(workspace) except CatchableError: discard
    return 0
  writeFile(canonicalOut, text)
  writeFile(actionsOut, actionsJson)
  if digestOut.len > 0:
    # The selection the compile was asked for is bound into the digest
    # (``compiledProfileDigest``), spelled as the pin carries it.
    let selection = systemSelectionText(CompiledProfilePin(
      systemMode: systemMode, systemActivities: systemActivities))
    writeFile(digestOut, compiledProfileDigest(text, actionsJson, selection) &
      "\n")
  if revisionOut.len > 0:
    # The revision this compiler was built from, which a producer pins
    # beside the digest (``CompiledProfilePin.compilerRevision``).
    writeFile(revisionOut, ReprobuildSourceRevision & "\n")
  0

when defined(linux):
  proc printOperatorPlan(flags: DeployAgentFlags; host: string;
                         step: OperatorStep) =
    ## The reviewed plan: what the operator's apply changes about service
    ## confinement, and the digest that applies exactly it.
    let p = step.plan.addonPlan
    let m = step.plan.manifest
    echo "repro deploy-agent --operator-plan"
    echo "  target       : " & flags.target
    echo "  host         : " & host
    echo "  sequence     : " & $m.sequence
    echo "  deployment   : " & m.deploymentId
    echo "  add-on plan  : " & p.planId
    echo "  ledger diff  : " & $p.ledgerDiff.len & " line(s)"
    echo "  transitions  : " & $p.transitions.len
    proc list(title: string; items: seq[string]) =
      echo "  " & title & " (" & $items.len & "):"
      for i in items: echo "    " & i
    list("hardening floor introduced or upgraded", p.floorIntroduced)
    list("confinement weakened (waivers, exceptions, privilege)",
         p.floorWeakened)
    list("floor exceptions the profile declares", p.floorExceptions)
    let refusal = agentApplyRefusal(p)
    echo "  unattended   : " & (if refusal.len > 0:
      "refused (an unattended tick reports aoOperatorAction)" else:
      "would apply")
    echo "  plan digest  : " & step.plan.digest
    echo ""
    echo "Nothing was written. To apply exactly this plan once, as root:"
    echo "  repro deploy-agent " & agentFlagsText(flags, host) &
      " --operator-apply " & step.plan.digest

  proc runOperatorMode(flags: DeployAgentFlags; cfg: AgentConfig;
                       host, addonState: string;
                       compiler: ManifestCompiler;
                       dispatcher: BuildActionDispatcher;
                       installer: OutputsInstaller = nil;
                       debs: AptDebFetcher = nil): int =
    ## `--operator-plan` or `--operator-apply <digest>` on an add-on host
    ## (ReproOS Add-On Mode §10.1): the pending manifest planned through the
    ## add-on switch with nothing written, or applied once as the
    ## operator's apply of exactly the reviewed plan. ``installer`` and
    ## ``debs`` are the unprivileged fetch's staging (§9.1, decision 199):
    ## the plan reads the staged archives and installs nothing; the apply
    ## installs the staged outputs as the tick's apply does.
    let plan: AddonPlanHook = proc(m: DeployManifest;
        sink: proc(r: AddonApplyResult) {.closure, gcsafe.}):
        tuple[ok: bool; message: string] {.closure, gcsafe.} =
      {.cast(gcsafe).}:
        addonAgentApplyHook(addonState, host, flags.stateDir, compiler,
          dispatcher, legacySecretsDir = flags.secretsDir,
          planOnly = true, planSink = sink, aptFetch = debs)(m)
    let deps = AgentDeps()
    if flags.operatorPlan:
      let step = planPendingManifest(cfg, deps, plan)
      if not step.pending:
        (if step.exitCode == 0: stdout else: stderr).writeLine(
          "repro deploy-agent: " & step.message & ". Nothing was written.")
        return step.exitCode
      printOperatorPlan(flags, host, step)
      return 0
    let applyFor: OperatorApplyHookFor = proc(addonPlanId, digest: string):
        ApplyHook {.closure, gcsafe.} =
      {.cast(gcsafe).}:
        addonAgentApplyHook(addonState, host, flags.stateDir, compiler,
          dispatcher, legacySecretsDir = flags.secretsDir,
          operatorPlanId = addonPlanId, operatorPlanDigest = digest,
          installOutputs = installer, aptFetch = debs)
    let step = applyReviewedPlan(cfg, deps, plan, applyFor,
                                 flags.operatorApply.get())
    if not step.attempted:
      # Refused before anything was written: no tick, nothing recorded.
      stderr.writeLine("repro deploy-agent: --operator-apply refused: " &
        step.message)
      return 2
    # The apply ran (or failed in it): recorded as a tick, on the agent's
    # status and history and in the add-on's evidence (spec §10.4), so the
    # sequence an operator applied is accounted for like any other.
    var rec = tickStatusFor(step.outcome)
    recordTick(cfg.stateDir, cfg.target, rec)
    let tick = RecordedTick(outcome: step.outcome, exitCode: step.exitCode)
    recordTickEvidence(tick, TickRefusal(),
      addonEvidence.defaultSite(addonState), cfg.anchors)
    echo "repro deploy-agent --operator-apply"
    echo "  target       : " & step.outcome.target
    echo "  host         : " & host
    echo "  outcome      : " & $step.outcome.kind
    echo "  sequence     : " & $step.outcome.sequence
    echo "  deployment   : " & step.outcome.deploymentId
    echo "  plan digest  : " & step.plan.digest
    echo "  message      : " & step.outcome.message
    echo "  status file  : " & tickStatusPath(cfg)
    echo "  history file : " & tickHistoryPath(cfg)
    step.exitCode

proc runDeployAgentFetchStage(c: ReproCommandLineDeployAgentFetchStage): int =
  ## ``repro deploy-agent fetch-stage``: the unprivileged half of the full
  ## engine's tick on a ReproOS add-on host (add-on spec §9.1, decision
  ## 199). The root half starts it as a transient unit under a dynamic user
  ## (``repro_addon/engine_split``); it refuses to run as root.
  when defined(linux):
    runEngineFetchStage(c.target, c.manifest, c.allowedSigners,
                        c.profileCompiler, c.fetchTimeoutMs)
  else:
    stderr.writeLine("repro deploy-agent fetch-stage: only a Linux add-on " &
      "host splits its agent")
    2

proc runDeployAgentSecretsSink(c: ReproCommandLineDeployAgentSecretsSink): int =
  ## ``repro deploy-agent secrets-sink --target T --state-dir S
  ## --secrets-key K --secrets-dir D --allowed-signers F [--boot]``: make
  ## ``D`` the ramfs sink the agent's tick requires on a ReproOS add-on
  ## host (add-on spec §10.3, *Legacy delivery*; decision 199), moving any
  ## plaintext it held on disk into the ramfs and off the disk, write the
  ## last applied secrets again from the kept envelope, and start the
  ## consumers that failed without them. A host runs it before the agent's
  ## ticks (the agent unit's ``ExecStartPre=``) and at boot. Exit 0 when
  ## the sink serves ``D``; 1 when it could not be made so (with
  ## ``--boot``: reported, exit 0); 2 on a usage error.
  when defined(linux):
    if c.scrubCovered:
      # The host-namespace half of the scrub (``engine_sink.scrubInHost``).
      if c.secretsDir.len == 0:
        stderr.writeLine("repro deploy-agent secrets-sink: --scrub-covered " &
          "needs --secrets-dir")
        return 2
      let why = legacySecretsDirError(c.secretsDir)
      if why.len > 0:
        echo ScrubErrorPrefix & why
        return 1
      let r = scrubUnderMount(c.secretsDir)
      for p in r.scrubbed: echo ScrubbedPrefix & p
      if r.error.len > 0:
        echo ScrubErrorPrefix & r.error
        return 1
      return 0
    if c.target.len == 0 or c.stateDir.len == 0 or c.secretsKey.len == 0 or
        c.secretsDir.len == 0 or c.allowedSigners.len == 0:
      stderr.writeLine("repro deploy-agent secrets-sink: --target, " &
        "--state-dir, --secrets-key, --secrets-dir and --allowed-signers " &
        "are required")
      return 2
    var o = SinkOptions(secretsDir: c.secretsDir, secretsKey: c.secretsKey,
      stateDir: absolutePath(c.stateDir), target: c.target,
      hostRoot: hostView(""), scrubber: launcherOf(publicCliImagePath()))
    # A contained host (decision 51) or a paused agent (§9.3): the sink is
    # still made safe, nothing is written or started.
    o.quiesced = isContained(hostAddonStateDir()) or
      readPauseMarker(o.stateDir).paused
    try:
      o.anchors = loadAllowedSigners(c.allowedSigners)
      let r = ensureSecretsSink(o)
      echo "repro deploy-agent secrets-sink"
      echo "  secrets dir   : " & c.secretsDir & " (ramfs" &
        (if r.mounted: ", mounted now)" else: ")")
      for p in r.migrated: echo "  moved off disk: " & p
      for p in r.scrubbed: echo "  disk copy gone: " & p
      echo "  rematerialised: " & $r.rematerialised
      for u in r.restarted: echo "  restarted     : " & u
      for n in r.notes: echo "  note          : " & n
      return 0
    except CatchableError as e:
      stderr.writeLine("repro deploy-agent secrets-sink: " & e.msg)
      return (if c.boot: 0 else: 1)
  else:
    stderr.writeLine("repro deploy-agent secrets-sink: only a Linux add-on " &
      "host has a ramfs secrets sink")
    2

proc runDeployAgentCommand*(conf: ReproCommandLineDeployAgent): int =
  ## ``repro deploy-agent`` entrypoint (one tick), or ``repro deploy-agent
  ## keygen`` (see `runDeployAgentKeygen`), or ``compile-profile``
  ## (`runDeployAgentCompileProfile`), ``fetch-stage`` or ``secrets-sink``.
  ## The command line is parsed from repro's description
  ## (``repro_cli_support/cli_description``).
  case conf.command
  of ReproCommandLineDeployAgentCommand.keygen:
    return runDeployAgentKeygen(conf.keygen.secretsKey)
  of ReproCommandLineDeployAgentCommand.compileProfile:
    return runDeployAgentCompileProfile(conf.compileProfile)
  of ReproCommandLineDeployAgentCommand.fetchStage:
    return runDeployAgentFetchStage(conf.fetchStage)
  of ReproCommandLineDeployAgentCommand.secretsSink:
    return runDeployAgentSecretsSink(conf.secretsSink)
  of ReproCommandLineDeployAgentCommand.call:
    discard
  let c = conf.call
  var flags = DeployAgentFlags(target: c.target, sources: c.manifest,
    allowedSigners: c.allowedSigners, stateDir: c.stateDir,
    cacheRoot: c.cacheRoot, fetchTimeoutMs: c.fetchTimeoutMs,
    hostIdentity: c.host.get(""), hostGiven: c.host.isSome,
    secretsKey: c.secretsKey, secretsDir: c.secretsDir,
    operatorPlan: c.operatorPlan, operatorApply: c.operatorApply)

  # An operator's review or apply (spec §10.1) is refused before anything
  # else is read when its flags are not usable.
  let flagRefusal = operatorFlagRefusal(flags)
  if flagRefusal.len > 0:
    stderr.writeLine("repro deploy-agent: " & flagRefusal)
    return 2

  if flags.target.len == 0:
    stderr.writeLine("repro deploy-agent: --target is required")
    return 2
  if flags.sources.len == 0:
    stderr.writeLine("repro deploy-agent: at least one --manifest is required")
    return 2
  if flags.allowedSigners.len == 0:
    stderr.writeLine("repro deploy-agent: --allowed-signers is required")
    return 2
  if flags.stateDir.len == 0:
    flags.stateDir = getCurrentDir() / ".repro-deploy-agent"
  if flags.cacheRoot.len == 0:
    flags.cacheRoot = flags.stateDir / "cache"
  # `--secrets-dir` defaults, but `--secrets-key` deliberately does NOT: a box
  # that is meant to receive secrets and was started without its key must fail
  # loudly on the first sealed manifest (`secrets_not_configured`), not fall
  # back to some conventional path and then report a decrypt error that reads
  # like key corruption.
  if flags.secretsKey.len > 0 and flags.secretsDir.len == 0:
    flags.secretsDir = flags.stateDir / "secrets"
  if flags.secretsKey.len == 0 and flags.secretsDir.len > 0:
    stderr.writeLine("repro deploy-agent: --secrets-dir given without " &
      "--secrets-key; the directory alone cannot open a sealed section")
    return 2
  if flags.operatorMode:
    # The add-on's state and the agent's are root's: an operator's plan
    # reads them and an operator's apply writes them. Refused here, with
    # nothing read, rather than half-way through.
    when defined(linux):
      if posix.geteuid() != 0:
        stderr.writeLine("repro deploy-agent: --operator-plan and " &
          "--operator-apply read and apply the add-on's root-owned state; " &
          "run them as root. Nothing was read or written.")
        return 2
    else:
      stderr.writeLine("repro deploy-agent: --operator-plan and " &
        "--operator-apply act on a ReproOS add-on host, which is Linux " &
        "only. Nothing was read or written.")
      return 2

  # The host identity every generation this tick commits records (and an
  # input to its generation id). It comes from the ONE resolver `repro
  # home`, `repro infra` and `repro system` use (`selectHost`:
  # `$REPRO_HOST`, else `--host`, else the lower-cased OS hostname), so one
  # machine has one name in every scope (Home-Profile-Intent-Layer.md §Host
  # Identity; CLI/infra/README.md §Host identity; Deploy-Agent.md §CLI
  # surface). The agent used to record the invented
  # `reprobuild-deploy-agent` when no `--host` was given (reprobuild-pm
  # issue
  # 2026-10-18-deploy-agent-invents-a-host-identity-instead-of-resolving-one).
  # An unresolvable identity is refused, never invented; like an unreadable
  # trust-anchor file it wedges the loop until an operator acts, so it is
  # recorded as well as printed, with the same non-retryable exit 2.
  let host =
    try:
      selectHost(flags.hostIdentity, flags.hostGiven).name
    except EHostIdentity as e:
      stderr.writeLine("repro deploy-agent: " & e.msg)
      var rec = tickStatusForRaise(flags.target, e.msg)
      rec.exitCode = 2
      rec.errorCode = "host_unresolved"
      recordTick(flags.stateDir, flags.target, rec)
      return 2

  let anchors =
    try:
      loadAllowedSigners(flags.allowedSigners)
    except CatchableError as e:
      stderr.writeLine("repro deploy-agent: could not load allowed-signers " &
        "file " & flags.allowedSigners & ": " & e.msg)
      # Recorded, not just printed: an unreadable trust-anchor file wedges the
      # loop exactly as hard as a failing apply, and this is the first point
      # at which both the state dir and the target are known. Exit code
      # unchanged (2 — the operator must act).
      var rec = tickStatusForRaise(flags.target,
        "could not load allowed-signers file " & flags.allowedSigners &
          ": " & e.msg)
      rec.exitCode = 2
      rec.errorCode = "allowed_signers_unreadable"
      recordTick(flags.stateDir, flags.target, rec)
      return 2

  var cfg = AgentConfig(
    target: flags.target,
    sources: flags.sources,
    anchors: anchors,
    stateDir: flags.stateDir,
    fetchTimeoutMs: flags.fetchTimeoutMs,
    secretsKeyPath: flags.secretsKey,
    secretsDir: flags.secretsDir)
  # Compile the manifest's profile through the SAME Phase-F3 path
  # `repro infra apply` uses. Without this the agent hands raw `system.nim`
  # source to a parser that expects canonical resource text, and every real
  # profile dies on `import repro_profile` at line 1.
  #
  # It is wired here, rather than imported inside `apply_hook`, because
  # `resolveSystemProfileText` lives next door in `./infra` and
  # `repro_cli_support` already depends on `repro_deploy_agent` — importing
  # upward from the hook would close a cycle.
  #
  # The compiler needs FILES, so the text and the manifest's profile bundle
  # (RDMF v3 `profileFiles`, the files the profile `staticRead`s) are staged
  # under the state dir by `stageProfileSources`, which rebuilds the tree on
  # every tick. Deliberately not cached on content: the compile step
  # downstream keys its own cache on the profile's sources, so a repeat tick
  # with an unchanged profile still short-circuits there.
  let capturedStateDir = flags.stateDir
  # The agent reads no host registry: a signed manifest names its target,
  # and its producer decides what that target applies. A manifest whose
  # source profile carries a compiled-profile pin is compiled for exactly
  # the pinned facts and system selection, on every host, and applied only
  # when the compile reproduces the pinned digest (Deploy-Agent.md §"The
  # compiled-profile pin", ReproOS Add-On Mode decision 34(a)); the add-on
  # switch below does the same through its unprivileged compile. A manifest
  # without a pin is planned for this host -- its runtime predicates
  # evaluated here, the `default` system activity selected -- as `repro
  # infra apply` plans a host the registry does not declare.
  let capturedTarget = defaultSystemPlanTarget(host)
  # The manifest being applied, set by the apply hook below before it calls
  # the resolver (whose signature carries only the profile), and the refusal
  # the resolver reports back through it.
  var pinnedManifest: DeployManifest
  var pinRefusal = ""
  let resolver: ProfileResolver = proc(profileText: string;
                                       profileFiles: seq[ProfileFile];
                                       outText: var string;
                                       outBuildActions: var seq[ProfileBuildAction]):
                                    bool {.gcsafe.} =
    {.cast(gcsafe).}:
      let scratch = capturedStateDir / "deploy-agent"
      let profilePath = stageProfileSources(scratch, profileText, profileFiles)
      # The bundle is declared as compile input as well as observed: see
      # `ProfileCompileOptions.declaredInputs`.
      var bundlePaths: seq[string]
      for f in profileFiles:
        bundlePaths.add(scratch / f.path)
      let pin = pinnedManifest.compiledProfile
      var target = capturedTarget
      let pinned = pin.digest.len > 0 and
        not agentMutated("engine-agent-ignores-pin")
      if pinned:
        try:
          # The engine's agent compiles on the host it applies to, so an
          # add-on selection is realised for this host's base.
          target = compileTargetFor(pin.host, pin.platform, pin.arch,
            pin.systemMode, pin.systemActivities,
            (if pin.systemMode == "addOn": SystemBaseThisHost else: ""))
        except ValueError, EAddOnUnsupportedBase:
          let e = getCurrentException()
          pinRefusal = "the compiled-profile pin cannot be compiled for: " & e.msg
          return false
      result = resolveSystemProfileText(profilePath, profileText,
        capturedStateDir, "repro deploy-agent", outText,
        planCommand = "repro infra plan",
        outBuildActions = addr outBuildActions, target = target,
        declaredInputs = bundlePaths)
      if result and pinned:
        # The same two texts `compile-profile` writes (`--canonical-out`,
        # `--actions-out`), held to the producer's pin.
        let why = compiledProfileRefusal(pinnedManifest, outText,
          $(%outBuildActions), ReprobuildSourceRevision)
        if why.len > 0:
          pinRefusal = why
          stderr.writeLine("repro deploy-agent: the compiled profile is " &
            "refused, nothing was applied: " & why)
          outText = ""
          outBuildActions = @[]
          return false

  # On a ReproOS add-on host every agent apply goes through the add-on
  # switch (spec §9, §9.1): it is ledgered, retained as an add-on generation
  # recording the manifest's deployment and sequence (§7.4), reachable by
  # `repro system rollback` (§7.5), and an operator rollback pauses the
  # agent (§9.3). The legacy `--secrets-dir` delivery above is unchanged:
  # the tick still opens the sealed section into it before the apply. A
  # host whose agent applied outside the switch before this build is first
  # taken over by one switch of the profile it last applied (§9
  # "Migration"), which adopts every object without writing or restarting.
  #
  # An add-on host is a Linux host by construction -- the switch is a btrfs
  # subvolume and a dpkg-level ownership ledger -- so off Linux there is no
  # add-on state to detect and the ordinary apply hook is the only arm. The
  # detection lives inside the `when` with the imports, rather than beside
  # them, because naming `hostAddonStateDir` or `isAddonHost` out here would
  # pull the whole add-on closure back into a macOS or Windows engine.
  var deps: AgentDeps
  var throughAddonSwitch = false
  var addonStateForEvidence = ""
  var engineCopyDir = ""
    ## The root half's copy of what the unprivileged fetch staged (A20).
  var preTick: RecordedTick
  var havePreTick = false
    ## The fetch staged no manifest: its outcome is the tick's.
  when defined(linux):
    let (addonState, pointerUntrusted) = hostAddonStateDirChecked()
    let route = engineAgentRoute(addonState, flags.stateDir, pointerUntrusted)
    # The falsifying build (engine-agent-pointer-refusal-unwired) does not
    # act on the route here, so the tick falls through to the plain apply.
    if route == earRefuseUntrustedPointer and
        not agentMutated("engine-agent-pointer-refusal-unwired"):
      # Spec §9, decision 29: the pointer says this is an add-on host, and
      # it cannot be trusted to say where the add-on's state is. An A8
      # apply or none: none, until bootstrap's pointer is repaired.
      stderr.writeLine("repro deploy-agent: the add-on's state-directory " &
        "pointer is not trusted (" & pointerUntrusted & "); this host is " &
        "an add-on host, so the agent applies only through the add-on " &
        "switch, and cannot find it. Nothing was applied.")
      return 2
    if route == earRefuseSharedState:
      # Spec §9, decision 29: an agent apply on an add-on host is an A8
      # apply or none. The add-on's state directory is the switch's; the
      # agent keeps its floor, quarantine and pause in its own.
      let msg = "--state-dir " & flags.stateDir & " is the add-on's own " &
        "state directory (" & addonState & "); on an add-on host the " &
        "agent keeps its state in a directory of its own. Nothing was " &
        "applied."
      # No tick record: it would be written into the add-on's state
      # directory, the one place this refusal keeps the agent out of.
      stderr.writeLine("repro deploy-agent: " & msg)
      return 2
    if flags.operatorMode and route != earAddonSwitch:
      stderr.writeLine("repro deploy-agent: --operator-plan and " &
        "--operator-apply review and apply through the add-on switch, and " &
        "this host is not an add-on host (" & addonState & " holds no " &
        "add-on state); its agent's tick applies without an operator. " &
        "Nothing was read or written.")
      return 2
    if route == earAddonSwitch:
      # The agent on an add-on host is enrolled for its --target (spec
      # §9.1, threat model G58): a lost floor is refused by the tick
      # (``engineAgentTick``) and by an operator's plan or apply
      # (``gateSelected``) before anything is applied, and the migration
      # below, which records the sequence the floor names, waits for it.
      cfg.floorRequired = true
      if flags.operatorMode:
        if isContained(addonState):
          stderr.writeLine("repro deploy-agent: the host is contained (" &
            containedMarkerPath(addonState) & "); release it before an " &
            "operator's apply of the agent's manifest. Nothing was written.")
          return 2
        if needsLegacyMigration(addonState, flags.stateDir):
          stderr.writeLine("repro deploy-agent: the agent's legacy state " &
            "in " & flags.stateDir & " has not been taken over by the " &
            "add-on switch yet; one unattended tick does that first. " &
            "Nothing was written.")
          return 2
      # Decision 199 (A20): on an add-on host this process is only the
      # narrow root half. It leaves the network before anything is
      # fetched, and the fetch, the decoders, the profile compile and the
      # extraction of cache archives run in an unprivileged transient unit
      # (``repro_addon/engine_split``); this process applies only what that
      # unit staged, after verifying it again. An operator's plan or apply
      # (§10.1) is split the same way. The falsifying build
      # ``engine-agent-decodes-as-root`` keeps the pre-A20 single root
      # process with the network.
      const splitTick = not agentMutated("engine-agent-decodes-as-root")
      when splitTick:
        let netWhy = dropRootNetwork()
        if netWhy.len > 0:
          let msg = "the root half could not leave the network, so " &
            "nothing was fetched or applied: " & netWhy
          stderr.writeLine("repro deploy-agent: " & msg)
          if flags.operatorMode:
            return 1     # an operator's plan or apply records no tick
          var rec = tickStatusForRaise(flags.target, msg)
          rec.exitCode = 1
          rec.errorCode = "root_network_not_dropped"
          recordTick(flags.stateDir, flags.target, rec)
          recordTickEvidence(RecordedTick(raised: true, error: msg,
            exitCode: 1), TickRefusal(), addonEvidence.defaultSite(addonState),
            anchors)
          return 1
      if not flags.operatorMode and not floorMissing(cfg) and
          needsLegacyMigration(addonState, flags.stateDir):
        let legacyGen = legacyAgentGeneration(flags.stateDir)
        try:
          let r = migrateLegacyAgentState(addonState, flags.stateDir,
            flags.target, host, legacySecretsDir = flags.secretsDir)
          echo "repro deploy-agent: migration: add-on generation " &
            r.generationId & " took over agent generation " & legacyGen &
            " (applied " & $r.infra.appliedCount & ", no-op " &
            $r.infra.noOpCount & ")"
        except CatchableError as e:
          let msg = "migrating agent generation " & legacyGen & " into the " &
            "add-on switch failed; nothing was applied: " & e.msg
          stderr.writeLine("repro deploy-agent: " & msg)
          var rec = tickStatusForRaise(flags.target, msg)
          rec.exitCode = 1
          rec.errorCode = "addon_migration_failed"
          recordTick(flags.stateDir, flags.target, rec)
          return 1
      # An add-on host's agent is held to the add-on agent's rules (A8,
      # owner decision B3): the v3 attestation block is required (freshness,
      # the rollback floor, the closure-digest pins), and a source profile
      # is compiled by a dynamic user, never in this root process, and
      # applied only when the compile reproduces the producer's signed pin.
      when not agentMutated("engine-agent-skips-a8"):
        cfg.requireAttestations = true
      # The --secrets-dir is a ramfs sink (spec §10.3, *Legacy delivery*;
      # decision 199): the sealed section is opened only into a directory
      # that is a ramfs mount, as PID 1 -- which reads every
      # LoadCredential= source -- sees it; every file is written through
      # that view and checked to be on the ramfs; the section applied
      # last is kept, sealed, for `secrets-sink` to re-materialise after a
      # reboot; and a converged tick writes it again when it is missing.
      if flags.secretsKey.len > 0:
        cfg.secretsDirCheck = proc(dir: string): string {.gcsafe.} =
          {.cast(gcsafe).}:
            legacySecretsSinkError(dir)
        cfg.secretsWriteRoot = hostView("")
        cfg.secretsRequireRamfs =
          not agentMutated("engine-agent-secrets-dir-any-fs")
        # The plaintext only in a buffer locked in RAM, in a process that
        # writes no core (decision 25), never in an ordinary string.
        let openKey = flags.secretsKey
        let requireRamfs = cfg.secretsRequireRamfs
        cfg.secretsOpener = proc(m: DeployManifest; destDir: string): int
            {.gcsafe.} =
          {.cast(gcsafe).}:
            openSealedLocked(openKey, m.target, m.secrets, destDir,
                             requireRamfs)
        cfg.rematerialiseConverged = true
        let keepState = flags.stateDir
        let keepTarget = flags.target
        cfg.keepSealed = proc(m: DeployManifest; envelope: seq[byte])
            {.gcsafe.} =
          {.cast(gcsafe).}:
            keepSealedEnvelope(keepState, keepTarget, envelope)
      let engineExe = launcherOf(publicCliImagePath())
      when splitTick:
        var compiler: ManifestCompiler = nil
        var installer: OutputsInstaller = nil
        var debs: AptDebFetcher = nil
        # A contained host (decision 51) fetches nothing: the tick below
        # reports the containment and applies nothing. Nor does a host whose
        # floor is lost (spec §9.1, threat model G58): this root half can
        # see the floor and the fetch unit cannot, so the tick below refuses
        # with ``aoFloorMissing`` and records it before any manifest is
        # read, and an operator's plan or apply is refused here.
        if floorMissing(cfg):
          if flags.operatorMode:
            let o = floorMissingOutcome(cfg)
            stderr.writeLine("repro deploy-agent: " & o.message &
              ". Nothing was read or written.")
            return deployAgentExitCode(o.kind)
        elif not isContained(addonState):
          var hidden = @[absolutePath(flags.stateDir),
                         absolutePath(flags.cacheRoot)]
          if flags.secretsKey.len > 0: hidden.add(absolutePath(flags.secretsKey))
          if flags.secretsDir.len > 0: hidden.add(absolutePath(flags.secretsDir))
          let fetched = runEngineFetch(engineExe, flags.target, flags.sources,
            flags.allowedSigners, flags.stateDir / "engine-fetch", hidden,
            flags.fetchTimeoutMs, hostRoot = hostView(""))
          if not fetched.ok:
            let msg = "the unprivileged fetch staged nothing, so nothing " &
              "was applied: " & fetched.error
            stderr.writeLine("repro deploy-agent: " & msg)
            if flags.operatorMode:
              return 1   # an operator's plan or apply records no tick
            var rec = tickStatusForRaise(flags.target, msg)
            rec.exitCode = 1
            rec.errorCode = "engine_fetch_failed"
            recordTick(flags.stateDir, flags.target, rec)
            recordTickEvidence(RecordedTick(outcome: AgentOutcome(
              kind: aoSourceError, target: flags.target, message: msg,
              errorCode: "engine_fetch_failed"), exitCode: 1),
              TickRefusal(), addonEvidence.defaultSite(addonState), anchors)
            return 1
          engineCopyDir = fetched.copyDir
          if not fileExists(engineCopyDir / StagedManifestName):
            # The fetch selected nothing (waiting, a refused or malformed
            # manifest, a source error): its word, recorded as the tick.
            let o = stagedFetchOutcome(engineCopyDir, flags.target)
            if flags.operatorMode:
              try: removeDir(engineCopyDir) except CatchableError: discard
              let code = (if flags.operatorPlan: deployAgentExitCode(o.kind)
                          else: 2)
              (if code == 0: stdout else: stderr).writeLine(
                "repro deploy-agent: no manifest is pending: " & o.message &
                (if flags.operatorPlan: "" else: "; nothing to apply") &
                ". Nothing was written.")
              return code
            preTick = RecordedTick(outcome: o,
                                   exitCode: deployAgentExitCode(o.kind))
            havePreTick = true
          else:
            # The tick decodes and verifies this copy again; the compiled
            # profile, the outputs and the archives come from it too.
            cfg.sources = @[engineCopyDir / StagedManifestName]
            compiler = stagedCompiler(engineCopyDir)
            installer = stagedInstaller(engineCopyDir, addonState)
            debs = stagedDebs(engineCopyDir)
        deps = AgentDeps(
          apply: addonAgentApplyHook(addonState, host, flags.stateDir,
            compiler, nil, legacySecretsDir = flags.secretsDir,
            installOutputs = installer, aptFetch = debs))
        if flags.operatorMode:
          try:
            return runOperatorMode(flags, cfg, host, addonState, compiler,
                                   nil, installer, debs)
          finally:
            if engineCopyDir.len > 0:
              try: removeDir(engineCopyDir) except CatchableError: discard
      else:
        let ctx = FixtureContext(filePrefix: flags.stateDir)
        let compiler: ManifestCompiler = proc(m: DeployManifest):
            tuple[ok: bool; canonical, actionsJson, revision, error: string]
            {.gcsafe.} =
          {.cast(gcsafe).}:
            try:
              unprivilegedCompile(engineExe, m)
            except CatchableError as e:
              (false, "", "", "", e.msg)
        let dispatcher = mkBuildActionDispatcher(flags.cacheRoot, ctx)
        deps = AgentDeps(
          apply: addonAgentApplyHook(addonState, host, flags.stateDir,
            compiler, dispatcher, legacySecretsDir = flags.secretsDir))
        if flags.operatorMode:
          return runOperatorMode(flags, cfg, host, addonState, compiler,
                                 dispatcher)
      throughAddonSwitch = true
      addonStateForEvidence = addonState
  if not throughAddonSwitch:
    let infraApply = mkRunInfraApplyHook(flags.stateDir, flags.cacheRoot,
      hostIdentity = host, profileResolver = resolver)
    deps = AgentDeps(
      apply: proc(m: DeployManifest): tuple[ok: bool; message: string]
          {.gcsafe.} =
        {.cast(gcsafe).}:
          pinnedManifest = m
          pinRefusal = ""
          result = infraApply(m)
          if not result.ok and pinRefusal.len > 0:
            result.message = "compiled profile refused: " & pinRefusal)

  # `runAgentTickRecorded`, not `runAgentTick`: it runs the same tick, resolves
  # the same exit code, and additionally leaves the durable record — including
  # on the path where the tick RAISED and this command used to return 1 having
  # written nothing anywhere. Writing the record is best-effort inside, so it
  # can neither change the code returned here nor mask the error below.
  # On an add-on host the tick is recorded as the add-on agent's are
  # (spec §10.4): its heartbeat and, for an outcome threat model §9 names,
  # its detection -- otherwise a host this agent runs is silent to the
  # off-host checks (DET-AO-8, DET-AO-10).
  var tick: RecordedTick
  when defined(linux):
    if throughAddonSwitch:
      let site = addonEvidence.defaultSite(addonStateForEvidence)
      if havePreTick:
        tick = preTick
        recordTick(flags.stateDir, flags.target, tickStatusFor(tick.outcome))
        recordTickEvidence(tick, TickRefusal(), site, cfg.anchors)
      else:
        tick = engineAgentTick(cfg, deps, site)
      # The copy has served this tick; the next one copies afresh.
      if engineCopyDir.len > 0:
        try: removeDir(engineCopyDir) except CatchableError: discard
      # A consumer a boot started before its secrets were back failed
      # without them; once the sink serves them it is started again.
      # Not on a contained host, nor while a rollback has paused the agent:
      # neither starts what the operator stopped.
      if flags.secretsKey.len > 0 and
          not isContained(addonStateForEvidence) and
          not readPauseMarker(flags.stateDir).paused and
          legacySecretsSinkError(flags.secretsDir).len == 0:
        for u in restartCredentialConsumers(flags.secretsDir):
          echo "repro deploy-agent: started " & u & " again: its " &
            "credentials are in " & flags.secretsDir & " now"
    else:
      tick = runAgentTickRecorded(cfg, deps)
  else:
    tick = runAgentTickRecorded(cfg, deps)
  if tick.raised:
    stderr.writeLine("repro deploy-agent: tick failed: " & tick.error)
    return tick.exitCode

  let outcome = tick.outcome
  echo "repro deploy-agent"
  echo "  target       : " & outcome.target
  echo "  host         : " & host
  echo "  outcome      : " & $outcome.kind
  if outcome.sequence > 0'u64:
    echo "  sequence     : " & $outcome.sequence
  if outcome.deploymentId.len > 0:
    echo "  deployment   : " & outcome.deploymentId
  echo "  message      : " & outcome.message
  echo "  status file  : " & tickStatusPath(cfg)
  echo "  history file : " & tickHistoryPath(cfg)

  # 0 for aoApplied/aoConverged/aoWaiting, 1 for aoApplyFailed/aoSourceError,
  # 2 for aoRejected/aoAmbiguous/aoSecretsFailed — see `deployAgentExitCode`,
  # which carries the rationale for each class (in particular why a secrets
  # failure is deliberately NOT the retryable 1).
  return tick.exitCode

proc runDeployAgentCommand*(args: seq[string]): int =
  ## ``repro deploy-agent <args>`` in this process, through the generated
  ## parser.
  runReproArgs(@["deploy-agent"] & args, proc (c: ReproCommandLine): int =
    runDeployAgentCommand(c.deployAgent))

proc runDeployAgentCompileProfile*(args: seq[string];
    observe: proc(): HostBase {.nimcall.} = observeHostBase;
    readInput: proc(): string {.nimcall.} = readAllStdin): int =
  ## ``repro deploy-agent compile-profile <args>`` in this process, through
  ## the generated parser, with the base observation and the ``--stdio``
  ## input as parameters (tests pass their own).
  runReproArgs(@["deploy-agent", "compile-profile"] & args,
    proc (c: ReproCommandLine): int =
      runDeployAgentCompileProfile(c.deployAgent.compileProfile, observe,
                                   readInput))
