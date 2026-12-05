## The `nix-realise` edge's facts and policy (Edge-Derived-Identities.md §5.2,
## "`nix-realise` is keyed by declared, content-addressed facts", and §5.3,
## the amendment "`nix-realise` as built").
##
## A realisation is a function of its `drvPath`: a derivation is addressed by
## the content of all its build inputs. Two things the `drvPath` does not
## cover decide whether that holds for a given store, and both are read here,
## once per process, before the edge is built:
##
## * **The sandbox setting the building store applies.** With
##   `sandbox = true` the builder sees only the closure the derivation names.
##   With `false` it sees the host, so the result may depend on host state no
##   key carries: it is kept and served on this host, and never published.
##   With `relaxed` a derivation marked `__noChroot` builds unsandboxed (as
##   every derivation does under `false`, which is host-bound already), and
##   whether it is marked is not visible from the `drvPath`: no record is
##   kept. Under `true` Nix refuses to build a `__noChroot` derivation.
## * **Whether impure derivations are enabled** (the `impure-derivations`
##   experimental feature). An `__impure` derivation's output is not a
##   function of its inputs, and with the feature off Nix refuses to build
##   one at all. With it on, no record is kept.
##
## WHICH CONFIGURATION. Nix reads its settings from the system file
## (`$NIX_CONF_DIR/nix.conf`, `/etc/nix/nix.conf` by default) and then from
## the user's files and `NIX_CONFIG`
## (https://nix.dev/manual/nix/latest/command-ref/conf-file.html). A daemon
## reads the system file. A client's own setting reaches the daemon only
## when the client is a trusted user; an untrusted client's is ignored. The
## build the edge asks for runs with this process's configuration (the
## helper is handed it, `nix_configuration_env`). Which of the two the
## daemon applies is not something a client can ask, so BOTH are read, and
## the least sandboxed of them decides. A host where the two agree, as they
## do by default, is read exactly.
##
## Known limits, each of which makes a `true` reading build less sandboxed
## than it says. None lets a record leave the host today, because no
## `foreign-provision` record does (Edge-Derived-Identities.md §10 decision
## 23); they are what has to be read before that changes:
##
## * a daemon reads its system file when it starts, so a system file edited
##   since then is read here as its new value;
## * `sandbox-fallback` (on by default) builds unsandboxed where the sandbox
##   cannot be set up, while `sandbox` still reads `true`;
## * a remote builder (`builders`) applies its own setting;
## * `extra-sandbox-paths` puts host paths inside the sandbox.

import std/[json, os, osproc, strtabs, strutils, tables, times]

import ./ambient_execution
import ./nix_configuration_env
import ./nix_store_roots
import ./process_env
import ./process_streams

type
  NixSandboxMode* = enum
    ## The values Nix's `sandbox` setting takes, and `nsmUnknown` for an
    ## answer that is none of them (or none at all).
    nsmTrue = "true"
    nsmRelaxed = "relaxed"
    nsmFalse = "false"
    nsmUnknown = "unknown"

  NixRealiseSetting* = object
    ## What this host's Nix says about the store a realisation builds in.
    systemSandbox*: NixSandboxMode
      ## `sandbox` in the system configuration alone: what a daemon reads.
    clientSandbox*: NixSandboxMode
      ## `sandbox` in this process's configuration: what a trusted client
      ## hands the daemon, and what a store without a daemon applies.
    impureDerivations*: bool
      ## Whether either configuration enables `impure-derivations`.
    daemonVersion*: string
      ## The building store's Nix version (`nix store info`), or "".
    storeUrl*: string
      ## The store this process's Nix reaches (`nix store info`'s `url`):
      ## `daemon` (or a `unix://` socket) when a daemon builds, another URL
      ## when the client builds itself, "" when not measured. A diagnostic
      ## and a launch choice (`nixClientBuildsItself`), not part of the key.
    detail*: string
      ## Why a fact could not be read, or "". A diagnostic only: it is not
      ## part of the key.

  NixRealisePolicy* = object
    ## What a setting makes of a realisation's record.
    cacheable*: bool
      ## Whether a record is kept at all.
    hostBound*: bool
      ## Whether a kept record must stay on this host: never published to,
      ## or substituted from, another host.
    reason*: string
      ## Why the record is withheld or kept on this host, or "" when it is
      ## cacheable and publishable.

const
  ImpureDerivationsFeature = "impure-derivations"
  NixStoreAuto = "auto"

proc parseNixSandboxMode*(text: string): NixSandboxMode =
  ## The setting `nix config show sandbox` printed, or `nsmUnknown`.
  case text.strip()
  of "true": nsmTrue
  of "false": nsmFalse
  of "relaxed": nsmRelaxed
  else: nsmUnknown

proc hasImpureDerivations*(features: string): bool =
  ## Whether `nix config show experimental-features` lists
  ## `impure-derivations`, as a whole word.
  ImpureDerivationsFeature in features.splitWhitespace()

proc sandboxRank(mode: NixSandboxMode): int =
  ## Larger is less sandboxed. Unknown is the least: it may be anything.
  case mode
  of nsmTrue: 0
  of nsmRelaxed: 1
  of nsmFalse: 2
  of nsmUnknown: 3

proc effectiveSandbox*(setting: NixRealiseSetting): NixSandboxMode =
  ## The least sandboxed of the two readings (see the module header).
  if sandboxRank(setting.clientSandbox) > sandboxRank(setting.systemSandbox):
    setting.clientSandbox
  else:
    setting.systemSandbox

proc nixClientBuildsItself*(setting: NixRealiseSetting): bool =
  ## Whether the store this host's Nix reaches is built by the client
  ## process itself rather than by a daemon: a measured `storeUrl` that is
  ## not `daemon` and not a `unix://` socket (root, or a single-user
  ## install). Such a client runs the builder, its `post-build-hook`, its
  ## remote builders over `ssh` and its substitutions in its own
  ## environment. An unmeasured URL is not that case.
  setting.storeUrl.len > 0 and setting.storeUrl != "daemon" and
    not setting.storeUrl.startsWith("unix://")

proc nixRealisePolicy*(setting: NixRealiseSetting): NixRealisePolicy =
  ## The record policy for a realisation built under `setting`.
  let sides = "the system configuration says sandbox = " &
    $setting.systemSandbox & " and this process's says sandbox = " &
    $setting.clientSandbox
  if setting.impureDerivations:
    return NixRealisePolicy(cacheable: false, hostBound: true,
      reason: "this host's Nix enables impure-derivations, so an __impure " &
        "derivation can build and its output is not a function of its " &
        "drvPath; no record is kept")
  if setting.daemonVersion.len == 0:
    # The building store's version is part of the key; without it, a record
    # would stand for builds by any version.
    return NixRealisePolicy(cacheable: false, hostBound: true,
      reason: "the building store's Nix version could not be read" &
        (if setting.detail.len > 0: " (" & setting.detail & ")" else: "") &
        "; no record is kept")
  case setting.effectiveSandbox
  of nsmTrue:
    NixRealisePolicy(cacheable: true, hostBound: false, reason: "")
  of nsmFalse:
    NixRealisePolicy(cacheable: true, hostBound: true,
      reason: "the store may build with sandbox = false (" & sides &
        "), so the builder can read this host; the record is kept on this " &
        "host and never published")
  of nsmRelaxed:
    NixRealisePolicy(cacheable: false, hostBound: true,
      reason: "the store may build with sandbox = relaxed (" & sides &
        "), where a __noChroot derivation builds unsandboxed and the " &
        "drvPath does not show it; no record is kept")
  of nsmUnknown:
    NixRealisePolicy(cacheable: false, hostBound: true,
      reason: "this host's sandbox setting could not be read (" & sides &
        (if setting.detail.len > 0: "; " & setting.detail else: "") &
        "); no record is kept")

proc nixRealiseKeyText*(setting: NixRealiseSetting): string =
  ## The facts of `setting` a realisation depends on, as text for the edge's
  ## key. `detail` is left out: it explains, it is not read by a build.
  "nix-realise-setting\0system-sandbox=" & $setting.systemSandbox &
    "\0client-sandbox=" & $setting.clientSandbox &
    "\0impure-derivations=" & $setting.impureDerivations &
    "\0daemon-version=" & setting.daemonVersion

proc nixOutput(nix: string; args: openArray[string];
               env: StringTableRef): tuple[output: string; ok: bool;
                                           error: string] =
  ## Run the host's `nix` and return what it printed on stdout.
  ## Uncontrolled deliberately, like every query of the host's own Nix.
  try:
    var p = uncontrolledStartProcess(nix, args = args, env = env,
      options = {})
    let output = drainStream(p.outputStream)
    let errors = drainStream(p.errorStream)
    let code = p.waitForExit()
    p.close()
    if code != 0:
      return ("", false, "nix " & args.join(" ") & " failed (exit " & $code &
        "): " & errors.strip())
    (output, true, "")
  except CatchableError as err:
    ("", false, "nix " & args.join(" ") & " could not run: " & err.msg)

proc processEnvironment(): StringTableRef =
  ## This process's environment minus loader controls. A build may run with
  ## a provisioned profile's `LD_LIBRARY_PATH` / `DYLD_*` exported, and Nix
  ## is a host tool that must not load those libraries; every other call of
  ## the host's Nix drops them the same way (`process_env.dropLoaderControls`).
  result = newStringTable(modeCaseSensitive)
  for key, value in envPairs():
    result[key] = value
  dropLoaderControls(result)

proc systemOnlyEnvironment(systemConfDir: string): StringTableRef =
  ## This process's environment with every user configuration removed, so
  ## Nix reads the system file alone: no `NIX_CONFIG`, an empty
  ## `NIX_USER_CONF_FILES` (no user file), and the system directory
  ## `systemConfDir` or, when empty, Nix's own default.
  result = processEnvironment()
  for name in NixConfigurationEnvNames:
    if result.hasKey(name):
      result.del(name)
  result["NIX_USER_CONF_FILES"] = ""
  if systemConfDir.len > 0:
    result["NIX_CONF_DIR"] = systemConfDir

proc probeNixRealiseSetting*(nix = ""; systemConfDir = ""):
    NixRealiseSetting =
  ## Ask this host's Nix (`nix`, or `hostNixExecutable` when empty) for the
  ## realisation's facts. `systemConfDir` replaces the system configuration
  ## directory for the system reading (tests only; empty is Nix's default).
  ## Never raises: a fact that cannot be read is `nsmUnknown` or "", and
  ## `detail` says why.
  let exe = if nix.len > 0: nix else: hostNixExecutable()
  result.systemSandbox = nsmUnknown
  result.clientSandbox = nsmUnknown
  if exe.len == 0:
    result.detail = "this host has no nix"
    return
  var problems: seq[string]
  let features = ["--extra-experimental-features", "nix-command"]
  let systemEnv = systemOnlyEnvironment(systemConfDir)
  let clientEnv = processEnvironment()
  let system = nixOutput(exe, @features & @["config", "show", "sandbox"],
    systemEnv)
  if system.ok: result.systemSandbox = parseNixSandboxMode(system.output)
  else: problems.add(system.error)
  let client = nixOutput(exe, @features & @["config", "show", "sandbox"],
    clientEnv)
  if client.ok: result.clientSandbox = parseNixSandboxMode(client.output)
  else: problems.add(client.error)
  for (label, env) in [("system", systemEnv), ("client", clientEnv)]:
    let shown = nixOutput(exe, @features & @["config", "show",
      "experimental-features"], env)
    if shown.ok:
      if hasImpureDerivations(shown.output):
        result.impureDerivations = true
    else:
      # Unreadable features may include the impure one.
      result.impureDerivations = true
      problems.add(label & ": " & shown.error)
  # The building store's own version, from the store this process's Nix
  # reaches (the daemon on a multi-user host).
  let info = nixOutput(exe, @features & @["store", "info", "--json",
    "--store", NixStoreAuto], clientEnv)
  if info.ok:
    try:
      let parsed = parseJson(info.output)
      result.daemonVersion = parsed{"version"}.getStr()
      result.storeUrl = parsed{"url"}.getStr()
    except CatchableError as err:
      problems.add("nix store info printed no JSON: " & err.msg)
  else:
    problems.add(info.error)
  result.detail = problems.join("; ")

var hostSettings {.threadvar.}: Table[string, NixRealiseSetting]

proc systemConfStamp(): string =
  ## When the system configuration file Nix reads was last changed, or why
  ## that is not known: a changed file is read again.
  let dir =
    if existsEnv("NIX_CONF_DIR"): getEnv("NIX_CONF_DIR") else: "/etc/nix"
  try: $getLastModificationTime(dir / "nix.conf").toUnix()
  except CatchableError: "absent"

proc hostNixRealiseSetting*(nix = ""): NixRealiseSetting =
  ## `probeNixRealiseSetting` for this host's default configuration, asked
  ## once per Nix, per value of the variables that steer Nix's
  ## configuration and store, and per change of the system file, in a
  ## process: graph construction asks it for every Nix tool, and a
  ## long-lived process (the per-user daemon) sees the file change.
  let exe = if nix.len > 0: nix else: hostNixExecutable()
  var key = exe & "\0conf-mtime=" & systemConfStamp()
  for name in @NixConfigurationEnvNames & @["HOME", "NIX_REMOTE"]:
    key.add("\0" & name & "=" &
      (if existsEnv(name): "set:" & getEnv(name) else: "unset"))
  if key notin hostSettings:
    hostSettings[key] = probeNixRealiseSetting(exe)
  hostSettings[key]

proc nixRealiseArgv*(helper, drvPathFile, outputsFile, executable, receipt,
                     nix: string): seq[string] =
  ## The argv of a Nix tool's `nix-realise` edge (campaign M19 deliverable
  ## 5b): the graph helper image's `internal nix-realise`, with its flags as
  ## that command declares them. One spelling, shared by the edge's
  ## constructor and by the engine, which trusts the edge's connection to the
  ## Nix daemon only for exactly this argv. `outputsFile` and `executable`
  ## are left out when "".
  result = @[helper, "internal", "nix-realise",
    "--drv-path-file=" & drvPathFile,
    "--receipt=" & receipt,
    "--nix=" & nix]
  if outputsFile.len > 0:
    result.add("--outputs-file=" & outputsFile)
  if executable.len > 0:
    result.add("--executable=" & executable)
