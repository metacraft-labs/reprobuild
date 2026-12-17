## The full engine's ``repro deploy-agent`` on an add-on host, split as the
## add-on agent is (ReproOS Add-On Mode §9, §9.1; §13 decision 199;
## milestone A20; threat model T8, T10, T12, deviation D8).
##
## The engine's agent runs as root, from the host's own unit. On an add-on
## host its tick is two processes:
##
## * **The fetch half**, ``reprobuild deploy-agent fetch-stage``: a
##   transient unit of PID 1 under a dynamic user, with the add-on fetch
##   unit's confinement (``engineFetchArgv``: no capability, the CONF-1
##   floor, the recipient key, the agent's state and the secrets directory
##   hidden, IP egress only to the manifest and cache origins, no DNS). It
##   polls the sources, decodes and verifies the manifests, selects one,
##   compiles a source profile, substitutes the build actions' outputs from
##   the caches (extracting their archives) and downloads the ``.deb``s --
##   ``agent_split.runAgentFetch``, the add-on fetch unit's own body -- and
##   publishes one staging directory.
## * **The root half**, the engine process itself, which first leaves the
##   network: ``dropRootNetwork`` moves it into a new, empty network
##   namespace (only a loopback that is down), before anything is fetched.
##   It copies the staging directory through ``O_NOFOLLOW`` descriptors into
##   its own directory and acts only on that copy: the envelope is decoded
##   and verified again by the tick (signature, anchors, the v3 block,
##   freshness, floor, pause, quarantine), the compiled profile is applied
##   only at the signed pin, every staged output is hashed against the
##   pinned closure digest before it is moved into the store, each ``.deb``
##   against its lock, and the sealed section is opened into the ramfs
##   ``--secrets-dir``. It reaches PID 1 only over ``AF_UNIX`` (the
##   transient units, ``systemctl``), which a network namespace does not
##   govern.
##
## Origins given as names are resolved by a third, smaller transient unit
## (``resolveUnprivileged``: ``getent ahosts`` as a dynamic user with no
## capability), whose output the root half reads only as IP literals; the
## fetch unit sees the result as its ``/etc/hosts``. Unlike the add-on
## agent's origins, pinned when generation 0 is rendered, these are
## resolved on every tick: a resolver that lies can point the fetch unit at
## an address of its choosing, which gives an unprivileged process with
## nothing secret another peer, and nothing it stages is applied unless
## the producer signed it.

import std/[algorithm, net, os, posix, strutils, uri]

import repro_binary_cache_client/caches_config
import repro_deploy_agent/agent
import repro_deploy_agent/apply_hook
import repro_deploy_agent/manifest
import repro_deploy_agent/tick_record
import repro_deploy_agent/tick_status
import repro_dsl_stdlib/packages/apt_closure
import repro_infra/host_exec
import repro_profile

import ./agent_split
import ./agent_switch
import ./store_custody

var CloneNewNet {.importc: "CLONE_NEWNET", header: "<sched.h>".}: cint
proc c_unshare(flags: cint): cint {.importc: "unshare", header: "<sched.h>".}

const
  EngineFetchStateName* = "repro-engine-agent-fetch"
    ## The fetch half's ``StateDirectory=`` (a dynamic user's: under
    ## ``/var/lib/private``).
  EngineFetchTimeoutSec* = 1800
  ResolveTimeoutSec* = 60
  CredentialPrefix* = "credential:"
    ## A fetch-half argument naming a file systemd handed it with
    ## ``LoadCredential=`` (``$CREDENTIALS_DIRECTORY/<name>``): the root
    ## half's local files -- a manifest path, the allowed signers -- reach
    ## the dynamic user that way, read by PID 1, never made readable to it.
  EngineFetchPath* = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:" &
                     "/sbin:/bin"
  GetentCandidates* = ["/usr/bin/getent", "/bin/getent"]
  EngineHostsDir* = "/run/repro-engine-agent"
    ## Where the root half writes the fetch half's ``/etc/hosts`` (``0755``
    ## root; the file ``0644``): outside every path the fetch half hides.

proc engineStagingRoot*(hostRoot = ""): string =
  ## Where the root half reads the fetch half's staging: the dynamic
  ## user's real state directory, as ``hostRoot`` (PID 1's view) shows it.
  let priv = hostRoot & "/var/lib/private" / EngineFetchStateName / "staging"
  if dirExists(priv): priv
  else: hostRoot & "/var/lib" / EngineFetchStateName / "staging"

# ---------------------------------------------------------------------------
# The root half leaves the network.
# ---------------------------------------------------------------------------

proc dropRootNetwork*(): string =
  ## Move this thread -- the root half -- into a new network namespace,
  ## which holds only a loopback interface that is down: no route, no
  ## address, no peer (network_namespaces(7)). Every child it starts
  ## inherits it. Returns "" or why not; the caller refuses to go on
  ## without it. Transient units are started by PID 1 over ``AF_UNIX``,
  ## so they keep the host's namespaces.
  if c_unshare(CloneNewNet) != 0:
    return "unshare(CLONE_NEWNET): " & osErrorMsg(osLastError())
  ""

# ---------------------------------------------------------------------------
# Origins.
# ---------------------------------------------------------------------------

proc isHttpOrigin(s: string): bool =
  s.startsWith("http://") or s.startsWith("https://")

proc originHost*(url: string): string =
  ## The host of an ``http(s)://`` URL ("" for anything else).
  if not isHttpOrigin(url): return ""
  try: parseUri(url).hostname except CatchableError: ""

proc isIpLiteral*(s: string): bool =
  try:
    discard parseIpAddress(s)
    true
  except ValueError:
    false

proc cacheOrigins*(): seq[string] =
  ## The caches ``caches.conf`` names: the fetch half substitutes from
  ## them, so they are origins too.
  try:
    for e in loadEndpoints():
      if e.baseUrl.len > 0: result.add(e.baseUrl)
  except CatchableError:
    discard

proc isLocalAddress*(a: IpAddress): bool =
  ## Loopback, link-local or unspecified: addresses on this host or its
  ## link (a metadata service at 169.254.169.254, a local daemon on
  ## 127.0.0.1) that no remote origin has.
  case a.family
  of IpAddressFamily.IPv4:
    let b = a.address_v4
    b[0] == 127 or (b[0] == 169 and b[1] == 254) or
      (b[0] == 0 and b[1] == 0 and b[2] == 0 and b[3] == 0)
  of IpAddressFamily.IPv6:
    let b = a.address_v6
    var zero = true
    for i in 0 ..< 15:
      if b[i] != 0: zero = false
    (zero and b[15] in [0'u8, 1'u8]) or
      (b[0] == 0xfe and (b[1] and 0xc0) == 0x80)

proc parseGetent*(output: string): seq[string] =
  ## The addresses ``getent ahosts`` printed: the first field of each line,
  ## kept only when it parses as an IP address that is not loopback,
  ## link-local or unspecified (``isLocalAddress``): ``IPAddressAllow=``
  ## opens every port of an address, so a resolver that answered with one
  ## would open the host's own services to the fetch half. (An origin the
  ## operator gave as such a literal is used as it is.) Nothing else of
  ## what the unprivileged resolver said is used.
  for line in output.splitLines():
    let f = line.splitWhitespace()
    if f.len == 0: continue
    var a: IpAddress
    try: a = parseIpAddress(f[0])
    except ValueError: continue
    if isLocalAddress(a): continue
    if f[0] notin result: result.add(f[0])

proc resolveArgv*(systemdRun, getent, name: string): seq[string] =
  ## ``getent ahosts <name>`` as a transient unit under a dynamic user,
  ## with no capability and nothing of the host's state to read.
  @[systemdRun, "--quiet", "--wait", "--pipe", "--collect",
    "--service-type=exec",
    "--property=DynamicUser=yes",
    "--property=CapabilityBoundingSet=",
    "--property=AmbientCapabilities=",
    "--property=NoNewPrivileges=yes",
    "--property=ProtectSystem=strict",
    "--property=ProtectHome=yes",
    "--property=PrivateTmp=yes",
    "--property=PrivateDevices=yes",
    "--property=InaccessiblePaths=-/var/lib/repro -/var/lib/repro-hwm",
    "--property=RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6",
    "--property=RuntimeMaxSec=" & $ResolveTimeoutSec,
    "--", getent, "ahosts", name]

proc resolveUnprivileged*(names: openArray[string]):
    tuple[hosts: seq[tuple[address, name: string]]; unresolved: seq[string];
          error: string] =
  ## Each name's addresses, asked of the host's resolver by an
  ## unprivileged transient unit (``resolveArgv``). A name that does not
  ## resolve (to a remote address) is listed in ``unresolved`` and left
  ## out, not fatal: the fetch half then cannot reach it and reports that
  ## itself -- a source error for a manifest origin, a miss for a cache --
  ## so one cache whose name does not resolve does not stop a tick that
  ## needs no cache. ``error`` is only for a host that cannot resolve at
  ## all (no systemd-run or getent).
  let systemdRun = resolveHostTool(SystemdRunCandidates)
  let getent = resolveHostTool(GetentCandidates)
  if systemdRun.len == 0 or getent.len == 0:
    result.error = "systemd-run or getent is not installed; the origins " &
      "cannot be resolved without the root half"
    return
  for name in names:
    let r = runHostTool(resolveArgv(systemdRun, getent, name),
      mergeStderr = false, timeoutSec = ResolveTimeoutSec + 5)
    let addrs = if r.exitCode == 0: parseGetent(r.output) else: @[]
    if addrs.len == 0:
      result.unresolved.add(name & " (getent exit " & $r.exitCode & ")")
      continue
    for a in addrs:
      if (a, name) notin result.hosts: result.hosts.add((a, name))
  result.hosts.sort()

proc renderHosts*(hosts: openArray[tuple[address, name: string]]): string =
  result = "# Reprobuild engine deploy agent: this tick's origins.\n" &
           "127.0.0.1 localhost\n::1 localhost\n"
  for h in hosts: result.add(h.address & " " & h.name & "\n")

# ---------------------------------------------------------------------------
# The fetch half's unit.
# ---------------------------------------------------------------------------

proc engineFetchArgv*(systemdRun, engineExe, target: string;
                      sources: seq[string]; allowedSigners: string;
                      allowedAddresses: seq[string]; hostsFile: string;
                      hidden: seq[string]; fetchTimeoutMs: int): seq[string] =
  ## The ``systemd-run`` command line of the fetch half: the add-on fetch
  ## unit's confinement (``generation0.unobservedFetchUnit``, spec §9.1)
  ## as transient properties. ``sources`` are URLs or local files; a local
  ## file and ``allowedSigners`` are passed with ``LoadCredential=`` and
  ## named ``credential:<id>`` on the fetch half's command line.
  ## ``hidden`` is every path of the root half's the fetch half must not
  ## read (its state directory, the recipient key, the secrets directory).
  var props = @[
    "DynamicUser=yes",
    "StateDirectory=" & EngineFetchStateName,
    "CapabilityBoundingSet=",
    "AmbientCapabilities=",
    "NoNewPrivileges=yes",
    "ProtectSystem=strict",
    "ProtectHome=yes",
    "PrivateTmp=yes",
    "PrivateDevices=yes",
    "ProtectKernelTunables=yes",
    "ProtectKernelModules=yes",
    "ProtectKernelLogs=yes",
    "ProtectControlGroups=yes",
    "ProtectClock=yes",
    "ProtectHostname=yes",
    "ProtectProc=invisible",
    "RestrictNamespaces=yes",
    "RestrictRealtime=yes",
    "RestrictSUIDSGID=yes",
    "LockPersonality=yes",
    "MemoryDenyWriteExecute=yes",
    "SystemCallArchitectures=native",
    "SystemCallFilter=@system-service",
    "SystemCallFilter=~@privileged @resources @obsolete",
    "SystemCallErrorNumber=EPERM",
    "RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX",
    # The compile links and runs a binary under the state directory, which
    # systemd mounts noexec for a dynamic user (as the add-on fetch unit).
    "ExecPaths=-/var/lib/private/" & EngineFetchStateName & " -/var/lib/" &
      EngineFetchStateName,
    # No resolver: the origins are in its /etc/hosts.
    "InaccessiblePaths=-/run/systemd/resolve -/run/nscd -/var/run/nscd " &
      "-/run/dbus -/var/run/dbus",
    "IPAddressDeny=any",
    "RuntimeMaxSec=" & $EngineFetchTimeoutSec]
  var hide = @["/var/lib/repro", "/var/lib/repro-hwm"]
  for h in hidden:
    if h.len > 0 and h notin hide: hide.add(h)
  var hideProp = "InaccessiblePaths="
  for i, h in hide:
    hideProp.add((if i > 0: " " else: "") & "-" & h)
  props.add(hideProp)
  if allowedAddresses.len > 0:
    props.add("IPAddressAllow=" & allowedAddresses.join(" "))
  if hostsFile.len > 0:
    props.add("BindReadOnlyPaths=" & hostsFile & ":/etc/hosts")
  var fetchArgs = @["deploy-agent", "fetch-stage", "--target", target,
    "--profile-compiler", engineExe,
    "--fetch-timeout-ms", $fetchTimeoutMs]
  props.add("LoadCredential=allowed-signers:" & allowedSigners)
  fetchArgs.add(["--allowed-signers", CredentialPrefix & "allowed-signers"])
  for i, s in sources:
    if isHttpOrigin(s):
      fetchArgs.add(["--manifest", s])
    else:
      let path = if s.startsWith("file://"): s["file://".len .. ^1] else: s
      props.add("LoadCredential=manifest-" & $i & ":" & absolutePath(path))
      fetchArgs.add(["--manifest", CredentialPrefix & "manifest-" & $i])
  result = @[systemdRun, "--quiet", "--wait", "--pipe", "--collect",
    "--service-type=exec"]
  for p in props: result.add("--property=" & p)
  for p in unprivilegedCompileLimits(): result.add(p)
  result.add("--setenv=PATH=" & EngineFetchPath)
  result.add("--")
  result.add(engineExe)
  for a in fetchArgs: result.add(a)

proc credentialPath*(arg: string): string =
  ## A fetch-half argument as a path: ``credential:<id>`` is the file
  ## systemd handed it, else ``arg`` itself.
  if arg.startsWith(CredentialPrefix):
    let dir = getEnv("CREDENTIALS_DIRECTORY")
    if dir.len == 0:
      raise newException(ValueError, arg & " names a credential, and no " &
        "$CREDENTIALS_DIRECTORY is set")
    let id = arg[CredentialPrefix.len .. ^1]
    if id.len == 0 or '/' in id or id in [".", ".."]:
      raise newException(ValueError, "invalid credential name: " & arg)
    return dir / id
  arg

# ---------------------------------------------------------------------------
# The fetch half's verb.
# ---------------------------------------------------------------------------

proc runEngineFetchStage*(target: string; sources: seq[string];
                          allowedSigners, profileCompiler: string;
                          fetchTimeoutMs: int): int =
  ## ``reprobuild deploy-agent fetch-stage``: one fetch, staged under
  ## ``$STATE_DIRECTORY/staging``. Exit 0 when a staging directory was
  ## published (whatever it says), 1 when it could not be, 2 on a usage
  ## error. It refuses to run as root: the decoders of what the network
  ## brings run only unprivileged (spec §9.1, decision 199).
  if geteuid() == 0:
    stderr.writeLine("repro deploy-agent fetch-stage: refusing to run as " &
      "root: the fetch half decodes untrusted input and runs only as the " &
      "unprivileged unit the engine's agent starts")
    return 2
  if target.len == 0 or sources.len == 0 or allowedSigners.len == 0:
    stderr.writeLine("repro deploy-agent fetch-stage: --target, " &
      "--manifest and --allowed-signers are required")
    return 2
  try:
    var resolved: seq[string]
    for s in sources: resolved.add(credentialPath(s))
    let anchors = loadAllowedSigners(credentialPath(allowedSigners))
    let conf = AgentConf(target: target, sources: resolved,
                         profileCompiler: profileCompiler)
    # No floor gate verdict here: the engine agent's root half, which can
    # read its floor, starts this fetch only when the floor is there
    # (``runDeployAgentCommand``), and its apply reads the floor again.
    let r = runAgentFetch(conf, anchors, fetchStagingRoot(), AgentDeps(),
                          FloorGate(ok: true), fetchTimeoutMs,
                          egressControl = false)
    stdout.write("fetch: " & r.kind & ": " & r.message & "\nstaged: " &
                 r.stagingDir & "\n")
    0
  except CatchableError as e:
    stderr.writeLine("repro deploy-agent fetch-stage: " & e.msg)
    1

# ---------------------------------------------------------------------------
# The root half.
# ---------------------------------------------------------------------------

type EngineFetchResult* = object
  ok*: bool
  output*: string
  copyDir*: string
    ## The root half's own copy of the staging (``O_NOFOLLOW``), "" when
    ## there is none.
  error*: string

proc runEngineFetch*(engineExe, target: string; sources: seq[string];
                     allowedSigners, workDir: string; hidden: seq[string];
                     fetchTimeoutMs: int; hostRoot = ""): EngineFetchResult =
  ## Resolve the origins unprivileged, run the fetch half as a transient
  ## unit, and copy what it staged into ``workDir / "current"``. The root
  ## half calls this after ``dropRootNetwork``. ``hostRoot`` is the prefix
  ## of PID 1's view (``/proc/1/root`` as root), through which the hosts
  ## file is written and the staging read: the engine's own unit may run
  ## in a mount namespace of its own.
  let systemdRun = resolveHostTool(SystemdRunCandidates)
  if systemdRun.len == 0:
    result.error = "systemd-run not found at " & SystemdRunCandidates.join(" or ")
    return
  var names, addrs: seq[string]
  for o in sources & cacheOrigins():
    let h = originHost(o)
    if h.len == 0: continue
    if isIpLiteral(h):
      if h notin addrs: addrs.add(h)
    elif h notin names:
      names.add(h)
  var hostsFile = ""
  if names.len > 0:
    let r = resolveUnprivileged(names)
    if r.error.len > 0:
      result.error = r.error
      return
    for h in r.hosts:
      if h.address notin addrs: addrs.add(h.address)
    for u in r.unresolved:
      stderr.writeLine("repro deploy-agent: the origin " & u & " did not " &
        "resolve; the unprivileged fetch cannot reach it this tick")
    hostsFile = EngineHostsDir / "hosts"
    createDir(hostRoot & EngineHostsDir)
    setFilePermissions(hostRoot & EngineHostsDir, {fpUserRead, fpUserWrite,
      fpUserExec, fpGroupRead, fpGroupExec, fpOthersRead, fpOthersExec})
    writeFile(hostRoot & hostsFile, renderHosts(r.hosts))
    setFilePermissions(hostRoot & hostsFile, {fpUserRead, fpUserWrite,
                                              fpGroupRead, fpOthersRead})
  addrs.sort()
  let argv = engineFetchArgv(systemdRun, engineExe, target, sources,
    absolutePath(allowedSigners), addrs, hostsFile, hidden, fetchTimeoutMs)
  let r = runHostTool(argv, timeoutSec = EngineFetchTimeoutSec + 30)
  result.output = r.output
  if r.exitCode != 0:
    result.error = "the unprivileged fetch failed (exit " & $r.exitCode &
      "): " & r.output.strip()
    return
  createDir(workDir)
  setFilePermissions(workDir, {fpUserRead, fpUserWrite, fpUserExec})
  result.copyDir = workDir / "current"
  try:
    discard copyLatestStaging(engineStagingRoot(hostRoot), result.copyDir)
  except CatchableError as e:
    result.error = e.msg
    result.copyDir = ""
    return
  result.ok = true

proc stagedFetchOutcome*(copyDir, target: string): AgentOutcome =
  ## The fetch half's own outcome when it staged no manifest.
  stagedResult(copyDir, target)

proc stagedCompiler*(copyDir: string): ManifestCompiler =
  ## The compile the fetch half staged for a source profile: what it
  ## emitted, untrusted, which ``addonAgentApplyHook`` holds to the signed
  ## pin before it parses it.
  result = proc(m: DeployManifest):
      tuple[ok: bool; canonical, actionsJson, revision, error: string]
      {.gcsafe.} =
    {.cast(gcsafe).}:
      let canonical = copyDir / StagedCanonicalName
      if not fileExists(canonical):
        var why = "the manifest's profile is source, and the unprivileged " &
          "fetch staged no compiled text for it"
        if fileExists(copyDir / StagedNotesName):
          why.add(" (fetch: " & readFile(copyDir / StagedNotesName).strip() & ")")
        return (false, "", "", "", why)
      let actions = if fileExists(copyDir / StagedActionsName):
                      readFile(copyDir / StagedActionsName) else: ""
      let revision = if fileExists(copyDir / StagedCompilerRevisionName):
                       readFile(copyDir / StagedCompilerRevisionName).strip()
                     else: ""
      (true, readFile(canonical), actions, revision, "")

proc stagedInstaller*(copyDir, addonState: string): OutputsInstaller =
  ## The staged outputs, each verified against its pinned closure digest
  ## before it is moved into the store (``installStagedOutputs``); "" or
  ## why not.
  result = proc(m: DeployManifest; actions: seq[ProfileBuildAction]): string
      {.gcsafe.} =
    {.cast(gcsafe).}:
      if actions.len == 0: return ""
      try:
        installStagedOutputs(m, actions, copyDir,
                             custody = custodySite(addonState))
        ""
      except CatchableError as e:
        e.msg

proc stagedDebs*(copyDir: string): AptDebFetcher =
  stagedAptFetcher(copyDir)
