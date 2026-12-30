## Windows-Runner-Binary-Cache-Deploy M5 — the reprobuild deploy agent.
##
## A signed desired-state manifest PULL LOOP: the reprobuild-native analog
## of the Linux ``mcl-deploy-agent`` (nixos-modules
## ``packages/mcl-devops/src/mcl/commands/deploy_agent.d``). One agent tick:
##
##   1. POLL every configured manifest source. A source is an HTTP(S) URL
##      (fetched with ``std/httpclient``), a ``file://`` URL, or a plain
##      local filesystem path (both read straight off disk — the hermetic
##      test path). A 404 on an HTTP source is a soft miss (no manifest yet
##      → wait), any other fetch error is a hard, retryable failure.
##   2. DECODE each fetched manifest (the ``RDMF`` envelope).
##   3. VERIFY each manifest against the ALLOWED-SIGNERS set: the signature
##      must verify AND the producer pubkey must be a trust anchor. A
##      manifest for a DIFFERENT target is IGNORED (per-target schema). A
##      manifest that fails verification is REJECTED (never applied) and
##      surfaces a verification error.
##   4. SELECT the HIGHEST valid ``sequence`` among the trusted, this-target
##      manifests. If two share the highest sequence but differ in
##      ``deploymentId`` the desired state is AMBIGUOUS → non-retryable.
##   5. MONOTONICITY: compare the selected sequence with the persisted
##      ``last-applied-sequence`` for this target. If it is <= the persisted
##      value the desired state is already reached → NO re-apply. Only a
##      STRICTLY HIGHER sequence is applied.
##   6. APPLY via the injected apply hook (production: the M4
##      ``runInfraApply`` path with build-action outputs substituted from
##      the binary cache). On success, PERSIST the new last-applied-sequence
##      so the next tick short-circuits.
##
## The apply itself is INJECTED (``ApplyHook``) so the poll/verify/monotonic
## core is testable hermetically AND the production wiring drives the real
## ``runInfraApply``. This mirrors the Linux agent's ``DeployAgentDependencies``
## seam (fetch/run/query process runners injected for tests).

when defined(posix):
  import std/posix
import std/[algorithm, asyncdispatch, asyncfutures, httpclient, monotimes, os,
            strutils, times, uri]

when defined(ssl):
  import std/net
  import wrappers/openssl

when defined(ssl):
  import repro_core/tls_peer_name
import repro_core/tls_peer_name_errors
import repro_infra/addon_diagnostics

import ./agent_mutations
import ./manifest
import ./secrets
import ../../../repro_peer_cache/src/repro_peer_cache/auth as peerAuth

# Windows-Runner-Binary-Cache-Deploy M7 (prereq b): HTTPS manifest sources.
# When built with -d:ssl (the packaged `repro` binary is, per
# apps/entrypoints.txt), the deploy-agent's default fetcher builds an OpenSSL
# context for https:// URLs, resolving the verify mode from the SAME env knobs
# the substitute client's http_pool uses so the two consumer paths behave
# identically:
#
#   * REPRO_BINARY_CACHE_TLS_INSECURE=1|true|yes → CVerifyNone (skip-verify
#     escape hatch; the manifest ECDSA-P256 signature stays the end-to-end
#     trust boundary, so this only relaxes TRANSPORT auth).
#   * else REPRO_BINARY_CACHE_CA_FILE set → CVerifyPeer against that CA (the
#     self-signed cert of the M6 HTTPS cache / behind-NetBird deployment).
#   * else CVerifyPeer against the system trust store.
#
# Plain http:// never touches this context. In a non-ssl build the context is
# nil and newHttpClient stays plain-HTTP-only (https:// then fails loud in
# std/httpclient), so this file still compiles without -d:ssl.
when defined(ssl):
  var gAgentTlsCtx: SslContext = nil
  var gAgentOpenSslInitialized = false

  proc ensureAgentOpenSslInitialized() {.gcsafe.} =
    {.cast(gcsafe).}:
      if not gAgentOpenSslInitialized:
        discard SSL_library_init()
        gAgentOpenSslInitialized = true

  proc agentTlsContext(url: Uri; redirected: bool;
                       made: var SslContext): SslContext {.gcsafe.} =
    # Accepts only a certificate for the host of ``url``; nil when ``url``
    # is not https. The unchecked context is resolved once for the process,
    # and that of a source's own host once per thread (the agent tick runs
    # on one thread, mirroring http_pool's cached ``gTlsCtx``). A host that
    # a redirect names is a server's choice, so a context for it is not
    # kept: it is also in ``made``, and the caller destroys it. The
    # ``cast(gcsafe)`` documents that the global access is safe here.
    made = nil
    {.cast(gcsafe).}:
      if url.scheme.toLowerAscii() != "https":
        return nil
      ensureAgentOpenSslInitialized()
      let insecure = getEnv("REPRO_BINARY_CACHE_TLS_INSECURE", "") in
        ["1", "true", "yes"]
      if not insecure:
        let caFile = getEnv("REPRO_BINARY_CACHE_CA_FILE", "")
        if redirected:
          result = newContext(verifyMode = CVerifyPeer, caFile = caFile)
          made = result
          try:
            result.bindPeerName(url.hostname)
          except CatchableError:
            result.destroyContext()
            raise
        else:
          result = hostBoundContext(url.hostname, caFile)
        result.noteNameRefusals()
        return
      if gAgentTlsCtx == nil:
        gAgentTlsCtx = newContext(verifyMode = CVerifyNone)
      return gAgentTlsCtx

  proc destroyAfter(context: SslContext; request: Future[AsyncResponse]) =
    # Not before ``request`` has finished: closing its client does not end a
    # connection attempt, which would then use a freed context when its
    # server answers late. An open connection keeps a reference of its own.
    request.addCallback(proc () {.closure, gcsafe.} =
      try: context.destroyContext() except Exception: discard)

type
  AgentOutcomeKind* = enum
    aoWaiting          ## no manifest for this target yet (all sources missed)
    aoConverged        ## selected sequence <= last-applied; nothing to do
    aoApplied          ## a strictly-higher valid sequence was applied
    aoRejected         ## a manifest failed signature/trust verification
    aoAmbiguous        ## two manifests tie on the highest sequence
    aoSourceError      ## a source read/fetch failed (retryable)
    aoApplyFailed      ## the apply hook returned failure
    aoSecretsFailed    ## a sealed section could not be opened / materialised
    aoUnsupportedBase  ## the apply refused the host's base (ReproOS add-on
                       ## spec §7.9, ``EAddOnUnsupportedBase``): an operator
                       ## must act, a retry cannot fix it
    aoStale            ## the selected manifest is older than the maximum age
                       ## it carries (RDMF v3): a mirror may be frozen
    aoRolledBack       ## the apply failed confirmation and was reverted; the
                       ## deployment is quarantined and not retried
    aoPaused           ## an operator rolled the host back locally; the agent
                       ## does not re-converge until ``resume``
    aoOperatorAction   ## the apply refused for an operator to act (ReproOS
                       ## add-on spec §10.1: a running unit's first
                       ## hardening floor is an operator's apply); a retry
                       ## cannot fix it, and the sequence is not recorded
    aoFloorMissing     ## an agent that must have a sequence floor has
                       ## none (ReproOS add-on spec §9.1, "The sequence
                       ## floor"; threat model T2, G58): the floor was
                       ## lost, so the tick reads no manifest and applies
                       ## nothing until an operator re-establishes it from
                       ## an authenticated source

  AgentOutcome* = object
    kind*: AgentOutcomeKind
    target*: string
    sequence*: uint64          ## the selected/applied sequence (0 if none)
    deploymentId*: string
    message*: string
    errorCode*: string

  EApplyRolledBack* = object of CatchableError
    ## Raised by an apply hook whose apply was attempted, failed its
    ## confirmation (or any later step) and was reverted to the generation
    ## the host ran before. The agent quarantines the deployment
    ## (``aoRolledBack``) instead of retrying it on every tick.

  EApplyNeedsOperator* = object of CatchableError
    ## Raised by an apply hook whose apply refused before changing anything
    ## because an operator must act first (``aoOperatorAction``). The
    ## sequence is not recorded, so the same manifest applies once the
    ## operator has.

  EApplyFailedAtFloor* = object of CatchableError
    ## Raised by an apply hook whose apply failed after its flip but was
    ## NOT reverted, because the manifest's rollback floor forbids going
    ## back to the generation the host ran before: the new generation is
    ## committed and stays (ReproOS add-on spec §7.5, ``failed-at-floor``).
    ## The agent records the sequence as applied -- the host is on it --
    ## and reports ``aoApplyFailed`` with ``errorCode`` ``failed_at_floor``.

  ApplyHook* = proc(m: DeployManifest): tuple[ok: bool; message: string] {.gcsafe.}
    ## May raise ``EAddOnUnsupportedBase`` (and nothing else): the one
    ## refusal the agent reports as an operator action of its own
    ## (``aoUnsupportedBase``). Every other failure is ``ok = false``.
    ## Injected apply. Production wires the M4 ``runInfraApply`` path
    ## (see ``runInfraApplyHook``); tests inject a recording hook. Returns
    ## ``ok = true`` when the desired state converged.

  AgentConfig* = object
    ## One agent invocation's configuration. Mirrors the Linux agent's
    ## ``services.mcl-deploy-agent`` option surface (target, sources,
    ## allowed-signers, state dir).
    target*: string
    sources*: seq[string]        ## HTTP(S) URLs, file:// URLs, or plain paths
    anchors*: peerAuth.TrustAnchors
    stateDir*: string            ## durable last-applied-sequence lives here
    fetchTimeoutMs*: int
    secretsKeyPath*: string
      ## Path to this target's RECIPIENT private key (`ecdsa-p256:<hex>`), used
      ## to open a v2 manifest's sealed section. Empty ⇒ this box is not
      ## configured to receive secrets, and a manifest that carries them is a
      ## hard failure rather than a silent partial apply. See `runAgentTick`.
    secretsDir*: string
      ## Directory the opened secret files are materialised under. Securing it
      ## is the profile's job (see `materialiseSecrets`).
    secretsSink*: proc(m: DeployManifest): string {.gcsafe.}
      ## When set, takes the selected manifest's sealed section INSTEAD of
      ## opening it with `secretsKeyPath` and writing it under `secretsDir`,
      ## and returns "" when it was accepted or why not (reported as
      ## `aoSecretsFailed`, nothing applied). It sees the whole manifest,
      ## so it can check the section against the profile it comes with. A
      ## ReproOS add-on host sets it: there the section is checked against
      ## the host's recipient key and the profile's declarations, staged
      ## sealed for the apply, and materialised only into a ramfs, per
      ## service, by the apply (`repro_addon/secrets_ops`).
    secretsDirCheck*: proc(dir: string): string {.gcsafe.}
      ## When set, asked about ``secretsDir`` before the recipient key is
      ## read or the sealed section opened; a non-empty answer is why the
      ## directory may not receive plaintext, and the tick ends
      ## ``aoSecretsFailed`` (``errorCode`` ``secrets_dir_not_ramfs``) with
      ## nothing opened or written. The full engine's agent on a ReproOS
      ## add-on host sets it: its ``--secrets-dir`` must be a ramfs mount
      ## (add-on spec §10.3, *Legacy delivery*; decision 199).
    secretsWriteRoot*: string
      ## Prefix of every path the opened secrets are written through ("":
      ## none). ``/proc/1/root`` on an add-on host, so they land in the
      ## mount namespace systemd reads ``LoadCredential=`` sources from,
      ## whatever namespace this process runs in.
    secretsOpener*: proc(m: DeployManifest; destDir: string): int {.gcsafe.}
      ## When set, opens ``m``'s sealed section and writes it under
      ## ``destDir`` instead of ``openSecrets`` + ``materialiseSecrets``
      ## (which hold the plaintext in ordinary, swappable memory); returns
      ## the files written, raises on failure. The full engine's agent on a
      ## ReproOS add-on host sets it to one that keeps the plaintext in a
      ## buffer locked in RAM in a process that cannot dump core
      ## (``repro_addon/engine_sink``; add-on spec §10.3, decision 25).
    secretsRequireRamfs*: bool
      ## Refuse to write a secret whose file is not on a ramfs, read with
      ## ``fstatfs`` from the descriptor the plaintext would go through
      ## (``materialiseSecrets``' ``requireRamfs``).
    keepSealed*: proc(m: DeployManifest; envelope: seq[byte]) {.gcsafe.}
      ## When set, given the verified envelope of every manifest whose
      ## sealed section this tick materialised, so the section can be
      ## re-opened later without the network (after a reboot empties a
      ## ramfs). It must not raise.
    rematerialiseConverged*: bool
      ## On a tick that is converged at the last applied sequence, open the
      ## selected manifest's sealed section again and write it (same bytes,
      ## same files): after a reboot, or a move of ``secretsDir`` onto a
      ## ramfs, the files are there again by the next tick.
    floorDir*: string
      ## Where the last-applied sequence lives when not under ``stateDir``
      ## (empty: under it). Only a falsifying test build of the ReproOS
      ## add-on sets it, to put the floor where the fetch unit can write.
    requireAttestations*: bool
      ## Refuse every manifest that does not carry the RDMF v3 attestation
      ## block (closure digests, ``issuedAt`` and maximum age, rollback
      ## floor): v1, v2, and a v3 envelope with the bundle alone. A ReproOS
      ## add-on agent sets it (spec §13 decision 14); the refusal is
      ## ``aoRejected`` with ``errorCode`` ``attestations_required``.
    floorRequired*: bool
      ## This agent is enrolled for ``target``, so its sequence floor must
      ## exist: an absent ``<target>.seq`` is a lost floor, never "nothing
      ## applied yet". The tick then refuses with ``aoFloorMissing`` before
      ## it reads or decodes any manifest, and applies nothing until the
      ## floor is re-established from an authenticated source (ReproOS
      ## add-on spec §9.1, "The sequence floor": "Bootstrap writes the floor
      ## of every target the host is enrolled for, so a missing floor on a
      ## host that has enrolment state means the floor was lost"; threat
      ## model T2, G58). Every agent on an add-on host sets it for a target
      ## it is enrolled for: the split agent's units for the target
      ## ``/etc/repro/agent.conf`` names, the full engine's agent on the
      ## add-on route. A ReproOS deploy agent that is not on an add-on host
      ## leaves it false and keeps the original rule: an absent floor is 0.

  DriftProbe* = proc(): seq[string] {.gcsafe.}
    ## Called once per tick, whatever the outcome: what changed on the host
    ## underneath the agent since the previous tick (a ReproOS add-on host:
    ## the apt hook's new events). Must not raise.

  AgentDeps* = object
    ## Test seam. ``apply`` is the apply hook. ``httpGet`` overrides the
    ## HTTP fetch (nil ⇒ the real ``std/httpclient`` path). The hermetic
    ## gates use plain-path sources so they never touch ``httpGet``.
    apply*: ApplyHook
    httpGet*: proc(url: string; timeoutMs: int):
      tuple[ok: bool; missing: bool; body: seq[byte]; error: string] {.gcsafe.}
    driftProbe*: DriftProbe
      ## nil: no drift is collected. ``runAgentTickRecorded`` calls it.
    nowUnix*: proc(): int64 {.gcsafe.}
      ## The clock the staleness check reads (seconds since the epoch);
      ## nil: the system clock. A test pins it.

  Candidate = object
    source: string
    manifest: DeployManifest
    bytes: seq[byte]

# ---------------------------------------------------------------------------
# Last-applied-sequence persistence.
#
# A tiny durable file per target: ``<stateDir>/deploy-agent/<safe-target>.seq``
# holds the highest sequence ever successfully applied for that target. The
# monotonic gate reads it before deciding to apply and rewrites it after a
# successful apply. Absent file ⇒ nothing applied yet (sequence 0 floor) --
# unless the agent is enrolled (``AgentConfig.floorRequired``), when an
# absent file is a LOST floor and the tick refuses (``aoFloorMissing``).
# ---------------------------------------------------------------------------

proc safeTargetName*(target: string): string =
  ## Filesystem-safe rendering of a target name (mirrors the Linux
  ## agent's ``safeTargetName``): keep alnum/._-, replace the rest.
  ##
  ## Exported because every per-target file under ``<stateDir>/deploy-agent``
  ## must share ONE stem — the ``.seq`` file below and the tick-status record
  ## in ``tick_status.nim`` — so a second copy of this rule cannot drift.
  result = newStringOfCap(target.len)
  for ch in target:
    if ch.isAlphaNumeric() or ch in {'.', '_', '-'}:
      result.add(ch)
    else:
      result.add('_')
  if result.len == 0:
    result = "unnamed"

proc sequenceStatePath*(cfg: AgentConfig): string =
  (if cfg.floorDir.len > 0: cfg.floorDir else: cfg.stateDir) /
    "deploy-agent" / (safeTargetName(cfg.target) & ".seq")

proc writeStateFileDurably*(path, content: string) =
  ## Replace ``path`` with ``content`` so that a crash or power cut leaves
  ## the old file or the new one, never an empty or torn one: write a
  ## temporary beside it, fsync it, rename it over ``path``, fsync the
  ## directory. The agent's floor, quarantine and pause live in such files.
  let dir = parentDir(path)
  if dir.len > 0: createDir(dir)
  when agentMutated("agent-state-plain-write"):
    writeFile(path, content)
    return
  let tmp = path & ".tmp-" & $getCurrentProcessId()
  var f: File
  if not open(f, tmp, fmWrite):
    raise newException(IOError, "cannot write " & tmp)
  try:
    f.write(content)
    f.flushFile()
    when defined(posix):
      if posix.fsync(f.getFileHandle()) != 0:
        raise newException(IOError, "fsync of " & tmp & " failed")
  finally:
    f.close()
  moveFile(tmp, path)
  when defined(posix):
    let d = posix.open(dir.cstring, O_RDONLY)
    if d >= 0:
      discard posix.fsync(d)
      discard posix.close(d)

proc floorMissing*(cfg: AgentConfig): bool =
  ## Whether ``cfg``'s agent must have a floor (``floorRequired``) and has
  ## none: nothing at all at ``sequenceStatePath``. Anything that is there
  ## -- an empty file, a directory, a link -- is not "missing": reading it
  ## fails the tick closed (``readLastAppliedSequence``).
  when agentMutated("floor-missing-reads-as-zero"):
    # FALSIFYING BUILD: an enrolled agent reads a lost floor as 0, as every
    # agent did before G58.
    return false
  let path = sequenceStatePath(cfg)
  cfg.floorRequired and not (fileExists(path) or symlinkExists(path) or
                             dirExists(path))

proc floorMissingOutcome*(cfg: AgentConfig): AgentOutcome =
  ## The tick's refusal when ``floorMissing(cfg)``: nothing was read, so it
  ## names no sequence or deployment.
  AgentOutcome(kind: aoFloorMissing, target: cfg.target,
    message: "the sequence floor " & sequenceStatePath(cfg) & " is " &
      "missing on a host enrolled for target " & cfg.target & ": it was " &
      "lost (a disk restore, a re-bootstrap), so no manifest is read and " &
      "nothing is applied until it is re-established from the sink's " &
      "record (`repro-evidence-sink addon-floor`, then `repro system addon " &
      "floor-recover`)",
    errorCode: "floor_missing")

proc readLastAppliedSequence*(cfg: AgentConfig): uint64 =
  ## The highest sequence ever applied for this target, or 0 when none.
  ## An enrolled agent (``floorRequired``) has no "none": its absent floor
  ## raises, so no caller can read a lost floor as 0.
  let path = sequenceStatePath(cfg)
  if floorMissing(cfg):
    raise newException(CatchableError, floorMissingOutcome(cfg).message)
  if cfg.floorRequired and (symlinkExists(path) or dirExists(path)):
    # An enrolled agent's floor is a regular file it wrote by rename, never
    # a link or a directory. ``fileExists`` is false for a dangling link and
    # for a directory, and a link to a file would be read through: either
    # way something other than the agent's own record would decide the
    # floor (a dangling one as 0), so it fails the tick closed instead.
    raise newException(CatchableError, "the sequence floor " & path &
      " is a link or a directory, not the agent's own file; refusing to " &
      "read a floor from it (remove it, then re-establish the floor with " &
      "`repro system addon floor-recover`)")
  if not fileExists(path):
    return 0'u64
  let text = readFile(path).strip()
  if text.len == 0:
    # Fail closed: an empty floor is a torn write or tampering, never
    # "nothing applied yet" (that is an absent file), so it must not let
    # an older sequence apply.
    when agentMutated("agent-state-plain-write"):
      return 0'u64
    raise newException(CatchableError,
      "empty last-applied-sequence state at " & path & "; refusing to " &
      "guess the floor (restore it, or remove it to accept any sequence)")
  try:
    result = parseBiggestUInt(text)
  except ValueError:
    # A corrupt state file must not silently allow re-applying an older
    # sequence; treat it as "unknown" but fail-safe HIGH so we don't
    # regress. Callers only ever WRITE a valid decimal, so this is a
    # tamper/corruption guard.
    raise newException(CatchableError,
      "corrupt last-applied-sequence state at " & path & ": " & text)

proc writeLastAppliedSequence*(cfg: AgentConfig; sequence: uint64) =
  writeStateFileDurably(sequenceStatePath(cfg), $sequence & "\n")

proc floorText*(cfg: AgentConfig): string =
  ## The floor as a tick's heartbeat reports it (``floor``): its decimal,
  ## ``missing`` when there is no file, ``unreadable`` when there is one
  ## that does not parse. Never raises. The sink's record of it is what a
  ## lost floor is recovered from (``repro-evidence-sink addon-floor``).
  let path = sequenceStatePath(cfg)
  if not (fileExists(path) or symlinkExists(path) or dirExists(path)):
    return "missing"
  try:
    let text = readFile(path).strip()
    if text.len == 0 or not text.allCharsInSet(Digits) or text.len > 20:
      return "unreadable"
    $parseBiggestUInt(text)
  except CatchableError:
    "unreadable"

# ---------------------------------------------------------------------------
# Quarantine (``aoRolledBack``) and the operator's pause (``aoPaused``).
#
# A deployment whose apply was reverted is recorded, with its sequence, in
# ``<stateDir>/deploy-agent/<safe-target>.quarantine``; the agent does not
# apply it again, and a strictly higher sequence clears the record when it
# applies. A local operator rollback writes ``<stateDir>/deploy-agent/pause``
# (``key=value`` lines: ``generation``, ``operator``, ``at``); while it
# exists every tick reports ``aoPaused`` and applies nothing.
# ---------------------------------------------------------------------------

proc quarantinePath*(cfg: AgentConfig): string =
  cfg.stateDir / "deploy-agent" / (safeTargetName(cfg.target) & ".quarantine")

proc readQuarantine*(cfg: AgentConfig):
    tuple[found: bool; sequence: uint64; deploymentId: string] =
  ## The quarantined deployment, if any. A malformed record raises: a
  ## quarantine silently dropped would re-apply a known-bad generation.
  let path = quarantinePath(cfg)
  if not fileExists(path): return
  for raw in readFile(path).splitLines():
    let line = raw.strip()
    if line.len == 0 or line[0] == '#': continue
    let sp = line.find(' ')
    if sp <= 0:
      raise newException(CatchableError,
        "corrupt quarantine record at " & path & ": " & line)
    try:
      result.sequence = parseBiggestUInt(line[0 ..< sp])
    except ValueError:
      raise newException(CatchableError,
        "corrupt quarantine record at " & path & ": " & line)
    result.deploymentId = line[sp + 1 .. ^1]
    result.found = true

proc writeQuarantine*(cfg: AgentConfig; sequence: uint64; deploymentId: string) =
  let path = quarantinePath(cfg)
  createDir(parentDir(path))
  writeStateFileDurably(path,
    "# deployment reverted by its own apply; not retried\n" &
    $sequence & " " & deploymentId & "\n")

proc clearQuarantine*(cfg: AgentConfig) =
  let path = quarantinePath(cfg)
  if fileExists(path): removeFile(path)

proc pauseMarkerPath*(stateDir: string): string =
  stateDir / "deploy-agent" / "pause"

proc readPauseMarker*(stateDir: string):
    tuple[paused: bool; generation, operator, at: string] =
  let path = pauseMarkerPath(stateDir)
  if not (fileExists(path) or symlinkExists(path)): return
  result.paused = true
  try:
    for raw in readFile(path).splitLines():
      let eq = raw.find('=')
      if eq <= 0: continue
      let (k, v) = (raw[0 ..< eq].strip(), raw[eq + 1 .. ^1].strip())
      case k
      of "generation": result.generation = v
      of "operator": result.operator = v
      of "at": result.at = v
      else: discard
  except CatchableError:
    discard   # unreadable: still paused, which is the safe direction

proc pauseMarkerText*(generation, operator: string): string =
  ## The bytes of a pause marker naming ``generation`` and ``operator``
  ## (``readPauseMarker`` reads them back), stamped with the time now.
  "generation=" & generation & "\noperator=" & operator & "\nat=" &
    now().utc.format("yyyy-MM-dd'T'HH:mm:ss'Z'") & "\n"

proc writePauseMarker*(stateDir, generation, operator: string) =
  let path = pauseMarkerPath(stateDir)
  createDir(parentDir(path))
  writeStateFileDurably(path, pauseMarkerText(generation, operator))

proc clearPauseMarker*(stateDir: string): bool =
  ## Remove the marker; true when there was one.
  let path = pauseMarkerPath(stateDir)
  if fileExists(path) or symlinkExists(path):
    removeFile(path)
    return true
  false

const MaxIssuedAtFutureSkewSeconds* = 300'i64
  ## How far ahead of this host's clock a manifest's ``issuedAt`` may be
  ## before it is refused: clock skew between producer and target, not a
  ## validity period.

proc issuedAtStatePath*(cfg: AgentConfig): string =
  ## Beside the sequence floor: the ``issuedAt`` of the manifest last
  ## applied (or last seen converged), so an older signing time is refused.
  (if cfg.floorDir.len > 0: cfg.floorDir else: cfg.stateDir) /
    "deploy-agent" / (safeTargetName(cfg.target) & ".issued")

proc readLastIssuedAt*(cfg: AgentConfig): uint64 =
  let path = issuedAtStatePath(cfg)
  if not fileExists(path): return 0
  let text = readFile(path).strip()
  try: parseBiggestUInt(text)
  except ValueError:
    raise newException(CatchableError,
      "corrupt last-issuedAt state at " & path & ": " & text)

proc writeLastIssuedAt*(cfg: AgentConfig; issuedAt: uint64) =
  writeStateFileDurably(issuedAtStatePath(cfg), $issuedAt & "\n")

proc staleness*(m: DeployManifest; nowUnix: int64):
    tuple[stale: bool; ageSeconds: int64; future: bool] =
  ## Whether ``m`` is older than the maximum age it carries. A manifest
  ## without the attestation block makes no freshness claim and is never
  ## stale here (an agent that needs the claim requires the block).
  if not m.hasAttestations: return
  result.ageSeconds = nowUnix - int64(m.issuedAt)
  when agentMutated("rdmf-ignores-issued-at"):
    return
  result.stale = result.ageSeconds > 0 and
    uint64(result.ageSeconds) > m.maxAgeSeconds
  # An issuedAt in the future would otherwise be fresh forever (a producer
  # whose clock ran ahead, or a signing key used to pre-date manifests):
  # beyond a small skew it is refused as stale too.
  when not agentMutated("agent-issued-at-future-trusted"):
    if result.ageSeconds < -MaxIssuedAtFutureSkewSeconds:
      result.stale = true
      result.future = true

proc attestationRefusal*(m: DeployManifest): string =
  ## Why an agent that requires the v3 attestation block refuses ``m``,
  ## or "".
  if m.formatVersion < DeployManifestFormatVersionV3:
    return "format version " & $m.formatVersion & " is refused: this agent " &
      "requires RDMF v3 with closure digests, issuedAt and a maximum age"
  if not m.hasAttestations:
    return "this v3 manifest carries no attestation block (closure " &
      "digests, issuedAt, maximum age, rollback floor), which this agent " &
      "requires"
  ""

# ---------------------------------------------------------------------------
# Source reading (HTTP(S) / file:// / plain path).
# ---------------------------------------------------------------------------

proc isHttpSource(source: string): bool =
  source.startsWith("http://") or source.startsWith("https://")

proc isFileUrl(source: string): bool =
  source.startsWith("file://")

proc fileUrlToPath(source: string): string =
  ## ``file:///abs/path`` → ``/abs/path``. Tolerates ``file://host/path``
  ## by taking the path component of the parsed URI.
  let u = parseUri(source)
  result = u.path
  when defined(windows):
    # ``file:///C:/x`` parses to ``/C:/x`` — strip the leading slash.
    if result.len >= 3 and result[0] == '/' and result[2] == ':':
      result = result[1 .. ^1]

proc fetchDeadlineMs*(timeoutMs: int): int =
  ## The whole-fetch deadline: four per-step timeouts, and never under a
  ## minute, so a slow but honest source on a congested LAN still completes
  ## a 32 MiB manifest at a few hundred KiB/s while a trickle does not.
  max(timeoutMs * 4, 60_000)

template awaitWithin(fut: untyped; timeoutMs: int; what: string): untyped =
  ## `waitFor` with the agent's fetch timeout applied to ONE step: the
  ## headers, then each body chunk. A source that stalls mid-body is an
  ## error, not a hang.
  block:
    let f = fut
    if timeoutMs > 0 and not waitFor withTimeout(f, timeoutMs):
      raise newException(IOError, what & " timed out after " &
        $timeoutMs & " ms")
    waitFor f

const MaxManifestRedirects = 5
  ## What ``std/httpclient`` follows by default.

proc redirectTarget*(current: Uri; location: string): Uri =
  ## Where a redirect from ``current`` to ``location`` leads, resolved as
  ## ``std/httpclient`` does, and with the scheme of ``current`` for a
  ## ``//host/path``. Raises ``IOError`` for a control character (a header
  ## that was folded over two lines holds one), for another scheme than
  ## http and https, and for an address without a host.
  for c in location:
    if c < ' ' or c == '\x7f':
      raise newException(IOError, "a redirect with a control character: " &
        location.escape())
  let parsed = parseUri(location)
  if parsed.scheme.len == 0 and parsed.hostname.len == 0:
    result = current
    if parsed.path.len > 0:
      result.path = parsed.path
    result.query = parsed.query
    result.anchor = parsed.anchor
  else:
    result = parsed
    if result.scheme.len == 0:
      result.scheme = current.scheme
  if result.scheme.toLowerAscii() notin ["http", "https"]:
    raise newException(IOError, "a redirect that is neither http nor https: " &
      location.escape())
  if result.hostname.len == 0:
    raise newException(IOError, "a redirect without a host: " &
      location.escape())

proc httpGetBounded*(url: string; timeoutMs, deadlineMs: int):
    tuple[ok: bool; missing: bool; body: seq[byte]; error: string] {.gcsafe.} =
  ## Fetch a manifest source over HTTP(S) with the body bounded by
  ## ``MaxDeployManifestBytes`` WHILE it arrives (Deploy-Agent.md
  ## §Strictness). The synchronous ``HttpClient`` cannot do that: its
  ## ``request`` has parsed the whole body into memory before it returns, so
  ## a cap checked afterwards bounds nothing. The async client hands back
  ## the response after the headers and streams the body through
  ## ``bodyStream`` as this proc polls for it; stopping at the cap and
  ## closing the client closes the connection, so what is ever held is the
  ## cap plus the chunks already in flight. ``Content-Length``, when sent,
  ## refuses an oversized body before a byte of it is read, and sizes the
  ## buffer once (`min(Content-Length, cap)`) so a body under the cap is not
  ## copied through a growing seq.
  ##
  ## Two clocks bound the time. `timeoutMs` applies to each step (the
  ## headers, every chunk), so a source that stops talking is an error. A
  ## whole-fetch deadline, `fetchDeadlineMs(timeoutMs)`, applies from the
  ## request to the last byte, so a source that keeps talking but trickles
  ## (one byte per half-second never trips a per-chunk timeout; at that
  ## rate the cap is a year away) is an error too. Both raise the same
  ## `IOError`, which the tick records as a source error and retries next
  ## tick.
  {.cast(gcsafe).}:
    let isHttps = url.toLowerAscii().startsWith("https://")
    when not defined(ssl):
      if isHttps:
        return (ok: false, missing: false, body: @[],
                error: "https:// manifest source requires a build with -d:ssl; " &
                       "this binary is HTTP-only")
    var client: AsyncHttpClient
    let deadline = getMonoTime() + initDuration(milliseconds = deadlineMs)
    try:
      # Redirects are followed here, not by the client: a TLS context
      # accepts one host's certificate, so each hop needs its own. All hops
      # together have the one deadline.
      var target = parseUri(url)
      var resp: AsyncResponse
      for hop in 0 .. MaxManifestRedirects:
        let leftMs = int((deadline - getMonoTime()).inMilliseconds)
        if leftMs <= 0:
          raise newException(IOError, "fetching " & url & " exceeded the " &
            $deadlineMs & " ms deadline for the whole fetch")
        when defined(ssl):
          var ownContext: SslContext
          client = newAsyncHttpClient(maxRedirects = 0,
            sslContext = agentTlsContext(target, hop > 0, ownContext))
        else:
          client = newAsyncHttpClient(maxRedirects = 0)
        let request = client.request(target, HttpGet)
        try:
          explainingNameRefusal(target.hostname):
            resp = awaitWithin(request,
              (if timeoutMs > 0: min(timeoutMs, leftMs) else: leftMs),
              "fetching " & url)
        finally:
          # After the wait, not before it: `withTimeout` replaces the
          # callbacks a future has.
          when defined(ssl):
            if ownContext != nil: ownContext.destroyAfter(request)
        let location = resp.headers.getOrDefault("location").toString
        if hop == MaxManifestRedirects or location.len == 0 or
            resp.code notin [Http301, Http302, Http303, Http307, Http308]:
          break
        target = redirectTarget(target, location)
        client.close()
      if resp.code == Http404:
        return (ok: false, missing: true, body: @[], error: "404")
      if not resp.code.is2xx:
        return (ok: false, missing: false, body: @[],
                error: "HTTP " & $resp.code)
      var declared = 0
      if resp.headers.hasKey("Content-Length"):
        try:
          declared = parseInt(resp.headers["Content-Length"])
        except ValueError:
          return (ok: false, missing: false, body: @[],
                  error: "unparseable Content-Length header")
        if declared > MaxDeployManifestBytes:
          return (ok: false, missing: false, body: @[],
                  error: "manifest body of " & $declared & " bytes exceeds " &
                    "the " & $MaxDeployManifestBytes & "-byte cap")
      var bytes = newSeqOfCap[byte](
        if declared > 0: min(declared, MaxDeployManifestBytes) else: 0)
      while true:
        let left = deadline - getMonoTime()
        if left <= DurationZero:
          raise newException(IOError, "reading the manifest body from " & url &
            " exceeded the " & $deadlineMs & " ms deadline " &
            "for the whole fetch (" & $bytes.len & " bytes received)")
        # The per-chunk wait is clamped to what is left of the deadline, and
        # a wait that ends because the deadline did is reported as the
        # deadline, not as a chunk timeout.
        let leftMs = int(left.inMilliseconds) + 1
        let stepMs = if timeoutMs > 0: min(timeoutMs, leftMs) else: leftMs
        let (more, chunk) =
          try:
            awaitWithin(resp.bodyStream.read(), stepMs,
              "reading the manifest body from " & url)
          except IOError as e:
            if stepMs == leftMs:
              raise newException(IOError, "reading the manifest body from " &
                url & " exceeded the " & $deadlineMs & " ms deadline for " &
                "the whole fetch (" & $bytes.len & " bytes received)")
            raise e
        if not more: break
        if bytes.len + chunk.len > MaxDeployManifestBytes:
          return (ok: false, missing: false, body: @[],
                  error: "manifest body exceeds the " &
                    $MaxDeployManifestBytes & "-byte cap")
        let at = bytes.len
        bytes.setLen(at + chunk.len)
        for i, ch in chunk:
          bytes[at + i] = byte(ch)
      return (ok: true, missing: false, body: bytes, error: "")
    except CatchableError as e:
      return (ok: false, missing: false, body: @[], error: e.msg)
    finally:
      if client != nil:
        try: client.close() except CatchableError: discard

proc defaultHttpGet*(url: string; timeoutMs: int):
    tuple[ok: bool; missing: bool; body: seq[byte]; error: string] {.gcsafe.} =
  ## The production fetch: `httpGetBounded` under the agent's whole-fetch
  ## deadline. The deadline is a parameter of the bounded form so a test
  ## can measure a trickling source in seconds rather than a minute.
  httpGetBounded(url, timeoutMs, fetchDeadlineMs(timeoutMs))

proc readSource(cfg: AgentConfig; deps: AgentDeps; source: string):
    tuple[ok: bool; missing: bool; body: seq[byte]; error: string] =
  ## Returns ``missing = true`` when the source legitimately has no
  ## manifest yet (HTTP 404 or an absent local file) — a soft miss the
  ## agent waits through, not a hard error.
  if isHttpSource(source):
    let getter = if deps.httpGet != nil: deps.httpGet else: defaultHttpGet
    return getter(source, cfg.fetchTimeoutMs)
  let path = if isFileUrl(source): fileUrlToPath(source) else: source
  if not fileExists(path):
    return (ok: false, missing: true, body: @[], error: "no file at " & path)
  try:
    let text = readFile(path)
    var bytes = newSeq[byte](text.len)
    for i, ch in text:
      bytes[i] = byte(ch)
    return (ok: true, missing: false, body: bytes, error: "")
  except CatchableError as e:
    return (ok: false, missing: false, body: @[], error: e.msg)

# ---------------------------------------------------------------------------
# The tick.
# ---------------------------------------------------------------------------

type
  Selection* = object
    ## What polling, decoding, verifying and selecting produced: either a
    ## ``manifest`` (``found``) with the bytes it was decoded from, or the
    ## ``outcome`` that ends the tick without one.
    found*: bool
    outcome*: AgentOutcome
    manifest*: DeployManifest
    bytes*: seq[byte]
    source*: string

proc selectManifest*(cfg: AgentConfig; deps: AgentDeps): Selection =
  ## Steps 1-4 of the tick: poll every source, decode, verify signature
  ## and anchor membership, and select the highest sequence, refusing an
  ## ambiguous tie. Nothing is written. A ReproOS add-on host runs this in
  ## its unprivileged fetch unit, and the apply unit runs the whole tick
  ## again over its own copy of the selected envelope.
  doAssert cfg.target.len > 0, "agent target must be set"
  doAssert not cfg.anchors.isNil, "agent allowed-signers must be set"

  var trusted: seq[Candidate] = @[]
  # -- POLL + DECODE + VERIFY --------------------------------------------
  for source in cfg.sources:
    let r = readSource(cfg, deps, source)
    if r.missing:
      continue                     # soft miss — no manifest at this source
    if not r.ok:
      return Selection(outcome: AgentOutcome(kind: aoSourceError, target: cfg.target,
        message: "source read failed for " & source & ": " & r.error,
        errorCode: "source_read_failed"))
    var m: DeployManifest
    try:
      m = decodeManifest(r.body)
    except CatchableError as e:
      return Selection(outcome: AgentOutcome(kind: aoRejected, target: cfg.target,
        message: "manifest decode failed for " & source & ": " & e.msg,
        errorCode: "malformed_manifest"))
    # Per-target schema: a manifest for another target is IGNORED. This
    # is not an error — a shared source may carry many targets.
    if m.target != cfg.target:
      continue
    # TRUST GATE: signature verifies AND signer is an allowed signer.
    if not verifyTrusted(m, cfg.anchors):
      # Distinguish "bad crypto" from "untrusted key" for the diagnostic.
      let why =
        if verifySignature(m):
          "signed by a key that is NOT in the allowed-signers set"
        else:
          "signature verification failed (tampered or wrong key)"
      return Selection(outcome: AgentOutcome(kind: aoRejected, target: cfg.target,
        sequence: m.sequence, deploymentId: m.deploymentId,
        message: "manifest from " & source & " REJECTED: " & why,
        errorCode: "verification_failed"))
    trusted.add(Candidate(source: source, manifest: m, bytes: r.body))

  if trusted.len == 0:
    return Selection(outcome: AgentOutcome(kind: aoWaiting, target: cfg.target,
      message: "no desired-state manifest for target " & cfg.target))

  # -- SELECT HIGHEST VALID SEQUENCE -------------------------------------
  # Several sources may serve the same sequence and deployment signed at
  # different times (a mirror that froze before the producer re-signed).
  # The latest signature is the one selected, so the verdict -- applied,
  # aoStale, issued_at_regressed -- never depends on the order the sources
  # are listed in. Identical (sequence, issuedAt) pairs fall back to the
  # envelope bytes, which keeps the choice a function of the set alone.
  trusted.sort(proc (a, b: Candidate): int =
    result = cmp(a.manifest.sequence, b.manifest.sequence)
    # The falsifying build compares the sequence alone: the sort is stable,
    # so equal sequences keep their source order and the last-listed copy
    # wins, whatever its signing time.
    when agentMutated("agent-select-by-source-order"):
      return
    if result == 0: result = cmp(a.manifest.issuedAt, b.manifest.issuedAt)
    if result == 0:
      for i in 0 ..< min(a.bytes.len, b.bytes.len):
        result = cmp(a.bytes[i], b.bytes[i])
        if result != 0: return
      result = cmp(a.bytes.len, b.bytes.len))
  let selected = trusted[^1].manifest
  # Ambiguity: another candidate ties the highest sequence with a
  # DIFFERENT deploymentId ⇒ the desired state is not well-defined.
  for c in trusted:
    if c.manifest.sequence == selected.sequence and
       c.manifest.deploymentId != selected.deploymentId:
      return Selection(outcome: AgentOutcome(kind: aoAmbiguous, target: cfg.target,
        sequence: selected.sequence,
        message: "ambiguous desired state: multiple deployments share " &
          "sequence " & $selected.sequence,
        errorCode: "ambiguous_sequence"))
  result = Selection(found: true, manifest: selected,
    bytes: trusted[^1].bytes, source: trusted[^1].source)

proc openIntoSecretsDir(cfg: AgentConfig; selected: DeployManifest;
                        checkOnly = false):
    tuple[ok: bool; errorCode, message: string] =
  ## Open ``selected``'s sealed section with the recipient key and write it
  ## under ``secretsDir`` -- after ``secretsDirCheck`` has accepted the
  ## directory, so a directory that may not hold plaintext is refused
  ## before the key is read or a byte is decrypted.
  ##
  ## ``checkOnly``: write nothing (an operator's plan). The section is
  ## opened to show it opens, except through a ``secretsOpener``: that
  ## opener writes what it opens, and opening it here instead would hold
  ## the plaintext in ordinary, swappable memory.
  if cfg.secretsKeyPath.len == 0 or cfg.secretsDir.len == 0:
    return (false, "secrets_not_configured",
      "manifest carries a sealed secrets section but this agent " &
      "has no --secrets-key/--secrets-dir configured; refusing to apply " &
      "desired state whose secrets would be missing")
  if cfg.secretsDirCheck != nil:
    let why = cfg.secretsDirCheck(cfg.secretsDir)
    if why.len > 0:
      return (false, "secrets_dir_not_ramfs",
        "the sealed section was not opened: --secrets-dir " &
        cfg.secretsDir & " may not hold plaintext: " & why)
  try:
    if cfg.secretsOpener != nil:
      if not checkOnly:
        discard cfg.secretsOpener(selected, cfg.secretsWriteRoot & cfg.secretsDir)
    else:
      let recipientKey = peerAuth.loadPrivateKeyFile(cfg.secretsKeyPath)
      let opened = openSecrets(recipientKey, selected.target, selected.secrets)
      if not checkOnly:
        discard materialiseSecrets(opened, cfg.secretsWriteRoot & cfg.secretsDir,
                                   requireRamfs = cfg.secretsRequireRamfs)
  except CatchableError as e:
    return (false, "secrets_failed",
      "sealed secrets could not be opened: " & e.msg)
  (true, "", "")

proc gateSelected*(cfg: AgentConfig; deps: AgentDeps;
                   selected: DeployManifest; readOnly = false):
    tuple[pending: bool; outcome: AgentOutcome] =
  ## The checks a selected manifest passes before anything is applied:
  ## the attestation format, freshness, the signing-time floor, the pause,
  ## monotonicity and the quarantine. ``pending`` is true when ``selected``
  ## is a strictly newer sequence the agent would apply; otherwise
  ## ``outcome`` says why not (converged included).
  ##
  ## ``readOnly``: write nothing, not even the signing time a converged
  ## re-signature advances (an operator's plan, Add-On spec §10.1).
  # -- LOST FLOOR (ReproOS add-on spec §9.1, threat model T2, G58) --------
  # An enrolled agent whose floor is gone cannot tell a replayed older
  # sequence from a new one. ``runAgentTick`` refuses before it reads a
  # manifest at all; an operator's plan or apply (spec §10.1) reaches this
  # gate with a manifest selected, and refuses here the same way.
  if floorMissing(cfg):
    return (false, floorMissingOutcome(cfg))

  # -- FORMAT (an agent that requires the v3 attestation block) ----------
  if cfg.requireAttestations:
    let refusal = attestationRefusal(selected)
    if refusal.len > 0:
      return (false, AgentOutcome(kind: aoRejected, target: cfg.target,
        sequence: selected.sequence, deploymentId: selected.deploymentId,
        message: "manifest REJECTED: " & refusal,
        errorCode: "attestations_required"))

  # -- FRESHNESS (RDMF v3) -----------------------------------------------
  # Before monotonicity on purpose: a frozen mirror serves exactly the
  # sequence already applied, which would otherwise read as converged.
  let nowSec = if deps.nowUnix != nil: deps.nowUnix() else: getTime().toUnix()
  let age = staleness(selected, nowSec)
  if age.stale:
    return (false, AgentOutcome(kind: aoStale, target: cfg.target,
      sequence: selected.sequence, deploymentId: selected.deploymentId,
      message: (if age.future:
          "manifest at sequence " & $selected.sequence & " claims to be " &
          "issued " & $(-age.ageSeconds) & " s in the future, beyond the " &
          $MaxIssuedAtFutureSkewSeconds & " s skew allowed: the producer's " &
          "or this host's clock is wrong"
        else:
          "manifest at sequence " & $selected.sequence & " was issued " &
          $age.ageSeconds & " s ago, past its maximum age of " &
          $selected.maxAgeSeconds & " s: the source may be frozen"),
      errorCode: (if age.future: "issued_in_future" else: "stale_manifest")))
  # A signing time older than the one last accepted is a replay of an
  # older signature, whatever this host's clock says (it may have none
  # worth trusting: no RTC, unauthenticated NTP).
  when not agentMutated("agent-issued-at-future-trusted"):
    if selected.hasAttestations:
      let lastIssued = readLastIssuedAt(cfg)
      if selected.issuedAt < lastIssued:
        return (false, AgentOutcome(kind: aoStale, target: cfg.target,
          sequence: selected.sequence, deploymentId: selected.deploymentId,
          message: "manifest at sequence " & $selected.sequence & " was " &
            "issued at " & $selected.issuedAt & ", before the manifest this " &
            "host last accepted (" & $lastIssued & "): an older signature " &
            "is being replayed",
          errorCode: "issued_at_regressed"))

  # -- PAUSE (a local operator rollback, spec §9.3 of the add-on) --------
  # The falsifying build ``agent-ignores-pause`` leaves this check out, so
  # the gates that rely on it (threat model C64, T30) must go red.
  when not agentMutated("agent-ignores-pause"):
    let pause = readPauseMarker(cfg.stateDir)
    if pause.paused:
      return (false, AgentOutcome(kind: aoPaused, target: cfg.target,
        sequence: selected.sequence, deploymentId: selected.deploymentId,
        message: "paused by a local rollback to generation " &
          pause.generation & " (operator " & pause.operator & ", " & pause.at &
          "); `repro system addon resume` lets the agent converge again",
        errorCode: "paused"))

  # -- MONOTONICITY ------------------------------------------------------
  let lastApplied = readLastAppliedSequence(cfg)
  if selected.sequence <= lastApplied:
    if not readOnly and selected.hasAttestations and selected.sequence == lastApplied and
        selected.issuedAt > readLastIssuedAt(cfg):
      writeLastIssuedAt(cfg, selected.issuedAt)
    return (false, AgentOutcome(kind: aoConverged, target: cfg.target,
      sequence: selected.sequence, deploymentId: selected.deploymentId,
      message: "already converged at sequence " & $lastApplied &
        " (selected " & $selected.sequence & " is not newer)"))

  # -- QUARANTINE --------------------------------------------------------
  # A reverted deployment is not retried: each retry would take the
  # service down for the confirmation timeout again. Only a strictly
  # higher sequence moves on (and clears the record when it applies).
  # The falsifying build ``agent-ignores-quarantine`` leaves this check
  # out, so the gates that rely on it (threat model C64) must go red.
  when not agentMutated("agent-ignores-quarantine"):
    let q = readQuarantine(cfg)
    if q.found and selected.sequence <= q.sequence:
      return (false, AgentOutcome(kind: aoRolledBack, target: cfg.target,
        sequence: selected.sequence, deploymentId: selected.deploymentId,
        message: "deployment " & q.deploymentId & " at sequence " &
          $q.sequence & " was reverted and is quarantined; publish a " &
          "higher sequence to move on",
        errorCode: "quarantined"))
  (true, AgentOutcome(kind: aoWaiting, target: cfg.target,
    sequence: selected.sequence, deploymentId: selected.deploymentId))

proc acceptSecrets*(cfg: AgentConfig; selected: DeployManifest;
                    checkOnly = false): tuple[ok: bool; outcome: AgentOutcome] =
  ## The selected manifest's sealed section, accepted before the apply
  ## (``ok`` false: ``outcome`` is the ``aoSecretsFailed`` refusal).
  ##
  ## ``checkOnly``: open the section with the recipient key, to show it
  ## opens, and write nothing (an operator's plan). A ``secretsSink``
  ## stages what it accepts, so it is not called then.

  # -- SECRETS (before the apply, because the apply consumes them) -------
  #
  # Ordering is load-bearing. `register-runner.ps1` reads the registration
  # token during the apply, so the token has to be on disk before the apply
  # starts, not after it. Equally, a failure here must NOT fall through to the
  # apply: converging desired state that depends on a secret which never
  # arrived produces a box that looks applied and cannot run a job -- the exact
  # shape of failure this campaign keeps rediscovering.
  result.ok = true
  if checkOnly and cfg.secretsSink != nil:
    return     # the sink stages what it accepts: nothing to open here
  if selected.hasSecrets and cfg.secretsSink != nil:
    let refused = cfg.secretsSink(selected)
    if refused.len > 0:
      return (false, AgentOutcome(kind: aoSecretsFailed, target: cfg.target,
        sequence: selected.sequence, deploymentId: selected.deploymentId,
        message: "sealed secrets were not accepted: " & refused,
        errorCode: "secrets_failed"))
  elif selected.hasSecrets:
    let r = openIntoSecretsDir(cfg, selected, checkOnly)
    if not r.ok:
      return (false, AgentOutcome(kind: aoSecretsFailed, target: cfg.target,
        sequence: selected.sequence, deploymentId: selected.deploymentId,
        message: r.message, errorCode: r.errorCode))

proc applySelected*(cfg: AgentConfig; deps: AgentDeps;
                    selected: DeployManifest;
                    envelope: seq[byte] = @[]): AgentOutcome =
  ## Apply ``selected`` (gated and its secrets accepted) through
  ## ``deps.apply`` and, when it took, record its sequence and signing
  ## time: the tail of a tick, and of an operator's apply of a reviewed
  ## plan (Add-On spec §10.1). ``envelope`` is ``selected``'s verified
  ## bytes, given to ``keepSealed`` once its sequence is recorded.
  doAssert deps.apply != nil, "agent apply hook must be set"
  # -- APPLY (strictly-higher valid sequence) ----------------------------
  # An add-on host whose base left the supported matrix refuses every apply
  # with the typed ``EAddOnUnsupportedBase`` (add-on spec §7.9), which an
  # apply hook lets through rather than folding it into a message: an
  # operator must act, a retry cannot fix it. The sequence is not recorded,
  # so the same manifest applies once the base is fixed.
  var applied: tuple[ok: bool; message: string]
  try:
    applied = deps.apply(selected)
  except EAddOnUnsupportedBase as e:
    return AgentOutcome(kind: aoUnsupportedBase, target: cfg.target,
      sequence: selected.sequence, deploymentId: selected.deploymentId,
      message: "the host's base is outside the supported matrix at " &
        "sequence " & $selected.sequence & ": " & e.msg,
      errorCode: "unsupported_base")
  except EApplyNeedsOperator as e:
    return AgentOutcome(kind: aoOperatorAction, target: cfg.target,
      sequence: selected.sequence, deploymentId: selected.deploymentId,
      message: "sequence " & $selected.sequence & " needs an operator: " &
        e.msg,
      errorCode: "operator_action_required")
  except EApplyFailedAtFloor as e:
    writeLastAppliedSequence(cfg, selected.sequence)
    if selected.hasAttestations: writeLastIssuedAt(cfg, selected.issuedAt)
    clearQuarantine(cfg)
    if selected.hasSecrets and cfg.secretsSink == nil and cfg.keepSealed != nil and
      envelope.len > 0:
      cfg.keepSealed(selected, envelope)
    return AgentOutcome(kind: aoApplyFailed, target: cfg.target,
      sequence: selected.sequence, deploymentId: selected.deploymentId,
      message: "sequence " & $selected.sequence & " failed after its " &
        "switch and stays applied, because its rollback floor " &
        $selected.rollbackFloor & " forbids reverting: " & e.msg,
      errorCode: "failed_at_floor")
  except EApplyRolledBack as e:
    writeQuarantine(cfg, selected.sequence, selected.deploymentId)
    return AgentOutcome(kind: aoRolledBack, target: cfg.target,
      sequence: selected.sequence, deploymentId: selected.deploymentId,
      message: "apply of sequence " & $selected.sequence & " was reverted " &
        "and the deployment is quarantined: " & e.msg,
      errorCode: "rolled_back")
  if not applied.ok:
    return AgentOutcome(kind: aoApplyFailed, target: cfg.target,
      sequence: selected.sequence, deploymentId: selected.deploymentId,
      message: "apply failed at sequence " & $selected.sequence & ": " &
        applied.message,
      errorCode: "apply_failed")

  # Persist only AFTER a successful apply so a failed apply never advances
  # the monotonic floor (a wrong-signer/failed manifest can't poison it).
  writeLastAppliedSequence(cfg, selected.sequence)
  if selected.hasAttestations: writeLastIssuedAt(cfg, selected.issuedAt)
  clearQuarantine(cfg)
  # The section just applied is the one a reboot re-materialises from;
  # kept only once its sequence is the floor, so it never names secrets of
  # a deployment this host does not run.
  if selected.hasSecrets and cfg.secretsSink == nil and cfg.keepSealed != nil and
      envelope.len > 0:
    cfg.keepSealed(selected, envelope)
  return AgentOutcome(kind: aoApplied, target: cfg.target,
    sequence: selected.sequence, deploymentId: selected.deploymentId,
    message: "applied sequence " & $selected.sequence & ": " &
      applied.message)

proc runAgentTick*(cfg: AgentConfig; deps: AgentDeps): AgentOutcome =
  ## One poll+verify+apply pass. Pure with respect to injected deps —
  ## the only side effects are the durable last-applied-sequence file
  ## (on a successful apply) and whatever ``deps.apply`` does.
  doAssert deps.apply != nil, "agent apply hook must be set"
  # -- LOST FLOOR (ReproOS add-on spec §9.1, threat model T2, G58) --------
  # First, before a manifest is read or decoded: an enrolled agent whose
  # floor is gone cannot tell a replayed older sequence from a new one.
  if floorMissing(cfg):
    return floorMissingOutcome(cfg)
  let sel = selectManifest(cfg, deps)
  if not sel.found:
    return sel.outcome
  let selected = sel.manifest
  let gate = gateSelected(cfg, deps, selected)
  if not gate.pending:
    # The deployment this host already runs, whose secrets a reboot (a
    # ramfs is empty after one) or a move of the directory onto a ramfs
    # took away: written again, from the same signed section. Only the
    # sequence applied last: an older one's secrets are not this host's.
    if gate.outcome.kind == aoConverged and cfg.rematerialiseConverged and
        cfg.secretsSink == nil and selected.hasSecrets and
        selected.sequence == readLastAppliedSequence(cfg):
      let r = openIntoSecretsDir(cfg, selected)
      if not r.ok:
        return AgentOutcome(kind: aoSecretsFailed, target: cfg.target,
          sequence: selected.sequence, deploymentId: selected.deploymentId,
          message: "converged at sequence " & $selected.sequence &
            ", and its secrets could not be written again: " & r.message,
          errorCode: r.errorCode)
      if cfg.keepSealed != nil: cfg.keepSealed(selected, sel.bytes)
    return gate.outcome
  let secrets = acceptSecrets(cfg, selected)
  if not secrets.ok:
    return secrets.outcome
  applySelected(cfg, deps, selected, sel.bytes)

# ---------------------------------------------------------------------------
# Allowed-signers helpers.
# ---------------------------------------------------------------------------

proc anchorsFromKeypairs*(keys: openArray[peerAuth.PublicKeyBytes]):
    peerAuth.TrustAnchors =
  ## Build an allowed-signers set from raw ECDSA-P256 public keys. Thin
  ## wrapper over ``peerAuth.newTrustAnchors`` + ``addAnchor`` so callers
  ## and tests don't reach into the peer-cache module directly.
  result = peerAuth.newTrustAnchors()
  for k in keys:
    peerAuth.addAnchor(result, k)

proc loadAllowedSigners*(path: string): peerAuth.TrustAnchors =
  ## Load the allowed-signers file (one 130-char hex ECDSA-P256 pubkey per
  ## line — the cache's trust-anchor format, reused verbatim). This is the
  ## production wiring's counterpart of the Linux agent's OpenSSH
  ## ``allowed-signers`` file.
  peerAuth.loadTrustAnchors(path)
